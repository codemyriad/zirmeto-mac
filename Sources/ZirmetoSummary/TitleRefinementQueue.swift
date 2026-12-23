// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ZirmetoLibrary

/// Serial, opportunistic work. Keep the running item at the head until it
/// finishes so preemption preserves FIFO order and the cancellation barrier.
@MainActor public final class TitleRefinementQueue {
    struct Result: Sendable {
        let digest: Data?
        let changed: Bool
        static let skipped = Result(digest: nil, changed: false)
    }

    private struct Candidate {
        let folder: URL
        let id: UUID
    }

    private var pending: ArraySlice<Candidate> = []
    private var queued: Set<String> = []
    private var attempted: [String: Data] = [:]
    private var running: String?
    private var worker: Task<Void, Never>?
    private var idle = false
    private let attempt: @MainActor (URL, UUID, Data?) async -> Result
    private let refresh: (URL) -> Void

    public convenience init(refresh: @escaping (URL) -> Void) {
        self.init(attempt: { folder, id, previous in
            await AppleTitleRefiner.attempt(folder: folder, id: id, previous: previous)
        }, refresh: refresh)
    }

    init(attempt: @escaping @MainActor (URL, UUID, Data?) async -> Result,
         refresh: @escaping (URL) -> Void) {
        self.attempt = attempt
        self.refresh = refresh
    }

    public var downloaded: DownloadedTitleRefiner? {
        didSet {
            worker?.cancel()
            pending = []
            queued.removeAll()
        }
    }

    public var isRunning: Bool { worker != nil }

    public func enqueue(folder: URL, id: UUID) {
        guard queued.insert(folder.path).inserted else { return }
        pending.append(Candidate(folder: folder, id: id))
        drain()
    }

    public func consider(_ meeting: LibraryMeeting) {
        // Downloaded models only run on completion, never on a library scan.
        guard downloaded == nil, meeting.titleGeneration == .instant, meeting.state.transcript == .done,
              let digest = meeting.sidecarDigest, attempted[meeting.folder.path] != digest else { return }
        enqueue(folder: meeting.folder, id: meeting.id)
    }

    public func setIdle(_ idle: Bool) {
        self.idle = idle
        if idle { drain() } else { worker?.cancel() }
    }

    public func cancel(folder: URL) -> Task<Void, Never>? {
        let path = folder.path
        pending.removeAll { $0.folder.path == path }
        queued.remove(path)
        attempted.removeValue(forKey: path)
        guard running == path else { return nil }
        worker?.cancel()
        return worker
    }

    public func waitForCompletion() async {
        while let worker { await worker.value }
    }

    private func drain() {
        guard idle, worker == nil, let next = pending.first else { return }
        let path = next.folder.path
        running = path
        worker = Task(priority: .utility) {
            let result: Result
            if let downloaded {
                do {
                    try Task.checkCancellation()
                    try await downloaded.refine(folder: next.folder, id: next.id)
                    result = Result(digest: nil, changed: true)
                } catch { result = .skipped }
            } else {
                result = await attempt(next.folder, next.id, attempted[path])
            }
            if !Task.isCancelled {
                pending.removeFirst()
                if pending.isEmpty { pending = [] }
                queued.remove(path)
                if let digest = result.digest { attempted[path] = digest }
                if result.changed { refresh(next.folder) }
            }
            running = nil
            worker = nil
            drain()
        }
    }
}
