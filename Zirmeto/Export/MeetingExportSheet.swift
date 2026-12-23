// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import ZirmetoLibrary
import ZirmetoExport

struct TransferStatusBanner: View {
    @State private var importer = LibraryImportCoordinator.shared
    @State private var bulkExporter = BulkZipExportCoordinator.shared
    @State private var singleExporter = MeetingExportCoordinator.shared
    var fixtureVisibleCards: (([TransferBannerPresentation.Card]) -> Void)? = nil
    var fixtureOnCleanup: (() -> Void)? = nil

    private var presentation: TransferBannerPresentation {
        TransferBannerPresentation(
            importProgress: importer.progress.map { .init(done: $0.done, total: $0.total) },
            importNotice: importer.notice.map { .init(id: $0.id, message: $0.message, isWarning: $0.isWarning, autoDismiss: $0.autoDismiss) },
            bulkExportProgress: bulkExporter.progress.map { .init(done: $0.done, total: $0.total) },
            bulkExportReceipt: bulkExporter.receipt.map { .init(id: $0.id, count: $0.count) },
            singleExportReceipt: singleExporter.receipt.map {
                .init(id: $0.id, title: $0.title, folderName: $0.url.deletingLastPathComponent().lastPathComponent)
            }
        )
    }

    var body: some View {
        let current = presentation
        Group {
            if !current.cards.isEmpty {
                VStack(spacing: 10) {
                    ForEach(current.cards) { item in
                        switch item {
                        case .importProgress(let done, let total):
                            card(warning: false) {
                                ProgressView().controlSize(.small)
                                Text(UXText.text("import.progress", ["done": String(done), "total": String(total)]))
                                    .fixedSize(horizontal: false, vertical: true)
                                    .overlay(alignment: .bottom) {
                                        ProgressView(value: Double(done), total: Double(max(1, total)))
                                            .transferProgressBar().frame(height: 3).offset(y: 6)
                                            .accessibilityHidden(true)
                                    }
                                    .accessibilityIdentifier("import-progress")
                                Button(UXText.text("common.cancel")) { importer.cancelCurrentRun() }
                                    .accessibilityIdentifier("import-cancel")
                            }
                        case .importNotice(let notice):
                            card(warning: notice.isWarning) {
                                if notice.isWarning {
                                    Image(systemName: "exclamationmark.triangle.fill").accessibilityHidden(true)
                                }
                                Text(notice.message)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .accessibilityIdentifier(notice.isWarning ? "import-warning" : "import-summary")
                                Button(UXText.text("common.done")) { importer.dismissNotice(notice.id) }
                                    .accessibilityIdentifier("import-notice-done")
                            }
                        case .bulkExportProgress(let done, let total):
                            card(warning: false) {
                                ProgressView().controlSize(.small)
                                Text(UXText.text("export.zip.progress", ["done": String(done), "total": String(total)]))
                                    .fixedSize(horizontal: false, vertical: true)
                                    .accessibilityIdentifier("export-zip-progress")
                                Button(UXText.text("common.cancel")) { bulkExporter.cancel() }
                                    .accessibilityIdentifier("export-zip-cancel")
                            }
                        case .bulkExportReceipt(let receipt):
                            card(warning: false) {
                                Text(UXText.text("export.zip.done", ["n": String(receipt.count)]))
                                    .fixedSize(horizontal: false, vertical: true)
                                    .accessibilityIdentifier("export-zip-success")
                                Button(UXText.text("common.show")) { bulkExporter.revealReceipt() }
                                    .accessibilityIdentifier("export-zip-show")
                            }
                        case .singleExportReceipt(let receipt):
                            card(warning: false) {
                                Text(UXText.text("meeting.exported", ["title": receipt.title, "folder": receipt.folderName]))
                                    .fixedSize(horizontal: false, vertical: true)
                                    .accessibilityIdentifier("export-success")
                                Button(UXText.text("common.show")) { singleExporter.revealReceipt() }
                                    .accessibilityIdentifier("export-show")
                            }
                        }
                    }
                }
                .padding(20)
            }
        }
        .onAppear { fixtureVisibleCards?(current.cards) }
        .onChange(of: current.cards) { _, updated in fixtureVisibleCards?(updated) }
        .modifier(BannerCleanupProbe(onCleanup: fixtureOnCleanup))
    }

    @ViewBuilder
    private func card<Content: View>(warning: Bool, @ViewBuilder content: () -> Content) -> some View {
        let base = HStack(spacing: 16) {
            content()
        }
        .padding(14)
        .foregroundStyle(warning ? ZirmetoTheme.warnInk : (ZirmetoTheme.toastUsesInverse ? ZirmetoTheme.onInverse : ZirmetoTheme.ink))
        .background {
            if warning {
                RoundedRectangle(cornerRadius: 8).fill(ZirmetoTheme.warnTint)
            } else if ZirmetoTheme.toastUsesInverse {
                RoundedRectangle(cornerRadius: 8).fill(ZirmetoTheme.inverse)
            } else {
                RoundedRectangle(cornerRadius: 8).fill(.regularMaterial)
            }
        }
        if ZirmetoTheme.toastUsesInverse {
            base
                .buttonStyle(ToastButtonStyle(warning: warning))
                .tint(warning ? ZirmetoTheme.warnInk : ZirmetoTheme.inverseAccent)
                .shadow(color: ZirmetoTheme.shadow, radius: 6, y: 2)
                .accessibilityElement(children: .contain)
        } else {
            base
                .shadow(radius: 6)
                .accessibilityElement(children: .contain)
        }
    }
}

