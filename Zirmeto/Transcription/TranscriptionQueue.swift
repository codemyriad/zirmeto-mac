// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ZirmetoLibrary
import ZirmetoModels
import ZirmetoParakeet
import ZirmetoTranscription
import ZirmetoSearch
import ZirmetoSummary
import ZirmetoWhistle
import Observation

private struct WarmWorkerModels: Sendable {
    let asr: SpeechModelController.JobModel?
    let diarization: NemotronDiarizationModelLease?
    let voice: SavedVoiceModelLease?
}

private final class OffMainModelBox: @unchecked Sendable {
    var value: WarmWorkerModels?
    init(_ value: WarmWorkerModels?) { self.value = value }
}

/// One bounded worker, FIFO by arrival. A capture and playback may continue while
/// this child writes only app-owned sidecars. Failed jobs require an explicit retry.
@MainActor @Observable final class TranscriptionQueue {
    static let shared = TranscriptionQueue()
    @ObservationIgnored private let refinements = TitleRefinementQueue {
        LibraryStore.shared.refresh(affected: $0)
    }

    // An explicitly installed backend takes precedence over Apple Intelligence.
    var titleRefiner: DownloadedTitleRefiner? {
        get { refinements.downloaded }
        set { refinements.downloaded = newValue }
    }

    private func updateRefinementIdle() {
        refinements.setIdle(!closing && !paused && task == nil && pending.isEmpty && activeRecordingFolder == nil)
    }

