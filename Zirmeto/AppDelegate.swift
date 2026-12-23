// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit

/// Routes bare-key media shortcuts (Space, ←, →). The Playback menu lists them as key
/// equivalents so they are discoverable, but a bare key equivalent would steal typing from the
/// search field: this monitor runs first, hands typing to editable text and Space to focused
/// meeting buttons, then acts on the key window's session before the menu sees those keys.
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var monitor: Any?
    private var menuTrackingObservers: [NSObjectProtocol] = []
    @MainActor private static var trackingMenus: Set<ObjectIdentifier> = []
    @MainActor private static var miniaturizingWindows: Set<ObjectIdentifier> = []
    @MainActor private static var reopenAfterMiniaturizing: Set<ObjectIdentifier> = []
    private var confirmingQuit = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        _ = TestRecordingController.shared // Sweep abandoned D60 test audio before admitting another test.
        ModelNotices.configureMenu()
        menuTrackingObservers = [NSMenu.didBeginTrackingNotification, NSMenu.didEndTrackingNotification].map { name in
            NotificationCenter.default.addObserver(forName:name,object:nil,queue:.main) { notification in
                MainActor.assumeIsolated {
                    guard let menu = notification.object as? NSMenu else { return }
                    if notification.name == NSMenu.didBeginTrackingNotification { Self.trackingMenus.insert(ObjectIdentifier(menu)) }
                    else { Self.trackingMenus.remove(ObjectIdentifier(menu)) }
                }
            }
        }
        menuTrackingObservers += [NSWindow.willMiniaturizeNotification, NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification, NSWindow.willCloseNotification].map { name in
            NotificationCenter.default.addObserver(forName:name,object:nil,queue:.main) { notification in
                MainActor.assumeIsolated {
                    guard let window=notification.object as? NSWindow else {return}
                    let id=ObjectIdentifier(window)
                    if notification.name == NSWindow.willMiniaturizeNotification {Self.miniaturizingWindows.insert(id)}
                    else {
                        Self.miniaturizingWindows.remove(id)
                        let requested=Self.reopenAfterMiniaturizing.remove(id) != nil
                        if requested && notification.name == NSWindow.didMiniaturizeNotification {
                            window.deminiaturize(nil);window.makeKeyAndOrderFront(nil)
                            NSApp.activate(ignoringOtherApps:true)
                        }
                    }
                }
            }
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            MainActor.assumeIsolated { AppDelegate.handle(event) }
        }

        #if DEBUG
        if CommandLine.arguments.contains("--browser-return-self-test") {
            guard CaptureFixture.enabled else { exit(77) }
            LibraryStore.shared.start()
            Task { @MainActor in
                try? await CaptureCollection.shared.setAutoRecord(false)
                await CaptureCollection.shared.start(root:BrowserBackgroundSelfTest.controlRoot)
                CompanionSetup.shared.start()
                await BrowserReturnSelfTest.run()
            }; return
        }
        if CommandLine.arguments.contains(LiveFolderSelfTest.argument) {
            // Shared test 2 (D68): the driver registers the native hosts through its own launchers,
            // so companion setup is never started here and never rewrites them.
            guard CaptureFixture.enabled else { exit(77) }
            LibraryStore.shared.start()
            Task { @MainActor in
                try? await CaptureCollection.shared.setAutoRecord(false)
                await CaptureCollection.shared.start(root:LiveFolderSelfTest.controlRoot)
                await LiveFolderSelfTest.run()
            }; return
        }
        if CommandLine.arguments.contains("--browser-background-self-test") {
            startBrowserConnection(root:BrowserBackgroundSelfTest.controlRoot)
            Task { @MainActor in await BrowserBackgroundSelfTest.run() }; return
        }
        if CommandLine.arguments.contains("--browser-capture-self-test") {
            Task { @MainActor in await CaptureSelfTest.run() }; return
        }
        if RecordingFixture.enabled { NSLog("Hosted recording fixture launch: %@", CommandLine.arguments) }
        if CommandLine.arguments.contains("--fixture-library-recording"), !RecordingFixture.enabled || RecordingFixture.root == nil {
            NSLog("Invalid hosted recording fixture: enabled=%d, root=%@, arguments=%@", RecordingFixture.enabled, String(describing: RecordingFixture.root), CommandLine.arguments)
            NSApp.terminate(nil); return
        }
        if CommandLine.arguments.contains("--recording-saving-self-test") {
            Task { @MainActor in await RecordingSavingSelfTest.run() }; return
        }
        if CommandLine.arguments.contains("--parakeet-self-test") {
            Task { @MainActor in await ParakeetSelfTest.run() }; return
        }
        if CommandLine.arguments.contains("--models-network-self-test") {
            Task { @MainActor in await ModelNetworkSelfTest.run() }; return
        }
        if CommandLine.arguments.contains("--recording-comfort-self-test") {
            Task { @MainActor in await RecordingComfortSelfTest.run() }; return
        }
        if CommandLine.arguments.contains("--trash-self-test") {
            Task { @MainActor in await TrashSelfTest.run() }; return
        }
        if CommandLine.arguments.contains("--import-lifecycle-self-test") {
            Task { @MainActor in await ImportLifecycleSelfTest.run() }; return
        }
        if CommandLine.arguments.contains("--settings-resume-moves-self-test") {
            Task { @MainActor in await SettingsSelfTest.resume() }; return
        }
        if CommandLine.arguments.contains("--voice-preferences-self-test") {
            VoicePreferencesSelfTest.run(); return
        }
        if CommandLine.arguments.contains("--voices-self-test") {
            Task { await SavedVoicesSelfTest.run() }; return
        }
        if CommandLine.arguments.contains("--test-recording-self-test") {
            Task { await TestRecordingSelfTest.run() }; return
        }
        if CommandLine.arguments.contains("--settings-self-test") {
            Task { @MainActor in await SettingsSelfTest.run() }; return
        }
        if CommandLine.arguments.contains("--listening-self-test") {
            Task { @MainActor in await ListeningSelfTest.run() }; return
        }
        if CommandLine.arguments.contains("--meeting-preparation-self-test") {
            Task { @MainActor in await MeetingPreparationSelfTest.run() }; return
        }
        if CommandLine.arguments.contains("--search-self-test") {
            Task { @MainActor in await SearchSelfTest.run() }; return
        }
        if ScreenshotFixture.launchIfRequested() {
            if RecordingFixture.enabled || RecordingPageFixture.enabled { RecordingRuntime.shared.start() }
            if RecordingFixture.enabled, !CommandLine.arguments.contains("--fixture-windowless-launch") { presentLibraryOnLaunch() }
            if RecordingFixture.enabled, CommandLine.arguments.contains("--fixture-windowless-launch"),
               CommandLine.arguments.contains("--fixture-recording-on-launch"), let root=RecordingFixture.root {
                // Hosted generated PCM models an unattended recording before
                // any Library content view has ever mounted. No device opens.
                Task { @MainActor in await RecordingController.shared.start(parent:root) }
            }
            return
        }
        if CommandLine.arguments.contains("--export-self-test") {
            Task { @MainActor in await ExportSelfTest.run() }; return
        }
        if CommandLine.arguments.contains("--whistle-self-test") {
            Task { @MainActor in await WhistleSelfTest.run() }
            return
        }
        if CommandLine.arguments.contains("--recording-self-test") || CommandLine.arguments.contains("--recording-sink-self-test") {
            Task { @MainActor in await RecordingSelfTest.run(sinkOnly: CommandLine.arguments.contains("--recording-sink-self-test")) }
            return
        }
        #endif
        RecordingRuntime.shared.start()
        LibraryStore.shared.reloadLocation()
        LibraryMoveCoordinator.shared.start()
        CaptureNotifications.shared.configure()
        startBrowserConnection()
        ApplicationUpdates.shared.start()
        presentLibraryOnLaunch()
    }

    private func presentLibraryOnLaunch() {
        DispatchQueue.main.async {
            guard !NSApp.windows.contains(where:Self.isRestorableContentWindow) else { return }
            ApplicationWindows.library()
            NSApp.activate(ignoringOtherApps:true)
        }
    }

    @MainActor private func startBrowserConnection(root: URL? = nil) {
        Task { await CaptureCollection.shared.start(root:root) }
        CompanionSetup.shared.start()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !confirmingQuit else { return .terminateLater }
        let testHadWork = TestRecordingController.shared.hasPendingWork
        let testCleanup = TestRecordingController.shared.cancel()
        ApplicationUpdates.shared.beginTermination()
        if !RecordingConfirmation.active {
            let queue = TranscriptionQueue.shared
            let imports = LibraryImportCoordinator.shared
            let exports = MeetingExportCoordinator.shared
            let bulkExports = BulkZipExportCoordinator.shared
            let moves = LibraryMoveCoordinator.shared
            let wait = testHadWork || MeetingRenameCoordinator.shared.working || MeetingDateTimeCoordinator.shared.working || RecordingOverview.saving || queue.isBusy || queue.isRefining || imports.isBusy || exports.isBusy || bulkExports.isBusy || moves.busy || MeetingTrashCoordinator.shared.busy || RecordingPageModel.hasPendingEdits
            CaptureCollection.shared.beginShutdown()
            imports.beginShutdown()
            MeetingRenameCoordinator.shared.beginShutdown()
            MeetingDateTimeCoordinator.shared.beginShutdown()
            exports.beginShutdown()
            bulkExports.beginShutdown()
            moves.beginShutdown()
            MeetingTrashCoordinator.shared.beginShutdown()
            queue.beginShutdown()
            guard wait else { return .terminateNow }
            confirmingQuit = true
            DispatchQueue.main.async { [weak self] in
                Task { @MainActor in
                    await testCleanup.value
                    await RecordingPageModel.flushAll()
                    await RecordingController.shared.finishTask?.value
                    await CaptureCollection.shared.shutdown()
                    await queue.waitForShutdown()
                    await imports.waitForShutdown()
                    await MeetingRenameCoordinator.shared.waitForShutdown()
                    await MeetingDateTimeCoordinator.shared.waitForShutdown()
                    await exports.waitForShutdown()
                    await bulkExports.waitForShutdown()
                    await moves.waitForShutdown()
                    await MeetingTrashCoordinator.shared.waitForShutdown()
                    self?.confirmingQuit = false; sender.reply(toApplicationShouldTerminate:true)
                }
            }
            return .terminateLater
        }
        confirmingQuit = true
        DispatchQueue.main.async { [weak self] in
          Task { @MainActor in
            await MeetingRenameCoordinator.shared.dismissForQuit()
            await MeetingDateTimeCoordinator.shared.dismissForQuit()
            await MeetingExportCoordinator.shared.dismissForQuit()
            await BulkZipExportCoordinator.shared.dismissForQuit()
            await LibraryMoveCoordinator.shared.dismissForQuit()
            // A menu-bar Quit may still have its transient popup as keyWindow.
            // Never attach the save confirmation to a popup that is closing.
            let parent = [sender.keyWindow,sender.mainWindow].compactMap { $0 }.first(where:Self.isContentWindow)
                ?? sender.windows.first(where:Self.isContentWindow)
            sender.activate(ignoringOtherApps:true)
            parent?.makeKeyAndOrderFront(nil)
            RecordingConfirmation.askToQuit(window: parent) { choice in
                Task { @MainActor in
                    let stop = choice == .stop
                    if stop {
                        await testCleanup.value
                        CaptureCollection.shared.beginShutdown()
                        LibraryMoveCoordinator.shared.beginShutdown()
                        MeetingTrashCoordinator.shared.beginShutdown()
                        MeetingRenameCoordinator.shared.beginShutdown()
                        MeetingDateTimeCoordinator.shared.beginShutdown()
                        MeetingExportCoordinator.shared.beginShutdown()
                        BulkZipExportCoordinator.shared.beginShutdown()
                        LibraryImportCoordinator.shared.beginShutdown()
                        TranscriptionQueue.shared.beginShutdown()
                        await RecordingConfirmation.stopAndWait()
                        await CaptureCollection.shared.shutdown()
                        await TranscriptionQueue.shared.waitForShutdown()
                        await LibraryImportCoordinator.shared.waitForShutdown()
                        await MeetingRenameCoordinator.shared.waitForShutdown()
                        await MeetingDateTimeCoordinator.shared.waitForShutdown()
                        await MeetingExportCoordinator.shared.waitForShutdown()
                        await BulkZipExportCoordinator.shared.waitForShutdown()
                        await LibraryMoveCoordinator.shared.waitForShutdown()
                        await MeetingTrashCoordinator.shared.waitForShutdown()
                    }
                    self?.confirmingQuit = false
                    sender.reply(toApplicationShouldTerminate: stop)
                    if !stop { ApplicationUpdates.shared.cancelTermination() }
                    if choice == .background { DispatchQueue.main.async { RecordingConfirmation.closeWindowsKeepingRecording() } }
                }
            }
          }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        menuTrackingObservers.forEach { NotificationCenter.default.removeObserver($0) }; menuTrackingObservers = []
        MainActor.assumeIsolated {
            ApplicationUpdates.shared.finishTermination()
            Self.trackingMenus.removeAll()
            CompanionSetup.shared.stop()
            RecordingRuntime.shared.stop(); LibraryStore.shared.stop()
            TranscriptionQueue.shared.beginShutdown()
            LibraryImportCoordinator.shared.beginShutdown()
            MeetingRenameCoordinator.shared.beginShutdown()
            MeetingDateTimeCoordinator.shared.beginShutdown()
            MeetingExportCoordinator.shared.beginShutdown()
            BulkZipExportCoordinator.shared.beginShutdown()
            LibraryMoveCoordinator.shared.beginShutdown()
            MeetingTrashCoordinator.shared.beginShutdown()
            SessionPlaybackController.stopAll(); RecordingController.shared.stop()
            CaptureCollection.shared.beginShutdown()
        }
    }
    func applicationDidBecomeActive(_ notification: Notification) {
        MainActor.assumeIsolated { CaptureCollection.shared.retryFromSettings(); CompanionSetup.shared.trigger() }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated { LegacyOpening.openDocuments(urls) }
    }

    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool { !CommandLine.arguments.contains("--recording-self-test") && !CommandLine.arguments.contains("--recording-sink-self-test") }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    @MainActor private static func isContentWindow(_ window: NSWindow) -> Bool {
        window.isVisible && window.level == .normal && window.styleMask.contains(.titled)
    }

    @MainActor private static func isRestorableContentWindow(_ window:NSWindow) -> Bool {
        (window.isVisible || window.isMiniaturized) && window.level == .normal && window.styleMask.contains(.titled)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // MenuBarExtra owns visible status/popup windows too. Only ordinary
        // content windows (or an active modal) count as a way back into the app.
        let visibleContent = sender.windows.contains {
            Self.isContentWindow($0) && !$0.isMiniaturized && !Self.miniaturizingWindows.contains(ObjectIdentifier($0))
        }
        guard !visibleContent, sender.modalWindow == nil else { return true }
        // During the minimize animation neither isVisible nor isMiniaturized
        // necessarily describes the final state. Reopen must preserve the
        // mounted Meeting/Search and restore it after the actual AppKit event.
        if let window=sender.windows.first(where:{
            ($0.isMiniaturized || Self.miniaturizingWindows.contains(ObjectIdentifier($0))) &&
            $0.level == .normal && $0.styleMask.contains(.titled)
        }) {
            let id=ObjectIdentifier(window)
            if Self.miniaturizingWindows.contains(id) {Self.reopenAfterMiniaturizing.insert(id)}
            else {window.deminiaturize(nil);window.makeKeyAndOrderFront(nil)}
            sender.activate(ignoringOtherApps:true)
            return false
        }
        MainActor.assumeIsolated {
            LibrarySearchModel.shared.close()
            if MeetingNavigation.shared.detail?.fileURL != nil {
                MeetingNavigation.shared.back()
                NotificationCenter.default.post(name: MeetingNavigation.returnToLibrarySelection, object: nil)
            }
            MeetingNavigation.shared.openLibrary?()
            sender.activate(ignoringOtherApps:true)
        }
        return false
    }

    #if DEBUG
    @MainActor static func handleListeningSelfTest(_ event: NSEvent) -> NSEvent? { handle(event) }
    #endif
    /// Native and SwiftUI focused buttons retain Space before the page player.
    @MainActor static func pressPlaybackButton(_ element: NSAccessibilityProtocol?) -> Bool {
        guard let element, element.accessibilityRole() == .button, element.isAccessibilityEnabled() else { return false }
        return element.accessibilityPerformPress()
    }

    @MainActor
    private static func handle(_ event: NSEvent) -> NSEvent? {
        // The floating speaker dialog owns keys just as an attached sheet does.
        if MeetingRenameCoordinator.shared.presentation == .speakers,
           (event.window ?? NSApp.keyWindow)?.accessibilityIdentifier() == "zirmeto-library-window" {
            // Text fields consume Tab before SwiftUI key handlers. Route it to
            // the one visible editor, including with Keyboard Navigation off.
            if event.keyCode == 48,
               event.modifierFlags.intersection([.command,.option,.control]).isEmpty {
                if let window=event.window ?? NSApp.keyWindow {
                    SpeakerEditorChrome.advanceFocus(reverse:event.modifierFlags.contains(.shift),in:window)
                }
                return nil
            }
            return event
        }
        // AppKit focus/sheet changes are not Observation dependencies. Decide
        // Escape ownership from this key event, not a cached SwiftUI shortcut.
        if event.keyCode == 53,
           event.modifierFlags.intersection([.command,.option,.control,.shift]).isEmpty,
           trackingMenus.isEmpty,
           let window = event.window ?? NSApp.keyWindow,
           window.accessibilityIdentifier() == "zirmeto-library-window",
           window.attachedSheet == nil, NSApp.modalWindow == nil,
           LibrarySearchModel.shared.visible {
            LibrarySearchModel.shared.close()
            if window.firstResponder is NSText { window.makeFirstResponder(nil) }
            return nil
        }
        if event.keyCode == 53,
           event.modifierFlags.intersection([.command,.option,.control,.shift]).isEmpty,
           trackingMenus.isEmpty,
           let window = event.window ?? NSApp.keyWindow,
           let detail = MeetingNavigation.shared.savedDetail,
           detail.canUseListeningShortcuts(in:window) {
            detail.stopListening()
            return nil
        }
        let modifiers = event.modifierFlags.intersection([.command,.option,.control,.shift])
        if [125,126].contains(event.keyCode),
           modifiers == [.command,.option] || modifiers == [.command,.option,.shift],
           trackingMenus.isEmpty,
           let window = event.window ?? NSApp.keyWindow,
           let detail = MeetingNavigation.shared.savedDetail,
           detail.canUseListeningShortcuts(in:window) {
            let direction = event.keyCode == 125 ? 1 : -1
            if modifiers.contains(.shift) { detail.stepListeningSpeaker(direction) }
            else { detail.stepListeningTurn(direction) }
            return nil
        }
        if [125,126].contains(event.keyCode),
           event.modifierFlags.intersection([.command,.option,.control,.shift]).isEmpty,
           trackingMenus.isEmpty,
           let window = event.window ?? NSApp.keyWindow,
           window.accessibilityIdentifier() == "zirmeto-library-window",
           window.attachedSheet == nil, NSApp.modalWindow == nil,
           !(window.firstResponder is NSText), !(window.firstResponder is NSTableView),
           MeetingNavigation.shared.savedDetail == nil,
           !MeetingNavigation.shared.loading, !LibrarySearchModel.shared.visible,
           !LibraryMoveCoordinator.shared.busy,
           LibraryStore.shared.stepSelection(event.keyCode == 125 ? 1 : -1) {
            return nil
        }
        // AppKit's outline consumes Return before SwiftUI onKeyPress. Treat it
        // as the Library selection's primary action, like the native row's
        // double-click; menus and editors keep their own Return behavior.
        if [36,76].contains(event.keyCode),
           event.modifierFlags.intersection([.command,.option,.control,.shift]).isEmpty,
           trackingMenus.isEmpty,
           let window = event.window ?? NSApp.keyWindow,
           window.accessibilityIdentifier() == "zirmeto-library-window",
           window.attachedSheet == nil, NSApp.modalWindow == nil,
           !(window.firstResponder is NSText),
           (MeetingNavigation.shared.savedDetail == nil || LibraryKeyboardMenu.hasListFocus(in: window)),
           !MeetingNavigation.shared.loading, !LibrarySearchModel.shared.visible,
           !LibraryMoveCoordinator.shared.busy, let meeting = LibraryStore.shared.selected {
            SessionPlaybackController.stopAll(); MeetingNavigation.shared.open(meeting)
            return nil
        }
        if let window = event.window ?? NSApp.keyWindow,
           window.accessibilityIdentifier() == "zirmeto-library-window",
           window.attachedSheet == nil, NSApp.modalWindow == nil,
           !(window.firstResponder is NSText),
           (MeetingNavigation.shared.savedDetail == nil || LibraryKeyboardMenu.hasListFocus(in: window)),
           !MeetingNavigation.shared.loading, !LibrarySearchModel.shared.visible,
           event.modifierFlags.intersection([.command,.option,.control]).isEmpty,
           ((event.keyCode == 109 && event.modifierFlags.contains(.shift)) || event.charactersIgnoringModifiers == "\u{F735}"),
           !LibraryStore.shared.selectedKeys.isEmpty,
           LibraryKeyboardMenu.show(LibraryStore.shared.selected,trash:MeetingTrashCoordinator.shared,undo:window.undoManager) { return nil }
        guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
              [49, 123, 124].contains(event.keyCode),
              let window = event.window else { return event }
        if window.attachedSheet != nil || NSApp.modalWindow != nil { return event }
        if let editor = window.firstResponder as? NSTextView, editor.isEditable {
            editor.keyDown(with: event)
            return nil
        }
        let isLibraryOrTranscribingPopover =
            window.accessibilityIdentifier() == "zirmeto-library-window" ||
            (window.accessibilityIdentifier() == TranscribingFocusSafety.popoverWindowIdentifier &&
             window.parent?.accessibilityIdentifier() == "zirmeto-library-window")
        if isLibraryOrTranscribingPopover, let detail = MeetingNavigation.shared.savedDetail {
            if event.keyCode == 49, event.modifierFlags.intersection([.shift,.command,.option,.control]).isEmpty {
                if let button = window.firstResponder as? NSButton, button.isEnabled {
                    button.performClick(nil); return nil
                }
                if pressPlaybackButton(window.contentView?.accessibilityFocusedUIElement as? NSAccessibilityProtocol) { return nil }
            }
            switch event.keyCode {
            case 49: detail.toggle()
            case 123: detail.skip(-10)
            case 124: detail.skip(10)
            default: break
            }
            return nil
        }
        guard let session = SessionRegistry.shared.session(for: window) else { return event }
        guard let player = session.player, player.playbackError == nil else { return nil }
        switch event.keyCode {
        case 49:  // Space
            player.toggle()
        case 123:  // ←
            session.seek(toMs: player.currentMs - PlayerController.skipMs)
        case 124:  // →
            session.seek(toMs: player.currentMs + PlayerController.skipMs)
        default:
            return event
        }
        return nil
    }
}

/// The open sessions, so window-level events can find their model.
@MainActor
final class SessionRegistry {
    static let shared = SessionRegistry()

    private struct Weak { weak var session: SessionModel? }
    private var sessions: [Weak] = []

    func register(_ session: SessionModel) {
        sessions.removeAll { $0.session == nil }
        sessions.append(Weak(session: session))
    }

    func session(for window: NSWindow) -> SessionModel? {
        sessions.first { $0.session?.window === window }?.session
    }
}
