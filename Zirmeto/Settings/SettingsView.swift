// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import AppKit
import CoreImage
import Observation
import ZirmetoLibrary

enum SettingsTab: String, CaseIterable { case recording, transcription, library, browser, updates
    var title: String {
        UXText.text(self == .recording ? "settings.tab.recording" : self == .transcription ? "settings.tab.transcription" : self == .library ? "settings.tab.library" : self == .browser ? "settings.tab.browserCompanion" : "settings.updates.title")
    }
    var icon: String { self == .recording ? "mic" : self == .transcription ? "text.alignleft" : self == .library ? "folder" : self == .browser ? "macwindow" : "arrow.triangle.2.circlepath" }
}
@MainActor @Observable final class SettingsNavigation {
    static let shared = SettingsNavigation()
    var tab = SettingsTab.recording
    var capturingShortcut = false
    var savedVoices = false
    @ObservationIgnored var open: (() -> Void)? = { ApplicationWindows.preferences(); NSApp.activate(ignoringOtherApps:true) }
}
struct ZirmetoSettingsView: View {
    @State private var navigation = SettingsNavigation.shared
    @State private var companion = CompanionSetup.shared
    var body: some View {
        TabView(selection:$navigation.tab) {
            SettingsRecordingView().tabItem { Label(SettingsTab.recording.title,systemImage:SettingsTab.recording.icon) }.tag(SettingsTab.recording)
            NavigationStack {
                SettingsTranscriptionView().navigationDestination(isPresented:$navigation.savedVoices) { SavedVoicesView() }
            }.tabItem { Label(SettingsTab.transcription.title,systemImage:SettingsTab.transcription.icon) }.tag(SettingsTab.transcription)
            SettingsLibraryView().tabItem { Label(SettingsTab.library.title,systemImage:SettingsTab.library.icon) }.tag(SettingsTab.library)
            SettingsBrowserView().tabItem { Label(SettingsTab.browser.title,systemImage:SettingsTab.browser.icon) }.tag(SettingsTab.browser)
            SettingsUpdatesView().tabItem { Label(SettingsTab.updates.title,systemImage:SettingsTab.updates.icon) }.tag(SettingsTab.updates)
        }.frame(width:700,height:520)
            .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
            .overlay(alignment: .top) {
                Rectangle().fill(ZirmetoTheme.lineSoft).frame(height: 1)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
            .preferredColorScheme(LibraryLaunchContext.screenshotDark ? .dark : (LibraryLaunchContext.current.screenshot ? .light : nil))
            .font(.system(size:13)).accessibilityLabel(UXText.text("settings.pages.a11y"))
            .background(SettingsWindowChrome(tab: navigation.tab))
            .sheet(isPresented:Binding(get:{ companion.presenter == .settings },set:{ if !$0 { companion.close() } })) {
                CompanionSetupView()
            }
            .overlay(alignment:.bottom) { TransferStatusBanner() }
    }
}
private struct SettingsUpdatesView: View {
    @State private var updates = ApplicationUpdates.shared
    var body: some View {
        SettingsPage(footnote: "settings.updates.privacy") {
            SettingsGroup("settings.updates.title") {
                HStack(alignment:.center,spacing:10) {
                    Text(UXText.text("settings.updates.automatic.phase2"))
                    Spacer()
                    Toggle(UXText.text("settings.updates.automatic.phase2"),isOn:$updates.automaticChecks)
                        .labelsHidden().toggleStyle(.switch).inkSwitch(isOn: updates.automaticChecks).disabled(!updates.available)
                        .accessibilityIdentifier("settings-automatic-updates")
                }.padding(10).frame(minHeight:40)
                Divider().padding(.horizontal,10)
                HStack(alignment:.center,spacing:10) {
                    HStack(alignment:.firstTextBaseline,spacing:8) {
                        Text(UXText.text("about.nameVersion",["version":AboutPanel.version]))
                        if updates.isUpToDate {
                            Text(UXText.text("settings.updates.upToDate"))
                                .font(.system(size:11.5)).foregroundStyle(ZirmetoTheme.ink2)
                        }
                    }
                    Spacer()
                    Button(UXText.text("settings.updates.checkNow")) { updates.checkForUpdates() }
                        .disabled(!updates.canCheckForUpdates).accessibilityIdentifier("settings-check-updates")
                }.padding(10).frame(minHeight:40)
            }
        }
    }
}
private struct SettingsRecordingView: View {
    @AppStorage("ZirmetoSkipRecordFirst",store:RecordingPreferences.defaults) private var skipFirst = false
    @AppStorage("ZirmetoShowMenuBar",store:RecordingPreferences.defaults) private var showMenuBar = true
    @State private var shortcut = RecordingRuntime.shared.shortcut
    @State private var navigation = SettingsNavigation.shared
    @State private var test = TestRecordingController.shared
    @State private var captures = CaptureCollection.shared
    @State private var setup = CompanionSetup.shared
    private var autoRecordAvailable: Bool { captures.connected || captures.autoRecord }
    var body: some View {
        SettingsPage {
            SettingsGroup("settings.recording.group.starting") {
                HStack(alignment:.center,spacing:10) {
                    Text(UXText.text("settings.recording.shortcut.title"))
                    Spacer()
                    Text(shortcut.choice.glyph)
                        .font(.system(size:12,weight:.semibold,design:.monospaced))
                        .padding(.horizontal,7).padding(.vertical,2)
                        .background(ZirmetoTheme.ink.opacity(0.07),in:RoundedRectangle(cornerRadius:5))
                        .fixedSize().accessibilityIdentifier("settings-shortcut")
                    Button(UXText.text("settings.recording.changeShortcut")) { navigation.capturingShortcut = true }
                        .accessibilityIdentifier("settings-change-shortcut")
                }.padding(10).frame(minHeight:40)
                Divider().padding(.horizontal,10)
                HStack(alignment:.top,spacing:10) {
                    SettingsDescription("settings.recording.firstRecord.title", "settings.recording.firstRecord.subtitle").accessibilityHidden(true)
                    Spacer()
                    Toggle(UXText.text("settings.recording.firstRecord.title"),isOn:Binding(get:{ !skipFirst },set:{ skipFirst = !$0 }))
                        .labelsHidden().toggleStyle(.switch).inkSwitch(isOn: !skipFirst).accessibilityIdentifier("settings-explain-recording")
                }.padding(10).frame(minHeight:40)
            }
            SettingsGroup("settings.recording.group.browser", headerTrailing: {
                if captures.connected {
                    HStack(spacing:6) {
                        Circle().fill(ZirmetoTheme.success).frame(width:7,height:7).accessibilityHidden(true)
                        Text(setup.connectedStatusText)
                    }
                    .font(.system(size:12)).foregroundStyle(ZirmetoTheme.ink2)
                    .accessibilityIdentifier("settings-recording-browser-status")
                } else {
                    HStack(spacing:4) {
                        Text(UXText.text("settings.recording.group.browser.subtitle"))
                            .foregroundStyle(ZirmetoTheme.ink2)
                        Text("·").foregroundStyle(ZirmetoTheme.ink2).accessibilityHidden(true)
                        Button(UXText.text("settings.recording.browser.setUp")) { navigation.tab = .browser }
                            .buttonStyle(.plain)
                            .foregroundStyle(ZirmetoTheme.accentInk)
                            .fontWeight(.medium)
                            .underline()
                            .accessibilityIdentifier("settings-browser-set-up")
                    }
                    .font(.system(size:12))
                    .accessibilityIdentifier("settings-recording-browser-status")
                }
            }) {
                HStack(alignment:.top,spacing:10) {
                    VStack(alignment:.leading,spacing:2) {
                        Text(UXText.text("settings.recording.autoRecord.title"))
                            .opacity(autoRecordAvailable ? 1 : 0.55)
                        Text(UXText.text("settings.recording.autoRecord.subtitleShort"))
                            .font(.system(size:11.5)).foregroundStyle(ZirmetoTheme.ink2)
                            .fixedSize(horizontal:false,vertical:true)
                            .opacity(autoRecordAvailable ? 1 : 0.55)
                        Toggle(UXText.text("settings.general.menuBar"),isOn:$showMenuBar)
                            .toggleStyle(.checkbox)
                            .disabled(!captures.autoRecord)
                            .padding(.top,8)
                            .accessibilityIdentifier("settings-show-menu-bar")
                    }
                    Spacer()
                    Toggle(UXText.text("settings.recording.autoRecord.title"),isOn:Binding(get:{ captures.autoRecord },set:{ enabled in
                        Task { do { try await captures.setAutoRecord(enabled) } catch { NSApp.presentError(error) } }
                    })).labelsHidden().toggleStyle(.switch).inkSwitch(isOn: captures.autoRecord)
                        .disabled(!autoRecordAvailable)
                        .accessibilityIdentifier("settings-auto-record")
                }.padding(10).frame(minHeight:40)
            }
            HStack(alignment:.center,spacing:10) {
                VStack(alignment:.leading,spacing:2) {
                    Text(UXText.text("test.action")).fontWeight(.semibold)
                    Text(UXText.text("settings.recording.test.descriptionShort"))
                        .font(.system(size:12)).foregroundStyle(ZirmetoTheme.ink2)
                        .fixedSize(horizontal:false,vertical:true)
                }
                Spacer()
                Button(UXText.text("settings.recording.test.button")) { test.presented = true }
                    .disabled(!test.canStart).accessibilityIdentifier("settings-test-recording")
            }.padding(.leading,4).padding(.trailing,11)
        }.sheet(isPresented:$test.presented) { TestRecordingView() }
        .sheet(isPresented:$navigation.capturingShortcut) {
            VStack(alignment:.leading,spacing:18) {
                Text(UXText.text("settings.recording.shortcut.title")).font(.system(size:17,weight:.bold))
                ShortcutCaptureView { candidate in
                    let code = shortcut.change(to:candidate)
                    if code == noErr { navigation.capturingShortcut = false }
                    else { NSApp.presentError(NSError(domain:NSOSStatusErrorDomain,code:Int(code))) }
                } cancel:{ navigation.capturingShortcut = false }
                    .frame(height:60).background(ZirmetoTheme.chipFill,in:RoundedRectangle(cornerRadius:8))
                    .overlay { Text(shortcut.choice.glyph).font(.system(size:20,design:.monospaced)).foregroundStyle(ZirmetoTheme.ink2).allowsHitTesting(false) }
                    .accessibilityLabel(UXText.text("settings.recording.shortcut.title"))
                HStack { Spacer(); Button(UXText.text("common.cancel")) { navigation.capturingShortcut = false }.keyboardShortcut(.cancelAction) }
            }.padding(26).frame(width:440)
        }
    }
}
private struct SettingsLibraryView: View {
    @State private var location = LibraryLocationModel.shared
    @State private var move = LibraryMoveCoordinator.shared
    @State private var stats: String?
    @State private var bulkExporter = BulkZipExportCoordinator.shared
    var body: some View {
        SettingsPage {
            SettingsGroup("settings.library.folder.title",
                          subtitle:"settings.library.folder.descriptionShort",
                          caption:"settings.library.deleted.caption") {
                VStack(alignment:.leading,spacing:10) {
                    HStack(alignment:.top,spacing:10) {
                        VStack(alignment:.leading,spacing:2) {
                            Text(LibraryStore.shared.context.screenshot ? LibraryLocationModel.display(LibraryLocation.standardRoot) : location.displayPath)
                                .textSelection(.enabled).accessibilityIdentifier("settings-library-path")
                            if let stats {
                                Text(stats).font(.system(size:11.5)).foregroundStyle(ZirmetoTheme.ink2)
                                    .accessibilityIdentifier("settings-library-stats")
                            }
                        }
                        Spacer()
                        HStack(spacing:8) {
                            Button(UXText.text("settings.library.show")) {
                                let root = location.roots[0]
                                Task {
                                    do {
                                        try await Task.detached(priority:.utility) {
                                            if root == LibraryLocation.standardRoot && !FileManager.default.fileExists(atPath:LibraryLocation.standardFile.path) {
                                                try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
                                            } else {
                                                guard try root.resourceValues(forKeys:[.isDirectoryKey]).isDirectory == true else { throw POSIXError(.ENOENT) }
                                            }
                                        }.value
                                        NSWorkspace.shared.activateFileViewerSelecting([root])
                                    } catch { NSApp.presentError(error) }
                                }
                            }
                            Button(UXText.text("settings.library.move")) { move.choose(parent:NSApp.keyWindow) }
                                .disabled(!move.canChoose).accessibilityIdentifier("settings-move-library")
                        }
                    }
                    ForEach(location.location.otherFolders(), id: \.path) { url in
                        HStack {
                            Text(LibraryLocationModel.display(url)).textSelection(.enabled)
                            Spacer()
                            Button(UXText.text("settings.library.show")) { NSWorkspace.shared.open(url) }
                        }
                    }
                    if move.busy {
                        HStack(spacing:6) {
                            ProgressView().controlSize(.small)
                            Text(UXText.text("settings.library.move.moving")).font(.system(size:11.5)).foregroundStyle(ZirmetoTheme.ink2)
                        }
                    }
                    if let problem = location.problem {
                        Text(problem).font(.system(size:11.5)).foregroundStyle(ZirmetoTheme.warnInk).fixedSize(horizontal:false,vertical:true)
                    }
                    if !move.busy, move.waitingCount > 0 {
                        Text(UXText.text("settings.library.move.waiting",["n":String(move.waitingCount)]))
                            .font(.system(size:11.5)).foregroundStyle(ZirmetoTheme.ink2).fixedSize(horizontal:false,vertical:true)
                    }
                    ForEach(move.failures) { group in
                        VStack(alignment:.leading,spacing:8) {
                            Text(UXText.text("settings.library.move.failed",["n":String(group.names.count),"folder":LibraryLocationModel.display(group.root)]))
                                .font(.system(size:11.5)).foregroundStyle(ZirmetoTheme.warnInk).fixedSize(horizontal:false,vertical:true)
                            Button(UXText.text("common.tryAgain")) { move.retry(root:group.root) }
                                .disabled(move.busy).accessibilityIdentifier("settings-retry-move")
                        }
                    }
                }.padding(10).frame(minHeight:40,alignment:.leading)
            }
            SettingsGroup("settings.library.group.keepingCopy",
                          caption:"settings.library.backUp.caption") {
                HStack(alignment:.top,spacing:10) {
                    SettingsDescription("settings.library.zip.title", "settings.library.zip.subtitle")
                    Spacer()
                    Button(UXText.text("common.exportEllipsis")) { bulkExporter.exportAll() }
                        .disabled(!bulkExporter.canExportAll).accessibilityIdentifier("settings-export-all-zip")
                }.padding(10).frame(minHeight:40)
            }
        }.task(id: LibraryStore.shared.revision) {
            let revision = LibraryStore.shared.revision
            let folders = LibraryStore.shared.meetings.map(\.folder)
            let worker = Task.detached(priority:.utility) { () -> Int64? in
                var total: Int64 = 0
                for folder in folders {
                    guard let files = FileManager.default.enumerator(at:folder,includingPropertiesForKeys:[.isRegularFileKey,.fileSizeKey,.isSymbolicLinkKey]) else { return nil }
                    for case let file as URL in files {
                        guard !Task.isCancelled else { return nil }
                        if let values = try? file.resourceValues(forKeys:[.isRegularFileKey,.fileSizeKey,.isSymbolicLinkKey]), values.isRegularFile == true, values.isSymbolicLink != true {
                            total += Int64(values.fileSize ?? 0)
                        }
                    }
                }
                return total
            }
            let bytes = await withTaskCancellationHandler(operation:{ await worker.value },onCancel:{ worker.cancel() })
            guard !Task.isCancelled else { return }
            stats = bytes.map { UXText.text("settings.library.stats",["meetings":UXText.text("library.meetingCount",["n":String(folders.count)]),"size":LibraryFormat.size(bytes:$0)]) }
            #if DEBUG
            SettingsRenderReadiness.shared.libraryRevision = revision
            #endif
        }
    }
}
private struct SettingsBrowserView: View {
    @State private var setup = CompanionSetup.shared
    @State private var captures = CaptureCollection.shared
    @State private var showingRemoveHowTo = false
    private var statusText: String {
        if captures.connected { return setup.connectedStatusText }
        if !captures.needsUpdate && !setup.working && !setup.failed && !setup.noBrowser {
            return UXText.text("settings.browser.status.notSetUp")
        }
        return setup.stateLine
    }
    private var addButtonLabel: String {
        if CompanionSetup.storeListingPublic, !setup.selectedBrowserName.isEmpty {
            return UXText.text("companion.addTo",["browser":setup.selectedBrowserName])
        }
        return setup.addLabel
    }
    private var hasHealthNotices: Bool {
        captures.companionHealth.peers.contains { peer in
            let outdated = CompanionSetup.bundledCompanionVersion.map { peer.diagnostics.isOlder(than:$0) } ?? false
            return peer.diagnostics.filesMissing || outdated || !peer.supportsMultiStream || !peer.reloadTabs.isEmpty || peer.automaticUnverified
        }
    }
    var body: some View {
        SettingsPage(footnote: "companion.privacy.folder") {
            SettingsGroup("settings.browser.heading", subtitle:"settings.browser.body") {
                VStack(alignment:.leading,spacing:0) {
                    HStack(alignment:.top,spacing:10) {
                        VStack(alignment:.leading,spacing:2) {
                            HStack(spacing:7) {
                                Circle()
                                    .fill(captures.connected ? ZirmetoTheme.success : ZirmetoTheme.error)
                                    .frame(width:8,height:8)
                                    .accessibilityHidden(true)
                                Text(statusText)
                                    .fixedSize(horizontal:false,vertical:true)
                                    .accessibilityIdentifier("settings-browser-status")
                            }
                            Text(UXText.text("companion.worksWith"))
                                .font(.system(size:11.5)).foregroundStyle(ZirmetoTheme.ink2)
                                .fixedSize(horizontal:false,vertical:true)
                        }
                        Spacer(minLength:8)
                        if captures.connected {
                            Button(UXText.text("settings.browser.remove")) {
                                setup.openExtensionsPageForConnectedBrowser()
                                showingRemoveHowTo = true
                            }.accessibilityIdentifier("settings-remove-companion")
                        } else if setup.failed {
                            Button(UXText.text("common.tryAgain")) { setup.trigger() }
                                .accessibilityIdentifier("browser-try-again")
                        } else if !setup.working || setup.noBrowser {
                            Button(addButtonLabel) { setup.add(from:.settings) }
                                .disabled(!setup.canAdd)
                                .accessibilityIdentifier("browser-add")
                        }
                    }
                    if hasHealthNotices {
                        BrowserCompanionHealthView(presenter:.settings).padding(.top,10)
                    }
                }.padding(10).frame(minHeight:40,alignment:.leading)
            }
        }.sheet(isPresented:$showingRemoveHowTo) {
            VStack(alignment:.leading,spacing:16) {
                Text(UXText.text("settings.tab.browserCompanion")).font(.system(size:17,weight:.bold))
                // Provisional draft string (D107): kept in one place so copy updates are trivial.
                Text(UXText.text("settings.browser.remove.howTo"))
                    .foregroundStyle(ZirmetoTheme.ink2)
                    .fixedSize(horizontal:false,vertical:true)
                    .accessibilityIdentifier("settings-remove-companion-howto")
                if let copied = setup.copiedNotice {
                    Text(copied).font(.system(size:11.5)).foregroundStyle(ZirmetoTheme.ink2)
                        .fixedSize(horizontal:false,vertical:true)
                }
                HStack {
                    Spacer()
                    Button(UXText.text("common.done")) { showingRemoveHowTo = false }
                        .inkProminentButton().keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("settings-remove-companion-done")
                }
            }.padding(24).frame(width:420)
        }
    }
}

private struct SettingsTranscriptionView: View {
    @State private var voicePreferences = VoicePreferences.shared
    @State private var models = SpeechModelController.shared
    @State private var localLLM = LocalLLMModelController.shared
    @State private var downloadBytes: Int64 = 0
    @State private var installedBytes: Int64 = 0
    @State private var cohereDownloadBytes: Int64 = 0
    @State private var cohereInstalledBytes: Int64 = 0
    var body: some View {
        SettingsPage(footnote: "settings.transcription.footnote") {
            VStack(alignment:.leading,spacing:0) {
                VStack(alignment:.leading,spacing:4) {
                    Text(UXText.text("settings.transcription.speech.heading")).fontWeight(.semibold)
                    Text(UXText.text("models.keepTranscript"))
                        .font(.system(size:12)).foregroundStyle(ZirmetoTheme.ink2)
                        .fixedSize(horizontal:false,vertical:true)
                    Text(UXText.mac("setup.noAutoRouting"))
                        .font(.system(size:11.5)).foregroundStyle(ZirmetoTheme.ink3)
                        .fixedSize(horizontal:false,vertical:true)
                }.padding(.horizontal,4).padding(.bottom,10)
                DefaultSpeechSetupView(inSettings:true, bottomPadding:12)
                ParakeetDefaultNotice(bottomPadding:12)
                VStack(spacing:0) {
                    HStack(alignment:.top,spacing:12) {
                        SpeechRadio(selected:models.usesCohereNano,label:UXText.text("models.cohereNano.name")) { models.choose(.cohereNano) }
                            .frame(width:15,height:15).padding(.top,1).disabled(!models.cohereDownloaded)
                            .accessibilityIdentifier("settings-cohere-radio")
                        VStack(alignment:.leading,spacing:2) {
                            HStack(alignment:.firstTextBaseline,spacing:6) {
                                Text(UXText.text("models.cohereNano.name")).fontWeight(.semibold)
                                if !models.cohereDownloaded {
                                    Text(UXText.text("format.size.download",["size":LibraryFormat.size(bytes:cohereDownloadBytes)]))
                                        .font(.system(size:11.5)).foregroundStyle(ZirmetoTheme.ink2)
                                }
                            }
                            Text(UXText.text("models.cohereNano.description.short"))
                                .font(.system(size:11.5)).foregroundStyle(ZirmetoTheme.ink2)
                                .fixedSize(horizontal:false,vertical:true)
                            Text(UXText.text("models.cohereNano.tradeoffNote"))
                                .font(.system(size:11)).foregroundStyle(ZirmetoTheme.ink2)
                                .fixedSize(horizontal:false,vertical:true)
                                .padding(.top,2)
                                .accessibilityIdentifier("settings-cohere-tradeoff")
                            if let progress = models.cohereProgress {
                                ProgressView(value:progress).transferProgressBar().accessibilityLabel(UXText.text("models.downloading.a11y",["model":UXText.text("models.cohereNano.name")]))
                                Text(UXText.text("models.status.downloading",["percent":String(Int(progress * 100))])).font(.system(size:11)).foregroundStyle(ZirmetoTheme.ink2)
                            } else if models.cohereDownloaded {
                                Text(UXText.text(models.usesCohereNano ? "models.status.inUse" : "models.status.downloaded"))
                                    .font(.system(size:11.5,weight:.medium)).foregroundStyle(models.usesCohereNano ? ZirmetoTheme.success : ZirmetoTheme.ink2)
                            }
                        }
                        Spacer(minLength:4)
                        if models.cohereProgress != nil {
                            Button(UXText.text("common.cancel")) { models.cancelCohereDownload() }.accessibilityIdentifier("settings-cancel-cohere")
                        } else if models.cohereDownloaded {
                            Button(UXText.text("models.remove")) { models.requestCohereRemoval() }
                                .buttonStyle(.borderless)
                                .font(.system(size:12))
                                .foregroundStyle(ZirmetoTheme.ink2)
                                .padding(.top,2)
                                .disabled(!models.canRemoveCohere)
                                .accessibilityIdentifier("settings-remove-cohere")
                        } else {
                            Button(UXText.text(models.cohereFailedDownload ? "common.retry" : "models.download")) { models.downloadCohereNano() }
                                .disabled(models.cohereBusy || models.setupBusy).accessibilityIdentifier("settings-download-cohere")
                        }
                    }.padding(.horizontal,12).padding(.vertical,10).frame(maxWidth:.infinity,alignment:.leading)
                        .accessibilityElement(children:.contain).accessibilityIdentifier("settings-cohere-row")
                    Divider().padding(.horizontal,10)
                    HStack(alignment:.top,spacing:12) {
                        SpeechRadio(selected:models.usesParakeet,label:UXText.text("models.parakeetUltra.name")) { models.choose(.parakeet) }
                            .frame(width:15,height:15).padding(.top,1).disabled(!models.downloaded)
                            .accessibilityIdentifier("settings-parakeet-radio")
                        VStack(alignment:.leading,spacing:2) {
                            HStack(alignment:.firstTextBaseline,spacing:6) {
                                Text(UXText.text("models.parakeetUltra.name")).fontWeight(.semibold)
                                if !models.downloaded {
                                    Text(UXText.text("format.size.download",["size":LibraryFormat.size(bytes:downloadBytes)]))
                                        .font(.system(size:11.5)).foregroundStyle(ZirmetoTheme.ink2)
                                }
                            }
                            Text(UXText.text("models.parakeetUltra.description.short"))
                                .font(.system(size:11.5)).foregroundStyle(ZirmetoTheme.ink2)
                                .fixedSize(horizontal:false,vertical:true)
                            if let progress = models.progress {
                                ProgressView(value:progress).transferProgressBar().accessibilityLabel(UXText.text("models.downloading.a11y",["model":UXText.text("models.parakeetUltra.name")]))
                                Text(UXText.text("models.status.downloading",["percent":String(Int(progress * 100))])).font(.system(size:11)).foregroundStyle(ZirmetoTheme.ink2)
                            } else if models.downloaded {
                                Text(UXText.text(models.usesParakeet ? "models.status.inUse" : "models.status.downloaded"))
                                    .font(.system(size:11.5,weight:.medium)).foregroundStyle(models.usesParakeet ? ZirmetoTheme.success : ZirmetoTheme.ink2)
                            }
                        }
                        Spacer(minLength:4)
                        if models.progress != nil {
                            Button(UXText.text("common.cancel")) { models.cancelDownload() }.accessibilityIdentifier("settings-cancel-model")
                        } else if models.downloaded {
                            Button(UXText.text("models.remove")) { models.requestRemoval() }
                                .buttonStyle(.borderless)
                                .font(.system(size:12))
                                .foregroundStyle(ZirmetoTheme.ink2)
                                .padding(.top,2)
                                .disabled(!models.canRemove)
                                .accessibilityIdentifier("settings-remove-parakeet")
                        } else {
                            Button(UXText.text(models.failedDownload ? "common.retry" : "models.download")) { models.download() }
                                .disabled(models.busy || models.setupBusy).accessibilityIdentifier("settings-download-parakeet")
                        }
                    }.padding(.horizontal,12).padding(.vertical,10).frame(maxWidth:.infinity,alignment:.leading)
                        .accessibilityElement(children:.contain).accessibilityIdentifier("settings-parakeet-row")
                }.background(ZirmetoTheme.surface,in:RoundedRectangle(cornerRadius:10))
                    .clipShape(RoundedRectangle(cornerRadius:10))
                    .overlay(RoundedRectangle(cornerRadius:10).stroke(ZirmetoTheme.lineSoft,lineWidth:1))
                if let message = models.message {
                    Text(message).font(.system(size:12)).foregroundStyle((models.failedDownload || models.cohereFailedDownload) ? ZirmetoTheme.warnInk : ZirmetoTheme.ink2)
                        .fixedSize(horizontal:false,vertical:true).padding(.top,6).padding(.horizontal,4)
                        .accessibilityIdentifier("settings-model-message")
                }
            }.accessibilityElement(children:.contain).accessibilityLabel(UXText.text("settings.transcription.speech.a11y"))
                .accessibilityIdentifier(models.recommendationReady ? "settings-speech-models-ready" : "settings-speech-models-loading")
            SettingsGroup("search.title") {
                SemanticModelRow().padding(10).frame(minHeight:40)
            }
            if localLLM.hasAnyApprovedSummaryPin || localLLM.hasAnyInstalledModel {
                LocalLLMSettingsSection()
            }
            SettingsGroup("common.speakers", subtitle:"settings.transcription.speakers.description") {
                DiarizationModelRow().padding(10).frame(minHeight:40)
                Divider().padding(.horizontal,10)
                SavedVoiceModelRow().padding(10).frame(minHeight:40)
                Divider().padding(.horizontal,10)
                HStack(alignment:.top,spacing:10) {
                    SettingsDescription("voices.rememberDefault.title", "voices.rememberDefault.subtitle").accessibilityHidden(true)
                    Spacer()
                    Toggle(UXText.text("voices.rememberDefault.title"),isOn:$voicePreferences.remember)
                        .labelsHidden().toggleStyle(.switch).inkSwitch(isOn: voicePreferences.remember).accessibilityIdentifier("settings-remember-voices")
                }.padding(10).frame(minHeight:40)
                Divider().padding(.horizontal,10)
                SavedVoicesSettingsRow().padding(10).frame(minHeight:40)
            }
        }.task {
            (downloadBytes, installedBytes, cohereDownloadBytes, cohereInstalledBytes) = await Task.detached(priority:.utility) {
                (
                    SpeechModelController.downloadBytes,
                    SpeechModelController.installedBytes,
                    SpeechModelController.cohereDownloadBytes,
                    SpeechModelController.cohereInstalledBytes
                )
            }.value
            await models.refresh()
            await DiarizationModelController.shared.refresh()
            await SavedVoicesController.shared.refresh()
            await SemanticModelController.shared.refresh()
            await LocalLLMModelController.shared.refresh()
            #if DEBUG
            SettingsRenderReadiness.shared.transcription = true
            #endif
        }
        .alert(
            UXText.text("confirm.removeModel.title",["model":UXText.text("models.parakeetUltra.name")]),
            isPresented:$models.confirmingRemoval
        ) {
            Button(UXText.text("confirm.removeModel.primary"),role:.destructive) { models.confirmRemoval() }
            Button(UXText.text("common.cancel"),role:.cancel) { models.cancelRemoval() }
                .keyboardShortcut(.defaultAction)
        } message: {
            Text(UXText.text("confirm.removeModel.body",["size":LibraryFormat.size(bytes:installedBytes)]))
        }
        .alert(
            UXText.text("confirm.removeModel.title",["model":UXText.text("models.cohereNano.name")]),
            isPresented:$models.confirmingCohereRemoval
        ) {
            Button(UXText.text("confirm.removeModel.primary"),role:.destructive) { models.confirmCohereRemoval() }
            Button(UXText.text("common.cancel"),role:.cancel) { models.cancelCohereRemoval() }
                .keyboardShortcut(.defaultAction)
        } message: {
            Text(UXText.text("confirm.removeModel.body",["size":LibraryFormat.size(bytes:cohereInstalledBytes)]))
        }
    }
}
private struct SettingsPage<Content: View>: View {
    let footnote: String?
    @ViewBuilder let content: Content
    init(footnote: String? = nil, @ViewBuilder content: () -> Content) {
        self.footnote = footnote
        self.content = content()
    }
    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(alignment:.leading,spacing:24) {
                    content
                    if let footnote {
                        Spacer(minLength:0)
                        SettingsPrivacyFootnote(footnote)
                    }
                }
                .padding(.horizontal,28).padding(.vertical,20)
                .frame(maxWidth:.infinity,minHeight:proxy.size.height,alignment:.topLeading)
            }
        }.background(ZirmetoTheme.windowGround)
    }
}
private struct SettingsPrivacyFootnote: View {
    let key: String
    init(_ key: String) { self.key = key }
    var body: some View {
        HStack(spacing:6) {
            Image(systemName:"lock")
                .font(.system(size:12,weight:.medium))
                .foregroundStyle(ZirmetoTheme.accentInk)
                .accessibilityHidden(true)
            Text(UXText.text(key, ["folder": LibraryLocationModel.shared.displayPath]))
                .font(.system(size:12))
                .foregroundStyle(ZirmetoTheme.ink2)
                .fixedSize(horizontal:false,vertical:true)
        }
        .frame(maxWidth:.infinity,alignment:.center)
        .padding(.bottom,6)
        .accessibilityIdentifier("settings-privacy-footnote")
    }
}
private struct ShortcutCaptureView: NSViewRepresentable {
    let receive: (RecordingHotKey) -> Void
    let cancel: () -> Void
    func makeNSView(context: Context) -> Capture {
        let view = Capture(); view.receive = receive; view.cancel = cancel
        DispatchQueue.main.async { view.window?.makeFirstResponder(view) }; return view
    }
    func updateNSView(_ view: Capture, context: Context) { view.receive = receive; view.cancel = cancel }
    final class Capture: NSView {
        var receive: ((RecordingHotKey) -> Void)?; var cancel: (() -> Void)?
        override var acceptsFirstResponder: Bool { true }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard window?.firstResponder === self else { return false }; keyDown(with:event); return true
        }
        override func keyDown(with event: NSEvent) {
            if event.keyCode == 53 { cancel?(); return }
            guard let choice = RecordingHotKey(event:event) else { NSSound.beep(); return }
            receive?(choice)
        }
    }
}

