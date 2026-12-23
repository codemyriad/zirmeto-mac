// SPDX-License-Identifier: GPL-3.0-or-later
import AVFoundation
import Testing
import ZirmetoLibrary
@testable import ZirmetoPlayback

/// Offline reads only: no AVPlayer, audio engine, microphone, or output device.
@Suite struct SessionCompositionTests {
    @Test func receivedStereoOpusPreparesAndSeeksWithoutAnAudioDevice() async throws {
        let repo = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = repo.appendingPathComponent("Tests/ZirmetoExportTests/Fixtures/stereo-tone.opus")
        let bytes = try Data(contentsOf:source)
        let timeline = try await SessionComposition.make(tracks:[.init(url:source,startOffsetMs:0)])
        #expect(abs(timeline.durationMs - 1000) < 1)
        let samples = try read(timeline.asset,start:0.25,duration:0.25)
        #expect(!samples.isEmpty && samples.contains { abs($0) > 0.01 })
        #expect(try Data(contentsOf:source) == bytes)
    }
    @Test(arguments: [0, 4000]) func repairsStaleHeadersWithoutChangingRecordedBytes(declaredFrames: Int) async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let source = try capturedWave(root, "stale", frames: 8000, declaredFrames: declaredFrames)
        let before = try Data(contentsOf: source)
        var timeline: SessionTimeline? = try await SessionComposition.make(tracks: [.init(url: source, startOffsetMs: 0, frameCount: 8000)])
        let scratch = try #require(timeline?.temporaryDirectory)
        #expect(FileManager.default.fileExists(atPath: scratch.path))
        #expect(abs(CMTimeGetSeconds(timeline!.asset.duration) - 1) < 0.0001)
        let samples = try read(timeline!.asset, start: 0, duration: 1)
        #expect(abs(mean(samples, from: 4800, to: 43200) - 5000.0 / 32768) < 0.0002)
        #expect(try Data(contentsOf: source) == before)
        timeline = nil
        #expect(!FileManager.default.fileExists(atPath: scratch.path))
    }
    @Test func emptySourceDoesNotBlockAnotherTrack() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let empty = try capturedWave(root, "empty", frames: 0, declaredFrames: 0)
        let audible = try capturedWave(root, "audible", frames: 800, declaredFrames: 800)
        let timeline = try await SessionComposition.make(tracks: [.init(url: empty, startOffsetMs: nil, frameCount: 0), .init(url: audible, startOffsetMs: 100, frameCount: 800)])
        #expect(try await timeline.asset.loadTracks(withMediaType: .audio).count == 1)
        #expect(abs(CMTimeGetSeconds(timeline.asset.duration) - 0.2) < 0.0001)
        await #expect(throws: SessionComposition.Failure.noAudio) { try await SessionComposition.make(tracks: [.init(url: empty, startOffsetMs: nil, frameCount: 0)]) }
        #expect(!SessionComposition.Failure.unreadableAudio.localizedDescription.contains("ZirmetoPlayback"))
    }
    @Test func mixesConcurrentSourcesAtTheirOwnOffsets() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let a = try wave(root, "a", rate: 48000, frames: 14400, value: 1000)
        let b = try wave(root, "b", rate: 48000, frames: 9600, value: 2000)
        let timeline = try await SessionComposition.make(tracks: [.init(url: a, startOffsetMs: 0), .init(url: b, startOffsetMs: 100)])
        let tracks = try await timeline.asset.loadTracks(withMediaType: .audio)
        #expect(tracks.count == 2)
        #expect(abs(CMTimeGetSeconds(timeline.asset.duration) - 0.3) < 0.00001)
        let samples = try read(timeline.asset, start: 0, duration: 0.3)
        #expect(abs(mean(samples, from: 480, to: 4320) - 1000.0 / 32768) < 0.0001)
        #expect(abs(mean(samples, from: 5760, to: 13440) - 3000.0 / 32768) < 0.0001)
        // A non-zero reader range exercises seeking on the composed timeline.
        let seek = try read(timeline.asset, start: 0.2, duration: 0.05)
        #expect(abs(mean(seek, from: 100, to: 2000) - 3000.0 / 32768) < 0.0001)
    }

    @Test func keepsFractionalOffsetsAndResamplesDifferentRates() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let a = try wave(root, "slow", rate: 8000, frames: 800, value: 1000)
        let b = try wave(root, "fast", rate: 48000, frames: 4800, value: 2000)
        let timeline = try await SessionComposition.make(tracks: [.init(url: a, startOffsetMs: 0), .init(url: b, startOffsetMs: 112.5)])
        #expect(abs(CMTimeGetSeconds(timeline.asset.duration) - 0.2125) < 0.00001)
        let samples = try read(timeline.asset, start: 0, duration: 0.2125)
        #expect(abs(mean(samples, from: 480, to: 4320) - 1000.0 / 32768) < 0.0002)
        #expect(abs(mean(samples, from: 4920, to: 5280)) < 0.0001)
        #expect(abs(mean(samples, from: 6000, to: 9600) - 2000.0 / 32768) < 0.0002)
    }

    /// D55 (M9): playback places a track with the one placement, at the track's own rate.
    @Test func placesATrackAtTheSharedPlacementFrame() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let source = try wave(root, "placed", rate: 16000, frames: 1600, value: 3000)
        let timeline = try await SessionComposition.make(tracks: [.init(url: source, startOffsetMs: 1234.5104, frameCount: 1600, sampleRate: 16000)])
        let track = try #require(try await timeline.asset.loadTracks(withMediaType: .audio).first)
        let start = try #require(try await track.load(.segments).first { !$0.isEmpty }?.timeMapping.target.start)
        #expect(TrackPlacement.frame(ms: 1234.5104, rate: 16000) == 19752)
        #expect(CMTimeCompare(start, CMTime(value: 19752, timescale: 16000)) == 0)
        #expect(CMTimeCompare(start, CMTime(value: 19753, timescale: 16000)) != 0, "a one-frame shift is not the placement")
    }
    @Test func refusesUnknownOrInvalidTimingInsteadOfAssumingZero() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let source = try wave(root, "source", rate: 8000, frames: 80, value: 1)
        await #expect(throws: SessionComposition.Failure.noAudio) { try await SessionComposition.make(tracks: []) }
        await #expect(throws: SessionComposition.Failure.unknownOffset) { try await SessionComposition.make(tracks: [.init(url: source, startOffsetMs: nil)]) }
        for invalid in [-1.0, Double.nan, Double.infinity, 86_400_001] {
            await #expect(throws: SessionComposition.Failure.invalidOffset) { try await SessionComposition.make(tracks: [.init(url: source, startOffsetMs: invalid)]) }
        }
    }

    @Test func buildsMainFixtureBudgetReview() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let generator = repo.appendingPathComponent("Tests/ZirmetoLibraryTests/LibraryVectors/make.py")
        let task = Process(); task.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        task.arguments = [generator.path, root.path]; try task.run(); task.waitUntilExit()
        #expect(task.terminationStatus == 0)
        let scan = try LibraryScanner(root: root.appendingPathComponent("main/root")).scan()
        let meeting = try #require(scan.meetings.first { $0.title == "Budget review" })
        #expect(meeting.canPlaySession)
        let composition = try await SessionComposition.make(tracks: meeting.audioTracks)
        #expect(abs(CMTimeGetSeconds(composition.asset.duration) - 3120) < 0.001)
        #expect(try await composition.asset.loadTracks(withMediaType: .audio).count == meeting.audioFiles.count)
        // The fixture's tone survives through the production scanner and mixer.
        let samples = try read(composition.asset, start: 0, duration: 0.1)
        #expect(samples.contains { abs($0) > 0.01 })
        // A missing source timestamp must stay unknown even though Library's
        // display-duration rule substitutes zero for that track.
        let manifestURL = meeting.folder.appendingPathComponent("session.json")
        var manifest = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
        var sources = try #require(manifest["tracks"] as? [[String: Any]])
        sources[0].removeValue(forKey: "startOffsetMs"); manifest["tracks"] = sources
        try JSONSerialization.data(withJSONObject: manifest).write(to: manifestURL)
        let recovered = try #require(LibraryScanner(root: root.appendingPathComponent("main/root")).scan().meetings.first { $0.title == "Budget review" })
        #expect(!recovered.canPlaySession)
        #expect(recovered.audioTracks.first?.startOffsetMs == nil)
        #expect(!recovered.audioFiles.isEmpty)
    }

    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("zirmeto-playback-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true); return root
    }
    private func capturedWave(_ root: URL, _ name: String, frames: Int, declaredFrames: Int) throws -> URL {
        let url = root.appendingPathComponent(name + ".wav")
        var data = Data()
        func text(_ value: String) { data.append(Data(value.utf8)) }
        func u16(_ value: UInt16) { var value = value.littleEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
        func u32(_ value: UInt32) { var value = value.littleEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
        text("RIFF"); u32(UInt32(36 + declaredFrames * 2)); text("WAVEfmt "); u32(16)
        u16(1); u16(1); u32(8000); u32(16000); u16(2); u16(16)
        text("data"); u32(UInt32(declaredFrames * 2))
        for _ in 0..<frames { u16(5000) }
        try data.write(to: url); return url
    }
    /// D52/D49: the stand-in and the browser overlap physically for 2 s, but each
    /// owns a half-open range, so playback never doubles the others.
    @Test func ownershipMasksTheD49SeamInPlayback() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("D52Playback-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let system = try wave(root, "system", rate: 48000, frames: 48000*7, value: 4000)
        let browser = try wave(root, "browser", rate: 48000, frames: 48000*5, value: 8000)
        let ownership = try #require(OthersOwnership(events: [
            .init(atMs: 0, type: "selection", reason: "start", me: true, others: true),
            .init(atMs: 0, type: "othersSource", source: "system", reason: "missing"),
            .init(atMs: 6000, type: "othersSource", source: "browser", reason: "callConnected")]))
        let timeline = try await SessionComposition.make(tracks: [
            .init(url: system, startOffsetMs: 0, frameCount: UInt64(48000*7), sourceKind: "system", sampleRate: 48000),
            .init(url: browser, startOffsetMs: 5000, frameCount: UInt64(48000*5), sourceKind: "remote", sampleRate: 48000)], ownership: ownership)
        func level(_ at: Double) throws -> Float {
            let samples = try read(timeline.asset, start: at, duration: 0.1)
            return samples.reduce(0, +) / Float(max(1, samples.count))
        }
        #expect(abs(try level(5.4) - 4000/32768) < 0.01, "Before the seam only the stand-in plays")
        #expect(abs(try level(6.4) - 8000/32768) < 0.01, "After the seam only the browser plays")
        #expect(abs(timeline.durationMs - 10000) < 1)
    }
    private func wave(_ root: URL, _ name: String, rate: Int, frames: Int, value: Int16) throws -> URL {
        let url = root.appendingPathComponent(name + ".wav")
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(rate), channels: 1, interleaved: true))
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        for i in 0..<frames { buffer.int16ChannelData![0][i] = value }
        try file.write(from: buffer); return url
    }
    private func read(_ asset: AVAsset, start: Double, duration: Double) throws -> [Float] {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: asset.tracks(withMediaType: .audio), audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false
        ])
        reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 48000), duration: CMTime(seconds: duration, preferredTimescale: 48000))
        reader.add(output); #expect(reader.startReading())
        var samples: [Float] = []
        while let buffer = output.copyNextSampleBuffer(), let block = CMSampleBufferGetDataBuffer(buffer) {
            let count = CMBlockBufferGetDataLength(block)
            var data = Data(count: count)
            let status = data.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count, destination: $0.baseAddress!) }
            #expect(status == kCMBlockBufferNoErr)
            samples += data.withUnsafeBytes { bytes in stride(from: 0, to: count, by: 4).map { bytes.loadUnaligned(fromByteOffset: $0, as: Float.self) } }
        }
        #expect(reader.status == .completed, "\(String(describing: reader.error))")
        return samples
    }
    private func mean(_ samples: [Float], from: Int, to: Int) -> Double {
        guard samples.count >= to, to > from else { Issue.record("Too few decoded samples: \(samples.count), expected \(to)"); return .nan }
        return samples[from..<to].reduce(0) { $0 + Double($1) } / Double(to - from)
    }
}
