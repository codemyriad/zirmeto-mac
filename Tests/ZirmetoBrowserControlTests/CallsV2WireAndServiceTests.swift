// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
import ZirmetoKit
import ZirmetoLibrary
@testable import ZirmetoBrowserControl

@Suite struct CallsV2WireAndServiceTests {
    private func pcm16Tone(amplitude: Double, sampleRate: Int = 48_000, channels: Int = 1, durationMs: Int) -> Data {
        let frames = (sampleRate * durationMs) / 1000
        var samples = [Int16](repeating: 0, count: frames * channels)
        for i in 0..<frames {
            // 440 Hz sine wave with RMS = amplitude / sqrt(2) -> scale by sqrt(2) so RMS == amplitude
            let v = sin(2.0 * Double.pi * 440.0 * Double(i) / Double(sampleRate)) * amplitude * sqrt(2.0)
            let clamped = max(-1.0, min(1.0, v))
            let s = Int16(clamped * 32767.0).littleEndian
            for c in 0..<channels { samples[i * channels + c] = s }
        }
        return samples.withUnsafeBytes { Data($0) }
    }

    @Test func remoteSpeechDetectorThresholdAndAccumulation() {
        var detector = RemoteSpeechDetector(sampleRate: 48_000, channels: 1)
        // -60 dBFS (below -50 dBFS threshold) for 2 seconds -> never triggers speech.
        let quiet = pcm16Tone(amplitude: pow(10.0, -60.0 / 20.0), durationMs: 2000)
        #expect(detector.feed(pcm16LE: quiet) == 0)
        #expect(!detector.hasSpeech)

        // -45 dBFS (above -50 dBFS threshold) for 600 ms -> not yet 1000 ms.
        let loud600 = pcm16Tone(amplitude: pow(10.0, -45.0 / 20.0), durationMs: 600)
        #expect(detector.feed(pcm16LE: loud600) == 600)
        #expect(!detector.hasSpeech)

        // Another 400 ms at -45 dBFS -> reaches 1000 ms -> speech detected!
        let loud400 = pcm16Tone(amplitude: pow(10.0, -45.0 / 20.0), durationMs: 400)
        #expect(detector.feed(pcm16LE: loud400) == 400)
        #expect(detector.hasSpeech)
    }

    @Test func ownedBrowserCaptureTracksRemoteSpeechAndIgnoresLocal() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("zirmeto-speech-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let capture = try OwnedBrowserCapture(parent: root, title: "Speech test", microphone: true, browser: true, captureLocal: true, managedBrowser: true)
        try capture.browserTrack(id: "local-1", label: "Me", kind: "local", sampleRate: 48_000, channels: 1)
        try capture.browserTrack(id: "remote-1", label: "Alice", kind: "remote", sampleRate: 48_000, channels: 1)

        // Loud local audio for 1.5 s must NOT count as remote speech.
        let loud = pcm16Tone(amplitude: pow(10.0, -30.0 / 20.0), durationMs: 1500)
        try capture.browserAudio(id: "local-1", sequence: 0, offsetMs: 0, pcm: loud)
        #expect(!capture.snapshot.hasRemoteSpeech)

        // Loud remote audio for 1.0 s MUST latch hasRemoteSpeech.
        let remote1s = pcm16Tone(amplitude: pow(10.0, -40.0 / 20.0), durationMs: 1000)
        try capture.browserAudio(id: "remote-1", sequence: 0, offsetMs: 0, pcm: remote1s)
        #expect(capture.snapshot.hasRemoteSpeech)
        try await capture.finish()
    }

    @Test func diagnosticHistory7DayRetentionSafetyCapContentFreeAndPurge() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zirmeto-diag-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("call-diagnostics.json")

        final class Clock: @unchecked Sendable {
            var wallMs: Int64 = 1_700_000_000_000
            var monoMs: Int64 = 1000
        }
        let clock = Clock()
        let history = CallDiagnosticHistory(storageURL: file, wallClockMs: { clock.wallMs }, monotonicClockMs: { clock.monoMs })

        let peer = UUID()
        let recA = UUID()
        let recB = UUID()

        let e1 = history.record(peer: peer, tabID: 42, event: .callStarted, reason: "connected", recordingID: recA)
        #expect(e1.tabAlias == 1, "Never exposes raw tabId 42")
        clock.monoMs += 500
        _ = history.record(peer: peer, tabID: 42, event: .recordingStarted, reason: "auto", recordingID: recA)
        clock.monoMs += 1000
        // Reason sanitization strips free-form URL/title characters.
        let e3 = history.record(peer: peer, tabID: 99, event: .callStarted, reason: "https://secret.example/room?x=1", recordingID: recB)
        #expect(!e3.reason.contains("/") && !e3.reason.contains(":") && !e3.reason.contains("?"))
        #expect(e3.tabAlias == 2)

        // Purge recording A removes only A's entries and keeps B's.
        history.purge(recordingID: recA)
        #expect(history.snapshot().count == 1)
        #expect(history.snapshot().first?.recordingID == recB)

        // Persistence across reload.
        history.flush()
        let reloaded = CallDiagnosticHistory(storageURL: file, wallClockMs: { clock.wallMs }, monotonicClockMs: { clock.monoMs })
        #expect(reloaded.snapshot().count == 1)
        let copyText = reloaded.formatForCopyDetails(recordingID: recB)
        #expect(copyText.contains("tab#2") && copyText.contains("callStarted"))

