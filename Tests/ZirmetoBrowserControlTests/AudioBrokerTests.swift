// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import Foundation
import Darwin
import AVFoundation
import ZirmetoKit
import ZirmetoRecording
import ZirmetoLibrary
@testable import ZirmetoBrowserControl

final class NativeFixtureInputs: @unchecked Sendable {
    private let lock = NSLock()
    private var sinks: [UUID:RecordingSink] = [:]
    func started(_ capture: OwnedBrowserCapture, info: BrowserAudioStart) {
        guard info.microphone else { return }
        if !capture.nativeMe {
            // Synthetic browser sender, through the same owner API as framed PCM.
            XCTAssertNoThrow(try capture.browserTrack(id:"fixture-local",label:"Me",kind:"local",sampleRate:8000,channels:1,sourceTrackId:"fixture-local"))
            XCTAssertNoThrow(try capture.browserAudio(id:"fixture-local",sequence:0,offsetMs:0,pcm:Data(repeating:0x12,count:16000)))
            return
        }
        let origin = AVAudioTime.hostTime(forSeconds:ProcessInfo.processInfo.systemUptime)
        let sink = capture.nativeSink(side:.me,originHostTime:origin,failure:{ _ in })
        lock.withLock { sinks[capture.snapshot.manifest.id] = sink }
        let format = AVAudioFormat(standardFormatWithSampleRate:8000,channels:1)!
        let buffer = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:8000)!
        buffer.frameLength = 8000
        for index in 0..<8000 { buffer.floatChannelData![0][index] = 0.125 }
        sink.receive(buffer,hostTime:origin,id:"mic",label:"Generated microphone",kind:"microphone")
        sink.flush()
    }
    func stop(_ capture: OwnedBrowserCapture, reply: @escaping @Sendable (String?) -> Void) {
        let sink = lock.withLock { sinks.removeValue(forKey:capture.snapshot.manifest.id) }
        do { try sink?.finish(problem:nil); reply(nil) } catch { reply(error.localizedDescription) }
    }
}
final class NativeAudioClient: @unchecked Sendable {
    let process = Process()
    let input = Pipe(), output = Pipe(), errors = Pipe()
    private let exited = DispatchSemaphore(value:0)
    init(root: URL) throws {
        process.executableURL = Bundle(for:AudioBrokerTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("zirmeto-browser-host")
        process.environment = ["ZIRMETO_CONTROL_PIPE_ROOT":root.path]
        process.standardInput = input; process.standardOutput = output; process.standardError = errors
        process.terminationHandler = { [exited] _ in exited.signal() }
        try process.run()
        try FrameIO.prepare(input.fileHandleForWriting.fileDescriptor)
        try FrameIO.prepare(output.fileHandleForReading.fileDescriptor)
    }
    func request(_ message: [String:Any]) throws -> JSON {
        try FrameIO.writeFrame(input.fileHandleForWriting.fileDescriptor,data:JSONSerialization.data(withJSONObject:message),cancel:Cancellation())
        return try read()
    }
    func read() throws -> JSON {
        guard let data = try FrameIO.read(output.fileHandleForReading.fileDescriptor,cancel:Cancellation(),deadline:DispatchTime.now().uptimeNanoseconds + 5_000_000_000) else { throw BrowserIPCError.closed }
        return try JSONParser.parse(data)
    }
    func end() {
        try? input.fileHandleForWriting.close()
        guard process.processIdentifier > 0 else { return }
        // E1: normal EOF completion is an exit event, never a polling sleep.
        if process.isRunning, exited.wait(timeout:.now()+3) == .timedOut, process.isRunning {
            process.terminate()
            if exited.wait(timeout:.now()+2) == .timedOut, process.isRunning { kill(process.processIdentifier,SIGKILL) }
        }
        process.waitUntilExit()
    }
    deinit { end() }
}
/// E1: hands out expectations fulfilled by the broker's next audio-transport close, after it
/// applied the loss. Register one before causing the close, then await it.
final class TransportClosures: @unchecked Sendable {
    private let lock = NSLock(); private var waiting: [XCTestExpectation] = []
    func next(_ description: String) -> XCTestExpectation {
        let value = XCTestExpectation(description:description)
        lock.withLock { waiting.append(value) }; return value
    }
    func fire() { for value in lock.withLock({ () -> [XCTestExpectation] in defer { waiting = [] }; return waiting }) { value.fulfill() } }
}
final class AudioFixture {
    let root: URL, ipc: URL, broker: BrowserAudioBroker, service: BrowserControlService
    let microphones = FixtureMicrophones()
    let closures = TransportClosures()
    var clients: [NativeAudioClient] = []
    init(stop: BrowserNativeStop? = nil, beforeCreate: (@Sendable () -> Void)? = nil,
         clock: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds / 1_000_000 },
         controlClock: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds / 1_000_000 },
         canStart: @escaping @Sendable () -> Bool = { true }, ownership: CallOwnershipStore? = nil, changed: @escaping @Sendable ([BrowserControlPeerSnapshot]) -> Void = { _ in },
         created: @escaping @Sendable (OwnedBrowserCapture,BrowserAudioStart) -> Void = { _,_ in }) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ZirmetoBrokerTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        ipc = root.appendingPathComponent("ipc")
        let library = root.appendingPathComponent("Library"), inputs = NativeFixtureInputs()
        let microphones = microphones
        let closures = closures
        broker = BrowserAudioBroker(make:{ title,mic,captureLocal in beforeCreate?(); return try OwnedBrowserCapture(parent:library,title:title,microphone:mic,captureLocal:captureLocal) },created:{ owner,info in inputs.started(owner,info:info); if info.microphone && owner.nativeMe { microphones.recorded(owner.snapshot.directory.path) }; created(owner,info) },stopNative:stop ?? { owner,reply in inputs.stop(owner,reply:reply) },clock:clock,
                                    transportClosed:{ closures.fire() },ownership:ownership)
        service = BrowserControlService(changed:changed,completed:{ _,_ in },audio:broker,canStart:canStart,clock:controlClock,ownership:ownership)
        try service.start(root:ipc)
    }
    func client() throws -> NativeAudioClient { let value = try NativeAudioClient(root:ipc); clients.append(value); return value }
    func finish() async {
        for client in clients { client.end() }
        await broker.finishAll(); service.stop()
        try? FileManager.default.removeItem(at:root)
    }
}
final class AudioBrokerTests: XCTestCase, @unchecked Sendable {
    func testPipelinedRequestsDrainAllRepliesBeforeInputEOFExitsZero() async throws {
        let pending = PendingNativeStop()
        defer { pending.release() }
        let fixture = try AudioFixture(stop:{ _,reply in pending.hold(reply) })
        do {
            let client = try fixture.client()
            for request in [start("pipelined-eof"),track(),audio(),["type":"stop"]] {
                try FrameIO.writeFrame(client.input.fileHandleForWriting.fileDescriptor,data:JSONSerialization.data(withJSONObject:request),cancel:Cancellation())
            }
            try client.input.fileHandleForWriting.close()
            await fulfillment(of:[pending.entered],timeout:3)
            pending.release()
            let responses = try (0..<4).map { _ in try client.read() }
            XCTAssertEqual(responses.compactMap { $0["type"]?.string },["started","ack","ack","stopped"])
            let path = try XCTUnwrap(responses.first?["path"]?.string)
            client.end()
            XCTAssertEqual(client.process.terminationStatus,0)
            let saved = try RecordingLoader.load(directory:URL(fileURLWithPath:path))
            XCTAssertEqual(saved.state,"completed"); XCTAssertEqual(saved.tracks.first?.frames,8000)
        } catch { pending.release(); await fixture.finish(); throw error }
        await fixture.finish()
    }
    func testShutdownClosesAdmissionAndWaitsForAnInFlightFolderFactory() async throws {
        let entered = DispatchSemaphore(value:0), release = DispatchSemaphore(value:0), finished = StopCount()
        let fixture = try AudioFixture(beforeCreate:{ entered.signal(); release.wait() })
        do {
            let client = try fixture.client(), broker = fixture.broker
            let starting = Task.detached { try client.request(self.start("pending-folder")) }
            XCTAssertEqual(entered.wait(timeout:.now() + 3),.success)
            broker.closeAdmission()
            let waiting = expectation(description:"Shutdown registered its folder-creation wait")
            broker.observeShutdownWait { waiting.fulfill() }
            defer { broker.observeShutdownWait(nil) }
            let closing = Task { await broker.finishAll(); finished.increment() }
            await fulfillment(of:[waiting],timeout:3)
            broker.observeShutdownWait(nil)
            XCTAssertEqual(finished.value,0,"Quit must wait for the owned folder factory")
            release.signal()
            let response = try await starting.value
            await closing.value
            XCTAssertEqual(finished.value,1); XCTAssertTrue(broker.activeCaptures.isEmpty)
            let saved = try RecordingLoader.load(directory:URL(fileURLWithPath:XCTUnwrap(response["path"]?.string)))
            XCTAssertNotEqual(saved.state,"recording")
            let rejected = try fixture.client()
            XCTAssertEqual(try rejected.request(start("after-shutdown"))["code"]?.string,"state")
        } catch { fixture.broker.observeShutdownWait(nil); release.signal(); await fixture.finish(); throw error }
        await fixture.finish()
    }
    func testConcurrentAppStopsAndQuitShareOneNativeDrain() async throws {
        let calls = StopCount(), pending = PendingNativeStop(duplicate:true)
        defer { pending.release() }
        let fixture = try AudioFixture(stop:{ _,reply in calls.increment(); pending.hold(reply) })
        do {
            let client = try fixture.client(); _ = try client.request(start("stopping"))
            _ = try client.request(track()); _ = try client.request(audio())
            let owner = try XCTUnwrap(fixture.broker.activeCaptures.first)
            let broker = fixture.broker
            let entered = expectation(description:"Every concurrent finalization joined the owned drain")
            entered.expectedFulfillmentCount = 21
            await broker.observeFinalization { entered.fulfill() }
            try await withThrowingTaskGroup(of:Void.self) { group in
                for _ in 0..<20 { group.addTask { try await broker.finish(owner) } }
                group.addTask { await broker.finishAll() }
                await fulfillment(of:[pending.entered,entered],timeout:3)
                await broker.observeFinalization(nil)
                pending.release()
                try await group.waitForAll()
            }
            try await fixture.broker.finish(owner)
            XCTAssertEqual(calls.value,1)
            XCTAssertEqual(owner.snapshot.phase,.saved)
            XCTAssertNil(owner.snapshot.manifest.problem)
            XCTAssertTrue(fixture.broker.activeCaptures.isEmpty)
        } catch { await fixture.broker.observeFinalization(nil); pending.release(); await fixture.finish(); throw error }
        await fixture.finish()
    }
    func start(_ id: String, mic: Bool = false) -> [String:Any] {
        ["type":"start","version":1,"independent":true,"captureId":id,"timelineOriginMs":Int(Date().timeIntervalSince1970*1000),"microphone":mic,"title":"Generated call"]
    }
    func track(_ id: String = "remote") -> [String:Any] { ["type":"track","id":id,"kind":"remote","label":"Remote","sampleRate":8000,"channels":1] }
    func audio(_ sequence: Int = 0, offset: Int = 0) -> [String:Any] { ["type":"audio","id":"remote","sequence":sequence,"offsetMs":offset,"pcm":Data(repeating:0x12,count:16000).base64EncodedString()] }
    func testRealNativeProcessesRecordIndependentFilesAndStopOnlyTheirOwnCapture() async throws {
        let fixture = try AudioFixture()
        do {
            let first = try fixture.client(), second = try fixture.client()
            let a = try first.request(start("one",mic:true)), b = try second.request(start("two"))
            XCTAssertEqual(a["type"]?.string,"started"); XCTAssertNotEqual(a["path"]?.string,b["path"]?.string)
            for client in [first,second] { XCTAssertEqual(try client.request(track())["type"]?.string,"ack"); XCTAssertEqual(try client.request(audio())["type"]?.string,"ack") }
            let path = try XCTUnwrap(a["path"]?.string)
            let owned = try XCTUnwrap(fixture.broker.activeCaptures.first { $0.snapshot.directory.path == path })
            XCTAssertTrue(owned.snapshot.me,"The requested microphone must be part of the owned capture")
            if owned.snapshot.me {
                let microphone = fixture.microphones.expect(path:path)
                await fulfillment(of:[microphone],timeout:3)
            }
            XCTAssertEqual(try first.request(["type":"stop"])["type"]?.string,"stopped")
            XCTAssertEqual(try second.request(audio(1,offset:1000))["type"]?.string,"ack")
            XCTAssertEqual(try second.request(["type":"stop"])["type"]?.string,"stopped")
            let one = try RecordingLoader.load(directory:URL(fileURLWithPath:XCTUnwrap(a["path"]?.string)))
            let two = try RecordingLoader.load(directory:URL(fileURLWithPath:XCTUnwrap(b["path"]?.string)))
            XCTAssertEqual(one.tracks.count,2); XCTAssertEqual(one.tracks.filter { $0.kind == "microphone" }.count,1)
            XCTAssertEqual(two.tracks.count,1); XCTAssertEqual(two.tracks[0].frames,16000)
            XCTAssertEqual(one.state,"completed"); XCTAssertEqual(two.state,"completed")
            XCTAssertTrue(fixture.broker.activeCaptures.isEmpty)
        } catch { await fixture.finish(); throw error }
        await fixture.finish()
    }
    func testIndependentFramingFailuresReturnAnErrorFrameAndExitNonzero() async throws {
        let fixture = try AudioFixture()
        do {
            for (index,bad) in [Data([0,0,0,0]),Data("{\"type\":\"audio\",\"type\":\"stop\"}".utf8),Data([0xff])].enumerated() {
                let client = try fixture.client(); _ = try client.request(start("framing-" + String(index)))
                if index == 0 { try client.input.fileHandleForWriting.write(contentsOf:bad) }
                else { try FrameIO.writeFrame(client.input.fileHandleForWriting.fileDescriptor,data:bad,cancel:Cancellation()) }
                let response = try client.read()
                XCTAssertEqual(response["type"]?.string,"error"); XCTAssertEqual(response["code"]?.string,"framing")
                client.end(); XCTAssertNotEqual(client.process.terminationStatus,0)
            }
        } catch { await fixture.finish(); throw error }
        await fixture.finish()
    }
    func testInvalidIndependentStartMetadataNeverCreatesARecordingFolder() async throws {
        let fixture = try AudioFixture()
        do {
            for raw in ["{\"type\":\"start\",\"independent\":true,\"captureId\":\"bad\",\"timelineOriginMs\":1.0,\"microphone\":false}",
                        "{\"type\":\"start\",\"independent\":true,\"captureId\":\"\",\"timelineOriginMs\":1,\"microphone\":false}",
                        "{\"type\":\"start\",\"independent\":true,\"captureId\":\"bad\",\"timelineOriginMs\":1,\"microphone\":0}"] {
                let client = try fixture.client()
                try FrameIO.writeFrame(client.input.fileHandleForWriting.fileDescriptor,data:Data(raw.utf8),cancel:Cancellation())
                let response = try client.read()
                XCTAssertEqual(response["type"]?.string,"error"); XCTAssertEqual(response["code"]?.string,"source")
                client.end(); XCTAssertNotEqual(client.process.terminationStatus,0)
            }
            XCTAssertTrue(fixture.broker.activeCaptures.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath:fixture.root.appendingPathComponent("Library").path))
        } catch { await fixture.finish(); throw error }
        await fixture.finish()
    }
    func testManagementDisconnectLeavesThePCMProcessRecording() async throws {
        let fixture = try AudioFixture()
        do {
            var control: PipeEndpoint? = try PipeEndpoint(root:fixture.ipc,role:.control,browser:"Chrome")
            try control?.send(Data("{\"type\":\"hello\",\"version\":1}".utf8))
            let client = try fixture.client(); let response = try client.request(start("capture"))
            XCTAssertEqual(try client.request(track())["type"]?.string,"ack")
            control = nil
            XCTAssertEqual(try client.request(audio())["type"]?.string,"ack")
            XCTAssertEqual(try client.request(["type":"stop"])["type"]?.string,"stopped")
            XCTAssertEqual(try RecordingLoader.load(directory:URL(fileURLWithPath:XCTUnwrap(response["path"]?.string))).tracks[0].frames,8000)
        } catch { await fixture.finish(); throw error }
        await fixture.finish()
    }
    func testMalformedSourceGetsAFramedErrorWithoutStoppingAnotherNativeProcess() async throws {
        let fixture = try AudioFixture()
        do {
            let bad = try fixture.client(), good = try fixture.client()
            _ = try bad.request(start("bad")); let response = try good.request(start("good"))
            _ = try bad.request(track()); _ = try good.request(track())
            let invalid = try bad.request(audio(2))
            XCTAssertEqual(invalid["type"]?.string,"error"); XCTAssertEqual(invalid["code"]?.string,"sequence")
            XCTAssertEqual(try good.request(audio())["type"]?.string,"ack")
            XCTAssertEqual(try good.request(["type":"stop"])["type"]?.string,"stopped")
            XCTAssertEqual(try RecordingLoader.load(directory:URL(fileURLWithPath:XCTUnwrap(response["path"]?.string))).state,"completed")
        } catch { await fixture.finish(); throw error }
        await fixture.finish()
    }
    func testPinnedLostStopDiagnosticVectorsThroughTheNativeHost() async throws {
        let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with:Data(contentsOf:root.appendingPathComponent("browser-protocol/conformance/control/companion-diagnostics-vectors.json"))) as? [String:Any])
        let fixture = try AudioFixture()
        do {
            for vector in try XCTUnwrap(raw["stops"] as? [[String:Any]]) {
                let client = try fixture.client()
                let captureID = "vector-" + (vector["name"] as? String ?? UUID().uuidString)
                _ = try client.request(start(captureID,mic:false))
                _ = try client.request(track()); _ = try client.request(audio())
                var packet = try XCTUnwrap(vector["packet"] as? [String:Any])
                if packet["captureId"] != nil { packet["captureId"] = captureID }
                XCTAssertEqual(try client.request(packet)["type"]?.string,"stopped")
                if packet["failureReason"] as? String == "lost" {
                    let owner = try XCTUnwrap(fixture.broker.activeCaptures.first)
                    XCTAssertEqual(owner.snapshot.manifest.events?.last?.cause?.rawValue,packet["cause"] as? String)
                    try await fixture.broker.finish(owner)
                } else { XCTAssertTrue(fixture.broker.activeCaptures.isEmpty) }
                client.end()
            }
        } catch { await fixture.finish(); throw error }
        await fixture.finish()
    }
    func testLostStopCauseSurvivesRealStoppedResponseAndNativeFallbackPersistence() async throws {
        let fixture = try AudioFixture()
        do {
            let client = try fixture.client(); _ = try client.request(start("cause",mic:false))
            _ = try client.request(track()); _ = try client.request(audio())
            let stopped = try client.request(["type":"stop","failureReason":"lost","cause":"frameError"])
            XCTAssertEqual(stopped["type"]?.string,"stopped")
            let owner = try XCTUnwrap(fixture.broker.activeCaptures.first)
            XCTAssertEqual(owner.snapshot.manifest.events?.last?.cause?.rawValue,"frameError")
            // Later transport teardown must not overwrite the first terminal cause.
            try owner.browserLost(atMs:1000,cause:.init(rawValue:"transportClosed"))
            let system = owner.nativeWriter(side:.others)
            try system.addTrack(id:"output",label:"Synthetic English system",kind:"system",sampleRate:8000,channels:1)
            let loss = try XCTUnwrap(owner.snapshot.manifest.events?.last?.atMs)
            try system.appendNative(id:"output",pcm:Data(repeating:1,count:1600),offsetMs:loss)
            try system.finish(problem:nil)
            try await fixture.broker.finish(owner)
            let saved = try RecordingLoader.load(directory:owner.snapshot.directory)
            let event = try XCTUnwrap(saved.events?.last(where:{ $0.source == "system" && $0.reason == "lost" }))
            XCTAssertEqual(event.cause?.rawValue,"frameError")
            let encoded = try JSONParser.parse(JSONEncoder().encode(saved))
            XCTAssertEqual(CaptureEvent.read(encoded["events"]).last(where:{ $0.source == "system" })?.cause?.rawValue,"frameError")
            let meeting = try JSONParser.parse(Data(contentsOf:owner.snapshot.directory.appendingPathComponent("meeting.json")))
            let portable = try XCTUnwrap(meeting["recordingDetails"]?["captureRecord"])
            XCTAssertEqual(CaptureEvent.read(portable["events"]).last(where:{ $0.source == "system" })?.cause?.rawValue,"frameError")
            let details = RecordingDetailsReport(.init(lifecycle:.saved,title:"Synthetic English call",session:nil,captureRecord:portable))
            XCTAssertEqual(details.notes.map(\.id),["details.othersFallback.cause.frameError"])
        } catch { await fixture.finish(); throw error }
        await fixture.finish()
    }
    func testControlLossBeforeLostStopKeepsFirstNonNilCauseThroughFallbackAndDetails() async throws {
        for cause in ["tabClosed","frameClosed"] {
            let fixture = try AudioFixture()
            do {
                let client = try fixture.client(); _ = try client.request(start("ordered-"+cause,mic:false))
                _ = try client.request(track()); _ = try client.request(audio())
                let owner = try XCTUnwrap(fixture.broker.activeCaptures.first)
                // Control status arrives before the extension drains its audio pipe.
                try owner.browserLost(atMs:1000,transportAlive:true)
                XCTAssertNil(owner.snapshot.manifest.events?.last?.cause)
                XCTAssertEqual(try client.request(["type":"stop","failureReason":"lost","cause":cause])["type"]?.string,"stopped")
                try owner.browserLost(atMs:1100,cause:.init(rawValue:"transportClosed"))
                let system = owner.nativeWriter(side:.others)
                try system.addTrack(id:"output",label:"Synthetic English system",kind:"system",sampleRate:8000,channels:1)
                let loss = try XCTUnwrap(owner.snapshot.manifest.events?.last?.atMs)
                try system.appendNative(id:"output",pcm:Data(repeating:1,count:1600),offsetMs:loss)
                try system.finish(problem:nil); try await fixture.broker.finish(owner)
                let saved = try RecordingLoader.load(directory:owner.snapshot.directory)
                XCTAssertEqual(saved.events?.last(where:{ $0.source == "system" && $0.reason == "lost" })?.cause?.rawValue,cause)
                let meeting = try JSONParser.parse(Data(contentsOf:owner.snapshot.directory.appendingPathComponent("meeting.json")))
                let portable = try XCTUnwrap(meeting["recordingDetails"]?["captureRecord"])
                XCTAssertEqual(CaptureEvent.read(portable["events"]).last(where:{ $0.source == "system" })?.cause?.rawValue,cause)
                let details = RecordingDetailsReport(.init(lifecycle:.saved,title:"Synthetic English call",session:nil,captureRecord:portable))
                XCTAssertEqual(details.notes.map(\.id),["details.othersFallback.cause."+cause])
            } catch { await fixture.finish(); throw error }
            await fixture.finish()
        }
    }
    func testLossKeepsTheOwnedFolderAndRejectsReuseOfItsOpaqueCaptureID() async throws {
        let fixture = try AudioFixture()
        do {
            let client = try fixture.client(); let response = try client.request(start("retained",mic:true))
            _ = try client.request(track()); _ = try client.request(audio())
            XCTAssertEqual(try client.request(["type":"stop","failureReason":"lost"])["type"]?.string,"stopped")
            client.end()
            let owner = try XCTUnwrap(fixture.broker.activeCaptures.first)
            XCTAssertEqual(owner.snapshot.directory.path,response["path"]?.string)
            XCTAssertEqual(owner.snapshot.phase,.recording)
            let duplicate = try fixture.client(); let error = try duplicate.request(start("retained"))
            XCTAssertEqual(error["type"]?.string,"error"); XCTAssertEqual(error["code"]?.string,"state")
            let system = owner.nativeWriter(side:.others)
            try system.addTrack(id:"output",label:"Generated system",kind:"system",sampleRate:8000,channels:1)
            let loss = try XCTUnwrap(owner.snapshot.manifest.events?.last?.atMs)
            try system.appendNative(id:"output",pcm:Data(repeating:0,count:16000),offsetMs:loss)
            try system.finish(problem:nil)
            XCTAssertEqual(owner.snapshot.manifest.events?.last?.source,"system")
        } catch { await fixture.finish(); throw error }
        await fixture.finish()
    }
    func testManyConcurrentControlPeersDoNotStarveAudioStopFinalization() async throws {
        let fixture = try AudioFixture(stop:{ _,reply in
            Task { @MainActor in reply(nil) }
        })
        var controls: [PipeEndpoint] = []
        defer { for control in controls { control.stop() } }
        do {
            // Exceed the constrained .userInitiated workqueue width (e.g. 10 cores on M4) with
            // active control peers before exercising a synchronous audio Stop round-trip.
            let targetPeers = max(16, ProcessInfo.processInfo.activeProcessorCount * 2)
            for index in 0..<targetPeers {
                let endpoint = try PipeEndpoint(root:fixture.ipc,role:.control,browser:"Chrome")
                controls.append(endpoint)
                try endpoint.send(JSONSerialization.data(withJSONObject:[
                    "type":"hello","version":1,"capabilities":["independent-sessions-v1","multi-stream-v1"]
                ]))
                try endpoint.send(JSONSerialization.data(withJSONObject:[
                    "type":"status","recording":false,"tabId":NSNull(),"path":NSNull(),"message":"Idle \(index)","sessions":[]
                ]))
            }
            let client = try fixture.client()
            let started = try client.request(start("many-peers-stop",mic:true))
            let path = try XCTUnwrap(started["path"]?.string)
            await fulfillment(of:[fixture.microphones.expect(path:path)],timeout:5)
            _ = try client.request(track()); _ = try client.request(audio())
            let stopped = try client.request(["type":"stop","reason":"pageGone"])
            XCTAssertEqual(stopped["type"]?.string,"stopped")
            XCTAssertEqual(stopped["path"]?.string,path)
            let manifest = try RecordingLoader.load(directory:URL(fileURLWithPath:path))
            XCTAssertEqual(manifest.events?.last?.reason,"pageGone")
        } catch {
            for control in controls { control.stop() }; controls.removeAll()
            await fixture.finish(); throw error
        }
        for control in controls { control.stop() }; controls.removeAll()
        await fixture.finish()
    }
}
private final class StopCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