private struct SpeechRadio: View {
    @Environment(\.isEnabled) private var isEnabled
    let selected: Bool
    let label: String
    let action: () -> Void

    var body: some View {
        SpeechRadioControl(selected: selected, label: label, action: action)
            .overlay {
                if selected {
                    Circle().fill(ZirmetoTheme.ink)
                        .overlay {
                            Circle().fill(ZirmetoTheme.onAccent).frame(width: 6, height: 6)
                        }
                        .opacity(isEnabled ? 1 : 0.45)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}

private struct SpeechRadioControl: NSViewRepresentable {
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

private struct SettingsWindowChrome: NSViewRepresentable {
    let tab: SettingsTab

    func makeNSView(context: Context) -> ChromeView {
        let view = ChromeView()
        view.selectedTab = tab
        return view
    }

    func updateNSView(_ view: ChromeView, context: Context) {
        view.selectedTab = tab
        view.applyNowAndNextTurn()
    }

    final class ChromeView: NSView {
        var selectedTab: SettingsTab = .recording
        private var toolbarObservation: NSKeyValueObservation?
        private var windowObservers: [NSObjectProtocol] = []
        private weak var observedWindow: NSWindow?

        deinit { tearDownObservers() }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if newWindow == nil { tearDownObservers() }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attachIfNeeded()
            applyNowAndNextTurn()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            applyToolbarInk()
        }

        private func tearDownObservers() {
            toolbarObservation?.invalidate()
            toolbarObservation = nil
            for token in windowObservers {
                NotificationCenter.default.removeObserver(token)
            }
            windowObservers.removeAll()
            observedWindow = nil
        }

        private func attachIfNeeded() {
            guard let window else { tearDownObservers(); return }
            if observedWindow !== window {
                tearDownObservers()
                observedWindow = window
                window.title = UXText.text("settings.title")
                window.setAccessibilityIdentifier("zirmeto-settings-window")
                window.backgroundColor = ZirmetoTokens.ns.ground
                window.titlebarAppearsTransparent = true
                window.titlebarSeparatorStyle = .none
                if let toolbar = window.toolbar {
                    toolbarObservation = toolbar.observe(\.selectedItemIdentifier, options: [.new]) { [weak self] _, _ in
                        Task { @MainActor [weak self] in self?.applyNowAndNextTurn() }
                    }
                }
                for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
                    let token = NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                        Task { @MainActor [weak self] in self?.applyToolbarInk() }
                    }
                    windowObservers.append(token)
                }
                #if DEBUG
                SettingsFixture.prepare(window)
                #endif
            }
        }

        func applyNowAndNextTurn() {
            attachIfNeeded()
            applyToolbarInk()
            DispatchQueue.main.async { [weak self] in
                self?.applyToolbarInk()
            }
        }

        private func applyToolbarInk() {
            guard let window else { return }
            let settingsTitle = UXText.text("settings.title")
            if window.title != settingsTitle {
                window.title = settingsTitle
            }
            if window.backgroundColor != ZirmetoTokens.ns.ground {
                window.backgroundColor = ZirmetoTokens.ns.ground
            }
            if !window.titlebarAppearsTransparent {
                window.titlebarAppearsTransparent = true
            }
            if window.titlebarSeparatorStyle != .none {
                window.titlebarSeparatorStyle = .none
            }
            let dark = window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            guard let filter = Self.inkTintFilter(dark: dark),
                  let themeFrame = window.contentView?.superview else { return }
            Self.applyToolbarItemFilters(in: themeFrame, selectedTitle: selectedTab.title, filter: filter)
        }

        private static let linearSRGBSpace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB).flatMap(NSColorSpace.init(cgColorSpace:))

        private static func inkTintFilter(dark: Bool) -> CIFilter? {
            let ink = ZirmetoTokens.inkEntry.resolvedNSColor(dark: dark)
            guard let linearSRGBSpace,
                  let linear = ink.usingColorSpace(linearSRGBSpace),
                  let filter = CIFilter(name: "CIColorMatrix") else { return nil }
            filter.setValue(CIVector(x: 0, y: 0, z: 0, w: 0), forKey: "inputRVector")
            filter.setValue(CIVector(x: 0, y: 0, z: 0, w: 0), forKey: "inputGVector")
            filter.setValue(CIVector(x: 0, y: 0, z: 0, w: 0), forKey: "inputBVector")
            filter.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputAVector")
            filter.setValue(CIVector(x: linear.redComponent, y: linear.greenComponent, z: linear.blueComponent, w: 0), forKey: "inputBiasVector")
            return filter
        }

        private static func applyToolbarItemFilters(in root: NSView, selectedTitle: String, filter: CIFilter) {
            var viewers: [NSView] = []
            collectItemViewers(in: root, into: &viewers)
            let anyButtonSelected = viewers.contains { hasSelectedButton(in: $0) }
            for viewer in viewers {
                let isSelected = anyButtonSelected ? hasSelectedButton(in: viewer) : hasLabelTitle(selectedTitle, in: viewer)
                applyFilterToForegroundControls(in: viewer, filter: isSelected ? filter : nil)
            }
        }

        private static func collectItemViewers(in view: NSView, into result: inout [NSView]) {
            let name = String(describing: type(of: view))
            if name.contains("ToolbarItemViewer") && !name.contains("Label") {
                result.append(view)
                return
            }
            for sub in view.subviews { collectItemViewers(in: sub, into: &result) }
        }

        private static func hasSelectedButton(in view: NSView) -> Bool {
            if let button = view as? NSButton, button.state == .on { return true }
            return view.subviews.contains { hasSelectedButton(in: $0) }
        }

        private static func hasLabelTitle(_ title: String, in view: NSView) -> Bool {
            if let control = view as? NSControl, let cell = control.cell as? NSButtonCell, cell.title == title {
                return true
            }
            if let field = view as? NSTextField, field.stringValue == title { return true }
            return view.subviews.contains { hasLabelTitle(title, in: $0) }
        }

        private static func applyFilterToForegroundControls(in view: NSView, filter: CIFilter?) {
            let name = String(describing: type(of: view))
            if view is NSButton || name.contains("LabelView") || view is NSTextField {
                view.wantsLayer = true
                view.layerUsesCoreImageFilters = true
                view.contentFilters = filter.map { [$0] } ?? []
                return
            }
            for sub in view.subviews { applyFilterToForegroundControls(in: sub, filter: filter) }
        }
    }
}

