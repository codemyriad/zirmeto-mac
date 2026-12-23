// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
import ZirmetoKit
import ZirmetoRecording
import ZirmetoSpectrogram
@testable import ZirmetoBrowserControl

/// D-1419: whole-tab (`mode == "tab"` / `kind == "tab"`) browser captures started as
/// `independent: true` service captures are exempt from `BrowserCallPolicy` call-lifecycle
/// stops (`sourceCount == 0` / `callEnded` / `fallback`) and deliver live `"others"`
/// spectrogram frames.
@Suite struct WholeTabCaptureTests {
    private final class VirtualClock: @unchecked Sendable {
        private let lock = NSLock()
        private var ms = 0.0
        func set(_ value: Double) { lock.withLock { ms = value } }
        func read() -> Double { lock.withLock { ms } }
    }

    private func tempDir() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("zirmeto-wholetab-" + UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        return root
    }

    private func tone(frames: Int = 4800, channels: Int = 2, sampleRate: Double = 48000) -> Data {
        var values = [Int16](repeating:0,count:frames*channels)
        for index in 0..<frames {
            let sample = Int16(8000*sin(2*Double.pi*440*Double(index)/sampleRate)).littleEndian
            for channel in 0..<channels { values[index*channels+channel] = sample }
        }
        return values.withUnsafeBytes { Data($0) }
    }

    private func drain(_ session: SpectrogramSession, at ms: Double) async -> SpectrogramSession.Frame {
        await withCheckedContinuation { continuation in
            session.requestFrame(nowMs:ms) { continuation.resume(returning:$0) }
        }
    }

    @Test func wholeTabDetectionAndFollowsCallExemption() {
        #expect(BrowserCallPolicy.isWholeTab(mode:"tab"))
        #expect(BrowserCallPolicy.isWholeTab(trackKinds:["tab"]))
        #expect(BrowserCallPolicy.isWholeTab(discoveredKinds:["tab"]))
        #expect(!BrowserCallPolicy.isWholeTab(mode:"tracks",trackKinds:["remote"],discoveredKinds:["remote"]))
        #expect(!BrowserCallPolicy.isWholeTab())

        #expect(!BrowserCallPolicy.followsCall(source:"chromium",keyed:true,events:[],wholeTab:true))
        #expect(BrowserCallPolicy.followsCall(source:"chromium",keyed:true,events:[],wholeTab:false))
        #expect(BrowserCallPolicy.followsCall(source:"chromium",keyed:true,events:[]))
    }