        // Advance past 7 days -> old entries pruned automatically.
        clock.wallMs += CallDiagnosticHistory.retentionMs + 1
        #expect(reloaded.snapshot().isEmpty)
    }

    @Test func registryParsesCallsV2WireMessagesAndRejectsLegacyDualStart() throws {
        var registry = BrowserControlRegistry()
        let peer = UUID()
        try registry.connect(.init(id: peer, role: .control, browser: "Chrome"))

        try registry.receive(try JSONSerialization.data(withJSONObject: [
            "type": "hello", "version": 1,
            "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]
        ]), from: peer)
        #expect(registry.snapshots.first?.supportsCallsV2 == true)
        #expect(registry.snapshots.first?.callsV2Configured == false)

        try registry.receive(try JSONSerialization.data(withJSONObject: [
            "type": "configured", "capabilities": ["calls-v2"]
        ]), from: peer)
        #expect(registry.snapshots.first?.callsV2Configured == true)

        // Health with `unavailable` state is accepted and never produces reloadTabs.
        try registry.receive(try JSONSerialization.data(withJSONObject: [
            "type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": [],
            "browserHealth": [
                "worker": "ready", "nativeControl": "connected", "extensionVersion": "0.2.47", "extensionInstance": "inst-1",
                "state": "unavailable", "tabs": [["tabId": 5, "state": "unavailable", "hookSeen": false, "relayAlive": false]]
            ]
        ]), from: peer)
        let snap = try #require(registry.snapshots.first)
        #expect(snap.browserHealth?.state == .unavailable)
        #expect(snap.reloadTabs.isEmpty)
        #expect(!snap.automaticUnverified)

        // Pushed callStarted & callEnded events.
        try registry.receive(try JSONSerialization.data(withJSONObject: [
            "type": "callStarted", "tabId": 5, "callId": "call-xyz"
        ]), from: peer)
        try registry.receive(try JSONSerialization.data(withJSONObject: [
            "type": "callEnded", "tabId": 5, "callId": "call-xyz", "reason": "peersClosed"
        ]), from: peer)
        let events = registry.drainEvents()
        #expect(events == [
            .callStarted(key: .init(peer: peer, tabID: 5), callID: "call-xyz"),
            .callEnded(key: .init(peer: peer, tabID: 5), callID: "call-xyz", reason: .peersClosed)
        ])

        // calls-v2 meetings row with service, hook, callId.
        try registry.receive(try JSONSerialization.data(withJSONObject: [
            "type": "meetings", "meetings": [[
                "tabId": 5, "title": "Standup", "url": "https://meet.google.com/abc-defg-hij",
                "sourceCount": 1, "heard": true, "service": "Google Meet", "hook": "ready", "callId": "call-2"
            ]]
        ]), from: peer)
        let meeting = try #require(registry.snapshots.first?.meetings.first)
        #expect(meeting.service == "Google Meet")
        #expect(meeting.hook == "ready")
        #expect(meeting.callID == "call-2")

        // calls-v2 popup recordRequest (valid).
        _ = registry.drainEvents()
        try registry.receive(try JSONSerialization.data(withJSONObject: [
            "type": "recordRequest", "requestId": "popup-1", "action": "start", "tabId": 5, "callId": "call-2"
        ]), from: peer)
        #expect(registry.drainEvents() == [
            .recordRequest(.init(requestID: "popup-1", key: .init(peer: peer, tabID: 5), action: .start(callID: "call-2")))
        ])

        // Legacy dual Start shape (mixing title/url/callGeneration) is rejected under greenfield calls-v2.
        #expect(throws: BrowserControlStateError.self) {
            try registry.receive(try JSONSerialization.data(withJSONObject: [
                "type": "recordRequest", "requestId": "popup-bad", "action": "start", "tabId": 5, "title": "Old", "url": "https://meet.google.com/abc"
            ]), from: peer)
        }
    }

    @Test func serviceNegotiatesCallsV2AndPushesStartStopOverPipe() throws {
        let root = URL(fileURLWithPath: "/private/tmp/c2-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        let diagnostics = CallDiagnosticHistory(storageURL: nil)
        let service = BrowserControlService(
            changed: { _ in },
            completed: { _, _ in },
            diagnostics: diagnostics
        )
        try service.start(root: root)
        defer { service.stop() }
        service.setAutoRecord(true, microphone: true)

        let client = try PipeEndpoint(root: root, role: .control, browser: "Chrome")
        let send: ([String: Any]) throws -> Void = { obj in
            try client.send(try JSONSerialization.data(withJSONObject: obj))
        }
        let read: () throws -> JSON = {
            let data = try #require(try client.receive(deadline: DispatchTime.now().uptimeNanoseconds + 3_000_000_000))
            return try JSONParser.parse(data)
        }

        try send(["type": "hello", "version": 1, "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]])
        let configure = try read()
        #expect(configure["type"]?.string == "configure")
        #expect(configure["capabilities"]?.array == [.string("calls-v2")])

        try send(["type": "configured", "capabilities": ["calls-v2"]])
        try send(["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])

        // Pushed callStarted triggers automatic Start immediately!
        try send(["type": "callStarted", "tabId": 9, "callId": "call-live-1"])
        let startCmd = try read()
        #expect(startCmd["type"]?.string == "command")
        #expect(startCmd["action"]?.string == "start")
        #expect(startCmd["tabId"]?.int == 9)

        // Pushed callEnded (peersClosed) triggers Stop with reason callEnded!
        try send(["type": "callEnded", "tabId": 9, "callId": "call-live-1", "reason": "peersClosed"])
        let stopCmd = try read()
        #expect(stopCmd["type"]?.string == "command")
        #expect(stopCmd["action"]?.string == "stop")
        #expect(stopCmd["tabId"]?.int == 9)
        #expect(stopCmd["reason"]?.string == "callEnded")

        // Diagnostic history recorded content-free transitions.
        let events = diagnostics.snapshot().map(\.event)
        #expect(events.contains(.callStarted))
        #expect(events.contains(.recordingStarted))
        #expect(events.contains(.callEnded))
        #expect(events.contains(.recordingStopped))
    }

    @Test func twoSimultaneousProfilesInSameBrowserAndReplacementConnection() throws {
        let root = URL(fileURLWithPath: "/private/tmp/c2-prof-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        let received = DispatchSemaphore(value: 0)
        final class ActionLog: @unchecked Sendable {
            let lock = NSLock()
            var items: [(BrowserMeetingKey, CallsV2Policy.Action)] = []
        }
        let actionLog = ActionLog()
        let service = BrowserControlService(
            changed: { _ in },
            completed: { _, _ in },
            received: { _ in received.signal() },
            requireCallsV2: true,
            diagnostics: CallDiagnosticHistory(storageURL: nil),
            onCallsV2Action: { key, action, _ in actionLog.lock.withLock { actionLog.items.append((key, action)) } }
        )
        try service.start(root: root)
        defer { service.stop() }
        service.setAutoRecord(true, microphone: true)

        let sharedBrowser = BrowserInstance(pid: 4242, startSeconds: 1_700_000_000)

        func send(_ client: PipeEndpoint, _ obj: [String: Any]) throws {
            try client.send(try JSONSerialization.data(withJSONObject: obj))
        }
        func read(_ client: PipeEndpoint) throws -> JSON {
            let raw = try client.receive(deadline: DispatchTime.now().uptimeNanoseconds + 3_000_000_000)
            guard let data = raw else { throw BrowserIPCError.closed }
            return try JSONParser.parse(data)
        }
        func waitFrame() {
            #expect(received.wait(timeout: .now() + 3) == .success)
        }

        // Profile A connects.
        var profileA: PipeEndpoint? = try PipeEndpoint(root: root, role: .control, browser: "Chrome", browserInstance: sharedBrowser)
        try send(profileA!, ["type": "hello", "version": 1, "extensionInstance": "profile-a", "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]])
        #expect(try read(profileA!)["type"]?.string == "configure")
        waitFrame()
        try send(profileA!, ["type": "configured", "capabilities": ["calls-v2"]])
        waitFrame()
        try send(profileA!, ["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])
        waitFrame()

        // Profile B connects in the SAME browser process with a distinct extensionInstance.
        let profileB = try PipeEndpoint(root: root, role: .control, browser: "Chrome", browserInstance: sharedBrowser)
        try send(profileB, ["type": "hello", "version": 1, "extensionInstance": "profile-b", "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]])
        #expect(try read(profileB)["type"]?.string == "configure")
        waitFrame()
        try send(profileB, ["type": "configured", "capabilities": ["calls-v2"]])
        waitFrame()
        try send(profileB, ["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])
        waitFrame()

        // Profile A starts a call on tab 10.
        try send(profileA!, ["type": "callStarted", "tabId": 10, "callId": "call-a-1"])
        let startA = try read(profileA!)
        #expect(startA["action"]?.string == "start")
        #expect(startA["tabId"]?.int == 10)
        waitFrame()

        // Profile B reports its own meetings inventory (tab 20 only, no tab 10).
        // Must NOT remove Profile A's policy state or dispatch a Stop to Profile B or A.
        try send(profileB, ["type": "meetings", "meetings": [[
            "tabId": 20, "title": "Profile B Idle", "url": "https://meet.google.com/bbb-bbbb-bbb",
            "sourceCount": 0, "heard": false, "service": "Google Meet", "hook": "ready"
        ]]])
        waitFrame()
        let stopsAfterProfileB = actionLog.lock.withLock {
            actionLog.items.filter { if case .stop = $0.1 { return true }; return false }
        }
        #expect(stopsAfterProfileB.isEmpty, "Profile B's inventory must never stop Profile A's recording")

        // Profile A disconnects and a replacement connection (Profile A2) reconnects with the same extensionInstance.
        profileA?.stop()
        profileA = nil
        let profileA2 = try PipeEndpoint(root: root, role: .control, browser: "Chrome", browserInstance: sharedBrowser)
        try send(profileA2, ["type": "hello", "version": 1, "extensionInstance": "profile-a", "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]])
        #expect(try read(profileA2)["type"]?.string == "configure")
        waitFrame()
        try send(profileA2, ["type": "configured", "capabilities": ["calls-v2"]])
        waitFrame()
        try send(profileA2, ["type": "status", "recording": true, "tabId": 10, "path": NSNull(), "message": "Recording", "sessions": [[
            "tabId": 10, "recording": true, "path": NSNull(), "message": "Recording", "captureId": "cap-a-1"
        ]]])
        waitFrame()

        // Hangup on Profile A2 MUST still be recognized by the retained policy and emit Stop.
        try send(profileA2, ["type": "callEnded", "tabId": 10, "callId": "call-a-1", "reason": "peersClosed"])
        let stopA2 = try read(profileA2)
        #expect(stopA2["action"]?.string == "stop")
        #expect(stopA2["tabId"]?.int == 10)
        #expect(stopA2["reason"]?.string == "callEnded")
        waitFrame()
    }

    @Test func autoRecordReconcilesMeetingsBeforeStatusAndWhenPreferenceEnabled() throws {
        let root = URL(fileURLWithPath: "/private/tmp/c2-auto-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        let received = DispatchSemaphore(value: 0)
        final class StartLog: @unchecked Sendable {
            let lock = NSLock()
            var startedTabs: [Int] = []
        }
        let startLog = StartLog()
        let service = BrowserControlService(
            changed: { _ in },
            completed: { _, _ in },
            received: { _ in received.signal() },
            requireCallsV2: true,
            diagnostics: CallDiagnosticHistory(storageURL: nil),
            onCallsV2Action: { _, action, _ in
                if case let .start(tabId, _, _, _) = action {
                    startLog.lock.withLock { startLog.startedTabs.append(tabId) }
                }
            }
        )
        try service.start(root: root)
        defer { service.stop() }
        service.setAutoRecord(true, microphone: true)

        func send(_ client: PipeEndpoint, _ obj: [String: Any]) throws {
            try client.send(try JSONSerialization.data(withJSONObject: obj))
        }
        func read(_ client: PipeEndpoint) throws -> JSON {
            let raw = try client.receive(deadline: DispatchTime.now().uptimeNanoseconds + 3_000_000_000)
            guard let data = raw else { throw BrowserIPCError.closed }
            return try JSONParser.parse(data)
        }
        func waitFrame() {
            #expect(received.wait(timeout: .now() + 3) == .success)
        }

        // Part A: Extension's actual startup order sends `meetings` BEFORE `status`.
        var client1: PipeEndpoint? = try PipeEndpoint(root: root, role: .control, browser: "Chrome")
        try send(client1!, ["type": "hello", "version": 1, "extensionInstance": "inst-a", "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]])
        #expect(try read(client1!)["type"]?.string == "configure")
        waitFrame()
        try send(client1!, ["type": "configured", "capabilities": ["calls-v2"]])
        waitFrame()
        try send(client1!, ["type": "meetings", "meetings": [[
            "tabId": 7, "title": "Standup", "url": "https://meet.google.com/aaa-aaaa-aaa",
            "sourceCount": 1, "heard": true, "service": "Google Meet", "hook": "ready", "callId": "call-pre-status"
        ]]])
        waitFrame()
        // Now send `status` — retained calls-v2 inventory must immediately trigger automatic Start.
        try send(client1!, ["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])
        let start1 = try read(client1!)
        #expect(start1["action"]?.string == "start")
        #expect(start1["tabId"]?.int == 7)
        waitFrame()
        client1?.stop()
        client1 = nil

        // Part B: Enabling automatic recording during an already-connected call.
        service.setAutoRecord(false, microphone: true)
        let client2 = try PipeEndpoint(root: root, role: .control, browser: "Chrome")
        try send(client2, ["type": "hello", "version": 1, "extensionInstance": "inst-b", "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]])
        #expect(try read(client2)["type"]?.string == "configure")
        waitFrame()
        try send(client2, ["type": "configured", "capabilities": ["calls-v2"]])
        waitFrame()
        try send(client2, ["type": "meetings", "meetings": [[
            "tabId": 8, "title": "Design Sync", "url": "https://meet.google.com/ccc-cccc-ccc",
            "sourceCount": 1, "heard": true, "service": "Google Meet", "hook": "ready", "callId": "call-existing"
        ]]])
        waitFrame()
        try send(client2, ["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])
        waitFrame()
        #expect(startLog.lock.withLock { !startLog.startedTabs.contains(8) })

        // Toggle autoRecord ON while the call is already active -> must start immediately.
        service.setAutoRecord(true, microphone: true)
        let start2 = try read(client2)
        #expect(start2["action"]?.string == "start")
        #expect(start2["tabId"]?.int == 8)
    }

    @Test func finalRemoteSpeechAndUserStopCancelAutomaticDiscardWhileExplicitDiscardTrashes() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/c2-disc-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        final class Clock: @unchecked Sendable { var ms: UInt64 = 10_000 }
        let clock = Clock()
        let (discardStream, discardContinuation) = AsyncStream<Void>.makeStream()
        final class DiscardBox: @unchecked Sendable {
            let lock = NSLock()
            var state = CallsV2DiscardState()
        }
        let box = DiscardBox()

        let service = BrowserControlService(
            changed: { _ in },
            completed: { _, _ in },
            clock: { clock.ms },
            requireCallsV2: true,
            diagnostics: CallDiagnosticHistory(storageURL: nil),
            onCallsV2Action: { _, action, _ in
                if case .discard = action {
                    box.lock.withLock { box.state.markAutomaticDiscard(hasRemoteSpeech: false) }
                    discardContinuation.yield(())
                }
            }
        )
        try service.start(root: root)
        defer { service.stop() }
        service.setAutoRecord(true, microphone: true)

        let client = try PipeEndpoint(root: root, role: .control, browser: "Chrome")
        func send(_ obj: [String: Any]) throws {
            try client.send(try JSONSerialization.data(withJSONObject: obj))
        }
        func read() throws -> JSON {
            let raw = try client.receive(deadline: DispatchTime.now().uptimeNanoseconds + 3_000_000_000)
            guard let data = raw else { throw BrowserIPCError.closed }
            return try JSONParser.parse(data)
        }

        try send(["type": "hello", "version": 1, "extensionInstance": "inst-disc", "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]])
        #expect(try read()["type"]?.string == "configure")
        try send(["type": "configured", "capabilities": ["calls-v2"]])
        try send(["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])

        // Ordering A: callEnded fires .discard BEFORE buffered remote PCM finishes arriving.
        let capture = try OwnedBrowserCapture(parent: root, title: "Drain Speech", microphone: true, browser: true, captureLocal: true, managedBrowser: true)
        try capture.browserTrack(id: "remote-1", label: "Alice", kind: "remote", sampleRate: 48_000, channels: 1)

        try send(["type": "callStarted", "tabId": 11, "callId": "call-short-1"])
        #expect(try read()["action"]?.string == "start")

        clock.ms += 5_000
        try send(["type": "callEnded", "tabId": 11, "callId": "call-short-1", "reason": "peersClosed"])
        #expect(try read()["action"]?.string == "stop")
        var discardIter = discardStream.makeAsyncIterator()
        #expect(await discardIter.next() != nil)

        // Buffered remote PCM finishes arriving during drain, latching hasRemoteSpeech == true.
        let remote1s = pcm16Tone(amplitude: pow(10.0, -40.0 / 20.0), durationMs: 1000)
        try capture.browserAudio(id: "remote-1", sequence: 0, offsetMs: 0, pcm: remote1s)
        try await capture.finish()
        let finalSnapshot = capture.snapshot
        #expect(finalSnapshot.hasRemoteSpeech)
        let shouldTrashAfterSpeech = box.lock.withLock { box.state.shouldTrashOnSave(finalHasRemoteSpeech: finalSnapshot.hasRemoteSpeech) }
        #expect(!shouldTrashAfterSpeech, "Final remote speech must cancel automatic false-start discard")

        // Ordering B: User clicks Stop during draining after automatic .discard (even with no remote speech).
        var userStopState = CallsV2DiscardState()
        userStopState.markAutomaticDiscard(hasRemoteSpeech: false)
        userStopState.markUserStop()
        #expect(!userStopState.shouldTrashOnSave(finalHasRemoteSpeech: false), "User Stop during drain must cancel automatic discard")

        // Ordering C: Explicit User Discard must still trash even when remote speech is present and Stop ran.
        var explicitDiscardState = CallsV2DiscardState()
        explicitDiscardState.markUserDiscard()
        explicitDiscardState.markUserStop()
        #expect(explicitDiscardState.shouldTrashOnSave(finalHasRemoteSpeech: true), "Explicit user Discard must always trash")

        // Ordering D: Short false start with no remote speech and no user Stop still trashes.
        var falseStartState = CallsV2DiscardState()
        falseStartState.markAutomaticDiscard(hasRemoteSpeech: false)
        #expect(falseStartState.shouldTrashOnSave(finalHasRemoteSpeech: false))
    }

    @Test func recordingDiagnosticAssociationCoversReloadReconnectTerminationAndPurge() throws {
        let root = URL(fileURLWithPath: "/private/tmp/c2-diag-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        final class Clock: @unchecked Sendable {
            var wallMs: Int64 = 1_700_000_000_000
            var monoMs: Int64 = 10_000
        }
        let clock = Clock()
        let diagnostics = CallDiagnosticHistory(storageURL: nil, wallClockMs: { clock.wallMs }, monotonicClockMs: { clock.monoMs })
        let received = DispatchSemaphore(value: 0)
        let disconnected = DispatchSemaphore(value: 0)
        final class PeerBox: @unchecked Sendable {
            let lock = NSLock()
            var latestPeer: UUID?
            var seenPeer = false
        }
        let peerBox = PeerBox()
        let service = BrowserControlService(
            changed: { snaps in
                let becameEmpty = peerBox.lock.withLock { () -> Bool in
                    if let last = snaps.last?.id {
                        peerBox.latestPeer = last
                        peerBox.seenPeer = true
                        return false
                    }
                    if peerBox.seenPeer {
                        peerBox.seenPeer = false
                        return true
                    }
                    return false
                }
                if becameEmpty { disconnected.signal() }
            },
            completed: { _, _ in },
            clock: { UInt64(clock.monoMs) },
            received: { _ in received.signal() },
            requireCallsV2: true,
            diagnostics: diagnostics
        )
        try service.start(root: root)
        defer { service.stop() }
        service.setAutoRecord(true, microphone: true)

        let sharedBrowser = BrowserInstance(pid: 5151, startSeconds: 1_700_000_000)
        func send(_ client: PipeEndpoint, _ obj: [String: Any]) throws {
            try client.send(try JSONSerialization.data(withJSONObject: obj))
        }
        func read(_ client: PipeEndpoint) throws -> JSON {
            let raw = try client.receive(deadline: DispatchTime.now().uptimeNanoseconds + 3_000_000_000)
            guard let data = raw else { throw BrowserIPCError.closed }
            return try JSONParser.parse(data)
        }
        func waitFrame() {
            #expect(received.wait(timeout: .now() + 3) == .success)
        }

        var client1: PipeEndpoint? = try PipeEndpoint(root: root, role: .control, browser: "Chrome", browserInstance: sharedBrowser)
        try send(client1!, ["type": "hello", "version": 1, "extensionInstance": "ext-diag", "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]])
        #expect(try read(client1!)["type"]?.string == "configure")
        waitFrame()
        try send(client1!, ["type": "configured", "capabilities": ["calls-v2"]])
        waitFrame()
        try send(client1!, ["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])
        waitFrame()

        // Start call before capture key binding (recordingID is nil at first).
        try send(client1!, ["type": "callStarted", "tabId": 12, "callId": "call-d-1"])
        #expect(try read(client1!)["action"]?.string == "start")
        waitFrame()

        // Delayed association (as happens when capture creation precedes key binding).
        let peer1 = try #require(peerBox.lock.withLock { peerBox.latestPeer })
        let recordingID = UUID()
        service.associateRecording(recordingID, key: BrowserMeetingKey(peer: peer1, tabID: 12), sinceMonotonicMs: 0)

        // Reload hold on client1.
        clock.monoMs += 1_000
        try send(client1!, ["type": "callEnded", "tabId": 12, "callId": "call-d-1", "reason": "reloaded"])
        waitFrame()

        // Reconnect as client2 after client1 has fully disconnected; continue call, then hang up.
        client1?.stop()
        client1 = nil
        #expect(disconnected.wait(timeout: .now() + 3) == .success)
        let client2 = try PipeEndpoint(root: root, role: .control, browser: "Chrome", browserInstance: sharedBrowser)
        try send(client2, ["type": "hello", "version": 1, "extensionInstance": "ext-diag", "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]])
        #expect(try read(client2)["type"]?.string == "configure")
        waitFrame()
        try send(client2, ["type": "configured", "capabilities": ["calls-v2"]])
        waitFrame()
        try send(client2, ["type": "status", "recording": true, "tabId": 12, "path": NSNull(), "message": "Recording", "sessions": [[
            "tabId": 12, "recording": true, "path": NSNull(), "message": "Recording", "captureId": "cap-d-1"
        ]]])
        waitFrame()

        clock.monoMs += 1_000
        try send(client2, ["type": "callStarted", "tabId": 12, "callId": "call-d-2"])
        waitFrame()

        clock.monoMs += 1_000
        try send(client2, ["type": "callEnded", "tabId": 12, "callId": "call-d-2", "reason": "peersClosed"])
        #expect(try read(client2)["action"]?.string == "stop")
        waitFrame()

        let entries = diagnostics.snapshot()
        let recordedEvents = Set(entries.map(\.event))
        #expect(recordedEvents.contains(.callStarted))
        #expect(recordedEvents.contains(.recordingStarted))
        #expect(recordedEvents.contains(.reloadHeld))
        #expect(recordedEvents.contains(.reloadContinued))
        #expect(recordedEvents.contains(.callEnded))
        #expect(recordedEvents.contains(.recordingStopped))
        #expect(recordedEvents.contains(.discarded))
        #expect(entries.allSatisfy { $0.recordingID == recordingID }, "Every lifecycle event must be associated with recordingID")

        diagnostics.purge(recordingID: recordingID)
        #expect(diagnostics.snapshot().isEmpty)
        #expect(diagnostics.formatForCopyDetails(recordingID: recordingID).isEmpty)
    }

    @Test func concurrentPersistenceDoesNotResurrectPurgedDiagnostics() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zirmeto-diag-race-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("call-diagnostics.json")

        let history = CallDiagnosticHistory(storageURL: file, wallClockMs: { 1_700_000_000_000 }, monotonicClockMs: { 1000 })
        let recID = UUID()
        let peer = UUID()

        let recordPaused = DispatchSemaphore(value: 0)
        let resumeRecord = DispatchSemaphore(value: 0)
        history.beforePersistEnqueue = { revision in
            if revision == 1 {
                recordPaused.signal()
                _ = resumeRecord.wait(timeout: .now() + 5)
            }
        }

        let recordDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            _ = history.record(peer: peer, tabID: 42, event: .callStarted, reason: "connected", recordingID: recID)
            recordDone.signal()
        }

        // Wait until record() captured revision 1 and released the lock, then purge (revision 2) and flush.
        #expect(recordPaused.wait(timeout: .now() + 3) == .success)
        history.purge(recordingID: recID)
        history.flush()

        // Release the stale revision 1 write and flush again.
        resumeRecord.signal()
        #expect(recordDone.wait(timeout: .now() + 3) == .success)
        history.flush()

        // Reloading from disk must NOT resurrect the purged entry.
        let reloaded = CallDiagnosticHistory(storageURL: file, wallClockMs: { 1_700_000_000_000 }, monotonicClockMs: { 1000 })
        #expect(reloaded.snapshot().isEmpty)
    }

    @Test func userStopBeforeHangupRetainsCallAssociationThroughTerminationAndPurge() throws {
        let root = URL(fileURLWithPath: "/private/tmp/c2-stop-diag-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        final class Clock: @unchecked Sendable {
            var wallMs: Int64 = 1_700_000_000_000
            var monoMs: Int64 = 10_000
        }
        let clock = Clock()
        let diagnostics = CallDiagnosticHistory(storageURL: nil, wallClockMs: { clock.wallMs }, monotonicClockMs: { clock.monoMs })
        let received = DispatchSemaphore(value: 0)
        final class PeerBox: @unchecked Sendable {
            let lock = NSLock()
            var latestPeer: UUID?
        }
        let peerBox = PeerBox()
        let service = BrowserControlService(
            changed: { snaps in
                if let last = snaps.last?.id {
                    peerBox.lock.withLock { peerBox.latestPeer = last }
                }
            },
            completed: { _, _ in },
            clock: { UInt64(clock.monoMs) },
            received: { _ in received.signal() },
            requireCallsV2: true,
            diagnostics: diagnostics
        )
        try service.start(root: root)
        defer { service.stop() }
        service.setAutoRecord(true, microphone: true)

        let client = try PipeEndpoint(root: root, role: .control, browser: "Chrome")
        func send(_ obj: [String: Any]) throws {
            try client.send(try JSONSerialization.data(withJSONObject: obj))
        }
        func read() throws -> JSON {
            let raw = try client.receive(deadline: DispatchTime.now().uptimeNanoseconds + 3_000_000_000)
            guard let data = raw else { throw BrowserIPCError.closed }
            return try JSONParser.parse(data)
        }
        func waitFrame() {
            #expect(received.wait(timeout: .now() + 3) == .success)
        }

        try send(["type": "hello", "version": 1, "extensionInstance": "ext-stop-diag", "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]])
        #expect(try read()["type"]?.string == "configure")
        waitFrame()
        try send(["type": "configured", "capabilities": ["calls-v2"]])
        waitFrame()
        try send(["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])
        waitFrame()

        try send(["type": "callStarted", "tabId": 14, "callId": "call-stop-1"])
        let startCmd1 = try read()
        #expect(startCmd1["action"]?.string == "start")
        let startReqID1 = try #require(startCmd1["requestId"]?.string)
        waitFrame()
        try send([
            "type": "result", "requestId": startReqID1, "ok": true,
            "status": [
                "type": "status", "recording": true, "tabId": 14, "path": NSNull(), "message": "Recording",
                "sessions": [["tabId": 14, "recording": true, "path": NSNull(), "message": "Recording", "captureId": "cap-stop-1"]]
            ]
        ])
        waitFrame()

        let peerID = try #require(peerBox.lock.withLock { peerBox.latestPeer })
        let key = BrowserMeetingKey(peer: peerID, tabID: 14)
        let recordingID = UUID()
        let otherRecordingID = UUID()
        service.associateRecording(recordingID, key: key, sinceMonotonicMs: 0)

        // User stops recording before hanging up, then capture retires and clears active association.
        clock.monoMs += 1_000
        service.stopMeeting(key, captureID: "cap-stop-1", userInitiated: true, reason: .user, recordingID: recordingID)
        let stopCmd1 = try read()
        #expect(stopCmd1["action"]?.string == "stop")
        let stopReqID1 = try #require(stopCmd1["requestId"]?.string)
        try send([
            "type": "result", "requestId": stopReqID1, "ok": true,
            "status": ["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []]
        ])
        waitFrame()
        service.clearRecordingAssociation(recordingID, key: key)

        // User hangs up later -> callEnded must still be associated with recordingID.
        clock.monoMs += 2_000
        try send(["type": "callEnded", "tabId": 14, "callId": "call-stop-1", "reason": "peersClosed"])
        waitFrame()

        let entries = diagnostics.snapshot()
        let events = Set(entries.map(\.event))
        #expect(events.contains(.callStarted))
        #expect(events.contains(.recordingStarted))
        #expect(events.contains(.recordingStopped))
        #expect(events.contains(.callEnded))
        #expect(entries.allSatisfy { $0.recordingID == recordingID }, "Post-Stop callEnded must retain recordingID")
        #expect(diagnostics.formatForCopyDetails(recordingID: otherRecordingID).isEmpty, "Unrelated recording Copy details must not include stopped call entries")

        // Deleting the recording purges every entry, including post-Stop callEnded.
        diagnostics.purge(recordingID: recordingID)
        #expect(diagnostics.snapshot().isEmpty)
        #expect(diagnostics.formatForCopyDetails(recordingID: recordingID).isEmpty)

        // A new call on the same tab starts fresh without inheriting the old recordingID.
        clock.monoMs += 1_000
        try send(["type": "callStarted", "tabId": 14, "callId": "call-stop-2"])
        #expect(try read()["action"]?.string == "start")
        waitFrame()
        let nextEntries = diagnostics.snapshot()
        #expect(!nextEntries.isEmpty)
        #expect(nextEntries.allSatisfy { $0.recordingID == nil })
    }

    @Test func userDiscardBeforeHangupPurgesAndSuppressesTrailingDiagnostics() throws {
        let root = URL(fileURLWithPath: "/private/tmp/c2-disc-diag-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        final class Clock: @unchecked Sendable {
            var wallMs: Int64 = 1_700_000_000_000
            var monoMs: Int64 = 10_000
        }
        let clock = Clock()
        let diagnostics = CallDiagnosticHistory(storageURL: nil, wallClockMs: { clock.wallMs }, monotonicClockMs: { clock.monoMs })
        let received = DispatchSemaphore(value: 0)
        final class PeerBox: @unchecked Sendable {
            let lock = NSLock()
            var latestPeer: UUID?
        }
        let peerBox = PeerBox()
        let service = BrowserControlService(
            changed: { snaps in
                if let last = snaps.last?.id {
                    peerBox.lock.withLock { peerBox.latestPeer = last }
                }
            },
            completed: { _, _ in },
            clock: { UInt64(clock.monoMs) },
            received: { _ in received.signal() },
            requireCallsV2: true,
            diagnostics: diagnostics
        )
        try service.start(root: root)
        defer { service.stop() }
        service.setAutoRecord(true, microphone: true)

        let client = try PipeEndpoint(root: root, role: .control, browser: "Chrome")
        func send(_ obj: [String: Any]) throws {
            try client.send(try JSONSerialization.data(withJSONObject: obj))
        }
        func read() throws -> JSON {
            let raw = try client.receive(deadline: DispatchTime.now().uptimeNanoseconds + 3_000_000_000)
            guard let data = raw else { throw BrowserIPCError.closed }
            return try JSONParser.parse(data)
        }
        func waitFrame() {
            #expect(received.wait(timeout: .now() + 3) == .success)
        }

        try send(["type": "hello", "version": 1, "extensionInstance": "ext-disc-diag", "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]])
        #expect(try read()["type"]?.string == "configure")
        waitFrame()
        try send(["type": "configured", "capabilities": ["calls-v2"]])
        waitFrame()
        try send(["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])
        waitFrame()

        try send(["type": "callStarted", "tabId": 15, "callId": "call-disc-1"])
        let startCmd1 = try read()
        #expect(startCmd1["action"]?.string == "start")
        let startReqID1 = try #require(startCmd1["requestId"]?.string)
        waitFrame()
        try send([
            "type": "result", "requestId": startReqID1, "ok": true,
            "status": [
                "type": "status", "recording": true, "tabId": 15, "path": NSNull(), "message": "Recording",
                "sessions": [["tabId": 15, "recording": true, "path": NSNull(), "message": "Recording", "captureId": "cap-disc-1"]]
            ]
        ])
        waitFrame()

        let peerID = try #require(peerBox.lock.withLock { peerBox.latestPeer })
        let key = BrowserMeetingKey(peer: peerID, tabID: 15)
        let recordingID = UUID()
        let otherRecordingID = UUID()
        service.associateRecording(recordingID, key: key, sinceMonotonicMs: 0)

        // User discards recording before hanging up (mirrors CaptureCollection.discard calling discardMeeting then stopMeeting).
        clock.monoMs += 1_000
        service.discardMeeting(key, captureID: "cap-disc-1", recordingID: recordingID)
        let stopCmd1 = try read()
        #expect(stopCmd1["action"]?.string == "stop")
        let stopReqID1 = try #require(stopCmd1["requestId"]?.string)
        service.stopMeeting(key, captureID: "cap-disc-1", userInitiated: true, reason: .user, recordingID: recordingID)
        try send([
            "type": "result", "requestId": stopReqID1, "ok": true,
            "status": ["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []]
        ])
        waitFrame()
        service.clearRecordingAssociation(recordingID, key: key)

        // User hangs up later -> trailing callEnded must be suppressed completely.
        clock.monoMs += 2_000
        try send(["type": "callEnded", "tabId": 15, "callId": "call-disc-1", "reason": "peersClosed"])
        waitFrame()

        #expect(diagnostics.snapshot().isEmpty, "Discarded call must purge prior entries and suppress follow-up stop/callEnded")
        #expect(diagnostics.formatForCopyDetails(recordingID: otherRecordingID).isEmpty)

        // A new call on the same tab is not suppressed by the earlier call's discard.
        clock.monoMs += 1_000
        try send(["type": "callStarted", "tabId": 15, "callId": "call-disc-2"])
        #expect(try read()["action"]?.string == "start")
        waitFrame()
        let nextEvents = Set(diagnostics.snapshot().map(\.event))
        #expect(nextEvents.contains(.callStarted))
        #expect(nextEvents.contains(.recordingStarted))
    }

    @Test func nativeOthersFallbackSpeechPreventsFalseStartDiscardThroughFinalization() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("zirmeto-fallback-speech-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        final class SpeechFlag: @unchecked Sendable {
            let lock = NSLock()
            var sawSpeechNotification = false
        }
        let flag = SpeechFlag()
        let capture = try OwnedBrowserCapture(
            parent: root,
            title: "Fallback Speech",
            microphone: true,
            browser: true,
            captureLocal: false,
            managedBrowser: true,
            changed: { snapshot in
                if snapshot.hasRemoteSpeech {
                    flag.lock.withLock { flag.sawSpeechNotification = true }
                }
            }
        )

        // Browser capture fails early before any browser remote audio arrives.
        try capture.browserLost(atMs: 500, transportAlive: false)

        // Loud native microphone (.me) audio must NEVER count as remote speech.
        let meWriter = capture.nativeWriter(side: .me)
        try meWriter.addTrack(id: "mic-1", label: "Mic", kind: "microphone", sampleRate: 48_000, channels: 1)
        let loud1500 = pcm16Tone(amplitude: pow(10.0, -30.0 / 20.0), durationMs: 1500)
        try meWriter.appendNative(id: "mic-1", pcm: loud1500, offsetMs: 600)
        #expect(!capture.snapshot.hasRemoteSpeech)

        // Quiet (-60 dBFS) native system fallback (.others) must NOT count as remote speech.
        let sysWriter = capture.nativeWriter(side: .others)
        try sysWriter.addTrack(id: "sys-1", label: "System", kind: "system", sampleRate: 48_000, channels: 1)
        let quiet1000 = pcm16Tone(amplitude: pow(10.0, -60.0 / 20.0), durationMs: 1000)
        try sysWriter.appendNative(id: "sys-1", pcm: quiet1000, offsetMs: 600)
        #expect(!capture.snapshot.hasRemoteSpeech)

        // Audible (-40 dBFS) native system fallback (.others) for >= 1 s latches hasRemoteSpeech.
        let speech600 = pcm16Tone(amplitude: pow(10.0, -40.0 / 20.0), durationMs: 600)
        let speech400 = pcm16Tone(amplitude: pow(10.0, -40.0 / 20.0), durationMs: 400)
        try sysWriter.appendNative(id: "sys-1", pcm: speech600, offsetMs: 1600)
        #expect(!capture.snapshot.hasRemoteSpeech)
        try sysWriter.appendNative(id: "sys-1", pcm: speech400, offsetMs: 2200)
        #expect(capture.snapshot.hasRemoteSpeech)

        // Simulate short (<60 s) call end that requested automatic false-start discard before speech arrived.
        var discardState = CallsV2DiscardState()
        discardState.markAutomaticDiscard(hasRemoteSpeech: false)

        try meWriter.finish(problem: nil)
        try sysWriter.finish(problem: nil)
        try await capture.finish()

        let finalSnapshot = capture.snapshot
        #expect(finalSnapshot.phase == .saved)
        #expect(finalSnapshot.hasRemoteSpeech)
        #expect(!discardState.shouldTrashOnSave(finalHasRemoteSpeech: finalSnapshot.hasRemoteSpeech),
                "Audible remote speech recorded through native system fallback must prevent automatic false-start discard")
    }

    @Test func reconnectReconciliationMeetingsBeforeStatusDeliversStopAndDiscardToOldCapture() throws {
        let root = URL(fileURLWithPath: "/private/tmp/c2-reconn-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        final class Clock: @unchecked Sendable { var ms: UInt64 = 10_000 }
        let clock = Clock()
        let received = DispatchSemaphore(value: 0)
        let disconnected = DispatchSemaphore(value: 0)

        enum Event {
            case changed([BrowserControlPeerSnapshot])
            case action(BrowserMeetingKey, CallsV2Policy.Action, UUID?)
        }
        final class Log: @unchecked Sendable {
            let lock = NSLock()
            var events: [Event] = []
            var sawPeer1 = false
        }
        let log = Log()

        let service = BrowserControlService(
            changed: { snaps in
                var signalDisconnect = false
                log.lock.withLock {
                    log.events.append(.changed(snaps))
                    if !snaps.isEmpty {
                        log.sawPeer1 = true
                    } else if log.sawPeer1 {
                        signalDisconnect = true
                    }
                }
                if signalDisconnect { disconnected.signal() }
            },
            completed: { _, _ in },
            clock: { clock.ms },
            received: { _ in received.signal() },
            requireCallsV2: true,
            diagnostics: CallDiagnosticHistory(storageURL: nil),
            onCallsV2Action: { key, action, recordingID in
                log.lock.withLock { log.events.append(.action(key, action, recordingID)) }
            }
        )
        try service.start(root: root)
        defer { service.stop() }
        service.setAutoRecord(true, microphone: true)

        func send(_ client: PipeEndpoint, _ obj: [String: Any]) throws {
            try client.send(try JSONSerialization.data(withJSONObject: obj))
        }
        func read(_ client: PipeEndpoint) throws -> JSON {
            let raw = try client.receive(deadline: DispatchTime.now().uptimeNanoseconds + 3_000_000_000)
            guard let data = raw else { throw BrowserIPCError.closed }
            return try JSONParser.parse(data)
        }
        func waitFrame() {
            #expect(received.wait(timeout: .now() + 3) == .success)
        }

        // Connection 1 starts recording on tab 7.
        let sharedBrowser = BrowserInstance(pid: 7777, startSeconds: 1_700_000_000)
        var client1: PipeEndpoint? = try PipeEndpoint(root: root, role: .control, browser: "Chrome", browserInstance: sharedBrowser)
        try send(client1!, ["type": "hello", "version": 1, "extensionInstance": "inst-reconn-1",
                            "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]])
        #expect(try read(client1!)["type"]?.string == "configure")
        waitFrame()
        try send(client1!, ["type": "configured", "capabilities": ["calls-v2"]])
        waitFrame()
        try send(client1!, ["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])
        waitFrame()

        try send(client1!, ["type": "callStarted", "tabId": 7, "callId": "call-reconn-1"])
        #expect(try read(client1!)["action"]?.string == "start")
        waitFrame()

        let peer1Snapshot = try #require(log.lock.withLock {
            log.events.reversed().compactMap { event -> BrowserControlPeerSnapshot? in
                if case let .changed(snaps) = event { return snaps.first }
                return nil
            }.first
        })
        let recID = UUID()
        let oldKey = BrowserMeetingKey(peer: peer1Snapshot.id, tabID: 7)
        let oldScope = try #require(peer1Snapshot.peerScope)
        service.associateRecording(recID, key: oldKey, sinceMonotonicMs: 0)

        // Connection 1 drops (and old audio transport is gone); call ends within 60 s.
        client1 = nil
        #expect(disconnected.wait(timeout: .now() + 3) == .success)
        clock.ms += 5_000

        let eventStartIndex = log.lock.withLock { log.events.count }

        // Replacement connection 2 arrives with meetings BEFORE initial status,
        // and status reports sessions: [] because the old audio transport is gone.
        let client2 = try PipeEndpoint(root: root, role: .control, browser: "Chrome", browserInstance: sharedBrowser)
        try send(client2, ["type": "hello", "version": 1, "extensionInstance": "inst-reconn-1",
                           "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]])
        #expect(try read(client2)["type"]?.string == "configure")
        waitFrame()
        try send(client2, ["type": "configured", "capabilities": ["calls-v2"]])
        waitFrame()
        try send(client2, ["type": "meetings", "meetings": []])
        waitFrame()
        try send(client2, ["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])
        waitFrame()

        // Replay the FIFO event stream as CaptureCollection does on DispatchQueue.main.
        let reconnectEvents = log.lock.withLock { Array(log.events[eventStartIndex...]) }
        var currentPeers: [BrowserControlPeerSnapshot] = []
        var captureKey: BrowserMeetingKey? = oldKey
        var capturePeerScope: BrowserPeerScope? = oldScope
        var sawReconciledSnapshotBeforeActions = false
        var matchedStop = false
        var matchedDiscard = false
        let unrelatedRecID = UUID()
        let unrelatedKey = BrowserMeetingKey(peer: UUID(), tabID: 7)
        let unrelatedScope = BrowserPeerScope.profile(sharedBrowser, "inst-other-profile")

        for event in reconnectEvents {
            switch event {
            case let .changed(snaps):
                currentPeers = snaps
                captureKey = CallsV2CaptureMatcher.reboundKey(
                    currentKey: captureKey,
                    captureID: "cap-reconn-1",
                    peerScope: capturePeerScope,
                    peers: currentPeers
                )
                if let resolved = currentPeers.first(where: { $0.id == captureKey?.peer })?.peerScope {
                    capturePeerScope = resolved
                }
                if !matchedStop && !matchedDiscard && currentPeers.contains(where: { $0.id != peer1Snapshot.id && $0.reconciled }) {
                    sawReconciledSnapshotBeforeActions = true
                }
            case let .action(actionKey, action, actionRecID):
                #expect(actionKey.peer != peer1Snapshot.id)
                switch action {
                case .stop(tabId: 7, reason: .pageGone, atMs: _):
                    #expect(actionRecID == recID)
                    #expect(CallsV2CaptureMatcher.matchesAction(
                        captureID: recID,
                        captureKey: captureKey,
                        capturePeerScope: capturePeerScope,
                        actionKey: actionKey,
                        actionRecordingID: actionRecID,
                        peers: currentPeers
                    ))
                    // Must also match even if captureKey had not been rebound yet.
                    #expect(CallsV2CaptureMatcher.matchesAction(
                        captureID: recID,
                        captureKey: oldKey,
                        capturePeerScope: oldScope,
                        actionKey: actionKey,
                        actionRecordingID: actionRecID,
                        peers: currentPeers
                    ))
                    // Must never match a different profile on the same tabId.
                    #expect(!CallsV2CaptureMatcher.matchesAction(
                        captureID: unrelatedRecID,
                        captureKey: unrelatedKey,
                        capturePeerScope: unrelatedScope,
                        actionKey: actionKey,
                        actionRecordingID: actionRecID,
                        peers: currentPeers
                    ))
                    matchedStop = true
                case .discard(tabId: 7, atMs: _):
                    #expect(actionRecID == recID)
                    #expect(CallsV2CaptureMatcher.matchesAction(
                        captureID: recID,
                        captureKey: captureKey,
                        capturePeerScope: capturePeerScope,
                        actionKey: actionKey,
                        actionRecordingID: actionRecID,
                        peers: currentPeers
                    ))
                    #expect(!CallsV2CaptureMatcher.matchesAction(
                        captureID: unrelatedRecID,
                        captureKey: unrelatedKey,
                        capturePeerScope: unrelatedScope,
                        actionKey: actionKey,
                        actionRecordingID: actionRecID,
                        peers: currentPeers
                    ))
                    matchedDiscard = true
                default:
                    break
                }
            }
        }

        #expect(sawReconciledSnapshotBeforeActions, "Reconciled peer snapshot must be published before reconnect Stop/Discard actions")
        #expect(captureKey?.peer != peer1Snapshot.id, "Capture key must rebind to the replacement peer even when status has empty sessions")
        #expect(matchedStop, "Reconnect reconciliation Stop must match the existing capture")
        #expect(matchedDiscard, "Reconnect reconciliation Discard must match the existing capture")
    }

    @Test func callsV2DisconnectSuppressesLegacyTimeoutsBeyond120SecondsAndAllowsRecovery() {
        var v2Policy = BrowserCallPolicy(
            resumeCapture: true,
            callGeneration: "call-v2-disconnect",
            heard: true,
            suppressLegacyTermination: true
        )
        var legacyPolicy = BrowserCallPolicy(
            resumeCapture: true,
            callGeneration: "call-legacy-disconnect",
            heard: true,
            suppressLegacyTermination: false
        )

        let connected = BrowserCallPolicy.Observation(
            page: .present, rowPresent: true, sourceCount: 1, sourceCountKnown: true,
            heard: true, controlAlive: true, pcmLive: true, transportAlive: true,
            callGeneration: "call-v2-disconnect", controlConnection: "c1"
        )
        #expect(BrowserCallPolicy.decide(pending: false, policy: &v2Policy, now: 0, connected, source: "browser", reason: "start", others: true, restoreReady: false) == nil)
        #expect(BrowserCallPolicy.decide(pending: false, policy: &legacyPolicy, now: 0, connected, source: "browser", reason: "start", others: true, restoreReady: false) == nil)

        // Control peer disconnects and browser audio transport dies at t = 10 (no fresh browser PCM).
        let disconnected = BrowserCallPolicy.Observation(
            page: nil, rowPresent: false, sourceCount: nil, sourceCountKnown: false,
            heard: false, controlAlive: false, pcmLive: false, transportAlive: false,
            callGeneration: nil, controlConnection: "", lostAt: 10
        )
        #expect(BrowserCallPolicy.decide(pending: false, policy: &v2Policy, now: 10, disconnected, source: "browser", reason: "start", others: true, restoreReady: false) == .fallback)
        #expect(BrowserCallPolicy.decide(pending: false, policy: &legacyPolicy, now: 10, disconnected, source: "browser", reason: "start", others: true, restoreReady: false) == .fallback)

        // Recording continues on system fallback audio well past the 120 s browserReturnGrace.
        for t in [15.0, 60.0, 129.0, 130.0, 135.0, 300.0, 600.0] {
            let v2Action = BrowserCallPolicy.decide(pending: false, policy: &v2Policy, now: t, disconnected, source: "system", reason: "lost", others: true, restoreReady: false)
            #expect(v2Action == nil, "calls-v2 capture must not hit legacy pageGone timeout at t=\(t) during disconnect")
        }
        // Contrast: legacy policy without suppression stops at 10 + 120 = 130 s.
        #expect(BrowserCallPolicy.decide(pending: false, policy: &legacyPolicy, now: 130.0, disconnected, source: "system", reason: "lost", others: true, restoreReady: false) == .stop(.pageGone))

        // Peer reconnects after 600 s of disconnect: v2Policy must still be alive and able to ask to resume.
        var resumeAsked = 0
        let reconnected = BrowserCallPolicy.Observation(
            page: .present, rowPresent: true, sourceCount: 1, sourceCountKnown: true,
            heard: true, controlAlive: true, pcmLive: false, transportAlive: false,
            callGeneration: "call-v2-disconnect", controlConnection: "c2"
        )
        let reconnectAction = BrowserCallPolicy.decide(pending: false, policy: &v2Policy, now: 605.0, reconnected, source: "system", reason: "lost", others: true, restoreReady: false) {
            resumeAsked += 1
        }
        #expect(reconnectAction == nil)
        #expect(resumeAsked == 1, "calls-v2 policy must stay active across >120 s disconnect and still request resume on reconnect")
    }

    @Test func deletedRecordingBeforeHangupTombstonesAssociationAndSuppressesTrailingCallEnded() throws {
        let root = URL(fileURLWithPath: "/private/tmp/c2-del-diag-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        final class Clock: @unchecked Sendable {
            var wallMs: Int64 = 1_700_000_000_000
            var monoMs: Int64 = 10_000
        }
        let clock = Clock()
        let diagnostics = CallDiagnosticHistory(storageURL: nil, wallClockMs: { clock.wallMs }, monotonicClockMs: { clock.monoMs })
        let received = DispatchSemaphore(value: 0)
        final class PeerBox: @unchecked Sendable {
            let lock = NSLock()
            var latestPeer: UUID?
        }
        let peerBox = PeerBox()
        let service = BrowserControlService(
            changed: { snaps in
                if let last = snaps.last?.id {
                    peerBox.lock.withLock { peerBox.latestPeer = last }
                }
            },
            completed: { _, _ in },
            clock: { UInt64(clock.monoMs) },
            received: { _ in received.signal() },
            requireCallsV2: true,
            diagnostics: diagnostics
        )
        try service.start(root: root)
        defer { service.stop() }
        service.setAutoRecord(true, microphone: true)

        let client = try PipeEndpoint(root: root, role: .control, browser: "Chrome")
        func send(_ obj: [String: Any]) throws {
            try client.send(try JSONSerialization.data(withJSONObject: obj))
        }
        func read() throws -> JSON {
            let raw = try client.receive(deadline: DispatchTime.now().uptimeNanoseconds + 3_000_000_000)
            guard let data = raw else { throw BrowserIPCError.closed }
            return try JSONParser.parse(data)
        }
        func waitFrame() {
            #expect(received.wait(timeout: .now() + 3) == .success)
        }

        try send(["type": "hello", "version": 1, "extensionInstance": "ext-del-diag", "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]])
        #expect(try read()["type"]?.string == "configure")
        waitFrame()
        try send(["type": "configured", "capabilities": ["calls-v2"]])
        waitFrame()
        try send(["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])
        waitFrame()

        try send(["type": "callStarted", "tabId": 16, "callId": "call-del-1"])
        let startCmd1 = try read()
        #expect(startCmd1["action"]?.string == "start")
        let startReqID1 = try #require(startCmd1["requestId"]?.string)
        waitFrame()
        try send([
            "type": "result", "requestId": startReqID1, "ok": true,
            "status": [
                "type": "status", "recording": true, "tabId": 16, "path": NSNull(), "message": "Recording",
                "sessions": [["tabId": 16, "recording": true, "path": NSNull(), "message": "Recording", "captureId": "cap-del-1"]]
            ]
        ])
        waitFrame()

        let peerID = try #require(peerBox.lock.withLock { peerBox.latestPeer })
        let key = BrowserMeetingKey(peer: peerID, tabID: 16)
        let recordingID = UUID()
        let otherRecordingID = UUID()
        service.associateRecording(recordingID, key: key, sinceMonotonicMs: 0)

        // User stops recording while remaining in the call.
        clock.monoMs += 1_000
        service.stopMeeting(key, captureID: "cap-del-1", userInitiated: true, reason: .user, recordingID: recordingID)
        let stopCmd1 = try read()
        #expect(stopCmd1["action"]?.string == "stop")
        let stopReqID1 = try #require(stopCmd1["requestId"]?.string)
        try send([
            "type": "result", "requestId": stopReqID1, "ok": true,
            "status": ["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []]
        ])
        waitFrame()
        service.clearRecordingAssociation(recordingID, key: key)

        // User deletes the saved recording BEFORE hanging up.
        clock.monoMs += 1_000
        service.recordingDeleted(recordingID)

        // Trailing call events arrive after deletion while user hangs up.
        clock.monoMs += 2_000
        try send(["type": "callEnded", "tabId": 16, "callId": "call-del-1", "reason": "peersClosed"])
        waitFrame()

        #expect(diagnostics.snapshot().isEmpty, "Deleting a stopped recording before hangup must tombstone its association and suppress trailing callEnded")
        #expect(diagnostics.formatForCopyDetails(recordingID: recordingID).isEmpty)
        #expect(diagnostics.formatForCopyDetails(recordingID: otherRecordingID).isEmpty)

        // A new call on the same tab starts fresh without being suppressed by the deleted call.
        clock.monoMs += 1_000
        try send(["type": "callStarted", "tabId": 16, "callId": "call-del-2"])
        #expect(try read()["action"]?.string == "start")
        waitFrame()
        let nextEvents = Set(diagnostics.snapshot().map(\.event))
        #expect(nextEvents.contains(.callStarted))
        #expect(nextEvents.contains(.recordingStarted))
        #expect(diagnostics.snapshot().allSatisfy { $0.recordingID == nil })
    }

    @Test func discardTrashingCoordinatesWritersRetainsFailureAndRetriesUntilSuccess() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("zirmeto-discard-trash-" + UUID().uuidString)
        let id = UUID()
        let folder = root.appendingPathComponent("Recording-" + id.uuidString.lowercased())
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Hold an exclusive lock on .transcription.lock to trigger real LibraryTrash EBUSY contention.
        let lockPath = folder.appendingPathComponent(".transcription.lock").path
        let fd = open(lockPath, O_RDWR | O_CREAT, 0o600)
        #expect(fd >= 0)
        #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)

        var order: [String] = []
        let busyResult = await CallsV2DiscardTrashing.perform(
            id: id,
            folder: folder,
            title: "Busy Discard",
            userInitiated: true,
            prepareWriters: { order.append("prepare") },
            moveToTrash: {
                order.append("move")
                return try LibraryTrash.move(folder, roots: [root], trash: { target in
                    let trashed = root.appendingPathComponent(".trashed-" + target.lastPathComponent)
                    try FileManager.default.moveItem(at: target, to: trashed)
                    return trashed
                })
            },
            releaseWriters: { order.append("release") }
        )

        #expect(order == ["prepare", "move", "release"])
        guard case let .failed(busyFailure) = busyResult else {
            Issue.record("Expected EBUSY failure while lock is held")
            close(fd)
            return
        }
        #expect(busyFailure.id == id)
        #expect(busyFailure.folder == folder)
        #expect(!busyFailure.unsupported)
        #expect(busyFailure.userInitiated)
        #expect(FileManager.default.fileExists(atPath: folder.path), "Folder must remain untouched when trashing fails")

        // Unsupported Trash destination error is classified as unsupported.
        let unsupportedResult = await CallsV2DiscardTrashing.perform(
            id: id,
            folder: folder,
            title: "Unsupported Trash",
            userInitiated: true,
            prepareWriters: {},
            moveToTrash: { throw CocoaError(.featureUnsupported) },
            releaseWriters: {}
        )
        guard case let .failed(unsupportedFailure) = unsupportedResult else {
            Issue.record("Expected unsupported failure")
            close(fd)
            return
        }
        #expect(unsupportedFailure.unsupported)

        // Release lock contention and retry -> trashing succeeds.
        flock(fd, LOCK_UN)
        close(fd)

        order.removeAll()
        let retryResult = await CallsV2DiscardTrashing.perform(
            id: id,
            folder: folder,
            title: "Busy Discard",
            userInitiated: true,
            prepareWriters: { order.append("prepare") },
            moveToTrash: {
                order.append("move")
                return try LibraryTrash.move(folder, roots: [root], trash: { target in
                    let trashed = root.appendingPathComponent(".trashed-" + target.lastPathComponent)
                    try FileManager.default.moveItem(at: target, to: trashed)
                    return trashed
                })
            },
            releaseWriters: { order.append("release") }
        )
        #expect(order == ["prepare", "move", "release"])
        guard case let .trashed(trashedURL) = retryResult else {
            Issue.record("Expected retry after releasing lock to succeed")
            return
        }
        #expect(trashedURL != nil)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func extensionReplacementAfterUserStopPreservesSuppressionAndEnforcesRememberedStop() throws {
        // Part A: ControlService preserves user Stop across extension reload/update (new extensionInstance).
        let root = URL(fileURLWithPath: "/private/tmp/c2-extrep-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        final class Clock: @unchecked Sendable { var ms: UInt64 = 10_000 }
        let clock = Clock()
        let diagnostics = CallDiagnosticHistory(storageURL: nil, wallClockMs: { 1_700_000_000_000 }, monotonicClockMs: { Int64(clock.ms) })
        let received = DispatchSemaphore(value: 0)
        let disconnected = DispatchSemaphore(value: 0)

        final class State: @unchecked Sendable {
            let lock = NSLock()
            var latestPeer: UUID?
            var sawPeer = false
            var actions: [(BrowserMeetingKey, CallsV2Policy.Action)] = []
        }
        let state = State()

        let service = BrowserControlService(
            changed: { snaps in
                let becameEmpty = state.lock.withLock { () -> Bool in
                    if let last = snaps.last?.id {
                        state.latestPeer = last
                        state.sawPeer = true
                        return false
                    }
                    if state.sawPeer {
                        state.sawPeer = false
                        return true
                    }
                    return false
                }
                if becameEmpty { disconnected.signal() }
            },
            completed: { _, _ in },
            clock: { clock.ms },
            received: { _ in received.signal() },
            requireCallsV2: true,
            diagnostics: diagnostics,
            onCallsV2Action: { key, action, _ in
                state.lock.withLock { state.actions.append((key, action)) }
            }
        )
        try service.start(root: root)
        defer { service.stop() }
        service.setAutoRecord(true, microphone: true)

        let sharedBrowser = BrowserInstance(pid: 8181, startSeconds: 1_700_000_000)
        func send(_ client: PipeEndpoint, _ obj: [String: Any]) throws {
            try client.send(try JSONSerialization.data(withJSONObject: obj))
        }
        func read(_ client: PipeEndpoint) throws -> JSON {
            let raw = try client.receive(deadline: DispatchTime.now().uptimeNanoseconds + 3_000_000_000)
            guard let data = raw else { throw BrowserIPCError.closed }
            return try JSONParser.parse(data)
        }
        func waitFrame() {
            #expect(received.wait(timeout: .now() + 3) == .success)
        }

        // Extension instance 1 connects and starts recording call-ext-1 on tab 18.
        var client1: PipeEndpoint? = try PipeEndpoint(root: root, role: .control, browser: "Chrome", browserInstance: sharedBrowser)
        try send(client1!, ["type": "hello", "version": 1, "extensionInstance": "ext-v1",
                            "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]])
        #expect(try read(client1!)["type"]?.string == "configure")
        waitFrame()
        try send(client1!, ["type": "configured", "capabilities": ["calls-v2"]])
        waitFrame()
        try send(client1!, ["type": "meetings", "meetings": [[
            "tabId": 18, "title": "Weekly Sync", "url": "https://meet.google.com/ext-stop-test",
            "sourceCount": 1, "heard": true, "service": "Google Meet", "hook": "ready", "callId": "call-ext-1"
        ]]])
        waitFrame()
        try send(client1!, ["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])
        let startCmd1 = try read(client1!)
        #expect(startCmd1["action"]?.string == "start")
        #expect(startCmd1["tabId"]?.int == 18)
        let startReq1 = try #require(startCmd1["requestId"]?.string)
        waitFrame()
        try send(client1!, [
            "type": "result", "requestId": startReq1, "ok": true,
            "status": [
                "type": "status", "recording": true, "tabId": 18, "path": NSNull(), "message": "Recording",
                "sessions": [["tabId": 18, "recording": true, "path": NSNull(), "message": "Recording", "captureId": "cap-ext-1"]]
            ]
        ])
        waitFrame()

        // User explicitly clicks Stop on tab 18.
        let peer1 = try #require(state.lock.withLock { state.latestPeer })
        let key1 = BrowserMeetingKey(peer: peer1, tabID: 18)
        let recID = UUID()
        service.associateRecording(recID, key: key1, sinceMonotonicMs: 0)
        clock.ms += 1_000
        service.stopMeeting(key1, captureID: "cap-ext-1", userInitiated: true, reason: .user, recordingID: recID)
        let stopCmd1 = try read(client1!)
        #expect(stopCmd1["action"]?.string == "stop")
        let stopReq1 = try #require(stopCmd1["requestId"]?.string)
        try send(client1!, [
            "type": "result", "requestId": stopReq1, "ok": true,
            "status": ["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []]
        ])
        waitFrame()

        // Extension reloads/updates: client1 disconnects, client2 connects with a NEW extensionInstance.
        client1?.stop()
        client1 = nil
        #expect(disconnected.wait(timeout: .now() + 3) == .success)

        let actionsBeforeReconnect = state.lock.withLock { state.actions.count }
        let client2 = try PipeEndpoint(root: root, role: .control, browser: "Chrome", browserInstance: sharedBrowser)
        try send(client2, ["type": "hello", "version": 1, "extensionInstance": "ext-v2",
                           "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]])
        #expect(try read(client2)["type"]?.string == "configure")
        waitFrame()
        try send(client2, ["type": "configured", "capabilities": ["calls-v2"]])
        waitFrame()
        try send(client2, ["type": "meetings", "meetings": [[
            "tabId": 18, "title": "Weekly Sync", "url": "https://meet.google.com/ext-stop-test",
            "sourceCount": 1, "heard": true, "service": "Google Meet", "hook": "ready", "callId": "call-ext-1"
        ]]])
        waitFrame()
        try send(client2, ["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])
        waitFrame()

        // Re-sending callStarted for the same call must also remain suppressed.
        try send(client2, ["type": "callStarted", "tabId": 18, "callId": "call-ext-1"])
        waitFrame()

        let startsAfterReconnect = state.lock.withLock {
            state.actions[actionsBeforeReconnect...].filter {
                if case .start = $0.1 { return true }
                return false
            }
        }
        #expect(startsAfterReconnect.isEmpty, "Extension replacement with new extensionInstance must NOT auto-restart a user-stopped call")
        #expect(diagnostics.snapshot().contains { $0.event == .suppressed && $0.reason == "userStopped" })

        // A genuinely new call on the same tab after hangup DOES start automatically.
        clock.ms += 1_000
        try send(client2, ["type": "callEnded", "tabId": 18, "callId": "call-ext-1", "reason": "peersClosed"])
        waitFrame()
        clock.ms += 1_000
        try send(client2, ["type": "callStarted", "tabId": 18, "callId": "call-ext-2"])
        let startCmd2 = try read(client2)
        #expect(startCmd2["action"]?.string == "start")
        #expect(startCmd2["tabId"]?.int == 18)
        #expect(startCmd2["callGeneration"]?.string == "call-ext-2")
        waitFrame()

        // Part B: BrowserControlRegistry.startCallsV2 enforces remembered Stops for automatic starts.
        var registry = BrowserControlRegistry(clock: { 100 }, instanceAlive: { _ in true })
        let regPeer1 = UUID()
        try registry.connect(.init(id: regPeer1, role: .control, browser: "Chrome", browserInstance: sharedBrowser))
        try registry.receive(try JSONSerialization.data(withJSONObject: [
            "type": "hello", "version": 1,
            "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]
        ]), from: regPeer1)
        try registry.receive(try JSONSerialization.data(withJSONObject: ["type": "configured", "capabilities": ["calls-v2"]]), from: regPeer1)
        try registry.receive(try JSONSerialization.data(withJSONObject: [
            "type": "meetings", "meetings": [[
                "tabId": 18, "title": "Weekly Sync", "url": "https://meet.google.com/ext-stop-test",
                "sourceCount": 1, "heard": true, "service": "Google Meet", "hook": "ready", "callId": "call-reg-1"
            ]]
        ]), from: regPeer1)
        try registry.receive(try JSONSerialization.data(withJSONObject: [
            "type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []
        ]), from: regPeer1)

        let regKey1 = BrowserMeetingKey(peer: regPeer1, tabID: 18)
        _ = try registry.startCallsV2(regKey1, callID: "call-reg-1", microphone: true, automatic: true)
        _ = try registry.stop(regKey1, userInitiated: true, reason: .user)
        _ = registry.disconnect(regPeer1)

        let regPeer2 = UUID()
        try registry.connect(.init(id: regPeer2, role: .control, browser: "Chrome", browserInstance: sharedBrowser))
        try registry.receive(try JSONSerialization.data(withJSONObject: [
            "type": "hello", "version": 1,
            "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]
        ]), from: regPeer2)
        try registry.receive(try JSONSerialization.data(withJSONObject: ["type": "configured", "capabilities": ["calls-v2"]]), from: regPeer2)
        try registry.receive(try JSONSerialization.data(withJSONObject: [
            "type": "meetings", "meetings": [[
                "tabId": 18, "title": "Weekly Sync", "url": "https://meet.google.com/ext-stop-test",
                "sourceCount": 1, "heard": true, "service": "Google Meet", "hook": "ready", "callId": "call-reg-1"
            ]]
        ]), from: regPeer2)
        try registry.receive(try JSONSerialization.data(withJSONObject: [
            "type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []
        ]), from: regPeer2)

        let regKey2 = BrowserMeetingKey(peer: regPeer2, tabID: 18)
        #expect(throws: BrowserControlStateError.busy) {
            _ = try registry.startCallsV2(regKey2, callID: "call-reg-1", microphone: true, automatic: true)
        }
        // Manual Record still overrides a remembered Stop.
        let manualReq = try registry.startCallsV2(regKey2, callID: "call-reg-1", microphone: true, automatic: false)
        #expect(manualReq.action == .start)
    }

    @Test func reconnectFirstSnapshotWithNewCallAtSameURLAutoStartsAfterStop() throws {
        let sharedBrowser = BrowserInstance(pid: 8182, startSeconds: 1_700_000_001)
        let roomURL = "https://meet.google.com/reconnect-new-call"

        // Part A: Registry-level regression (bound capture + unbound start) where the replacement
        // peer's first snapshot already reports call B at the same tab and URL as stopped call A.
        for bindCaptureBeforeStop in [false, true] {
            var registry = BrowserControlRegistry(clock: { 100 }, instanceAlive: { _ in true })
            let peer1 = UUID()
            try registry.connect(.init(id: peer1, role: .control, browser: "Chrome", browserInstance: sharedBrowser))
            try registry.receive(try JSONSerialization.data(withJSONObject: [
                "type": "hello", "version": 1,
                "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]
            ]), from: peer1)
            try registry.receive(try JSONSerialization.data(withJSONObject: ["type": "configured", "capabilities": ["calls-v2"]]), from: peer1)
            try registry.receive(try JSONSerialization.data(withJSONObject: [
                "type": "meetings", "meetings": [[
                    "tabId": 18, "title": "Weekly Sync", "url": roomURL,
                    "sourceCount": 1, "heard": true, "service": "Google Meet", "hook": "ready", "callId": "call-A"
                ]]
            ]), from: peer1)
            try registry.receive(try JSONSerialization.data(withJSONObject: [
                "type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []
            ]), from: peer1)

            let key1 = BrowserMeetingKey(peer: peer1, tabID: 18)
            let startA = try registry.startCallsV2(key1, callID: "call-A", microphone: true, automatic: true)
            if bindCaptureBeforeStop {
                try registry.receive(try JSONSerialization.data(withJSONObject: [
                    "type": "result", "requestId": startA.id, "ok": true,
                    "status": [
                        "type": "status", "recording": true, "tabId": 18, "path": NSNull(), "message": "Recording",
                        "sessions": [[
                            "tabId": 18, "recording": true, "path": NSNull(), "message": "Recording",
                            "captureId": "cap-A", "callGeneration": "call-A"
                        ]]
                    ]
                ]), from: peer1)
                _ = try registry.stop(key1, captureID: "cap-A", userInitiated: true, reason: .user)
            } else {
                _ = try registry.stop(key1, userInitiated: true, reason: .user)
            }
            _ = registry.disconnect(peer1)

            // Replacement peer connects and its very first meetings snapshot already contains call-B
            // on the same tab at the same URL.
            let peer2 = UUID()
            try registry.connect(.init(id: peer2, role: .control, browser: "Chrome", browserInstance: sharedBrowser))
            try registry.receive(try JSONSerialization.data(withJSONObject: [
                "type": "hello", "version": 1,
                "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]
            ]), from: peer2)
            try registry.receive(try JSONSerialization.data(withJSONObject: ["type": "configured", "capabilities": ["calls-v2"]]), from: peer2)
            try registry.receive(try JSONSerialization.data(withJSONObject: [
                "type": "meetings", "meetings": [[
                    "tabId": 18, "title": "Weekly Sync", "url": roomURL,
                    "sourceCount": 1, "heard": true, "service": "Google Meet", "hook": "ready", "callId": "call-B"
                ]]
            ]), from: peer2)
            try registry.receive(try JSONSerialization.data(withJSONObject: [
                "type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []
            ]), from: peer2)

            let key2 = BrowserMeetingKey(peer: peer2, tabID: 18)
            let startB = try registry.startCallsV2(key2, callID: "call-B", microphone: true, automatic: true)
            #expect(startB.action == .start)
            #expect(startB.key == key2)
            let startBJSON = try JSONParser.parse(startB.data)
            #expect(startBJSON["callGeneration"]?.string == "call-B")
        }

        // Part B: End-to-end BrowserControlService regression: stop call-A, lose control link,
        // join call-B at the same tab/URL before reconnecting; replacement peer's first snapshot
        // already contains call-B and MUST auto-start it.
        let root = URL(fileURLWithPath: "/private/tmp/c2-reconn-b-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        final class Clock: @unchecked Sendable { var ms: UInt64 = 30_000 }
        let clock = Clock()
        let received = DispatchSemaphore(value: 0)
        let disconnected = DispatchSemaphore(value: 0)
        let diagnostics = CallDiagnosticHistory(storageURL: nil)

        final class State: @unchecked Sendable {
            let lock = NSLock()
            var latestPeer: UUID?
        }
        let state = State()

        let service = BrowserControlService(
            changed: { snaps in
                let becameEmpty = state.lock.withLock { () -> Bool in
                    let hadPeer = state.latestPeer != nil
                    state.latestPeer = snaps.last?.id
                    return hadPeer && snaps.isEmpty
                }
                if becameEmpty { disconnected.signal() }
            },
            completed: { _, _ in },
            clock: { clock.ms },
            received: { _ in received.signal() },
            requireCallsV2: true,
            diagnostics: diagnostics
        )
        service.setAutoRecord(true, microphone: true)
        try service.start(root: root)
        defer { service.stop() }

        func send(_ client: PipeEndpoint, _ obj: [String: Any]) throws {
            try client.send(try JSONSerialization.data(withJSONObject: obj))
        }
        func read(_ client: PipeEndpoint) throws -> JSON {
            try JSONParser.parse(try #require(try client.receive(deadline: DispatchTime.now().uptimeNanoseconds + 3_000_000_000)))
        }
        func waitFrame() {
            #expect(received.wait(timeout: .now() + 3) == .success)
        }

        var client1: PipeEndpoint? = try PipeEndpoint(root: root, role: .control, browser: "Chrome", browserInstance: sharedBrowser)
        try send(client1!, ["type": "hello", "version": 1, "extensionInstance": "ext-b-1",
                            "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]])
        #expect(try read(client1!)["type"]?.string == "configure")
        waitFrame()
        try send(client1!, ["type": "configured", "capabilities": ["calls-v2"]])
        waitFrame()
        try send(client1!, ["type": "meetings", "meetings": [[
            "tabId": 19, "title": "Weekly Sync", "url": roomURL,
            "sourceCount": 1, "heard": true, "service": "Google Meet", "hook": "ready", "callId": "call-A"
        ]]])
        waitFrame()
        try send(client1!, ["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])
        let startCmdA = try read(client1!)
        #expect(startCmdA["action"]?.string == "start")
        #expect(startCmdA["callGeneration"]?.string == "call-A")
        let startReqA = try #require(startCmdA["requestId"]?.string)
        waitFrame()
        try send(client1!, [
            "type": "result", "requestId": startReqA, "ok": true,
            "status": [
                "type": "status", "recording": true, "tabId": 19, "path": NSNull(), "message": "Recording",
                "sessions": [[
                    "tabId": 19, "recording": true, "path": NSNull(), "message": "Recording",
                    "captureId": "cap-e2e-A", "callGeneration": "call-A"
                ]]
            ]
        ])
        waitFrame()

        // User stops call-A.
        let peer1 = try #require(state.lock.withLock { state.latestPeer })
        let key1 = BrowserMeetingKey(peer: peer1, tabID: 19)
        let recID = UUID()
        service.associateRecording(recID, key: key1, sinceMonotonicMs: 0)
        clock.ms += 1_000
        service.stopMeeting(key1, captureID: "cap-e2e-A", userInitiated: true, reason: .user, recordingID: recID)
        let stopCmdA = try read(client1!)
        #expect(stopCmdA["action"]?.string == "stop")
        let stopReqA = try #require(stopCmdA["requestId"]?.string)
        try send(client1!, [
            "type": "result", "requestId": stopReqA, "ok": true,
            "status": ["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []]
        ])
        waitFrame()

        // Control connection drops; while offline, call-A ends and call-B starts at the same tab/URL.
        client1?.stop()
        client1 = nil
        #expect(disconnected.wait(timeout: .now() + 3) == .success)

        // Replacement peer connects and its first snapshot already reports call-B.
        let client2 = try PipeEndpoint(root: root, role: .control, browser: "Chrome", browserInstance: sharedBrowser)
        defer { client2.stop() }
        try send(client2, ["type": "hello", "version": 1, "extensionInstance": "ext-b-2",
                           "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]])
        #expect(try read(client2)["type"]?.string == "configure")
        waitFrame()
        try send(client2, ["type": "configured", "capabilities": ["calls-v2"]])
        waitFrame()
        try send(client2, ["type": "meetings", "meetings": [[
            "tabId": 19, "title": "Weekly Sync", "url": roomURL,
            "sourceCount": 1, "heard": true, "service": "Google Meet", "hook": "ready", "callId": "call-B"
        ]]])
        waitFrame()
        try send(client2, ["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])
        let startCmdB = try read(client2)
        #expect(startCmdB["action"]?.string == "start")
        #expect(startCmdB["tabId"]?.int == 19)
        #expect(startCmdB["callGeneration"]?.string == "call-B")
        waitFrame()
    }

    @Test func reloadContinuationUpdatesGenerationPolicyOwnershipAndResumesAfterTransportLoss() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/c2-reload-res-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        final class Clock: @unchecked Sendable { var ms: UInt64 = 10_000 }
        let clock = Clock()
        let (receivedStream, receivedCont) = AsyncStream<Void>.makeStream()
        var receivedIter = receivedStream.makeAsyncIterator()
        let (continuedStream, continuedCont) = AsyncStream<Void>.makeStream()
        var continuedIter = continuedStream.makeAsyncIterator()
        let (createdStream, createdCont) = AsyncStream<OwnedBrowserCapture>.makeStream()
        var createdIter = createdStream.makeAsyncIterator()
        let (transportClosedStream, transportClosedCont) = AsyncStream<Void>.makeStream()
        var transportClosedIter = transportClosedStream.makeAsyncIterator()
        let ownership = CallOwnershipStore()

        final class State: @unchecked Sendable {
            let lock = NSLock()
            var latestPeer: UUID?
            var continuedCallID: String?
            var continuedKey: BrowserMeetingKey?
            var continuedRecID: UUID?
        }
        let state = State()

        let broker = BrowserAudioBroker(
            make: { title, mic, captureLocal in
                try OwnedBrowserCapture(parent: root, title: title, microphone: mic, browser: true, captureLocal: captureLocal, managedBrowser: true)
            },
            created: { owner, _ in createdCont.yield(owner) },
            stopNative: { _, reply in reply(nil) },
            transportClosed: { transportClosedCont.yield(()) },
            ownership: ownership
        )
        let service = BrowserControlService(
            changed: { snaps in
                if let last = snaps.last?.id {
                    state.lock.withLock { state.latestPeer = last }
                }
            },
            completed: { _, _ in },
            audio: broker,
            clock: { clock.ms },
            received: { _ in receivedCont.yield(()) },
            ownership: ownership,
            requireCallsV2: true,
            diagnostics: CallDiagnosticHistory(storageURL: nil),
            onCallsV2Action: { key, action, recID in
                if case let .continueCall(_, callId, _) = action {
                    state.lock.withLock {
                        state.continuedKey = key
                        state.continuedCallID = callId
                        state.continuedRecID = recID
                    }
                    continuedCont.yield(())
                }
            }
        )
        try service.start(root: root)
        defer { service.stop() }
        service.setAutoRecord(true, microphone: true)

        let sharedBrowser = BrowserInstance(pid: 9292, startSeconds: 1_700_000_000)
        let client = try PipeEndpoint(root: root, role: .control, browser: "Chrome", browserInstance: sharedBrowser)
        func send(_ obj: [String: Any]) throws {
            try client.send(try JSONSerialization.data(withJSONObject: obj))
        }
        func read() throws -> JSON {
            let raw = try client.receive(deadline: DispatchTime.now().uptimeNanoseconds + 3_000_000_000)
            guard let data = raw else { throw BrowserIPCError.closed }
            return try JSONParser.parse(data)
        }
        func waitFrame() async {
            #expect(await receivedIter.next() != nil)
        }

        try send(["type": "hello", "version": 1, "extensionInstance": "ext-reload",
                  "capabilities": ["independent-sessions-v1", "multi-stream-v1", "resume-capture-v1", "sender-me-v1", "page-state-v1", "calls-v2"]])
        #expect(try read()["type"]?.string == "configure")
        await waitFrame()
        try send(["type": "configured", "capabilities": ["calls-v2"]])
        await waitFrame()
        try send(["type": "meetings", "meetings": [[
            "tabId": 22, "title": "Reload Call", "url": "https://meet.google.com/reload-resume",
            "sourceCount": 1, "heard": true, "pageState": "present", "service": "Google Meet", "hook": "ready", "callId": "call-A"
        ]]])
        await waitFrame()
        try send(["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])
        let startCmd = try read()
        #expect(startCmd["action"]?.string == "start")
        #expect(startCmd["callGeneration"]?.string == "call-A")
        let startReqID = try #require(startCmd["requestId"]?.string)
        await waitFrame()

        try send([
            "type": "result", "requestId": startReqID, "ok": true,
            "status": [
                "type": "status", "recording": true, "tabId": 22, "path": NSNull(), "message": "Recording",
                "sessions": [["tabId": 22, "recording": true, "path": NSNull(), "message": "Recording", "captureId": "cap-reload-1", "callGeneration": "call-A"]]
            ]
        ])
        await waitFrame()

        let peerID = try #require(state.lock.withLock { state.latestPeer })
        let key = BrowserMeetingKey(peer: peerID, tabID: 22)

        // Open the real browser audio transport for call-A so broker registers the capture and stand-in identity.
        let originMs = Int(Date().timeIntervalSince1970 * 1000)
        var audioClient1: PipeEndpoint? = try PipeEndpoint(root: root, role: .audio, browser: "Chrome", browserInstance: sharedBrowser)
        try audioClient1!.send(try JSONSerialization.data(withJSONObject: [
            "type": "start", "version": 1, "independent": true, "captureId": "cap-reload-1", "timelineOriginMs": originMs,
            "microphone": true, "callGeneration": "call-A", "title": "Reload Call"
        ]))
        let audioStarted1 = try JSONParser.parse(try #require(try audioClient1!.receive(deadline: DispatchTime.now().uptimeNanoseconds + 3_000_000_000)))
        #expect(audioStarted1["type"]?.string == "started")
        let owner = try #require(await createdIter.next())
        let recID = owner.snapshot.manifest.id
        service.associateRecording(recID, key: key, sinceMonotonicMs: 0)

        var callGeneration = "call-A"
        var callPolicy = BrowserCallPolicy(resumeCapture: true, callGeneration: callGeneration, heard: true, suppressLegacyTermination: true)
        ownership.update { $0.bind(recID, .init(key: key, callGeneration: callGeneration, follows: true, recording: true)) }

        // Step 1: Page reloads -> callEnded(reloaded) holds the recording.
        clock.ms += 2_000
        try send(["type": "callEnded", "tabId": 22, "callId": "call-A", "reason": "reloaded"])
        await waitFrame()

        // Step 2: Reloaded page joins call-B -> CallsV2Policy emits .continueCall.
        clock.ms += 3_000
        try send(["type": "meetings", "meetings": [[
            "tabId": 22, "title": "Reload Call", "url": "https://meet.google.com/reload-resume",
            "sourceCount": 1, "heard": true, "pageState": "present", "service": "Google Meet", "hook": "ready", "callId": "call-B"
        ]]])
        await waitFrame()
        #expect(await continuedIter.next() != nil)

        let (contKey, contCallID, contRecID) = state.lock.withLock { (state.continuedKey, state.continuedCallID, state.continuedRecID) }
        #expect(contKey == key)
        #expect(contCallID == "call-B")
        #expect(contRecID == recID)
        // ControlService updated ownership synchronously on .continueCall.
        #expect(ownership.snapshot.binding(recID)?.callGeneration == "call-B")

        // Mirror CaptureCollection.continueCapture: update generation, recovery policy, and ownership together.
        callGeneration = try #require(contCallID)
        callPolicy.continueCall(callGeneration: callGeneration)
        broker.expectResume(owner, callGeneration: nil)
        ownership.update { $0.bind(recID, .init(key: contKey, callGeneration: callGeneration, follows: true, recording: true)) }

        // Step 3: Audio transport disconnects during/after reload; native system fallback commits system/lost;
        // control status drops the old session.
        audioClient1?.stop()
        audioClient1 = nil
        #expect(await transportClosedIter.next() != nil)
        try await owner.requestSystemFallback()
        let stage = StagedNativeWriter()
        try stage.addTrack(id: "sys-1", label: "System", kind: "system", sampleRate: 8000, channels: 1)
        let nativeOffset = try #require(owner.snapshot.manifest.events?.last?.atMs)
        try stage.appendNative(id: "sys-1", pcm: Data(repeating: 2, count: 1600), offsetMs: nativeOffset)
        try await owner.activateNative(stage, side: .others, allowed: { true })
        #expect(owner.snapshot.isSystemFallback)

        try send(["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])
        await waitFrame()

        #expect(ownership.lostCalls.contains(.init(tabID: 22, callGeneration: "call-B")),
                "Lost-call ownership must hold call-B after reload continuation")
        #expect(!ownership.lostCalls.contains(.init(tabID: 22, callGeneration: "call-A")),
                "Lost-call ownership must no longer be bound to call-A")

        // Step 4: Policy sees system/lost fallback and call-B present -> asks to resume call-B!
        var resumeAskCount = 0
        let obs = BrowserCallPolicy.Observation(
            page: .present, rowPresent: true, sourceCount: 1, sourceCountKnown: true,
            heard: true, controlAlive: true, pcmLive: false, transportAlive: false,
            callGeneration: "call-B", controlConnection: peerID.uuidString, lostAt: 5.0
        )
        let action = BrowserCallPolicy.decide(pending: false, policy: &callPolicy, now: 6.0, obs, source: "system", reason: "lost", others: true, restoreReady: false) {
            resumeAskCount += 1
        }
        #expect(action == nil)
        #expect(resumeAskCount == 1, "BrowserCallPolicy must ask to resume call-B after reload continuation")

        // Step 5: Dispatch resumeMeeting with expectedGeneration == call-B -> extension receives resumeCapture for call-B
        // and broker accepts the resumed audio transport for call-B.
        let armedGeneration: String? = await withCheckedContinuation { continuation in
            service.resumeMeeting(key, captureID: "cap-reload-1", timelineOriginMs: originMs, owner: owner, expectedGeneration: callGeneration) { gen, reqID in
                broker.expectResume(owner, callGeneration: gen, ask: reqID.map { ($0, 6_000) })
                continuation.resume(returning: gen)
            }
        }
        #expect(armedGeneration == "call-B")

        let resumeCmd = try read()
        #expect(resumeCmd["type"]?.string == "command")
        #expect(resumeCmd["action"]?.string == "start")
        #expect(resumeCmd["tabId"]?.int == 22)
        #expect(resumeCmd["callGeneration"]?.string == "call-B")
        #expect(resumeCmd["resumeCapture"]?["captureId"]?.string == "cap-reload-1")

        let audioClient2 = try PipeEndpoint(root: root, role: .audio, browser: "Chrome", browserInstance: sharedBrowser)
        try audioClient2.send(try JSONSerialization.data(withJSONObject: [
            "type": "resume", "version": 1, "independent": true, "features": ["resume-capture-v1"],
            "captureId": "cap-reload-1", "timelineOriginMs": originMs, "callGeneration": "call-B"
        ]))
        let audioResumed = try JSONParser.parse(try #require(try audioClient2.receive(deadline: DispatchTime.now().uptimeNanoseconds + 3_000_000_000)))
        #expect(audioResumed["type"]?.string == "started")
        #expect(audioResumed["resumed"]?.bool == true)
        #expect(audioResumed["callGeneration"]?.string == "call-B")
        audioClient2.stop()

        try await broker.finish(owner)
    }

    @Test func disconnectStopReconnectManualRecordHangupDoesNotAutoDiscard() throws {
        let root = URL(fileURLWithPath: "/private/tmp/c2-dsrm-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        final class Clock: @unchecked Sendable { var ms: UInt64 = 10_000 }
        let clock = Clock()
        let received = DispatchSemaphore(value: 0)
        let disconnected = DispatchSemaphore(value: 0)
        let stopActionSeen = DispatchSemaphore(value: 0)

        final class State: @unchecked Sendable {
            let lock = NSLock()
            var latestPeer: UUID?
            var sawPeer = false
            var actions: [(BrowserMeetingKey, CallsV2Policy.Action, UUID?)] = []
        }
        let state = State()

        let service = BrowserControlService(
            changed: { snaps in
                let becameEmpty = state.lock.withLock { () -> Bool in
                    if let last = snaps.last?.id {
                        state.latestPeer = last
                        state.sawPeer = true
                        return false
                    }
                    if state.sawPeer {
                        state.sawPeer = false
                        return true
                    }
                    return false
                }
                if becameEmpty { disconnected.signal() }
            },
            completed: { _, _ in },
            clock: { clock.ms },
            received: { _ in received.signal() },
            requireCallsV2: true,
            diagnostics: CallDiagnosticHistory(storageURL: nil, wallClockMs: { 1_700_000_000_000 }, monotonicClockMs: { Int64(clock.ms) }),
            onCallsV2Action: { key, action, recID in
                state.lock.withLock { state.actions.append((key, action, recID)) }
                if case .stop = action { stopActionSeen.signal() }
            }
        )
        try service.start(root: root)
        defer { service.stop() }
        service.setAutoRecord(true, microphone: true)

        let sharedBrowser = BrowserInstance(pid: 8810, startSeconds: 1_700_000_000)
        func send(_ client: PipeEndpoint, _ obj: [String: Any]) throws {
            try client.send(try JSONSerialization.data(withJSONObject: obj))
        }
        func read(_ client: PipeEndpoint) throws -> JSON {
            let raw = try client.receive(deadline: DispatchTime.now().uptimeNanoseconds + 3_000_000_000)
            guard let data = raw else { throw BrowserIPCError.closed }
            return try JSONParser.parse(data)
        }
        func waitFrame() {
            #expect(received.wait(timeout: .now() + 3) == .success)
        }

        // 1. Connect and start an automatic recording on tab 14.
        var client1: PipeEndpoint? = try PipeEndpoint(root: root, role: .control, browser: "Chrome", browserInstance: sharedBrowser)
        try send(client1!, ["type": "hello", "version": 1, "extensionInstance": "ext-disc-stop",
                            "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]])
        #expect(try read(client1!)["type"]?.string == "configure")
        waitFrame()
        try send(client1!, ["type": "configured", "capabilities": ["calls-v2"]])
        waitFrame()
        try send(client1!, ["type": "meetings", "meetings": [[
            "tabId": 14, "title": "Standup", "url": "https://meet.google.com/disc-stop-manual",
            "sourceCount": 1, "heard": true, "service": "Google Meet", "hook": "ready", "callId": "call-ds-1"
        ]]])
        waitFrame()
        try send(client1!, ["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])
        let autoStartCmd = try read(client1!)
        #expect(autoStartCmd["action"]?.string == "start")
        let autoReq = try #require(autoStartCmd["requestId"]?.string)
        waitFrame()
        try send(client1!, [
            "type": "result", "requestId": autoReq, "ok": true,
            "status": [
                "type": "status", "recording": true, "tabId": 14, "path": NSNull(), "message": "Recording",
                "sessions": [["tabId": 14, "recording": true, "path": NSNull(), "message": "Recording", "captureId": "cap-ds-1"]]
            ]
        ])
        waitFrame()

        let peer1 = try #require(state.lock.withLock { state.latestPeer })
        let rec1 = UUID()
        service.associateRecording(rec1, key: BrowserMeetingKey(peer: peer1, tabID: 14), sinceMonotonicMs: 0)

        // 2. Disconnect while recording is active.
        client1?.stop()
        client1 = nil
        #expect(disconnected.wait(timeout: .now() + 3) == .success)

        // 3. User clicks Stop on the disconnected recording's key.
        clock.ms += 2_000
        service.stopMeeting(BrowserMeetingKey(peer: peer1, tabID: 14), captureID: "cap-ds-1", userInitiated: true, reason: .user, recordingID: rec1)
        #expect(stopActionSeen.wait(timeout: .now() + 3) == .success)

        // 4. Reconnect with the same extensionInstance while the same call is still active.
        let actionsBeforeReconnect = state.lock.withLock { state.actions.count }
        let client2 = try PipeEndpoint(root: root, role: .control, browser: "Chrome", browserInstance: sharedBrowser)
        try send(client2, ["type": "hello", "version": 1, "extensionInstance": "ext-disc-stop",
                           "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]])
        #expect(try read(client2)["type"]?.string == "configure")
        waitFrame()
        try send(client2, ["type": "configured", "capabilities": ["calls-v2"]])
        waitFrame()
        try send(client2, ["type": "meetings", "meetings": [[
            "tabId": 14, "title": "Standup", "url": "https://meet.google.com/disc-stop-manual",
            "sourceCount": 1, "heard": true, "service": "Google Meet", "hook": "ready", "callId": "call-ds-1"
        ]]])
        waitFrame()
        try send(client2, ["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])
        waitFrame()

        let autoStartsAfterReconnect = state.lock.withLock {
            state.actions[actionsBeforeReconnect...].filter {
                if case .start = $0.1 { return true }
                return false
            }
        }
        #expect(autoStartsAfterReconnect.isEmpty, "Stop during disconnect must suppress automatic restart after reconnect")

        // 5. User manually clicks Record on the same call.
        let peer2 = try #require(state.lock.withLock { state.latestPeer })
        let rec2 = UUID()
        clock.ms += 2_000
        service.recordMeeting(BrowserMeetingKey(peer: peer2, tabID: 14), microphone: true)
        let manualStartCmd = try read(client2)
        #expect(manualStartCmd["action"]?.string == "start")
        #expect(manualStartCmd["tabId"]?.int == 14)
        let manualReq = try #require(manualStartCmd["requestId"]?.string)
        try send(client2, [
            "type": "result", "requestId": manualReq, "ok": true,
            "status": [
                "type": "status", "recording": true, "tabId": 14, "path": NSNull(), "message": "Recording",
                "sessions": [["tabId": 14, "recording": true, "path": NSNull(), "message": "Recording", "captureId": "cap-ds-2"]]
            ]
        ])
        waitFrame()
        service.associateRecording(rec2, key: BrowserMeetingKey(peer: peer2, tabID: 14), sinceMonotonicMs: 0)

        // 6. Call hangs up after 5s with NO remote speech. Because this recording was manual,
        // it must stop normally and NEVER emit `.discard` (no automatic Trash).
        let actionsBeforeHangup = state.lock.withLock { state.actions.count }
        clock.ms += 5_000
        try send(client2, ["type": "callEnded", "tabId": 14, "callId": "call-ds-1", "reason": "peersClosed"])
        let stopCmd = try read(client2)
        #expect(stopCmd["action"]?.string == "stop")
        #expect(stopCmd["tabId"]?.int == 14)
        waitFrame()

        let hangupActions = state.lock.withLock { Array(state.actions[actionsBeforeHangup...]) }
        #expect(hangupActions.contains {
            if case let .stop(tabId, reason, _) = $0.1 { return tabId == 14 && reason == .callEnded }
            return false
        })
        #expect(!hangupActions.contains {
            if case .discard = $0.1 { return true }
            return false
        }, "Short, silent manual recording after disconnect->Stop->reconnect must NEVER be auto-discarded")
    }

    @Test func extensionReplacementWithActiveRecordingReconcilesWithoutStrandingOrBreakingProfileIsolation() throws {
        let root = URL(fileURLWithPath: "/private/tmp/c2-extact-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        final class Clock: @unchecked Sendable { var ms: UInt64 = 10_000 }
        let clock = Clock()
        let received = DispatchSemaphore(value: 0)
        let profileADisconnected = DispatchSemaphore(value: 0)

        final class State: @unchecked Sendable {
            let lock = NSLock()
            var peersByInstance: [String: UUID] = [:]
            var watchedPeer: UUID?
            var actions: [(BrowserMeetingKey, CallsV2Policy.Action, UUID?)] = []
        }
        let state = State()

        let service = BrowserControlService(
            changed: { snaps in
                let lostWatched = state.lock.withLock { () -> Bool in
                    for snap in snaps {
                        if let inst = snap.diagnostics.extensionInstance {
                            state.peersByInstance[inst] = snap.id
                        }
                    }
                    if let watched = state.watchedPeer, !snaps.contains(where: { $0.id == watched }) {
                        state.watchedPeer = nil
                        return true
                    }
                    return false
                }
                if lostWatched { profileADisconnected.signal() }
            },
            completed: { _, _ in },
            clock: { clock.ms },
            received: { _ in received.signal() },
            requireCallsV2: true,
            diagnostics: CallDiagnosticHistory(storageURL: nil, wallClockMs: { 1_700_000_000_000 }, monotonicClockMs: { Int64(clock.ms) }),
            onCallsV2Action: { key, action, recID in
                state.lock.withLock { state.actions.append((key, action, recID)) }
            }
        )
        try service.start(root: root)
        defer { service.stop() }
        service.setAutoRecord(true, microphone: true)

        let sharedBrowser = BrowserInstance(pid: 8820, startSeconds: 1_700_000_000)
        func send(_ client: PipeEndpoint, _ obj: [String: Any]) throws {
            try client.send(try JSONSerialization.data(withJSONObject: obj))
        }
        func read(_ client: PipeEndpoint) throws -> JSON {
            let raw = try client.receive(deadline: DispatchTime.now().uptimeNanoseconds + 3_000_000_000)
            guard let data = raw else { throw BrowserIPCError.closed }
            return try JSONParser.parse(data)
        }
        func waitFrame() {
            #expect(received.wait(timeout: .now() + 3) == .success)
        }

        // Profile B connects in the same browser and records tab 20.
        let profileB = try PipeEndpoint(root: root, role: .control, browser: "Chrome", browserInstance: sharedBrowser)
        try send(profileB, ["type": "hello", "version": 1, "extensionInstance": "profile-b",
                            "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]])
        #expect(try read(profileB)["type"]?.string == "configure")
        waitFrame()
        try send(profileB, ["type": "configured", "capabilities": ["calls-v2"]])
        waitFrame()
        try send(profileB, ["type": "meetings", "meetings": [[
            "tabId": 20, "title": "Profile B Call", "url": "https://meet.google.com/prof-b-call",
            "sourceCount": 1, "heard": true, "service": "Google Meet", "hook": "ready", "callId": "call-b-1"
        ]]])
        waitFrame()
        try send(profileB, ["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])
        let startB = try read(profileB)
        #expect(startB["action"]?.string == "start")
        #expect(startB["tabId"]?.int == 20)
        let reqB = try #require(startB["requestId"]?.string)
        waitFrame()
        try send(profileB, [
            "type": "result", "requestId": reqB, "ok": true,
            "status": ["type": "status", "recording": true, "tabId": 20, "path": NSNull(), "message": "Recording",
                       "sessions": [["tabId": 20, "recording": true, "path": NSNull(), "message": "Recording", "captureId": "cap-b-1"]]]
        ])
        waitFrame()
        let peerB = try #require(state.lock.withLock { state.peersByInstance["profile-b"] })
        let recB = UUID()
        service.associateRecording(recB, key: BrowserMeetingKey(peer: peerB, tabID: 20), sinceMonotonicMs: 0)

        // Part A: Profile A (ext-a-v1) starts recording tab 10, then reloads to ext-a-v2 while recording is still active.
        var profileA1: PipeEndpoint? = try PipeEndpoint(root: root, role: .control, browser: "Chrome", browserInstance: sharedBrowser)
        try send(profileA1!, ["type": "hello", "version": 1, "extensionInstance": "ext-a-v1",
                              "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]])
        #expect(try read(profileA1!)["type"]?.string == "configure")
        waitFrame()
        try send(profileA1!, ["type": "configured", "capabilities": ["calls-v2"]])
        waitFrame()
        try send(profileA1!, ["type": "meetings", "meetings": [[
            "tabId": 10, "title": "Profile A Call", "url": "https://meet.google.com/prof-a-call",
            "sourceCount": 1, "heard": true, "service": "Google Meet", "hook": "ready", "callId": "call-a-1"
        ]]])
        waitFrame()
        try send(profileA1!, ["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])
        let startA1 = try read(profileA1!)
        #expect(startA1["action"]?.string == "start")
        #expect(startA1["tabId"]?.int == 10)
        let reqA1 = try #require(startA1["requestId"]?.string)
        waitFrame()
        try send(profileA1!, [
            "type": "result", "requestId": reqA1, "ok": true,
            "status": ["type": "status", "recording": true, "tabId": 10, "path": NSNull(), "message": "Recording",
                       "sessions": [["tabId": 10, "recording": true, "path": NSNull(), "message": "Recording", "captureId": "cap-a-1"]]]
        ])
        waitFrame()
        let peerA1 = try #require(state.lock.withLock { state.peersByInstance["ext-a-v1"] })
        let recA1 = UUID()
        service.associateRecording(recA1, key: BrowserMeetingKey(peer: peerA1, tabID: 10), sinceMonotonicMs: 0)

        // Reload extension on Profile A (new extensionInstance ext-a-v2).
        state.lock.withLock { state.watchedPeer = peerA1 }
        profileA1?.stop()
        profileA1 = nil
        #expect(profileADisconnected.wait(timeout: .now() + 3) == .success)

        // Profile B sends a fresh meetings snapshot while Profile A is disconnected; must not touch Profile A.
        try send(profileB, ["type": "meetings", "meetings": [[
            "tabId": 20, "title": "Profile B Call", "url": "https://meet.google.com/prof-b-call",
            "sourceCount": 1, "heard": true, "service": "Google Meet", "hook": "ready", "callId": "call-b-1"
        ]]])
        waitFrame()

        let actionsBeforeA2 = state.lock.withLock { state.actions.count }
        var profileA2: PipeEndpoint? = try PipeEndpoint(root: root, role: .control, browser: "Chrome", browserInstance: sharedBrowser)
        try send(profileA2!, ["type": "hello", "version": 1, "extensionInstance": "ext-a-v2",
                              "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]])
        #expect(try read(profileA2!)["type"]?.string == "configure")
        waitFrame()
        try send(profileA2!, ["type": "configured", "capabilities": ["calls-v2"]])
        waitFrame()
        try send(profileA2!, ["type": "meetings", "meetings": [[
            "tabId": 10, "title": "Profile A Call", "url": "https://meet.google.com/prof-a-call",
            "sourceCount": 1, "heard": true, "service": "Google Meet", "hook": "ready", "callId": "call-a-1"
        ]]])
        waitFrame()
        try send(profileA2!, ["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])
        waitFrame()

        // Replacement must adopt the active recording without emitting a duplicate start.
        let startsOnA2 = state.lock.withLock {
            state.actions[actionsBeforeA2...].filter {
                if case .start = $0.1 { return true }
                return false
            }
        }
        #expect(startsOnA2.isEmpty, "Replacement connection must adopt active recording instead of starting a duplicate")

        // Call ends on replacement connection -> original recording recA1 must stop!
        clock.ms += 65_000
        try send(profileA2!, ["type": "callEnded", "tabId": 10, "callId": "call-a-1", "reason": "peersClosed"])
        let stopA2 = try read(profileA2!)
        #expect(stopA2["action"]?.string == "stop")
        #expect(stopA2["tabId"]?.int == 10)
        waitFrame()

        let actionsAfterEndA1 = state.lock.withLock { Array(state.actions[actionsBeforeA2...]) }
        #expect(actionsAfterEndA1.contains {
            if case let .stop(tabId, reason, _) = $0.1 { return tabId == 10 && reason == .callEnded && $0.2 == recA1 }
            return false
        }, "callEnded on replacement extensionInstance must stop the retained recording with its original recordingID")

        // Part B: Profile A (ext-a-v2) records tab 12 and also has idle meeting tab 13.
        // Extension reloads to ext-a-v3 while tab 12 disappears; replacement reports only tab 13.
        try send(profileA2!, ["type": "meetings", "meetings": [
            ["tabId": 12, "title": "Active Call", "url": "https://meet.google.com/prof-a-call2",
             "sourceCount": 1, "heard": true, "service": "Google Meet", "hook": "ready", "callId": "call-a-2"],
            ["tabId": 13, "title": "Lobby", "url": "https://meet.google.com/prof-a-lobby",
             "sourceCount": 0, "heard": false, "service": "Google Meet", "hook": "ready"]
        ]])
        let startA2 = try read(profileA2!)
        #expect(startA2["action"]?.string == "start")
        #expect(startA2["tabId"]?.int == 12)
        let reqA2 = try #require(startA2["requestId"]?.string)
        waitFrame()
        try send(profileA2!, [
            "type": "result", "requestId": reqA2, "ok": true,
            "status": ["type": "status", "recording": true, "tabId": 12, "path": NSNull(), "message": "Recording",
                       "sessions": [["tabId": 12, "recording": true, "path": NSNull(), "message": "Recording", "captureId": "cap-a-2"]]]
        ])
        waitFrame()
        let peerA2 = try #require(state.lock.withLock { state.peersByInstance["ext-a-v2"] })
        let recA2 = UUID()
        service.associateRecording(recA2, key: BrowserMeetingKey(peer: peerA2, tabID: 12), sinceMonotonicMs: 0)

        state.lock.withLock { state.watchedPeer = peerA2 }
        profileA2?.stop()
        profileA2 = nil
        #expect(profileADisconnected.wait(timeout: .now() + 3) == .success)

        let actionsBeforeA3 = state.lock.withLock { state.actions.count }
        let profileA3 = try PipeEndpoint(root: root, role: .control, browser: "Chrome", browserInstance: sharedBrowser)
        try send(profileA3, ["type": "hello", "version": 1, "extensionInstance": "ext-a-v3",
                             "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]])
        #expect(try read(profileA3)["type"]?.string == "configure")
        waitFrame()
        try send(profileA3, ["type": "configured", "capabilities": ["calls-v2"]])
        waitFrame()
        try send(profileA3, ["type": "meetings", "meetings": [[
            "tabId": 13, "title": "Lobby", "url": "https://meet.google.com/prof-a-lobby",
            "sourceCount": 0, "heard": false, "service": "Google Meet", "hook": "ready"
        ]]])
        waitFrame()
        try send(profileA3, ["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])
        waitFrame()

        let actionsAfterA3 = state.lock.withLock { Array(state.actions[actionsBeforeA3...]) }
        #expect(actionsAfterA3.contains {
            if case let .stop(tabId, reason, _) = $0.1 { return tabId == 12 && reason == .pageGone && $0.2 == recA2 }
            return false
        }, "Replacement snapshot missing a vanished tab must stop its retained recording with pageGone")

        // Profile B's recording on tab 20 must NEVER have been stopped throughout Profile A's reloads.
        let profileBStops = state.lock.withLock {
            state.actions.filter {
                if case let .stop(tabId, _, _) = $0.1 { return tabId == 20 }
                return false
            }
        }
        #expect(profileBStops.isEmpty, "Profile isolation must protect Profile B's recording across Profile A's reloads")
        _ = profileB
    }

    @Test func emptyExtensionReplacementWithoutProfileContinuityLeavesOtherProfileUntouched() throws {
        let root = URL(fileURLWithPath: "/private/tmp/c2-extempty-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        final class Clock: @unchecked Sendable { var ms: UInt64 = 10_000 }
        let clock = Clock()
        let received = DispatchSemaphore(value: 0)
        let watchedDisconnected = DispatchSemaphore(value: 0)

        final class State: @unchecked Sendable {
            let lock = NSLock()
            var peersByInstance: [String: UUID] = [:]
            var watchedPeers: Set<UUID> = []
            var actions: [(BrowserMeetingKey, CallsV2Policy.Action, UUID?)] = []
        }
        let state = State()

        let service = BrowserControlService(
            changed: { snaps in
                let lostAllWatched = state.lock.withLock { () -> Bool in
                    for snap in snaps {
                        if let inst = snap.diagnostics.extensionInstance {
                            state.peersByInstance[inst] = snap.id
                        }
                    }
                    if !state.watchedPeers.isEmpty && state.watchedPeers.allSatisfy({ id in !snaps.contains(where: { $0.id == id }) }) {
                        state.watchedPeers.removeAll()
                        return true
                    }
                    return false
                }
                if lostAllWatched { watchedDisconnected.signal() }
            },
            completed: { _, _ in },
            clock: { clock.ms },
            received: { _ in received.signal() },
            requireCallsV2: true,
            diagnostics: CallDiagnosticHistory(storageURL: nil, wallClockMs: { 1_700_000_000_000 }, monotonicClockMs: { Int64(clock.ms) }),
            onCallsV2Action: { key, action, recID in
                state.lock.withLock { state.actions.append((key, action, recID)) }
            }
        )
        try service.start(root: root)
        defer { service.stop() }
        service.setAutoRecord(true, microphone: true)

        let sharedBrowser = BrowserInstance(pid: 8825, startSeconds: 1_700_000_000)
        let capabilities = ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]
        func send(_ client: PipeEndpoint, _ obj: [String: Any]) throws {
            try client.send(try JSONSerialization.data(withJSONObject: obj))
        }
        func read(_ client: PipeEndpoint) throws -> JSON {
            let raw = try client.receive(deadline: DispatchTime.now().uptimeNanoseconds + 3_000_000_000)
            guard let data = raw else { throw BrowserIPCError.closed }
            return try JSONParser.parse(data)
        }
        func waitFrame() {
            #expect(received.wait(timeout: .now() + 3) == .success)
        }

        // Idle Profile B (ext-b-v1) in the same browser process.
        var profileB1: PipeEndpoint? = try PipeEndpoint(root: root, role: .control, browser: "Chrome", browserInstance: sharedBrowser)
        try send(profileB1!, ["type": "hello", "version": 1, "extensionInstance": "ext-b-v1", "capabilities": capabilities])
        #expect(try read(profileB1!)["type"]?.string == "configure")
        waitFrame()
        try send(profileB1!, ["type": "configured", "capabilities": ["calls-v2"]])
        waitFrame()
        try send(profileB1!, ["type": "meetings", "meetings": []])
        waitFrame()
        try send(profileB1!, ["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])
        waitFrame()
        let peerB1 = try #require(state.lock.withLock { state.peersByInstance["ext-b-v1"] })

        // Recording Profile A (ext-a-v1) records tab 10.
        var profileA1: PipeEndpoint? = try PipeEndpoint(root: root, role: .control, browser: "Chrome", browserInstance: sharedBrowser)
        try send(profileA1!, ["type": "hello", "version": 1, "extensionInstance": "ext-a-v1", "capabilities": capabilities])
        #expect(try read(profileA1!)["type"]?.string == "configure")
        waitFrame()
        try send(profileA1!, ["type": "configured", "capabilities": ["calls-v2"]])
        waitFrame()
        try send(profileA1!, ["type": "meetings", "meetings": [[
            "tabId": 10, "title": "Profile A Call", "url": "https://meet.google.com/prof-a-only",
            "sourceCount": 1, "heard": true, "service": "Google Meet", "hook": "ready", "callId": "call-a-only-1"
        ]]])
        waitFrame()
        try send(profileA1!, ["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])
        let startA1 = try read(profileA1!)
        #expect(startA1["action"]?.string == "start")
        let reqA1 = try #require(startA1["requestId"]?.string)
        waitFrame()
        try send(profileA1!, [
            "type": "result", "requestId": reqA1, "ok": true,
            "status": ["type": "status", "recording": true, "tabId": 10, "path": NSNull(), "message": "Recording",
                       "sessions": [["tabId": 10, "recording": true, "path": NSNull(), "message": "Recording", "captureId": "cap-a-only-1"]]]
        ])
        waitFrame()
        let peerA1 = try #require(state.lock.withLock { state.peersByInstance["ext-a-v1"] })
        let recA1 = UUID()
        service.associateRecording(recA1, key: BrowserMeetingKey(peer: peerA1, tabID: 10), sinceMonotonicMs: 0)

        // Extension update disconnects both Profile A (recording) and Profile B (idle) within the 60 s window.
        clock.ms += 5_000
        state.lock.withLock { state.watchedPeers = [peerA1, peerB1] }
        profileA1?.stop()
        profileA1 = nil
        profileB1?.stop()
        profileB1 = nil
        #expect(watchedDisconnected.wait(timeout: .now() + 3) == .success)

        // Idle Profile B's replacement (ext-b-v2) reconnects FIRST with an empty snapshot.
        // Without positive profile continuity, it MUST NOT adopt or stop Profile A's live recording.
        let actionsBeforeB2 = state.lock.withLock { state.actions.count }
        let profileB2 = try PipeEndpoint(root: root, role: .control, browser: "Chrome", browserInstance: sharedBrowser)
        try send(profileB2, ["type": "hello", "version": 1, "extensionInstance": "ext-b-v2", "capabilities": capabilities])
        #expect(try read(profileB2)["type"]?.string == "configure")
        waitFrame()
        try send(profileB2, ["type": "configured", "capabilities": ["calls-v2"]])
        waitFrame()
        try send(profileB2, ["type": "meetings", "meetings": []])
        waitFrame()
        try send(profileB2, ["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])
        waitFrame()

        let actionsAfterB2 = state.lock.withLock { Array(state.actions[actionsBeforeB2...]) }
        #expect(actionsAfterB2.isEmpty, "Idle profile's empty replacement must leave another profile's live recording untouched")

        // Recording Profile A's replacement (ext-a-v2) arrives with tab 10 (positive tab continuity).
        let profileA2 = try PipeEndpoint(root: root, role: .control, browser: "Chrome", browserInstance: sharedBrowser)
        try send(profileA2, ["type": "hello", "version": 1, "extensionInstance": "ext-a-v2", "capabilities": capabilities])
        #expect(try read(profileA2)["type"]?.string == "configure")
        waitFrame()
        try send(profileA2, ["type": "configured", "capabilities": ["calls-v2"]])
        waitFrame()
        try send(profileA2, ["type": "meetings", "meetings": [[
            "tabId": 10, "title": "Profile A Call", "url": "https://meet.google.com/prof-a-only",
            "sourceCount": 1, "heard": true, "service": "Google Meet", "hook": "ready", "callId": "call-a-only-1"
        ]]])
        waitFrame()
        try send(profileA2, ["type": "status", "recording": true, "tabId": 10, "path": NSNull(), "message": "Recording",
                             "sessions": [["tabId": 10, "recording": true, "path": NSNull(), "message": "Recording", "captureId": "cap-a-only-1"]]])
        waitFrame()

        let actionsAfterA2Reconnect = state.lock.withLock { Array(state.actions[actionsBeforeB2...]) }
        #expect(actionsAfterA2Reconnect.isEmpty, "Profile A's live recording must remain uninterrupted when Profile A reconnects")

        // Later callEnded on Profile A's replacement stops recA1 properly.
        clock.ms += 65_000
        try send(profileA2, ["type": "callEnded", "tabId": 10, "callId": "call-a-only-1", "reason": "peersClosed"])
        let stopA = try read(profileA2)
        #expect(stopA["action"]?.string == "stop")
        #expect(stopA["tabId"]?.int == 10)
        waitFrame()

        let finalActions = state.lock.withLock { Array(state.actions[actionsBeforeB2...]) }
        #expect(finalActions.contains {
            if case let .stop(tabId, reason, _) = $0.1 { return tabId == 10 && reason == .callEnded && $0.2 == recA1 }
            return false
        }, "Profile A's replacement must retain and stop recA1 when the call actually ends")
        _ = (profileB2, profileA2)
    }

    @Test func tabHoldExpiryDuringAnotherTabsEventScopesRecordingIDOverrideToOriginTab() throws {
        let root = URL(fileURLWithPath: "/private/tmp/c2-twotab-exp-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        final class Clock: @unchecked Sendable { var ms: UInt64 = 10_000 }
        let clock = Clock()
        let received = DispatchSemaphore(value: 0)

        final class State: @unchecked Sendable {
            let lock = NSLock()
            var latestPeers: [BrowserControlPeerSnapshot] = []
            var actions: [(BrowserMeetingKey, CallsV2Policy.Action, UUID?)] = []
        }
        let state = State()

        let service = BrowserControlService(
            changed: { snaps in
                state.lock.withLock { state.latestPeers = snaps }
            },
            completed: { _, _ in },
            clock: { clock.ms },
            received: { _ in received.signal() },
            requireCallsV2: true,
            diagnostics: CallDiagnosticHistory(storageURL: nil, wallClockMs: { 1_700_000_000_000 }, monotonicClockMs: { Int64(clock.ms) }),
            onCallsV2Action: { key, action, recID in
                state.lock.withLock { state.actions.append((key, action, recID)) }
            }
        )
        try service.start(root: root)
        defer { service.stop() }
        service.setAutoRecord(true, microphone: true)

        let client = try PipeEndpoint(root: root, role: .control, browser: "Chrome")
        func send(_ obj: [String: Any]) throws {
            try client.send(try JSONSerialization.data(withJSONObject: obj))
        }
        func read() throws -> JSON {
            let raw = try client.receive(deadline: DispatchTime.now().uptimeNanoseconds + 3_000_000_000)
            guard let data = raw else { throw BrowserIPCError.closed }
            return try JSONParser.parse(data)
        }
        func waitFrame() {
            #expect(received.wait(timeout: .now() + 3) == .success)
        }

        try send(["type": "hello", "version": 1, "extensionInstance": "inst-twotab-1",
                  "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]])
        #expect(try read()["type"]?.string == "configure")
        waitFrame()
        try send(["type": "configured", "capabilities": ["calls-v2"]])
        waitFrame()
        try send(["type": "meetings", "meetings": [
            ["tabId": 10, "title": "Call A", "url": "https://meet.google.com/tab-a", "sourceCount": 1, "heard": true, "service": "Google Meet", "hook": "ready", "callId": "call-a-1"],
            ["tabId": 20, "title": "Lobby B", "url": "https://meet.google.com/tab-b", "sourceCount": 0, "heard": false, "service": "Google Meet", "hook": "ready"]
        ]])
        waitFrame()
        try send(["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])
        let startA = try read()
        #expect(startA["action"]?.string == "start")
        #expect(startA["tabId"]?.int == 10)
        let reqA = try #require(startA["requestId"]?.string)
        waitFrame()
        try send([
            "type": "result", "requestId": reqA, "ok": true,
            "status": ["type": "status", "recording": true, "tabId": 10, "path": NSNull(), "message": "Recording",
                       "sessions": [["tabId": 10, "recording": true, "path": NSNull(), "message": "Recording", "captureId": "cap-a-1"]]]
        ])
        waitFrame()

        let peer = try #require(state.lock.withLock { state.latestPeers.first })
        let keyA = BrowserMeetingKey(peer: peer.id, tabID: 10)
        let keyB = BrowserMeetingKey(peer: peer.id, tabID: 20)
        let recA = UUID()
        let recB = UUID()
        service.associateRecording(recA, key: keyA, sinceMonotonicMs: 0)

        // Tab A reloads at t=15_000 -> hold deadline is 45_000 (within 60 s false-start window, no remote speech).
        clock.ms = 15_000
        try send(["type": "callEnded", "tabId": 10, "callId": "call-a-1", "reason": "reloaded"])
        waitFrame()

        // Tab B starts manual recording before its callStarted arrives.
        clock.ms = 20_000
        service.recordMeeting(keyB, microphone: true)
        let startB = try read()
        #expect(startB["action"]?.string == "start")
        #expect(startB["tabId"]?.int == 20)
        let reqB = try #require(startB["requestId"]?.string)
        try send([
            "type": "result", "requestId": reqB, "ok": true,
            "status": ["type": "status", "recording": true, "tabId": 10, "path": NSNull(), "message": "Recording",
                       "sessions": [
                           ["tabId": 10, "recording": true, "path": NSNull(), "message": "Recording", "captureId": "cap-a-1"],
                           ["tabId": 20, "recording": true, "path": NSNull(), "message": "Recording", "captureId": "cap-b-1"]
                       ]]
        ])
        waitFrame()
        service.associateRecording(recB, key: keyB, sinceMonotonicMs: 20_000)

        // Advance past Tab A's hold deadline (45_000), then deliver callStarted for Tab B.
        clock.ms = 46_000
        let actionsBefore = state.lock.withLock { state.actions.count }
        try send(["type": "callStarted", "tabId": 20, "callId": "call-b-1"])
        let stopA = try read()
        #expect(stopA["action"]?.string == "stop")
        #expect(stopA["tabId"]?.int == 10)
        waitFrame()

        let emitted = state.lock.withLock { Array(state.actions[actionsBefore...]) }
        let peersNow = state.lock.withLock { state.latestPeers }
        let stopAction = try #require(emitted.first {
            if case let .stop(tabId, reason, _) = $0.1 { return tabId == 10 && reason == .pageGone }
            return false
        })
        let discardAction = try #require(emitted.first {
            if case let .discard(tabId, _) = $0.1 { return tabId == 10 }
            return false
        })
        #expect(stopAction.2 == recA, "Tab A's expired-hold stop must carry recA, never Tab B's recB")
        #expect(discardAction.2 == recA, "Tab A's expired-hold discard must carry recA, never Tab B's recB")
        #expect(CallsV2CaptureMatcher.matchesAction(captureID: recA, captureKey: keyA, capturePeerScope: peer.peerScope, actionKey: stopAction.0, actionRecordingID: stopAction.2, peers: peersNow))
        #expect(!CallsV2CaptureMatcher.matchesAction(captureID: recB, captureKey: keyB, capturePeerScope: peer.peerScope, actionKey: stopAction.0, actionRecordingID: stopAction.2, peers: peersNow))
        #expect(!CallsV2CaptureMatcher.matchesAction(captureID: recB, captureKey: keyB, capturePeerScope: peer.peerScope, actionKey: discardAction.0, actionRecordingID: discardAction.2, peers: peersNow))
        #expect(!emitted.contains { $0.0.tabID == 20 || $0.2 == recB }, "Tab B's manual recording must remain untouched")
    }

    @Test func manualRecordAppliesPendingExpiryActionsBeforeIssuingManualStart() throws {
        let root = URL(fileURLWithPath: "/private/tmp/c2-manual-exp-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        final class Clock: @unchecked Sendable { var ms: UInt64 = 10_000 }
        let clock = Clock()
        let received = DispatchSemaphore(value: 0)

        final class State: @unchecked Sendable {
            let lock = NSLock()
            var latestPeer: UUID?
            var actions: [(BrowserMeetingKey, CallsV2Policy.Action, UUID?)] = []
        }
        let state = State()

        let service = BrowserControlService(
            changed: { snaps in
                if let first = snaps.first?.id {
                    state.lock.withLock { state.latestPeer = first }
                }
            },
            completed: { _, _ in },
            clock: { clock.ms },
            received: { _ in received.signal() },
            requireCallsV2: true,
            diagnostics: CallDiagnosticHistory(storageURL: nil, wallClockMs: { 1_700_000_000_000 }, monotonicClockMs: { Int64(clock.ms) }),
            onCallsV2Action: { key, action, recID in
                state.lock.withLock { state.actions.append((key, action, recID)) }
            }
        )
        try service.start(root: root)
        defer { service.stop() }
        service.setAutoRecord(true, microphone: true)

        let client = try PipeEndpoint(root: root, role: .control, browser: "Chrome")
        func send(_ obj: [String: Any]) throws {
            try client.send(try JSONSerialization.data(withJSONObject: obj))
        }
        func read() throws -> JSON {
            let raw = try client.receive(deadline: DispatchTime.now().uptimeNanoseconds + 3_000_000_000)
            guard let data = raw else { throw BrowserIPCError.closed }
            return try JSONParser.parse(data)
        }
        func waitFrame() {
            #expect(received.wait(timeout: .now() + 3) == .success)
        }

        try send(["type": "hello", "version": 1, "extensionInstance": "inst-manual-exp",
                  "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]])
        #expect(try read()["type"]?.string == "configure")
        waitFrame()
        try send(["type": "configured", "capabilities": ["calls-v2"]])
        waitFrame()
        try send(["type": "meetings", "meetings": [
            ["tabId": 10, "title": "Call A", "url": "https://meet.google.com/manual-a", "sourceCount": 1, "heard": true, "service": "Google Meet", "hook": "ready", "callId": "call-ma-1"],
            ["tabId": 20, "title": "Lobby B", "url": "https://meet.google.com/manual-b", "sourceCount": 0, "heard": false, "service": "Google Meet", "hook": "ready"],
            ["tabId": 30, "title": "Lobby C", "url": "https://meet.google.com/manual-c", "sourceCount": 0, "heard": false, "service": "Google Meet", "hook": "ready"]
        ]])
        waitFrame()
        try send(["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])
        let startA = try read()
        #expect(startA["action"]?.string == "start")
        #expect(startA["tabId"]?.int == 10)
        let reqA = try #require(startA["requestId"]?.string)
        waitFrame()
        try send([
            "type": "result", "requestId": reqA, "ok": true,
            "status": ["type": "status", "recording": true, "tabId": 10, "path": NSNull(), "message": "Recording",
                       "sessions": [["tabId": 10, "recording": true, "path": NSNull(), "message": "Recording", "captureId": "cap-ma-1"]]]
        ])
        waitFrame()

        let peerID = try #require(state.lock.withLock { state.latestPeer })
        let recA = UUID()
        service.associateRecording(recA, key: BrowserMeetingKey(peer: peerID, tabID: 10), sinceMonotonicMs: 0)

        // Tab A reloads at t=15_000 -> hold deadline is 45_000.
        clock.ms = 15_000
        try send(["type": "callEnded", "tabId": 10, "callId": "call-ma-1", "reason": "reloaded"])
        waitFrame()

        // Advance past Tab A's reload deadline WITHOUT running timer ticks, then manually record Tab B.
        clock.ms = 50_000
        let actionsBeforeManual = state.lock.withLock { state.actions.count }
        service.recordMeeting(BrowserMeetingKey(peer: peerID, tabID: 20), microphone: true)

        // Ordering: expired stop for Tab A MUST be sent BEFORE manual start for Tab B.
        let firstCmd = try read()
        #expect(firstCmd["action"]?.string == "stop")
        #expect(firstCmd["tabId"]?.int == 10)
        let secondCmd = try read()
        #expect(secondCmd["action"]?.string == "start")
        #expect(secondCmd["tabId"]?.int == 20)

        let actionsAfterManual = state.lock.withLock { Array(state.actions[actionsBeforeManual...]) }
        #expect(actionsAfterManual.contains {
            if case let .stop(tabId, reason, _) = $0.1 { return tabId == 10 && reason == .pageGone && $0.2 == recA }
            return false
        }, "Manual Record must emit expired stop action for Tab A before starting Tab B")

        // Acknowledge stopA and startB, then also verify popup recordRequest(.start) applies pending expiry first.
        let stopReqA = try #require(firstCmd["requestId"]?.string)
        let startReqB = try #require(secondCmd["requestId"]?.string)
        try send(["type": "result", "requestId": stopReqA, "ok": true,
                  "status": ["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []]])
        waitFrame()
        try send(["type": "result", "requestId": startReqB, "ok": true,
                  "status": ["type": "status", "recording": true, "tabId": 20, "path": NSNull(), "message": "Recording",
                             "sessions": [["tabId": 20, "recording": true, "path": NSNull(), "message": "Recording", "captureId": "cap-mb-1"]]]])
        waitFrame()

        let recB = UUID()
        service.associateRecording(recB, key: BrowserMeetingKey(peer: peerID, tabID: 20), sinceMonotonicMs: 50_000)
        try send(["type": "callStarted", "tabId": 20, "callId": "call-mb-1"])
        waitFrame()
        clock.ms = 55_000
        try send(["type": "callEnded", "tabId": 20, "callId": "call-mb-1", "reason": "reloaded"])
        waitFrame()

        // Advance past Tab B's hold deadline (85_000), then trigger popup manual start on Tab C.
        clock.ms = 90_000
        let actionsBeforePopup = state.lock.withLock { state.actions.count }
        try send(["type": "recordRequest", "requestId": "popup-start-c", "tabId": 30, "action": "start"])
        let popupFirst = try read()
        #expect(popupFirst["action"]?.string == "stop")
        #expect(popupFirst["tabId"]?.int == 20)
        let popupReply = try read()
        #expect(popupReply["type"]?.string == "recordRequestResult")
        #expect(popupReply["requestId"]?.string == "popup-start-c")
        #expect(popupReply["ok"]?.bool == true)
        let popupStartC = try read()
        #expect(popupStartC["action"]?.string == "start")
        #expect(popupStartC["tabId"]?.int == 30)
        waitFrame()

        let actionsAfterPopup = state.lock.withLock { Array(state.actions[actionsBeforePopup...]) }
        #expect(actionsAfterPopup.contains {
            if case let .stop(tabId, reason, _) = $0.1 { return tabId == 20 && reason == .pageGone && $0.2 == recB }
            return false
        }, "Popup manual Record must also emit expired stop action before starting Tab C")
    }

    @Test func popupStopBetweenFalseStartTerminationAndFinalSaveCancelsAutomaticDiscard() throws {
        let root = URL(fileURLWithPath: "/private/tmp/c2-popup-drain-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        final class Clock: @unchecked Sendable { var ms: UInt64 = 10_000 }
        let clock = Clock()
        let received = DispatchSemaphore(value: 0)
        let userStopDelivered = DispatchSemaphore(value: 0)

        final class State: @unchecked Sendable {
            let lock = NSLock()
            var latestPeers: [BrowserControlPeerSnapshot] = []
            var actions: [(BrowserMeetingKey, CallsV2Policy.Action, UUID?)] = []
            var discardState = CallsV2DiscardState()
            var alreadyStopping = false
            var stoppingUserInitiated = false
            var trackedRecID: UUID?
            var trackedKey: BrowserMeetingKey?
        }
        let state = State()

        let service = BrowserControlService(
            changed: { snaps in
                state.lock.withLock { state.latestPeers = snaps }
            },
            completed: { _, _ in },
            clock: { clock.ms },
            received: { _ in received.signal() },
            requireCallsV2: true,
            diagnostics: CallDiagnosticHistory(storageURL: nil, wallClockMs: { 1_700_000_000_000 }, monotonicClockMs: { Int64(clock.ms) }),
            onCallsV2Action: { key, action, recID in
                let signalUserStop = state.lock.withLock { () -> Bool in
                    state.actions.append((key, action, recID))
                    guard let trackedID = state.trackedRecID else { return false }
                    let matched = CallsV2CaptureMatcher.matchesAction(
                        captureID: trackedID,
                        captureKey: state.trackedKey,
                        capturePeerScope: state.latestPeers.first(where: { $0.id == state.trackedKey?.peer })?.peerScope,
                        actionKey: key,
                        actionRecordingID: recID,
                        peers: state.latestPeers
                    )
                    guard matched else { return false }
                    switch action {
                    case let .stop(_, reason, _):
                        if CallsV2CaptureMatcher.shouldDeliverStop(reason: reason, alreadyStopping: state.alreadyStopping) {
                            state.alreadyStopping = true
                            if reason == .user {
                                state.stoppingUserInitiated = true
                                state.discardState.markUserStop()
                                return true
                            }
                        }
                    case .discard:
                        state.discardState.markAutomaticDiscard(hasRemoteSpeech: false)
                        state.alreadyStopping = true
                    default:
                        break
                    }
                    return false
                }
                if signalUserStop { userStopDelivered.signal() }
            }
        )
        try service.start(root: root)
        defer { service.stop() }
        service.setAutoRecord(true, microphone: true)

        let client = try PipeEndpoint(root: root, role: .control, browser: "Chrome")
        func send(_ obj: [String: Any]) throws {
            try client.send(try JSONSerialization.data(withJSONObject: obj))
        }
        func read() throws -> JSON {
            let raw = try client.receive(deadline: DispatchTime.now().uptimeNanoseconds + 3_000_000_000)
            guard let data = raw else { throw BrowserIPCError.closed }
            return try JSONParser.parse(data)
        }
        func waitFrame() {
            #expect(received.wait(timeout: .now() + 3) == .success)
        }

        try send(["type": "hello", "version": 1, "extensionInstance": "inst-popup-drain",
                  "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]])
        #expect(try read()["type"]?.string == "configure")
        waitFrame()
        try send(["type": "configured", "capabilities": ["calls-v2"]])
        waitFrame()
        try send(["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])
        waitFrame()

        try send(["type": "callStarted", "tabId": 10, "callId": "call-fs-drain"])
        let startCmd = try read()
        #expect(startCmd["action"]?.string == "start")
        let startReqID = try #require(startCmd["requestId"]?.string)
        waitFrame()
        try send([
            "type": "result", "requestId": startReqID, "ok": true,
            "status": ["type": "status", "recording": true, "tabId": 10, "path": NSNull(), "message": "Recording",
                       "sessions": [["tabId": 10, "recording": true, "path": NSNull(), "message": "Recording", "captureId": "cap-fs-drain"]]]
        ])
        waitFrame()

        let peerID = try #require(state.lock.withLock { state.latestPeers.first?.id })
        let key = BrowserMeetingKey(peer: peerID, tabID: 10)
        let recID = UUID()
        state.lock.withLock {
            state.trackedRecID = recID
            state.trackedKey = key
        }
        service.associateRecording(recID, key: key, sinceMonotonicMs: 0)

        // False-start callEnded arrives at t=15_000 (< 60 s, no remote speech), removing the policy entry
        // while capture drainage is still in progress (clearRecordingAssociation has NOT been called yet).
        clock.ms = 15_000
        try send(["type": "callEnded", "tabId": 10, "callId": "call-fs-drain", "reason": "peersClosed"])
        let autoStopCmd = try read()
        #expect(autoStopCmd["action"]?.string == "stop")
        waitFrame()

        let armedBeforePopup = state.lock.withLock {
            state.discardState.shouldTrashOnSave(finalHasRemoteSpeech: false, stoppingUserInitiated: state.stoppingUserInitiated)
        }
        #expect(armedBeforePopup, "Automatic false-start discard must be armed while draining")

        // User clicks Stop in the popup during capture drainage (between automatic termination and final save).
        clock.ms = 16_000
        try send(["type": "recordRequest", "requestId": "popup-stop-drain", "tabId": 10, "action": "stop", "captureId": "cap-fs-drain"])
        let popupReply = try read()
        #expect(popupReply["type"]?.string == "recordRequestResult")
        #expect(popupReply["requestId"]?.string == "popup-stop-drain")
        #expect(popupReply["ok"]?.bool == true)
        waitFrame()
        #expect(userStopDelivered.wait(timeout: .now() + 3) == .success,
                "Popup Stop during drainage must propagate explicit user-stop intent by recording UUID")

        let (shouldTrashAfterPopup, userStopAction) = state.lock.withLock { () -> (Bool, (BrowserMeetingKey, CallsV2Policy.Action, UUID?)?) in
            let trash = state.discardState.shouldTrashOnSave(finalHasRemoteSpeech: false, stoppingUserInitiated: state.stoppingUserInitiated)
            let action = state.actions.last {
                if case let .stop(tabId, reason, _) = $0.1 { return tabId == 10 && reason == .user }
                return false
            }
            return (trash, action)
        }
        #expect(userStopAction?.2 == recID, "Propagated popup Stop action must carry the draining recording UUID")
        #expect(!shouldTrashAfterPopup, "Popup Stop during drainage must cancel automatic false-start discard before final save")

        service.clearRecordingAssociation(recID, key: key)
    }

    @Test func popupStopAdvancingExpiredReloadHoldRetainsRecording() throws {
        let root = URL(fileURLWithPath: "/private/tmp/c2-popup-hold-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        final class Clock: @unchecked Sendable { var ms: UInt64 = 10_000 }
        let clock = Clock()
        let received = DispatchSemaphore(value: 0)
        let userStopDelivered = DispatchSemaphore(value: 0)

        final class State: @unchecked Sendable {
            let lock = NSLock()
            var latestPeers: [BrowserControlPeerSnapshot] = []
            var actions: [(BrowserMeetingKey, CallsV2Policy.Action, UUID?)] = []
            var discardState = CallsV2DiscardState()
            var alreadyStopping = false
            var stoppingUserInitiated = false
            var trackedRecID: UUID?
            var trackedKey: BrowserMeetingKey?
        }
        let state = State()

        let service = BrowserControlService(
            changed: { snaps in
                state.lock.withLock { state.latestPeers = snaps }
            },
            completed: { _, _ in },
            clock: { clock.ms },
            received: { _ in received.signal() },
            requireCallsV2: true,
            diagnostics: CallDiagnosticHistory(storageURL: nil, wallClockMs: { 1_700_000_000_000 }, monotonicClockMs: { Int64(clock.ms) }),
            onCallsV2Action: { key, action, recID in
                let signalUserStop = state.lock.withLock { () -> Bool in
                    state.actions.append((key, action, recID))
                    guard let trackedID = state.trackedRecID else { return false }
                    let matched = CallsV2CaptureMatcher.matchesAction(
                        captureID: trackedID,
                        captureKey: state.trackedKey,
                        capturePeerScope: state.latestPeers.first(where: { $0.id == state.trackedKey?.peer })?.peerScope,
                        actionKey: key,
                        actionRecordingID: recID,
                        peers: state.latestPeers
                    )
                    guard matched else { return false }
                    switch action {
                    case let .stop(_, reason, _):
                        if CallsV2CaptureMatcher.shouldDeliverStop(reason: reason, alreadyStopping: state.alreadyStopping) {
                            state.alreadyStopping = true
                            if reason == .user {
                                state.stoppingUserInitiated = true
                                state.discardState.markUserStop()
                                return true
                            }
                        }
                    case .discard:
                        state.discardState.markAutomaticDiscard(hasRemoteSpeech: false)
                        state.alreadyStopping = true
                    default:
                        break
                    }
                    return false
                }
                if signalUserStop { userStopDelivered.signal() }
            }
        )
        try service.start(root: root)
        defer { service.stop() }
        service.setAutoRecord(true, microphone: true)

        let client = try PipeEndpoint(root: root, role: .control, browser: "Chrome")
        func send(_ obj: [String: Any]) throws {
            try client.send(try JSONSerialization.data(withJSONObject: obj))
        }
        func read() throws -> JSON {
            let raw = try client.receive(deadline: DispatchTime.now().uptimeNanoseconds + 3_000_000_000)
            guard let data = raw else { throw BrowserIPCError.closed }
            return try JSONParser.parse(data)
        }
        func waitFrame() {
            #expect(received.wait(timeout: .now() + 3) == .success)
        }

        try send(["type": "hello", "version": 1, "extensionInstance": "inst-popup-hold",
                  "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]])
        #expect(try read()["type"]?.string == "configure")
        waitFrame()
        try send(["type": "configured", "capabilities": ["calls-v2"]])
        waitFrame()
        try send(["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])
        waitFrame()

        try send(["type": "callStarted", "tabId": 10, "callId": "call-hold-exp"])
        let startCmd = try read()
        #expect(startCmd["action"]?.string == "start")
        let startReqID = try #require(startCmd["requestId"]?.string)
        waitFrame()
        try send([
            "type": "result", "requestId": startReqID, "ok": true,
            "status": ["type": "status", "recording": true, "tabId": 10, "path": NSNull(), "message": "Recording",
                       "sessions": [["tabId": 10, "recording": true, "path": NSNull(), "message": "Recording", "captureId": "cap-hold-exp"]]]
        ])
        waitFrame()

        let peerID = try #require(state.lock.withLock { state.latestPeers.first?.id })
        let key = BrowserMeetingKey(peer: peerID, tabID: 10)
        let recID = UUID()
        state.lock.withLock {
            state.trackedRecID = recID
            state.trackedKey = key
        }
        service.associateRecording(recID, key: key, sinceMonotonicMs: 0)

        // Reload arrives at t=15_000 -> hold deadline is 45_000 (duration 35 s < 60 s false-start threshold, no remote speech).
        clock.ms = 15_000
        try send(["type": "callEnded", "tabId": 10, "callId": "call-hold-exp", "reason": "reloaded"])
        waitFrame()

        // Advance past the reload-hold deadline WITHOUT running heartbeat/timer ticks, then click popup Stop.
        // userStop() expires the hold first (.stop(reason: .pageGone) + .discard), so ControlService must still
        // emit the explicit .stop(reason: .user) callback so CaptureCollection retains the recording.
        clock.ms = 50_000
        try send(["type": "recordRequest", "requestId": "popup-stop-hold", "tabId": 10, "action": "stop", "captureId": "cap-hold-exp"])
        let popupReply = try read()
        #expect(popupReply["type"]?.string == "recordRequestResult")
        #expect(popupReply["requestId"]?.string == "popup-stop-hold")
        #expect(popupReply["ok"]?.bool == true)
        let stopCmd = try read()
        #expect(stopCmd["action"]?.string == "stop")
        #expect(stopCmd["tabId"]?.int == 10)
        waitFrame()
        #expect(userStopDelivered.wait(timeout: .now() + 3) == .success,
                "Popup Stop that expires a reload hold must still emit explicit .user stop intent")

        let (hadPageGone, hadDiscard, userStopAction, shouldTrash) = state.lock.withLock {
            () -> (Bool, Bool, (BrowserMeetingKey, CallsV2Policy.Action, UUID?)?, Bool) in
            let pageGone = state.actions.contains {
                if case let .stop(tabId, reason, _) = $0.1 { return tabId == 10 && reason == .pageGone && $0.2 == recID }
                return false
            }
            let discard = state.actions.contains {
                if case let .discard(tabId, _) = $0.1 { return tabId == 10 && $0.2 == recID }
                return false
            }
            let userStop = state.actions.last {
                if case let .stop(tabId, reason, _) = $0.1 { return tabId == 10 && reason == .user }
                return false
            }
            let trash = state.discardState.shouldTrashOnSave(finalHasRemoteSpeech: false, stoppingUserInitiated: state.stoppingUserInitiated)
            return (pageGone, discard, userStop, trash)
        }
        #expect(hadPageGone, "Expired reload hold should have emitted .stop(reason: .pageGone) during userStop advance")
        #expect(hadDiscard, "Short expired hold without remote speech should have emitted automatic .discard")
        #expect(userStopAction?.2 == recID, "Explicit .user stop callback must follow and carry the recording UUID")
        #expect(!shouldTrash, "Recording must be retained when the user clicks popup Stop on an expired reload hold")

        service.clearRecordingAssociation(recID, key: key)
    }

    @Test func expiredDiagnosticsPersistCleanupOnLoadAndWhileIdle() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zirmeto-diag-exp-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("call-diagnostics.json")

        struct StoredFile: Decodable {
            let entries: [CallDiagnosticHistory.Entry]
        }
        func readDiskEntries() throws -> [CallDiagnosticHistory.Entry] {
            let data = try Data(contentsOf: file)
            return try JSONDecoder().decode(StoredFile.self, from: data).entries
        }

        final class Clock: @unchecked Sendable {
            var wallMs: Int64 = 1_700_000_000_000
            var monoMs: Int64 = 1_000
        }
        let clock = Clock()

        // Part A: Pruning performed during load() persists cleanup directly to call-diagnostics.json
        // without requiring snapshot(), purge(), or another record().
        do {
            let history = CallDiagnosticHistory(storageURL: file, wallClockMs: { clock.wallMs }, monotonicClockMs: { clock.monoMs })
            let rec = UUID()
            _ = history.record(peer: UUID(), tabID: 7, event: .callStarted, reason: "connected", recordingID: rec)
            _ = history.record(peer: UUID(), tabID: 7, event: .recordingStarted, reason: "auto", recordingID: rec)
            history.flush()
            #expect(try readDiskEntries().count == 2)
        }

        clock.wallMs += CallDiagnosticHistory.retentionMs + 1
        do {
            let reloaded = CallDiagnosticHistory(storageURL: file, wallClockMs: { clock.wallMs }, monotonicClockMs: { clock.monoMs })
            reloaded.flush()
            #expect(try readDiskEntries().isEmpty, "Expired entries pruned during load must be persisted to disk immediately")
        }

        // Part B: Expiry while idle (driven by BrowserControlService periodic tick) persists cleanup
        // to call-diagnostics.json without any new transitions, snapshot(), or reload.
        let history = CallDiagnosticHistory(storageURL: file, wallClockMs: { clock.wallMs }, monotonicClockMs: { clock.monoMs })
        _ = history.record(peer: UUID(), tabID: 9, event: .callStarted, reason: "connected", recordingID: UUID())
        history.flush()
        #expect(try readDiskEntries().count == 1)

        let service = BrowserControlService(
            changed: { _ in },
            completed: { _, _ in },
            clock: { UInt64(clock.monoMs) },
            requireCallsV2: true,
            diagnostics: history
        )
        clock.wallMs += CallDiagnosticHistory.retentionMs + 1
        service.tickHeartbeats()
        history.flush()
        #expect(try readDiskEntries().isEmpty, "Idle expiry tick must prune and persist cleanup to disk")
    }

    @Test func manualStandInResumeRegistersManualPolicyAndStopsOnHangupWithoutDiscard() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/c2-standin-\(UUID().uuidString.prefix(8))")
        let library = root.appendingPathComponent("Library")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        final class Clock: @unchecked Sendable { var ms: UInt64 = 10_000 }
        let clock = Clock()
        let (frameStream, frameCont) = AsyncStream<Void>.makeStream()
        var frameIter = frameStream.makeAsyncIterator()
        let (stopStream, stopCont) = AsyncStream<Void>.makeStream()
        var stopIter = stopStream.makeAsyncIterator()

        final class State: @unchecked Sendable {
            let lock = NSLock()
            var latestPeer: UUID?
            var actions: [(BrowserMeetingKey, CallsV2Policy.Action, UUID?)] = []
        }
        let state = State()

        let broker = BrowserAudioBroker(make: { title, mic, captureLocal in
            try OwnedBrowserCapture(parent: library, title: title, microphone: mic, browser: true, captureLocal: captureLocal)
        }, created: { _, _ in }, stopNative: { _, reply in reply(nil) })
        let service = BrowserControlService(
            changed: { snaps in
                state.lock.withLock {
                    if let last = snaps.last?.id { state.latestPeer = last }
                }
            },
            completed: { _, _ in },
            audio: broker,
            clock: { clock.ms },
            received: { _ in frameCont.yield(()) },
            requireMultiStream: true,
            requireCallsV2: true,
            diagnostics: CallDiagnosticHistory(storageURL: nil, wallClockMs: { 1_700_000_000_000 }, monotonicClockMs: { Int64(clock.ms) }),
            onCallsV2Action: { key, action, recID in
                state.lock.withLock { state.actions.append((key, action, recID)) }
                if case .stop = action { stopCont.yield(()) }
            }
        )
        try service.start(root: root)
        defer { service.stop() }
        // Auto-record is OFF: user records manually before joining the call.
        service.setAutoRecord(false, microphone: true)

        let sharedBrowser = BrowserInstance(pid: 9910, startSeconds: 1_700_000_000)
        let client = try PipeEndpoint(root: root, role: .control, browser: "Chrome", browserInstance: sharedBrowser)
        defer { client.stop() }

        func send(_ obj: [String: Any]) throws {
            try client.send(try JSONSerialization.data(withJSONObject: obj))
        }
        func read() throws -> JSON {
            let raw = try client.receive(deadline: DispatchTime.now().uptimeNanoseconds + 3_000_000_000)
            guard let data = raw else { throw BrowserIPCError.closed }
            return try JSONParser.parse(data)
        }
        func waitFrame() async {
            #expect(await frameIter.next() != nil)
        }

        // 1. User clicks Record before joining any call -> native stand-in capture.
        let originMs = 1_793_500_000_000
        let owner = try OwnedBrowserCapture(parent: library, title: "Manual Stand-In", microphone: true, browser: false)
        try broker.ownNative(owner, timelineOriginMs: originMs)
        let writer = owner.nativeWriter(side: .others)
        try writer.addTrack(id: "output", label: "Others", kind: "system", sampleRate: 8000, channels: 1)
        try writer.appendNative(id: "output", pcm: Data(repeating: 0, count: 1600), offsetMs: 0)
        let identity = try #require(broker.standInIdentity(owner))
        let recID = owner.snapshot.manifest.id

        // 2. Extension connects with calls-v2 + resume-capture-v1.
        try send([
            "type": "hello", "version": 1, "extensionInstance": "ext-standin",
            "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "resume-capture-v1", "calls-v2"]
        ])
        #expect(try read()["type"]?.string == "configure")
        await waitFrame()
        try send(["type": "configured", "capabilities": ["calls-v2"]])
        await waitFrame()
        try send(["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])
        await waitFrame()

        let peerID = try #require(state.lock.withLock { state.latestPeer })
        let key = BrowserMeetingKey(peer: peerID, tabID: 18)

        // 3. User joins a call while auto-record is off -> no automatic start.
        try send(["type": "callStarted", "tabId": 18, "callId": "call-standin-1"])
        await waitFrame()
        try send(["type": "meetings", "meetings": [[
            "tabId": 18, "title": "Stand-In Sync", "url": "https://meet.google.com/stand-in-sync",
            "sourceCount": 1, "heard": true, "service": "Google Meet", "hook": "ready",
            "callId": "call-standin-1", "callGeneration": "call-standin-1"
        ]]])
        await waitFrame()

        // 4. Stand-in resumes the manual native recording into the browser call.
        let armedGeneration: String? = await withCheckedContinuation { continuation in
            service.resumeMeeting(key, captureID: identity.captureID, timelineOriginMs: identity.timelineOriginMs, owner: owner, expectedGeneration: "call-standin-1") { gen, reqID in
                broker.expectResume(owner, callGeneration: gen, ask: reqID.map { ($0, 0) })
                continuation.resume(returning: gen)
            }
        }
        #expect(armedGeneration == "call-standin-1")
        service.associateRecording(recID, key: key, sinceMonotonicMs: 0)

        let resumeCmd = try read()
        #expect(resumeCmd["type"]?.string == "command")
        #expect(resumeCmd["action"]?.string == "start")
        #expect(resumeCmd["tabId"]?.int == 18)
        #expect(resumeCmd["resumeCapture"]?["captureId"]?.string == identity.captureID)
        let resumeReqID = try #require(resumeCmd["requestId"]?.string)

        // Extension confirms resume succeeded and opens the resumed audio stream.
        try send([
            "type": "result", "requestId": resumeReqID, "ok": true,
            "status": [
                "type": "status", "recording": true, "tabId": 18, "path": NSNull(), "message": "Recording",
                "sessions": [["tabId": 18, "recording": true, "path": NSNull(), "message": "Recording", "captureId": identity.captureID]]
            ]
        ])
        await waitFrame()

        let audioClient = try PipeEndpoint(root: root, role: .audio, browser: "Chrome", browserInstance: sharedBrowser)
        defer { audioClient.stop() }
        try audioClient.send(try JSONSerialization.data(withJSONObject: [
            "type": "resume", "version": 1, "independent": true, "features": ["resume-capture-v1"],
            "captureId": identity.captureID, "timelineOriginMs": identity.timelineOriginMs, "callGeneration": "call-standin-1"
        ]))
        let audioResumed = try JSONParser.parse(try #require(try audioClient.receive(deadline: DispatchTime.now().uptimeNanoseconds + 3_000_000_000)))
        #expect(audioResumed["type"]?.string == "started")
        #expect(audioResumed["resumed"]?.bool == true)

        // 5. Hangup after 5 s with no remote speech -> must Stop without automatic discard.
        clock.ms += 5_000
        try send(["type": "callEnded", "tabId": 18, "callId": "call-standin-1", "reason": "peersClosed"])
        let stopCmd = try read()
        #expect(stopCmd["type"]?.string == "command")
        #expect(stopCmd["action"]?.string == "stop")
        #expect(stopCmd["tabId"]?.int == 18)
        await waitFrame()
        #expect(await stopIter.next() != nil)

        let (stoppedAction, discarded) = state.lock.withLock { () -> ((BrowserMeetingKey, CallsV2Policy.Action, UUID?)?, Bool) in
            let stop = state.actions.last {
                if case let .stop(tabId, reason, _) = $0.1 { return tabId == 18 && reason == .callEnded }
                return false
            }
            let discard = state.actions.contains {
                if case let .discard(tabId, _) = $0.1 { return tabId == 18 }
                return false
            }
            return (stop, discard)
        }
        #expect(stoppedAction != nil, "Adopted stand-in recording must stop when callEnded arrives")
        #expect(stoppedAction?.2 == recID, "Stop callback must carry the adopted recording UUID")
        #expect(!discarded, "Adopted stand-in is a manual recording and must never be automatically discarded")

        try await broker.finish(owner)
    }

    @Test func deferredAutoStartReconcilesAfterPendingStopDrainsInExtensionMessageOrder() throws {
        let root = URL(fileURLWithPath: "/private/tmp/c2-defer-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        final class Clock: @unchecked Sendable { var ms: UInt64 = 10_000 }
        let clock = Clock()
        let received = DispatchSemaphore(value: 0)

        let service = BrowserControlService(
            changed: { _ in },
            completed: { _, _ in },
            clock: { clock.ms },
            received: { _ in received.signal() },
            requireCallsV2: true,
            diagnostics: CallDiagnosticHistory(storageURL: nil, wallClockMs: { 1_700_000_000_000 }, monotonicClockMs: { Int64(clock.ms) })
        )
        try service.start(root: root)
        defer { service.stop() }
        service.setAutoRecord(true, microphone: true)

        let sharedBrowser = BrowserInstance(pid: 9920, startSeconds: 1_700_000_000)
        let client = try PipeEndpoint(root: root, role: .control, browser: "Chrome", browserInstance: sharedBrowser)
        defer { client.stop() }

        func send(_ obj: [String: Any]) throws {
            try client.send(try JSONSerialization.data(withJSONObject: obj))
        }
        func read(timeoutNs: UInt64 = 3_000_000_000) throws -> JSON {
            let raw = try client.receive(deadline: DispatchTime.now().uptimeNanoseconds + timeoutNs)
            guard let data = raw else { throw BrowserIPCError.closed }
            return try JSONParser.parse(data)
        }
        func waitFrame() {
            #expect(received.wait(timeout: .now() + 3) == .success)
        }

        // 1. Connect and auto-start call-1 on tab 7.
        try send([
            "type": "hello", "version": 1, "extensionInstance": "ext-defer",
            "capabilities": ["independent-sessions-v1", "multi-stream-v1", "sender-me-v1", "page-state-v1", "calls-v2"]
        ])
        #expect(try read()["type"]?.string == "configure")
        waitFrame()
        try send(["type": "configured", "capabilities": ["calls-v2"]])
        waitFrame()
        try send(["type": "meetings", "meetings": [[
            "tabId": 7, "title": "Call 1", "url": "https://meet.google.com/defer-1",
            "sourceCount": 1, "heard": true, "service": "Google Meet", "hook": "ready", "callId": "call-1"
        ]]])
        waitFrame()
        try send(["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])
        let start1 = try read()
        #expect(start1["action"]?.string == "start")
        #expect(start1["tabId"]?.int == 7)
        let start1Req = try #require(start1["requestId"]?.string)
        waitFrame()

        try send([
            "type": "result", "requestId": start1Req, "ok": true,
            "status": [
                "type": "status", "recording": true, "tabId": 7, "path": NSNull(), "message": "Recording",
                "sessions": [["tabId": 7, "recording": true, "path": NSNull(), "message": "Recording", "captureId": "cap-defer-1"]]
            ]
        ])
        waitFrame()

        // 2. Call 1 ends -> ControlService sends Stop, which remains pending while call-1 drains.
        clock.ms += 70_000
        try send(["type": "callEnded", "tabId": 7, "callId": "call-1", "reason": "peersClosed"])
        let stop1 = try read()
        #expect(stop1["action"]?.string == "stop")
        #expect(stop1["tabId"]?.int == 7)
        let stop1Req = try #require(stop1["requestId"]?.string)
        waitFrame()

        // 3. Extension ordering: callStarted(call-2) AND final meetings snapshot arrive
        // BEFORE the empty status and Stop result.
        clock.ms += 1_000
        try send(["type": "callStarted", "tabId": 7, "callId": "call-2"])
        waitFrame()
        try send(["type": "meetings", "meetings": [[
            "tabId": 7, "title": "Call 2", "url": "https://meet.google.com/defer-2",
            "sourceCount": 1, "heard": true, "service": "Google Meet", "hook": "ready", "callId": "call-2"
        ]]])
        waitFrame()

        // 4. Empty status arrives next (Stop request is still pending).
        try send(["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])
        waitFrame()

        // 5. Stop result arrives last -> slot is now free, and deferred start for call-2 MUST fire
        // without any further callStarted or meetings message.
        try send([
            "type": "result", "requestId": stop1Req, "ok": true,
            "status": ["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []]
        ])
        let start2 = try read()
        #expect(start2["type"]?.string == "command")
        #expect(start2["action"]?.string == "start")
        #expect(start2["tabId"]?.int == 7)
        #expect(start2["callGeneration"]?.string == "call-2")
        let start2Req = try #require(start2["requestId"]?.string)
        waitFrame()

        // Confirm call-2 recording starts cleanly, then verify a deferred call that ends before
        // Stop drains is NOT started once the slot opens.
        try send([
            "type": "result", "requestId": start2Req, "ok": true,
            "status": [
                "type": "status", "recording": true, "tabId": 7, "path": NSNull(), "message": "Recording",
                "sessions": [["tabId": 7, "recording": true, "path": NSNull(), "message": "Recording", "captureId": "cap-defer-2"]]
            ]
        ])
        waitFrame()

        clock.ms += 70_000
        try send(["type": "callEnded", "tabId": 7, "callId": "call-2", "reason": "peersClosed"])
        let stop2 = try read()
        #expect(stop2["action"]?.string == "stop")
        let stop2Req = try #require(stop2["requestId"]?.string)
        waitFrame()

        // Call 3 starts AND ends before stop2 finishes draining.
        try send(["type": "callStarted", "tabId": 7, "callId": "call-3"])
        waitFrame()
        try send(["type": "callEnded", "tabId": 7, "callId": "call-3", "reason": "peersClosed"])
        waitFrame()
        try send(["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []])
        waitFrame()
        try send([
            "type": "result", "requestId": stop2Req, "ok": true,
            "status": ["type": "status", "recording": false, "tabId": NSNull(), "path": NSNull(), "message": "Ready", "sessions": []]
        ])
        waitFrame()

        // Follow with a ping/pong or fresh call-4 to prove no stray start was queued for call-3.
        try send(["type": "callStarted", "tabId": 7, "callId": "call-4"])
        let start4 = try read()
        #expect(start4["action"]?.string == "start")
        #expect(start4["callGeneration"]?.string == "call-4",
                "Ended deferred call-3 must not start after slot opens; next command must be call-4")
        waitFrame()
    }
}
