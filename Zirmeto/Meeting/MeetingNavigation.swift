// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ZirmetoLibrary
import ZirmetoPlayback
import ZirmetoTranscription
import Observation

@MainActor @Observable final class MeetingNavigation {
    static let shared = MeetingNavigation()
    static let returnToLibrarySelection = Notification.Name("ZirmetoReturnToLibrarySelection")
    var detail: MeetingDetailModel?
    /// Only saved meetings own full-window navigation and playback shortcuts.
    var savedDetail: MeetingDetailModel? { detail?.meeting.state.lifecycle == .saved ? detail : nil }
    private(set) var loading = false
    @ObservationIgnored private var readTask: Task<Void, Never>?
    @ObservationIgnored var openLibrary: (() -> Void)? = { ApplicationWindows.library() }
    func open(_ meeting: LibraryMeeting, autoplay: Bool = false, frozen: Bool = false, activate: Bool = true) {
        guard !LibraryMoveCoordinator.shared.busy || meeting.state.lifecycle != .saved else { return }
        if LibrarySearchModel.shared.visible { LibrarySearchModel.shared.close() }
        readTask?.cancel(); loading = false
        if detail?.meeting.libraryKey == meeting.libraryKey {
            detail?.meeting = meeting
            if autoplay, detail?.isPlaying != true { detail?.toggle() }
        } else {
            detail?.close()
            detail = MeetingDetailModel(meeting: meeting, frozen: frozen)
            if autoplay { detail?.toggle() }
        }
        if meeting.state.lifecycle != .saved { LibraryStore.shared.selectedKey = meeting.libraryKey }
        if activate { openLibrary?() }
    }
    func openFile(_ url: URL, autoplay: Bool) {
        if detail?.fileURL == url.standardizedFileURL {
            if autoplay, detail?.isPlaying != true { detail?.toggle() }
            openLibrary?(); return
        }
        back(); loading = true; openLibrary?()
        let lease = FileAccessLease(url)
        readTask = Task { [weak self] in
            do {
                let task = Task.detached { [lease] in
                    defer { withExtendedLifetime(lease) {} }
                    try Task.checkCancellation()
                    let document = try ZirmetoDocument(url: lease.url)
                    try Task.checkCancellation()
                    guard let file = document.file else { throw CocoaError(.fileReadCorruptFile) }
                    return MeetingPresentation.external(file, url: url)
                }
                let meeting = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
                try Task.checkCancellation()
                guard let self else { return }
                self.detail = MeetingDetailModel(meeting: meeting, fileURL: url, lease: lease)
                self.loading = false; self.readTask = nil
                if autoplay { self.detail?.toggle() }
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.loading = false; self.readTask = nil
                NSApp.presentError(error)
            }
        }
    }
    func update(_ meetings: [LibraryMeeting], offline: Bool) {
        guard let detail, detail.fileURL == nil else { return }
        // An outage only stops playback: the page stays, and so does its transcript (#118 r2).
        guard !offline, let meeting = meetings.first(where: { $0.libraryKey == detail.meeting.libraryKey }) else { detail.suspend(); return }
        // D130 (D-1694): keep the same MeetingDetailModel across Recording -> Saving -> Transcribing -> Completed
        // with no hard swap or scroll reset when audio files finalize.
        if meeting.audioFiles != detail.meeting.audioFiles {
            detail.resetAudioForUpdatedFiles()
        }
        detail.meeting = meeting
        detail.resumePreparation()
        detail.reconcile(offline:offline)
    }
    func captureBeganSaving(at folder: URL) {
        // D130 (D-1694): keep the unified Meeting screen mounted as Recording transitions to Saving.
    }
    func back() { readTask?.cancel(); readTask = nil; loading = false; detail?.close(); detail = nil }
}

