// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import IOKit.pwr_mgt

/// Opaque handle returned by a `PowerActivityBackend` on the `0 -> 1` lease transition.
public final class PowerActivityToken: @unchecked Sendable {
    private let onRelease: @Sendable () -> Void
    private var released = false

    public init(onRelease: @escaping @Sendable () -> Void) {
        self.onRelease = onRelease
    }

    fileprivate func release() {
        guard !released else { return }
        released = true
        onRelease()
    }
}

/// Underlying system assertion backend (injectable for deterministic unit tests).
public protocol PowerActivityBackend: Sendable {
    func begin(reason: String) -> PowerActivityToken?
}

private final class UncheckedActivityBox: @unchecked Sendable {
    let value: any NSObjectProtocol
    init(_ value: any NSObjectProtocol) { self.value = value }
}

/// Default macOS backend acquiring both a `ProcessInfo` activity (preventing App Nap
/// and idle sleep) and an IOKit `kIOPMAssertionTypePreventUserIdleSystemSleep` assertion.
public struct SystemPowerActivityBackend: PowerActivityBackend {
    public init() {}

    public func begin(reason: String) -> PowerActivityToken? {
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.idleSystemSleepDisabled, .userInitiated],
            reason: reason
        )
        var assertionID: IOPMAssertionID = 0
        let status = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &assertionID
        )
        let heldAssertionID: IOPMAssertionID = (status == kIOReturnSuccess) ? assertionID : 0
        let activityBox = UncheckedActivityBox(activity)
        return PowerActivityToken {
            if heldAssertionID != 0 {
                IOPMAssertionRelease(heldAssertionID)
            }
            ProcessInfo.processInfo.endActivity(activityBox.value)
        }
    }
}

/// Reference-counted idle-sleep and App Nap guard for long-running user workloads
/// (recording, post-stop transcription/diarization, local summarization, and bulk ZIP export).
///
/// Acquires the underlying assertions on the `0 -> 1` lease transition and releases
/// them on the `1 -> 0` transition.
public final class PowerActivityGuard: @unchecked Sendable {
    public static let shared = PowerActivityGuard()

    /// Balanced, idempotent lease token. Automatically releases on `deinit` so
    /// completion, error, and cancellation paths cannot leak system assertions.
    public final class Lease: @unchecked Sendable {
        private let lock = NSLock()
        private weak var owner: PowerActivityGuard?
        private let id: UUID
        private var released = false

        fileprivate init(owner: PowerActivityGuard, id: UUID) {
            self.owner = owner
            self.id = id
        }

        public func release() {
            let target: PowerActivityGuard?
            lock.lock()
            if released {
                lock.unlock()
                return
            }
            released = true
            target = owner
            owner = nil
            lock.unlock()
            target?.releaseLease(id: id)
        }

        deinit {
            release()
        }
    }

    private let lock = NSLock()
    private let backend: any PowerActivityBackend
    private var activeLeases: [UUID: String] = [:]
    private var systemToken: PowerActivityToken?
    private var observers: [UUID: @Sendable (Bool) -> Void] = [:]

    public init(backend: any PowerActivityBackend = SystemPowerActivityBackend()) {
        self.backend = backend
    }

    deinit {
        lock.lock()
        let token = systemToken
        systemToken = nil
        activeLeases.removeAll()
        observers.removeAll()
        lock.unlock()
        token?.release()
    }

    /// True while at least one lease is active and the underlying assertion is held.
    public var isHeld: Bool {
        lock.lock()
        defer { lock.unlock() }
        return systemToken != nil
    }

    /// Number of currently active leases.
    public var activeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return activeLeases.count
    }

    /// Acquire a ref-counted lease preventing idle sleep and App Nap until released.
    public func acquire(reason: String) -> Lease {
        let id = UUID()
        let observersToNotify: [@Sendable (Bool) -> Void]
        let heldNow: Bool

        lock.lock()
        let previousHeld = (systemToken != nil)
        activeLeases[id] = reason
        if systemToken == nil {
            systemToken = backend.begin(reason: reason)
        }
        heldNow = (systemToken != nil)
        if heldNow != previousHeld {
            observersToNotify = Array(observers.values)
        } else {
            observersToNotify = []
        }
        lock.unlock()

        for observer in observersToNotify {
            observer(heldNow)
        }
        return Lease(owner: self, id: id)
    }

    @discardableResult
    public func addObserver(_ observer: @escaping @Sendable (Bool) -> Void) -> UUID {
        let id = UUID()
        lock.lock()
        observers[id] = observer
        lock.unlock()
        return id
    }

    public func removeObserver(_ id: UUID) {
        lock.lock()
        observers.removeValue(forKey: id)
        lock.unlock()
    }

    fileprivate func releaseLease(id: UUID) {
        let observersToNotify: [@Sendable (Bool) -> Void]
        let heldNow: Bool

        lock.lock()
        guard activeLeases.removeValue(forKey: id) != nil else {
            lock.unlock()
            return
        }
        let previousHeld = (systemToken != nil)
        if activeLeases.isEmpty {
            systemToken?.release()
            systemToken = nil
        }
        heldNow = (systemToken != nil)
        if heldNow != previousHeld {
            observersToNotify = Array(observers.values)
        } else {
            observersToNotify = []
        }
        lock.unlock()

        for observer in observersToNotify {
            observer(heldNow)
        }
    }
}
