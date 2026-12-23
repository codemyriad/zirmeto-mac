// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Darwin
import ZirmetoLibrary
import ZirmetoExport
import UniformTypeIdentifiers
import Observation

@MainActor @Observable final class MeetingExportCoordinator {
    static let shared = MeetingExportCoordinator()
    var showing = false
    var kind = MeetingExportKind.zirmeto { didSet { if kind != oldValue { selectedFile = nil } } }
    struct Receipt: Identifiable {
        let id = UUID()
        let url: URL
        let title: String
        let access: FileAccessLease
    }
    private(set) var receipt: Receipt? {
        didSet {
            receiptExpiryTask?.cancel()
            if let id = receipt?.id {
                receiptExpiryTask = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(10)) } catch { return }
                    self?.clearReceipt(id)
                }
            } else {
                receiptExpiryTask = nil
            }
        }
    }
    private(set) var meeting: LibraryMeeting?
    private(set) var estimatedBytes: Int64?
    private(set) var working = false
    /// D65: why the last export was refused, shown in the dialog as an amber line (never the
    /// raw error): an unwritable Library folder (with Try again), or another writer's newer
    /// format that this version can't advance (no Try again: only an update helps).
    enum Failure: Equatable {
        case folderNotWritable, newerFormat
        var line: String { self == .folderNotWritable ? "export.failed.folderNotWritable" : "export.failed.newerFormat" }
        var retries: Bool { self == .folderNotWritable }
    }
    private(set) var failure: Failure?
    private(set) var directory: URL = {
        let home = getpwuid(getuid()).map { URL(fileURLWithPath:String(cString:$0.pointee.pw_dir)) } ?? FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent("Documents")
    }()
    @ObservationIgnored private var selectedFile: FileAccessLease?
    @ObservationIgnored private var task: Task<Void,Never>?
    @ObservationIgnored private var estimateTask: Task<Void,Never>?
    @ObservationIgnored private var presentationTask: Task<Void,Never>?
    @ObservationIgnored private var savePanel: NSSavePanel?
    @ObservationIgnored private var receiptExpiryTask: Task<Void,Never>?
    @ObservationIgnored private var closing = false
    @ObservationIgnored private var chooserGeneration: UInt64 = 0
    var isBusy: Bool { task != nil || presentationTask != nil || savePanel != nil }
    static func canExport(_ meeting: LibraryMeeting?) -> Bool {
        guard !LibraryMoveCoordinator.shared.busy, let meeting, meeting.state.lifecycle == .saved else { return false }
        return !meeting.audioFiles.isEmpty || meeting.state.transcript == .done
    }
    func show(_ meeting: LibraryMeeting) {
        guard !closing, !isBusy, Self.canExport(meeting) else { return }
        self.meeting = meeting; kind = meeting.audioFiles.isEmpty && meeting.state.transcript == .done ? .markdown : MeetingExportKind.primary(for: meeting)[0]
        selectedFile = nil; receipt = nil; failure = nil
        estimatedBytes = nil; showing = true; estimateTask?.cancel()
        estimateTask = Task {
            let bytes = try? await Task.detached { try MeetingFileExporter.estimatedBytes(meeting) }.value
            guard !Task.isCancelled else { return }; estimatedBytes = bytes
        }
    }
    func chooseDirectory() {
        guard let meeting, !working, !closing, !isBusy else { return }
        presentSavePanel(meeting,kind:kind,exportOnSelection:false)
    }
    func perform() {
        guard let meeting, !working, !closing, !isBusy else { return }
        if let file = selectedFile { start(meeting,kind:kind,file:file) }
        else { presentSavePanel(meeting,kind:kind) }
    }
    func cancel() {
        chooserGeneration &+= 1
        selectedFile = nil
        showing = false; estimateTask?.cancel(); presentationTask?.cancel()
        savePanel?.cancel(nil); task?.cancel()
    }
    func discard(_ folder: URL) async {
        guard meeting?.folder == folder else { return }
        cancel(); await waitForShutdown()
        meeting = nil; estimatedBytes = nil
    }
    func beginShutdown() { closing = true; receiptExpiryTask?.cancel(); receiptExpiryTask = nil; cancel() }
    func waitForShutdown() async { await presentationTask?.value; await task?.value }
    func dismissForQuit() async {
        let parent = NSApp.keyWindow?.sheetParent ?? NSApp.mainWindow
        cancel()
        for _ in 0..<40 {
            guard parent?.attachedSheet != nil else { return }
            try? await Task.sleep(for:.milliseconds(25))
        }
    }
    func clearReceipt(_ id: UUID) { if receipt?.id == id { receipt = nil } }
    func clearReceiptIfAny() { receipt = nil }
    func revealReceipt() {
        guard let receipt else { return }
        NSWorkspace.shared.activateFileViewerSelecting([receipt.url])
    }
    #if DEBUG
    func startExportForTesting(_ meeting: LibraryMeeting, kind: MeetingExportKind = .zirmeto, to destinationURL: URL) {
        start(meeting, kind: kind, file: FileAccessLease(destinationURL))
    }
    #endif
    private func presentSavePanel(_ meeting: LibraryMeeting, kind: MeetingExportKind, exportOnSelection: Bool = true) {
        chooserGeneration &+= 1
        let generation = chooserGeneration
        let parent = NSApp.keyWindow?.sheetParent ?? NSApp.mainWindow
        showing = false
        presentationTask = Task {
            defer { presentationTask = nil }
            for _ in 0..<40 {
                guard parent?.attachedSheet != nil else { break }
                do { try await Task.sleep(for:.milliseconds(25)) } catch { return }
            }
            guard !closing, !Task.isCancelled else { return }
            let panel = NSSavePanel(); panel.directoryURL = directory
            panel.nameFieldStringValue = MeetingMarkdown.filename(title:meeting.title ?? UXText.text("library.untitled"),extension:kind.suffix(for: meeting))
            panel.allowedContentTypes = [UTType(filenameExtension: kind.suffix(for: meeting)) ?? .data]
            panel.canCreateDirectories = true; savePanel = panel
            let complete: (NSApplication.ModalResponse) -> Void = { [self] response in MainActor.assumeIsolated {
                self.savePanel = nil
                guard !self.closing, self.chooserGeneration == generation else { return }
                if response == .OK, let url = panel.url {
                    let file = FileAccessLease(url)
                    self.directory = url.deletingLastPathComponent()
                    self.selectedFile = file
                    if exportOnSelection { self.start(meeting,kind:kind,file:file) }
                    else { self.resumeSheet(parent:parent) }
                } else { self.resumeSheet(parent:parent) }
            } }
            if let parent, parent.attachedSheet == nil { panel.beginSheetModal(for:parent,completionHandler:complete) }
            else { panel.begin(completionHandler:complete) }
        }
    }
    private func resumeSheet(parent: NSWindow?) {
        presentationTask = Task {
            defer { presentationTask = nil }
            for _ in 0..<40 {
                guard parent?.attachedSheet != nil else { break }
                do { try await Task.sleep(for:.milliseconds(25)) } catch { return }
            }
            guard !closing, !Task.isCancelled, parent?.attachedSheet == nil, parent?.isVisible == true else { return }
            showing = true
        }
    }
    private func start(_ meeting: LibraryMeeting, kind: MeetingExportKind, file: FileAccessLease) {
        guard task == nil, !closing else { return }; working = true; failure = nil
        task = Task {
            do {
                let fallbackTitle = UXText.text("library.untitled")
                let work = Task.detached(priority:.userInitiated) { [file] in
                    defer { withExtendedLifetime(file) {} }
                    try Task.checkCancellation()
                    let artifact: ExportArtifact
                    switch kind {
                    case .markdown: artifact = try MeetingFileExporter.markdown(meeting,timeZone:.current)
                    case .plainText, .srt, .vtt: artifact = try MeetingFileExporter.text(meeting, kind: kind)
                    case .originalAudio: artifact = try MeetingFileExporter.originalAudio(meeting)
                    case .zirmeto:
                        let assets = meeting.state.origin == .own ? try OpusAssets.bundled(app:Bundle.main.bundleURL) : nil
                        artifact = try MeetingFileExporter.zirmeto(meeting,assets:assets,shouldCancel:{ Task.isCancelled })
                    }
                    try Task.checkCancellation()
                    try ExportDestination.selectedFile(artifact,url:file.url,shouldCancel:{ Task.isCancelled })
                }
                try await withTaskCancellationHandler(operation:{ try await work.value },onCancel:{ work.cancel() })
                showing = false
                receipt = Receipt(url:file.url,title:meeting.title ?? fallbackTitle,access:file)
            } catch is CancellationError {} catch let error as MeetingExportError where [.libraryFolderNotWritable,.newerFormat].contains(error) {
                // Back in the dialog (an export started from the save panel hid it), same file.
                if !closing {
                    failure = error == .newerFormat ? .newerFormat : .folderNotWritable
                    if !showing { resumeSheet(parent:NSApp.keyWindow?.sheetParent ?? NSApp.mainWindow) }
                }
            } catch { if !closing { NSApp.presentError(error) } }
            working = false; task = nil
        }
    }
}