@MainActor @Observable final class MeetingDetailModel {
    var namingSpeakerID:String?
    var meeting: LibraryMeeting {
        didSet {
            if meeting.summaryMarkdown == nil { tab = .transcript }
            if let id=namingSpeakerID {namingSpeakerID=meeting.speaker(for:id)?.id}
            let nextInputs = currentTurnDisplayInputs()
            if nextInputs != activeDisplayInputs {
                activeDisplayInputs = nextInputs
                speakerLookup = nextInputs.makeSpeakerLookup()
                displaysMatchActiveInputs = (preparedDisplayInputs == activeDisplayInputs)
            }
            if MeetingPresentation.turnInputsChanged(from:oldValue,to:meeting) {
                prepareTurns()
                shares = MeetingPresentation.shares(meeting)
            } else if meeting.backgroundSpeakerIDs != oldValue.backgroundSpeakerIDs || preparedDisplayInputs != nextInputs {
                preparation?.updateDisplayInputs(nextInputs)
                if frozen {
                    refreshDisplayEntries(with: nextInputs)
                } else {
                    scheduleDisplayRefresh(with: nextInputs)
                }
            }
        }
    }
    let find = MeetingFindModel()
    enum Tab: Hashable { case summary, transcript }
    var tab: Tab
    var tickedSummaryItems: Set<Int> = []
    func focusFind() { tab = .transcript; find.requestFocus() }
    var compactHeader = false
    /// D-1199 item 25: 0...1 scroll progress driving the toolbar title opacity and 6 pt rise.
    var compactHeaderProgress: CGFloat = 0
    private(set) var turnsRevision = 0
    private(set) var turnsDisplayRevision = 0
    private(set) var seekRevision = 0
    private(set) var preparingTurns = false
    var revealPositionMs: Int64?
    var revealTurnID: Int?
    private(set) var turns: [MeetingPresentation.Turn] = []
    private(set) var visibleTurns: [MeetingPresentation.Turn] = []
    private(set) var displayEntries: [MeetingPresentation.TranscriptDisplayEntry] = []
    @ObservationIgnored private var turnDisplays: [MeetingPresentation.TurnDisplay] = []
    @ObservationIgnored private var turnPlaybackIndex = MeetingPresentation.TurnPlaybackIndex()
    @ObservationIgnored private var activeDisplayInputs: MeetingPresentation.TurnDisplayInputs
    @ObservationIgnored private var preparedDisplayInputs: MeetingPresentation.TurnDisplayInputs?
    @ObservationIgnored private var displaysMatchActiveInputs = false
    @ObservationIgnored private var speakerLookup: MeetingPresentation.SpeakerLookup
    @ObservationIgnored private var displayRefreshTask: Task<Void, Never>?
    private(set) var listeningTurns: [SpeakerTurn] = []
    private(set) var timelineReadout = TimelineReadout()
    private(set) var transcriptListening = TranscriptListening()
    private(set) var followRevision = 0
    @ObservationIgnored private var transcriptFollow = TranscriptFollow()
    var canFollowTranscript: Bool { transcriptFollow.allowsFollow(at:ProcessInfo.processInfo.systemUptime) }
    func handScrolledTranscript() { transcriptFollow.handScrolled(at:ProcessInfo.processInfo.systemUptime) }
    private func resumeTranscriptFollow() { transcriptFollow.stepped(); followRevision += 1 }
    var listeningHost: Int? { listen.turn.flatMap { transcriptListening.host(forListening:$0.index) } }
    func listenFromReadingTurn(_ id: Int) {
        guard frozen || MeetingNavigation.shared.detail === self else { return }
        guard turns.indices.contains(id), let target = transcriptListening.listeningIndex(forReading:id,at:Int64(positionMs)) else { return }
        let speaker = turns[id].speaker
        guard let local = listen.turns(of:speaker).firstIndex(where:{ $0.index == target }) else { return }
        if frozen { previewListening(speaker,index:local); resumeTranscriptFollow() }
        else { _ = listenTo(speaker,turnIndex:local) }
    }
    /// #118 review: turns are prepared off the main actor; a newer transcript, or closing the
    /// page, cancels a preparation still running, so its result never lands.
    @ObservationIgnored private var preparation: TurnPreparation?
    private(set) var shares: [String: Int] = [:]
    let fileURL: URL?
    let speakerSample:SpeakerSample
    let audio: SessionPlayback
    let listen: ListenController
    private let fileAccessLease: AnyObject?
    private let frozen: Bool
    private var fixturePosition = 192_000
    private var fixturePlaying = true
    init(meeting: LibraryMeeting, fileURL: URL? = nil, lease: AnyObject? = nil, frozen: Bool = false) {
        self.meeting = meeting; self.fileURL = fileURL?.standardizedFileURL; self.frozen = frozen
        tab = meeting.summaryMarkdown == nil ? .transcript : .summary
        let audio = SessionPlayback(); self.audio = audio; listen = ListenController(playback:audio); speakerSample=SpeakerSample(playback:audio)
        fileAccessLease = lease
        let initialInputs = MeetingPresentation.TurnDisplayInputs(
            durationMs: meeting.durationMs,
            speakers: meeting.speakers,
            mergedInto: meeting.mergedInto,
            backgroundSpeakers: meeting.backgroundSpeakerIDs,
            language: UXText.language,
            locale: UXText.locale
        )
        self.activeDisplayInputs = initialInputs
        self.speakerLookup = initialInputs.makeSpeakerLookup()
        shares = MeetingPresentation.shares(meeting)
        audio.onFailure = { NSApp.presentError($0) }
        prepareTurns()
    }
    private func currentTurnDisplayInputs() -> MeetingPresentation.TurnDisplayInputs {
        .init(
            durationMs: meeting.durationMs,
            speakers: meeting.speakers,
            mergedInto: meeting.mergedInto,
            backgroundSpeakers: meeting.backgroundSpeakerIDs,
            language: UXText.language,
            locale: UXText.locale
        )
    }
    private func refreshDisplayEntries(with inputs: MeetingPresentation.TurnDisplayInputs) {
        displayRefreshTask?.cancel()
        displayRefreshTask = nil
        let visible = MeetingPresentation.foregroundTurns(in: turns, background: inputs.backgroundSpeakers)
        visibleTurns = visible
        displayEntries = MeetingPresentation.displayEntries(for: turns, background: inputs.backgroundSpeakers)
        turnDisplays = (try? MeetingPresentation.turnDisplays(for: turns, inputs: inputs, cancellable: false)) ?? []
        turnPlaybackIndex = MeetingPresentation.TurnPlaybackIndex(visibleTurns: visible, allTurns: turns, background: inputs.backgroundSpeakers)
        preparedDisplayInputs = inputs
        displaysMatchActiveInputs = (activeDisplayInputs == inputs)
        turnsDisplayRevision &+= 1
    }
    private func scheduleDisplayRefresh(with inputs: MeetingPresentation.TurnDisplayInputs) {
        displayRefreshTask?.cancel()
        let snapshotTurns = turns
        let snapshotRevision = turnsRevision
        let work = Task.detached(priority: .userInitiated) {
            let visible = MeetingPresentation.foregroundTurns(in: snapshotTurns, background: inputs.backgroundSpeakers)
            try Task.checkCancellation()
            let entries = MeetingPresentation.displayEntries(for: snapshotTurns, background: inputs.backgroundSpeakers)
            try Task.checkCancellation()
            let displays = try MeetingPresentation.turnDisplays(for: snapshotTurns, inputs: inputs, cancellable: true)
            try Task.checkCancellation()
            let playbackIndex = try MeetingPresentation.TurnPlaybackIndex(visibleTurns: visible, allTurns: snapshotTurns, background: inputs.backgroundSpeakers, cancellable: true)
            try Task.checkCancellation()
            return (visible, entries, displays, playbackIndex)
        }
        displayRefreshTask = Task { [weak self] in
            let result = await withTaskCancellationHandler { try? await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, let result, let self else { return }
            guard self.turnsRevision == snapshotRevision, self.currentTurnDisplayInputs() == inputs else { return }
            self.displayRefreshTask = nil
            self.visibleTurns = result.0
            self.displayEntries = result.1
            self.turnDisplays = result.2
            self.turnPlaybackIndex = result.3
            self.preparedDisplayInputs = inputs
            self.activeDisplayInputs = inputs
            self.displaysMatchActiveInputs = true
            self.turnsDisplayRevision &+= 1
        }
    }
    private func prepareTurns() {
        displayRefreshTask?.cancel()
        displayRefreshTask = nil
        let inputs = currentTurnDisplayInputs()
        activeDisplayInputs = inputs
        speakerLookup = inputs.makeSpeakerLookup()
        // Screenshot and self-test fixtures render a fixed frame: prepared in place.
        if frozen {
            turns = MeetingPresentation.turns(meeting.transcriptItems,gaps:meeting.speakerGaps,endsBoundedByAudio:meeting.wordEndsBoundedByAudio)
            refreshDisplayEntries(with: inputs)
            turnsRevision &+= 1
            listeningTurns = meeting.speakerTurns; listen.setTurns(listeningTurns)
            timelineReadout = TimelineReadout(items:meeting.transcriptItems)
            transcriptListening = TranscriptListening(rows:turns,turns:listeningTurns)
            #if DEBUG
            if ProcessInfo.processInfo.environment["ZIRMETO_HOSTED_SCREENSHOTS"] == "1",
               let phase = LibraryLaunchContext.argument("-ZirmetoListeningPreview"), ["playing","finished"].contains(phase),
               let speaker = LibraryLaunchContext.argument("-ZirmetoListeningSpeaker") ?? meeting.speakers.first?.id {
                previewListening(speaker,index:phase == "finished" ? listen.turns(of:speaker).count-1 : 0,finished:phase == "finished")
            }
            #endif
            return
        }
        if preparation == nil {
            #if DEBUG
            if let prepare = Self.preparerForSelfTest {
                preparation = TurnPreparation(prepare:prepare) { [weak self] in self?.acceptTurns($0) }
            }
            #endif
            if preparation == nil { preparation = TurnPreparation { [weak self] in self?.acceptTurns($0) } }
        }
        preparingTurns = !meeting.transcriptItems.isEmpty
        preparation?.request(meeting.transcriptItems,gaps:meeting.speakerGaps,endsBoundedByAudio:meeting.wordEndsBoundedByAudio,displayInputs:inputs)
    }
    private func acceptTurns(_ turns: [MeetingPresentation.Turn]) {
        preparingTurns = false
        self.turns = turns
        let inputs = currentTurnDisplayInputs()
        activeDisplayInputs = inputs
        speakerLookup = inputs.makeSpeakerLookup()
        if let preparation {
            listeningTurns = preparation.speakerTurns; listen.setTurns(listeningTurns)
            timelineReadout = preparation.timelineReadout
            transcriptListening = preparation.transcriptListening
            if preparation.displayInputs == inputs {
                displayRefreshTask?.cancel()
                displayRefreshTask = nil
                visibleTurns = preparation.visibleTurns
                displayEntries = preparation.displayEntries
                turnDisplays = preparation.turnDisplays
                turnPlaybackIndex = preparation.turnPlaybackIndex
                preparedDisplayInputs = inputs
                displaysMatchActiveInputs = true
                turnsDisplayRevision &+= 1
                turnsRevision &+= 1
                return
            }
        }
        visibleTurns = MeetingPresentation.foregroundTurns(in: turns, background: inputs.backgroundSpeakers)
        displayEntries = MeetingPresentation.displayEntries(for: turns, background: inputs.backgroundSpeakers)
        turnDisplays = []
        preparedDisplayInputs = nil
        displaysMatchActiveInputs = false
        turnPlaybackIndex = MeetingPresentation.TurnPlaybackIndex()
        turnsDisplayRevision &+= 1
        turnsRevision &+= 1
        scheduleDisplayRefresh(with: inputs)
    }
    func currentTurn(at positionMs: Int64) -> Int? {
        _ = turnsDisplayRevision
        guard !visibleTurns.isEmpty else { return nil }
        if preparedDisplayInputs != nil {
            return turnPlaybackIndex.turnID(at: positionMs)
        }
        let bg = meeting.backgroundSpeakerIDs
        return visibleTurns.last { turn in
            if turn.items.contains(where: { $0.startMs <= positionMs && positionMs < $0.endMs }) {
                return true
            }
            return turn.asides.contains { aside in
                turns.indices.contains(aside.turn) &&
                !bg.contains(turns[aside.turn].speaker) &&
                turns[aside.turn].items.contains { $0.startMs <= positionMs && positionMs < $0.endMs }
            }
        }?.id
    }
    func cachedTurnDisplay(for turn: MeetingPresentation.Turn, language: ZirmetoLanguage, locale: Locale) -> MeetingPresentation.TurnDisplay {
        _ = turnsDisplayRevision
        let resolved = locale == .autoupdatingCurrent ? Locale.current : locale
        if displaysMatchActiveInputs,
           let prepared = preparedDisplayInputs,
           prepared.language == language,
           prepared.locale == resolved,
           turnDisplays.indices.contains(turn.id) {
            return turnDisplays[turn.id]
        }
        let inputs = (activeDisplayInputs.language == language && activeDisplayInputs.locale == resolved)
            ? activeDisplayInputs
            : MeetingPresentation.TurnDisplayInputs(
                durationMs: meeting.durationMs,
                speakers: meeting.speakers,
                mergedInto: meeting.mergedInto,
                backgroundSpeakers: meeting.backgroundSpeakerIDs,
                language: language,
                locale: resolved
            )
        let lookup = (speakerLookup.language == language && speakerLookup.locale == resolved) ? speakerLookup : inputs.makeSpeakerLookup()
        return MeetingPresentation.turnDisplay(for: turn, in: turns, inputs: inputs, speakerLookup: lookup)
    }
    func speaker(for id: String) -> MeetingSpeaker? {
        speakerLookup.speaker(for: id)
    }
    var canListenToSpeakers: Bool {
        TranscribingPresentation.canListenToSpeakers(
            state: meeting.state,
            canPlay: canPlay,
            isQueuedOrActive: TranscriptionQueue.shared.isQueuedOrActive(meeting.folder)
        )
    }
    @discardableResult func listenTo(_ speaker: String, turnIndex: Int? = nil) -> Bool {
        guard !frozen, canListenToSpeakers else { return false }
        speakerSample.cancel()
        PlayerController.pauseActive()
        let accepted = listen.start(speaker,in:playbackMeeting,turnIndex:turnIndex)
        if accepted { resumeTranscriptFollow() }; return accepted
    }
    func toggleSpeakerListening(_ speaker: String) {
        if let current = listen.speaker, (meeting.mergedInto[current] ?? current) == (meeting.mergedInto[speaker] ?? speaker) { stopListening() }
        else { listenTo(speaker) }
    }
    func speakerName(_ id: String) -> String {
        let language = UXText.language
        let locale = UXText.locale == .autoupdatingCurrent ? Locale.current : UXText.locale
        if speakerLookup.language == language && speakerLookup.locale == locale {
            return speakerLookup.displayName(for: id)
        }
        return meeting.speaker(for:id)?.displayName(language:language,locale:locale) ?? UXText.text("common.speaker.unnamed",["n":"1"])
    }
    var listeningPresentation: ListeningBarPresentation? {
        guard let turn = listen.turn, let first = listen.turns(of:turn.speaker).first else { return nil }
        let name = speakerName(turn.speaker)
        let previous = turn.index > 0 && listeningTurns.indices.contains(turn.index-1) ? listeningTurns[turn.index-1] : nil
        return .init(name:name,turn:turn,previous:previous,index:listen.index,count:listen.count,firstStartMs:first.startMs,language:UXText.language,locale:UXText.locale)
    }
    var canUseListeningShortcuts: Bool { canUseListeningShortcuts(in:NSApp.keyWindow) }
    // Commands observe model state only; AppKit focus is checked when invoked.
    var canUseListeningCommands: Bool { listen.active && canUseTranscriptCommands }
    private var canUseTranscriptCommands: Bool {
        canPlay && !find.focused && MeetingNavigation.shared.detail === self && !LibrarySearchModel.shared.visible &&
        MeetingRenameCoordinator.shared.presentation == nil && !MeetingDateTimeCoordinator.shared.showing && !MeetingExportCoordinator.shared.showing &&
        !RecordingDetailsCoordinator.shared.showing && !RecordCoordinator.shared.showingFirst &&
        CompanionSetup.shared.presenter != .library && !RecordingConfirmation.active
    }
    func canUseListeningShortcuts(in window: NSWindow?) -> Bool { listen.active && canUseTranscriptShortcuts(in:window) }
    var canUseTranscriptShortcuts: Bool { canUseTranscriptShortcuts(in:NSApp.keyWindow) }
    func canUseTranscriptShortcuts(in window: NSWindow?) -> Bool {
        guard canUseTranscriptCommands,
              let window, window.accessibilityIdentifier() == "zirmeto-library-window",
              window.attachedSheet == nil, NSApp.modalWindow == nil else { return false }
        return (window.firstResponder as? NSTextView)?.isEditable != true && (window.firstResponder as? NSTextField)?.isEditable != true
    }
    func canStepListeningTurn(_ direction: Int) -> Bool {
        guard direction == -1 || direction == 1 else { return false }
        _ = positionMs // Observe the clock as well as the selected turn after a manual seek.
        if frozen { return listen.active && (0..<listen.count).contains(listen.index+direction) }
        return listen.stepTarget(direction) != nil
    }
    func canStepListeningSpeaker(_ direction: Int) -> Bool {
        listen.speakerStepTarget(direction,order:meeting.speakers.map(\.id)) != nil
    }
    func stepListeningTurn(_ direction: Int) {
        let before = listen.turn?.index
        let accepted: Bool
        if frozen {
            accepted = canStepListeningTurn(direction)
            if accepted, let speaker = listen.speaker { previewListening(speaker,index:listen.index+direction) }
        } else if direction == 1 { accepted = listen.nextTurn() }
        else if direction == -1 { accepted = listen.previousTurn() }
        else { accepted = false }
        // A playhead-relative step can reselect the displayed upcoming turn in its lead-in.
        if accepted { resumeTranscriptFollow() }
        if accepted, before == listen.turn?.index { announceListeningTurn() }
    }
    func stepListeningSpeaker(_ direction: Int) {
        let before = listen.speaker
        if frozen {
            if let speaker = listen.speakerStepTarget(direction,order:meeting.speakers.map(\.id)) { previewListening(speaker) }
        } else { listen.stepSpeaker(direction,order:meeting.speakers.map(\.id)) }
        if before != listen.speaker { resumeTranscriptFollow() }
    }
    func playListeningAgain() {
        let before = listen.turn?.index
        if frozen { if let speaker = listen.speaker { previewListening(speaker); resumeTranscriptFollow() } }
        else if listen.playAgain() {
            resumeTranscriptFollow()
            if before == listen.turn?.index { announceListeningTurn() }
        }
    }
    func stopListening() { resetListeningAnnouncement(); if frozen { fixturePlaying = false }; listen.stopPlayback() }
    private func previewListening(_ speaker: String, index: Int = 0, finished: Bool = false) {
        #if DEBUG
        listen.preview(speaker,index:index,finished:finished)
        if let turn = listen.turn { fixturePosition = Int(finished ? turn.endMs+500 : turn.startMs); fixturePlaying = !finished }
        #endif
    }
    @ObservationIgnored private var announcedSpeaker: String?
    func resetListeningAnnouncement() { announcedSpeaker = nil }
    func announceListeningTurn() {
        guard listen.active, MeetingNavigation.shared.detail === self, let presentation = listeningPresentation else { return }
        let message = announcedSpeaker == listen.speaker ? presentation.announcement : presentation.speakerAnnouncement
        #if DEBUG
        if let sink = Self.announcementForSelfTest {
            announcedSpeaker = listen.speaker; sink(message); return
        }
        #endif
        guard !frozen, NSWorkspace.shared.isVoiceOverEnabled,
              let view = NSApp.windows.first(where: { $0.accessibilityIdentifier() == "zirmeto-library-window" && $0.isVisible })?.contentView else { return }
        announcedSpeaker = listen.speaker
        NSAccessibility.post(element:view,notification:.announcementRequested,userInfo:[
            .announcement:message,.priority:NSAccessibilityPriorityLevel.low.rawValue])
    }
    #if DEBUG
    /// ListeningSelfTest captures the production message without enabling VoiceOver.
    static var announcementForSelfTest: ((String) -> Void)?
    /// MeetingPreparationSelfTest controls when off-main preparation proceeds.
    static var preparerForSelfTest: TurnPreparation.Prepare?
    #endif
    /// After a Library update: a preparation an outage cancelled starts again.
    func resumePreparation() {
        preparation?.resume()
        let inputs = currentTurnDisplayInputs()
        if !frozen, preparation?.preparing != true, !turns.isEmpty,
           preparedDisplayInputs != inputs, displayRefreshTask == nil {
            scheduleDisplayRefresh(with: inputs)
        }
    }
    // Received audio uses the same asynchronous composition/transport as a
    // recorded meeting. Opening a page performs no synchronous demux or engine
    // setup on the UI thread. This private transport input changes no metadata.
    private var playbackMeeting: LibraryMeeting {
        guard meeting.state.origin == .received else { return meeting }
        var source = meeting; source.state.origin = .own
        source.audioTracks = meeting.audioFiles.map { .init(url:$0,startOffsetMs:0) }
        return source
    }
    var isPlaying: Bool { frozen ? fixturePlaying : audio.isPlaying }
    var positionMs: Int { frozen ? fixturePosition : Int(audio.positionMs) }
    var durationMs: Int { Int(meeting.durationMs ?? 0) }
    var canPlay: Bool { frozen || playbackMeeting.canPlaySession }
    var rate: Double { Double(audio.rate) }
    func toggle() {
        speakerSample.cancel()
        if frozen { fixturePlaying.toggle(); return }
        PlayerController.pauseActive(); audio.toggle(playbackMeeting)
    }
    func seek(_ ms: Int) {
        speakerSample.cancel()
        seekRevision &+= 1
        let ms = max(0, min(durationMs, ms))
        if frozen { fixturePosition = ms; return }
        audio.seek(playbackMeeting,toMs:Double(ms))
    }
    func playFrom(_ ms: Int) {
        speakerSample.cancel()
        seekRevision &+= 1
        let ms = max(0,min(durationMs,ms))
        if frozen { fixturePosition = ms; fixturePlaying = true; return }
        PlayerController.pauseActive()
        audio.play(playbackMeeting,fromMs:Double(ms))
    }
    func playSpeakerSample(_ range:Range<Int64>) {
        guard !frozen,MeetingNavigation.shared.detail === self else {return}
        stopListening();PlayerController.pauseActive()
        speakerSample.play(playbackMeeting,range:range)
    }
    func skip(_ seconds: Int) { seek(positionMs + seconds * 1000) }
    func cycleRate() {
        let rates: [Float] = [1, 1.25, 1.5, 2, 0.75]
        audio.rate = rates[((rates.firstIndex(of: audio.rate) ?? 0) + 1) % rates.count]
    }
    /// D116 (D-1289): cached 1-line previews for each marked moment, built off-thread.
    struct MomentPreview: Equatable, Sendable {
        let speaker: String?
        let text: String
    }
    private(set) var momentPreviews: [String: MomentPreview] = [:]
    var isFrozen: Bool { frozen }
    var canMarkMoment: Bool {
        !frozen && fileURL == nil && !meeting.metadataReadOnly &&
        (meeting.state.lifecycle == .saved || meeting.state.lifecycle == .recording) &&
        !LibraryMoveCoordinator.shared.busy && !LibraryStore.shared.offline && LibraryLocationModel.shared.cachedAvailable
    }
    func refreshMomentPreviews(
        liveSnapshot: LiveTranscriptSnapshot = .empty,
        usePublishedTurns: Bool = true
    ) async {
        let moments = meeting.moments
        guard !moments.isEmpty else {
            momentPreviews = [:]
            return
        }
        let turns = self.turns
        let background = meeting.backgroundSpeakerIDs
        let names = Dictionary(uniqueKeysWithValues: meeting.speakers.map {
            ($0.id, $0.displayName(language: UXText.language, locale: UXText.locale))
        })
        let searchSource = LiveTranscriptFind.searchSource(
            publishedTurnsReady: usePublishedTurns,
            hasPublishedTurns: !turns.isEmpty,
            hasLiveSegments: !liveSnapshot.segments.isEmpty
        )
        let effectiveTurns = usePublishedTurns ? turns : []
        let built = await Task.detached(priority: .userInitiated) {
            if searchSource == .published && !effectiveTurns.isEmpty {
                let index = MeetingMoments.PreviewIndex(turns: effectiveTurns, names: names, excluding: background)
                var result: [String: MomentPreview] = [:]
                result.reserveCapacity(moments.count)
                for moment in moments {
                    if let preview = index.preview(for: moment) {
                        result[moment.id] = MomentPreview(speaker: preview.speaker, text: preview.text)
                    }
                }
                return result
            }
            var result: [String: MomentPreview] = [:]
            result.reserveCapacity(moments.count)
            for moment in moments {
                if let label = MeetingMoments.normalizedLabel(moment.label) {
                    result[moment.id] = MomentPreview(speaker: nil, text: label)
                } else if let seg = liveSnapshot.coveringSegment(at: moment.atMs) {
                    let speaker = liveSnapshot.resolvedSpeaker(for: seg)?.name
                    result[moment.id] = MomentPreview(speaker: speaker, text: seg.text)
                }
            }
            return result
        }.value
        guard !Task.isCancelled else { return }
        momentPreviews = built
    }
    /// Interval-aware lookup in start-sorted live segments for the segment covering `atMs` (D130, BUG-CLASSES #1, #4).
    nonisolated static func liveSegmentIndex(covering atMs: Int64, in segments: [LiveTranscriptSegment]) -> Int? {
        LiveTranscriptCoverageIndex.coveringIndex(at: atMs, in: segments)
    }
    func resetAudioForUpdatedFiles() {
        speakerSample.cancel()
        resetListeningAnnouncement()
        listen.pageChanged()
    }
    func markCurrentMoment() {
        markMoment(atMs: Int64(positionMs))
    }
    func markMoment(atMs: Int64) {
        guard canMarkMoment else { return }
        let clamped = max(0, atMs)
        let folder = meeting.folder
        let id = meeting.id
        let durationMs = meeting.durationMs
        Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try MeetingMoments.mark(atMs: clamped, in: folder, id: id)
                }.value
                self.meeting.moments = result.moments
                if result.added {
                    LibraryStore.shared.refresh(affected: folder)
                    let position = LibraryFormat.compactPosition(clamped, durationMs: durationMs, locale: UXText.locale)
                    let message = UXText.text("moments.markedAt.a11y", ["position": position])
                    if let view = NSApp.windows.first(where: { $0.accessibilityIdentifier() == "zirmeto-library-window" && $0.isVisible })?.contentView {
                        NSAccessibility.post(element: view, notification: .announcementRequested, userInfo: [
                            .announcement: message,
                            .priority: NSAccessibilityPriorityLevel.high.rawValue,
                        ])
                    }
                }
            } catch {
                NSApp.presentError(error)
            }
        }
    }
    func removeMoment(id momentID: String) {
        guard canMarkMoment else { return }
        let folder = meeting.folder
        let id = meeting.id
        Task { [weak self] in
            guard let self else { return }
            do {
                let remaining = try await Task.detached(priority: .userInitiated) {
                    try MeetingMoments.remove(momentID: momentID, in: folder, id: id)
                }.value
                self.meeting.moments = remaining
                LibraryStore.shared.refresh(affected: folder)
            } catch {
                NSApp.presentError(error)
            }
        }
    }
    func seekToMoment(_ moment: MeetingMoment) {
        seek(Int(moment.atMs))
        revealPositionMs = moment.atMs
    }
    func reconcile(offline: Bool) { audio.reconcile(playbackMeeting,offline:offline) }
    /// A Library outage: playback stops and any preparation pauses, to resume on recovery.
    func suspend() { preparingTurns = false; speakerSample.cancel(); resetListeningAnnouncement(); preparation?.cancel(); displayRefreshTask?.cancel(); displayRefreshTask = nil; listen.pageChanged() }
    func close() { preparingTurns = false; speakerSample.cancel(); resetListeningAnnouncement(); preparation?.cancel(); preparation = nil; displayRefreshTask?.cancel(); displayRefreshTask = nil; listen.pageChanged() }
}