    static let transcriptionModePreference = "ZirmetoTranscriptionMode"
    private typealias WarmWorkerLease = WarmWorkerCoordinator<WarmSpeechWorker, WarmWorkerModels?>.Lease
    init() {
        warmCoordinator.onFollowingChanged = { [weak self] folder in
            self?.following = folder
        }
        warmCoordinator.onAcquireExclusion = {
            let lease = await SemanticIndexCoordinator.shared.acquireASRExclusion()
            return {
                await lease.release()
            }
        }
    }
    var transcriptionMode: TranscriptionMode {
        get { TranscriptionMode.resolve(RecordingPreferences.defaults.object(forKey: Self.transcriptionModePreference)).mode }
        set {
            RecordingPreferences.defaults.set(newValue.rawValue, forKey: Self.transcriptionModePreference)
            if newValue != .transcribeWhileRecording {
                preemptFollower()
            }
        }
    }
    private(set) var active: URL?
    private(set) var activeModel: String?
    private(set) var attemptTracker = TranscriptionAttemptTracker()
    var activeProgress: TranscriptionStageProgress? {
        active.flatMap { attemptTracker.snapshot(for: $0.path)?.progress }
    }
    private(set) var following: URL?
    private(set) var queuedFolders = Set<String>()
    private(set) var stoppingFolders = Set<String>()
    func attemptSnapshot(for folder: URL) -> TranscriptionAttemptSnapshot? {
        attemptTracker.snapshot(for: folder.path)
    }
    func progress(for folder: URL) -> TranscriptionStageProgress? {
        attemptTracker.snapshot(for: folder.path)?.progress
    }
    func ingestProgressEvent(_ line: Data, for folder: URL) {
        guard let progress = TranscriptionProgressEvent.decode(line),
              active?.path == folder.path else { return }
        attemptTracker.ingestProgress(progress, for: folder.path)
    }
    func isQueuedOrActive(_ folder: URL) -> Bool {
        let path = folder.path
        return !stoppingFolders.contains(path) && (active?.path == path || queuedFolders.contains(path))
    }
    @ObservationIgnored private var stoppingTasks: [String:Task<Void,Never>] = [:]
    @ObservationIgnored private var pending: [LibraryMeeting] = []
    @ObservationIgnored private var automaticPending = Set<String>()
    @ObservationIgnored private var explicitRetries = Set<String>()
    @ObservationIgnored private var known = Set<String>()
    @ObservationIgnored private var userStoppedRevisions: [String:Int64] = [:]
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var preparation: Task<Void,Never>?
    private var preparing: (folder: URL, work: Task<Void,Error>)?
    @ObservationIgnored private var prepared = Set<String>()
    @ObservationIgnored private var schedulingFailures = Set<String>()
    @ObservationIgnored private var closing = false
    @ObservationIgnored private var paused = false
    @ObservationIgnored private var trashing = Set<String>()
    @ObservationIgnored private let warmCoordinator = WarmWorkerCoordinator<WarmSpeechWorker, WarmWorkerModels?>()
    @ObservationIgnored private var activeRecordingFolder: URL?
    @ObservationIgnored private let resourceProbe = LiveSystemResourceProbe()
    @ObservationIgnored private let followerControls = FollowerControlCoordinator()
    @ObservationIgnored private var resourceMonitorTask: Task<Void, Never>?
    @ObservationIgnored private var thermalObserver: NSObjectProtocol?
    private(set) var livePausedByResources = false
    func isStopping(_ folder: URL) -> Bool { stoppingFolders.contains(folder.path) }
    func preemptFollowerForModelChange() {
        if let folder = activeRecordingFolder {
            LiveTranscriptFeed.shared.clear(folder: folder)
        }
        preemptFollower()
    }
    private func preemptFollower() {
        stopResourceMonitor()
        followerControls.stopMonitorAndCancel()
        livePausedByResources = false
        warmCoordinator.preempt()
    }
    private func terminateWarmWorkerAndWait() async {
        stopResourceMonitor()
        followerControls.stopMonitorAndCancel()
        livePausedByResources = false
        await warmCoordinator.terminateAndWait()
    }
    private func waitForWorkerTeardown() async {
        await warmCoordinator.waitForTeardown()
    }
    private func stopResourceMonitor() {
        followerControls.stopMonitor()
        resourceMonitorTask?.cancel()
        resourceMonitorTask = nil
        if let observer = thermalObserver {
            NotificationCenter.default.removeObserver(observer)
            thermalObserver = nil
        }
    }
    private func stopResourceMonitorAndDrainControls() async {
        stopResourceMonitor()
        await followerControls.stopMonitorAndDrain()
        livePausedByResources = false
    }
    private func sendFollowerControl(
        _ action: String,
        sheddingLevel: LiveSheddingLevel? = nil,
        to lease: WarmWorkerLease,
        generation: UInt64,
        folderPath: String,
        pausedByGuard: Bool
    ) {
        let enqueued = followerControls.enqueueControl(
            generation: generation,
            folderPath: folderPath,
            pausedByGuard: pausedByGuard
        ) { [weak self] in
            guard lease.worker.isAlive else { return }
            struct ControlRequest: Encodable { let id: String; let action: String; let sheddingLevel: Int? }
            guard let payload = try? JSONEncoder().encode(ControlRequest(id: UUID().uuidString, action: action, sheddingLevel: sheddingLevel?.rawValue)) else { return }
            _ = try? await lease.worker.send(payload, timeout: 10)
            if let self, !Task.isCancelled,
               self.followerControls.isCurrentMonitor(generation: generation, folderPath: folderPath) {
                self.livePausedByResources = pausedByGuard
            }
        }
        if enqueued, pausedByGuard {
            livePausedByResources = true
        }
    }
    private func ensureResourceMonitor(for folder: URL) {
        let path = folder.path
        if followerControls.monitoredFolderPath == path, resourceMonitorTask != nil { return }
        stopResourceMonitor()
        let generation = followerControls.beginMonitor(folderPath: path)
        livePausedByResources = false

        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.followerControls.isCurrentMonitor(generation: generation, folderPath: path) else { return }
                let level = LiveThermalLevel(ProcessInfo.processInfo.thermalState)
                if level >= .serious,
                   let lease = self.warmCoordinator.activeLease,
                   lease.followingFolder.path == path,
                   !self.followerControls.isPausedByGuard {
                    self.sendFollowerControl(
                        "followPause",
                        to: lease,
                        generation: generation,
                        folderPath: path,
                        pausedByGuard: true
                    )
                }
            }
        }

        let probe = resourceProbe
        resourceMonitorTask = Task { @MainActor [weak self] in
            var gate = LiveTranscriptionGate()
            var lastSentLevel: LiveSheddingLevel?
            while !Task.isCancelled {
                guard let self,
                      self.followerControls.isCurrentMonitor(generation: generation, folderPath: path),
                      self.transcriptionMode == .transcribeWhileRecording,
                      !self.closing, !self.paused, self.task == nil, self.pending.isEmpty,
                      !self.trashing.contains(path), !self.stoppingFolders.contains(path),
                      self.activeRecordingFolder?.path == path else {
                    break
                }
                let childPID = self.warmCoordinator.activeLease?.worker.processIdentifier
                let sample = await Task.detached(priority: .utility) {
                    probe.sample(childPID: childPID)
                }.value
                guard !Task.isCancelled,
                      self.followerControls.isCurrentMonitor(generation: generation, folderPath: path) else { break }

                let level = gate.evaluateLevel(sample)
                if level.allowsASR {
                    self.livePausedByResources = false
                    if let lease = self.warmCoordinator.activeLease,
                       lease.followingFolder.path == path,
                       lease.worker.isAlive {
                        if self.followerControls.isPausedByGuard {
                            self.sendFollowerControl(
                                "followLevel",
                                sheddingLevel: level,
                                to: lease,
                                generation: generation,
                                folderPath: path,
                                pausedByGuard: false
                            )
                            lastSentLevel = level
                        } else if lastSentLevel != level {
                            self.sendFollowerControl(
                                "followLevel",
                                sheddingLevel: level,
                                to: lease,
                                generation: generation,
                                folderPath: path,
                                pausedByGuard: false
                            )
                            lastSentLevel = level
                        }
                    } else if !self.warmCoordinator.hasActiveOrStartingWorker {
                        self.followerControls.resetPausedByGuard()
                        lastSentLevel = level
                        self.ensureFollowing(folder: folder, initialSheddingLevel: level)
                    }
                } else {
                    self.livePausedByResources = true
                    if let lease = self.warmCoordinator.activeLease,
                       lease.followingFolder.path == path,
                       lease.worker.isAlive,
                       !self.followerControls.isPausedByGuard {
                        self.sendFollowerControl(
                            "followPause",
                            sheddingLevel: .paused,
                            to: lease,
                            generation: generation,
                            folderPath: path,
                            pausedByGuard: true
                        )
                        lastSentLevel = .paused
                    }
                }
                try? await Task.sleep(for: .seconds(2))
            }
            if let self, self.followerControls.isCurrentMonitor(generation: generation, folderPath: path) {
                self.stopResourceMonitor()
            }
        }
    }
    private func ensureFollowing(folder: URL, initialSheddingLevel: LiveSheddingLevel = .full) {
        let path = folder.path
        let canContinue: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return WarmWorkerCoordinator<WarmSpeechWorker, WarmWorkerModels?>.canContinueStartup(
                for: path,
                transcribeWhileRecording: self.transcriptionMode == .transcribeWhileRecording,
                closing: self.closing,
                paused: self.paused,
                trashing: self.trashing.contains(path),
                stopping: self.stoppingFolders.contains(path),
                activeJobPath: self.active?.path,
                nextPendingJobPath: self.pending.first?.folder.path
            )
        }
        warmCoordinator.ensureFollowing(folder: folder, canContinue: canContinue) { [weak self] _ in
            guard self != nil else { return nil }
            var asrModel: SpeechModelController.JobModel?
            var diarizationLease: NemotronDiarizationModelLease?
            var voiceLease: SavedVoiceModelLease?
            func takeModels() -> WarmWorkerModels? {
                defer {
                    asrModel = nil
                    diarizationLease = nil
                    voiceLease = nil
                }
                if asrModel == nil && diarizationLease == nil && voiceLease == nil { return nil }
                return WarmWorkerModels(asr: asrModel, diarization: diarizationLease, voice: voiceLease)
            }
            func releaseModelsOffMain(_ released: consuming WarmWorkerModels?) async {
                let box = OffMainModelBox(consume released)
                guard box.value != nil else { return }
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    Thread.detachNewThread {
                        box.value = nil
                        continuation.resume()
                    }
                }
            }
            do {
                asrModel = try await SpeechModelController.shared.modelForNewJob()
                guard let readyASR = asrModel else {
                    await releaseModelsOffMain(takeModels())
                    return nil
                }
                diarizationLease = await DiarizationModelController.shared.leaseForJob()
                voiceLease = await SavedVoicesController.shared.leaseForJob()
                guard !Task.isCancelled, canContinue() else {
                    await releaseModelsOffMain(takeModels())
                    return nil
                }
                let engine = readyASR.engineName
                let executable = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/" + readyASR.workerExecutableName)
                let arguments: [String] = ["--model", readyASR.lease.directory.path]
                let voicesDir = SpeechModelController.appData.appendingPathComponent("voices", isDirectory: true)
                struct FollowRequest: Encodable {
                    let id: String
                    let action: String
                    let meeting: String
                    let you: String
                    let others: String
                    let uiLanguage: String
                    let sheddingLevel: Int
                    let diarizationModel: String?
                    let voiceModel: String?
                    let voicesDirectory: String?
                }
                let requestData = try JSONEncoder().encode(FollowRequest(
                    id: UUID().uuidString,
                    action: "follow",
                    meeting: path,
                    you: UXText.text("live.speaker.you"),
                    others: UXText.text("live.speaker.others"),
                    uiLanguage: UXText.language.rawValue,
                    sheddingLevel: initialSheddingLevel.rawValue,
                    diarizationModel: diarizationLease?.directory.path,
                    voiceModel: voiceLease?.directory.path,
                    voicesDirectory: diarizationLease != nil ? voicesDir.path : nil
                ))
                let canonicalPath = LiveTranscriptFeed.canonicalPath(folder)
                let onEvent: @Sendable (Data) -> Void = { [weak self] line in
                    if let progress = TranscriptionProgressEvent.decode(line) {
                        Task { @MainActor [weak self] in
                            guard let self, self.active?.path == folder.path else { return }
                            self.attemptTracker.ingestProgress(progress, for: folder.path)
                        }
                        return
                    }
                    LiveTranscriptFeed.shared.ingest(eventData: line, for: canonicalPath)
                }
                let worker = try await Task.detached(priority: .utility) {
                    try WarmSpeechWorker(executable: executable, arguments: arguments, environment: WhistleEnvironment.worker(), onEvent: onEvent)
                }.value
                if Task.isCancelled || !canContinue() {
                    await worker.terminateImmediatelyAsync(releasing: takeModels())
                    return nil
                }
                let reply: WarmSpeechWorker.Reply
                do {
                    reply = try await worker.send(requestData, timeout: 60)
                } catch {
                    await worker.terminateImmediatelyAsync(releasing: takeModels())
                    return nil
                }
                struct FollowResponse: Decodable { let error: String?; let code: String? }
                let decoded = try? JSONDecoder().decode(FollowResponse.self, from: reply.line)
                if let activeModel = asrModel, reply.exited, decoded?.code == "invalid-model" {
                    await worker.terminateImmediatelyAsync(releasing: takeModels())
                    await SpeechModelController.shared.invalidModel(engine: activeModel.engine, generation: activeModel.generation)
                    return nil
                }
                guard !reply.exited, decoded?.error == nil,
                      !Task.isCancelled, canContinue() else {
                    await worker.terminateImmediatelyAsync(releasing: takeModels())
                    return nil
                }
                return WarmWorkerLease(worker: worker, engine: engine, token: takeModels(), followingFolder: folder)
            } catch {
                await releaseModelsOffMain(takeModels())
                return nil
            }
        }
    }
    @discardableResult
    func stop(_ meeting: LibraryMeeting) -> Task<Void, Never>? {
        let path = meeting.folder.path, id = meeting.id, folder = meeting.folder
        guard !closing, !trashing.contains(path), !stoppingFolders.contains(path), !meeting.metadataReadOnly else { return nil }
        defer { updateRefinementIdle() }
        stoppingFolders.insert(path)
        queuedFolders.remove(path)
        pending.removeAll { $0.folder.path == path }; prepared.remove(path)
        automaticPending.remove(path); explicitRetries.remove(path)
        let child = active?.path == path ? task : nil
        if child == nil {
            attemptTracker.finishAttempt(path: path, preserveUntilTerminalMetadata: true)
        }
        child?.cancel()
        if following?.path == path || warmCoordinator.activeLease?.followingFolder.path == path {
            preemptFollower()
        }
        LiveTranscriptFeed.shared.clear(folder: folder)
        let metadata = preparing?.folder.path == path ? preparing?.work : nil
        #if DEBUG
        let willWrite = fixtureOnStopMetadataWillWrite
        #endif
        let stopTask = Task {
            await waitForWorkerTeardown()
            _ = try? await metadata?.value
            await child?.value
            pending.removeAll { $0.folder.path == path }; prepared.remove(path)
            automaticPending.remove(path); explicitRetries.remove(path)
            do {
                let revision = try await Task.detached(priority:.userInitiated) {
                    #if DEBUG
                    willWrite?(folder)
                    #endif
                    return try MeetingTranscriber.stopForUser(directory:folder,id:id)
                }.value
                if let revision { userStoppedRevisions[path] = revision }
            } catch {
                if !closing, !trashing.contains(path) { NSApp.presentError(error) }
            }
            known.remove(path); schedulingFailures.remove(path)
            stoppingFolders.remove(path); stoppingTasks.removeValue(forKey:path)
            if !closing, !paused, !trashing.contains(path) {
                LibraryStore.shared.refresh(affected:folder)
            }
        }
        stoppingTasks[path] = stopTask
        return stopTask
    }
    func cancel(meeting folder: URL) async {
        let refining = refinements.cancel(folder: folder)
        defer { updateRefinementIdle() }
        let path = folder.path
        trashing.insert(path)
        queuedFolders.remove(path)
        attemptTracker.clear(path: path)
        pending.removeAll { $0.folder.path == path }; prepared.remove(path)
        automaticPending.remove(path); explicitRetries.remove(path)
        let child = active?.path == path ? task : nil
        if child == nil {
            attemptTracker.finishAttempt(path: path, preserveUntilTerminalMetadata: true)
        }
        child?.cancel()
        if following?.path == path || warmCoordinator.activeLease?.followingFolder.path == path {
            preemptFollower()
        }
        LiveTranscriptFeed.shared.clear(folder: folder)
        await waitForWorkerTeardown()
        let metadata = preparing?.folder.path == path ? preparing?.work : nil
        let stopping = stoppingTasks[path]
        _ = try? await metadata?.value
        await child?.value
        await refining?.value
        #if DEBUG
        if stopping != nil { fixtureOnBarrierAwaitingStops?("trash") }
        #endif
        await stopping?.value
        pending.removeAll { $0.folder.path == path }; prepared.remove(path)
        automaticPending.remove(path); explicitRetries.remove(path)
    }
    func releaseTrashed(_ folder: URL) {
        trashing.remove(folder.path); known.remove(folder.path); schedulingFailures.remove(folder.path)
        automaticPending.remove(folder.path); explicitRetries.remove(folder.path)
        userStoppedRevisions.removeValue(forKey:folder.path)
        LiveTranscriptFeed.shared.clear(folder: folder)
    }
    var isRefining: Bool { refinements.isRunning }
    var isBusy: Bool { task != nil || preparation != nil || !pending.isEmpty || !stoppingFolders.isEmpty || !stoppingTasks.isEmpty }
    func beginShutdown() {
        refinements.setIdle(false)
        guard !closing else { return }; closing = true
        preemptFollower()
        task?.cancel(); preparePending()
    }
    func waitForShutdown() async {
        refinements.setIdle(false)
        await refinements.waitForCompletion()
        await terminateWarmWorkerAndWait()
        await preparation?.value
        pending.removeAll(); prepared.removeAll(); queuedFolders.removeAll()
        automaticPending.removeAll(); explicitRetries.removeAll()
        attemptTracker.clearAll()
        await task?.value
        await waitForWorkerTeardown()
        #if DEBUG
        if !stoppingTasks.isEmpty { fixtureOnBarrierAwaitingStops?("shutdown") }
        #endif
        while let next = stoppingTasks.values.first {
            await next.value
        }
        await waitForWorkerTeardown()
    }
    #if DEBUG
    nonisolated enum AttemptOutcome: Equatable, Sendable { case completed, lockContended, alreadySettled, failed, cancelled }
    var preparingFixtureFolder: URL? { RecordingFixture.enabled ? preparing?.folder : nil }
    func containsPendingForTesting(_ folder: URL) -> Bool { pending.contains { $0.folder.path == folder.path } }
    func waitForFixturePreparation() async {
        precondition(RecordingFixture.enabled)
        await preparation?.value
    }
    @ObservationIgnored private var failedFixtureOnce = false
    @ObservationIgnored var fixtureAcceptance: ((URL,String) async -> Void)?
    @ObservationIgnored var fixtureCompletion: ((URL,String,Bool) -> Void)?
    @ObservationIgnored var fixturePreparationStarted: ((URL) -> Void)?
    @ObservationIgnored var fixtureOnAttemptOutcome: ((URL,AttemptOutcome) -> Void)?
    @ObservationIgnored var fixtureOnStopMetadataWillWrite: (@Sendable (URL) -> Void)?
    @ObservationIgnored var fixtureOnBarrierAwaitingStops: ((String) -> Void)?
    #endif
    // Persist accepted queue intent before any inactive folder can move.
    // The active child's paths remain protected; queued folders are rediscovered.
    func pauseForMove() async {
        paused = true
        refinements.setIdle(false)
        await refinements.waitForCompletion()
        await terminateWarmWorkerAndWait()
        await preparation?.value
        pending.removeAll(); prepared.removeAll(); queuedFolders.removeAll()
        automaticPending.removeAll(); explicitRetries.removeAll()
        attemptTracker.clearInactive(keepingActivePath: active?.path)
        #if DEBUG
        if !stoppingTasks.isEmpty { fixtureOnBarrierAwaitingStops?("move") }
        #endif
        while let next = stoppingTasks.values.first {
            await next.value
        }
        await waitForWorkerTeardown()
    }
    func resumeAfterMove() {
        guard !closing else { return }
        paused = false
        known = Set(active.map { [$0.path] } ?? [])
        updateRefinementIdle()
    }
    var fixtureOverridesSpeechReadiness: Bool {
        #if DEBUG
        return RecordingFixture.transcribes
        #else
        return false
        #endif
    }

    private func desiredSpeechModelName() -> String {
        if SpeechModelController.shared.usesCohereNano && SpeechModelController.shared.cohereDownloaded {
            return "cohere-nano"
        } else if SpeechModelController.shared.usesParakeet && SpeechModelController.shared.downloaded {
            return "parakeet"
        } else {
            return "none"
        }
    }

    func consider(_ meetings: [LibraryMeeting], automatic: Bool) {
        attemptTracker.reconcile(activePaths: Set(meetings.compactMap { TranscribingPresentation.isActive($0.state) ? $0.folder.path : nil }))
        guard !closing, !paused else { return }
        let recordingMeeting = meetings.first {
            $0.state.lifecycle == .recording && !trashing.contains($0.folder.path) && !stoppingFolders.contains($0.folder.path)
        }
        let savingFolderPaths = Set(meetings.compactMap { meeting -> String? in
            guard meeting.state.lifecycle == .saving,
                  !trashing.contains(meeting.folder.path),
                  !stoppingFolders.contains(meeting.folder.path) else { return nil }
            return meeting.folder.path
        })
        activeRecordingFolder = recordingMeeting?.folder
        defer { updateRefinementIdle() }
        let followedIsSaving = warmCoordinator.followedFolder.map { savingFolderPaths.contains($0.path) } ?? false
        if recordingMeeting != nil || followedIsSaving { refinements.setIdle(false) }
        guard automatic else { return }
        let mode = transcriptionMode
        let byPath = Dictionary(uniqueKeysWithValues:meetings.map { ($0.folder.path,$0) })
        pending.removeAll { queued in
            let path = queued.folder.path
            guard automaticPending.contains(path), preparing?.folder.path != path,
                  let current = byPath[path], !current.canQueueAutomatically else { return false }
            queuedFolders.remove(path)
            prepared.remove(path); known.remove(path); automaticPending.remove(path); explicitRetries.remove(path)
            attemptTracker.clear(path: path)
            return true
        }
        let unsettled = Set(meetings.filter { [.none,.queued,.running].contains($0.state.transcript) }.map(\.folder.path))
        known.formIntersection(unsettled.union(pending.map(\.folder.path)).union(active.map { [$0.path] } ?? []))
        for meeting in meetings where userStoppedRevisions[meeting.folder.path] != nil {
            if meeting.transcriptPaused || ![.queued,.running].contains(meeting.state.transcript),
               let stopped = userStoppedRevisions[meeting.folder.path], (meeting.metadataRevision ?? -1) >= stopped {
                userStoppedRevisions.removeValue(forKey:meeting.folder.path)
            }
        }
        let candidates = meetings.filter(\.canQueueAutomatically)
            .sorted { ($0.timeSortKey ?? "") < ($1.timeSortKey ?? "") }
        let speechReady = SpeechModelController.shared.allowsAutomaticTranscription || fixtureOverridesSpeechReadiness
        for meeting in candidates where !schedulingFailures.contains(meeting.folder.path) {
            let status: SpeechTranscriptionGate.TranscriptStatus
            switch meeting.state.transcript {
            case .none: status = .none
            case .queued: status = .queued
            case .running: status = .running
            case .done: status = .done
            case .failed: status = .failed
            case .damaged: status = .damaged
            }
            // D-1662 / D-1666: while no speech model is ready, skip all automatic candidates
            // (.none, .queued, .running) so recordings wait for setup instead of failing.
            guard SpeechTranscriptionGate.automaticDecision(
                status: status,
                recordOnly: mode == .recordOnly,
                speechReady: speechReady
            ) == .enqueue else { continue }
            if let stopped = userStoppedRevisions[meeting.folder.path], (meeting.metadataRevision ?? -1) <= stopped { continue }
            enqueue(meeting, automatic: true)
        }
        if !RecordingFixture.transcribes {
            for meeting in meetings where !trashing.contains(meeting.folder.path) {
                refinements.consider(meeting)
            }
        }
        switch warmCoordinator.followerDisposition(
            transcribeWhileRecording: mode == .transcribeWhileRecording,
            speechReady: speechReady,
            hasActiveOrPendingJob: task != nil || !pending.isEmpty,
            recordingFolder: recordingMeeting?.folder,
            savingFolderPaths: savingFolderPaths
        ) {
        case .monitorRecording(let folder):
            ensureResourceMonitor(for: folder)
        case .preserveForHandoff:
            stopResourceMonitor()
        case .preempt:
            stopResourceMonitor()
            preemptFollower()
        case .none:
            stopResourceMonitor()
        }
    }
    func enqueue(_ meeting: LibraryMeeting, retry: Bool = false, automatic: Bool = false) {
        let path = meeting.folder.path
        guard !closing, !paused, !trashing.contains(path), !stoppingFolders.contains(path),
              !meeting.metadataReadOnly, meeting.state.lifecycle == .saved, !meeting.audioFiles.isEmpty,
              active?.path != path else { return }
        if let existingIndex = pending.firstIndex(where: { $0.folder.path == path }) {
            if !automatic {
                automaticPending.remove(path)
                if retry { explicitRetries.insert(path) }
                pending[existingIndex] = meeting
                attemptTracker.enqueue(path: path, hasPartialProgress: meeting.hasPartialTranscriptProgress)
            }
            return
        }
        if !automatic {
            userStoppedRevisions.removeValue(forKey:path)
            if retry || meeting.transcriptPaused { known.remove(path) }
            if following?.path != path, warmCoordinator.activeLease?.followingFolder.path != path {
                preemptFollower()
            }
        } else if retry {
            known.remove(path)
        }
        guard known.insert(path).inserted else { return }
        schedulingFailures.remove(path)
        if automatic { automaticPending.insert(path); explicitRetries.remove(path) }
        else { automaticPending.remove(path); if retry { explicitRetries.insert(path) } else { explicitRetries.remove(path) } }
        queuedFolders.insert(path)
        attemptTracker.enqueue(path: path, hasPartialProgress: meeting.hasPartialTranscriptProgress)
        refinements.setIdle(false)
        pending.append(meeting); preparePending()
    }
    func writeDown(_ detail: MeetingDetailModel) {
        guard !closing, !paused, detail.meeting.canWriteDown else { return }
        guard let original = detail.fileURL else {
            switch SpeechTranscriptionGate.explicitWriteDownDecision(
                hasReadySpeechModel: SpeechModelController.shared.hasReadySpeechModel || fixtureOverridesSpeechReadiness
            ) {
            case .enqueue:
                enqueue(detail.meeting, retry: detail.meeting.state.transcript == .failed || detail.meeting.hasNoSpeech)
            case .promptSetup:
                SpeechModelController.shared.presentSetupBanner()
            }
            return
        }
        LibraryImportCoordinator.shared.open(original,writingDown:true,retaining:detail)
    }
    private func preparePending() {
        guard preparation == nil else { return }
        preparation = Task {
            defer { preparation = nil }
            while let meeting = pending.first(where:{ !prepared.contains($0.folder.path) }) {
                let path = meeting.folder.path
                let isAutomatic = automaticPending.contains(path)
                let isExplicitRetry = explicitRetries.contains(path)
                do {
                    defer { preparing = nil }
                    var stillEligible = true
                    if ![.queued,.running].contains(meeting.state.transcript) || isExplicitRetry {
                        let desiredModel = desiredSpeechModelName()
                        let initialETAMinutes: Int64?
                        if desiredModel != "none" {
                            let speed = TranscriptionSpeedStore.initialETA(
                                for: desiredModel,
                                hasDiarization: DiarizationModelController.shared.modelReady,
                                defaults: RecordingPreferences.defaults
                            )
                            initialETAMinutes = TranscriptionSpeedStore.estimatedMinutes(
                                durationMs: meeting.durationMs,
                                secondsPerAudioSecond: speed
                            )
                        } else {
                            initialETAMinutes = nil
                        }
                        let work = Task.detached(priority:.userInitiated) {
                            guard try MeetingTranscriber.queueIfEligible(
                                directory: meeting.folder,
                                id: meeting.id,
                                automatic: isAutomatic,
                                explicitRetry: isExplicitRetry,
                                initialETAMinutes: initialETAMinutes
                            ) else {
                                throw CancellationError()
                            }
                        }
                        preparing = (meeting.folder,work)
                        #if DEBUG
                        if RecordingFixture.enabled { fixturePreparationStarted?(meeting.folder) }
                        #endif
                        do {
                            try await work.value
                        } catch is CancellationError {
                            stillEligible = false
                        }
                    }
                    if !stillEligible {
                        queuedFolders.remove(path)
                        pending.removeAll { $0.folder.path == path }; known.remove(path)
                        automaticPending.remove(path); explicitRetries.remove(path)
                        attemptTracker.clear(path: path)
                        startNext()
                    } else if !trashing.contains(path), !stoppingFolders.contains(path), pending.contains(where:{ $0.folder == meeting.folder }) {
                        prepared.insert(path); startNext()
                    }
                } catch {
                    queuedFolders.remove(path)
                    pending.removeAll { $0.folder.path == path }; known.remove(path)
                    automaticPending.remove(path); explicitRetries.remove(path)
                    attemptTracker.clear(path: path)
                    schedulingFailures.insert(path)
                    if !closing, !trashing.contains(path) { NSApp.presentError(error) }; startNext()
                }
            }
        }
    }
    private func startNext() {
        defer { updateRefinementIdle() }
        guard !closing, !paused, task == nil, !pending.isEmpty else { return }
        let nextPath = pending[0].folder.path
        guard prepared.contains(nextPath) else { return }
        let meeting = pending.removeFirst(); active = meeting.folder
        attemptTracker.beginAttempt(path: nextPath, hasPartialProgress: meeting.hasPartialTranscriptProgress)
        queuedFolders.remove(nextPath)
        prepared.remove(nextPath); automaticPending.remove(nextPath); explicitRetries.remove(nextPath)
        let powerLease = PowerActivityGuard.shared.acquire(reason: "Zirmeto transcription")
        task = Task {
            defer { powerLease.release() }
            var completedSuccessfully = false
            var retryDeferred = false
            var alreadySettled = false
            var awaitingSpeechModel = false
            #if DEBUG
            var debugOutcome: AttemptOutcome = .failed
            #endif
            do {
                let precheck = try await Task.detached(priority:.userInitiated) {
                    try MeetingTranscriber.precheckAttempt(directory:meeting.folder)
                }.value
                try Task.checkCancellation()
                switch precheck {
                case .lockContended:
                    retryDeferred = true
                    #if DEBUG
                    debugOutcome = .lockContended
                    #endif
                case .alreadySettled:
                    alreadySettled = true
                    #if DEBUG
                    debugOutcome = .alreadySettled
                    #endif
                case .eligible:
                    let asrLease = await SemanticIndexCoordinator.shared.acquireASRExclusion()
                    defer { Task { await asrLease.release() } }
                    struct Request: Encodable {
                        let id: String
                        let action: String
                        let meeting: String
                        let me: String
                        let others: String
                        let uiLanguage: String
                        let initialETA: Double?
                        let diarizationModel: String?
                        let voiceModel: String?
                        let voicesDirectory: String?
                        let progressEvents: Bool
                    }
                    let voicesDir = SpeechModelController.appData.appendingPathComponent("voices", isDirectory: true)
                    func encodeTranscribeRequest(diarization: NemotronDiarizationModelLease?, voice: SavedVoiceModelLease?, initialETA: Double?) throws -> Data {
                        try JSONEncoder().encode(Request(
                            id: UUID().uuidString,
                            action: "transcribeMeeting",
                            meeting: meeting.folder.path,
                            me: UXText.text("common.me"),
                            others: UXText.text("common.theOthers"),
                            uiLanguage: UXText.language.rawValue,
                            initialETA: initialETA,
                            diarizationModel: diarization?.directory.path,
                            voiceModel: voice?.directory.path,
                            voicesDirectory: diarization != nil ? voicesDir.path : nil,
                            progressEvents: true
                        )) + Data([10])
                    }
                    let meetingFolder = meeting.folder
                    let onProgressEvent: @Sendable (Data) -> Void = { [weak self] line in
                        guard let progress = TranscriptionProgressEvent.decode(line) else { return }
                        Task { @MainActor [weak self] in
                            guard let self, self.active?.path == meetingFolder.path else { return }
                            self.attemptTracker.ingestProgress(progress, for: meetingFolder.path)
                        }
                    }
                    let desiredEngine = desiredSpeechModelName()
                    var fixtureOverridesWorker = false
                    #if DEBUG
                    if RecordingFixture.transcribes {
                        fixtureOverridesWorker = true
                    }
                    #endif
                    // Warm handoff: invalidate queued monitor callbacks and drain the control chain
                    // until stable before claiming the warm worker for `transcribeMeeting`.
                    await stopResourceMonitorAndDrainControls()
                    try Task.checkCancellation()
                    let handedOffWarm: WarmWorkerLease?
                    if !fixtureOverridesWorker,
                       let lease = await warmCoordinator.awaitAndClaimForHandoff(folder: meeting.folder, desiredEngine: desiredEngine) {
                        handedOffWarm = lease
                    } else {
                        handedOffWarm = nil
                        await terminateWarmWorkerAndWait()
                        try Task.checkCancellation()
                    }
                    struct Response: Decodable { let error: String?; let code: String? }
                    if let warm = handedOffWarm {
                        defer {
                            warmCoordinator.releaseHandedOff(warm, graceful: true)
                        }
                        try Task.checkCancellation()
                        let initialETA = TranscriptionSpeedStore.initialETA(
                            for: warm.engine,
                            hasDiarization: warm.token?.diarization != nil,
                            defaults: RecordingPreferences.defaults
                        )
                        let warmInput = try encodeTranscribeRequest(
                            diarization: warm.token?.diarization,
                            voice: warm.token?.voice,
                            initialETA: initialETA
                        )
                        activeModel = warm.engine
                        #if DEBUG
                        if SettingsFixture.id != nil, let acceptance = fixtureAcceptance {
                            await acceptance(meeting.folder, activeModel ?? "")
                        }
                        #endif
                        let jobStarted = ProcessInfo.processInfo.systemUptime
                        let reply = try await warm.worker.send(warmInput, timeout: 24 * 60 * 60)
                        let response = try? JSONDecoder().decode(Response.self, from: reply.line)
                        if let model = warm.token?.asr, reply.exited, response?.code == "invalid-model" {
                            await SpeechModelController.shared.invalidModel(engine: model.engine, generation: model.generation)
                            throw TranscriptionFailure.runtime("speech model invalid or unavailable")
                        } else {
                            guard (!reply.exited || reply.status == 0), let response else { throw TranscriptionFailure.runtime("worker exited") }
                            if let error = response.error {
                                if error.contains("meeting is already being written down") {
                                    retryDeferred = true
                                    #if DEBUG
                                    debugOutcome = .lockContended
                                    #endif
                                } else {
                                    throw TranscriptionFailure.runtime(error)
                                }
                            } else {
                                completedSuccessfully = true
                                #if DEBUG
                                debugOutcome = .completed
                                #endif
                                if let durationMs = meeting.durationMs, durationMs > Int64(0) {
                                    TranscriptionSpeedStore.recordJob(
                                        model: warm.engine,
                                        audioDurationSeconds: Double(durationMs) / 1000.0,
                                        wallElapsedSeconds: max(0, ProcessInfo.processInfo.systemUptime - jobStarted),
                                        defaults: RecordingPreferences.defaults
                                    )
                                }
                            }
                        }
                        SpeechModelController.shared.transcriptionFinished(engine: activeModel ?? "", succeeded: completedSuccessfully)
                    } else {
                        let model = try await SpeechModelController.shared.modelForNewJob()
                        let diarizationLease = await DiarizationModelController.shared.leaseForJob()
                        let voiceLease = await SavedVoicesController.shared.leaseForJob()
                        defer { withExtendedLifetime((model, diarizationLease, voiceLease)) {} }
                        let initialETA = model.map {
                            TranscriptionSpeedStore.initialETA(
                                for: $0.engineName,
                                hasDiarization: diarizationLease != nil,
                                defaults: RecordingPreferences.defaults
                            )
                        }
                        let input = try encodeTranscribeRequest(
                            diarization: diarizationLease,
                            voice: voiceLease,
                            initialETA: initialETA
                        )
                        var worker: URL?
                        var arguments: [String] = []
                        if let model {
                            worker = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/" + model.workerExecutableName)
                            arguments = ["--model", model.lease.directory.path]
                            activeModel = model.engineName
                        } else if SpeechTranscriptionGate.missingModelDisposition(fixtureOverridesWorker: fixtureOverridesWorker) == .runFixtureWorker {
                            worker = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/zirmeto-cohere-worker")
                            arguments = ["--fixture-transcribe"]
                            activeModel = "cohere-nano"
                        } else {
                            // D-1666: No speech model is installed (e.g. removed while queued).
                            // Preserve unpaused `queued` status instead of marking `.failed` so
                            // the readiness gate holds it until setup completes and received /
                            // record-only explicitly queued recordings resume automatically.
                            awaitingSpeechModel = true
                            try? await Task.detached(priority: .userInitiated) {
                                try MeetingTranscriber.revertToWaitingIfOwnedAndUnsettled(directory: meeting.folder, id: meeting.id)
                            }.value
                        }
                        if var worker {
                            #if DEBUG
                            if SettingsFixture.id != nil, let acceptance = fixtureAcceptance {
                                await acceptance(meeting.folder, activeModel ?? "")
                            }
                            if RecordingFixture.transcribes, LibraryLaunchContext.argument("-ZirmetoFailTranscriptionOnce") == "YES", !failedFixtureOnce {
                                failedFixtureOnce = true; worker = URL(fileURLWithPath: "/usr/bin/false")
                            }
                            if RecordingFixture.transcribes, LibraryLaunchContext.argument("-ZirmetoSlowTranscription") == "YES" {
                                worker = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/zirmeto-cohere-worker")
                                arguments = ["--fixture-wait-for-cancellation"]
                            }
                            #endif
                            let jobStarted = ProcessInfo.processInfo.systemUptime
                            let result = try await WhistleSubprocess.run(executable: worker, arguments: arguments, environment: WhistleEnvironment.worker(), input: input, timeout: 24 * 60 * 60, onEvent: onProgressEvent)
                            // Startup model checks fail before the worker can read or edit the meeting.
                            // Never silently fall back to Whistle or switch models; preserve recording for retry.
                            if let model, result.status != 0,
                               (try? JSONDecoder().decode(Response.self, from: result.stdout).code) == "invalid-model" {
                                await SpeechModelController.shared.invalidModel(engine: model.engine, generation: model.generation)
                                throw TranscriptionFailure.runtime("speech model invalid or unavailable")
                            }
                            guard result.status == 0, result.inputError == nil else { throw TranscriptionFailure.runtime("worker exited") }
                            let response = try JSONDecoder().decode(Response.self, from: result.stdout)
                            if let error = response.error {
                                if error.contains("meeting is already being written down") {
                                    retryDeferred = true
                                    #if DEBUG
                                    debugOutcome = .lockContended
                                    #endif
                                } else {
                                    throw TranscriptionFailure.runtime(error)
                                }
                            } else {
                                completedSuccessfully = true
                                #if DEBUG
                                debugOutcome = .completed
                                #endif
                                if let model, let durationMs = meeting.durationMs, durationMs > Int64(0) {
                                    TranscriptionSpeedStore.recordJob(
                                        model: model.engineName,
                                        audioDurationSeconds: Double(durationMs) / 1000.0,
                                        wallElapsedSeconds: max(0, ProcessInfo.processInfo.systemUptime - jobStarted),
                                        defaults: RecordingPreferences.defaults
                                    )
                                }
                            }
                            SpeechModelController.shared.transcriptionFinished(engine:activeModel ?? "",succeeded:completedSuccessfully)
                        }
                    }
                }
            } catch is CancellationError {
                #if DEBUG
                debugOutcome = .cancelled
                #endif
                // Quit pauses work. Preserve the sidecar and its reference for
                // next-launch recovery instead of turning cancellation into failure.
                if !stoppingFolders.contains(meeting.folder.path), !trashing.contains(meeting.folder.path) {
                    try? await Task.detached(priority:.userInitiated) {
                        try MeetingTranscriber.pauseForResume(directory:meeting.folder,id:meeting.id)
                    }.value
                    if !closing { retryDeferred = true }
                }
            } catch {
                // Worker crashes and bundle/decoder failures take the retry path only when
                // no other process holds `.transcription.lock` or already settled this meeting.
                let disposition = (try? await Task.detached(priority:.userInitiated) {
                    try MeetingTranscriber.failAttemptIfOwnedAndUnsettled(directory:meeting.folder,id:meeting.id)
                }.value) ?? .eligible
                switch disposition {
                case .lockContended:
                    retryDeferred = true
                    #if DEBUG
                    debugOutcome = .lockContended
                    #endif
                case .alreadySettled:
                    alreadySettled = true
                    #if DEBUG
                    debugOutcome = .alreadySettled
                    #endif
                case .eligible:
                    #if DEBUG
                    debugOutcome = .failed
                    #endif
                }
            }
            if !alreadySettled && !retryDeferred {
                await Task.detached { SegmentedAudio.removeAbandonedScratch() }.value
            }
            let finishedModel = activeModel ?? ""
            let preserveProgress = !closing && !trashing.contains(meeting.folder.path)
            attemptTracker.finishAttempt(path: meeting.folder.path, preserveUntilTerminalMetadata: preserveProgress)
            active = nil; activeModel = nil; task = nil
            if !retryDeferred {
                LiveTranscriptFeed.shared.clear(folder: meeting.folder)
            }
            if retryDeferred || alreadySettled || awaitingSpeechModel { known.remove(meeting.folder.path) }
            if completedSuccessfully, !RecordingFixture.transcribes, !closing, !trashing.contains(meeting.folder.path) {
                refinements.enqueue(folder: meeting.folder, id: meeting.id)
            }
            startNext()
            if task == nil, pending.isEmpty, transcriptionMode == .transcribeWhileRecording, let recording = activeRecordingFolder {
                ensureResourceMonitor(for: recording)
            }
            if retryDeferred, !closing, !trashing.contains(meeting.folder.path), !stoppingFolders.contains(meeting.folder.path) {
                let folder = meeting.folder
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for:.milliseconds(300))
                    guard let self, !self.closing, !self.paused,
                          !self.trashing.contains(folder.path), !self.stoppingFolders.contains(folder.path) else { return }
                    LibraryStore.shared.refresh(affected:folder)
                }
            } else if !closing, !paused, !trashing.contains(meeting.folder.path), !stoppingFolders.contains(meeting.folder.path) {
                LibraryStore.shared.refresh(affected:meeting.folder)
                if completedSuccessfully {
                    MeetingSummaryController.shared.triggerAutomaticPostTranscription(folder: meeting.folder)
                }
            }
            #if DEBUG
            fixtureOnAttemptOutcome?(meeting.folder,debugOutcome)
            if SettingsFixture.id != nil, !alreadySettled, !retryDeferred {
                fixtureCompletion?(meeting.folder,finishedModel,completedSuccessfully)
            }
            #endif
        }
    }
}

