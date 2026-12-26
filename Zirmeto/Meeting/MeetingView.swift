// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ZirmetoLibrary
import ZirmetoTranscription
import SwiftUI

struct MeetingView: View {
    @Bindable var model: MeetingDetailModel
    let format: LibraryFormat
    @AppStorage("ZirmetoCompanionSuggestionDismissed", store: RecordingPreferences.defaults) private var suggestionDismissed = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var handScrolling = false
    @State private var expandedBackgroundRuns: Set<String> = []
    @State private var momentsExpanded = true
    @State private var rename = MeetingRenameCoordinator.shared
    @State private var liveTranscript = LiveTranscriptFeed.shared
    @State private var scrollPosition = ScrollPosition(y: 0)
    @State private var findBarHeight: CGFloat = 52
    @State private var currentScrollOffset: CGFloat = 0
    @State private var currentRawOffset: CGFloat = 0
    @State private var currentTopInset: CGFloat = 0
    @State private var topFindHeaderPadding: CGFloat = 0
    @State private var paneHeaderHeight: CGFloat = 0
    @State private var pinnedHeaderHeight: CGFloat = 44
    @State private var maxScrollOffset: CGFloat = 0
    @State private var followingLive = true
    @State private var canonicalFolderKey: String?
    @State private var liveTransition = LiveTranscriptTransition()
    @State private var visibleLiveTimestamps: [String: Int64] = [:]
    @State private var showingSourcesPopover = false
    @State private var changingCapture = false
    @State private var explainingFallback = false
    @State private var sourceProblem = false
    var showsCompanionSuggestion: Bool { !suggestionDismissed && !CaptureCollection.shared.connected }
    private var meeting: LibraryMeeting { model.meeting }
    private var isRecordingOrSaving: Bool { meeting.state.lifecycle != .saved }
    private var recordingModel: RecordingPageModel? {
        isRecordingOrSaving ? RecordingPageModel.editor(for: meeting) : nil
    }
    private var isTranscribing: Bool {
        !isRecordingOrSaving && (TranscribingPresentation.isActive(meeting.state) || TranscriptionQueue.shared.isQueuedOrActive(meeting.folder))
    }
    private var activeCanonicalFolderKey: String? {
        canonicalFolderKey ?? liveTranscript.cachedCanonicalKey(for: meeting.folder)
    }
    private var currentLiveSnapshot: LiveTranscriptSnapshot {
        liveTranscript.snapshot(forCanonicalKey: activeCanonicalFolderKey)
    }
    private var publishedTurnsReadyForDisplay: Bool {
        liveTransition.publishedTurnsReadyForHandover(
            turns: model.turns,
            hasPublishedEntries: !model.displayEntries.isEmpty,
            isTranscribing: isTranscribing,
            preparingTurns: model.preparingTurns
        )
    }
    private var activeLiveSnapshot: LiveTranscriptSnapshot {
        liveTransition.effectiveSnapshot(
            current: currentLiveSnapshot,
            hasPublishedEntries: publishedTurnsReadyForDisplay
        )
    }
    private var liveFeedRevisionForMeeting: UInt64 {
        liveTranscript.revision(forCanonicalKey: activeCanonicalFolderKey)
    }
    private var isLiveOrAwaitingPublishedTurns: Bool {
        isRecordingOrSaving || isTranscribing || model.preparingTurns ||
        (meeting.state.transcript == .done && !meeting.transcriptItems.isEmpty && !publishedTurnsReadyForDisplay)
    }
    private var showsLiveTranscript: Bool {
        liveTransition.shouldShowLiveTranscript(
            current: currentLiveSnapshot,
            hasPublishedEntries: publishedTurnsReadyForDisplay,
            isRecordingOrSaving: isRecordingOrSaving,
            isTranscribing: isTranscribing
        )
    }
    private var hasLiveTranscriptContent: Bool { showsLiveTranscript && !activeLiveSnapshot.isEmpty }
    private var effectiveLiveSnapshotIdentity: LiveTranscriptTransition.SnapshotIdentity {
        liveTransition.effectiveSnapshotIdentity(
            current: currentLiveSnapshot,
            hasPublishedEntries: publishedTurnsReadyForDisplay
        )
    }
    private var observedTranscriptTail: ActiveTranscriptTail? {
        ActiveTranscriptTail.current(
            hasLiveTranscriptContent: hasLiveTranscriptContent,
            lastLiveRowID: activeLiveSnapshot.rows.last?.id,
            isTranscribing: isTranscribing,
            lastPublishedEntryID: publishedTurnsReadyForDisplay ? model.displayEntries.last?.id : nil,
            turnsRevision: model.turnsRevision
        )
    }
    /// M11: paragraphs only; an aside is shown inside its host.
    private var visibleTurns: [MeetingPresentation.Turn] { model.visibleTurns }
    private func name(_ speaker: String) -> String { model.speakerName(speaker) }
    private func asides(_ turn: MeetingPresentation.Turn, includeBackground: Bool = false) -> [MeetingTranscriptText.Aside] {
        guard !turn.asides.isEmpty else { return [] }
        let backgroundIDs = meeting.backgroundSpeakerIDs
        return turn.asides.compactMap { aside in
            guard model.turns.indices.contains(aside.turn) else { return nil }
            let asideTurn = model.turns[aside.turn]
            if includeBackground {
                // Inside an expanded background host, foreground asides are promoted to their own rows.
                if !backgroundIDs.contains(asideTurn.speaker) { return nil }
            } else {
                if backgroundIDs.contains(asideTurn.speaker) { return nil }
            }
            let speaker = model.speaker(for: asideTurn.speaker)
            return .init(id:aside.turn,listeningWords:model.transcriptListening.words(in:aside.turn,listeningTo:model.listen.turn?.index),
                         after:aside.after,name:name(asideTurn.speaker),items:asideTurn.items,
                         speakerInk:ZirmetoTheme.nsSpeakerInk(speaker),speakerWash:ZirmetoTheme.nsSpeakerWash(speaker))
        }
    }
    private var currentTurn: Int? {
        model.currentTurn(at: Int64(model.positionMs))
    }
    private func colour(_ speaker: MeetingSpeaker?) -> Color {
        ZirmetoTheme.speakerInk(speaker)
    }
    private var hasCaptureFailure: Bool {
        CaptureCollection.shared.hasFailure
    }
    private var hasMeetingNotices: Bool {
        hasCaptureFailure || RecordingOverview.libraryDiskLine != nil || isRecordingOrSaving || issueLine != nil
    }
    @ViewBuilder
    private var pinnedStatusStrip: some View {
        if let recModel = recordingModel {
            RecordingStatusStrip(
                model: recModel,
                sourceProblem: sourceProblem,
                showingSourcesPopover: $showingSourcesPopover,
                changingCapture: $changingCapture
            )
        } else if isTranscribing {
            TranscribingStatusView(meeting: meeting, horizontalPadding: 0)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(ZirmetoTheme.meetingPageBackground)
                .accessibilityIdentifier("meeting-transcribing")
        }
    }
    private var meetingNotices: some View {
        VStack(alignment: .leading, spacing: 14) {
            if hasCaptureFailure {
                CaptureFailureBanner()
            }
            if let line = RecordingOverview.libraryDiskLine { Text(line).foregroundStyle(ZirmetoTheme.warningNotice) }
            if let recModel = recordingModel {
                RecordingNoticesView(model: recModel, sourceProblem: sourceProblem, explainingFallback: $explainingFallback)
            }
            if !isRecordingOrSaving, let line = issueLine {
                InlineMeetingLine(id: line, actionID: meeting.state.transcript == .failed ? "common.tryAgain" : nil, action: meeting.state.transcript == .failed ? { TranscriptionQueue.shared.writeDown(model) } : nil).disabled(LibraryMoveCoordinator.shared.busy)
            }
        }
    }
    private func liveTurnRow(_ row: LiveTranscriptRow) -> some View {
        let segment = row.segment
        let speaker = row.resolvedSpeaker
        let item = LibraryTranscriptItem(
            speaker: speaker?.id ?? segment.trackId,
            startMs: segment.startMs,
            endMs: segment.endMs,
            text: segment.text
        )
        let turnTime = LibraryFormat.compactPosition(
            segment.startMs,
            durationMs: isRecordingOrSaving ? nil : meeting.durationMs,
            locale: UXText.locale
        )
        return HStack(alignment: .top, spacing: 20) {
            VStack(alignment: .leading, spacing: 2) {
                if row.showSpeakerHeader, let speaker {
                    HStack(spacing: 5) {
                        Text(speaker.name)
                            .fontWeight(.semibold)
                            .foregroundStyle(
                                ZirmetoTheme.speakerInk(
                                    colourIndex: speaker.colourIndex,
                                    unnamed: speaker.isProvisional
                                )
                            )
                            .lineLimit(1)
                            .accessibilityIdentifier("live-transcript-speaker-\(row.rowIndex)")
                        if speaker.isAutoRecognised {
                            autoTag
                                .accessibilityIdentifier("live-transcript-auto-\(row.rowIndex)")
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                Text(turnTime)
                    .font(.system(size: 11.5))
                    .foregroundStyle(ZirmetoTheme.secondaryInk)
                    .monospacedDigit()
            }
            .frame(width: 110, alignment: .leading)

            MeetingTranscriptText(
                items: [item],
                asides: [],
                positionMs: 0,
                seek: { _ in },
                canPlay: false,
                findRanges: model.find.liveRanges[row.id, default: []],
                selectedFindRange: model.find.selectedLiveMatch?.segmentID == row.id ? model.find.selectedLiveMatch?.range : nil,
                dark: colorScheme == .dark,
                muted: false
            )
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .id(row.id)
        .onAppear {
            visibleLiveTimestamps[row.id] = segment.startMs
        }
        .onDisappear {
            visibleLiveTimestamps.removeValue(forKey: row.id)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("live-transcript-row-\(row.rowIndex)")
    }
    @ViewBuilder
    private var transcriptContent: some View {
        if !isRecordingOrSaving && !isTranscribing && meeting.canWriteDown && meeting.state.transcript == .none {
            let stoppedPartial = meeting.isStoppedPartialTranscript
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(stoppedPartial ? UXText.text("transcribing.stopped.line") : UXText.mac("imported.notTranscribed"))
                    .foregroundStyle(ZirmetoTheme.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier(stoppedPartial ? "transcript-stopped-partial" : "transcript-not-transcribed")
                Button(stoppedPartial ? UXText.text("common.resume") : UXText.text("common.writeDown")) {
                    TranscriptionQueue.shared.writeDown(model)
                }
                .buttonStyle(PageSecondaryButtonStyle())
                .disabled(LibraryMoveCoordinator.shared.busy || TranscriptionQueue.shared.isStopping(meeting.folder))
                .accessibilityIdentifier("meeting-write-down")
            }
        }
        if !isRecordingOrSaving && meeting.hasNoSpeech {
            // A Library move disables Write down again only (the line disables it); the
            // permission hint's Open System Settings stays available, as in Recording details.
            NoSpeechTranscriptLine(action: meeting.canWriteDown ? { TranscriptionQueue.shared.writeDown(model) } : nil, meeting: meeting)
        }
        if !isRecordingOrSaving && !isTranscribing, showsCompanionSuggestion { companionCard }
        if !isRecordingOrSaving { MeetingSummarySection(model: model) }
        if !meeting.moments.isEmpty { markedMomentsCard }
        if showsLiveTranscript {
            let snapshot = activeLiveSnapshot
            if snapshot.isEmpty {
                if isRecordingOrSaving {
                    Text(UXText.text("live.listening"))
                        .font(.system(size: 13))
                        .foregroundStyle(ZirmetoTheme.ink2)
                        .padding(.top, 8)
                        .accessibilityIdentifier("live-transcript-listening")
                }
            } else {
                ForEach(snapshot.rows) { row in
                    liveTurnRow(row)
                }
                Color.clear
                    .frame(height: 1)
                    .id("live-transcript-tail")
            }
        }
        if publishedTurnsReadyForDisplay {
            MeetingTranscriptRows(model: model, expandedBackgroundRuns: $expandedBackgroundRuns)
        }
    }
    private func scrollToTail(_ tail: ActiveTranscriptTail, animated: Bool) {
        switch tail {
        case .liveSegment:
            scrollToLiveID("live-transcript-tail", anchor: .bottom, animated: animated)
        case .publishedEntry(let entryID, _):
            scrollToEntryID(entryID, anchor: .bottom, animated: animated)
        }
    }
    private var followLivePill: some View {
        Button {
            var findVisible = model.find.visible
            ActiveTranscriptTail.activateFollowLive(findVisible: &findVisible, followingLive: &followingLive)
            if !findVisible, model.find.visible {
                model.find.close()
            }
            model.handScrolledTranscript()
            if let tail = observedTranscriptTail {
                scrollToTail(tail, animated: !reduceMotion)
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.down")
                    .font(.system(size: 11, weight: .semibold))
                    .accessibilityHidden(true)
                Text(UXText.text("live.follow"))
                    .font(.system(size: 12, weight: .semibold))
            }
            .padding(.horizontal, 12)
            .frame(height: 28)
            .foregroundStyle(ZirmetoTheme.onInverse)
            .background(ZirmetoTheme.inverse, in: Capsule())
            .shadow(color: ZirmetoTheme.shadow, radius: 6, y: 2)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("meeting-follow-live")
    }
    private var bottomDock: some View {
        VStack(spacing: 8) {
            if ActiveTranscriptTail.shouldShowFollowPill(tail: observedTranscriptTail, followingLive: followingLive) {
                followLivePill
            }
            if let recModel = recordingModel {
                RecordingBottomDock(
                    model: recModel,
                    meeting: meeting,
                    momentCount: max(recModel.markedMomentCount, meeting.moments.count)
                )
            } else {
                if !isTranscribing, let presentation = model.listeningPresentation {
                    ListeningBar(model: model, presentation: presentation, colour: colour(model.listen.speaker.flatMap { model.speaker(for: $0) }))
                }
                playerBar
                    .animation(nil, value: model.listen.active)
            }
        }
        .padding(.horizontal, 28)
        .padding(.bottom, 10)
    }
    private struct TranscriptScrollMetrics: Equatable {
        var offset: CGFloat
        var rawOffset: CGFloat
        var topInset: CGFloat
        var maxOffset: CGFloat
    }

    private func updateCompactHeader(forOffset offset: CGFloat) {
        // D-1199 item 25: fade in and rise 6 pt over the 30 pt in which the big title slides under the toolbar.
        let progress = min(1, max(0, (offset - 18) / 30))
        if abs(model.compactHeaderProgress - progress) > 0.002 {
            model.compactHeaderProgress = progress
        }
        let shouldShowCompact = progress > 0.5
        if model.compactHeader != shouldShowCompact {
            model.compactHeader = shouldShowCompact
        }
    }

    private func scrollToTurn(_ turnID: Int, anchor: UnitPoint = .center, animated: Bool = false) {
        let entryID = MeetingPresentation.TranscriptDisplayEntry.turn(turnID).id
        if animated {
            withAnimation {
                scrollPosition.scrollTo(id: entryID, anchor: anchor)
            }
        } else {
            scrollPosition.scrollTo(id: entryID, anchor: anchor)
        }
    }

    private func scrollToLiveID(_ id: String, anchor: UnitPoint = .center, animated: Bool = false) {
        if animated {
            withAnimation {
                scrollPosition.scrollTo(id: id, anchor: anchor)
            }
        } else {
            scrollPosition.scrollTo(id: id, anchor: anchor)
        }
    }

    private func scrollToEntryID(_ entryID: String, anchor: UnitPoint = .bottom, animated: Bool = false) {
        if animated {
            withAnimation {
                scrollPosition.scrollTo(id: entryID, anchor: anchor)
            }
        } else {
            scrollPosition.scrollTo(id: entryID, anchor: anchor)
        }
    }

    private func updateTopFindHeaderSpacing(visible: Bool) {
        if visible {
            if currentScrollOffset <= 1 {
                topFindHeaderPadding = findBarHeight
            }
        } else if topFindHeaderPadding > 0 {
            let remaining = min(topFindHeaderPadding, max(0, currentScrollOffset))
            topFindHeaderPadding = remaining <= 1 ? 0 : remaining
        }
    }

    private var hasPinnedStatusStrip: Bool {
        recordingModel != nil || isTranscribing
    }
    private var isStatusStripPinned: Bool {
        hasPinnedStatusStrip && paneHeaderHeight > 1 && currentScrollOffset >= paneHeaderHeight + 26
    }
    private var extraFindTopInset: CGFloat {
        (model.find.visible && !hasPinnedStatusStrip) ? findBarHeight : 0
    }
    private var transcriptScrollBase: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                MeetingPaneHeader(model: model, format: format)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        if height > 1, abs(paneHeaderHeight - height) > 0.5 {
                            paneHeaderHeight = height
                        }
                    }
                if hasPinnedStatusStrip {
                    if isStatusStripPinned {
                        Color.clear.frame(height: pinnedHeaderHeight)
                    } else {
                        pinnedStatusStrip
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                                if height > 1, abs(pinnedHeaderHeight - height) > 0.5 {
                                    pinnedHeaderHeight = height
                                }
                            }
                    }
                }
                if hasMeetingNotices {
                    meetingNotices
                }
                transcriptContent
            }
            .padding(.horizontal, 44)
            .padding(.top, 12 + (hasPinnedStatusStrip ? 0 : topFindHeaderPadding))
            .padding(.bottom, 16)
            .background {
                LegacyScrollBarTopInsetBridge(topInset: extraFindTopInset)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if hasPinnedStatusStrip && model.find.visible {
                Color.clear.frame(height: findBarHeight)
            }
        }
        .scrollPosition($scrollPosition)
        .contentMargins(.top, extraFindTopInset, for: .scrollIndicators)
        .zirmetoTopScrollEdge(
            pinnedHeaderActive: isStatusStripPinned,
            pinnedHeaderHeight: pinnedHeaderHeight,
            headerApproaching: hasPinnedStatusStrip && !isStatusStripPinned && currentScrollOffset > 1,
            fadeRampDistance: model.find.visible ? 18 : 30,
            extraTopInset: extraFindTopInset
        )
        .modifier(MeetingScrollEdgeModifier())
        .accessibilityIdentifier("meeting-transcript")
        .onAppear { handleTranscriptAppear() }
        .onScrollPhaseChange { _, phase in
            handScrolling = phase == .tracking || phase == .interacting || phase == .decelerating
        }
        .onScrollGeometryChange(for: TranscriptScrollMetrics.self) { geometry in
            let topInset = geometry.contentInsets.top
            let rawOffset = geometry.contentOffset.y
            let offset = max(0, rawOffset + topInset)
            let maxOffset = max(
                0,
                geometry.contentSize.height + geometry.contentInsets.top + geometry.contentInsets.bottom - geometry.containerSize.height
            )
            return TranscriptScrollMetrics(offset: offset, rawOffset: rawOffset, topInset: topInset, maxOffset: maxOffset)
        } action: { _, metrics in
            handleScrollMetricsChange(metrics)
        }
    }

    private func handleTranscriptAppear() {
        updateTopFindHeaderSpacing(visible: model.find.visible)
        if let recModel = recordingModel {
            recModel.update(meeting)
            #if DEBUG
            if RecordingPageFixture.liveTranscriptEnabled {
                let youSpeaker = LiveSpeakerInfo(id: "me", name: UXText.text("live.speaker.you"), provenance: .track, colourIndex: 0)
                let remoteSpeaker = LiveSpeakerInfo(id: "track-remote-1", name: "Alex", provenance: .track, colourIndex: 1)
                var seeded: [LiveTranscriptSegment] = [
                    LiveTranscriptSegment(key: "seg-1", trackId: "mic", startMs: 4_000, endMs: 9_200, text: "Let's walk through the Q4 rollout timeline before we lock the release branch.", speaker: youSpeaker),
                    LiveTranscriptSegment(key: "seg-2", trackId: "remote-1", startMs: 11_500, endMs: 17_800, text: "Sounds good. Audio capture and export checks are green, and the remaining item is live preview.", speaker: remoteSpeaker),
                    LiveTranscriptSegment(key: "seg-3", trackId: "mic", startMs: 19_400, endMs: 25_100, text: "Great — once we confirm thermal headroom under load, we can cut the candidate build today.", speaker: youSpeaker)
                ]
                if LibraryLaunchContext.argument("-ZirmetoLongMeetingFixture") == "YES" {
                    for i in 4...30 {
                        let start = Int64(i * 10_000)
                        let speaker = (i % 2 == 0) ? remoteSpeaker : youSpeaker
                        seeded.append(LiveTranscriptSegment(
                            key: "seg-\(i)",
                            trackId: (i % 2 == 0) ? "remote-1" : "mic",
                            startMs: start,
                            endMs: start + 6_000,
                            text: "Update \(i): confirming rollout checklist, audio levels, and live transcript scroll headroom.",
                            speaker: speaker
                        ))
                    }
                }
                LiveTranscriptFeed.shared.seedForScreenshot(folder: meeting.folder, segments: seeded)
            }
            #endif
        }
        syncLiveTransition()
    }

    private func handleScrollMetricsChange(_ metrics: TranscriptScrollMetrics) {
        maxScrollOffset = metrics.maxOffset
        currentScrollOffset = metrics.offset
        currentRawOffset = metrics.rawOffset
        currentTopInset = metrics.topInset
        if model.find.visible {
            if topFindHeaderPadding < findBarHeight, metrics.offset < findBarHeight {
                let needed = metrics.offset <= 1 ? findBarHeight : min(findBarHeight, max(topFindHeaderPadding, findBarHeight - metrics.offset))
                if abs(needed - topFindHeaderPadding) > 0.5 {
                    topFindHeaderPadding = needed
                }
            }
        } else if topFindHeaderPadding > 0, metrics.offset < topFindHeaderPadding {
            topFindHeaderPadding = metrics.offset <= 1 ? 0 : max(0, metrics.offset)
        }
        updateCompactHeader(forOffset: max(0, metrics.offset - topFindHeaderPadding))
        if handScrolling {
            model.handScrolledTranscript()
            let isAtBottom = metrics.maxOffset <= 4 || metrics.offset >= metrics.maxOffset - 36
            if !isAtBottom && followingLive {
                followingLive = false
            } else if isAtBottom && !followingLive {
                followingLive = true
            }
        }
    }

    private var transcriptScrollLiveObserved: some View {
        transcriptScrollBase
            .task(id: meeting.libraryKey) {
                // Reopening an ongoing recording with an already-populated transcript must scroll
                // to the live tail on mount instead of stranding the reader at the oldest speech.
                await Task.yield()
                guard !Task.isCancelled else { return }
                let hasPendingReveal = model.revealTurnID != nil || model.revealPositionMs != nil
                if ActiveTranscriptTail.shouldScrollOnInitialMount(
                    tail: observedTranscriptTail,
                    followingLive: followingLive,
                    findVisible: model.find.visible,
                    hasPendingReveal: hasPendingReveal
                ), let tail = observedTranscriptTail {
                    scrollToTail(tail, animated: false)
                }
            }
            .onChange(of: observedTranscriptTail) { previousTail, tail in
                guard ActiveTranscriptTail.shouldAutoScroll(
                    from: previousTail,
                    to: tail,
                    followingLive: followingLive,
                    findVisible: model.find.visible
                ), let tail else { return }
                scrollToTail(tail, animated: !reduceMotion)
            }
            .onChange(of: liveFeedRevisionForMeeting) { _, _ in
                syncLiveTransition()
            }
            .onChange(of: isLiveOrAwaitingPublishedTurns) { _, _ in
                syncLiveTransition()
            }
            .onChange(of: followingLive) { _, _ in
                syncLiveTransition()
            }
            .onChange(of: visibleLiveTimestamps) { _, _ in
                if !followingLive { syncLiveTransition() }
            }
            .onChange(of: publishedTurnsReadyForDisplay) { _, ready in
                if ready { attemptLiveToPublishedHandover() }
            }
            .onChange(of: model.turnsRevision) { _, _ in
                attemptLiveToPublishedHandover()
            }
            .onChange(of: model.preparingTurns) { _, _ in
                attemptLiveToPublishedHandover()
            }
            .onChange(of: isTranscribing) { _, _ in
                attemptLiveToPublishedHandover()
            }
    }

    private func attemptLiveToPublishedHandover() {
        guard !model.displayEntries.isEmpty else { return }
        if let targetTurnID = liveTransition.consumeAnchorForPublishedTurns(
            turns: model.turns,
            visibleTurns: visibleTurns,
            background: meeting.backgroundSpeakerIDs,
            isTranscribing: isTranscribing,
            preparingTurns: model.preparingTurns
        ) {
            scheduleHandoverScroll(to: targetTurnID)
        }
    }

    private func scheduleHandoverScroll(to targetTurnID: Int) {
        Task { @MainActor in
            await Task.yield()
            scrollToTurn(targetTurnID, anchor: .top)
        }
    }

    private var transcriptScrollNavigationObserved: some View {
        transcriptScrollLiveObserved
            .onChange(of: model.find.visible) { _, visible in
                updateTopFindHeaderSpacing(visible: visible)
            }
            .onChange(of: model.find.navigationRequestID) { _, _ in
                guard let target = model.find.navigationTarget else { return }
                model.handScrolledTranscript()
                followingLive = false
                switch target {
                case .turn(let paragraphID):
                    scrollToTurn(paragraphID)
                case .liveSegment(let segmentID):
                    if let targetMatch = model.find.selectedLiveMatch, targetMatch.segmentID == segmentID {
                        liveTransition.recordReadingAnchor(timestampMs: targetMatch.startMs)
                        attemptLiveToPublishedHandover()
                    }
                    if !publishedTurnsReadyForDisplay {
                        scrollToLiveID(segmentID, anchor: .center)
                    }
                }
            }
            .onChange(of: model.isPlaying) { _, playing in
                if playing { followingLive = false }
            }
            .onChange(of: model.seekRevision) { _, _ in
                followingLive = false
            }
            .task(id: RevealRequest(tab: model.tab, revision: model.turnsRevision,
                                    publishedTurnsReady: publishedTurnsReadyForDisplay,
                                    turn: model.revealTurnID, position: model.revealPositionMs)) {
                guard model.tab == .transcript else { return }
                // A tab switch inserts lazy transcript rows; reveal only after they mount.
                await Task.yield()
                guard !Task.isCancelled else { return }
                if model.revealTurnID != nil || model.revealPositionMs != nil {
                    revealSearchHit()
                } else if publishedTurnsReadyForDisplay,
                          ActiveTranscriptTail.shouldFollowPlayback(tail: observedTranscriptTail, followingLive: followingLive),
                          let turn = model.listeningHost {
                    scrollToTurn(turn)
                }
            }
            .onChange(of: model.followRevision) { _, _ in
                followingLive = false
                if publishedTurnsReadyForDisplay, let host = model.listeningHost {
                    scrollToTurn(host, animated: !reduceMotion)
                }
            }
            .onChange(of: model.listen.turn?.index) { _, _ in
                guard ActiveTranscriptTail.shouldFollowPlayback(tail: observedTranscriptTail, followingLive: followingLive) else { return }
                if model.canFollowTranscript, let host = model.listeningHost {
                    scrollToTurn(host, animated: !reduceMotion)
                }
            }
            .onChange(of: currentTurn) { _, turn in
                guard ActiveTranscriptTail.shouldFollowPlayback(tail: observedTranscriptTail, followingLive: followingLive) else { return }
                if model.canFollowTranscript, let turn = model.transcriptListening.followHost(forReading: turn, listeningTo: model.listen.turn?.index) {
                    scrollToTurn(turn, animated: !reduceMotion)
                }
            }
            .onChange(of: isTranscribing) { wasTranscribing, nowTranscribing in
                guard wasTranscribing, !nowTranscribing else { return }
                let window = TranscribingFocusSafety.libraryWindow
                TranscribingFocusSafety.clearFallbackActionFocus(in: window)
                Task { @MainActor in
                    await Task.yield()
                    TranscribingFocusSafety.clearFallbackActionFocus(in: window)
                }
            }
    }

    private var transcriptDockContainer: some View {
        Group {
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                transcriptScrollNavigationObserved.safeAreaInset(edge: .bottom, spacing: 0) {
                    bottomDock
                }
            } else {
                VStack(spacing: 0) {
                    transcriptScrollNavigationObserved
                    bottomDock.padding(.top, 6)
                }
            }
            #else
            VStack(spacing: 0) {
                transcriptScrollNavigationObserved
                bottomDock.padding(.top, 6)
            }
            #endif
        }
        .overlay(alignment: .topLeading) {
            #if DEBUG
            if ProcessInfo.processInfo.environment["ZIRMETO_HOSTED_SCREENSHOTS"] == "1" {
                Text(verbatim: "offset=\(Int(currentScrollOffset.rounded()));max=\(Int(maxScrollOffset.rounded()));locked=0;sel=\(model.find.selected?.paragraph.description ?? "none");rawY=\(Int(currentRawOffset.rounded()));inTop=\(Int(currentTopInset.rounded()))")
                    .font(.system(size: 1))
                    .opacity(0.001)
                    .frame(width: 1, height: 1)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("meeting-transcript-scroll-state")
            }
            #endif
        }
        .overlay(alignment: .top) {
            topOverlayChrome
        }
    }

    @ViewBuilder
    private var topOverlayChrome: some View {
        if model.find.visible || isStatusStripPinned {
            VStack(spacing: 0) {
                if model.find.visible {
                    MeetingFindBar(model: model.find) { model.tab = .transcript }
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                            if height > 1, abs(findBarHeight - height) > 0.5 {
                                findBarHeight = height
                                if model.find.visible, topFindHeaderPadding > 0, currentScrollOffset <= 1 {
                                    topFindHeaderPadding = height
                                }
                            }
                        }
                }
                if isStatusStripPinned {
                    pinnedStatusStrip
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                            if height > 1, abs(pinnedHeaderHeight - height) > 0.5 {
                                pinnedHeaderHeight = height
                            }
                        }
                        .padding(.horizontal, 44)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(ZirmetoTheme.meetingPageBackground)
                }
            }
        }
    }

    var body: some View {
        transcriptDockContainer
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: model.listen.active)
        .font(.system(size: 13)).foregroundStyle(ZirmetoTheme.ink)
        .background(ZirmetoTheme.meetingPageBackground)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(isRecordingOrSaving ? "recording-page" : "meeting-page")
        .focusedSceneValue(\.listeningMeeting, model)
        .sheet(isPresented: $changingCapture) {
            if let recModel = recordingModel {
                WhatIsRecordedView(model: recModel)
            }
        }
        .sheet(isPresented: $explainingFallback) {
            VStack(alignment: .leading, spacing: 18) {
                Text(UXText.text("errors.othersFallback.why.title")).font(.system(size: 20, weight: .bold))
                Text(UXText.text("errors.othersFallback.why.body")).foregroundStyle(ZirmetoTheme.ink2).fixedSize(horizontal: false, vertical: true)
                HStack { Spacer(); Button(UXText.text("common.close")) { explainingFallback = false }.inkProminentButton().keyboardShortcut(.defaultAction) }
            }.font(.system(size: 13)).padding(26).frame(width: 480).onExitCommand { explainingFallback = false }
        }
        .task(id: meeting.folder) {
            let resolved = await liveTranscript.resolveCanonicalKey(for: meeting.folder)
            guard !Task.isCancelled else { return }
            canonicalFolderKey = resolved
            syncLiveTransition()
        }
        .task(id: "\(meeting.libraryKey)#\(LibraryStore.shared.revision)#\(LibraryLocationModel.shared.roots.first?.path ?? "")") {
            await LibraryLocationModel.shared.refreshAvailability()
        }
        // D52: the live source line comes from session.json only (GNOME live_problem).
        .task(id: "\(meeting.libraryKey)#\(LibraryStore.shared.revision)#\(meeting.state.lifecycle)") {
            guard isRecordingOrSaving else { sourceProblem = false; return }
            let folder = meeting.folder
            let problem = await Task.detached {
                RecordingDetailsReport.liveSourceProblem(session: RecordingDetailsReport.Inputs.load(folder: folder, lifecycle: .recording, title: "", transcriptDone: false).session)
            }.value
            if !Task.isCancelled { sourceProblem = problem }
        }
        .task(id: FindRequest(query: model.find.query, revision: model.turnsRevision,
                              publishedTurnsReady: publishedTurnsReadyForDisplay,
                              liveSnapshot: effectiveLiveSnapshotIdentity,
                              language: UXText.language.rawValue, locale: UXText.locale.identifier,
                              names: meeting.speakerDisplayNames, mergedInto: meeting.mergedInto,
                              background: meeting.backgroundSpeakerIDs)) {
            await model.find.search(
                turns: model.turns,
                liveSegments: activeLiveSnapshot.segments,
                usePublishedTurns: publishedTurnsReadyForDisplay,
                meeting: meeting,
                language: UXText.language,
                locale: UXText.locale
            )
        }
        .task(id: MomentPreviewRequest(moments: meeting.moments, revision: model.turnsRevision,
                                       publishedTurnsReady: publishedTurnsReadyForDisplay,
                                       liveSnapshot: effectiveLiveSnapshotIdentity,
                                       language: UXText.language.rawValue, locale: UXText.locale.identifier,
                                       names: meeting.speakerDisplayNames, background: meeting.backgroundSpeakerIDs)) {
            await model.refreshMomentPreviews(
                liveSnapshot: activeLiveSnapshot,
                usePublishedTurns: publishedTurnsReadyForDisplay
            )
        }
        .onChange(of: meeting.title) { _, _ in recordingModel?.update(meeting) }
        .onChange(of: meeting.state.lifecycle) { _, _ in
            recordingModel?.update(meeting)
            if !isRecordingOrSaving {
                showingSourcesPopover = false
                changingCapture = false
                explainingFallback = false
            }
        }
        .onChange(of: meeting.state.liveMs) { _, _ in recordingModel?.update(meeting) }
        .onChange(of: meeting.audioTracks) { _, _ in recordingModel?.update(meeting) }
        .onChange(of: meeting.moments) { _, _ in recordingModel?.update(meeting) }
        .onDisappear { recordingModel?.flush() }
        .onChange(of: meeting.libraryKey) { _, newKey in
            currentScrollOffset = 0
            currentRawOffset = 0
            currentTopInset = 0
            topFindHeaderPadding = 0
            maxScrollOffset = 0
            followingLive = true
            canonicalFolderKey = liveTranscript.cachedCanonicalKey(for: meeting.folder)
            liveTransition.reset(for: newKey)
            visibleLiveTimestamps = [:]
            showingSourcesPopover = false
            changingCapture = false
            explainingFallback = false
            sourceProblem = false
            expandedBackgroundRuns = []
            model.compactHeader = false
            model.compactHeaderProgress = 0
        }
    }
    private func syncLiveTransition() {
        if let targetTurnID = liveTransition.updateAndAttemptHandover(
            meetingKey: meeting.libraryKey,
            liveSnapshot: currentLiveSnapshot,
            turns: model.turns,
            visibleTurns: visibleTurns,
            hasPublishedEntries: !model.displayEntries.isEmpty,
            background: meeting.backgroundSpeakerIDs,
            isLiveOrPreparing: isLiveOrAwaitingPublishedTurns,
            isTranscribing: isTranscribing,
            preparingTurns: model.preparingTurns,
            followingLive: followingLive,
            topVisibleTimestampMs: visibleLiveTimestamps.values.min()
        ) {
            scheduleHandoverScroll(to: targetTurnID)
        }
    }
    private func revealSearchHit() {
        guard model.tab == .transcript else { return }
        if !publishedTurnsReadyForDisplay {
            if let positionMs = model.revealPositionMs,
               let liveSeg = activeLiveSnapshot.coveringSegment(at: positionMs) {
                followingLive = false
                liveTransition.recordReadingAnchor(timestampMs: liveSeg.startMs)
                model.revealTurnID = nil
                model.revealPositionMs = nil
                attemptLiveToPublishedHandover()
                if !publishedTurnsReadyForDisplay {
                    scrollToLiveID(liveSeg.id, anchor: .center)
                }
            }
            return
        }
        let exact = model.revealTurnID.flatMap { id in visibleTurns.first { $0.id == id } }
        let fallbackID = model.revealPositionMs.flatMap { MeetingPresentation.readingTurn(at: $0, in: model.turns, background: meeting.backgroundSpeakerIDs) }
        let fallback = fallbackID.flatMap { id in visibleTurns.first { $0.id == id } }
        guard let target = exact ?? fallback else { return }
        followingLive = false
        scrollToTurn(target.id)
        model.revealTurnID = nil; model.revealPositionMs = nil
    }
    private struct RevealRequest: Equatable {
        let tab: MeetingDetailModel.Tab
        let revision: Int
        let publishedTurnsReady: Bool
        let turn: Int?
        let position: Int64?
    }
    private struct FindRequest: Hashable {
        let query: String
        let revision: Int
        let publishedTurnsReady: Bool
        let liveSnapshot: LiveTranscriptTransition.SnapshotIdentity
        let language: String
        let locale: String
        let names: [String:String]
        let mergedInto: [String:String]
        let background: Set<String>
    }
    private struct MomentPreviewRequest: Hashable {
        let moments: [MeetingMoment]
        let revision: Int
        let publishedTurnsReady: Bool
        let liveSnapshot: LiveTranscriptTransition.SnapshotIdentity
        let language: String
        let locale: String
        let names: [String: String]
        let background: Set<String>
    }

    private var autoTag: some View {
        Text(UXText.text("common.autoTag")).font(.system(size: 10.5)).foregroundStyle(ZirmetoTheme.secondaryInk).padding(.horizontal, 4)
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(ZirmetoTheme.secondaryTagStroke))
            .help(UXText.text("common.autoTag.tooltip"))
    }
    private var issueLine: String? {
        if meeting.state.transcript == .failed { return "errors.transcribeFailed.line" }
        if meeting.state.transcript == .damaged { return "errors.transcriptDamaged.line" }
        return nil
    }
    private var markedMomentsCard: some View {
        let heading = UXText.text("moments.card.heading", ["count": String(meeting.moments.count)])
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                momentsExpanded.toggle()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "bookmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(ZirmetoTheme.ink2)
                        .accessibilityHidden(true)
                    Text(heading)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(ZirmetoTheme.ink)
                    Spacer(minLength: 8)
                    Image(systemName: momentsExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(ZirmetoTheme.ink3)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(UXText.text("moments.card.toggle.a11y"))
            .accessibilityValue(heading)
            .accessibilityIdentifier("meeting-moments-toggle")

            if momentsExpanded {
                Rectangle().fill(ZirmetoTheme.lineSoft).frame(height: 1)
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(meeting.moments.enumerated()), id: \.element.id) { index, moment in
                        if index > 0 {
                            Rectangle().fill(ZirmetoTheme.lineSoft).frame(height: 1).padding(.leading, 14)
                        }
                        markedMomentRow(moment)
                    }
                }
            }
        }
        .background(ZirmetoTheme.surface, in: RoundedRectangle(cornerRadius: 10))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).stroke(ZirmetoTheme.cardStroke) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meeting-moments-card")
    }
    private func markedMomentRowContent(position: String, preview: MeetingDetailModel.MomentPreview?, canMark: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(position)
                .font(.system(size: 11.5))
                .monospacedDigit()
                .foregroundStyle(ZirmetoTheme.secondaryInk)
                .frame(minWidth: 42, alignment: .leading)
            if let preview {
                if let speaker = preview.speaker {
                    (Text(speaker).fontWeight(.semibold).foregroundColor(ZirmetoTheme.ink)
                     + Text(": " + preview.text).foregroundColor(ZirmetoTheme.ink2))
                        .font(.system(size: 12.5))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(preview.text)
                        .font(.system(size: 12.5))
                        .foregroundStyle(ZirmetoTheme.ink2)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                Spacer(minLength: 0)
            }
        }
        .padding(.vertical, 8)
        .padding(.leading, 14)
        .padding(.trailing, canMark ? 4 : 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
    private func markedMomentRow(_ moment: MeetingMoment) -> some View {
        let position = LibraryFormat.compactPosition(
            moment.atMs,
            durationMs: isRecordingOrSaving ? nil : meeting.durationMs,
            locale: UXText.locale
        )
        let preview = model.momentPreviews[moment.id]
        let canMark = model.canMarkMoment
        // D130: expose playback seek (`moments.seek.a11y`) only when playback is available.
        // During Recording/Saving (no playback), scroll to the matching live segment if one
        // covers `atMs`, otherwise render a non-interactive row (keeping only Remove interactive).
        let liveTargetSegment = !model.canPlay ? activeLiveSnapshot.coveringSegment(at: moment.atMs) : nil
        return HStack(spacing: 10) {
            if model.canPlay {
                Button {
                    followingLive = false
                    if publishedTurnsReadyForDisplay {
                        model.seekToMoment(moment)
                    } else {
                        model.seek(Int(moment.atMs))
                        if let liveSeg = activeLiveSnapshot.coveringSegment(at: moment.atMs) {
                            liveTransition.recordReadingAnchor(timestampMs: liveSeg.startMs)
                            attemptLiveToPublishedHandover()
                            if !publishedTurnsReadyForDisplay {
                                scrollToLiveID(liveSeg.id, anchor: .center, animated: !reduceMotion)
                            }
                        }
                    }
                } label: {
                    markedMomentRowContent(position: position, preview: preview, canMark: canMark)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(UXText.text("moments.seek.a11y", ["position": position]))
                .accessibilityIdentifier("meeting-moment-" + moment.id)
            } else if let liveTargetSegment {
                Button {
                    followingLive = false
                    liveTransition.recordReadingAnchor(timestampMs: liveTargetSegment.startMs)
                    scrollToLiveID(liveTargetSegment.id, anchor: .center, animated: !reduceMotion)
                } label: {
                    markedMomentRowContent(position: position, preview: preview, canMark: canMark)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(preview.map { "\(position), \($0.text)" } ?? position)
                .accessibilityIdentifier("meeting-moment-" + moment.id)
            } else {
                markedMomentRowContent(position: position, preview: preview, canMark: canMark)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("meeting-moment-" + moment.id)
            }

            if canMark {
                Button {
                    model.removeMoment(id: moment.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(ZirmetoTheme.ink3)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, 8)
                .help(UXText.text("moments.remove"))
                .accessibilityLabel(UXText.text("moments.remove"))
                .accessibilityIdentifier("meeting-moment-remove-" + moment.id)
            }
        }
    }
    private var companionCard: some View {
        HStack(alignment: .top, spacing: 15) {
            Image(systemName: "macwindow").foregroundStyle(ZirmetoTheme.accentInk).font(.system(size: 18)).padding(.top, 3).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(UXText.text("meeting.companionCard.title")).fontWeight(.semibold)
                Text(UXText.text("meeting.companionCard.body")).lineSpacing(4)
                HStack(spacing: 16) {
                    Button(UXText.text("meeting.companionCard.setUp")) {
                        CompanionSetup.shared.presenter = .library
                    }.buttonStyle(.plain).fontWeight(.semibold).foregroundStyle(ZirmetoTheme.ink)
                        .padding(.horizontal, 14).frame(height: 32).background(ZirmetoTheme.neutralPillFill, in: RoundedRectangle(cornerRadius: 6))
                    Button(UXText.text("common.notNow")) { suggestionDismissed = true }
                        .buttonStyle(.plain)
                        .foregroundStyle(ZirmetoTheme.accentInk)
                        .accessibilityIdentifier("meeting-suggestion-not-now")
                }.padding(.top, 6)
            }
            Spacer(minLength: 0)
        }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(ZirmetoTheme.surface, in: RoundedRectangle(cornerRadius: 7))
            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(ZirmetoTheme.cardStroke) }
            .accessibilityElement(children: .contain).accessibilityLabel(UXText.text("meeting.companionCard.a11y")).accessibilityIdentifier("meeting-companion-card")
    }
    private var playerTransport: some View {
        HStack(spacing: 6) {
            Button { model.skip(-10) } label: {
                Image(systemName: "gobackward.10")
                    .font(.system(size: 16))
                    .frame(width: 30, height: 30)
            }
            .help(UXText.text("player.back10")).accessibilityLabel(UXText.text("player.back10"))
            Button { model.toggle() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(ZirmetoTheme.onAccent)
                    .frame(width: 34, height: 34)
                    .background(ZirmetoTheme.accentStrong, in: Circle())
            }.accessibilityLabel(UXText.text(model.isPlaying ? "player.pause" : "common.play")).accessibilityIdentifier("meeting-play")
            Button { model.skip(10) } label: {
                Image(systemName: "goforward.10")
                    .font(.system(size: 16))
                    .frame(width: 30, height: 30)
            }
            .help(UXText.text("player.forward10")).accessibilityLabel(UXText.text("player.forward10"))
        }.fixedSize()
    }
    private var playerTimeline: some View {
        let durationText = LibraryFormat.playerTime(Int64(model.durationMs), durationMs: Int64(model.durationMs), locale: UXText.locale)
        return HStack(spacing: 10) {
            ZStack(alignment: .trailing) {
                Text(durationText)
                    .monospacedDigit()
                    .font(.system(size: 11.5))
                    .hidden()
                    .accessibilityHidden(true)
                Text(LibraryFormat.playerTime(Int64(model.positionMs), durationMs: Int64(model.durationMs), locale: UXText.locale))
                    .monospacedDigit().foregroundStyle(ZirmetoTheme.secondaryInk)
                    .font(.system(size: 11.5)).accessibilityIdentifier("meeting-elapsed")
            }.fixedSize()
            MeetingPositionSlider(position:Binding(get:{ Double(model.positionMs) },set:{ followingLive = false; model.seek(Int($0)) }),duration:Double(max(1,model.durationMs)),
                                  readout:isTranscribing ? TimelineReadout() : model.timelineReadout,
                                  names:isTranscribing ? [:] : meeting.speakerDisplayNames,
                                  timeline:isTranscribing ? ListeningTimeline() : model.listen.timeline)
                .frame(minWidth:80,maxWidth:.infinity).frame(height:22)
            Text(durationText)
                .monospacedDigit().foregroundStyle(ZirmetoTheme.secondaryInk)
                .font(.system(size: 11.5)).accessibilityIdentifier("meeting-duration").fixedSize()
        }
    }
    private var playerRate: some View {
        Button(UXText.text("format.playbackRate", ["rate": model.rate.formatted(.number.precision(.fractionLength(0...2)).locale(UXText.locale))])) { model.cycleRate() }
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(ZirmetoTheme.ink)
            .padding(.horizontal, 4)
            .frame(height: 24)
            .fixedSize()
            .accessibilityIdentifier("meeting-speed")
            .accessibilityLabel(UXText.text("player.speed.a11y",["rate":UXText.text("format.playbackRate",["rate":model.rate.formatted(.number.precision(.fractionLength(0...2)).locale(UXText.locale))])]))
    }
    private var playerMarkMoment: some View {
        Button { model.markCurrentMoment() } label: {
            Image(systemName: "bookmark")
                .font(.system(size: 13))
                .foregroundStyle(ZirmetoTheme.ink)
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
        .disabled(!model.canMarkMoment && !model.isFrozen)
        .allowsHitTesting(!model.isFrozen)
        .help(UXText.text("moments.markThisMoment"))
        .accessibilityLabel(UXText.text("moments.markThisMoment"))
        .accessibilityIdentifier("meeting-mark-moment")
        .fixedSize()
    }
    private var playerBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { playerTransport; playerTimeline; playerRate; playerMarkMoment }
            VStack(spacing: 6) {
                playerTimeline
                HStack { playerTransport; Spacer(minLength: 8); playerRate; playerMarkMoment }
            }
        }
        .buttonStyle(.plain)
        .padding(.leading, 8)
        .padding(.trailing, 16)
        .frame(minHeight: 44)
        .modifier(FloatingGlassCapsuleModifier())
        .disabled(!model.canPlay)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(UXText.text("player.a11y"))
    }

}

private struct MeetingScrollEdgeModifier: ViewModifier {
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            content
                .scrollEdgeEffectStyle(.soft, for: .bottom)
        } else {
            content
        }
        #else
        content
        #endif
    }
}

