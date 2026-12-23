// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
import ZirmetoRecording
@testable import ZirmetoBrowserControl

private final class AdmittedPCMProbe: RecordedPCMObserver, @unchecked Sendable {
    struct Sample { let source: RecordedPCMSource, pcm: Data, offset: Double }
    private let lock = NSLock()
    private var samples: [Sample] = []
    private var ended: [String] = []
    func sourceEnded(id: String) { lock.withLock { ended.append(id) } }
    var endedIDs: [String] { lock.withLock { ended } }
    func offer(source: RecordedPCMSource, pcm: Data, offsetMs: Double) { lock.withLock { samples.append(.init(source:source,pcm:pcm,offset:offsetMs)) } }
    var snapshot: [Sample] { lock.withLock { samples } }
}
@Suite struct CapturePCMTests {
    private func parent() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        return root
    }
    @Test func stagedNativeAudioPublishesOnlyAfterActivationAndUsesTheTrimmedSpan() async throws {
        let root = try parent(); defer { try? FileManager.default.removeItem(at:root) }
        let capture = try OwnedBrowserCapture(parent:root,title:"Prepared microphone",microphone:false,browser:false)
        let probe = AdmittedPCMProbe(); capture.pcmObservers.set(probe)
        let stage = StagedNativeWriter(observers:capture.pcmObservers), bytes = Data(repeating:0,count:1600)
        try stage.addTrack(id:"mic",label:"Mic",kind:"microphone",sampleRate:8000,channels:1)
        try stage.appendNative(id:"mic",pcm:bytes,offsetMs:0)
        try stage.appendNative(id:"mic",pcm:bytes,offsetMs:100)
        stage.recordedPCM?.offer(inputID:"mic",pcm:bytes,offsetMs:100)
        #expect(probe.snapshot.isEmpty)
        #expect(capture.snapshot.manifest.tracks.isEmpty)
        try await capture.select(me:true,others:true,atMs:150,reservingNative:[.me])
        try stage.activate(capture.nativeWriter(side:.me))
        let track = try #require(capture.snapshot.manifest.tracks.first)
        #expect(track.startOffsetMs == 150 && track.frames == 400)
        let committed = try #require(probe.snapshot.first)
        #expect(committed.offset == 150 && committed.pcm.count == 800,"Only actual retained readiness samples may be replayed")
        stage.recordedPCM?.offer(inputID:"mic",pcm:bytes,offsetMs:200)
        let sample = try #require(probe.snapshot.last)
        #expect(sample.source.id == track.id && sample.source.id != "mic")
        #expect(sample.source.startOffsetMs == 150 && sample.source.channels == 1)
        #expect(sample.offset == 200 && sample.pcm == bytes)
        stage.discard()
        stage.recordedPCM?.offer(inputID:"mic",pcm:bytes,offsetMs:300)
        #expect(probe.snapshot.count == 2)
        try await capture.finish()
    }
    @Test(arguments:[false,true]) func failedBrowserSourceRetiresItsAnalysis(_ refused: Bool) async throws {
        let root = try parent(); defer { try? FileManager.default.removeItem(at:root) }
        let capture = try OwnedBrowserCapture(parent:root,title:"Failed source",microphone:false)
        let probe = AdmittedPCMProbe(); capture.pcmObservers.set(probe)
        capture.enableSourceOutcomes()
        try capture.browserTrack(id:"remote",label:"Remote",kind:"remote",sampleRate:8000,channels:1)
        try capture.browserAudio(id:"remote",sequence:0,offsetMs:0,pcm:Data(repeating:0,count:1600))
        let id = try #require(probe.snapshot.first?.source.id)
        if refused { _ = capture.refuseSource(id:"remote",code:"io") }
        else { try capture.trackEnd(id:"remote",reason:"failed",droppedFrames:0) }
        #expect(probe.endedIDs == [id])
        try await capture.finish()
    }
    @Test func browserObserverReceivesTheAdmittedSliceAndNewSpanAfterSelection() async throws {
        let root = try parent(); defer { try? FileManager.default.removeItem(at:root) }
        let capture = try OwnedBrowserCapture(parent:root,title:"Remote voice",microphone:true)
        let probe = AdmittedPCMProbe(); capture.pcmObservers.set(probe)
        let bytes = Data(repeating:0,count:1600)
        try capture.browserTrack(id:"voice",label:"Remote",kind:"remote",sampleRate:8000,channels:1)
        try capture.browserAudio(id:"voice",sequence:0,offsetMs:0,pcm:bytes)
        let first = try #require(probe.snapshot.first)
        try await capture.select(me:true,others:false,atMs:100)
        #expect(probe.endedIDs == [first.source.id])
        try capture.browserAudio(id:"voice",sequence:1,offsetMs:100,pcm:bytes)
        #expect(probe.snapshot.count == 1,"Excluded packets must not become picture data")
        try await capture.select(me:true,others:true,atMs:250)
        try capture.browserAudio(id:"voice",sequence:2,offsetMs:200,pcm:bytes)
        let last = try #require(probe.snapshot.last)
        #expect(probe.snapshot.count == 2)
        #expect(last.source.id != first.source.id && last.source.kind == "remote")
        #expect(last.source.startOffsetMs == 250 && last.offset == 250)
        #expect(last.pcm.count == 800,"Only the 400 retained mono frames may reach analysis")
        try await capture.finish()
    }
    @Test func twoCapturesWithTheSameBrowserSourceDoNotShareObservers() async throws {
        let root = try parent(); defer { try? FileManager.default.removeItem(at:root) }
        let first = try OwnedBrowserCapture(parent:root,title:"First",microphone:false)
        let second = try OwnedBrowserCapture(parent:root,title:"Second",microphone:false)
        let a = AdmittedPCMProbe(), b = AdmittedPCMProbe()
        first.pcmObservers.set(a); second.pcmObservers.set(b)
        for capture in [first,second] { try capture.browserTrack(id:"same-browser-source",label:"Voice",kind:"remote",sampleRate:8000,channels:1) }
        try first.browserAudio(id:"same-browser-source",sequence:0,offsetMs:50,pcm:Data([0,0]))
        #expect(a.snapshot.count == 1 && b.snapshot.isEmpty)
        try second.browserAudio(id:"same-browser-source",sequence:0,offsetMs:75,pcm:Data([0,0]))
        #expect(a.snapshot.count == 1 && b.snapshot.count == 1)
        #expect(a.snapshot.first?.source.id != b.snapshot.first?.source.id)
        try await first.finish(); try await second.finish()
    }
    @Test func nativeMicrophoneAndBrowserRemoteAudioPublishBothSidesOnlyWhenLocalCaptureIsOff() async throws {
        let root = try parent(); defer { try? FileManager.default.removeItem(at:root) }
        let bytes = Data(repeating:1,count:1600)
        let hybrid = try OwnedBrowserCapture(parent:root,title:"Legacy microphone plus remote",microphone:true,captureLocal:false)
        let hybridProbe = AdmittedPCMProbe(); hybrid.pcmObservers.set(hybridProbe)
        let hybridMic = hybrid.nativeWriter(side:.me)
        try hybridMic.addTrack(id:"mic",label:"Mic",kind:"microphone",sampleRate:8000,channels:1)
        try hybridMic.appendNative(id:"mic",pcm:bytes,offsetMs:0)
        hybridMic.recordedPCM?.offer(inputID:"mic",pcm:bytes,offsetMs:0)
        try hybrid.browserTrack(id:"remote",label:"Remote",kind:"remote",sampleRate:8000,channels:1)
        try hybrid.browserAudio(id:"remote",sequence:0,offsetMs:0,pcm:bytes)
        #expect(Set(hybridProbe.snapshot.map(\.source.kind)) == ["microphone","remote"])
        try hybridMic.finish(problem:nil)
        try await hybrid.finish()

        let separated = try OwnedBrowserCapture(parent:root,title:"Browser local Me",microphone:true,captureLocal:true)
        let separatedProbe = AdmittedPCMProbe(); separated.pcmObservers.set(separatedProbe)
        let ignoredNative = separated.nativeWriter(side:.me)
        try ignoredNative.addTrack(id:"mic",label:"Mic",kind:"microphone",sampleRate:8000,channels:1)
        try ignoredNative.appendNative(id:"mic",pcm:bytes,offsetMs:0)
        ignoredNative.recordedPCM?.offer(inputID:"mic",pcm:bytes,offsetMs:0)
        #expect(separatedProbe.snapshot.isEmpty,"Browser-owned Me must not publish native microphone spans")
        try separated.browserTrack(id:"local",label:"Me",kind:"local",sampleRate:8000,channels:1)
        try separated.browserAudio(id:"local",sequence:0,offsetMs:0,pcm:bytes)
        #expect(separatedProbe.snapshot.map(\.source.kind) == ["local"])
        try ignoredNative.finish(problem:nil)
        try await separated.finish()
    }
}
