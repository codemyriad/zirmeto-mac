// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import Foundation
import AVFoundation
import ZirmetoRecording
import ZirmetoKit
@testable import ZirmetoBrowserControl

final class OwnedCaptureTests: XCTestCase, @unchecked Sendable {
    func testFirstFractionalSystemPacketIsLiveFallbackBeforeTheRoundedUIClockCatchesUp() async throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
        let owner = try OwnedBrowserCapture(parent:root,title:"Fractional fallback",microphone:false,managedBrowser:true)
        XCTAssertFalse(owner.snapshot.isSystemFallback)
        try owner.browserTrack(id:"before",label:"Remote",kind:"remote",sampleRate:8000,channels:1)
        try owner.browserAudio(id:"before",sequence:0,offsetMs:0,pcm:Data(repeating:0x12,count:1600))
        try owner.browserLost(atMs:1000.25,transportAlive:true)
        let system = owner.nativeWriter(side:.others)
        try system.addTrack(id:"output",label:"System",kind:"system",sampleRate:8000,channels:1)
        XCTAssertFalse(owner.snapshot.isSystemFallback,"Permission/start without PCM is not a fallback")
        try system.appendNative(id:"output",pcm:Data(repeating:0x12,count:1600),offsetMs:1000.75)
        let snapshot = owner.snapshot
        XCTAssertNotEqual(CaptureSourceState(events:snapshot.manifest.events ?? [],atMs:1000).source,"system")
        XCTAssertTrue(snapshot.isSystemFallback,"Actual admitted PCM must not wait for a rounded UI clock or the next throttled notification")
        try owner.browserTrack(id:"returned",label:"Remote",kind:"remote",sampleRate:8000,channels:1)
        try owner.browserAudio(id:"returned",sequence:0,offsetMs:1200,pcm:Data(repeating:0x12,count:1600))
        try await owner.restoreBrowser(atMs:1500)
        XCTAssertFalse(owner.snapshot.isSystemFallback)
        try system.finish(problem:nil); try await owner.finish()
        XCTAssertFalse(owner.snapshot.isSystemFallback)