struct FloatingGlassCapsuleModifier: ViewModifier {
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let dark = scheme == .dark
        Group {
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                content.glassEffect(.regular.tint(ZirmetoTheme.legacySidebarTint), in: .capsule)
            } else {
                content.background {
                    LegacyTintedSidebarBackground()
                        .clipShape(Capsule())
                }
            }
            #else
            content.background {
                LegacyTintedSidebarBackground()
                    .clipShape(Capsule())
            }
            #endif
        }
        .overlay {
            Capsule().strokeBorder(ZirmetoTheme.cardStroke, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .shadow(color: dark ? ZirmetoTheme.shadow : ZirmetoTheme.ink.opacity(0.18),
                radius: dark ? 10 : 16, y: dark ? 5 : 7)
    }
}

struct NoSpeechTranscriptLine: View {
    let action: (() -> Void)?
    /// The meeting page passes its meeting: when Recording details would show the D58.3 hint (a
    /// fully silent native This computer side), the same hint and action follow this line (L2).
    var meeting: LibraryMeeting? = nil
    @State private var permissionHint = false
    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            HStack(alignment:.firstTextBaseline,spacing:12) {
                Text(UXText.text("transcript.noSpeech")).foregroundStyle(ZirmetoTheme.secondaryInk)
                    .fixedSize(horizontal:false,vertical:true).frame(maxWidth:.infinity,alignment:.leading)
                    .accessibilityIdentifier("transcript-no-speech")
                if let action {
                    Button(UXText.text("transcript.writeDownAgain"),action:action)
                        .buttonStyle(PageSecondaryButtonStyle())
                        .disabled(LibraryMoveCoordinator.shared.busy)
                        .accessibilityIdentifier("transcript-write-down-again")
                }
            }
            if permissionHint {
                HStack(alignment:.firstTextBaseline,spacing:12) {
                    Text(UXText.text("details.sources.silent.othersPermissionHint")).font(.callout).foregroundStyle(ZirmetoTheme.secondaryInk)
                        .fixedSize(horizontal:false,vertical:true).frame(maxWidth:.infinity,alignment:.leading)
                        .accessibilityIdentifier("transcript-no-speech-permission-hint")
                    Button(UXText.text("errors.othersPermission.action")) { CaptureSettings.open(.others) }
                        .buttonStyle(PageSecondaryButtonStyle())
                        .accessibilityIdentifier("transcript-no-speech-permission-settings")
                }
            }
        }
        .task(id:meeting.map { "\($0.folder.path)#\($0.state.transcript)" }) { await loadHint() }
    }
    /// The same derivation as Recording details, read off the main actor.
    private func loadHint() async {
        // A reused view never shows the previous meeting's hint while this one is read.
        permissionHint = false
        guard let meeting else { return }
        let folder = meeting.folder, lifecycle = RecordingDetailsReport.Lifecycle(meeting.state.lifecycle)
        let title = meeting.title ?? "", done = meeting.state.transcript == .done
        let shows = await Task.detached {
            RecordingDetailsReport(.load(folder:folder,lifecycle:lifecycle,title:title,transcriptDone:done)).showsPermissionHint
        }.value
        guard !Task.isCancelled else { return }
        permissionHint = shows
    }
}