    @Test func discoveryOnlyWholeTabRefreshesSnapshotWithoutModeOrTrack() async throws {
        let root = try tempDir(); defer { try? FileManager.default.removeItem(at:root) }
        let notified = AsyncStream<OwnedCaptureSnapshot>.makeStream()
        let capture = try OwnedBrowserCapture(parent:root,title:"Discovery only tab",microphone:false,browser:true,captureLocal:false,managedBrowser:true) { snapshot in
            notified.continuation.yield(snapshot)
        }
        capture.enableSourceOutcomes()

        // Before discovery, snapshot has no discovered sources and is not yet whole-tab.
        let before = capture.snapshot
        #expect(before.manifest.tracks.isEmpty)
        #expect(!BrowserCallPolicy.isWholeTab(mode:nil,trackKinds:before.manifest.tracks.map(\.kind),
                                              discoveredKinds:before.manifest.captureOutcome?.sources.map(\.kind) ?? []))

        // Discover a kind="tab" source alone — no track declared, no mode="tab" supplied.
        try capture.discover([.init(sourceTrackId:"tab-src-only",kind:"tab",label:"Tab audio",failed:false)])

        let snap = capture.snapshot
        #expect(snap.manifest.tracks.isEmpty,"No track has been declared yet")
        #expect(snap.manifest.captureOutcome?.sources.map(\.kind) == ["tab"],
                "OwnedBrowserCapture.discover() must refresh the cached snapshot immediately")

        let wholeTab = BrowserCallPolicy.isWholeTab(mode:nil,trackKinds:snap.manifest.tracks.map(\.kind),
                                                    discoveredKinds:snap.manifest.captureOutcome?.sources.map(\.kind) ?? [])
        #expect(wholeTab,"Discovery alone must identify a whole-tab capture when mode is omitted and no track is declared")
        #expect(!BrowserCallPolicy.followsCall(source:snap.manifest.source,keyed:true,events:snap.manifest.events ?? [],wholeTab:wholeTab))

        // A control gap / zero-source observation must not trigger system fallback or callEnded.
        var policy = BrowserCallPolicy(resumeCapture:true,heard:true)
        let committed = CaptureSourceState(events:snap.manifest.events ?? [],atMs:.infinity)
        let gapObservation = BrowserCallPolicy.Observation(
            page:nil,rowPresent:false,sourceCount:0,sourceCountKnown:true,
            heard:true,controlAlive:false,pcmLive:false,transportAlive:snap.transportAlive
        )
        #expect(BrowserCallPolicy.decide(pending:false,policy:&policy,now:0,gapObservation,
            source:committed.source,reason:committed.reason,others:snap.others,restoreReady:false,wholeTab:wholeTab) == nil)
        #expect(BrowserCallPolicy.decide(pending:false,policy:&policy,now:45,gapObservation,
            source:committed.source,reason:committed.reason,others:snap.others,restoreReady:false,wholeTab:wholeTab) == nil)

        // The changed callback also receives the refreshed snapshot with captureOutcome populated.
        var iterator = notified.stream.makeAsyncIterator()
        let published = try #require(await iterator.next())
        #expect(published.manifest.captureOutcome?.sources.map(\.kind) == ["tab"])

        notified.continuation.finish()
        try await capture.finish()
    }

    @Test func wholeTabPolicyExemptsCallLifecycleAndHonoursTabCloseAndTransportLoss() {
        // Non-WebRTC tab (no meeting row, zero sources, even with heard=true, same-address reload,
        // or control gaps) never triggers fallback, callEnded, pageGone, or resume asks.
        var policy = BrowserCallPolicy(resumeCapture:true,callGeneration:"call-A",heard:true)
        var resumeAsks = 0
        let observations: [(TimeInterval,BrowserCallPolicy.Observation)] = [
            (0,   .init(page:.present,rowPresent:false,sourceCount:nil,sourceCountKnown:false,heard:false)),
            (2.5, .init(page:.present,rowPresent:true,sourceCount:0,sourceCountKnown:true,heard:true)),
            (10,  .init(page:.present,rowPresent:false,sourceCount:0,sourceCountKnown:true,heard:false)),
            (20,  .init(page:.navigating,rowPresent:false,sourceCount:0,sourceCountKnown:true,heard:false)),
            (22,  .init(page:.present,rowPresent:false,sourceCount:0,sourceCountKnown:true,heard:false)),
            (35,  .init(page:.present,rowPresent:true,sourceCount:0,sourceCountKnown:true,heard:true)),
            (60,  .init(page:nil,rowPresent:false,sourceCount:nil,sourceCountKnown:false,controlAlive:false,pcmLive:false,transportAlive:true)),
            (180, .init(page:nil,rowPresent:false,sourceCount:nil,sourceCountKnown:false,controlAlive:false,pcmLive:false,transportAlive:true)),
        ]
        for (now, observation) in observations {
            let action = BrowserCallPolicy.decide(pending:false,policy:&policy,now:now,observation,
                source:"browser",reason:"start",others:true,restoreReady:false,wholeTab:true) { resumeAsks += 1 }
            #expect(action == nil,"Whole-tab capture must survive without fallback or callEnded at t=\(now)")
        }
        #expect(resumeAsks == 0)

        // Tab close honours tabClosedGrace (2 s) and stops with .tabClosed, even if a late present arrives.
        let closedAt200 = BrowserCallPolicy.Observation(page:.closed,rowPresent:false,sourceCount:nil,sourceCountKnown:false,pageObservedAt:200)
        #expect(BrowserCallPolicy.decide(pending:false,policy:&policy,now:201,closedAt200,
            source:"browser",reason:"start",others:true,restoreReady:false,wholeTab:true) == nil)
        #expect(BrowserCallPolicy.decide(pending:false,policy:&policy,now:202,
            .init(page:.present,rowPresent:true,sourceCount:2,heard:true),
            source:"browser",reason:"start",others:true,restoreReady:false,wholeTab:true) == .stop(.tabClosed))
        #expect(BrowserCallPolicy.decide(pending:false,policy:&policy,now:205,closedAt200,
            source:"browser",reason:"start",others:true,restoreReady:false,wholeTab:true) == nil,"Terminal stop fires once")

        // Closed transport stops a whole-tab capture with .error (never fallback or resume).
        var transportPolicy = BrowserCallPolicy(resumeCapture:true,heard:true)
        #expect(BrowserCallPolicy.decide(pending:false,policy:&transportPolicy,now:4,
            .init(page:.present,rowPresent:false,sourceCount:0,sourceCountKnown:true,transportAlive:false),
            source:"browser",reason:"start",others:true,restoreReady:false,wholeTab:true) == .stop(.error))
        #expect(BrowserCallPolicy.decide(pending:false,policy:&transportPolicy,now:10,
            .init(page:.present,rowPresent:true,sourceCount:2,heard:true,transportAlive:false),
            source:"browser",reason:"start",others:true,restoreReady:false,wholeTab:true) == nil)
    }

    @Test func conformanceWholeTabLifecycleVectors() async throws {
        let repoRoot = URL(fileURLWithPath:#filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let url = repoRoot.appendingPathComponent("browser-protocol/conformance/control/whole-tab-lifecycle-vectors.json")
        let root = try JSONParser.parse(try Data(contentsOf:url))
        let cases = try #require(root["cases"]?.array)
        #expect(!cases.isEmpty)

        for item in cases {
            let name = try #require(item["name"]?.string)
            let steps = try #require(item["steps"]?.array)
            var policy = BrowserCallPolicy(resumeCapture:true,callGeneration:"call-1")
            let hasCallsV2Steps = steps.contains { $0["callsV2"] != nil }
            for step in steps {
                let atMs = try #require(step["atMs"]?.double)
                let page: BrowserCallLifecycle.Page? = step["pageState"]?.string.flatMap(BrowserCallLifecycle.Page.init(rawValue:))
                let sourceCount = step["sourceCount"]?.int
                let rowPresent = step["rowPresent"]?.bool ?? true
                let sourceCountKnown = step["sourceCountKnown"]?.bool ?? (sourceCount != nil)
                let heard = step["heard"]?.bool ?? false
                let controlAlive = step["controlAlive"]?.bool ?? true
                let transportAlive = step["transportAlive"]?.bool ?? true
                let observation = BrowserCallPolicy.Observation(
                    page:page,rowPresent:rowPresent,sourceCount:sourceCount,sourceCountKnown:sourceCountKnown,
                    heard:heard,controlAlive:controlAlive,pcmLive:transportAlive,transportAlive:transportAlive
                )
                let action = BrowserCallPolicy.decide(
                    pending:false,policy:&policy,now:atMs/1000.0,observation,
                    source:"browser",reason:"start",others:true,restoreReady:false,wholeTab:true
                )
                let actual: [String] = switch action {
                case nil: []
                case .fallback?: ["fallback"]
                case .restore?: ["restore"]
                case .stop(let reason)?: ["stop:" + reason.rawValue]
                }
                let expected = try #require(step["expect"]?.array).compactMap(\.string)
                #expect(actual == expected,"Vector \(name) at \(atMs) ms: expected \(expected), got \(actual)")
            }

            if hasCallsV2Steps {
                let tmp = try tempDir(); defer { try? FileManager.default.removeItem(at: tmp) }
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tmp.path)
                let recordsDir = tmp.appendingPathComponent("records", isDirectory: true)
                try FileManager.default.createDirectory(at: recordsDir, withIntermediateDirectories: true)

                let clock = MonotonicMsClock()
                let actions = Box<[(BrowserMeetingKey, CallsV2Policy.Action)]>([])
                let framesStream = AsyncStream<String?>.makeStream()
                var framesIter = framesStream.stream.makeAsyncIterator()
                func waitForFrame(_ expected: String) async throws {
                    while let kind = await framesIter.next() {
                        if kind == expected { return }
                    }
                    Issue.record("Timed out waiting for control frame \(expected)")
                }

                let broker = BrowserAudioBroker(
                    make: { title, mic, captureLocal in
                        try OwnedBrowserCapture(parent: recordsDir, title: title, microphone: mic, browser: true, captureLocal: captureLocal, managedBrowser: true)
                    },
                    created: { _, _ in },
                    stopNative: { _, reply in reply(nil) }
                )
                let service = BrowserControlService(
                    changed: { _ in },
                    completed: { _, _ in },
                    audio: broker,
                    clock: { clock.now() },
                    received: { kind in framesStream.continuation.yield(kind) },
                    onCallsV2Action: { key, action, _ in actions.mutate { $0.append((key, action)) } }
                )
                try service.start(root: tmp); defer {
                    service.stop()
                    framesStream.continuation.finish()
                }
                service.setAutoRecord(true, microphone: true)

                let control = try PipeEndpoint(root: tmp, role: .control, browser: "Chrome")
                try sendPipe([
                    "type": "hello", "version": 1,
                    "capabilities": ["independent-sessions-v1", "calls-v2", "whole-tab-service-v1", "multi-stream-v1", "page-state-v1"]
                ], to: control)
                _ = try receivePipe(control) // configure
                try sendPipe(["type": "configured", "capabilities": ["calls-v2", "whole-tab-service-v1"]], to: control)
                try await waitForFrame("configured")

                try sendPipe([
                    "type": "status", "recording": true, "tabId": 7, "path": NSNull(), "message": "Recording",
                    "sessions": [[
                        "recording": true, "tabId": 7, "captureId": "vec-tab-7", "mode": "tab",
                        "pageState": "present", "tracks": 1, "path": NSNull(), "message": "Recording"
                    ]]
                ], to: control)
                try await waitForFrame("status")

                var lastMs: UInt64 = 0
                for step in steps {
                    let atMs = UInt64(try #require(step["atMs"]?.double))
                    if atMs > lastMs {
                        clock.advance(by: atMs - lastMs)
                        lastMs = atMs
                        service.tickHeartbeats()
                    }
                    guard let callsV2 = step["callsV2"] else { continue }
                    if let event = callsV2["event"]?.string {
                        if event == "callStarted", let callId = callsV2["callId"]?.string {
                            try sendPipe(["type": "callStarted", "tabId": 7, "callId": callId], to: control)
                            try await waitForFrame("callStarted")
                        } else if event == "callEnded", let callId = callsV2["callId"]?.string {
                            let reason = callsV2["reason"]?.string ?? "peersClosed"
                            try sendPipe(["type": "callEnded", "tabId": 7, "callId": callId, "reason": reason], to: control)
                            try await waitForFrame("callEnded")
                        }
                    } else if let snapVal = callsV2["snapshotCallId"] {
                        let meetings: [[String: Any]]
                        if let callId = snapVal.string {
                            meetings = [["tabId": 7, "title": "Call", "url": "https://meet.example/abc", "sourceCount": 1, "heard": true, "callId": callId]]
                        } else {
                            meetings = [["tabId": 7, "title": "Tab", "url": "https://meet.example/abc", "sourceCount": 0, "heard": false]]
                        }
                        try sendPipe(["type": "meetings", "meetings": meetings], to: control)
                        try await waitForFrame("meetings")
                    }
                    let expected = try #require(step["expect"]?.array).compactMap(\.string)
                    #expect(expected.isEmpty)
                    #expect(actions.get().isEmpty, "Vector \(name) callsV2 step at \(atMs) ms must emit no calls-v2 actions")
                }
            }
        }
    }

    @Test func callOwnershipDoesNotEndWholeTabOnCallGenerationChange() {
        let peerID = UUID(), captureUUID = UUID()
        let key = BrowserMeetingKey(peer:peerID,tabID:42)
        var ownership = CallOwnership()
        ownership.bind(captureUUID,.init(key:key,callGeneration:"call-A",
            follows:BrowserCallPolicy.followsCall(source:"chromium",keyed:true,events:[],wholeTab:true),recording:true))
        let peer = BrowserControlPeerSnapshot(
            id:peerID,browser:"Google Chrome",browserInstance:nil,reconciled:true,independent:true,
            meetings:[.init(key:key,title:"Tab",url:"https://example.com",sourceCount:0,heard:false,pageState:.present,callGeneration:"call-B")],
            captures:[.init(key:key,captureID:"tab-cap",path:nil,recording:true,stopping:false,tracks:1,pageState:.present,callGeneration:"call-A",mode:"tab")],
            interrupted:[]
        )
        let follow = ownership.follow(captureUUID,captureID:"tab-cap",peers:[peer])
        #expect(follow.end == nil,"Whole-tab capture must not end on callGeneration change")
        #expect(ownership.lostCalls.isEmpty)
    }

    @Test func controlRegistryParsesWholeTabModeFromStatus() throws {
        var registry = BrowserControlRegistry(clock:{ 10 })
        let peer = BrowserPeer(id:UUID(),role:.control,browser:"Google Chrome",browserInstance:nil)
        try registry.connect(peer)
        let hello = try JSONSerialization.data(withJSONObject:[
            "type":"hello","version":1,"capabilities":["independent-sessions-v1","multi-stream-v1","page-state-v1"]
        ])
        _ = try registry.receive(hello,from:peer.id)
        let status = try JSONSerialization.data(withJSONObject:[
            "type":"status","recording":true,"tabId":7,"path":NSNull(),"message":"Recording the whole tab",
            "sessions":[[
                "recording":true,"tabId":7,"path":NSNull(),"message":"Recording the whole tab",
                "captureId":"tab-session-7","mode":"tab","pageState":"present","tracks":1
            ]]
        ])
        _ = try registry.receive(status,from:peer.id)
        let capture = try #require(registry.snapshots.first?.captures.first)
        #expect(capture.mode == "tab")
        #expect(capture.captureID == "tab-session-7")
    }

    @Test func nonWebRTCWholeTabRecordingSurvivesPastTenSecondsAndDeliversOthersSpectrogramFrames() async throws {
        let root = try tempDir(); defer { try? FileManager.default.removeItem(at:root) }
        let capture = try OwnedBrowserCapture(parent:root,title:"YouTube video",microphone:false,browser:true,captureLocal:false,managedBrowser:true)
        capture.enableSourceOutcomes()

        let clock = VirtualClock()
        let spectrogram = SpectrogramSession(clock:{ clock.read() })
        spectrogram.setVisible(true)
        capture.pcmObservers.set(spectrogram)

        try capture.discover([.init(sourceTrackId:"tab-src-1",kind:"tab",label:"Tab audio",failed:false)])
        try capture.browserTrack(id:"tab-wire-1",label:"Tab audio",kind:"tab",sampleRate:48000,channels:2,sourceTrackId:"tab-src-1")

        let pcm = tone(frames:4800,channels:2,sampleRate:48000) // 100 ms per chunk
        var policy = BrowserCallPolicy()
        var othersColumns = 0
        var othersNonZeroEnergy = false
        var meColumns = 0

        // Simulate 12 seconds (> 10 s) of a non-WebRTC whole-tab recording (zero WebRTC sources).
        for step in 0..<120 {
            let offsetMs = Double(step) * 100.0
            let nowSec = offsetMs / 1000.0
            clock.set(offsetMs + 100.0)
            try capture.browserAudio(id:"tab-wire-1",sequence:step,offsetMs:offsetMs,pcm:pcm)

            let snap = capture.snapshot
            let wholeTab = BrowserCallPolicy.isWholeTab(
                mode:"tab",
                trackKinds:snap.manifest.tracks.map(\.kind),
                discoveredKinds:snap.manifest.captureOutcome?.sources.map(\.kind) ?? []
            )
            #expect(wholeTab)
            #expect(!BrowserCallPolicy.followsCall(source:snap.manifest.source,keyed:true,events:snap.manifest.events ?? [],wholeTab:wholeTab))

            let committed = CaptureSourceState(events:snap.manifest.events ?? [],atMs:.infinity)
            let observation = BrowserCallPolicy.Observation(
                page:.present,rowPresent:false,sourceCount:0,sourceCountKnown:true,
                heard:false,controlAlive:true,pcmLive:true,transportAlive:snap.transportAlive
            )
            let action = BrowserCallPolicy.decide(pending:false,policy:&policy,now:nowSec,observation,
                source:committed.source,reason:committed.reason,others:snap.others,restoreReady:false,wholeTab:wholeTab)
            #expect(action == nil,"Whole-tab capture must not stop or fall back at \(nowSec)s")

            if step % 10 == 9 {
                let frame = await drain(spectrogram,at:offsetMs + 100.0)
                othersColumns += frame.others.count
                meColumns += frame.me.count
                if frame.others.contains(where:{ $0.bands.contains { $0 > 0 } }) {
                    othersNonZeroEnergy = true
                }
            }
        }

        let finalFrame = await drain(spectrogram,at:12_200.0)
        othersColumns += finalFrame.others.count
        meColumns += finalFrame.me.count
        if finalFrame.others.contains(where:{ $0.bands.contains { $0 > 0 } }) {
            othersNonZeroEnergy = true
        }

        let liveSnap = capture.snapshot
        #expect(liveSnap.phase == .recording)
        #expect(liveSnap.browserAlive)
        #expect(!liveSnap.isSystemFallback)
        #expect(othersColumns > 0,"Whole-tab recording must deliver spectrogram columns to the 'others' lane")
        #expect(othersNonZeroEnergy,"Whole-tab 'others' spectrogram columns must reflect the tab audio energy")
        #expect(meColumns == 0,"Whole-tab recording with microphone off must not emit 'me' spectrogram columns")

        // Tab close after 12 s is still honoured after tabClosedGrace (2 s).
        let closed = BrowserCallPolicy.Observation(page:.closed,rowPresent:false,sourceCount:nil,sourceCountKnown:false,pageObservedAt:12.0)
        #expect(BrowserCallPolicy.decide(pending:false,policy:&policy,now:13.0,closed,
            source:"browser",reason:"start",others:true,restoreReady:false,wholeTab:true) == nil)
        #expect(BrowserCallPolicy.decide(pending:false,policy:&policy,now:14.0,closed,
            source:"browser",reason:"start",others:true,restoreReady:false,wholeTab:true) == .stop(.tabClosed))

        capture.pcmObservers.set(nil)
        try await capture.finish()
        let savedTrack = try #require(capture.snapshot.manifest.tracks.first { $0.kind == "tab" })
        #expect(savedTrack.frames >= 48_000 * 10)
    }

    private final class MonotonicMsClock: @unchecked Sendable {
        private let lock = NSLock()
        private var ms: UInt64 = 1_000
        func now() -> UInt64 { lock.withLock { ms } }
        func advance(by delta: UInt64) { lock.withLock { ms += delta } }
    }

    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T
        init(_ value: T) { self.value = value }
        func get() -> T { lock.withLock { value } }
        func set(_ newValue: T) { lock.withLock { value = newValue } }
        func mutate(_ body: (inout T) -> Void) { lock.withLock { body(&value) } }
    }

    private func sendPipe(_ object: [String: Any], to endpoint: PipeEndpoint) throws {
        try endpoint.send(try JSONSerialization.data(withJSONObject: object))
    }

    private func receivePipe(_ endpoint: PipeEndpoint, seconds: Double = 3) throws -> JSON {
        guard let data = try endpoint.receive(deadline: DispatchTime.now().uptimeNanoseconds + UInt64(seconds * 1_000_000_000)) else {
            throw BrowserIPCError.closed
        }
        return try JSONParser.parse(data)
    }

    @Test func controlServiceNegotiatesWholeTabServiceV1AlongsideCallsV2AndPersistsPastTenSeconds() async throws {
        let root = try tempDir(); defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        let recordsDir = root.appendingPathComponent("records", isDirectory: true)
        try FileManager.default.createDirectory(at: recordsDir, withIntermediateDirectories: true)

        let clock = MonotonicMsClock()
        let latestPeers = Box<[BrowserControlPeerSnapshot]>([])
        let actions = Box<[(BrowserMeetingKey, CallsV2Policy.Action)]>([])
        let createdStream = AsyncStream<(OwnedBrowserCapture, BrowserAudioStart)>.makeStream()
        var createdIter = createdStream.stream.makeAsyncIterator()
        let framesStream = AsyncStream<String?>.makeStream()
        var framesIter = framesStream.stream.makeAsyncIterator()

        func waitForFrame(_ expected: String) async throws {
            while let kind = await framesIter.next() {
                if kind == expected { return }
            }
            Issue.record("Timed out waiting for control frame \(expected)")
        }

        let broker = BrowserAudioBroker(
            make: { title, mic, captureLocal in
                try OwnedBrowserCapture(parent: recordsDir, title: title, microphone: mic, browser: true, captureLocal: captureLocal, managedBrowser: true)
            },
            created: { owner, info in
                createdStream.continuation.yield((owner, info))
            },
            stopNative: { _, reply in reply(nil) }
        )
        let service = BrowserControlService(
            changed: { peers in latestPeers.set(peers) },
            completed: { _, _ in },
            audio: broker,
            clock: { clock.now() },
            received: { kind in
                framesStream.continuation.yield(kind)
            },
            onCallsV2Action: { key, action, _ in
                actions.mutate { $0.append((key, action)) }
            }
        )
        try service.start(root: root); defer {
            service.stop()
            createdStream.continuation.finish()
            framesStream.continuation.finish()
        }
        service.setAutoRecord(true, microphone: true)

        let control = try PipeEndpoint(root: root, role: .control, browser: "Chrome")
        try sendPipe([
            "type": "hello", "version": 1,
            "capabilities": ["independent-sessions-v1", "calls-v2", "whole-tab-service-v1", "multi-stream-v1", "page-state-v1", "heartbeat-v1", "sender-me-v1"]
        ], to: control)

        // 1. Service negotiates both calls-v2 and whole-tab-service-v1.
        let configure = try receivePipe(control)
        #expect(configure["type"]?.string == "configure")
        #expect(configure["capabilities"]?.array == [.string("calls-v2"), .string("whole-tab-service-v1")])

        try sendPipe(["type": "configured", "capabilities": ["calls-v2", "whole-tab-service-v1"]], to: control)
        try await waitForFrame("configured")

        let peerSnap = try #require(latestPeers.get().first)
        #expect(peerSnap.supportsCallsV2)
        #expect(peerSnap.callsV2Configured)
        #expect(peerSnap.supportsWholeTabService)
        #expect(peerSnap.wholeTabServiceConfigured)

        // 2. Non-WebRTC page (empty meetings, zero call signals).
        try sendPipe([
            "type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []
        ], to: control)
        try await waitForFrame("status")

        try sendPipe(["type": "meetings", "meetings": []], to: control)
        try await waitForFrame("meetings")

        // 3. Popup "Record this tab" starts an independent mode="tab" capture via BrowserAudioHost -> broker.
        let startPacket: [String: Any] = [
            "type": "start", "version": 1, "independent": true, "mode": "tab",
            "microphone": false, "captureLocal": false,
            "captureId": "tab-popup-7", "timelineOriginMs": 1_700_000_000_000,
            "title": "YouTube video", "features": ["source-outcomes-v1"]
        ]
        #expect(BrowserAudioHost.usesBroker(try JSONSerialization.data(withJSONObject: startPacket)))

        let audio = try PipeEndpoint(root: root, role: .audio, browser: "Chrome")
        try sendPipe(startPacket, to: audio)
        let started = try receivePipe(audio)
        #expect(started["type"]?.string == "started")
        let (owner, startInfo) = try #require(await createdIter.next())
        #expect(startInfo.mode == "tab")
        #expect(startInfo.microphone == false)
        #expect(startInfo.captureLocal == false)

        // Control status reports the whole-tab session on tab 7.
        try sendPipe([
            "type": "status", "recording": true, "tabId": 7, "path": NSNull(), "message": "Recording the whole tab",
            "sessions": [[
                "recording": true, "tabId": 7, "captureId": "tab-popup-7", "mode": "tab",
                "pageState": "present", "tracks": 1, "path": NSNull(), "message": "Recording the whole tab"
            ]]
        ], to: control)
        try await waitForFrame("status")

        // Attach spectrogram observer and stream kind="tab" audio over the real audio pipe.
        let spectroClock = VirtualClock()
        let spectrogram = SpectrogramSession(clock: { spectroClock.read() })
        spectrogram.setVisible(true)
        owner.pcmObservers.set(spectrogram)

        try sendPipe([
            "type": "track", "id": "tab-wire-7", "label": "Tab audio", "kind": "tab",
            "sampleRate": 48_000, "channels": 2, "sourceTrackId": "tab-src-7"
        ], to: audio)
        #expect(try receivePipe(audio)["type"]?.string == "ack")

        // Non-tab tracks on a whole-tab capture are refused with code "source", and the capture continues.
        for badKind in ["remote", "local", "media", "microphone", "system", "application"] {
            try sendPipe([
                "type": "track", "id": "bad-\(badKind)", "label": "Bad", "kind": badKind,
                "sampleRate": 48_000, "channels": 1, "sourceTrackId": "bad-src-\(badKind)"
            ], to: audio)
            let refusal = try receivePipe(audio)
            #expect(refusal["type"]?.string == "error", "Kind \(badKind) must be refused on whole-tab capture")
            #expect(refusal["code"]?.string == "source")
            #expect(refusal["scope"]?.string == "source")
        }

        // Stream 1 second of 440 Hz tone in 100 ms chunks on kind="tab".
        let chunkPCM = tone(frames: 4800, channels: 2, sampleRate: 48_000).base64EncodedString()
        for seq in 0..<10 {
            let offsetMs = Double(seq) * 100.0
            spectroClock.set(offsetMs + 100.0)
            try sendPipe([
                "type": "audio", "id": "tab-wire-7", "sequence": seq, "offsetMs": offsetMs, "pcm": chunkPCM
            ], to: audio)
            #expect(try receivePipe(audio)["type"]?.string == "ack")
        }

        // 4. Advance injected clock past 10_000 ms (12_000 ms total) with zero call signals:
        // service must NOT emit any stop or discard.
        for _ in 0..<6 {
            clock.advance(by: 2_000)
            service.tickHeartbeats()
        }
        #expect(actions.get().isEmpty, "Whole-tab capture must never receive calls-v2 stop/discard across >= 10_000 ms")
        #expect(owner.snapshot.phase == .recording)
        #expect(owner.snapshot.browserAlive)

        // Verify live "others" spectrogram received non-zero energy from kind="tab" and zero "me" columns.
        let spectroFrame = await drain(spectrogram, at: 1_200.0)
        #expect(!spectroFrame.others.isEmpty, "kind='tab' must feed the 'others' spectrogram lane")
        #expect(spectroFrame.others.contains { $0.bands.contains { $0 > 0 } })
        #expect(spectroFrame.me.isEmpty, "Whole-tab with microphone=false must not emit 'me' spectrogram columns")
        owner.pcmObservers.set(nil)

        // 5. Clean popup Stop (recordRequest action="stop") emits user Stop and retains the recording.
        try sendPipe([
            "type": "recordRequest", "requestId": "popup-stop-1", "tabId": 7, "action": "stop", "captureId": "tab-popup-7"
        ], to: control)
        var sawResult = false
        var sawStopCmd = false
        for _ in 0..<4 {
            let msg = try receivePipe(control)
            if msg["type"]?.string == "recordRequestResult" {
                #expect(msg["requestId"]?.string == "popup-stop-1")
                #expect(msg["ok"]?.bool == true)
                sawResult = true
            } else if msg["type"]?.string == "command" && msg["action"]?.string == "stop" {
                #expect(msg["tabId"]?.int == 7)
                #expect(msg["reason"]?.string == "user")
                sawStopCmd = true
            }
            if sawResult && sawStopCmd { break }
        }
        #expect(sawResult && sawStopCmd)
        #expect(actions.get().contains { _, action in
            if case .stop(tabId: 7, reason: .user, atMs: _) = action { return true }
            return false
        })

        // Audio host finishes cleanly with reason="user" and retains the saved tab track.
        try sendPipe(["type": "stop", "captureId": "tab-popup-7", "reason": "user"], to: audio)
        let stopped = try receivePipe(audio)
        #expect(stopped["type"]?.string == "stopped")
        #expect(owner.snapshot.phase == .saved)
        let savedTrack = try #require(owner.snapshot.manifest.tracks.first { $0.kind == "tab" })
        #expect(savedTrack.frames == 48_000)
        #expect(owner.snapshot.manifest.events?.last(where: { $0.type == "end" })?.reason == "user")
    }

    @Test func brokerRefusesInvalidWholeTabStartsAndFinalizesLostWithoutFallback() async throws {
        let root = try tempDir(); defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        let recordsDir = root.appendingPathComponent("records", isDirectory: true)
        try FileManager.default.createDirectory(at: recordsDir, withIntermediateDirectories: true)

        let createdStream = AsyncStream<OwnedBrowserCapture>.makeStream()
        var createdIter = createdStream.stream.makeAsyncIterator()
        let framesStream = AsyncStream<String?>.makeStream()
        var framesIter = framesStream.stream.makeAsyncIterator()
        let completedOutcomes = Box<[BrowserControlOutcome]>([])
        let latestPeers = Box<[BrowserControlPeerSnapshot]>([])

        func waitForFrame(_ expected: String) async throws {
            while let kind = await framesIter.next() {
                if kind == expected { return }
            }
            Issue.record("Timed out waiting for control frame \(expected)")
        }

        let broker = BrowserAudioBroker(
            make: { title, mic, captureLocal in
                try OwnedBrowserCapture(parent: recordsDir, title: title, microphone: mic, browser: true, captureLocal: captureLocal, managedBrowser: true)
            },
            created: { owner, _ in
                createdStream.continuation.yield(owner)
            },
            stopNative: { _, reply in reply(nil) }
        )
        let service = BrowserControlService(
            changed: { peers in latestPeers.set(peers) },
            completed: { outcome, _ in completedOutcomes.mutate { $0.append(outcome) } },
            audio: broker,
            received: { kind in framesStream.continuation.yield(kind) }
        )
        try service.start(root: root); defer {
            service.stop()
            createdStream.continuation.finish()
            framesStream.continuation.finish()
        }

        let validTabStart: [String: Any] = [
            "type": "start", "version": 1, "independent": true, "mode": "tab",
            "microphone": false, "captureLocal": false,
            "captureId": "tab-unconfigured", "timelineOriginMs": 1_700_000_000_000,
            "title": "Unconfigured tab"
        ]

        // 1. not-configured-refused: no control connection at all must refuse mode="tab".
        do {
            let conn = try PipeEndpoint(root: root, role: .audio, browser: "Chrome")
            try sendPipe(validTabStart, to: conn)
            let reply = try receivePipe(conn)
            #expect(reply["type"]?.string == "error")
            #expect(reply["code"]?.string == "source")
        }
        #expect(broker.activeCaptures.isEmpty)
        #expect(broker.retainedCaptureIDs.isEmpty)

        // 2. Control connection offered whole-tab-service-v1 in hello, but has NOT sent configured yet.
        var control: PipeEndpoint? = try PipeEndpoint(root: root, role: .control, browser: "Chrome")
        try sendPipe([
            "type": "hello", "version": 1,
            "capabilities": ["independent-sessions-v1", "calls-v2", "whole-tab-service-v1", "multi-stream-v1", "page-state-v1"]
        ], to: control!)
        _ = try receivePipe(control!) // configure
        try await waitForFrame("hello")
        do {
            let conn = try PipeEndpoint(root: root, role: .audio, browser: "Chrome")
            try sendPipe(validTabStart, to: conn)
            let reply = try receivePipe(conn)
            #expect(reply["type"]?.string == "error", "Must refuse before configured completes")
            #expect(reply["code"]?.string == "source")
        }
        #expect(broker.activeCaptures.isEmpty)

        // 3. Control connection configured calls-v2 ONLY (omitting whole-tab-service-v1) -> still refused.
        try sendPipe(["type": "configured", "capabilities": ["calls-v2"]], to: control!)
        try await waitForFrame("configured")
        do {
            let conn = try PipeEndpoint(root: root, role: .audio, browser: "Chrome")
            try sendPipe(validTabStart, to: conn)
            let reply = try receivePipe(conn)
            #expect(reply["type"]?.string == "error", "Must refuse when whole-tab-service-v1 was not configured")
            #expect(reply["code"]?.string == "source")
        }
        #expect(broker.activeCaptures.isEmpty)

        // 4. Reconnect and complete whole-tab-service-v1 negotiation for Chrome.
        control = nil
        let configuredControl = try PipeEndpoint(root: root, role: .control, browser: "Chrome")
        try sendPipe([
            "type": "hello", "version": 1,
            "capabilities": ["independent-sessions-v1", "calls-v2", "whole-tab-service-v1", "multi-stream-v1", "page-state-v1"]
        ], to: configuredControl)
        _ = try receivePipe(configuredControl) // configure
        try sendPipe(["type": "configured", "capabilities": ["calls-v2", "whole-tab-service-v1"]], to: configuredControl)
        try await waitForFrame("configured")
        try sendPipe([
            "type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []
        ], to: configuredControl)
        try await waitForFrame("status")

        // 5. Different browser (Microsoft Edge) has not configured whole-tab-service-v1 -> refused.
        do {
            let edgeConn = try PipeEndpoint(root: root, role: .audio, browser: "Microsoft Edge")
            try sendPipe(validTabStart, to: edgeConn)
            let reply = try receivePipe(edgeConn)
            #expect(reply["type"]?.string == "error", "Another browser's negotiation must not authorize this peer")
            #expect(reply["code"]?.string == "source")
        }
        #expect(broker.activeCaptures.isEmpty)

        // 6. All invalid mode="tab" starts from whole-tab-lifecycle-vectors.json must be refused before reserving anything.
        let invalidStarts: [(String, [String: Any])] = [
            ("microphone-true", ["type": "start", "version": 1, "independent": true, "mode": "tab", "microphone": true, "captureLocal": false, "captureId": "bad-1", "timelineOriginMs": 1_700_000_000_000]),
            ("microphone-absent", ["type": "start", "version": 1, "independent": true, "mode": "tab", "captureLocal": false, "captureId": "bad-2", "timelineOriginMs": 1_700_000_000_000]),
            ("captureLocal-true", ["type": "start", "version": 1, "independent": true, "mode": "tab", "microphone": false, "captureLocal": true, "captureId": "bad-3", "timelineOriginMs": 1_700_000_000_000]),
            ("captureLocal-absent", ["type": "start", "version": 1, "independent": true, "mode": "tab", "microphone": false, "captureId": "bad-4", "timelineOriginMs": 1_700_000_000_000]),
            ("requestId-present", ["type": "start", "version": 1, "independent": true, "mode": "tab", "microphone": false, "captureLocal": false, "requestId": "ask-1", "captureId": "bad-5", "timelineOriginMs": 1_700_000_000_000]),
        ]
        for (label, packet) in invalidStarts {
            let conn = try PipeEndpoint(root: root, role: .audio, browser: "Chrome")
            try sendPipe(packet, to: conn)
            let reply = try receivePipe(conn)
            #expect(reply["type"]?.string == "error", "Expected error for \(label)")
            #expect(reply["code"]?.string == "source", "Expected code=source for \(label)")
        }
        #expect(broker.activeCaptures.isEmpty)
        #expect(broker.retainedCaptureIDs.isEmpty)

        // 7. pending-ask-is-never-claimed + lost finalization:
        // Issue a pending host Start ask for tab 7, then admit a valid mode="tab" start on Chrome.
        let peerID = try #require(latestPeers.get().last?.id)
        try sendPipe([
            "type": "meetings",
            "meetings": [["tabId": 7, "title": "Call", "url": "https://meet.example/call", "sourceCount": 1, "heard": true, "callId": "call-ask"]]
        ], to: configuredControl)
        try await waitForFrame("meetings")

        service.recordMeeting(BrowserMeetingKey(peer: peerID, tabID: 7), microphone: true)
        let startCmd = try receivePipe(configuredControl)
        #expect(startCmd["type"]?.string == "command")
        #expect(startCmd["action"]?.string == "start")
        let pendingRequestID = try #require(startCmd["requestId"]?.string)

        let validConn = try PipeEndpoint(root: root, role: .audio, browser: "Chrome")
        try sendPipe([
            "type": "start", "version": 1, "independent": true, "mode": "tab",
            "microphone": false, "captureLocal": false,
            "captureId": "tab-lost-1", "timelineOriginMs": 1_700_000_000_000,
            "title": "Lost tab", "features": ["source-outcomes-v1"]
        ], to: validConn)
        #expect(try receivePipe(validConn)["type"]?.string == "started")
        let owner = try #require(await createdIter.next())
        // The pending host ask was neither claimed nor answered by the whole-tab start.
        #expect(completedOutcomes.get().isEmpty)

        // Answering the pending ask by its own requestId still settles that exact ask.
        try sendPipe(["type": "result", "requestId": pendingRequestID, "ok": false, "error": "busy"], to: configuredControl)
        try await waitForFrame("result")
        #expect(completedOutcomes.get().last?.requestID == pendingRequestID)

        // failureReason="lost" finalizes as .error with no stand-in / fallback.
        try sendPipe(["type": "stop", "captureId": "tab-lost-1", "failureReason": "lost"], to: validConn)
        let stopped = try receivePipe(validConn)
        #expect(stopped["type"]?.string == "stopped")
        #expect(owner.snapshot.phase == .saved)
        #expect(owner.snapshot.manifest.events?.last(where: { $0.type == "end" })?.reason == "error")
        #expect(broker.standInIdentity(owner) == nil, "Whole-tab loss must never register a resume stand-in")

        // 8. BrowserInstance isolation: a configured control peer for instA must not authorize instB.
        let instA = BrowserInstance(pid: 40001, startSeconds: 1_700_000_100)
        let instB = BrowserInstance(pid: 40002, startSeconds: 1_700_000_200)
        let controlA = try PipeEndpoint(root: root, role: .control, browser: "Chrome", browserInstance: instA)
        try sendPipe([
            "type": "hello", "version": 1,
            "capabilities": ["independent-sessions-v1", "whole-tab-service-v1", "multi-stream-v1", "page-state-v1"]
        ], to: controlA)
        _ = try receivePipe(controlA) // configure
        try sendPipe(["type": "configured", "capabilities": ["whole-tab-service-v1"]], to: controlA)
        try await waitForFrame("configured")

        do {
            let audioB = try PipeEndpoint(root: root, role: .audio, browser: "Chrome", browserInstance: instB)
            try sendPipe([
                "type": "start", "version": 1, "independent": true, "mode": "tab",
                "microphone": false, "captureLocal": false,
                "captureId": "tab-inst-b", "timelineOriginMs": 1_700_000_000_000
            ], to: audioB)
            let reply = try receivePipe(audioB)
            #expect(reply["type"]?.string == "error", "Different BrowserInstance must be refused")
            #expect(reply["code"]?.string == "source")
        }
        do {
            let audioA = try PipeEndpoint(root: root, role: .audio, browser: "Chrome", browserInstance: instA)
            try sendPipe([
                "type": "start", "version": 1, "independent": true, "mode": "tab",
                "microphone": false, "captureLocal": false,
                "captureId": "tab-inst-a", "timelineOriginMs": 1_700_000_000_000
            ], to: audioA)
            #expect(try receivePipe(audioA)["type"]?.string == "started")
            _ = try #require(await createdIter.next())
            try sendPipe(["type": "stop", "captureId": "tab-inst-a", "reason": "user"], to: audioA)
            #expect(try receivePipe(audioA)["type"]?.string == "stopped")
        }
    }

    @Test func controlServiceNegotiatesWholeTabAloneAndHandlesAppStopRetention() async throws {
        let root = try tempDir(); defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        let recordsDir = root.appendingPathComponent("records", isDirectory: true)
        try FileManager.default.createDirectory(at: recordsDir, withIntermediateDirectories: true)

        let latestPeers = Box<[BrowserControlPeerSnapshot]>([])
        let createdStream = AsyncStream<OwnedBrowserCapture>.makeStream()
        var createdIter = createdStream.stream.makeAsyncIterator()
        let framesStream = AsyncStream<String?>.makeStream()
        var framesIter = framesStream.stream.makeAsyncIterator()

        func waitForFrame(_ expected: String) async throws {
            while let kind = await framesIter.next() {
                if kind == expected { return }
            }
            Issue.record("Timed out waiting for control frame \(expected)")
        }

        let broker = BrowserAudioBroker(
            make: { title, mic, captureLocal in
                try OwnedBrowserCapture(parent: recordsDir, title: title, microphone: mic, browser: true, captureLocal: captureLocal, managedBrowser: true)
            },
            created: { owner, _ in createdStream.continuation.yield(owner) },
            stopNative: { _, reply in reply(nil) }
        )
        let service = BrowserControlService(
            changed: { peers in latestPeers.set(peers) },
            completed: { _, _ in },
            audio: broker,
            received: { kind in framesStream.continuation.yield(kind) }
        )
        try service.start(root: root); defer {
            service.stop()
            createdStream.continuation.finish()
            framesStream.continuation.finish()
        }

        // Peer offering whole-tab-service-v1 without calls-v2 gets configure: ["whole-tab-service-v1"].
        let control = try PipeEndpoint(root: root, role: .control, browser: "Chrome")
        try sendPipe([
            "type": "hello", "version": 1,
            "capabilities": ["independent-sessions-v1", "whole-tab-service-v1", "multi-stream-v1", "page-state-v1"]
        ], to: control)
        let configure = try receivePipe(control)
        #expect(configure["type"]?.string == "configure")
        #expect(configure["capabilities"]?.array == [.string("whole-tab-service-v1")])

        try sendPipe(["type": "configured", "capabilities": ["whole-tab-service-v1"]], to: control)
        try await waitForFrame("configured")
        let peerSnap = try #require(latestPeers.get().first)
        #expect(!peerSnap.callsV2Configured)
        #expect(peerSnap.wholeTabServiceConfigured)

        // Start a whole-tab capture and report it in status.
        let audio = try PipeEndpoint(root: root, role: .audio, browser: "Chrome")
        try sendPipe([
            "type": "start", "version": 1, "independent": true, "mode": "tab",
            "microphone": false, "captureLocal": false,
            "captureId": "tab-app-stop-9", "timelineOriginMs": 1_700_000_000_000,
            "title": "App stop tab", "features": ["source-outcomes-v1"]
        ], to: audio)
        #expect(try receivePipe(audio)["type"]?.string == "started")
        let owner = try #require(await createdIter.next())

        try sendPipe([
            "type": "status", "recording": true, "tabId": 9, "path": NSNull(), "message": "Recording",
            "sessions": [[
                "recording": true, "tabId": 9, "captureId": "tab-app-stop-9", "mode": "tab",
                "pageState": "present", "tracks": 1, "path": NSNull(), "message": "Recording"
            ]]
        ], to: control)
        try await waitForFrame("status")

        // App-side Stop sends control stop command with reason="user" and retains the recording.
        service.stopMeeting(BrowserMeetingKey(peer: peerSnap.id, tabID: 9), captureID: "tab-app-stop-9", userInitiated: true, reason: .user)
        let stopCmd = try receivePipe(control)
        #expect(stopCmd["type"]?.string == "command")
        #expect(stopCmd["action"]?.string == "stop")
        #expect(stopCmd["tabId"]?.int == 9)
        #expect(stopCmd["reason"]?.string == "user")

        try sendPipe(["type": "stop", "captureId": "tab-app-stop-9", "reason": "user"], to: audio)
        #expect(try receivePipe(audio)["type"]?.string == "stopped")
        #expect(owner.snapshot.phase == .saved)
        #expect(owner.snapshot.manifest.events?.last(where: { $0.type == "end" })?.reason == "user")
    }

    @Test func pendingHostStartThenWholeTabStatusThenCallEndedDoesNotStopWholeTab() async throws {
        let root = try tempDir(); defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        let recordsDir = root.appendingPathComponent("records", isDirectory: true)
        try FileManager.default.createDirectory(at: recordsDir, withIntermediateDirectories: true)

        let clock = MonotonicMsClock()
        let latestPeers = Box<[BrowserControlPeerSnapshot]>([])
        let actions = Box<[(BrowserMeetingKey, CallsV2Policy.Action)]>([])
        let createdStream = AsyncStream<OwnedBrowserCapture>.makeStream()
        var createdIter = createdStream.stream.makeAsyncIterator()
        let framesStream = AsyncStream<String?>.makeStream()
        var framesIter = framesStream.stream.makeAsyncIterator()

        func waitForFrame(_ expected: String) async throws {
            while let kind = await framesIter.next() {
                if kind == expected { return }
            }
            Issue.record("Timed out waiting for control frame \(expected)")
        }

        let broker = BrowserAudioBroker(
            make: { title, mic, captureLocal in
                try OwnedBrowserCapture(parent: recordsDir, title: title, microphone: mic, browser: true, captureLocal: captureLocal, managedBrowser: true)
            },
            created: { owner, _ in createdStream.continuation.yield(owner) },
            stopNative: { _, reply in reply(nil) }
        )
        let service = BrowserControlService(
            changed: { peers in latestPeers.set(peers) },
            completed: { _, _ in },
            audio: broker,
            clock: { clock.now() },
            received: { kind in framesStream.continuation.yield(kind) },
            onCallsV2Action: { key, action, _ in actions.mutate { $0.append((key, action)) } }
        )
        try service.start(root: root); defer {
            service.stop()
            createdStream.continuation.finish()
            framesStream.continuation.finish()
        }

        let control = try PipeEndpoint(root: root, role: .control, browser: "Chrome")
        try sendPipe([
            "type": "hello", "version": 1,
            "capabilities": ["independent-sessions-v1", "calls-v2", "whole-tab-service-v1", "multi-stream-v1", "page-state-v1"]
        ], to: control)
        _ = try receivePipe(control) // configure
        try sendPipe(["type": "configured", "capabilities": ["calls-v2", "whole-tab-service-v1"]], to: control)
        try await waitForFrame("configured")
        try sendPipe([
            "type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []
        ], to: control)
        try await waitForFrame("status")
        try sendPipe([
            "type": "meetings",
            "meetings": [["tabId": 7, "title": "Call", "url": "https://meet.example/call", "sourceCount": 1, "heard": true, "callId": "call-1"]]
        ], to: control)
        try await waitForFrame("meetings")

        // 1. Host Start remains pending on tab 7 (CallsV2Policy now tracks tab 7 as recording call-1).
        let peerID = try #require(latestPeers.get().first?.id)
        service.recordMeeting(BrowserMeetingKey(peer: peerID, tabID: 7), microphone: true)
        let pendingStart = try receivePipe(control)
        #expect(pendingStart["type"]?.string == "command")
        #expect(pendingStart["action"]?.string == "start")

        // 2. Popup whole-tab capture starts on tab 7 and appears in status while host Start is still pending.
        let audio = try PipeEndpoint(root: root, role: .audio, browser: "Chrome")
        try sendPipe([
            "type": "start", "version": 1, "independent": true, "mode": "tab",
            "microphone": false, "captureLocal": false,
            "captureId": "tab-popup-7", "timelineOriginMs": 1_700_000_000_000,
            "title": "Whole tab"
        ], to: audio)
        #expect(try receivePipe(audio)["type"]?.string == "started")
        let owner = try #require(await createdIter.next())

        try sendPipe([
            "type": "status", "recording": true, "tabId": 7, "path": NSNull(), "message": "Recording",
            "sessions": [[
                "recording": true, "tabId": 7, "captureId": "tab-popup-7", "mode": "tab",
                "pageState": "present", "tracks": 1, "path": NSNull(), "message": "Recording"
            ]]
        ], to: control)
        try await waitForFrame("status")

        // 3. callEnded arrives for call-1: must NOT send a browser stop command or emit a non-user stop action.
        try sendPipe(["type": "callEnded", "tabId": 7, "callId": "call-1", "reason": "peersClosed"], to: control)
        try await waitForFrame("callEnded")
        clock.advance(by: 15_000)
        service.tickHeartbeats()
        #expect(actions.get().isEmpty, "Non-user policy Stop must be filtered before reaching callbacks or browser")
        #expect(owner.snapshot.phase == .recording)

        // 4. Explicit user Stop STILL reaches the browser as the very first command after the pending Start
        // (proving no callEnded stop command was queued ahead of it on the control pipe).
        service.stopMeeting(BrowserMeetingKey(peer: peerID, tabID: 7), captureID: "tab-popup-7", userInitiated: true, reason: .user)
        let stopCmd = try receivePipe(control)
        #expect(stopCmd["type"]?.string == "command")
        #expect(stopCmd["action"]?.string == "stop")
        #expect(stopCmd["tabId"]?.int == 7)
        #expect(stopCmd["captureId"]?.string == "tab-popup-7")
        #expect(stopCmd["reason"]?.string == "user")

        try sendPipe(["type": "stop", "captureId": "tab-popup-7", "reason": "user"], to: audio)
        #expect(try receivePipe(audio)["type"]?.string == "stopped")
        #expect(owner.snapshot.phase == .saved)
    }

    @Test func wholeTabRefusesNonTabTracksWithoutSourceOutcomesAndContinuesTabPCM() async throws {
        let root = try tempDir(); defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        let recordsDir = root.appendingPathComponent("records", isDirectory: true)
        try FileManager.default.createDirectory(at: recordsDir, withIntermediateDirectories: true)

        let createdStream = AsyncStream<OwnedBrowserCapture>.makeStream()
        var createdIter = createdStream.stream.makeAsyncIterator()
        let framesStream = AsyncStream<String?>.makeStream()
        var framesIter = framesStream.stream.makeAsyncIterator()

        func waitForFrame(_ expected: String) async throws {
            while let kind = await framesIter.next() {
                if kind == expected { return }
            }
            Issue.record("Timed out waiting for control frame \(expected)")
        }

        let broker = BrowserAudioBroker(
            make: { title, mic, captureLocal in
                try OwnedBrowserCapture(parent: recordsDir, title: title, microphone: mic, browser: true, captureLocal: captureLocal, managedBrowser: true)
            },
            created: { owner, _ in createdStream.continuation.yield(owner) },
            stopNative: { _, reply in reply(nil) }
        )
        let service = BrowserControlService(
            changed: { _ in },
            completed: { _, _ in },
            audio: broker,
            received: { kind in framesStream.continuation.yield(kind) }
        )
        try service.start(root: root); defer {
            service.stop()
            createdStream.continuation.finish()
            framesStream.continuation.finish()
        }

        let control = try PipeEndpoint(root: root, role: .control, browser: "Chrome")
        try sendPipe([
            "type": "hello", "version": 1,
            "capabilities": ["independent-sessions-v1", "whole-tab-service-v1", "multi-stream-v1", "page-state-v1"]
        ], to: control)
        _ = try receivePipe(control) // configure
        try sendPipe(["type": "configured", "capabilities": ["whole-tab-service-v1"]], to: control)
        try await waitForFrame("configured")

        // Start a whole-tab capture WITHOUT features (no source-outcomes-v1).
        let audio = try PipeEndpoint(root: root, role: .audio, browser: "Chrome")
        try sendPipe([
            "type": "start", "version": 1, "independent": true, "mode": "tab",
            "microphone": false, "captureLocal": false,
            "captureId": "tab-no-features", "timelineOriginMs": 1_700_000_000_000,
            "title": "Tab without features"
        ], to: audio)
        let started = try receivePipe(audio)
        #expect(started["type"]?.string == "started")
        #expect(started["features"] == nil)
        let owner = try #require(await createdIter.next())

        // Declare valid kind="tab" track and send initial PCM.
        try sendPipe([
            "type": "track", "id": "tab-wire-1", "label": "Tab audio", "kind": "tab",
            "sampleRate": 48_000, "channels": 2
        ], to: audio)
        #expect(try receivePipe(audio)["type"]?.string == "ack")

        let chunkPCM = tone(frames: 4800, channels: 2, sampleRate: 48_000).base64EncodedString()
        for seq in 0..<2 {
            try sendPipe([
                "type": "audio", "id": "tab-wire-1", "sequence": seq, "offsetMs": Double(seq) * 100.0, "pcm": chunkPCM
            ], to: audio)
            #expect(try receivePipe(audio)["type"]?.string == "ack")
        }

        // Refuse every non-tab track kind without closing the audio transport.
        for badKind in ["remote", "local", "media", "microphone", "system", "application"] {
            try sendPipe([
                "type": "track", "id": "bad-\(badKind)", "label": "Bad", "kind": badKind,
                "sampleRate": 48_000, "channels": 1
            ], to: audio)
            let refusal = try receivePipe(audio)
            #expect(refusal["type"]?.string == "error", "Kind \(badKind) must be refused")
            #expect(refusal["code"]?.string == "source")
        }

        // Continued tab PCM after non-tab rejections must still be accepted on the same connection.
        for seq in 2..<5 {
            try sendPipe([
                "type": "audio", "id": "tab-wire-1", "sequence": seq, "offsetMs": Double(seq) * 100.0, "pcm": chunkPCM
            ], to: audio)
            #expect(try receivePipe(audio)["type"]?.string == "ack")
        }

        #expect(owner.snapshot.phase == .recording)
        #expect(owner.snapshot.browserAlive)

        try sendPipe(["type": "stop", "captureId": "tab-no-features", "reason": "user"], to: audio)
        #expect(try receivePipe(audio)["type"]?.string == "stopped")
        #expect(owner.snapshot.phase == .saved)
        let savedTrack = try #require(owner.snapshot.manifest.tracks.first { $0.kind == "tab" })
        #expect(savedTrack.frames == 4800 * 5)
    }
}