struct SettingsDescription: View {
    let title: String, subtitle: String
    init(_ title: String, _ subtitle: String) { self.title = title; self.subtitle = subtitle }
    var body: some View {
        VStack(alignment:.leading,spacing:2) {
            Text(UXText.text(title))
            Text(UXText.text(subtitle)).font(.system(size:11.5)).foregroundStyle(ZirmetoTheme.ink2)
                .fixedSize(horizontal:false,vertical:true)
        }
    }
}
struct SettingsGroup<HeaderTrailing: View, Content: View>: View {
    let title: String
    let subtitle: String?
    let caption: String?
    @ViewBuilder let headerTrailing: HeaderTrailing
    @ViewBuilder let content: Content
    init(_ title: String,
         subtitle: String? = nil,
         caption: String? = nil,
         @ViewBuilder headerTrailing: () -> HeaderTrailing,
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.caption = caption
        self.headerTrailing = headerTrailing()
        self.content = content()
    }
    var body: some View {
        VStack(alignment:.leading,spacing:0) {
            VStack(alignment:.leading,spacing:4) {
                HStack(alignment:.firstTextBaseline,spacing:12) {
                    Text(UXText.text(title)).fontWeight(.semibold)
                    Spacer()
                    headerTrailing
                }
                if let subtitle {
                    Text(UXText.text(subtitle))
                        .font(.system(size:12)).foregroundStyle(ZirmetoTheme.ink2)
                        .fixedSize(horizontal:false,vertical:true)
                }
            }.padding(.horizontal,4).padding(.bottom,10)
            VStack(alignment:.leading,spacing:0) { content }
                .frame(maxWidth:.infinity,alignment:.leading)
                .background(ZirmetoTheme.surface,in:RoundedRectangle(cornerRadius:10))
                .overlay(RoundedRectangle(cornerRadius:10).stroke(ZirmetoTheme.lineSoft,lineWidth:1))
            if let caption {
                Text(UXText.text(caption))
                    .font(.system(size:11.5)).foregroundStyle(ZirmetoTheme.ink2)
                    .fixedSize(horizontal:false,vertical:true)
                    .padding(.top,6).padding(.horizontal,4)
            }
        }
    }
}
extension SettingsGroup where HeaderTrailing == EmptyView {
    init(_ title: String,
         subtitle: String? = nil,
         caption: String? = nil,
         @ViewBuilder content: () -> Content) {
        self.init(title, subtitle:subtitle, caption:caption, headerTrailing: { EmptyView() }, content:content)
    }
}
