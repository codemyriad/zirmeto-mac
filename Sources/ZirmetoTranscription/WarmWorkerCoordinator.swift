// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ZirmetoWhistle

private final class OffMainBox<Value: Sendable>: @unchecked Sendable {
    var value: Value?
    init(_ value: Value) { self.value = value }
}

/// Minimal teardown/liveness contract for a managed warm worker process.
public protocol WarmWorkerManaging: AnyObject, Sendable {
    var isAlive: Bool { get }
    func shutdown()
    func terminateImmediately()
}

extension WarmWorkerManaging {
    /// Runs `shutdown()` on a dedicated non-cooperative OS thread so blocking
    /// waits (`waitUntilExit`, pipe drains, or test gates) cannot starve the
    /// Swift Concurrency cooperative thread pool.
    public func shutdownAsync() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Thread.detachNewThread {
                self.shutdown()
                continuation.resume()
            }
        }
    }

    /// Runs `terminateImmediately()` on a dedicated non-cooperative OS thread so
    /// blocking waits cannot starve the Swift Concurrency cooperative thread pool.
    public func terminateImmediatelyAsync() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Thread.detachNewThread {
                self.terminateImmediately()
                continuation.resume()
            }
        }
    }

    /// Runs `terminateImmediately()` on a dedicated non-cooperative OS thread and
    /// releases `token` on that same thread after termination completes so any
    /// synchronous cleanup in `token`'s `deinit` stays off `@MainActor` and off
    /// the Swift Concurrency cooperative thread pool.
    public func terminateImmediatelyAsync<Token: Sendable>(releasing token: consuming Token) async {
        let box = OffMainBox(consume token)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Thread.detachNewThread {
                self.terminateImmediately()
                box.value = nil
                continuation.resume()
            }
        }
    }
}

extension WarmSpeechWorker: WarmWorkerManaging {}

/// Reconciled warm-follower action for a library snapshot.
public enum WarmFollowerDisposition: Equatable, Sendable {
    /// Start or keep the resource monitor and warm follower on this recording folder.
    case monitorRecording(URL)
    /// Stop the resource monitor, but keep the warm worker alive so an imminent
    /// `.recording` -> `.saving` -> `.saved` handoff (or already-queued job) can claim it.
    case preserveForHandoff
    /// Stop the resource monitor and preempt the warm worker.
    case preempt
    /// Stop the resource monitor; no warm worker is active or starting.
    case none
}

/// Serializes warm-worker startup, preemption, handoff release, and lifecycle
/// barriers (`pauseForMove`, `waitForShutdown`, model switch, cold transcription)
/// through a single retained teardown chain so at most one worker is alive at a time
/// and barriers never return while a previous child is still tearing down.
@MainActor
public final class WarmWorkerCoordinator<Worker: WarmWorkerManaging, Token: Sendable> {
    public struct Lease: Sendable {
        public let worker: Worker
        public let engine: String
        public let token: Token
        public let followingFolder: URL
        fileprivate var exclusionRelease: (@Sendable () async -> Void)?

        public init(worker: Worker, engine: String, token: Token, followingFolder: URL) {
            self.worker = worker
            self.engine = engine
            self.token = token
            self.followingFolder = followingFolder
            self.exclusionRelease = nil
        }

        fileprivate func withExclusionRelease(_ release: (@Sendable () async -> Void)?) -> Lease {
            var copy = self
            copy.exclusionRelease = release
            return copy
        }
    }

    public private(set) var following: URL? {
        didSet { onFollowingChanged?(following) }
    }
    public var onFollowingChanged: ((URL?) -> Void)?
    /// Optional async exclusion hook (e.g. `SemanticIndexCoordinator.acquireASRExclusion`)
    /// acquired before spawning a live worker and released only after the worker has
    /// fully terminated or failed to start.
    public var onAcquireExclusion: (@Sendable () async -> (@Sendable () async -> Void))?

