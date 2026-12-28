// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import ZirmetoLibrary

private final class FakePowerBackend: PowerActivityBackend, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var beginReasons: [String] = []
    private(set) var endCount = 0
    var shouldFailNext = false

    var beginCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return beginReasons.count
    }

    var releaseCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return endCount
    }

    func begin(reason: String) -> PowerActivityToken? {
        lock.lock()
        beginReasons.append(reason)
        let fail = shouldFailNext
        shouldFailNext = false
        lock.unlock()
        if fail { return nil }
        return PowerActivityToken { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.endCount += 1
            self.lock.unlock()
        }
    }
}

private final class RecordedPowerStates: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Bool] = []

    func append(_ value: Bool) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }

    var all: [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}

struct PowerActivityGuardTests {
    @Test func refCountedAcquireAndReleaseAcrossOverlappingWorkloads() {
        let backend = FakePowerBackend()
        let powerGuard = PowerActivityGuard(backend: backend)

        #expect(!powerGuard.isHeld)
        #expect(powerGuard.activeCount == 0)

        let recording = powerGuard.acquire(reason: "Zirmeto recording")
        #expect(powerGuard.isHeld)
        #expect(powerGuard.activeCount == 1)
        #expect(backend.beginCount == 1)
        #expect(backend.releaseCount == 0)

        let transcription = powerGuard.acquire(reason: "Zirmeto transcription")
        let summary = powerGuard.acquire(reason: "Zirmeto local summarization")
        let export = powerGuard.acquire(reason: "Zirmeto bulk ZIP export")
        #expect(powerGuard.isHeld)
        #expect(powerGuard.activeCount == 4)
        #expect(backend.beginCount == 1)
        #expect(backend.releaseCount == 0)

        // Recording stops while post-stop workloads remain active.
        recording.release()
        #expect(powerGuard.isHeld)
        #expect(powerGuard.activeCount == 3)
        #expect(backend.releaseCount == 0)

        // Idempotent double release must not decrement activeCount twice.
        recording.release()
        #expect(powerGuard.isHeld)
        #expect(powerGuard.activeCount == 3)
        #expect(backend.releaseCount == 0)

        transcription.release()
        summary.release()
        #expect(powerGuard.isHeld)
        #expect(powerGuard.activeCount == 1)
        #expect(backend.releaseCount == 0)

        export.release()
        #expect(!powerGuard.isHeld)
        #expect(powerGuard.activeCount == 0)
        #expect(backend.beginCount == 1)
        #expect(backend.releaseCount == 1)
    }

    @Test func leaseAutomaticallyReleasesOnDeinit() {
        let backend = FakePowerBackend()
        let powerGuard = PowerActivityGuard(backend: backend)

        do {
            let scopedLease = powerGuard.acquire(reason: "Zirmeto transcription")
            #expect(powerGuard.isHeld)
            #expect(powerGuard.activeCount == 1)
            withExtendedLifetime(scopedLease) {}
        }

        #expect(!powerGuard.isHeld)
        #expect(powerGuard.activeCount == 0)
        #expect(backend.beginCount == 1)
        #expect(backend.releaseCount == 1)
    }

    @Test func observersReceiveOnlyEdgeTransitionsAndDoNotDeadlockOnReentry() {
        let backend = FakePowerBackend()
        let powerGuard = PowerActivityGuard(backend: backend)
        let recorded = RecordedPowerStates()

        let observerID = powerGuard.addObserver { held in
            // Re-entering isHeld/activeCount from inside the observer must not deadlock.
            #expect(powerGuard.isHeld == held)
            recorded.append(held)
        }

        let first = powerGuard.acquire(reason: "first")
        let second = powerGuard.acquire(reason: "second")
        first.release()
        second.release()

        #expect(recorded.all == [true, false])

        powerGuard.removeObserver(observerID)
        let third = powerGuard.acquire(reason: "third")
        third.release()
        #expect(recorded.all == [true, false])
    }

    @Test func backendFailureRecoversOnSubsequentAcquireAndBalances() {
        let backend = FakePowerBackend()
        backend.shouldFailNext = true
        let powerGuard = PowerActivityGuard(backend: backend)

        let first = powerGuard.acquire(reason: "first")
        #expect(!powerGuard.isHeld)
        #expect(powerGuard.activeCount == 1)
        #expect(backend.beginCount == 1)

        let second = powerGuard.acquire(reason: "second")
        #expect(powerGuard.isHeld)
        #expect(powerGuard.activeCount == 2)
        #expect(backend.beginCount == 2)
        #expect(backend.releaseCount == 0)

        first.release()
        #expect(powerGuard.isHeld)
        #expect(backend.releaseCount == 0)

        second.release()
        #expect(!powerGuard.isHeld)
        #expect(powerGuard.activeCount == 0)
        #expect(backend.releaseCount == 1)
    }

    @Test func concurrentAcquireAndReleaseEndsBalanced() async {
        let backend = FakePowerBackend()
        let powerGuard = PowerActivityGuard(backend: backend)

        await withTaskGroup(of: Void.self) { group in
            for i in 0..<64 {
                group.addTask {
                    let lease = powerGuard.acquire(reason: "worker-\(i)")
                    await Task.yield()
                    lease.release()
                }
            }
        }

        #expect(!powerGuard.isHeld)
        #expect(powerGuard.activeCount == 0)
        #expect(backend.beginCount >= 1)
        #expect(backend.beginCount == backend.releaseCount)
    }

    @Test func systemBackendAcquiresAndReleasesCleanly() {
        let powerGuard = PowerActivityGuard(backend: SystemPowerActivityBackend())
        #expect(!powerGuard.isHeld)

        let lease = powerGuard.acquire(reason: "Zirmeto power guard unit test")
        #expect(powerGuard.isHeld)
        #expect(powerGuard.activeCount == 1)

        lease.release()
        #expect(!powerGuard.isHeld)
        #expect(powerGuard.activeCount == 0)
    }
}