struct InlineMeetingLine: View {
    let id: String
    var info = false
    var actionID: String?
    let action: (() -> Void)?
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: info ? "info.circle" : "exclamationmark.triangle")
            Text(UXText.text(id)).fontWeight(.semibold).frame(maxWidth: .infinity, alignment: .leading)
            if let actionID, let action { Button(UXText.text(actionID), action: action).buttonStyle(PageSecondaryButtonStyle()) }
        }.padding(12).foregroundStyle(info ? ZirmetoTheme.accentInk : ZirmetoTheme.inlineWarnInk)
            .background(info ? ZirmetoTheme.surface : ZirmetoTheme.inlineWarnTint, in: RoundedRectangle(cornerRadius: 7))
            .overlay { if info { RoundedRectangle(cornerRadius: 7).strokeBorder(ZirmetoTheme.cardStroke) } }
    }
}

struct SpeakerSidebarRow: View {
    let speaker: MeetingSpeaker
    let row: SpeakerRowPresentation
    let colour: Color
    let listening: Bool
    let canEdit: Bool
    let canPlay: Bool
    let onName: () -> Void
    let onToggleListen: () -> Void
    var body: some View {
        HStack(alignment:.top,spacing:10) {
            Circle().fill(colour).frame(width:10,height:10).padding(.top,5).accessibilityHidden(true)
            VStack(alignment:.leading,spacing:3) {
                HStack(spacing:6) {
                    if canEdit {
                        Button(action:onName) {
                            HStack(spacing:6) {
                                Text(speaker.displayName).fontWeight(.semibold).foregroundStyle(ZirmetoTheme.primaryInk).lineLimit(1)
                                Spacer(minLength:2)
                                Text(row.share).font(.system(size:11.5)).monospacedDigit().foregroundStyle(ZirmetoTheme.secondaryInk).fixedSize()
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                            .accessibilityLabel(row.accessibilityLabel)
                            .accessibilityValue(row.share)
                            .accessibilityIdentifier("speaker-name-" + speaker.id)
                    } else {
                        Text(speaker.displayName).fontWeight(.semibold).foregroundStyle(ZirmetoTheme.primaryInk).lineLimit(1)
                        Spacer(minLength:2)
                        Text(row.share).font(.system(size:11.5)).monospacedDigit().foregroundStyle(ZirmetoTheme.secondaryInk).fixedSize()
                    }
                    Button(action:onToggleListen) {
                        Image(systemName:listening ? "stop.fill" : "play.fill").frame(width:24,height:24)
                    }.buttonStyle(.borderless)
                        .disabled(!canPlay)
                        .help(UXText.text(listening ? "common.stop" : "speakers.listen"))
                        .accessibilityLabel(listening ? UXText.text("common.stop") : row.playAccessibilityLabel)
                        .accessibilityIdentifier("speaker-listen-" + speaker.id)
                }
                if let caption = row.caption {
                    let captionRow = HStack(spacing:0) {
                        if let provenance = row.provenance, let suffix = row.captionSuffix {
                            Text(provenance).truncationMode(.tail)
                            Text(suffix).truncationMode(.head).layoutPriority(1)
                        } else { Text(caption).truncationMode(.head) }
                    }.font(.system(size:11.5)).monospacedDigit().foregroundStyle(ZirmetoTheme.secondaryInk).lineLimit(1)
                        .frame(maxWidth:.infinity,alignment:.leading)
                        .help(caption)
                        .accessibilityElement(children:.combine)
                        .accessibilityLabel(caption)
                        .accessibilityIdentifier("speaker-caption-" + speaker.id)
                    if canEdit {
                        captionRow.contentShape(Rectangle()).onTapGesture(perform:onName)
                    } else {
                        captionRow
                    }
                }
            }
        }.padding(.vertical,4).padding(.horizontal,5)
            .background(listening ? ZirmetoTheme.listeningRowWash : .clear)
            .overlay(alignment:.leading) {
                if listening { Rectangle().fill(ZirmetoTheme.accent).frame(width:3).accessibilityHidden(true) }
            }
            .accessibilityElement(children:.contain).accessibilityLabel(row.accessibilityLabel)
            .accessibilityIdentifier("speaker-row-" + speaker.id)
    }
}

#if DEBUG
extension SpeakerSidebarRow {
    @MainActor static func nativeSelfTest(baseSpeaker: MeetingSpeaker) -> [String:Bool] {
        var speaker = baseSpeaker
        speaker.id = "marta"; speaker.name = "Marta"; speaker.provenance = .user; speaker.colourIndex = 0; speaker.label = nil
        let turns = SpeakerTurn.grouping([
            .init(speaker:"marta",startMs:175_000,endMs:180_000,text:"First."),
            .init(speaker:"giulia",startMs:181_000,endMs:185_000,text:"Reply."),
            .init(speaker:"marta",startMs:200_000,endMs:205_000,text:"Second.")
        ]).filter { $0.speaker == "marta" }
        let presentation = SpeakerRowPresentation(
            speaker:speaker,
            turns:turns,
            percent:43,
            language:.en,
            locale:Locale(identifier:"en_GB")
        )
        func snapshot<Content: View>(_ content: Content, appearanceName: NSAppearance.Name) -> (rep: NSBitmapImageRep, size: CGSize)? {
            guard let appearance = NSAppearance(named:appearanceName) else { return nil }
            let wrapped = ZStack(alignment:.topLeading) {
                ZirmetoTheme.paneGround
                content.font(.system(size:13)).frame(width:222,alignment:.leading)
            }.environment(\.colorScheme,appearanceName == .darkAqua ? .dark : .light)
            let host = NSHostingView(rootView:wrapped)
            host.appearance = appearance
            var result: (NSBitmapImageRep, CGSize)?
            appearance.performAsCurrentDrawingAppearance {
                let fitting = host.fittingSize
                let size = CGSize(width:222,height:max(44,ceil(fitting.height)))
                host.frame = NSRect(origin:.zero,size:size)
                host.layoutSubtreeIfNeeded()
                guard let rep = host.bitmapImageRepForCachingDisplay(in:host.bounds) else { return }
                host.cacheDisplay(in:host.bounds,to:rep)
                result = (rep,size)
            }
            return result
        }
        func luminance(_ rep: NSBitmapImageRep, x: Int, y: Int) -> Double {
            guard let c = rep.colorAt(x:x,y:y)?.usingColorSpace(.sRGB) else { return 0.5 }
            return 0.2126 * Double(c.redComponent) + 0.7152 * Double(c.greenComponent) + 0.0722 * Double(c.blueComponent)
        }
        func nameInkExtremum(_ snap: (rep: NSBitmapImageRep, size: CGSize), dark: Bool) -> Double {
            let sx = Double(snap.rep.pixelsWide) / Double(snap.size.width)
            let x0 = max(0,Int(24 * sx)), x1 = min(snap.rep.pixelsWide - 1,Int(90 * sx))
            let y0 = 0, y1 = max(1,snap.rep.pixelsHigh / 2)
            var best = dark ? 0.0 : 1.0
            for y in y0..<y1 {
                for x in x0...x1 {
                    let lum = luminance(snap.rep,x:x,y:y)
                    best = dark ? max(best,lum) : min(best,lum)
                }
            }
            return best
        }
        func captionRightEdgePt(_ snap: (rep: NSBitmapImageRep, size: CGSize)) -> Double {
            let sx = Double(snap.rep.pixelsWide) / Double(snap.size.width)
            let bg = luminance(snap.rep,x:snap.rep.pixelsWide - 1,y:snap.rep.pixelsHigh - 1)
            let y0 = snap.rep.pixelsHigh / 2, y1 = snap.rep.pixelsHigh
            var maxX = 0
            for y in y0..<y1 {
                for x in 0..<snap.rep.pixelsWide where abs(luminance(snap.rep,x:x,y:y) - bg) > 0.06 {
                    if x > maxX { maxX = x }
                }
            }
            return Double(maxX) / sx
        }
        let readOnlyView = SpeakerSidebarRow(speaker:speaker,row:presentation,colour:ZirmetoTheme.speakerInk(speaker),listening:false,canEdit:false,canPlay:true,onName:{},onToggleListen:{})
        let editableView = SpeakerSidebarRow(speaker:speaker,row:presentation,colour:ZirmetoTheme.speakerInk(speaker),listening:false,canEdit:true,canPlay:true,onName:{},onToggleListen:{})
        let dimmedMutant = HStack(alignment:.top,spacing:10) {
            Circle().fill(ZirmetoTheme.speakerInk(speaker)).frame(width:10,height:10).padding(.top,5)
            Button {} label: {
                HStack(spacing:6) {
                    Text(speaker.displayName).fontWeight(.semibold).lineLimit(1)
                    Spacer(minLength:2)
                    Text(presentation.share).font(.system(size:11.5)).foregroundStyle(ZirmetoTheme.secondaryInk)
                }
            }.buttonStyle(.plain).disabled(true)
        }.padding(.vertical,4).padding(.horizontal,5)
        guard let roLight = snapshot(readOnlyView,appearanceName:.aqua),
              let edLight = snapshot(editableView,appearanceName:.aqua),
              let dimLight = snapshot(dimmedMutant,appearanceName:.aqua),
              let roDark = snapshot(readOnlyView,appearanceName:.darkAqua),
              let edDark = snapshot(editableView,appearanceName:.darkAqua),
              let dimDark = snapshot(dimmedMutant,appearanceName:.darkAqua) else {
            return ["speakerRowReadOnlyKeepsPrimaryInk":false,"speakerRowCaptionUsesFullRowWidth":false]
        }
        let roLightInk = nameInkExtremum(roLight,dark:false)
        let edLightInk = nameInkExtremum(edLight,dark:false)
        let dimLightInk = nameInkExtremum(dimLight,dark:false)
        let roDarkInk = nameInkExtremum(roDark,dark:true)
        let edDarkInk = nameInkExtremum(edDark,dark:true)
        let dimDarkInk = nameInkExtremum(dimDark,dark:true)
        let keepsPrimaryInk =
            abs(roLightInk - edLightInk) < 0.03 && roLightInk < 0.25 && dimLightInk > roLightInk + 0.10 &&
            abs(roDarkInk - edDarkInk) < 0.03 && roDarkInk > 0.75 && dimDarkInk < roDarkInk - 0.10
        // With Play on the name/share line, the 222pt sidebar leaves 5..217pt for the row and the
        // caption reaches past 188pt; if Play sat outside VStack (stealing 24 + 10 = 34pt), the
        // caption could never pass 183pt.
        let fullCaptionWidth = captionRightEdgePt(roLight) >= 188.0 && captionRightEdgePt(edLight) >= 188.0
        return [
            "speakerRowReadOnlyKeepsPrimaryInk":keepsPrimaryInk,
            "speakerRowCaptionUsesFullRowWidth":fullCaptionWidth
        ]
    }
}
#endif

/// Isolated from MeetingView's Find/chrome state so toggling Find or 1 Hz status ticks
/// do not re-evaluate realized transcript rows on macOS 15 or macOS 27.
private struct MeetingTranscriptRows: View {
    let model: MeetingDetailModel
    @Binding var expandedBackgroundRuns: Set<String>
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    @State private var rename = MeetingRenameCoordinator.shared

    private var meeting: LibraryMeeting { model.meeting }
    private func name(_ speaker: String) -> String { model.speakerName(speaker) }
    private func colour(_ speaker: MeetingSpeaker?) -> Color { ZirmetoTheme.speakerInk(speaker) }
    private func asides(_ turn: MeetingPresentation.Turn, includeBackground: Bool = false) -> [MeetingTranscriptText.Aside] {
        guard !turn.asides.isEmpty else { return [] }
        let backgroundIDs = meeting.backgroundSpeakerIDs
        return turn.asides.compactMap { aside in
            guard model.turns.indices.contains(aside.turn) else { return nil }
            let asideTurn = model.turns[aside.turn]
            if includeBackground {
                if !backgroundIDs.contains(asideTurn.speaker) { return nil }
            } else {
                if backgroundIDs.contains(asideTurn.speaker) { return nil }
            }
            let speaker = model.speaker(for: asideTurn.speaker)
            return .init(id: aside.turn, listeningWords: model.transcriptListening.words(in: aside.turn, listeningTo: model.listen.turn?.index),
                         after: aside.after, name: name(asideTurn.speaker), items: asideTurn.items,
                         speakerInk: ZirmetoTheme.nsSpeakerInk(speaker), speakerWash: ZirmetoTheme.nsSpeakerWash(speaker))
        }
    }
    /// One transcript turn. Its own function so Xcode 16.4 can type-check `body`.
    private func turnRow(_ turn: MeetingPresentation.Turn, background: Bool = false) -> some View {
        let display = model.cachedTurnDisplay(for: turn, language: UXText.language, locale: UXText.locale)
        let playFromHere = UXText.text("player.playFromHere")
        return HStack(alignment: .top, spacing: 20) {
            turnHeader(turn, display: display, playFromHere: playFromHere, background: background)
            turnText(turn, background: background)
                .frame(maxWidth:.infinity,alignment:.leading)
        }
            .overlay(alignment:.leading) {
                if !model.transcriptListening.words(in:turn.id,listeningTo:model.listen.turn?.index).isEmpty {
                    Rectangle().fill(ZirmetoTheme.accent).frame(width:3).padding(.leading,-8).accessibilityHidden(true)
                }
            }
            .focusable(isEnabled)
            .focusedValue(\.playTranscriptTurn,{
                if model.canUseTranscriptShortcuts { model.playFrom(Int(turn.startMs)) }
            })
            .onKeyPress(keys:[.return,KeyEquivalent("\u{03}")],phases:.down) { event in
                guard event.modifiers == .shift, model.canUseTranscriptShortcuts else { return .ignored }
                model.playFrom(Int(turn.startMs)); return .handled
            }
            .accessibilityElement(children:.contain)
            .accessibilityLabel(display.accessibilityLabel)
            .accessibilityHint(display.over == nil ? "" : UXText.text("meeting.turn.over.tooltip"))
            .accessibilityIdentifier("meeting-turn-" + String(turn.id))
            .accessibilityAction(named:Text(playFromHere)) { model.playFrom(Int(turn.startMs)) }
            .contextMenu {
                if model.canMarkMoment {
                    Button(UXText.text("moments.markThisMoment")) {
                        model.markMoment(atMs: turn.startMs)
                    }
                }
            }
    }
    private func turnHeader(_ turn: MeetingPresentation.Turn, display: MeetingPresentation.TurnDisplay, playFromHere: String, background: Bool = false) -> some View {
        let speaker = model.speaker(for: turn.speaker)
        return VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    if background {
                        if rename.canEditSpeakers(meeting) {
                            Button { rename.showSpeaker(meeting, id: turn.speaker) } label: {
                                Text(display.speakerName).fontWeight(.semibold)
                                    .foregroundStyle(ZirmetoTheme.ink3)
                                    .lineLimit(1)
                            }.buttonStyle(.borderless)
                                .help(UXText.text("meeting.nameSpeakers"))
                                .accessibilityLabel(display.speakerName)
                                .accessibilityIdentifier("background-turn-speaker-\(turn.id)")
                        } else {
                            Text(display.speakerName).fontWeight(.semibold)
                                .foregroundStyle(ZirmetoTheme.ink3)
                                .lineLimit(1)
                        }
                    } else {
                        Button { model.listenFromReadingTurn(turn.id) } label: {
                            Text(display.speakerName).fontWeight(.semibold)
                                .foregroundStyle(colour(speaker))
                                .lineLimit(1)
                        }.buttonStyle(.borderless).disabled(!model.canPlay)
                            .help(display.speakerTooltip)
                            .accessibilityLabel(display.speakerTooltip)
                            .accessibilityIdentifier("turn-listen-\(turn.id)")
                            .focusable(isEnabled)
                            .onKeyPress(keys:[.return,KeyEquivalent("\u{03}")],phases:.down) { event in
                                guard event.modifiers.isEmpty, model.canUseTranscriptShortcuts else { return .ignored }
                                model.listenFromReadingTurn(turn.id); return .handled
                            }
                        if speaker?.provenance == .recognised { autoTag }
                    }
                }.fixedSize(horizontal: false, vertical: true)
                Button { model.playFrom(Int(turn.startMs)) } label: {
                    Text(display.time).font(.system(size:11.5)).foregroundStyle(background ? ZirmetoTheme.ink3 : ZirmetoTheme.secondaryInk).monospacedDigit()
                }.buttonStyle(.borderless).disabled(!model.canPlay)
                    .help(playFromHere)
                    .accessibilityLabel(display.playFromHereAccessibilityLabel)
                    .accessibilityIdentifier("turn-play-\(turn.id)")
                    .focusable(isEnabled)
                    .onKeyPress(keys:[.return,KeyEquivalent("\u{03}")],phases:.down) { event in
                        guard event.modifiers.isEmpty, model.canUseTranscriptShortcuts else { return .ignored }
                        model.playFrom(Int(turn.startMs)); return .handled
                    }
                if !background, let over = display.over {
                    Text(over).font(.system(size: 11.5)).foregroundStyle(ZirmetoTheme.secondaryInk)
                        .help(UXText.text("meeting.turn.over.tooltip"))
                }
            }.frame(width: 110, alignment: .leading)
    }
    private func turnText(_ turn: MeetingPresentation.Turn, background: Bool = false) -> MeetingTranscriptText {
        MeetingTranscriptText(items:turn.items,asides:asides(turn, includeBackground: background),positionMs:model.positionMs,seek:model.seek,
                                  listeningWords:model.transcriptListening.words(in:turn.id,listeningTo:model.listen.turn?.index),
                                  canPlay:model.canPlay,findRanges:background ? [] : model.find.ranges[turn.id,default:[]],
                                  selectedFindRange:(!background && model.find.selected?.paragraph == turn.id) ? model.find.selected?.range : nil,
                                  dark:colorScheme == .dark,muted:background,listen:model.listenFromReadingTurn,playFromHere:{
                                      if model.canUseTranscriptShortcuts { model.playFrom(Int(turn.startMs)) }
                                  },markMoment: model.canMarkMoment ? { model.markMoment(atMs: turn.startMs) } : nil)
    }
    /// D112 (L-86): folded background run indented to the transcript text column (110 pt name + 20 pt gap).
    private func backgroundRunSection(id: String, turnIDs: [Int], distinctVoiceCount: Int) -> some View {
        let expanded = expandedBackgroundRuns.contains(id)
        let label = UXText.text("speakers.backgroundVoice.hidden", ["n": String(distinctVoiceCount)])
        return VStack(alignment: .leading, spacing: 14) {
            Button {
                if expanded { expandedBackgroundRuns.remove(id) } else { expandedBackgroundRuns.insert(id) }
            } label: {
                HStack(spacing: 5) {
                    Text(label)
                        .font(.system(size: 12.5))
                        .foregroundStyle(ZirmetoTheme.ink3)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(ZirmetoTheme.ink3)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.leading, 130)
            .accessibilityIdentifier("background-run-\(id)")
            .accessibilityLabel(label)
            .accessibilityValue(expanded ? "1" : "0")

            if expanded {
                ForEach(turnIDs, id: \.self) { turnID in
                    if model.turns.indices.contains(turnID) {
                        turnRow(model.turns[turnID], background: true)
                    }
                }
            }
        }
    }

    private var autoTag: some View {
        Text(UXText.text("common.autoTag")).font(.system(size: 10.5)).foregroundStyle(ZirmetoTheme.secondaryInk).padding(.horizontal, 4)
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(ZirmetoTheme.secondaryTagStroke))
            .help(UXText.text("common.autoTag.tooltip"))
    }
    var body: some View {
        LazyVStack(alignment: .leading, spacing: 14) {
            ForEach(model.displayEntries) { entry in
                switch entry {
                case .turn(let turnID):
                    if model.turns.indices.contains(turnID) { turnRow(model.turns[turnID]) }
                case .backgroundRun(let id, let turnIDs, let distinctVoiceCount):
                    backgroundRunSection(id: id, turnIDs: turnIDs, distinctVoiceCount: distinctVoiceCount)
                }
            }
        }
    }
}

/// On macOS 15, SwiftUI ignores `.contentMargins(.top, ..., for: .scrollIndicators)` on AppKit
/// `NSScrollView`; setting `scrollerInsets.top` directly keeps the scroll bar below the Find bar
/// without touching `contentInsets` or shifting the transcript scroll offset.
private struct LegacyScrollBarTopInsetBridge: NSViewRepresentable {
    let topInset: CGFloat

    private static var usesAppKitScrollerInsets: Bool {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) { return false }
        return true
        #else
        return true
        #endif
    }

    final class ProbeView: NSView {
        var topInset: CGFloat = 0 {
            didSet { apply() }
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }
        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            apply()
        }
        func apply() {
            guard LegacyScrollBarTopInsetBridge.usesAppKitScrollerInsets else { return }
            var cursor: NSView? = self
            while let view = cursor {
                if let scrollView = view as? NSScrollView {
                    var insets = scrollView.scrollerInsets
                    if abs(insets.top - topInset) > 0.5 {
                        insets.top = topInset
                        scrollView.scrollerInsets = insets
                        scrollView.tile()
                    }
                    return
                }
                cursor = view.superview
            }
        }
    }

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView(frame: .zero)
        view.topInset = topInset
        return view
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        nsView.topInset = topInset
    }
}
