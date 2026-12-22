// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import ZirmetoLibrary

extension Notification.Name {
    static let zirmetoToggleSidebar = Notification.Name("ZirmetoToggleSidebar")
}

struct AppCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @FocusedValue(\.listeningMeeting) private var listeningMeeting
    @FocusedValue(\.playTranscriptTurn) private var focusedTranscriptPlay
    private var transcriptPlay: (() -> Void)? {
        guard listeningMeeting?.canUseTranscriptShortcuts == true else { return nil }
        if let text = NSApp.keyWindow?.firstResponder as? MeetingTurnTextView { return text.playFromHere }
        if let name = NSApp.keyWindow?.firstResponder as? MeetingTurnTextView.InlineListenButton { return name.playFromHere }
        return focusedTranscriptPlay
    }
    private var exportMeeting: LibraryMeeting? {
        let search = LibrarySearchModel.shared
        if search.visible { return search.searching ? nil : search.selected.flatMap { search.meeting($0) } }
        return detail?.meeting ?? LibraryStore.shared.selected
    }
    private var speakerDialog:Bool { MeetingRenameCoordinator.shared.presentation == .speakers }
    private var detail: MeetingDetailModel? { MeetingNavigation.shared.savedDetail }
    private var activeDetail: MeetingDetailModel? { MeetingNavigation.shared.detail }
    private var isEditingText: Bool {
        if activeDetail?.find.focused == true { return true }
        guard let responder = NSApp.keyWindow?.firstResponder else { return false }
        if (responder as? NSTextView)?.isEditable == true { return true }
        if (responder as? NSTextField)?.isEditable == true { return true }
        return false
    }
    private var canMarkMomentCommand: Bool {
        guard !speakerDialog, !isEditingText else { return false }
        if RecordingOverview.active { return true }
        return detail?.canMarkMoment == true
    }
    var body: some Commands {
        let _ = ApplicationWindows.install(window:openWindow,settings:openSettings)
        CommandGroup(after: .appInfo) {
            Button(UXText.text("app.checkForUpdates")) { ApplicationUpdates.shared.checkForUpdates() }
                .disabled(speakerDialog || !ApplicationUpdates.shared.canCheckForUpdates)
        }
        CommandGroup(after: .appSettings) {
            Button(UXText.text("savedVoices.menuItem")) {
                SavedVoicesController.shared.open()
            }
            .disabled(speakerDialog)
        }
        CommandGroup(replacing: .help) {
            Button(UXText.text("menu.help")) {
                ApplicationWindows.help()
                NSApp.activate(ignoringOtherApps: true)
            }
            .keyboardShortcut("?", modifiers: .command)
            .disabled(speakerDialog)
        }
        CommandGroup(replacing: .newItem) {
            Button(UXText.text("import.action")) { LegacyOpening.chooseDocuments() }.keyboardShortcut("o", modifiers: .command).disabled(speakerDialog)
            Button(RecordingOverview.recordCommandTitle) {
                if RecordingConfirmation.active { RecordingConfirmation.stop() }
                else { openWindow(id: "library"); RecordCoordinator.shared.request(parent: LibraryStore.shared.context.root) }
            }.keyboardShortcut("r", modifiers: .command).disabled(speakerDialog || !RecordingConfirmation.active && !RecordingOverview.canStart)
            Button(UXText.text("moments.shortcut.label")) {
                guard !isEditingText else { return }
                if RecordingOverview.active {
                    RecordingOverview.markMoment()
                } else if let detail, detail.canMarkMoment {
                    detail.markCurrentMoment()
                }
            }.keyboardShortcut("m", modifiers: [.command, .shift]).disabled(!canMarkMomentCommand)
        }
        CommandGroup(after: .newItem) {
            if let meeting = exportMeeting {
                let starred = LibraryStore.shared.isStarred(meeting)
                Button(UXText.text(starred ? "meeting.unstar" : "meeting.star")) {
                    LibraryStore.shared.toggleStar(meeting)
                }.disabled(speakerDialog)
            }
            Button(UXText.text("meeting.renameEllipsis")) {
                if let meeting = MeetingRenameCoordinator.shared.commandMeeting { MeetingRenameCoordinator.shared.show(meeting) }
            }.disabled(speakerDialog || !MeetingRenameCoordinator.shared.commandEnabled)
            Button(UXText.text("meeting.setDateTimeEllipsis")) {
                if let meeting = MeetingDateTimeCoordinator.shared.commandMeeting { MeetingDateTimeCoordinator.shared.show(meeting) }
            }.disabled(speakerDialog || !MeetingDateTimeCoordinator.shared.commandEnabled)

            Button(UXText.text("common.exportEllipsis")) { if let meeting = exportMeeting { MeetingExportCoordinator.shared.show(meeting) } }
                .keyboardShortcut("e", modifiers: [.command, .shift]).disabled(speakerDialog || !MeetingExportCoordinator.canExport(exportMeeting))
            if BulkZipExportCoordinator.shared.hasSelection {
                Button(UXText.text("export.zip.selected")) { BulkZipExportCoordinator.shared.exportSelected() }
                    .disabled(speakerDialog || !BulkZipExportCoordinator.shared.canExportSelected)
            }
            Button(UXText.text("export.zip.all")) { BulkZipExportCoordinator.shared.exportAll() }
                .disabled(speakerDialog || !BulkZipExportCoordinator.shared.canExportAll)
            if let meeting = exportMeeting {
                Button(UXText.text("details.menu")) { RecordingDetailsCoordinator.shared.show(meeting) }
                    .disabled(speakerDialog)
            }
            if let detail, detail.meeting.speakerMergeCount > 0 {
                Button(UXText.text("meeting.undoMerge")) { MeetingRenameCoordinator.shared.undoSpeakerMerge(detail.meeting) }
                    .disabled(speakerDialog || !MeetingRenameCoordinator.shared.canEditSpeakers(detail.meeting))
            }
            Button(UXText.text("common.moveToTrash")) {
                let trash = MeetingTrashCoordinator.shared
                if trash.commandEnabled, let meeting = trash.commandMeeting { trash.move(meeting,undoManager:NSApp.keyWindow?.undoManager) }
            }.keyboardShortcut(.delete,modifiers:.command).disabled(speakerDialog || !MeetingTrashCoordinator.shared.commandEnabled)
        }
        CommandGroup(replacing: .sidebar) {
            Button(UXText.mac(LibrarySidebarState.shared.isVisible ? "sidebar.hide" : "sidebar.show")) {
                NotificationCenter.default.post(name: .zirmetoToggleSidebar, object: nil)
            }
            .keyboardShortcut("s", modifiers: [.command, .control])
            .disabled(speakerDialog)
            Button(UXText.text("common.backToLibrary")) {
                if LibrarySearchModel.shared.visible { LibrarySearchModel.shared.close() } else {
                    MeetingNavigation.shared.back()
                    NotificationCenter.default.post(name: MeetingNavigation.returnToLibrarySelection, object: nil)
                }
            }
                .keyboardShortcut("[", modifiers: .command).disabled(speakerDialog || !LibrarySearchModel.shared.visible && MeetingNavigation.shared.detail?.fileURL == nil)
        }
        CommandGroup(replacing:.textEditing) {
            Button(UXText.text(!LibrarySearchModel.shared.visible && activeDetail != nil ? "meeting.find.placeholder" : "search.field.a11y")) {
                if !LibrarySearchModel.shared.visible, let activeDetail { activeDetail.focusFind() }
                else { LibrarySearchModel.shared.requestSidebarFocus() }
            }.keyboardShortcut("f",modifiers:.command).disabled(speakerDialog)
            Button(UXText.text("mac.legacy.nextMatch")) {
                activeDetail?.find.step(.next)
            }.keyboardShortcut("g",modifiers:.command)
                .disabled(speakerDialog || activeDetail?.find.visible != true || activeDetail?.find.matches.isEmpty != false)
            Button(UXText.text("mac.legacy.previousMatch")) {
                activeDetail?.find.step(.previous)
            }.keyboardShortcut("g",modifiers:[.command,.shift])
                .disabled(speakerDialog || activeDetail?.find.visible != true || activeDetail?.find.matches.isEmpty != false)
            Divider()
            Button(UXText.text("search.field.placeholder")) {
                LibrarySearchModel.shared.requestSidebarFocus()
            }.keyboardShortcut("f",modifiers:[.option,.command]).disabled(speakerDialog)
        }
        CommandMenu(UXText.mac("menu.playback")) {
            Button(UXText.text(detail?.isPlaying == true ? "player.pause" : "common.play")) { detail?.toggle() }
                .keyboardShortcut(.space, modifiers: []).disabled(speakerDialog || detail?.canPlay != true || detail?.find.focused == true)
            Button(UXText.text("player.back10")) { detail?.skip(-10) }.keyboardShortcut(.leftArrow, modifiers: []).disabled(speakerDialog || detail?.canPlay != true)
            Button(UXText.text("player.forward10")) { detail?.skip(10) }.keyboardShortcut(.rightArrow, modifiers: []).disabled(speakerDialog || detail?.canPlay != true)
            Divider()
            Button(UXText.text("shortcuts.playTurn")) { transcriptPlay?() }
                .keyboardShortcut(.return,modifiers:.shift).disabled(speakerDialog || transcriptPlay == nil)
            Divider()
            Button(UXText.text("listen.previousTurn")) { if listeningMeeting?.canUseListeningShortcuts == true { listeningMeeting?.stepListeningTurn(-1) } }
                .keyboardShortcut(.upArrow,modifiers:[.option,.command])
                .disabled(speakerDialog || listeningMeeting?.canUseListeningCommands != true || listeningMeeting?.canStepListeningTurn(-1) != true)
            Button(UXText.text("listen.nextTurn")) { if listeningMeeting?.canUseListeningShortcuts == true { listeningMeeting?.stepListeningTurn(1) } }
                .keyboardShortcut(.downArrow,modifiers:[.option,.command])
                .disabled(speakerDialog || listeningMeeting?.canUseListeningCommands != true || listeningMeeting?.canStepListeningTurn(1) != true)
            Button(UXText.text("listen.previousSpeaker")) {
                if speakerDialog { MeetingRenameCoordinator.shared.stepSpeaker(-1) }
                else if listeningMeeting?.canUseListeningShortcuts == true { listeningMeeting?.stepListeningSpeaker(-1) }
            }
                .keyboardShortcut(.upArrow,modifiers:[.option,.shift,.command])
                .disabled(speakerDialog
                    ? !MeetingRenameCoordinator.shared.canStepSpeaker(-1)
                    : (listeningMeeting?.canUseListeningCommands != true || listeningMeeting?.canStepListeningSpeaker(-1) != true))
            Button(UXText.text("listen.nextSpeaker")) {
                if speakerDialog { MeetingRenameCoordinator.shared.stepSpeaker(1) }
                else if listeningMeeting?.canUseListeningShortcuts == true { listeningMeeting?.stepListeningSpeaker(1) }
            }
                .keyboardShortcut(.downArrow,modifiers:[.option,.shift,.command])
                .disabled(speakerDialog
                    ? !MeetingRenameCoordinator.shared.canStepSpeaker(1)
                    : (listeningMeeting?.canUseListeningCommands != true || listeningMeeting?.canStepListeningSpeaker(1) != true))
        }
    }
}
