// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin

/// Thermal severity mapped from `ProcessInfo.ThermalState` so the resource gate
/// stays pure, `Comparable`, and deterministically unit-testable offline.
public enum LiveThermalLevel: Int, Comparable, Equatable, Sendable {
    case nominal = 0
    case fair = 1
    case serious = 2
    case critical = 3

    public init(_ state: ProcessInfo.ThermalState) {
        switch state {
        case .nominal: self = .nominal
        case .fair: self = .fair
        case .serious: self = .serious
        case .critical: self = .critical
        @unknown default: self = .serious
        }
    }

    public static func < (lhs: LiveThermalLevel, rhs: LiveThermalLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// One point-in-time snapshot of Mac resource headroom for live transcription.
public struct SystemResourceSample: Equatable, Sendable {
    public let thermal: LiveThermalLevel
    public let processorCount: Int
    /// Estimated free CPUs excluding the recognition child's own CPU usage.
    /// `nil` on the initial baseline probe before a CPU tick delta exists.
    public let freeCPUs: Double?
    public let availableMemoryBytes: UInt64

    public init(
        thermal: LiveThermalLevel,
        processorCount: Int,
        freeCPUs: Double?,
        availableMemoryBytes: UInt64
    ) {
        self.thermal = thermal
        self.processorCount = processorCount
        self.freeCPUs = freeCPUs
        self.availableMemoryBytes = availableMemoryBytes
    }
}

/// Canonical live-work shedding ladder (D118 / D-1367, HARMONY §3.1).
///
/// Recording durability always wins. Under CPU, memory, or thermal pressure,
/// live work sheds strictly in order:
/// 1. `noVoiceMatch`: shed live CAM++ voiceprint matching (keep provisional Speaker N).
/// 2. `asrOnly`: shed live Sortformer diarization (keep live ASR + Tier 1 track labels).
/// 3. `paused`: shed live ASR (freeze "Transcript so far"; never degrade capture).
public enum LiveSheddingLevel: Int, Comparable, Codable, Equatable, Sendable {
    case full = 0
    case noVoiceMatch = 1
    case asrOnly = 2
    case paused = 3

    public var allowsASR: Bool { self != .paused }
    public var allowsDiarization: Bool { self == .full || self == .noVoiceMatch }
    public var allowsVoiceMatching: Bool { self == .full }

    public static func < (lhs: LiveSheddingLevel, rhs: LiveSheddingLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Pure, deterministic resource guard for recording-time live transcription (D-1335, D-1369).
///
/// Audio capture durability always wins over live preview:
/// - Never runs on hosts with fewer than `minCPUs` cores (default 4).
/// - Pauses immediately when thermal state is `.serious` or `.critical`, or when
///   available memory drops below `pauseAvailableMemoryBytes` (default 768 MiB).
/// - Pauses after `busySamplesToPause` (default 2) consecutive busy CPU samples
///   (`freeCPUs < pauseFreeCPUs`, default 2.0), excluding the worker child's own CPU.
/// - Starts/resumes only with thermal `.nominal`/`.fair`, `>= 1.5 GiB` available memory,
///   and `>= 3.0` free CPUs (requiring `roomySamplesToResume` consecutive roomy samples
///   after a pause to avoid oscillation).
/// - Sheds Tier 2 live work strictly in canonical order (CAM++ -> Sortformer -> live ASR).
public struct LiveTranscriptionGate: Sendable {
    public struct Config: Equatable, Sendable {
        public var minCPUs: Int
        public var startFreeCPUs: Double
        public var pauseFreeCPUs: Double
        public var startAvailableMemoryBytes: UInt64
        public var pauseAvailableMemoryBytes: UInt64
        public var busySamplesToPause: Int
        public var roomySamplesToResume: Int
        public var diarizationFreeCPUs: Double
        public var diarizationAvailableMemoryBytes: UInt64
        public var voiceMatchFreeCPUs: Double
        public var voiceMatchAvailableMemoryBytes: UInt64

        public init(
            minCPUs: Int = 4,
            startFreeCPUs: Double = 3.0,
            pauseFreeCPUs: Double = 2.0,
            startAvailableMemoryBytes: UInt64 = 1_536 * 1024 * 1024,
            pauseAvailableMemoryBytes: UInt64 = 768 * 1024 * 1024,
            busySamplesToPause: Int = 2,
            roomySamplesToResume: Int = 2,
            diarizationFreeCPUs: Double = 3.5,
            diarizationAvailableMemoryBytes: UInt64 = 2_048 * 1024 * 1024,
            voiceMatchFreeCPUs: Double = 4.0,
            voiceMatchAvailableMemoryBytes: UInt64 = 2_560 * 1024 * 1024
        ) {
            self.minCPUs = minCPUs
            self.startFreeCPUs = startFreeCPUs
            self.pauseFreeCPUs = pauseFreeCPUs
            self.startAvailableMemoryBytes = startAvailableMemoryBytes
            self.pauseAvailableMemoryBytes = pauseAvailableMemoryBytes
            self.busySamplesToPause = max(1, busySamplesToPause)
            self.roomySamplesToResume = max(1, roomySamplesToResume)
            self.diarizationFreeCPUs = diarizationFreeCPUs
            self.diarizationAvailableMemoryBytes = diarizationAvailableMemoryBytes
            self.voiceMatchFreeCPUs = voiceMatchFreeCPUs
            self.voiceMatchAvailableMemoryBytes = voiceMatchAvailableMemoryBytes
        }
    }

    public enum Decision: Equatable, Sendable {
        case allow
        case pause
    }

    public let config: Config
    public private(set) var decision: Decision = .pause
    public private(set) var sheddingLevel: LiveSheddingLevel = .paused
    public private(set) var hasEverAllowed = false
    public private(set) var busyStreak = 0
    public private(set) var roomyStreak = 0
    private var tierRecoveryStreak = 0

    public init(config: Config = Config()) {
        self.config = config
    }

    @discardableResult
    public mutating func evaluate(_ sample: SystemResourceSample) -> Decision {
        _ = evaluateLevel(sample)
        return decision
    }

    /// Evaluates `sample` and returns the active `LiveSheddingLevel` following
    /// the D118 canonical shedding ladder (CAM++ -> Sortformer -> live ASR).
    @discardableResult
    public mutating func evaluateLevel(_ sample: SystemResourceSample) -> LiveSheddingLevel {
        // Hard guards: small host, thermal throttling, or low memory shed all live work immediately.
        if sample.processorCount < config.minCPUs
            || sample.thermal >= .serious
            || sample.availableMemoryBytes < config.pauseAvailableMemoryBytes
        {
            decision = .pause
            sheddingLevel = .paused
            busyStreak = 0
            roomyStreak = 0
            tierRecoveryStreak = 0
            return sheddingLevel
        }

        let wasPaused = (decision == .pause)
        switch decision {
        case .pause:
            if sample.availableMemoryBytes >= config.startAvailableMemoryBytes,
               let free = sample.freeCPUs,
               free.isFinite,
               free >= config.startFreeCPUs
            {
                busyStreak = 0
                roomyStreak += 1
                let needed = hasEverAllowed ? config.roomySamplesToResume : 1
                if roomyStreak >= needed {
                    decision = .allow
                    hasEverAllowed = true
                    roomyStreak = 0
                }
            } else {
                roomyStreak = 0
            }

        case .allow:
            if let free = sample.freeCPUs, free.isFinite, free < config.pauseFreeCPUs {
                // Non-emergency CPU pressure walks the complete canonical shedding ladder
                // (full -> noVoiceMatch -> asrOnly -> paused): only count busy samples
                // toward pausing live ASR once Tier 2 work has already shed to `.asrOnly`.
                if sheddingLevel == .asrOnly {
                    busyStreak += 1
                    roomyStreak = 0
                    if busyStreak >= config.busySamplesToPause {
                        decision = .pause
                        busyStreak = 0
                    }
                } else {
                    busyStreak = 0
                    roomyStreak = 0
                }
            } else {
                busyStreak = 0
            }
        }

        guard decision == .allow else {
            sheddingLevel = .paused
            tierRecoveryStreak = 0
            return sheddingLevel
        }

        let supported = supportedTierLevel(for: sample)
        if wasPaused {
            sheddingLevel = supported
            tierRecoveryStreak = 0
        } else if supported > sheddingLevel {
            // Shed strictly one rung at a time under non-hard pressure:
            // full (CAM++ + Sortformer + ASR) -> noVoiceMatch -> asrOnly.
            tierRecoveryStreak = 0
            if let next = LiveSheddingLevel(rawValue: sheddingLevel.rawValue + 1), next < .paused {
                sheddingLevel = next
            }
        } else if supported < sheddingLevel {
            tierRecoveryStreak += 1
            if tierRecoveryStreak >= config.roomySamplesToResume {
                if let prev = LiveSheddingLevel(rawValue: sheddingLevel.rawValue - 1) {
                    sheddingLevel = prev
                }
                tierRecoveryStreak = 0
            }
        } else {
            tierRecoveryStreak = 0
        }

        return sheddingLevel
    }

    private func supportedTierLevel(for sample: SystemResourceSample) -> LiveSheddingLevel {
        guard let free = sample.freeCPUs, free.isFinite else {
            return .asrOnly
        }
        if sample.thermal == .nominal
            && free >= config.voiceMatchFreeCPUs
            && sample.availableMemoryBytes >= config.voiceMatchAvailableMemoryBytes
        {
            return .full
        }
        if sample.thermal <= .fair
            && free >= config.diarizationFreeCPUs
            && sample.availableMemoryBytes >= config.diarizationAvailableMemoryBytes
        {
            return .noVoiceMatch
        }
        return .asrOnly
    }

    /// Computes free CPUs on the host while subtracting the recognition child's own CPU usage
    /// so the follower never pauses itself.
    public static func computeFreeCPUs(
        processorCount: Int,
        hostBusyFraction: Double,
        childCPUs: Double
    ) -> Double {
        guard processorCount > 0, hostBusyFraction.isFinite else { return 0 }
        let clampedBusy = min(1.0, max(0.0, hostBusyFraction))
        let safeChild = childCPUs.isFinite ? max(0.0, childCPUs) : 0.0
        let totalBusyCPUs = clampedBusy * Double(processorCount)
        let otherBusyCPUs = max(0.0, totalBusyCPUs - safeChild)
        return max(0.0, min(Double(processorCount), Double(processorCount) - otherBusyCPUs))
    }
}

/// macOS system resource probe intended to be called strictly off the main actor.
public final class LiveSystemResourceProbe: @unchecked Sendable {
    private struct CPUTicks {
        let active: UInt64
        let total: UInt64
    }

    private struct ChildUsage {
        let pid: Int32
        let cpuNanoseconds: UInt64
    }

    private let lock = NSLock()
    private var previousTicks: CPUTicks?
    private var previousChild: ChildUsage?
    private var previousUptimeNs: UInt64?

    public init() {}

    /// Takes a fresh macOS thermal, CPU-headroom, and memory snapshot.
    /// Pass `childPID` of the active warm recognition worker so its own CPU usage is excluded.
    public func sample(childPID: Int32?) -> SystemResourceSample {
        let thermal = LiveThermalLevel(ProcessInfo.processInfo.thermalState)
        let processorCount = max(1, ProcessInfo.processInfo.activeProcessorCount)
        let availableMemory = Self.readAvailableMemoryBytes()
        let currentTicks = Self.readHostCPUTicks()
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let currentChild = childPID.flatMap { pid -> ChildUsage? in
            guard pid > 0, let ns = Self.readChildCPUNanoseconds(pid: pid) else { return nil }
            return ChildUsage(pid: pid, cpuNanoseconds: ns)
        }

        lock.lock()
        let prevTicks = previousTicks
        let prevChild = previousChild
        let prevUptime = previousUptimeNs
        previousTicks = currentTicks
        previousChild = currentChild
        previousUptimeNs = nowNs
        lock.unlock()

        var freeCPUs: Double?
        if let prev = prevTicks, let curr = currentTicks, curr.total > prev.total {
            let deltaTotal = curr.total - prev.total
            let deltaActive = curr.active >= prev.active ? (curr.active - prev.active) : 0
            let hostBusyFraction = Double(deltaActive) / Double(deltaTotal)

            var childCPUs = 0.0
            if let prevC = prevChild,
               let currC = currentChild,
               prevC.pid == currC.pid,
               currC.cpuNanoseconds >= prevC.cpuNanoseconds,
               let prevTime = prevUptime,
               nowNs > prevTime
            {
                let deltaChildNs = Double(currC.cpuNanoseconds - prevC.cpuNanoseconds)
                let deltaWallNs = Double(nowNs - prevTime)
                childCPUs = deltaChildNs / deltaWallNs
            }

            freeCPUs = LiveTranscriptionGate.computeFreeCPUs(
                processorCount: processorCount,
                hostBusyFraction: hostBusyFraction,
                childCPUs: childCPUs
            )
        }

        return SystemResourceSample(
            thermal: thermal,
            processorCount: processorCount,
            freeCPUs: freeCPUs,
            availableMemoryBytes: availableMemory
        )
    }

    private static func readHostCPUTicks() -> CPUTicks? {
        var cpuCount: natural_t = 0
        var cpuInfo: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        let result = host_processor_info(
            mach_host_self(),
            PROCESSOR_CPU_LOAD_INFO,
            &cpuCount,
            &cpuInfo,
            &infoCount
        )
        guard result == KERN_SUCCESS, let info = cpuInfo else { return nil }
        defer {
            let byteCount = vm_size_t(infoCount) * vm_size_t(MemoryLayout<integer_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), byteCount)
        }

        var active: UInt64 = 0
        var total: UInt64 = 0
        let stride = Int(CPU_STATE_MAX)
        for cpu in 0..<Int(cpuCount) {
            let base = cpu * stride
            let user = UInt64(max(0, info[base + Int(CPU_STATE_USER)]))
            let system = UInt64(max(0, info[base + Int(CPU_STATE_SYSTEM)]))
            let nice = UInt64(max(0, info[base + Int(CPU_STATE_NICE)]))
            let idle = UInt64(max(0, info[base + Int(CPU_STATE_IDLE)]))
            active &+= user &+ system &+ nice
            total &+= user &+ system &+ nice &+ idle
        }
        return CPUTicks(active: active, total: total)
    }

    private static func readAvailableMemoryBytes() -> UInt64 {
        var stat = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stat) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        var rawPageSize: vm_size_t = 0
        guard host_page_size(mach_host_self(), &rawPageSize) == KERN_SUCCESS else { return 0 }
        let pageSize = UInt64(rawPageSize)
        return (UInt64(stat.free_count) &+ UInt64(stat.inactive_count)) &* pageSize
    }

    private static func readChildCPUNanoseconds(pid: Int32) -> UInt64? {
        var usage = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &usage) { ptr -> Int32 in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { buffer in
                proc_pid_rusage(pid, RUSAGE_INFO_V4, buffer)
            }
        }
        guard rc == 0 else { return nil }
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        guard timebase.denom > 0 else { return nil }
        let ticks = usage.ri_user_time &+ usage.ri_system_time
        return (ticks / UInt64(timebase.denom)) &* UInt64(timebase.numer)
    }
}

/// Serializes live-follower resource-guard control commands (`followPause` / `followResume`)
/// and binds asynchronous thermal/probe callbacks to a monotonic monitor generation so
/// already-queued callbacks are invalidated before warm handoff drains the control chain.
@MainActor
public final class FollowerControlCoordinator {
    public private(set) var monitorGeneration: UInt64 = 0
    public private(set) var monitoredFolderPath: String?
    public private(set) var isPausedByGuard = false
    private var controlTask: Task<Void, Never>?
    private var controlGeneration: UInt64 = 0

