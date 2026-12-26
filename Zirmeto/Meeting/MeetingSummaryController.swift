// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ZirmetoLibrary
import ZirmetoSummary
import Foundation
import Observation

/// Coordinates local LLM summarization, 2-stage automatic title generation after
/// transcription, atomic D123 persistence in `meeting.json`, and thermal/memory-pressure
/// lifecycle discipline.
@MainActor @Observable final class MeetingSummaryController {
    static let shared = MeetingSummaryController()

    private let runController = MeetingSummaryRunController()
    private let digestCache = MeetingTranscriptDigestCache()
    var phases: [UUID: MeetingSummaryPhase] { runController.phases }
    @ObservationIgnored private var thermalObserver: NSObjectProtocol?
    @ObservationIgnored private var memoryPressureSource: DispatchSourceMemoryPressure?
    @ObservationIgnored private let backendBox = BackendHolder()
    @ObservationIgnored let lifecycle: LocalLLMLifecycleController

    private actor BackendHolder {
        private var current: LlamaServerBackend?
        private var currentModelURL: URL?

        func backend(
            for url: URL,
            selection: LocalLLMTierSelection,
            lifecycle: LocalLLMLifecycleController
        ) async -> LlamaServerBackend {
            if let existing = current, currentModelURL == url {
                return existing
            }
            if let existing = current {
                await existing.shutdown()
            }
            let config = LlamaServerBackendConfig(
                modelURL: url,
                selection: selection,
                gpuLayers: -1
            )
            let created = LlamaServerBackend(config: config, lifecycle: lifecycle)
            current = created
            currentModelURL = url
            return created
        }

        func releaseAll() async {
            if let existing = current {
                await existing.shutdown()
            }
            current = nil
            currentModelURL = nil
        }
    }

    private actor MeetingSnapshotBox {
        var meeting: LibraryMeeting
        init(_ meeting: LibraryMeeting) {
            self.meeting = meeting
        }
        func current() -> LibraryMeeting { meeting }
        func updateRevision(_ revision: Int64) {
            meeting.metadataRevision = revision
        }
    }

    init() {
        let holder = self.backendBox
        self.lifecycle = LocalLLMLifecycleController {
            await holder.releaseAll()
        }
        LocalLLMModelController.shared.setBeforeModelChangeHandler {
            await holder.releaseAll()
        }
        installSystemMonitors()
    }