@MainActor private final class BannerCleanupTracker {
    private var disappeared = false
    private var taskFinished = false
    private var fired = false

    func markDisappeared(onCleanup: () -> Void) {
        disappeared = true
        fireIfReady(onCleanup: onCleanup)
    }

    func markTaskFinished(onCleanup: () -> Void) {
        taskFinished = true
        fireIfReady(onCleanup: onCleanup)
    }

    private func fireIfReady(onCleanup: () -> Void) {
        guard disappeared, taskFinished, !fired else { return }
        fired = true
        onCleanup()
    }
}

private struct BannerCleanupProbe: ViewModifier {
    let onCleanup: (() -> Void)?

    func body(content: Content) -> some View {
        if let onCleanup {
            content.modifier(ActiveBannerCleanupProbe(onCleanup: onCleanup))
        } else {
            content
        }
    }
}

private struct ActiveBannerCleanupProbe: ViewModifier {
    let onCleanup: () -> Void
    @State private var tracker = BannerCleanupTracker()

    func body(content: Content) -> some View {
        let capturedTracker = tracker
        let callback = onCleanup
        content
            .onDisappear {
                capturedTracker.markDisappeared(onCleanup: callback)
            }
            .task {
                defer { capturedTracker.markTaskFinished(onCleanup: callback) }
                do { try await Task.sleep(for: .seconds(3600)) } catch { return }
            }
    }
}

struct MeetingExportNotice: View {
    var body: some View { TransferStatusBanner() }
}

