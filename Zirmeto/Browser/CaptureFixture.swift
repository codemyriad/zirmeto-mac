// SPDX-License-Identifier: GPL-3.0-or-later
#if DEBUG
import Foundation
import AVFoundation
import ZirmetoRecording
import ZirmetoBrowserControl

/// Debug self-test clock: advancing a lease never waits for wall-clock time.
final class CaptureFixtureAdmissionClock: @unchecked Sendable {
    static let shared = CaptureFixtureAdmissionClock()
    private let lock = NSLock()
    private var offset: TimeInterval = 0
    func now() -> TimeInterval { lock.withLock { ProcessInfo.processInfo.systemUptime + offset } }
    func advance(by value: TimeInterval) { lock.withLock { offset += value } }
    func reset() { lock.withLock { offset = 0 } }
}
@MainActor enum CaptureFixture {
    nonisolated static var enabled: Bool {
        RecordingFixture.enabled && RecordingFixture.root != nil && (CommandLine.arguments.contains("--browser-capture-self-test") || CommandLine.arguments.contains("--browser-return-self-test")
            || CommandLine.arguments.contains(LiveFolderSelfTest.argument))
    }
    static var beforeBrowserLoss: (@MainActor () async -> Void)?
    static var createdFinished: ((UUID,Bool,Bool) -> Void)?
    static var stopRequests = 0
    static var systemAuthorizationCompletions = 0
    static var microphoneAllowed = true
    static var microphoneAuthorizationFixture: (() async -> Void)?
    static var microphoneStartsAllowed = true
    static var silentMicrophone = false
    static var microphoneDC: Float = 0
    static var systemAllowed = true
    static var holdSystemPermission = false
    static var systemPermission: CheckedContinuation<Void,Error>?
    static var systemBuffersAllowed = true
    static var microphoneStarts = 0
    static var systemStarts = 0
}
/// A repeating main-run-loop timer can coalesce ticks. Generate the complete
/// 20 ms blocks due on the input clock, including the tail when the driver
/// stops. One bounded buffer per delivery keeps a stalled UI from replaying
/// an unbounded number of callbacks synchronously.
struct CaptureFixtureFrameClock {
    static let rate = 8_000
    static let block = 160
    static let bufferLimit = 2 * rate
    private var origin: TimeInterval?
    private var sent = 0
    private var stopped = false

    mutating func take(at now: TimeInterval, stopping: Bool = false) -> (origin: TimeInterval, frames: Range<Int>)? {
        guard !stopped else { return nil }
        stopped = stopping
        // A held first buffer has no origin. Stopping must never admit it.
        guard !stopping || origin != nil else { return nil }
        let start = origin ?? now
        origin = start
        let complete = Int(max(0,now-start) * Double(Self.rate)) / Self.block
        // Preserve the immediate first block used for input admission.
        let end = min(sent + Self.bufferLimit,max(1,complete) * Self.block)
        guard end > sent else { return nil }
        let frames = sent..<end
        sent = end
        return (start,frames)
    }
}
/// Only the exact private app self-test can construct this driver. Release has
/// neither its entry point nor the factory branch. It never opens a device.
@MainActor final class CaptureFixtureInput: CaptureInput {
    let side: CaptureSide
    private var timer: Timer?
    private var sink: RecordingSink?
    private var clock = CaptureFixtureFrameClock()
    init(_ side: CaptureSide) { self.side = side }
    func authorize() async throws {
        defer { if side == .others { CaptureFixture.systemAuthorizationCompletions += 1 } }
        if side == .me, let authorize = CaptureFixture.microphoneAuthorizationFixture { await authorize() }
        if side == .me && !CaptureFixture.microphoneAllowed { throw CocoaError(.fileReadNoPermission) }
        // D58.1: an OS denial of system audio arrives at authorization, as permissionDenied.
        if side == .others && !CaptureFixture.systemAllowed { throw CaptureOpenRefusal.denied }
        if side == .others && CaptureFixture.holdSystemPermission {
            try await withCheckedThrowingContinuation { CaptureFixture.systemPermission = $0 }
        }
    }
    func start(sink: RecordingSink, failure: @escaping @Sendable (String) -> Void) throws {
        if side == .me && !CaptureFixture.microphoneStartsAllowed { throw CocoaError(.fileReadUnknown) }
        self.sink = sink
        clock = CaptureFixtureFrameClock()
        if side == .me { CaptureFixture.microphoneStarts += 1 } else { CaptureFixture.systemStarts += 1 }
        emit()
        let interval = Double(CaptureFixtureFrameClock.block) / Double(CaptureFixtureFrameClock.rate)
        timer = Timer.scheduledTimer(withTimeInterval:interval,repeats:true) { [weak self] _ in MainActor.assumeIsolated { self?.emit() } }
    }
    private func emit(stopping: Bool = false) {
        guard let sink, side != .others || CaptureFixture.systemBuffersAllowed,
              let batch = clock.take(at:ProcessInfo.processInfo.systemUptime,stopping:stopping) else { return }
        let rate = Double(CaptureFixtureFrameClock.rate)
        let format = AVAudioFormat(standardFormatWithSampleRate:rate,channels:1)!
        let length = AVAudioFrameCount(batch.frames.count)
        let buffer = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:length)!
        buffer.frameLength = length
        let microphoneHz = ProcessInfo.processInfo.environment["ZIRMETO_CONTROL_PIPE_ROOT"]?.contains("/live-folder-") == true ? 660.0 : 440.0
        for (index,frame) in batch.frames.enumerated() {
            let phase = Double(frame)/rate * 2 * Double.pi
            buffer.floatChannelData![0][index] = side == .me
                ? (CaptureFixture.silentMicrophone ? 0 : Float(sin(microphoneHz*phase))*0.12) + CaptureFixture.microphoneDC
                : Float(sin(880*phase))*0.33
        }
        // Input stamps follow the generated source frames, not timer delivery.
        let hostTime = AVAudioTime.hostTime(forSeconds:batch.origin) + AVAudioTime.hostTime(forSeconds:Double(batch.frames.lowerBound)/rate)
        sink.receive(buffer,hostTime:hostTime,id:side == .me ? "microphone" : "output",label:side == .me ? "Generated mic" : "Generated system",kind:side == .me ? "microphone" : "system")
    }
    func stop() {
        timer?.invalidate(); timer = nil
        emit(stopping:true)
        sink = nil
    }
}
#endif