    public private(set) var activeLease: Lease?
    private var followStartTask: Task<Void, Never>?
    private var followGeneration: UInt64 = 0
    private var teardownTask: Task<Void, Never>?
    private var teardownGeneration: UInt64 = 0

    public var hasActiveOrStartingWorker: Bool { activeLease != nil || followStartTask != nil }
    public var hasPendingTeardown: Bool { teardownTask != nil }
    public var followedFolder: URL? { activeLease?.followingFolder ?? following }

    /// Returns whether an in-flight warm-worker startup for `folderPath` should be allowed to
    /// finish. Startup continues while idle, while `folderPath` is next in the pending queue,
    /// or while `folderPath` is the active handoff job awaiting this startup; unrelated jobs
    /// and invalid lifecycle states still cancel startup.
    public static func canContinueStartup(
        for folderPath: String,
        transcribeWhileRecording: Bool,
        closing: Bool,
        paused: Bool,
        trashing: Bool,
        stopping: Bool,
        activeJobPath: String?,
        nextPendingJobPath: String?
    ) -> Bool {
        guard transcribeWhileRecording, !closing, !paused, !trashing, !stopping else {
            return false
        }
        if activeJobPath == nil && nextPendingJobPath == nil {
            return true
        }
        if activeJobPath == folderPath {
            return true
        }
        if activeJobPath == nil && nextPendingJobPath == folderPath {
            return true
        }
        return false
    }

    /// Decides whether the warm follower should monitor a recording, stay alive for an
    /// imminent handoff (including while the followed meeting transitions through `.saving`),
    /// or be preempted.
    public func followerDisposition(
        transcribeWhileRecording: Bool,
        speechReady: Bool,
        hasActiveOrPendingJob: Bool,
        recordingFolder: URL?,
        savingFolderPaths: Set<String>
    ) -> WarmFollowerDisposition {
        guard transcribeWhileRecording, speechReady else {
            return hasActiveOrStartingWorker ? .preempt : .none
        }
        if !hasActiveOrPendingJob, let recordingFolder {
            return .monitorRecording(recordingFolder)
        }
        if hasActiveOrPendingJob {
            return hasActiveOrStartingWorker ? .preserveForHandoff : .none
        }
        if let followedPath = followedFolder?.path, savingFolderPaths.contains(followedPath) {
            return .preserveForHandoff
        }
        return hasActiveOrStartingWorker ? .preempt : .none
    }

    public init() {}

    /// Immediately invalidates the current follower/startup and schedules its teardown
    /// onto the shared teardown barrier without blocking the caller.
    public func preempt() {
        followGeneration &+= 1
        let startTask = followStartTask
        followStartTask = nil
        startTask?.cancel()
        following = nil
        let lease = activeLease
        activeLease = nil
        _ = enqueueTeardown(startTask: startTask, lease: lease, graceful: false)
    }

    /// Awaits every teardown currently queued on the barrier (including any chained
    /// preemptions or handed-off shutdowns added while awaiting).
    public func waitForTeardown() async {
        while let current = teardownTask {
            await current.value
        }
    }

    /// Preempts any active or starting follower and awaits full teardown completion.
    public func terminateAndWait() async {
        preempt()
        await waitForTeardown()
    }