        let native = try OwnedBrowserCapture(parent:root,title:"Direct system",microphone:false,browser:false)
        let direct = native.nativeWriter(side:.others)
        try direct.addTrack(id:"output",label:"System",kind:"system",sampleRate:8000,channels:1)
        try direct.appendNative(id:"output",pcm:Data(repeating:0x12,count:1600),offsetMs:0.75)
        XCTAssertTrue(native.snapshot.usingSystem)
        XCTAssertFalse(native.snapshot.isSystemFallback,"Native Record first is not a browser fallback")
        try direct.finish(problem:nil); try await native.finish()
    }

    func testLossStampIsOwnedByTheProducerAndDoesNotRestartOnRepeatedObservation() async throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
        let owner = try OwnedBrowserCapture(parent:root,title:"Loss stamp",microphone:false)
        try owner.browserLost(atMs:0,observedAtUptime:20,transportAlive:false)
        XCTAssertEqual(owner.snapshot.browserLostUptime,20)
        try owner.browserLost(atMs:1000,observedAtUptime:30,transportAlive:false)
        XCTAssertEqual(owner.snapshot.browserLostUptime,20)
        try await owner.finish()
    }
    func testTransportFailureAdvancesTheEarlierPageLossStampOnce() async throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
        let owner = try OwnedBrowserCapture(parent:root,title:"Page and transport loss",microphone:false)
        try owner.browserLost(atMs:0,observedAtUptime:20,transportAlive:true)
        XCTAssertEqual(owner.snapshot.browserLostUptime,20)
        try owner.browserLost(atMs:1000,observedAtUptime:30,transportAlive:true)
        XCTAssertEqual(owner.snapshot.browserLostUptime,20)
        try owner.browserLost(atMs:2000,observedAtUptime:40,transportAlive:false)
        XCTAssertEqual(owner.snapshot.browserLostUptime,40)
        try owner.browserLost(atMs:3000,observedAtUptime:50,transportAlive:false)
        XCTAssertEqual(owner.snapshot.browserLostUptime,40)
        try await owner.finish()
    }
    func testFirstBrowserPacketPublishesWithoutMicrophoneAndSnapshotTracksEveryAck() async throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
        let firstAudio = expectation(description:"First browser PCM changes preparing to recording")
        let capture = try OwnedBrowserCapture(parent:root,title:"First browser packet",microphone:false,changed:{ snapshot in
            if snapshot.manifest.tracks.first?.frames == 80 { firstAudio.fulfill() }
        })
        try capture.browserTrack(id:"remote",label:"Remote",kind:"remote",sampleRate:8000,channels:1)
        try capture.browserAudio(id:"remote",sequence:0,offsetMs:0,pcm:Data(repeating:0x12,count:160))
        XCTAssertEqual(capture.snapshot.manifest.tracks.first?.frames,80)
        XCTAssertEqual(capture.snapshot.manifest.tracks.first?.startOffsetMs,0)
        XCTAssertGreaterThan(capture.snapshot.browserLevel,0)
        try capture.browserAudio(id:"remote",sequence:1,offsetMs:10,pcm:Data(repeating:0x12,count:160))
        XCTAssertEqual(capture.snapshot.manifest.tracks.first?.frames,160)
        await fulfillment(of:[firstAudio],timeout:2)
        try await capture.finish()
    }
    func testNativeGapCountsSurviveOwnedSpanFinalizationAndReload() async throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
        let capture = try OwnedBrowserCapture(parent:root,title:"Owned gap",microphone:true,browser:false)
        let sink = capture.nativeSink(side:.me,originHostTime:1,failure:{ _ in })
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate:8000,channels:1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:80))
        buffer.frameLength = 80
        for index in 0..<80 { buffer.floatChannelData![0][index] = 0.25 }
        sink.receive(buffer,hostTime:1,id:"mic",label:"Me",kind:"microphone")
        sink.receive(buffer,hostTime:1 + AVAudioTime.hostTime(forSeconds:1.01),id:"mic",label:"Me",kind:"microphone")
        let broker = BrowserAudioBroker(make:{ _,_,_ in capture },created:{ _,_ in },stopNative:{ _,reply in
            do { try sink.finish(problem:nil); reply(nil) } catch { reply(error.localizedDescription) }
        })
        try broker.ownNative(capture)
        try await broker.finish(capture)
        let manifest = try RecordingLoader.load(directory:capture.snapshot.directory)
        XCTAssertEqual(manifest.state,"interrupted"); XCTAssertEqual(manifest.problemKind,"gap")
        let track = try XCTUnwrap(manifest.tracks.first)
        XCTAssertEqual(track.gapFrames,8000); XCTAssertEqual(track.frames,8160)
        let wav = try Data(contentsOf:capture.snapshot.directory.appendingPathComponent(track.file))
        XCTAssertTrue(wav[204..<16204].allSatisfy { $0 == 0 })
        XCTAssertTrue(wav[16204...].contains { $0 != 0 })
    }
    func testFailedNativeSystemPublishesNoneOnceAndUserRetryPublishesActualSamples() async throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
        let capture = try OwnedBrowserCapture(parent:root,title:"Native system lost",microphone:false,browser:false)
        let first = capture.nativeWriter(side:.others)
        try first.addTrack(id:"output",label:"Others",kind:"system",sampleRate:8000,channels:1)
        try first.appendNative(id:"output",pcm:Data(repeating:1,count:160),offsetMs:0)
        try first.finish(problem:"Generated system failure")
        try await capture.systemUnavailable(atMs:10)
        let count = capture.snapshot.manifest.events?.count
        try await capture.systemUnavailable(atMs:15)
        XCTAssertEqual(capture.snapshot.manifest.events?.count,count)
        XCTAssertEqual(capture.snapshot.manifest.events?.last?.source,"none")
        let retry = capture.nativeWriter(side:.others)
        try retry.addTrack(id:"output",label:"Others",kind:"system",sampleRate:8000,channels:1)
        try retry.appendNative(id:"output",pcm:Data(repeating:1,count:160),offsetMs:20)
        try retry.finish(problem:nil); try await capture.finish()
        XCTAssertEqual(capture.snapshot.manifest.events?.last(where:{ $0.type == "othersSource" })?.source,"system")
        XCTAssertEqual(capture.snapshot.manifest.events?.last(where:{ $0.type == "othersSource" })?.reason,"user")
        XCTAssertEqual(capture.snapshot.manifest.events?.last?.type,"end")
    }
    func testNativeSourceAndUserResumePublishOnlyActualSystemBuffers() async throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
        let capture = try OwnedBrowserCapture(parent:root,title:"Native",microphone:true,browser:false)
        XCTAssertTrue(capture.snapshot.needsSystem); XCTAssertEqual(capture.snapshot.manifest.source,"macos")
        // Nothing is claimed before the first system buffer (D33)...
        XCTAssertEqual(capture.snapshot.manifest.events?.first?.source,"none")
        let first = capture.nativeWriter(side:.others)
        try first.addTrack(id:"output",label:"Others",kind:"system",sampleRate:8000,channels:1)
        XCTAssertEqual(capture.snapshot.manifest.events?.count,2)
        try first.appendNative(id:"output",pcm:Data(repeating:0,count:16000),offsetMs:0)
        try first.finish(problem:nil)
        // ...whose admission publishes the D49 stand-in (D52.3b).
        let stand = capture.snapshot.manifest.events?.last { $0.type == "othersSource" }
        XCTAssertEqual(stand?.source,"system"); XCTAssertEqual(stand?.reason,"missing"); XCTAssertEqual(stand?.atMs,0)
        try await capture.select(me:true,others:false,atMs:1000)
        try await capture.select(me:true,others:true,atMs:2000)
        let resumed = capture.nativeWriter(side:.others)
        try resumed.addTrack(id:"output",label:"Others",kind:"system",sampleRate:8000,channels:1)
        try resumed.appendNative(id:"output",pcm:Data(repeating:0,count:16000),offsetMs:2000)
        try resumed.finish(problem:nil); try await capture.finish()
        XCTAssertEqual(capture.snapshot.manifest.events?.last(where:{ $0.type == "othersSource" })?.reason,"user")
        XCTAssertEqual(capture.snapshot.manifest.events?.last(where:{ $0.type == "othersSource" })?.source,"system")
        XCTAssertEqual(capture.snapshot.manifest.events?.last?.type,"end")
        XCTAssertTrue(capture.snapshot.manifest.tracks.allSatisfy { $0.sourceTrackId == nil })
    }
    func testMicResumeTrimsBufferedSamplesFromTheOffInterval() async throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
        let capture = try OwnedBrowserCapture(parent:root,title:"Mic resume",microphone:true,browser:false)
        let first = capture.nativeWriter(side:.me)
        try first.addTrack(id:"mic",label:"Me",kind:"microphone",sampleRate:8000,channels:1)
        try first.appendNative(id:"mic",pcm:Data(repeating:0,count:16000),offsetMs:0)
        try first.finish(problem:nil)
        try await capture.select(me:false,others:true,atMs:1000)
        try await capture.select(me:true,others:true,atMs:2000)
        let resumed = capture.nativeWriter(side:.me)
        try resumed.addTrack(id:"mic",label:"Me",kind:"microphone",sampleRate:8000,channels:1)
        try resumed.appendNative(id:"mic",pcm:Data(repeating:0x34,count:16000),offsetMs:1500)
        try resumed.finish(problem:nil); try await capture.finish()
        let track = try XCTUnwrap(capture.snapshot.manifest.tracks.last)
        XCTAssertEqual(track.startOffsetMs,2000); XCTAssertEqual(track.frames,4000)
    }
    func temporary() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ZirmetoOwnedTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700]); return root
    }
    func testTwoCapturesKeepIndependentFoldersClocksAndStop() async throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
        let one = try OwnedBrowserCapture(parent:root,title:"One",microphone:false)
        let two = try OwnedBrowserCapture(parent:root,title:"Two",microphone:false)
        XCTAssertNotEqual(one.snapshot.manifest.id,two.snapshot.manifest.id)
        for capture in [one,two] { try capture.browserTrack(id:"same",label:"Remote",kind:"remote",sampleRate:8000,channels:1) }
        try one.browserAudio(id:"same",sequence:0,offsetMs:0,pcm:Data(repeating:0,count:16000))
        try two.browserAudio(id:"same",sequence:0,offsetMs:125,pcm:Data(repeating:0,count:16000))
        try await one.finish()
        try two.browserAudio(id:"same",sequence:1,offsetMs:1125,pcm:Data(repeating:0,count:16000))
        XCTAssertThrowsError(try one.browserAudio(id:"same",sequence:1,offsetMs:1000,pcm:Data([0,0])))
        try await two.finish()
        let a = try RecordingLoader.load(directory:one.snapshot.directory), b = try RecordingLoader.load(directory:two.snapshot.directory)
        XCTAssertEqual(a.tracks[0].frames,8000); XCTAssertEqual(b.tracks[0].frames,16000)
        XCTAssertEqual(b.tracks[0].startOffsetMs,125); XCTAssertEqual(a.state,"completed"); XCTAssertEqual(b.state,"completed")
    }
    func testLocalAndRemoteShareOneFolderButEndingLocalDoesNotStopRemote() async throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
        let capture = try OwnedBrowserCapture(parent:root,title:"Both",microphone:true)
        capture.enableSourceOutcomes()
        try capture.browserTrack(id:"mic",label:"Me",kind:"local",sampleRate:8000,channels:1)
        try capture.browserAudio(id:"mic",sequence:0,offsetMs:40,pcm:Data(repeating:0,count:16000))
        try capture.browserTrack(id:"remote",label:"Other",kind:"remote",sampleRate:8000,channels:1)
        try capture.browserAudio(id:"remote",sequence:0,offsetMs:0,pcm:Data(repeating:0,count:16000))
        try capture.trackEnd(id:"mic",reason:"ended",droppedFrames:0)
        try capture.browserAudio(id:"remote",sequence:1,offsetMs:1000,pcm:Data(repeating:0,count:16000))
        try await capture.finish()
        let manifest = try RecordingLoader.load(directory:capture.snapshot.directory)
        XCTAssertEqual(manifest.tracks.count,2)
        // D52.2: the mic starts at its selection boundary (0); its first 40 ms are a prefix.
        let micTrack = try XCTUnwrap(manifest.tracks.first { $0.kind == "local" })
        XCTAssertEqual(micTrack.startOffsetMs,40); XCTAssertTrue(micTrack.gaps?.isEmpty != false); XCTAssertNil(micTrack.gapFrames)
        XCTAssertEqual(manifest.tracks.filter { $0.kind == "remote" }.first?.frames,16000)
        XCTAssertEqual(manifest.source,"chromium")
    }
    func testOthersOffOnCreatesDistinctSpansWithStableSourceAndExcludesTheGap() async throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
        let capture = try OwnedBrowserCapture(parent:root,title:"Toggle",microphone:true)
        try capture.browserTrack(id:"source",label:"Original label",kind:"remote",sampleRate:8000,channels:1)
        try capture.browserAudio(id:"source",sequence:0,offsetMs:0,pcm:Data(repeating:0x12,count:16000))
        try await capture.select(me:true,others:false,atMs:1000)
        try capture.browserAudio(id:"source",sequence:1,offsetMs:1000,pcm:Data(repeating:0x56,count:16000))
        try await capture.select(me:true,others:true,atMs:2500)
        try capture.browserAudio(id:"source",sequence:2,offsetMs:2000,pcm:Data(repeating:0x34,count:16000))
        try await capture.finish()
        let manifest = try RecordingLoader.load(directory:capture.snapshot.directory)
        XCTAssertEqual(manifest.tracks.count,2)
        XCTAssertEqual(manifest.tracks.map(\.sourceTrackId),["source","source"])
        XCTAssertNotEqual(manifest.tracks[0].id,manifest.tracks[1].id); XCTAssertNotEqual(manifest.tracks[0].file,manifest.tracks[1].file)
        XCTAssertEqual(manifest.tracks[0].endOffsetMs,1000)
        XCTAssertEqual(manifest.tracks[1].startOffsetMs,2500); XCTAssertEqual(manifest.tracks[1].frames,4000)
        for track in manifest.tracks {
            let pcm = try Data(contentsOf:capture.snapshot.directory.appendingPathComponent(track.file)).dropFirst(44)
            XCTAssertFalse(pcm.contains(0x56),"Excluded source bytes must never be written")
        }
        XCTAssertEqual(CaptureSourceState(events:manifest.events ?? [],atMs:1500).source,"none")
        XCTAssertEqual(CaptureSourceState(events:manifest.events ?? [],atMs:2500).source,"browser")
    }
    func testLostBrowserEndsLocalMeAndKeepsSystemFallbackInTheSameFolderWithoutRestoring() async throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
        let capture = try OwnedBrowserCapture(parent:root,title:"Fallback",microphone:true)
        try capture.browserTrack(id:"mic",label:"Me",kind:"local",sampleRate:8000,channels:1)
        try capture.browserAudio(id:"mic",sequence:0,offsetMs:0,pcm:Data(repeating:0,count:16000))
        try capture.browserTrack(id:"remote",label:"Remote",kind:"remote",sampleRate:8000,channels:1)
        try capture.browserAudio(id:"remote",sequence:0,offsetMs:0,pcm:Data(repeating:0,count:16000))
        try capture.browserLost(atMs:1000)
        XCTAssertTrue(capture.snapshot.needsSystem)
        let system = capture.nativeWriter(side:.others)
        try system.addTrack(id:"output",label:"Computer",kind:"system",sampleRate:8000,channels:1)
        XCTAssertFalse(capture.snapshot.manifest.tracks.contains { $0.kind == "system" })
        try system.appendNative(id:"output",pcm:Data(repeating:0,count:16000),offsetMs:1000)
        XCTAssertFalse(capture.snapshot.needsSystem)
        // Late browser packets cannot restore it or duplicate computer sound. The closed
        // transport's sources are gone (D52.4): a resumed transport declares fresh spans.
        XCTAssertThrowsError(try capture.browserAudio(id:"remote",sequence:1,offsetMs:1000,pcm:Data(repeating:0x77,count:16000)))
        XCTAssertThrowsError(try capture.browserTrack(id:"new",label:"New",kind:"remote",sampleRate:8000,channels:1))
        try system.finish(problem:nil); try await capture.finish()
        let manifest = try RecordingLoader.load(directory:capture.snapshot.directory)
        XCTAssertEqual(manifest.tracks.count,3)
        XCTAssertEqual(manifest.tracks.first { $0.kind == "local" }?.frames,8000)
        let fallback = try XCTUnwrap(manifest.tracks.first { $0.kind == "system" })
        XCTAssertEqual(fallback.startOffsetMs,1000); XCTAssertNil(fallback.sourceTrackId)
        let source = manifest.events?.last(where:{ $0.type == "othersSource" })
        XCTAssertEqual(source?.source,"system"); XCTAssertEqual(source?.reason,"lost")
        XCTAssertEqual(source?.atMs,fallback.startOffsetMs)
        XCTAssertEqual(manifest.events?.last?.type,"end")
    }
    func testMicrophoneFrameClockCannotShiftBrowserLossOrSystemStart() async throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
        let capture = try OwnedBrowserCapture(parent:root,title:"Separate clocks",microphone:true,browser:false)
        let mic = capture.nativeWriter(side:.me)
        try mic.addTrack(id:"mic",label:"Me",kind:"microphone",sampleRate:8000,channels:1)
        try mic.appendNative(id:"mic",pcm:Data(repeating:0,count:16000),offsetMs:100)
        try capture.browserLost(atMs:1000)
        let system = capture.nativeWriter(side:.others)
        try system.addTrack(id:"system",label:"Others",kind:"system",sampleRate:8000,channels:1)
        try system.appendNative(id:"system",pcm:Data(repeating:0,count:16000),offsetMs:1000)
        try mic.finish(problem:nil); try system.finish(problem:nil); try await capture.finish()
        let manifest = try RecordingLoader.load(directory:capture.snapshot.directory)
        XCTAssertEqual(manifest.events?.last(where:{ $0.type == "othersSource" })?.atMs,1000)
        XCTAssertEqual(manifest.events?.last?.type,"end")
        XCTAssertEqual(manifest.tracks.first { $0.kind == "system" }?.startOffsetMs,0)
        XCTAssertEqual(manifest.tracks.first { $0.kind == "system" }?.receivedFrames,8000)
    }
    func testNoMicrophoneChoiceCannotCreateOrWriteANativeMic() async throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
        let capture = try OwnedBrowserCapture(parent:root,title:"Others",microphone:false)
        let mic = capture.nativeWriter(side:.me)
        try mic.addTrack(id:"mic",label:"Mic",kind:"microphone",sampleRate:8000,channels:1)
        try mic.appendNative(id:"mic",pcm:Data(repeating:0x7f,count:16000),offsetMs:0)
        try mic.finish(problem:nil)
        XCTAssertTrue(capture.snapshot.manifest.tracks.allSatisfy { $0.kind == "local" && $0.frames == 0 })
        try capture.browserTrack(id:"sender",label:"Page microphone",kind:"local",sampleRate:8000,channels:1)
        try capture.browserAudio(id:"sender",sequence:0,offsetMs:0,pcm:Data(repeating:0x7f,count:1600))
        try await capture.finish()
        XCTAssertTrue(try RecordingLoader.load(directory:capture.snapshot.directory).tracks.allSatisfy { $0.kind == "local" && $0.frames == 0 })
    }
    func testMalformedSourceAndClockFailuresDoNotAffectAnotherCapture() async throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
        let bad = try OwnedBrowserCapture(parent:root,title:"Bad",microphone:false)
        let good = try OwnedBrowserCapture(parent:root,title:"Good",microphone:false)
        for capture in [bad,good] { try capture.browserTrack(id:"r",label:"Remote",kind:"remote",sampleRate:8000,channels:1) }
        XCTAssertThrowsError(try bad.browserAudio(id:"r",sequence:1,offsetMs:0,pcm:Data([0,0])))
        XCTAssertThrowsError(try bad.browserAudio(id:"r",sequence:0,offsetMs:.infinity,pcm:Data([0,0])))
        XCTAssertThrowsError(try bad.browserAudio(id:"r",sequence:0,offsetMs:0,pcm:Data([0])))
        try good.browserAudio(id:"r",sequence:0,offsetMs:0,pcm:Data(repeating:0,count:16000))
        try await good.finish(); XCTAssertEqual(good.snapshot.manifest.state,"completed")
        try await bad.finish(problem:"Generated invalid source")
    }
    func testSourceArrivingWhileOthersOffIsEndedWithoutPersistingPCM() async throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
        let capture = try OwnedBrowserCapture(parent:root,title:"Off",microphone:true)
        try await capture.select(me:true,others:false,atMs:1000)
        try capture.browserTrack(id:"late",label:"Late",kind:"remote",sampleRate:8000,channels:1)
        try capture.browserAudio(id:"late",sequence:0,offsetMs:1000,pcm:Data(repeating:0x7e,count:16000))
        let manifest = try RecordingLoader.load(directory:capture.snapshot.directory)
        XCTAssertEqual(manifest.tracks[0].ended,true); XCTAssertEqual(manifest.tracks[0].frames,0)
        XCTAssertEqual(try Data(contentsOf:capture.snapshot.directory.appendingPathComponent(manifest.tracks[0].file)).count,44)
        try await capture.finish()
    }
}
