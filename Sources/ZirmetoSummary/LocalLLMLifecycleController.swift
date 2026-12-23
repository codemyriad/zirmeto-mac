// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public enum LocalLLMMemoryPressure: Int, Comparable, Sendable {
    case normal = 0
    case warning = 1
    case critical = 2

    public static func < (lhs: LocalLLMMemoryPressure, rhs: LocalLLMMemoryPressure) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public enum LocalLLMPauseReason: Equatable, Sendable {
    case memoryPressure(LocalLLMMemoryPressure)
    case thermalState(ProcessInfo.ThermalState)
    case activeRecording
}

/// Coordinates local LLM thermal, memory-pressure, and recording-exclusivity discipline
/// per `contract/LOCAL-LLM-TIERS.md` §5:
/// - Yields/cancels active generation and pauses queued work on memory-pressure warning
///   or serious/critical thermal transitions.
/// - Releases model & KV-cache memory via `onReleaseMemory`.
/// - Resumes only after both memory and thermal conditions return to safe levels.
public actor LocalLLMLifecycleController {
    private var memoryPressure: LocalLLMMemoryPressure = .normal
    private var thermalState: ProcessInfo.ThermalState = .nominal
    private var activeRecording: Bool = false
    private var activeTask: Task<Void, Never>?
    private var releaseHandler: (@Sendable () async -> Void)?

    public init(onReleaseMemory: (@Sendable () async -> Void)? = nil) {
        self.releaseHandler = onReleaseMemory
    }

    public var pauseReasons: [LocalLLMPauseReason] {
        var reasons: [LocalLLMPauseReason] = []
        if memoryPressure >= .warning {
            reasons.append(.memoryPressure(memoryPressure))
        }
        if thermalState == .serious || thermalState == .critical {
            reasons.append(.thermalState(thermalState))
        }
        if activeRecording {
            reasons.append(.activeRecording)
        }
        return reasons
    }

    public var canRunInference: Bool {
        pauseReasons.isEmpty
    }

    public func registerActiveTask(_ task: Task<Void, Never>?) {
        activeTask = task
    }

    public func updateMemoryPressure(_ pressure: LocalLLMMemoryPressure) async {
        memoryPressure = pressure
        if !canRunInference {
            await yieldAndRelease()
        }
    }

    public func updateThermalState(_ state: ProcessInfo.ThermalState) async {
        thermalState = state
        if !canRunInference {
            await yieldAndRelease()
        }
    }

    public func setActiveRecording(_ isRecording: Bool) async {
        activeRecording = isRecording
        if isRecording {
            await yieldAndRelease()
        }
    }

    private func yieldAndRelease() async {
        activeTask?.cancel()
        activeTask = nil
        if let releaseHandler {
            await releaseHandler()
        }
    }
}