/// Hold the real native Stop callback until EOF has been sent and the test has
/// observed the pending drain. Cleanup also releases callbacks arriving late.
private final class PendingNativeStop: @unchecked Sendable {
    let entered = XCTestExpectation(description:"native Stop is pending")
    private let lock = NSLock()
    private var released = false
    private let duplicate: Bool
    init(duplicate: Bool = false) { self.duplicate = duplicate; entered.assertForOverFulfill = false }
    private var replies: [@Sendable (String?) -> Void] = []
    func hold(_ callback: @escaping @Sendable (String?) -> Void) {
        let immediate = lock.withLock {
            if released { return true }
            replies.append(callback)
            return false
        }
        entered.fulfill()
        if immediate { callback(nil); if duplicate { callback("Late duplicate reply") } }
    }
    func release() {
        let callbacks = lock.withLock {
            released = true
            defer { replies.removeAll() }
            return replies
        }
        for callback in callbacks {
            callback(nil)
            if duplicate { callback("Late duplicate reply") }
        }
    }
}

/// The fixture flushes generated PCM before publishing this per-capture event.
final class FixtureMicrophones: @unchecked Sendable {
    private let lock = NSLock()
    private var completed: Set<String> = []
    private var waiting: [String:[XCTestExpectation]] = [:]
    func expect(path: String) -> XCTestExpectation {
        let event = XCTestExpectation(description:"Generated microphone PCM flushed: \(path)")
        let ready = lock.withLock { () -> Bool in
            if completed.contains(path) { return true }
            waiting[path,default:[]].append(event); return false
        }
        if ready { event.fulfill() }
        return event
    }
    func recorded(_ path: String) {
        let events = lock.withLock { () -> [XCTestExpectation] in
            completed.insert(path); return waiting.removeValue(forKey:path) ?? []
        }
        for event in events { event.fulfill() }
    }
}
