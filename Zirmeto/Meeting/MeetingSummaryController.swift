// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ZirmetoLibrary
import ZirmetoSummary
import Foundation
import Observation

/// Coordinates local LLM summarization, 2-stage automatic title generation after
/// transcription, atomic persistence, and thermal/memory-pressure lifecycle discipline.
@MainActor @Observable final class MeetingSummaryController {
    static let shared = MeetingSummaryController()

    private(set) var phases: [UUID: MeetingSummaryPhase] = [:]
    @ObservationIgnored private var activeTasks: [UUID: Task<Void, Never>] = [:]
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
        if let active = phases[meeting.id] {
            return active
        }
        if let record = meeting.summaryRecord {
            return .ready(Self.persisted(from: record))
        }
        if let markdown = meeting.summaryMarkdown, !markdown.isEmpty {
            return .ready(
                PersistedMeetingSummary(
                    markdown: markdown,
                    modelId: "portable",
                    promptVersion: PersistedMeetingSummary.currentPromptVersion,
                    generatedAtUtc: "",
                    transcriptDigest: ""
                )
            )
        }
        return .idle
    }

    func isRunning(for meetingID: UUID) -> Bool {
        phases[meetingID]?.isRunning ?? false
    }

    func cancel(meetingID: UUID, restoreExisting meeting: LibraryMeeting? = nil) {
        activeTasks[meetingID]?.cancel()
        activeTasks[meetingID] = nil
        if let record = meeting?.summaryRecord {
            phases[meetingID] = .ready(Self.persisted(from: record))
        } else {
            phases[meetingID] = .cancelled
        }
    }

    func summarize(meeting: LibraryMeeting, regenerate: Bool = false) {
        guard meeting.state.lifecycle == .saved,
              meeting.state.transcript == .done,
              !meeting.transcriptItems.isEmpty,
              !isRunning(for: meeting.id) else {
            return
        }
        if !regenerate, meeting.summaryRecord != nil {
            return
        }

        let meetingID = meeting.id
        let folder = meeting.folder
        let titleSource = meeting.titleSource
        let language = UXText.language
        let locale = UXText.locale
        let lifecycle = self.lifecycle
        let holder = self.backendBox

        phases[meetingID] = .summarizing
        let task = Task { [weak self] in
            defer {
                self?.activeTasks[meetingID] = nil
            }
            guard let target = await LocalLLMModelController.shared.resolvedInferenceTarget() else {
                self?.phases[meetingID] = .modelUnavailable
                return
            }
            let transcript = await Task.detached(priority: .userInitiated) {
                MeetingSummaryStore.transcriptText(for: meeting, language: language, locale: locale)
            }.value
            guard !transcript.isEmpty else {
                self?.phases[meetingID] = .idle
                return
            }

            let backend = await holder.backend(for: target.url, selection: target.selection, lifecycle: lifecycle)
            await self?.runOrchestrator(
                meetingID: meetingID,
                folder: folder,
                transcript: transcript,
                titleSource: titleSource,
                backend: backend,
                selection: target.selection
            )
        }
        activeTasks[meetingID] = task
        Task { await lifecycle.registerActiveTask(task) }
    }

    /// Automatically runs 2-stage progressive titles & summary after transcription completes,
    /// provided a local LLM model is installed and system resources allow inference.
    /// NEVER overwrites user-edited titles (`titleSource == "user"`).
    func triggerAutomaticPostTranscription(folder: URL) {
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
                  meeting.state.lifecycle == .saved,
                  meeting.state.transcript == .done,
                  !meeting.transcriptItems.isEmpty,
                  !self.isRunning(for: meeting.id) else {
                return
            }
            // Skip if a summary for this exact transcript already exists and title is already set.
            let language = UXText.language
            let locale = UXText.locale
            let transcript = await Task.detached(priority: .utility) {
                MeetingSummaryStore.transcriptText(for: meeting, language: language, locale: locale)
            }.value
            guard !transcript.isEmpty else { return }
            let digest = PersistedMeetingSummary.transcriptDigest(for: transcript)
            if let existing = meeting.summaryRecord, existing.transcriptDigest == digest {
                return
            }

            let backend = await self.backendBox.backend(
                for: target.url,
                selection: target.selection,
                lifecycle: self.lifecycle
            )
            let meetingID = meeting.id
            let work = Task { [weak self] in
                defer { self?.activeTasks[meetingID] = nil }
                await self?.runOrchestrator(
                    meetingID: meetingID,
                    folder: meeting.folder,
                    transcript: transcript,
                    titleSource: meeting.titleSource,
                    backend: backend,
                    selection: target.selection
                )
            }
            self.activeTasks[meetingID] = work
            await self.lifecycle.registerActiveTask(work)
        }
    }

    private func runOrchestrator(
        meetingID: UUID,
        folder: URL,
        transcript: String,
        titleSource: String,
        backend: any LocalLLMBackend,
        selection: LocalLLMTierSelection
    ) async {
        let callbacks = MeetingSummaryRunCallbacks(
            onPhaseChange: { [weak self] phase in
                await MainActor.run {
                    self?.phases[meetingID] = phase
                }
            },
            onAutoTitle: { title in
                let applied = try await Task.detached(priority: .utility) {
                    try MeetingSummaryStore.applyAutomaticTitle(title, in: folder, id: meetingID)
                }.value
                if applied {
                    await MainActor.run {
                        LibraryStore.shared.refresh(affected: folder)
                    }
                }
            },
            onPersistSummary: { persisted in
                let record = MeetingSummaryRecord(
                    schemaVersion: persisted.schemaVersion,
                    markdown: persisted.markdown,
                    modelId: persisted.modelId,
                    promptVersion: persisted.promptVersion,
                    generatedAtUtc: persisted.generatedAtUtc,
                    transcriptDigest: persisted.transcriptDigest
                )
                try await Task.detached(priority: .utility) {
                    try MeetingSummaryStore.save(record, in: folder, id: meetingID)
                }.value
                await MainActor.run {
                    LibraryStore.shared.refresh(affected: folder)
                }
            }
        )

        do {
            _ = try await MeetingSummaryOrchestrator.run(
                transcript: transcript,
                titleSource: titleSource,
                backend: backend,
                selection: selection,
                lifecycle: lifecycle,
                callbacks: callbacks
            )
        } catch is CancellationError {
            phases[meetingID] = .cancelled
        } catch let error as LocalLLMBackendError {
            switch error {
            case .pausedByResources(let reasons):
                phases[meetingID] = .pausedByResources(reasons)
            case .binaryNotFound:
                phases[meetingID] = .failed("llama-server was not found on this Mac.")
            case .modelNotFound:
                phases[meetingID] = .modelUnavailable
            default:
                phases[meetingID] = .failed(String(describing: error))
            }
        } catch {
            phases[meetingID] = .failed(error.localizedDescription)
        }
    }

    private static func persisted(from record: MeetingSummaryRecord) -> PersistedMeetingSummary {
        PersistedMeetingSummary(
            schemaVersion: record.schemaVersion,
            markdown: record.markdown,
            modelId: record.modelId,
            promptVersion: record.promptVersion,
            generatedAtUtc: record.generatedAtUtc,
            transcriptDigest: record.transcriptDigest
        )
    }
}