    public var hasPendingControl: Bool { controlTask != nil }

    public init() {}

    /// Starts a new resource-monitor epoch for `folderPath`, invalidating any queued callbacks
    /// from earlier epochs.
    @discardableResult
    public func beginMonitor(folderPath: String) -> UInt64 {
        monitorGeneration &+= 1
        monitoredFolderPath = folderPath
        isPausedByGuard = false
        return monitorGeneration
    }

    /// Invalidates the active resource-monitor epoch so already-queued thermal or probe callbacks
    /// become no-ops.
    public func stopMonitor() {
        monitorGeneration &+= 1
        monitoredFolderPath = nil
    }

    public func isCurrentMonitor(generation: UInt64, folderPath: String) -> Bool {
        monitorGeneration == generation && monitoredFolderPath == folderPath
    }

    public func resetPausedByGuard() {
        isPausedByGuard = false
    }

    /// Enqueues a serialized control command only if `(generation, folderPath)` is still the active
    /// monitor epoch. Returns `false` if the callback was invalidated by `stopMonitor()` or a newer
    /// monitor epoch.
    @discardableResult
    public func enqueueControl(
        generation: UInt64,
        folderPath: String,
        pausedByGuard: Bool,
        operation: @escaping @MainActor () async -> Void
    ) -> Bool {
        guard isCurrentMonitor(generation: generation, folderPath: folderPath) else {
            return false
        }
        isPausedByGuard = pausedByGuard
        enqueueSerialized(operation)
        return true
    }

    /// Appends `operation` to the serialized control chain. Internal seam for testing that
    /// `stopMonitorAndDrain()` keeps draining until the chain is completely stable.
    func enqueueSerialized(_ operation: @escaping @MainActor () async -> Void) {
        controlGeneration &+= 1
        let gen = controlGeneration
        let previous = controlTask
        controlTask = Task { @MainActor [weak self] in
            await previous?.value
            defer {
                if let self, self.controlGeneration == gen {
                    self.controlTask = nil
                }
            }
            guard !Task.isCancelled else { return }
            await operation()
        }
    }

    /// Invalidates queued monitor callbacks, awaits the serialized control chain until no pending
    /// control task remains, and resets guard pause state.
    public func stopMonitorAndDrain() async {
        stopMonitor()
        while let current = controlTask {
            await current.value
        }
        isPausedByGuard = false
    }

    /// Invalidates queued monitor callbacks, cancels any in-flight control chain, and resets
    /// guard pause state.
    public func stopMonitorAndCancel() {
        stopMonitor()
        controlGeneration &+= 1
        controlTask?.cancel()
        controlTask = nil
        isPausedByGuard = false
    }
}