    /// Ensures a single warm worker is following `folder`, awaiting any prior teardown
    /// before invoking `start` to spawn a replacement worker.
    public func ensureFollowing(
        folder: URL,
        canContinue: @escaping @MainActor () -> Bool,
        start: @escaping @MainActor (_ generation: UInt64) async -> Lease?
    ) {
        let path = folder.path
        guard canContinue() else { return }
        if activeLease?.followingFolder.path == path, activeLease?.worker.isAlive == true {
            following = folder
            return
        }
        if following?.path == path, followStartTask != nil { return }

        followGeneration &+= 1
        let generation = followGeneration
        let previousStart = followStartTask
        followStartTask = nil
        previousStart?.cancel()
        let previousLease = activeLease
        activeLease = nil
        // Capture only the prior teardown task (not future tasks that will await this
        // `followStartTask`) so the dependency graph stays strictly acyclic.
        let priorTeardown = enqueueTeardown(startTask: previousStart, lease: previousLease, graceful: false)
        following = folder

        followStartTask = Task { @MainActor [weak self] in
            await priorTeardown?.value
            guard let self, !Task.isCancelled, self.followGeneration == generation, canContinue() else {
                if let self, self.followGeneration == generation {
                    self.following = nil
                    self.followStartTask = nil
                }
                return
            }
            let releaseExclusion = await self.onAcquireExclusion?()
            guard !Task.isCancelled, self.followGeneration == generation, canContinue() else {
                await releaseExclusion?()
                if self.followGeneration == generation {
                    self.following = nil
                    self.followStartTask = nil
                }
                return
            }
            guard let lease = await start(generation) else {
                await releaseExclusion?()
                if self.followGeneration == generation {
                    self.following = nil
                    self.followStartTask = nil
                }
                return
            }
            guard !Task.isCancelled, self.followGeneration == generation, canContinue() else {
                await Self.tearDownOffMain(OffMainBox(consume lease), graceful: false)
                await releaseExclusion?()
                if self.followGeneration == generation {
                    self.following = nil
                    self.followStartTask = nil
                }
                return
            }
            self.activeLease = lease.withExclusionRelease(releaseExclusion)
            self.followStartTask = nil
        }
    }

    /// Claims the active warm worker for warm handoff if it is alive and already
    /// following `folder` with `desiredEngine`.
    public func claimForHandoff(folder: URL, desiredEngine: String) -> Lease? {
        guard let lease = activeLease,
              lease.followingFolder.path == folder.path,
              lease.engine == desiredEngine,
              lease.worker.isAlive else {
            return nil
        }
        followGeneration &+= 1
        activeLease = nil
        following = nil
        return lease
    }

    /// Claims the warm worker for `folder` and `desiredEngine`, awaiting an in-flight
    /// startup for that exact folder so a worker still starting across `.saving` -> `.saved`
    /// completes and hands off instead of being torn down and respawned cold.
    public func awaitAndClaimForHandoff(folder: URL, desiredEngine: String) async -> Lease? {
        if let lease = claimForHandoff(folder: folder, desiredEngine: desiredEngine) {
            return lease
        }
        if let startTask = followStartTask, following?.path == folder.path {
            await startTask.value
            guard !Task.isCancelled else { return nil }
            return claimForHandoff(folder: folder, desiredEngine: desiredEngine)
        }
        return nil
    }

    /// Releases a previously handed-off warm worker onto the shared teardown barrier
    /// so subsequent spawns and lifecycle barriers wait for its shutdown to complete.
    public func releaseHandedOff(_ lease: Lease, graceful: Bool = true) {
        _ = enqueueTeardown(startTask: nil, lease: lease, graceful: graceful)
    }

    @discardableResult
    private func enqueueTeardown(
        startTask: Task<Void, Never>?,
        lease: consuming Lease?,
        graceful: Bool
    ) -> Task<Void, Never>? {
        guard startTask != nil || lease != nil else { return teardownTask }
        let previous = teardownTask
        teardownGeneration &+= 1
        let generation = teardownGeneration
        let leaseBox = lease.map { OffMainBox($0) }
        let task = Task { @MainActor [weak self] in
            await previous?.value
            await startTask?.value
            if let leaseBox {
                let releaseExclusion = leaseBox.value?.exclusionRelease
                await Self.tearDownOffMain(leaseBox, graceful: graceful)
                await releaseExclusion?()
            }
            if let self, self.teardownGeneration == generation {
                self.teardownTask = nil
            }
        }
        teardownTask = task
        return task
    }

    private static func tearDownOffMain(_ leaseBox: OffMainBox<Lease>, graceful: Bool) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Thread.detachNewThread {
                if let lease = leaseBox.value {
                    if graceful {
                        lease.worker.shutdown()
                    } else {
                        lease.worker.terminateImmediately()
                    }
                }
                leaseBox.value = nil
                continuation.resume()
            }
        }
    }
}
