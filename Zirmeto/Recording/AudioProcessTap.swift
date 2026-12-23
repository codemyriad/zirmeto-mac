// SPDX-License-Identifier: GPL-3.0-or-later
import AVFoundation
import CoreAudio
import ZirmetoRecording

struct AudioProcess: Identifiable, Hashable {
    let id: AudioObjectID
    let name: String
}

/// The Core Audio call behind each catalog operation, for raw refusal text (D58).
private let audioCalls = ["audio.operation.list":"AudioObjectGetPropertyDataSize","audio.operation.read":"AudioObjectGetPropertyData",
    "audio.operation.tap":"AudioHardwareCreateProcessTap","audio.operation.format":"AudioObjectGetPropertyData",
    "audio.operation.monitor":"AudioObjectAddPropertyListenerBlock","audio.operation.device":"AudioHardwareCreateAggregateDevice",
    "audio.operation.callback":"AudioDeviceCreateIOProcIDWithBlock","audio.operation.start":"AudioDeviceStart"]

/// `operation` is a catalog id (audio.operation.*), or fixed self-test text.
func audioCheck(_ status: OSStatus, _ operation: String) throws {
    guard status == noErr else {
        throw NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [
            NSLocalizedDescriptionKey: UXText.mac("audio.failed",["operation":operation.hasPrefix("audio.operation.") ? UXText.mac(operation) : operation,"status":status.formatted(.number.grouping(.never))]),
            // D58: the raw OS text a refusal records, never catalog copy.
            CaptureOpenRefusal.rawTextKey: (audioCalls[operation] ?? "CoreAudio") + ": " + String(status)
        ])
    }
}

/// Owns the tap, private aggregate and IO callback as one lifetime. Never mutes playback.
final class AudioProcessTap {
    private var tap: AudioObjectID = 0
    private var device: AudioObjectID = 0
    private var callback: AudioDeviceIOProcID?
    private var formatListener: AudioObjectPropertyListenerBlock?
    private let queue = DispatchQueue(label: "io.codemyriad.zirmeto.audio-tap", qos: .userInitiated)

    static func processes() throws -> [AudioProcess] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        try audioCheck(AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size), "audio.operation.list")
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        try audioCheck(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids), "audio.operation.read")
        return ids.compactMap { id in
            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            var pidAddress = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyPID, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            guard AudioObjectGetPropertyData(id, &pidAddress, 0, nil, &pidSize, &pid) == noErr,
                  pid != ProcessInfo.processInfo.processIdentifier else { return nil }
            var bundle: Unmanaged<CFString>?
            var bundleSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            var bundleAddress = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyBundleID, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            _ = AudioObjectGetPropertyData(id, &bundleAddress, 0, nil, &bundleSize, &bundle)
            return AudioProcess(id: id, name: "\(bundle?.takeRetainedValue() as String? ?? "Audio process") (PID \(pid))")
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func start(processes: [AudioObjectID]?, onFormatChange: @escaping () -> Void,
               receive: @escaping (AVAudioPCMBuffer, UInt64) -> Void) throws -> AVAudioFormat {
        let knowledge = SystemAudioCaptureKnowledge.shared
        let attempt = processes == nil ? knowledge.beginAttempt() : nil
        do {
            let description: CATapDescription
            if let processes {
                description = CATapDescription(stereoMixdownOfProcesses: processes)
            } else {
                var ownPID = ProcessInfo.processInfo.processIdentifier
                var ownObject: AudioObjectID = 0
                var size = UInt32(MemoryLayout<AudioObjectID>.size)
                var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                                        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
                _ = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                               UInt32(MemoryLayout<pid_t>.size), &ownPID, &size, &ownObject)
                description = CATapDescription(stereoGlobalTapButExcludeProcesses: ownObject == 0 ? [] : [ownObject])
            }
            description.name = "Zirmeto Recording"
            description.isPrivate = true
            description.muteBehavior = .unmuted
            try audioCheck(AudioHardwareCreateProcessTap(description, &tap), "audio.operation.tap")
            var asbd = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                                    mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            try audioCheck(AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &asbd), "audio.operation.format")
            guard let format = AVAudioFormat(streamDescription: &asbd), format.commonFormat == .pcmFormatFloat32,
                  (1...2).contains(format.channelCount) else {
                throw NSError(domain: "Zirmeto", code: 1, userInfo: [NSLocalizedDescriptionKey: UXText.mac("audio.unsupported")])
            }
            let original = asbd
            let tappedObject = tap
            let listener: AudioObjectPropertyListenerBlock = { _, _ in
                var current = AudioStreamBasicDescription()
                var bytes = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
                var property = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                                          mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
                let status = AudioObjectGetPropertyData(tappedObject, &property, 0, nil, &bytes, &current)
                // Aggregate-device setup can announce the same format again. Only stop
                // when the callback's interpretation of the actual samples would change.
                if status != noErr || current.mSampleRate != original.mSampleRate
                    || current.mFormatID != original.mFormatID || current.mFormatFlags != original.mFormatFlags
                    || current.mChannelsPerFrame != original.mChannelsPerFrame
                    || current.mBytesPerFrame != original.mBytesPerFrame || current.mBitsPerChannel != original.mBitsPerChannel {
                    onFormatChange()
                }
            }
            try audioCheck(AudioObjectAddPropertyListenerBlock(tap, &address, queue, listener), "audio.operation.monitor")
            formatListener = listener
            let aggregate: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Zirmeto Recording",
                kAudioAggregateDeviceUIDKey: UUID().uuidString,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString,
                                                  kAudioSubTapDriftCompensationKey: true]]
            ]
            try audioCheck(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &device), "audio.operation.device")
            var observedNonzero = false // accessed only by the serial tap callback
            try audioCheck(AudioDeviceCreateIOProcIDWithBlock(&callback, device, queue) { _, input, time, _, _ in
                guard input.pointee.mNumberBuffers > 0, asbd.mBytesPerFrame > 0 else { return }
                let frames = input.pointee.mBuffers.mDataByteSize / asbd.mBytesPerFrame
                guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input) else { return }
                if !observedNonzero, let attempt { observedNonzero = knowledge.receive(buffer,attempt:attempt) }
                let stamp = time.pointee
                receive(buffer, stamp.mFlags.contains(.hostTimeValid) ? stamp.mHostTime : 0)
            }, "audio.operation.callback")
            try audioCheck(AudioDeviceStart(device, callback), "audio.operation.start")
            return format
        } catch {
            stop()
            if attempt != nil { knowledge.failedStart() }
            throw error
        }
    }

    func stop() {
        if let formatListener {
            var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                                    mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(tap, &address, queue, formatListener)
            self.formatListener = nil
        }
        if let callback {
            AudioDeviceStop(device, callback)
            AudioDeviceDestroyIOProcID(device, callback)
            self.callback = nil
        }
        queue.sync {} // all callback-owned buffers have been copied before returning
        if device != 0 { AudioHardwareDestroyAggregateDevice(device); device = 0 }
        if tap != 0 { AudioHardwareDestroyProcessTap(tap); tap = 0 }
    }

    deinit { stop() }
}