struct MeetingExportSheet: View {
    @State private var coordinator = MeetingExportCoordinator.shared
    let meeting: LibraryMeeting
    @State private var moreFormats = false
    var body: some View {
        VStack(alignment:.leading,spacing:16) {
            Text(UXText.text("export.title",["title":meeting.title ?? UXText.text("library.untitled")])).font(.system(size:17,weight:.bold))
            VStack(spacing:0) {
                ForEach(MeetingExportKind.primary(for: meeting), id: \.self) { kind in
                    option(kind)
                    if kind == .zirmeto && meeting.state.transcript == .done { Divider() }
                }
                if meeting.state.transcript == .done {
                    // Explicit disclosure control: on macOS 15 clicking the label of a
                    // default DisclosureGroup does not toggle it, only the chevron does.
                    Button { moreFormats.toggle() } label: {
                        HStack(spacing:6) {
                            Image(systemName: moreFormats ? "chevron.down" : "chevron.right")
                                .font(.system(size:10,weight:.semibold)).foregroundStyle(ZirmetoTheme.ink2)
                                .frame(width:12).accessibilityHidden(true)
                            Text(UXText.text("export.moreFormats")).foregroundStyle(ZirmetoTheme.ink)
                            Spacer()
                        }.padding(12).contentShape(Rectangle())
                    }.buttonStyle(.plain).disabled(coordinator.working)
                        .accessibilityIdentifier("export-more-formats")
                        .accessibilityLabel(UXText.text("export.moreFormats"))
                        .accessibilityValue(moreFormats ? "1" : "0")
                    if moreFormats {
                        VStack(spacing:0) {
                            Divider()
                            ForEach(MeetingExportKind.more(for: meeting), id: \.self) { kind in
                                option(kind)
                            }
                        }
                    }
                }
            }.background(ZirmetoTheme.field,in:RoundedRectangle(cornerRadius:10))
                .clipShape(RoundedRectangle(cornerRadius:10)).overlay { RoundedRectangle(cornerRadius:10).stroke(ZirmetoTheme.cardStroke) }
                .accessibilityElement(children:.contain).accessibilityLabel(UXText.text("export.formatGroup.a11y"))
            if meeting.state.transcript != .done {
                Text(UXText.text("export.audioOnly.note")).foregroundStyle(ZirmetoTheme.ink2)
                    .accessibilityIdentifier("export-audio-only-note")
            }
            HStack(spacing:12) {
                Image(systemName:"folder").accessibilityHidden(true)
                template("export.saveTo",token:"folder",value:Text(coordinator.directory.lastPathComponent).fontWeight(.semibold))
                Spacer()
                Button { coordinator.chooseDirectory() } label: {
                    Text(UXText.text("common.choose"))
                        .fontWeight(.semibold)
                        .padding(.horizontal,14)
                        .frame(height:30)
                        .background(ZirmetoTheme.chipFill,in:RoundedRectangle(cornerRadius:6))
                        .contentShape(RoundedRectangle(cornerRadius:6))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("export-choose-folder")
                .disabled(coordinator.working)
            }.padding(.horizontal,12).padding(.vertical,10)
                .background(ZirmetoTheme.field,in:RoundedRectangle(cornerRadius:10))
                .overlay { RoundedRectangle(cornerRadius:10).stroke(ZirmetoTheme.cardStroke) }
            if let failure = coordinator.failure {
                HStack(alignment:.firstTextBaseline,spacing:10) {
                    Image(systemName:"exclamationmark.triangle.fill").accessibilityHidden(true)
                    Text(UXText.text(failure.line)).fixedSize(horizontal:false,vertical:true)
                        .frame(maxWidth:.infinity,alignment:.leading)
                    if failure.retries {
                        Button(UXText.text("common.tryAgain")) { coordinator.perform() }.disabled(coordinator.working)
                            .accessibilityIdentifier("export-try-again")
                    }
                }.padding(12).foregroundStyle(ZirmetoTheme.warnInk).background(ZirmetoTheme.warnTint,in:RoundedRectangle(cornerRadius:7))
                    .accessibilityElement(children:.contain).accessibilityIdentifier("export-failed")
            }
            HStack(spacing:10) {
                Spacer()
                if coordinator.working { ProgressView().controlSize(.small) }
                Button { coordinator.cancel() } label: {
                    Text(UXText.text("common.cancel"))
                        .fontWeight(.semibold)
                        .padding(.horizontal,18)
                        .frame(height:36)
                        .background(ZirmetoTheme.chipFill,in:RoundedRectangle(cornerRadius:6))
                        .contentShape(RoundedRectangle(cornerRadius:6))
                }
                .keyboardShortcut(.cancelAction)
                .buttonStyle(.plain)
                Button { coordinator.perform() } label: {
                    Text(UXText.text("export.exportButton"))
                        .fontWeight(.semibold)
                        .padding(.horizontal,18)
                        .frame(height:36)
                        .foregroundStyle(ZirmetoTheme.onAccent)
                        .background(ZirmetoTheme.accentStrong,in:RoundedRectangle(cornerRadius:6))
                        .contentShape(RoundedRectangle(cornerRadius:6))
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.plain)
                .disabled(coordinator.working)
                .accessibilityIdentifier("export-confirm")
            }
        }.font(.system(size:13)).padding(26).frame(width:540)
            .centerSheetSurface()
            .accessibilityElement(children:.contain).accessibilityIdentifier("meeting-export-sheet")
    }
    private func option(_ kind: MeetingExportKind) -> some View {
        let titleKey = (kind == .srt || kind == .vtt) ? "export.subtitles.label" : "export.\(kind.catalogName).label"
        let titleText = UXText.text(titleKey)
        let suffix = ".\(kind.suffix(for: meeting))"
        let descriptionKey = kind == .originalAudio ? "export.originalAudio.description" : "export.\(kind.catalogName).description.short"
        return HStack(spacing:14) {
            ExportRadio(selected:coordinator.kind == kind,label:"\(titleText) \(suffix)") { coordinator.kind = kind }.frame(width:20,height:20)
            VStack(alignment:.leading,spacing:3) {
                HStack(spacing:5) {
                    Text(titleText).fontWeight(.semibold)
                    Text(suffix).foregroundStyle(ZirmetoTheme.ink2)
                }
                Text(UXText.text(descriptionKey)).font(.system(size:11.5)).foregroundStyle(ZirmetoTheme.ink2)
            }.frame(maxWidth:.infinity,alignment:.leading)
            if kind == .zirmeto, let bytes = coordinator.estimatedBytes {
                Text(LibraryFormat.size(bytes:bytes,approximate:true)).font(.system(size:11.5)).foregroundStyle(ZirmetoTheme.ink2)
            }
        }.padding(.horizontal,16).frame(minHeight:55)
            .background(coordinator.kind == kind ? ZirmetoTheme.selectedOptionWash : Color.clear)
            .contentShape(Rectangle()).onTapGesture { if !coordinator.working && (kind != .zirmeto || !meeting.audioFiles.isEmpty) { coordinator.kind = kind } }
            .disabled(coordinator.working || (kind == .zirmeto && meeting.audioFiles.isEmpty))
            .accessibilityElement(children:.contain).accessibilityIdentifier("export-\(kind.rawValue)")
    }
    private func template(_ id: String, token: String, value: Text) -> Text {
        let text = UXText.text(id)
        guard let range = text.range(of:"{\(token)}") else { return Text(text) }
        return Text(String(text[..<range.lowerBound])) + value + Text(String(text[range.upperBound...]))
    }
}
private struct ExportRadio: NSViewRepresentable {
    let selected: Bool
    let label: String
    let action: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(action) }
    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(title:"",target:context.coordinator,action:#selector(Coordinator.select))
        button.setButtonType(.radio); button.setAccessibilityLabel(label); return button
    }
    func updateNSView(_ view: NSButton, context: Context) {
        view.state = selected ? .on : .off; view.isEnabled = context.environment.isEnabled; context.coordinator.action = action
    }
    final class Coordinator: NSObject {
        var action: () -> Void
        init(_ action: @escaping () -> Void) { self.action = action }
        @objc func select() { action() }
    }
}