    private func installSystemMonitors() {
        let lifecycle = self.lifecycle
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            let state = ProcessInfo.processInfo.thermalState
            Task { await lifecycle.updateThermalState(state) }
        }
        let initialThermal = ProcessInfo.processInfo.thermalState
        Task { await lifecycle.updateThermalState(initialThermal) }

        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical, .normal], queue: .global(qos: .utility))
        source.setEventHandler {
            let data = source.data
            let pressure: LocalLLMMemoryPressure
            if data.contains(.critical) {
                pressure = .critical
            } else if data.contains(.warning) {
                pressure = .warning
            } else {
                pressure = .normal
            }
            Task { await lifecycle.updateMemoryPressure(pressure) }
        }
        source.resume()
        memoryPressureSource = source
    }

    func setActiveRecording(_ isRecording: Bool) {
        let lifecycle = self.lifecycle
        Task { await lifecycle.setActiveRecording(isRecording) }
    }

    func phase(for meeting: LibraryMeeting) -> MeetingSummaryPhase {
        digestCache.resolvePhase(for: meeting, runController: runController)
    }

    func isRunning(for meetingID: UUID) -> Bool {
        runController.isRunning(for: meetingID)
    }

    func cancel(meetingID: UUID, restoreExisting meeting: LibraryMeeting? = nil) {
        let restored: PersistedMeetingSummary?
        if let meeting {
            switch digestCache.cachedDigest(for: meeting) {
            case .resolved(let digest):
                restored = MeetingTranscriptDigestCache.existingSummary(for: meeting, currentDigest: digest)
            case .pending:
                restored = MeetingTranscriptDigestCache.publicFallbackSummary(for: meeting)
            }
        } else {
            restored = nil
        }
        runController.cancel(
            meetingID: meetingID,
            restoreExisting: restored
        )
    }

    func summarize(meeting: LibraryMeeting, regenerate: Bool = false) {
        // Finding 4: Gate controller entry on a writable Library meeting (never external docs).
        guard meeting.canGenerateSummary else {
            return
        }

        let meetingID = meeting.id
        let existingSummary: PersistedMeetingSummary?
        switch digestCache.cachedDigest(for: meeting) {
        case .resolved(let digest):
            existingSummary = MeetingTranscriptDigestCache.existingSummary(for: meeting, currentDigest: digest)
        case .pending:
            existingSummary = MeetingTranscriptDigestCache.publicFallbackSummary(for: meeting)
        }
        let lifecycle = self.lifecycle
        let holder = self.backendBox

        let task = runController.startRun(
            meetingID: meetingID,
            existingSummary: existingSummary,
            regenerate: regenerate
        ) { [weak self] runID in
            guard let self else { return }
            guard let target = await LocalLLMModelController.shared.resolvedInferenceTarget() else {
                self.runController.updatePhase(.modelUnavailable, for: meetingID, runID: runID)
                return
            }
            guard self.runController.isCurrentRun(meetingID: meetingID, runID: runID) else { return }
            let transcript = await Task.detached(priority: .userInitiated) {
                MeetingSummaryStore.transcriptText(for: meeting)
            }.value
            guard self.runController.isCurrentRun(meetingID: meetingID, runID: runID) else { return }
            guard !transcript.isEmpty else {
                self.runController.updatePhase(
                    existingSummary.map { .ready($0) } ?? .idle,
                    for: meetingID,
                    runID: runID
                )
                return
            }

            let backend = await holder.backend(for: target.url, selection: target.selection, lifecycle: lifecycle)
            guard self.runController.isCurrentRun(meetingID: meetingID, runID: runID) else { return }
            await self.runOrchestrator(
                meeting: meeting,
                runID: runID,
                transcript: transcript,
                backend: backend,
                modelId: target.modelId,
                promptVersion: target.promptVersion,
                selection: target.selection
            )
        }
        if let task {
            Task { await lifecycle.registerActiveTask(task) }
        }
    }

    /// Automatically runs 2-stage progressive titles & summary after transcription completes,
    /// provided a verified local LLM summary model is installed and system resources allow inference.
    /// Reuses `GeneratedTitle.commit` ownership/revision/digest guards.
    func triggerAutomaticPostTranscription(folder: URL) {
        guard LibraryScanner.isMeetingFolder(folder) else { return }
        Task { [weak self] in
            guard let self else { return }
            guard await self.lifecycle.canRunInference else { return }
            guard let target = await LocalLLMModelController.shared.resolvedInferenceTarget() else { return }
            let parent = folder.deletingLastPathComponent()
            let folderPath = folder.standardizedFileURL.path
            let scanned = await Task.detached(priority: .utility) {
                (try? LibraryScanner(root: parent).scan())?.meetings.first {
                    $0.folder.standardizedFileURL.path == folderPath
                }
            }.value
            guard let meeting = scanned,
                  meeting.canGenerateSummary,
                  !self.isRunning(for: meeting.id) else {
                return
            }
            // Recompute current transcript digest before deciding whether to reuse or generate.
            let transcript = await Task.detached(priority: .utility) {
                MeetingSummaryStore.transcriptText(for: meeting)
            }.value
            guard !transcript.isEmpty else { return }
            let digest = PersistedMeetingSummary.transcriptDigest(for: transcript)
            if let existing = meeting.summaryRecord, existing.isValid, existing.transcriptDigest == digest {
                return
            }

            let backend = await self.backendBox.backend(
                for: target.url,
                selection: target.selection,
                lifecycle: self.lifecycle
            )
            let meetingID = meeting.id
            let existingSummary = Self.existingSummary(for: meeting, currentDigest: digest)
            let work = self.runController.startRun(
                meetingID: meetingID,
                existingSummary: existingSummary,
                regenerate: true
            ) { [weak self] runID in
                await self?.runOrchestrator(
                    meeting: meeting,
                    runID: runID,
                    transcript: transcript,
                    backend: backend,
                    modelId: target.modelId,
                    promptVersion: target.promptVersion,
                    selection: target.selection
                )
            }
            if let work {
                await self.lifecycle.registerActiveTask(work)
            }
        }
    }

    private func runOrchestrator(
        meeting: LibraryMeeting,
        runID: UUID,
        transcript: String,
        backend: any LocalLLMBackend,
        modelId: String,
        promptVersion: String,
        selection: LocalLLMTierSelection
    ) async {
        let meetingID = meeting.id
        let folder = meeting.folder
        let snapshotBox = MeetingSnapshotBox(meeting)
        let runController = self.runController
        let isStillOwned: @Sendable () -> Bool = {
            runController.isCurrentRunSync(meetingID: meetingID, runID: runID)
        }

        // D123: Only own recordings without a protected user/captured/unmarked title are eligible
        // for automatic titles; `GeneratedTitle.commit` re-verifies all invariants under lock.
        let canGenerateTitles = !meeting.metadataReadOnly
            && meeting.state.origin != .received
            && meeting.titleSource == "meeting-window"
            && (meeting.titleIsUntitled || meeting.titleGeneration != nil)

        // D123: Stage 1 uses the deterministic recurring-topic draft (zero LLM call).
        let instantTitleDraft: String? = (canGenerateTitles && meeting.titleIsUntitled)
            ? RecurringTopic.draft(
                items: meeting.transcriptItems,
                excluding: meeting.backgroundSpeakerIDs,
                language: meeting.transcriptLanguage,
                day: RecurringTopic.recordingDay(meeting)
            )
            : nil

        let callbacks = MeetingSummaryRunCallbacks(
            onPhaseChange: { [weak self] phase in
                await MainActor.run {
                    self?.runController.updatePhase(phase, for: meetingID, runID: runID)
                }
            },
            onAutoTitle: { title, stage in
                guard !Task.isCancelled, isStillOwned() else { throw CancellationError() }
                let currentMeeting = await snapshotBox.current()
                let commitTask = Task.detached(priority: .utility) {
                    try GeneratedTitle.commit(
                        title,
                        stage: stage,
                        for: currentMeeting,
                        shouldCommit: isStillOwned
                    )
                }
                let committedRevision = try await withTaskCancellationHandler {
                    try await commitTask.value
                } onCancel: {
                    commitTask.cancel()
                }
                guard !Task.isCancelled, isStillOwned() else { throw CancellationError() }
                if let committedRevision {
                    await snapshotBox.updateRevision(committedRevision)
                    await MainActor.run {
                        LibraryStore.shared.refresh(affected: folder)
                    }
                }
            },
            onPersistSummary: { persisted in
                guard !Task.isCancelled, isStillOwned() else { throw CancellationError() }
                let record = MeetingSummaryRecord(
                    markdown: persisted.markdown,
                    modelId: persisted.modelId,
                    promptVersion: persisted.promptVersion,
                    generatedAtUtc: persisted.generatedAtUtc,
                    transcriptDigest: persisted.transcriptDigest
                )
                let currentMeeting = await snapshotBox.current()
                let saveTask = Task.detached(priority: .utility) {
                    try MeetingSummaryStore.save(
                        record,
                        for: currentMeeting,
                        expectedRevision: currentMeeting.metadataRevision,
                        shouldCommit: isStillOwned
                    )
                }
                let saveResult = try await withTaskCancellationHandler {
                    try await saveTask.value
                } onCancel: {
                    saveTask.cancel()
                }
                if saveResult.saved {
                    if saveResult.expectedRevisionMatched, let newRev = saveResult.revision {
                        await snapshotBox.updateRevision(newRev)
                    }
                    await MainActor.run {
                        runController.markCommittedSummary(persisted, for: meetingID, runID: runID)
                        LibraryStore.shared.refresh(affected: folder)
                    }
                }
                return saveResult.saved
            }
        )

        do {
            _ = try await MeetingSummaryOrchestrator.run(
                transcript: transcript,
                titleSource: meeting.titleSource,
                canGenerateTitles: canGenerateTitles,
                instantTitleDraft: instantTitleDraft,
                backend: backend,
                modelId: modelId,
                selection: selection,
                lifecycle: lifecycle,
                promptVersion: promptVersion,
                callbacks: callbacks
            )
        } catch is CancellationError {
            runController.handleCancellation(meetingID: meetingID, runID: runID)
        } catch MeetingSummaryOrchestratorError.staleTranscript {
            // Transcript changed (e.g. speaker hidden as background or retranscribed);
            // never show or persist stale output.
            runController.handleFailure(nil, for: meetingID, runID: runID)
        } catch let error as LocalLLMBackendError {
            switch error {
            case .pausedByResources(let reasons):
                runController.updatePhase(.pausedByResources(reasons), for: meetingID, runID: runID)
            case .binaryNotFound:
                runController.handleFailure("llama-server was not found on this Mac.", for: meetingID, runID: runID)
            case .modelNotFound:
                runController.updatePhase(.modelUnavailable, for: meetingID, runID: runID)
            default:
                runController.handleFailure(String(describing: error), for: meetingID, runID: runID)
            }
        } catch {
            runController.handleFailure(error.localizedDescription, for: meetingID, runID: runID)
        }
    }

    /// D123: Recompute and check `transcriptDigest` before displaying or reusing any local summary.
    /// Falls back to the public `summary.md` attachment when absent, stale, or unverifiable.
    private static func existingSummary(
        for meeting: LibraryMeeting,
        currentDigest: String?
    ) -> PersistedMeetingSummary? {
        if let record = meeting.summaryRecord,
           record.isValid,
           let currentDigest,
           record.transcriptDigest == currentDigest {
            return persisted(from: record)
        }
        if let publicMarkdown = meeting.publicSummaryMarkdown, !publicMarkdown.isEmpty {
            return PersistedMeetingSummary(
                markdown: publicMarkdown,
                modelId: "portable",
                promptVersion: PersistedMeetingSummary.currentPromptVersion,
                generatedAtUtc: "",
                transcriptDigest: ""
            )
        }
        return nil
    }

    private static func persisted(from record: MeetingSummaryRecord) -> PersistedMeetingSummary {
        PersistedMeetingSummary(
            markdown: record.markdown,
            modelId: record.modelId,
            promptVersion: record.promptVersion,
            generatedAtUtc: record.generatedAtUtc,
            transcriptDigest: record.transcriptDigest
        )
    }
}
