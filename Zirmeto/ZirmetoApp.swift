// SPDX-License-Identifier: GPL-3.0-or-later
import ZirmetoKit
import ZirmetoLibrary
import SwiftUI
import UniformTypeIdentifiers

/// Keep the private ownership proof outside SwiftUI scene creation on headless
/// hosts. Normal launches (including all UI evidence) use the complete app.
@main
@MainActor enum ZirmetoEntry {
    static func main() {
        #if DEBUG
        if CaptureFixture.enabled && CommandLine.arguments.contains("--browser-capture-self-test") &&
            CommandLine.arguments.contains("--fixture-headless-ownership") {
            let application = NSApplication.shared
            let delegate = AppDelegate()
            application.delegate = delegate
            application.setActivationPolicy(.prohibited)
            withExtendedLifetime(delegate) { application.run() }
            return
        }
        #endif
        ZirmetoApp.main()
    }
}

struct ZirmetoApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var recorder = RecordingController.shared
    @State private var captures = CaptureCollection.shared
    @AppStorage("ZirmetoShowMenuBar",store:RecordingPreferences.defaults) private var showIdleMenuBar = true

    var body: some Scene {
        let captureActive = recorder.isRecording || captures.isRecording
        #if DEBUG
        let suppressWindow = CommandLine.arguments.contains("--browser-return-self-test") || CommandLine.arguments.contains("--live-folder-self-test") || CommandLine.arguments.contains("--browser-background-self-test") || CommandLine.arguments.contains("--recording-saving-self-test") ||
            CommandLine.arguments.contains("--browser-capture-self-test") ||
            CommandLine.arguments.contains("--voices-self-test") || CommandLine.arguments.contains("--models-network-self-test") || CommandLine.arguments.contains("--parakeet-self-test") ||
            (RecordingFixture.enabled && CommandLine.arguments.contains("--fixture-windowless-launch"))
        let librarySize = ScreenshotFixture.requestedLibrarySize ?? NSSize(width: 1120, height: 720)
        #else
        let suppressWindow = false
        let librarySize = NSSize(width: 1120, height: 720)
        #endif
        Window(UXText.text("app.name"), id: "library") { LibraryView().tint(ZirmetoTheme.sceneTint) }
            .defaultLaunchBehavior(suppressWindow ? .suppressed : .presented)
            .defaultSize(width: librarySize.width, height: librarySize.height)
            .windowToolbarStyle(.unified)
            .commands { AppCommands() }

        Settings { ZirmetoSettingsView().tint(ZirmetoTheme.sceneTint) }
            .windowResizability(.contentSize)

        MenuBarExtra(isInserted:.constant(captureActive || (captures.autoRecord && showIdleMenuBar))) {
            ZirmetoStatusContent().tint(ZirmetoTheme.sceneTint)
        } label: {
            ZirmetoStatusLabel()
        }
            .menuBarExtraStyle(.window)

        Window(UXText.text("help.title"), id: "help") {
            HelpView().tint(ZirmetoTheme.sceneTint)
        }
            .defaultLaunchBehavior(.suppressed)
            .defaultSize(width: 560, height: 520)

        WindowGroup(UXText.text("app.name"), id: "legacy-viewer", for: LegacyRoute.self) { $route in
            if let route { LegacyDocumentView(url: route.url).tint(ZirmetoTheme.sceneTint) }
        }.defaultSize(width: 1280, height: 780)

    }
}

/// Observe capture state in the hosted views, independently of scene insertion.
private struct ZirmetoStatusContent: View {
    @State private var recorder=RecordingController.shared
    @State private var captures=CaptureCollection.shared
    var body: some View {
        if recorder.isRecording || captures.isRecording { RecordingStatusMenu() }
        else { IdleStatusMenu() }
    }
}
private struct ZirmetoStatusLabel: View {
    @State private var recorder=RecordingController.shared
    @State private var captures=CaptureCollection.shared
    var body: some View {
        if recorder.isRecording || captures.isRecording { RecordingStatusLabel() }
        else { IdleStatusLabel() }
    }
}

extension UTType {
    /// Ogg audio, which is what the system calls an `.opus` file.
    static let oggAudio = UTType(importedAs: "org.xiph.ogg-audio")
    static let opusAudio = UTType(importedAs: "org.xiph.opus")

    /// Decided audio UTIs from `contract/import-types.json` (`status == "decided"` only; includes native `flac`).
    static var decidedImportAudioContentTypes: [UTType] {
        ImportTypesContract.shared.decidedUTIIdentifiers.compactMap { identifier in
            switch identifier {
            case "org.xiph.opus": return .opusAudio
            case "org.xiph.ogg-audio": return .oggAudio
            default: return UTType(identifier)
            }
        }
    }
}

/// A read-only document: the bytes, and what the Zirmeto reader made of them.
struct ZirmetoDocument: FileDocument {
    static let readableContentTypes: [UTType] = UTType.decidedImportAudioContentTypes

    let data: Data
    let file: ZirmetoFile?
    let readError: String?

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
        do {
            file = try ZirmetoReader.read(data)
            readError = nil
        } catch {
            file = nil
            readError = "\(error)"
        }
    }

    init(url: URL) throws {
        data = try Data(contentsOf: url)
        do { file = try ZirmetoReader.read(data); readError = nil }
        catch { file = nil; readError = "\(error)" }
    }

    #if DEBUG
    init(file: ZirmetoFile) {
        data = Data()
        self.file = file
        readError = nil
    }
    #endif

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
