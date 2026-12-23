// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import Foundation
import AVFoundation
import ZirmetoRecording
import ZirmetoKit
@testable import ZirmetoBrowserControl

@MainActor private final class GeneratedInput: CaptureInput {
    let kind: String
    var authorized = 0, starts = 0, stops = 0
    private(set) var permissions: [CheckedContinuation<Void,Error>] = []
    private var permissionGranted = false
    var holdPermission = false, denied = false
    var sink: RecordingSink?
    var failure: (@Sendable (String) -> Void)?
    var failingStart = false, failingAfterSamples = false
    var onStop: (() -> Void)?
    var onStart: (() -> Void)?
    var onAuthorize: (() -> Void)?
    var onAuthorized: (() -> Void)?
    var firstAt: Double = 0
    let origin: UInt64
    init(_ kind: String, origin: UInt64) { self.kind = kind; self.origin = origin }
    func authorize() async throws {
        authorized += 1
        if denied { throw CaptureOpenRefusal.denied }   // As MeetingNativeInputs does.
        if holdPermission && !permissionGranted { try await withCheckedThrowingContinuation { permissions.append($0); onAuthorize?() } }
        onAuthorized?()
    }
    func releasePermissions() {
        permissionGranted = true
        let waiting = permissions; permissions.removeAll()
        for permission in waiting { permission.resume() }
    }
    func start(sink: RecordingSink, failure: @escaping @Sendable (String) -> Void) throws {
        if failingStart { throw CocoaError(.fileReadNoPermission) }
        self.sink = sink; self.failure = failure; starts += 1; emit(at:firstAt); onStart?()
        if failingAfterSamples { throw CocoaError(.fileReadNoPermission) }
    }
    func emit(at seconds: Double) {
        let rate: Double = kind == "microphone" ? 48_000 : 8_000
        let frames = AVAudioFrameCount(rate / 10)
        let format = AVAudioFormat(standardFormatWithSampleRate:rate,channels:1)!
        let buffer = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:frames)!
        buffer.frameLength = frames
        for index in 0..<Int(frames) { buffer.floatChannelData![0][index] = 0.25 }
        sink?.receive(buffer,hostTime:origin + AVAudioTime.hostTime(forSeconds:seconds),id:kind,label:kind,kind:kind)
    }
    func stop() { stops += 1; sink = nil; onStop?() }
}
private func waitForStatusGate(_ gate: DispatchSemaphore) -> Bool { gate.wait(timeout:.now()+5) == .success }

final class InputLifecycleTests: XCTestCase, @unchecked Sendable {
    @MainActor func testAvailableStatusRetainsBusySideAndDropsDeselectedSide() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Busy-status-"+UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let owner = try OwnedBrowserCapture(parent:root,title:"Busy status",microphone:true,browser:false)
        let origin = mach_absolute_time()
        let mic = GeneratedInput("microphone",origin:origin), system = GeneratedInput("system",origin:origin)
        let inputs = CaptureInputLifecycle(capture:owner,originHostTime:origin,microphone:{ mic },system:{ system },failure:{ _ in })
        try await inputs.start()
        let sink = try XCTUnwrap(mic.sink)
        func emit(_ peak: Float, at seconds: Double) {
            let format = AVAudioFormat(standardFormatWithSampleRate:48_000,channels:1)!
            let pcm = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:4800)!
            pcm.frameLength = 4800
            for index in 0..<4800 { pcm.floatChannelData![0][index] = index.isMultiple(of:2) ? peak : -peak }
            sink.receive(pcm,hostTime:origin+AVAudioTime.hostTime(forSeconds:seconds),id:"microphone",label:"Mic",kind:"microphone")
        }
        emit(0.6,at:0.1)
        let previous = CaptureInputLifecycle.displayedLevels(status:inputs.availableStatus(),previous:[:])
        XCTAssertEqual(previous[.me],0.6)
        let entered = DispatchSemaphore(value:0), release = DispatchSemaphore(value:0)
        sink.beforeConversionForTesting = { entered.signal(); release.wait() }
        let producer = Task.detached {
            let format = AVAudioFormat(standardFormatWithSampleRate:48_000,channels:1)!
            let pcm = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:4800)!
            pcm.frameLength = 4800
            for index in 0..<4800 { pcm.floatChannelData![0][index] = index.isMultiple(of:2) ? 0.1 : -0.1 }
            sink.receive(pcm,hostTime:origin+AVAudioTime.hostTime(forSeconds:0.2),id:"microphone",label:"Mic",kind:"microphone")
        }
        defer { release.signal() }
        let reached = await Task.detached { waitForStatusGate(entered) }.value
        XCTAssertTrue(reached)
        let busy = inputs.availableStatus()
        XCTAssertTrue(busy.keys.contains(.me))
        XCTAssertNil(try XCTUnwrap(busy[.me]))
        XCTAssertNotNil(try XCTUnwrap(busy[.others]))
        XCTAssertEqual(CaptureInputLifecycle.displayedLevels(status:busy,previous:previous)[.me],0.6)
        release.signal()
        await producer.value
        let fresh = inputs.availableStatus()
        XCTAssertEqual(try XCTUnwrap(fresh[.me])?.levels["microphone"],0.1)
        try await inputs.select(me:false,others:true)
        let deselected = inputs.availableStatus()
        XCTAssertFalse(deselected.keys.contains(.me))
        XCTAssertNil(CaptureInputLifecycle.displayedLevels(status:deselected,previous:previous)[.me])
        try await inputs.stop()
        try await owner.finish()
    }

    @MainActor func testSelectionKeepsSubmillisecondRecordingTimeInsteadOfTheDisplayCounter() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Selection-clock-"+UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let owner = try OwnedBrowserCapture(parent:root,title:"Selection clock",microphone:true,browser:false)
        let origin = mach_absolute_time()
        let now = origin + AVAudioTime.hostTime(forSeconds:2.49075)
        let mic = GeneratedInput("microphone",origin:origin), system = GeneratedInput("system",origin:origin)
        let inputs = CaptureInputLifecycle(capture:owner,originHostTime:origin,microphone:{ mic },system:{ system },failure:{ _ in })
        inputs.hostTime = { now }
        try await inputs.start()
        try await inputs.select(me:false,others:true)
        let event = try XCTUnwrap(owner.snapshot.manifest.events?.last(where:{ $0.type == "selection" }))
        let expected = AVAudioTime.seconds(forHostTime:now-origin)*1000
        let at = try XCTUnwrap(event.atMs)
        XCTAssertEqual(at,expected,accuracy:0.000001)
        XCTAssertGreaterThan(at,2490.663,"the 2490.663ms request must not be backdated to the display's 2490ms")
        XCTAssertEqual(event.me,false); XCTAssertEqual(event.others,true)
        try await inputs.stop(); try await owner.finish()
    }
    @MainActor func testSignalPermissionCompletionRevalidatesEndUnknownAndStopBeforeAnyInput() async throws {
        for transition in ["unknown","inactive","stop"] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("D74-"+UUID().uuidString)
            defer { try? FileManager.default.removeItem(at:root) }
            let owner = try OwnedBrowserCapture(parent:root,title:"Signal permission race",microphone:false,browser:false)
            let origin = AVAudioTime.hostTime(forSeconds:ProcessInfo.processInfo.systemUptime)
            let mic = GeneratedInput("microphone",origin:origin), system = GeneratedInput("system",origin:origin)
            let waiting = expectation(description:"Actual system permission held")
            system.holdPermission = true; system.onAuthorize = { system.onAuthorize = nil; waiting.fulfill() }
            let gate = SignalInputGate()
            let inputs = CaptureInputLifecycle(capture:owner,originHostTime:origin,microphone:{ mic },system:{ system },failure:{ _ in },admission:{ gate.allowed })
            let start = Task { try? await inputs.start() }
            await fulfillment(of:[waiting],timeout:3)
            // Control policy has withdrawn the pending reservation. The actual OS
            // authorization still succeeds; it cannot open a device or write PCM.
            gate.allowed = false
            system.releasePermissions()
            await start.value
            XCTAssertEqual(system.starts,0,transition); XCTAssertEqual(mic.starts,0,transition)
            XCTAssertFalse(inputs.hasRunningInputs); XCTAssertTrue(owner.snapshot.manifest.tracks.isEmpty)
            XCTAssertTrue(owner.snapshot.manifest.refusals?.isEmpty ?? true,"Cancellation is not a browser or device refusal")
            try await inputs.stop(); try await owner.finish()
        }
    }
    @MainActor func testSignalWithdrawalOrStopDuringOthersPermissionNeverPromptsMeAndThrowsCancellation() async throws {
        for stopping in [false,true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("D74-cancel-"+UUID().uuidString)
            defer { try? FileManager.default.removeItem(at:root) }
            let owner = try OwnedBrowserCapture(parent:root,title:"Signal permission cancellation",microphone:true,browser:false)
            let origin = AVAudioTime.hostTime(forSeconds:ProcessInfo.processInfo.systemUptime)
            let mic = GeneratedInput("microphone",origin:origin), system = GeneratedInput("system",origin:origin)
            let waiting = expectation(description:"System permission pending"), late = expectation(description:"Late OS permission completed")
            system.holdPermission = true; system.onAuthorize = { system.onAuthorize = nil; waiting.fulfill() }; system.onAuthorized = { late.fulfill() }
            let gate = SignalInputGate()
            let inputs = CaptureInputLifecycle(capture:owner,originHostTime:origin,microphone:{ mic },system:{ system },failure:{ _ in },admission:{ gate.allowed })
            let start = Task { () -> Bool in
                do { try await inputs.start(); return false } catch { return error is CancellationError }
            }
            await fulfillment(of:[waiting],timeout:3)
            gate.allowed = false
            if stopping { try await inputs.stop() }
            system.releasePermissions()
            let cancelled = await start.value
            XCTAssertTrue(cancelled,"Admission cancellation must reach the owner")
            await fulfillment(of:[late],timeout:3)
            XCTAssertEqual(mic.authorized,0,"Me must never prompt after Others was cancelled")
            XCTAssertEqual(mic.starts,0); XCTAssertEqual(system.starts,0)
            XCTAssertTrue(owner.snapshot.manifest.refusals?.isEmpty ?? true)
            try await inputs.stop(); try await owner.finish()
        }
    }
    /// `outcomes`: the peer negotiated source-outcomes-v1 (the capture keeps a source ledger).
    @MainActor private func returnFixture(outcomes: Bool = false, captureLocal: Bool = true) async throws -> (URL,OwnedBrowserCapture,GeneratedInput,GeneratedInput,CaptureInputLifecycle) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let owner = try OwnedBrowserCapture(parent:root,title:"Return",microphone:true,captureLocal:captureLocal,managedBrowser:true)
        if outcomes { owner.enableSourceOutcomes() }
        try owner.browserTrack(id:"before",label:"Remote",kind:"remote",sampleRate:8000,channels:1)
        try owner.browserAudio(id:"before",sequence:0,offsetMs:0,pcm:Data(repeating:1,count:1600))
        let origin = AVAudioTime.hostTime(forSeconds:ProcessInfo.processInfo.systemUptime)
        let mic = GeneratedInput("microphone",origin:origin), system = GeneratedInput("system",origin:origin)
        system.firstAt = 2
        let inputs = CaptureInputLifecycle(capture:owner,originHostTime:origin,microphone:{ mic },system:{ system },failure:{ _ in })
        try await inputs.start()
        if let sink = mic.sink { await Task.detached { sink.flush() }.value }
        return (root,owner,mic,system,inputs)
    }
    private func offerReturn(_ owner: OwnedBrowserCapture, id: String = "after", atMs: Double = 2500) throws {
        try owner.browserTrack(id:id,label:"Returned",kind:"remote",sampleRate:8000,channels:1)
        try owner.browserAudio(id:id,sequence:0,offsetMs:atMs,pcm:Data(repeating:2,count:1600))
    }
    @MainActor func testBrowserReturnCancelsPendingFallbackWithoutAnOSReplyOrALateSystemStart() async throws {
        let (root,owner,mic,system,inputs) = try await returnFixture()
        defer { inputs.authorizationWaiting = nil; inputs.authorizationHandled = nil; system.onAuthorize = nil; system.releasePermissions(); try? FileManager.default.removeItem(at:root) }
        try owner.browserLost(atMs:1000,transportAlive:true)
        system.holdPermission = true
        let fallbackDone = expectation(description:"Cancelled fallback completed")
        let permission = expectation(description:"System permission requested")
        system.onAuthorize = { system.onAuthorize = nil; permission.fulfill() }
        let pending = Task { () -> Bool in
            defer { fallbackDone.fulfill() }
            do { try await inputs.fallback(); return false } catch { return error is CancellationError }
        }
        await fulfillment(of:[permission],timeout:3)
        inputs.cancelSourceChange()
        try offerReturn(owner,id:"returned-during-permission")
        let restored = expectation(description:"Browser restored without permission reply")
        let returning = Task { try await inputs.restoreBrowser(atMs:3000); restored.fulfill() }
        // Keep the permission unanswered throughout the actual restoration.
        await fulfillment(of:[restored,fallbackDone],timeout:3)
        XCTAssertTrue(owner.snapshot.browserAlive); XCTAssertEqual(system.starts,0)
        XCTAssertEqual(mic.stops,0); XCTAssertTrue(inputs.failedSides.isEmpty)
        let cancelled = await pending.value
        XCTAssertTrue(cancelled)
        try await returning.value
        inputs.authorizationWaiting = nil
        let authorized = expectation(description:"Late permission result handled")
        inputs.authorizationHandled = { inputs.authorizationHandled = nil; authorized.fulfill() }
        system.releasePermissions()
        await fulfillment(of:[authorized],timeout:3)
        inputs.authorizationHandled = nil
        try await inputs.update()
        XCTAssertEqual(system.starts,0,"A late grant belongs to the cancelled request")
        XCTAssertFalse(owner.snapshot.manifest.tracks.contains { $0.kind == "system" })
        // The fallback never committed: none/lost, then browser/restored (protocol #44), which
        // the saved session reads back as a return, not as a user choice or a dropped event.
        let sources = { (events: [CaptureEvent]?) in (events ?? []).filter { $0.type == "othersSource" }.map { "\($0.source ?? "")/\($0.reason ?? "")" } }
        XCTAssertEqual(sources(owner.snapshot.manifest.events).suffix(2),["none/lost","browser/restored"])
        try await inputs.stop(); try await owner.finish()
        let saved = try RecordingLoader.load(directory:owner.snapshot.directory)
        XCTAssertEqual(sources(saved.events).suffix(2),["none/lost","browser/restored"])
        XCTAssertEqual(CaptureSourceState(events:saved.events ?? [],atMs:.infinity).reason,"restored")
    }
    @MainActor func testRepeatedPageChangesCancelWaitersButKeepOnlyOnePendingOSRequest() async throws {
        let (root,owner,mic,system,inputs) = try await returnFixture()
        defer { inputs.authorizationWaiting = nil; inputs.authorizationHandled = nil; system.onAuthorize = nil; system.releasePermissions(); try? FileManager.default.removeItem(at:root) }
        try owner.browserLost(atMs:1000,transportAlive:true)
        system.holdPermission = true
        for _ in 0..<4 {
            let done = expectation(description:"Fallback waiter cancelled")
            let registered = expectation(description:"Fallback authorization waiter registered")
            inputs.authorizationWaiting = { registered.fulfill() }
            let pending = Task { () -> Bool in
                defer { done.fulfill() }
                do { try await inputs.fallback(); return false } catch { return error is CancellationError }
            }
            await fulfillment(of:[registered],timeout:3)
            inputs.authorizationWaiting = nil
            // The first OS task must also enter before the waiter is cancelled.
            if system.permissions.isEmpty {
                let requested = expectation(description:"Shared OS permission requested")
                system.onAuthorize = { system.onAuthorize = nil; requested.fulfill() }
                await fulfillment(of:[requested],timeout:3)
                system.onAuthorize = nil
            }
            inputs.cancelSourceChange()
            await fulfillment(of:[done],timeout:3)
            let cancelled = await pending.value
            XCTAssertTrue(cancelled)
            XCTAssertEqual(system.authorized,1)
        }
        inputs.authorizationWaiting = nil
        let authorized = expectation(description:"Late permission result handled")
        inputs.authorizationHandled = { inputs.authorizationHandled = nil; authorized.fulfill() }
        system.releasePermissions()
        await fulfillment(of:[authorized],timeout:3)
        inputs.authorizationHandled = nil
        try await inputs.update()
        XCTAssertEqual(system.starts,0); XCTAssertEqual(mic.stops,0)
        XCTAssertFalse(owner.snapshot.fallbackRequested)
        XCTAssertTrue(inputs.failedSides.isEmpty)
        try await inputs.stop(); try await owner.finish()
    }
    @MainActor func testCurrentFallbackCanUseTheGrantFromAnEarlierCancelledWaiter() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let owner = try OwnedBrowserCapture(parent:root,title:"Shared authorization",microphone:false,managedBrowser:true)
        let origin = AVAudioTime.hostTime(forSeconds:ProcessInfo.processInfo.systemUptime)
        let mic = GeneratedInput("microphone",origin:origin), oldSystem = GeneratedInput("system",origin:origin)
        defer { oldSystem.releasePermissions(); try? FileManager.default.removeItem(at:root) }
        // Only the first candidate's OS request stays alive; its late reply
        // must start the currently selected candidate, never the cancelled one.
        let newSystem = GeneratedInput("system",origin:origin); newSystem.firstAt = 2.1
        var candidates = [oldSystem,newSystem]
        let inputs = CaptureInputLifecycle(capture:owner,originHostTime:origin,microphone:{ mic },system:{ candidates.removeFirst() },failure:{ _ in })
        oldSystem.holdPermission = true
        try owner.browserLost(atMs:1000,transportAlive:true)
        let cancelled = expectation(description:"Old fallback cancelled")
        let permission = expectation(description:"Original OS request entered")
        oldSystem.onAuthorize = { oldSystem.onAuthorize = nil; permission.fulfill() }
        let first = Task {
            defer { cancelled.fulfill() }
            do { try await inputs.fallback(); XCTFail("Expected cancelled fallback") } catch { XCTAssertTrue(error is CancellationError) }
        }
        await fulfillment(of:[permission],timeout:3)
        inputs.cancelSourceChange()
        await fulfillment(of:[cancelled],timeout:3)
        await first.value
        let ready = expectation(description:"New fallback used shared grant")
        let registered = expectation(description:"Replacement authorization waiter registered")
        inputs.authorizationWaiting = { registered.fulfill() }
        let second = Task { try await inputs.fallback(); ready.fulfill() }
        await fulfillment(of:[registered],timeout:3)
        inputs.authorizationWaiting = nil
        XCTAssertTrue(candidates.isEmpty)
        XCTAssertEqual(newSystem.authorized,0)
        oldSystem.releasePermissions()
        await fulfillment(of:[ready],timeout:3)
        try await second.value
        XCTAssertEqual(oldSystem.starts,0); XCTAssertEqual(newSystem.starts,1)
        XCTAssertTrue(owner.snapshot.usingSystem); XCTAssertTrue(inputs.failedSides.isEmpty)
        try await inputs.stop(); try await owner.finish()
    }

    @MainActor func testNavigationDuringSystemDrainRejectsRestorationAndResumesTheSameWriter() async throws {
        let (root,owner,mic,system,inputs) = try await returnFixture()
        defer { try? FileManager.default.removeItem(at:root) }
        try owner.browserLost(atMs:1000,transportAlive:true); try await inputs.fallback()
        try offerReturn(owner)
        let oldSystem = try XCTUnwrap(owner.snapshot.manifest.tracks.first { $0.kind == "system" }?.id)
        system.firstAt = 2.1
        system.onStop = { inputs.cancelSourceChange() }
        do { try await inputs.restoreBrowser(atMs:3000); XCTFail("Navigation must invalidate the pending return") }
        catch { XCTAssertTrue(error is CancellationError) }
        system.onStop = nil
        XCTAssertTrue(owner.snapshot.usingSystem); XCTAssertFalse(owner.snapshot.browserAlive)
        XCTAssertEqual(mic.stops,0); XCTAssertEqual(system.starts,2)
        XCTAssertEqual(owner.snapshot.manifest.tracks.filter { $0.kind == "system" }.map(\.id),[oldSystem])
        XCTAssertFalse(owner.snapshot.manifest.events?.contains { $0.reason == "restored" } ?? true)
        try await inputs.restoreBrowser(atMs:3200)
        XCTAssertTrue(owner.snapshot.browserAlive)
        try await inputs.stop(); try await owner.finish()
        XCTAssertEqual(owner.snapshot.manifest.tracks.first { $0.id == oldSystem }?.frames,1600)
    }
    @MainActor func testPageClosesDuringPreparedSystemStartDiscardsEveryBufferedSample() async throws {
        let (root,owner,mic,system,inputs) = try await returnFixture()
        defer { try? FileManager.default.removeItem(at:root) }
        try owner.browserLost(atMs:1000,transportAlive:true)
        system.onStart = { inputs.cancelSourceChange() }
        do { try await inputs.fallback(); XCTFail("Closed page must reject the candidate") }
        catch { XCTAssertTrue(error is CancellationError) }
        system.onStart = nil
        XCTAssertEqual(system.starts,1); XCTAssertEqual(system.stops,1); XCTAssertEqual(mic.stops,0)
        XCTAssertTrue(inputs.failedSides.isEmpty); XCTAssertFalse(owner.snapshot.fallbackRequested)
        XCTAssertFalse(owner.snapshot.manifest.tracks.contains { $0.kind == "system" })
        XCTAssertFalse(owner.snapshot.manifest.events?.contains { $0.source == "system" } ?? true)
        try await inputs.update()
        XCTAssertEqual(system.starts,1,"Managed update must not restart a cancelled source")
        try await inputs.stop(); try await owner.finish()
    }

    @MainActor func testChangedObservationRejectsQueuedLossAndFallbackBeforeAnyDeviceWork() async throws {
        let (root,owner,mic,system,inputs) = try await returnFixture()
        defer { try? FileManager.default.removeItem(at:root) }
        let revision = inputs.sourceRevision
        inputs.cancelSourceChange()
        do { try await inputs.observeBrowserLoss(atMs:1000,transportAlive:true,revision:revision); XCTFail("Stale loss") }
        catch { XCTAssertTrue(error is CancellationError) }
        do { try await inputs.fallback(revision:revision); XCTFail("Stale fallback") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(owner.snapshot.browserAlive); XCTAssertEqual(system.authorized,0); XCTAssertEqual(mic.stops,0)
        // Revalidation also happens on the owner's I/O queue, not just before enqueue.
        XCTAssertThrowsError(try owner.browserLost(atMs:1000,transportAlive:true,allowed:{ false }))
        try owner.browserLost(atMs:1000,transportAlive:true)
        try offerReturn(owner)
        do { try await owner.restoreBrowser(atMs:3000,allowed:{ false }); XCTFail("Stale I/O transaction") }
        catch { XCTAssertTrue(error is CancellationError) }
        do { try await owner.requestSystemFallback(allowed:{ false }); XCTFail("Stale fallback publication") }
        catch { XCTAssertTrue(error is CancellationError) }
        let stage = StagedNativeWriter()
        try stage.addTrack(id:"discarded",label:"Stale candidate",kind:"system",sampleRate:8000,channels:1)
        try stage.appendNative(id:"discarded",pcm:Data(repeating:1,count:1600),offsetMs:2000)
        do { try await owner.activateNative(stage,side:.others,allowed:{ false }); XCTFail("Stale PCM admission") }
        catch { XCTAssertTrue(error is CancellationError) }
        stage.discard()
        XCTAssertFalse(owner.snapshot.manifest.tracks.contains { $0.kind == "system" })
        XCTAssertFalse(owner.snapshot.browserAlive); XCTAssertFalse(owner.snapshot.fallbackRequested)
        XCTAssertFalse(owner.snapshot.manifest.events?.contains { $0.reason == "restored" } ?? true)
        try await inputs.stop(); try await owner.finish()
    }

    @MainActor func testManagedFallbackAndReturnKeepTheFolderClockMicAndActualSourceSpans() async throws {
        let (root,owner,mic,system,inputs) = try await returnFixture()
        defer { try? FileManager.default.removeItem(at:root) }
        let id = owner.snapshot.manifest.id, folder = owner.snapshot.directory
        try owner.browserLost(atMs:1000,transportAlive:true)
        try await inputs.update()
        XCTAssertEqual(system.starts,0,"Managed loss must wait for the policy grace")
        try await inputs.fallback()
        XCTAssertTrue(owner.snapshot.usingSystem)
        try owner.browserTrack(id:"after",label:"Remote",kind:"remote",sampleRate:8000,channels:1)
        try owner.browserAudio(id:"after",sequence:0,offsetMs:2500,pcm:Data(repeating:2,count:1600))
        XCTAssertTrue(owner.snapshot.restoreReady)
        try await inputs.restoreBrowser(atMs:3000)
        XCTAssertTrue(owner.snapshot.browserAlive); XCTAssertFalse(owner.snapshot.usingSystem)
        XCTAssertEqual(mic.starts,0); XCTAssertEqual(mic.stops,0)
        XCTAssertEqual(system.starts,1); XCTAssertEqual(system.stops,1)
        let cutover = try XCTUnwrap(owner.snapshot.manifest.events?.last(where:{ $0.reason == "restored" })?.atMs)
        let firstAfter = ceil(cutover)+100
        try owner.browserAudio(id:"after",sequence:1,offsetMs:floor(cutover)-100,pcm:Data(repeating:3,count:1600))
        try owner.browserAudio(id:"after",sequence:2,offsetMs:firstAfter,pcm:Data(repeating:4,count:1600))
        mic.emit(at:0.1)
        try await inputs.stop(); try await owner.finish()
        XCTAssertEqual(owner.snapshot.manifest.id,id); XCTAssertEqual(owner.snapshot.directory,folder)
        let manifest = try RecordingLoader.load(directory:folder)
        XCTAssertEqual(manifest.events?.last(where:{ $0.type == "othersSource" })?.reason,"restored")
        let state = CaptureSourceState(events:manifest.events ?? [],atMs:manifest.events?.last?.atMs ?? 0)
        XCTAssertEqual(state.source,"browser"); XCTAssertEqual(state.me,true); XCTAssertEqual(state.others,true)
        let resumed = try XCTUnwrap(manifest.tracks.last { $0.sourceTrackId == "after" && $0.frames > 0 })
        XCTAssertEqual(resumed.startOffsetMs,firstAfter); XCTAssertEqual(resumed.frames,800)
        XCTAssertNil(manifest.tracks.first { $0.kind == "microphone" })
        XCTAssertTrue(manifest.tracks.filter { $0.kind == "system" }.allSatisfy { $0.ended == true })
    }
    @MainActor func testBrowserReturningBeforeFallbackRecordsWithoutInventingASystemRestoration() async throws {
        let (root,owner,mic,system,inputs) = try await returnFixture()
        defer { try? FileManager.default.removeItem(at:root) }
        try owner.browserLost(atMs:1000,transportAlive:true)
        try offerReturn(owner,id:"quick",atMs:1200)
        try await inputs.restoreBrowser(atMs:1500)
        try owner.browserAudio(id:"quick",sequence:1,offsetMs:1600,pcm:Data(repeating:3,count:1600))
        XCTAssertEqual(system.starts,0); XCTAssertEqual(mic.stops,0)
        try await inputs.stop(); try await owner.finish()
        let manifest = try RecordingLoader.load(directory:owner.snapshot.directory)
        XCTAssertFalse(manifest.tracks.contains { $0.kind == "system" })
        // The return is a restoration of the lost browser source (none/lost -> browser/restored,
        // protocol #44), never a system one: no system span exists.
        XCTAssertEqual(manifest.events?.filter { $0.type == "othersSource" }.suffix(2).map { "\($0.source ?? "")/\($0.reason ?? "")" },
                       ["none/lost","browser/restored"])
        XCTAssertEqual(manifest.tracks.last { $0.sourceTrackId == "quick" && $0.frames > 0 }?.frames,800)
        XCTAssertEqual(CaptureSourceState(events:manifest.events ?? [],atMs:2000).source,"browser")
    }

    @MainActor func testNavigationRequiresFreshPCMFromANewDocumentSource() async throws {
        let (root,owner,_,system,inputs) = try await returnFixture()
        defer { try? FileManager.default.removeItem(at:root) }
        try owner.browserLost(atMs:1000,transportAlive:true)
        try await inputs.fallback()
        try owner.browserAudio(id:"before",sequence:1,offsetMs:2500,pcm:Data(repeating:1,count:1600))
        XCTAssertLessThan(owner.snapshot.browserReturnPCMAt ?? .infinity,2600,"PCM before the observed return cannot justify restoring the browser")
        try owner.browserTrack(id:"new-document",label:"New document",kind:"remote",sampleRate:8000,channels:1)
        XCTAssertLessThan(owner.snapshot.browserReturnPCMAt ?? .infinity,2600,"A format announcement is not yet fresh PCM")
        do { try await inputs.restoreBrowser(atMs:3000,notBeforeMs:2600); XCTFail("Working system input must stay on") } catch {}
        XCTAssertEqual(system.stops,0)
        try owner.browserAudio(id:"new-document",sequence:0,offsetMs:2600,pcm:Data(repeating:1,count:1600))
        XCTAssertTrue(owner.snapshot.restoreReady)
        try await inputs.restoreBrowser(atMs:3000,notBeforeMs:2600)
        XCTAssertEqual(system.stops,1)
        try await inputs.select(me:true,others:false,atMs:4000)
        try await inputs.select(me:true,others:true,atMs:5000)
        XCTAssertEqual(owner.snapshot.manifest.tracks.filter { $0.kind == "remote" && $0.ended != true }.map(\.sourceTrackId),["new-document"])
        try await inputs.stop(); try await owner.finish()
    }
    @MainActor func testNetworkRecoveryCanResumeTheSameSourceWithAFreshSpan() async throws {
        let (root,owner,_,_,inputs) = try await returnFixture()
        defer { try? FileManager.default.removeItem(at:root) }
        try owner.browserLost(atMs:1000,transportAlive:true)
        try await inputs.fallback()
        try owner.browserAudio(id:"before",sequence:1,offsetMs:2500,pcm:Data(repeating:1,count:1600))
        XCTAssertTrue(owner.snapshot.restoreReady)
        try await inputs.restoreBrowser(atMs:3000)
        try owner.browserAudio(id:"before",sequence:2,offsetMs:3200,pcm:Data(repeating:1,count:1600))
        try await inputs.stop(); try await owner.finish()
        let spans = owner.snapshot.manifest.tracks.filter { $0.sourceTrackId == "before" }
        XCTAssertEqual(spans.count,2); XCTAssertEqual(spans.last?.frames,800)
        XCTAssertNotEqual(spans.first?.id,spans.last?.id)
    }

    @MainActor func testASecondReturnedSourceWithLaterPCMStillGetsItsOwnFreshSpan() async throws {
        let (root,owner,_,_,inputs) = try await returnFixture()
        defer { try? FileManager.default.removeItem(at:root) }
        try owner.browserLost(atMs:1000,transportAlive:true); try await inputs.fallback()
        try offerReturn(owner)
        try owner.browserTrack(id:"late",label:"Second remote",kind:"remote",sampleRate:8000,channels:1)
        try await inputs.restoreBrowser(atMs:3000)
        try owner.browserAudio(id:"after",sequence:1,offsetMs:3200,pcm:Data(repeating:2,count:1600))
        try owner.browserAudio(id:"late",sequence:0,offsetMs:3300,pcm:Data(repeating:3,count:1600))
        try await inputs.stop(); try await owner.finish()
        XCTAssertEqual(owner.snapshot.manifest.tracks.last { $0.sourceTrackId == "after" && $0.frames > 0 }?.frames,800)
        XCTAssertEqual(owner.snapshot.manifest.tracks.last { $0.sourceTrackId == "late" && $0.frames > 0 }?.frames,800)
        XCTAssertEqual(owner.snapshot.manifest.events?.filter { $0.reason == "restored" }.count,1)
    }

    @MainActor func testPreparedDriverFailureBeforeActivationCannotPublishItsBufferedSystemPCM() async throws {
        let (root,owner,mic,_,inputs) = try await returnFixture()
        defer { try? FileManager.default.removeItem(at:root) }
        try owner.browserLost(atMs:1000,transportAlive:true)
        let stage = StagedNativeWriter()
        try stage.addTrack(id:"output",label:"Prepared",kind:"system",sampleRate:8000,channels:1)
        try stage.appendNative(id:"output",pcm:Data(repeating:1,count:1600),offsetMs:2000)
        stage.fail("Generated failure before activation")
        XCTAssertThrowsError(try stage.activate(owner.nativeWriter(side:.others)))
        XCTAssertFalse(owner.snapshot.usingSystem)
        XCTAssertFalse(owner.snapshot.manifest.tracks.contains { $0.kind == "system" })
        XCTAssertEqual(mic.stops,0)
        try await inputs.stop(); try await owner.finish()
    }

    /// D68 (#49 review): a resumed transport's declarations before the restore write no track.
    /// The restore opens one real span per returning source; no inert, start-less 0-frame span
    /// precedes it under the same key.
    @MainActor func testADeclarationBeforeTheRestoreWritesNoTrackAndTheRestoreOpensOneSpan() async throws {
        let (root,owner,_,_,inputs) = try await returnFixture(outcomes:true)
        defer { try? FileManager.default.removeItem(at:root) }
        try owner.browserLost(atMs:1000,transportAlive:true); try await inputs.fallback()
        let before = owner.snapshot.manifest.tracks.map(\.id)
        try owner.browserTrack(id:"after",label:"Returned",kind:"remote",sampleRate:8000,channels:1,sourceTrackId:"guest")
        XCTAssertEqual(owner.snapshot.manifest.tracks.map(\.id),before,"the declaration alone writes no track")
        try owner.browserAudio(id:"after",sequence:0,offsetMs:2500,pcm:Data(repeating:2,count:1600))
        XCTAssertEqual(owner.snapshot.manifest.tracks.map(\.id),before,"nor does audio before the restore")
        try await inputs.restoreBrowser(atMs:3000)
        try owner.browserAudio(id:"after",sequence:1,offsetMs:3100,pcm:Data(repeating:2,count:1600))
        try await inputs.stop(); try await owner.finish()
        let guest = owner.snapshot.manifest.tracks.filter { $0.sourceTrackId == "guest" }
        XCTAssertEqual(guest.count,1,"one span for the returning source")
        XCTAssertNotNil(guest.first?.startOffsetMs,"placed")
        XCTAssertFalse(owner.snapshot.manifest.tracks.contains { $0.startOffsetMs == nil },"no start-less track")
    }
    /// D66 mac-P0-1 (CI "Same Chromium transport did not restore", signature B): on a live
    /// transport the app refused part of the returning source. A source the app refused and the
    /// extension declared again under a new wire id, same key, restores on its first PCM, into one
    /// new span for that key.
    @MainActor func testARefusedReturningSourceDeclaredAgainRestoresOnItsFirstPCM() async throws {
        let (root,owner,_,_,inputs) = try await returnFixture(outcomes:true)
        defer { try? FileManager.default.removeItem(at:root) }
        try owner.browserLost(atMs:1000,transportAlive:true); try await inputs.fallback()
        try owner.browserTrack(id:"after-1",label:"Returned",kind:"remote",sampleRate:8000,channels:1,sourceTrackId:"guest")
        XCTAssertFalse(owner.snapshot.restoreReady,"a declaration alone is no return")
        XCTAssertFalse(owner.refuseSource(id:"after-1",code:"chunk"))
        XCTAssertFalse(owner.snapshot.restoreReady)
        try owner.browserTrack(id:"after-2",label:"Returned",kind:"remote",sampleRate:8000,channels:1,sourceTrackId:"guest")
        try owner.browserAudio(id:"after-2",sequence:0,offsetMs:2500,pcm:Data(repeating:2,count:1600))
        XCTAssertTrue(owner.snapshot.restoreReady,"the declaration again, with PCM after the loss, is a return")
        try await inputs.restoreBrowser(atMs:3000)
        XCTAssertTrue(owner.snapshot.browserAlive)
        // After the restore point: PCM before it is trimmed from the new span.
        try owner.browserAudio(id:"after-2",sequence:1,offsetMs:3100,pcm:Data(repeating:2,count:1600))
        try await inputs.stop(); try await owner.finish()
        XCTAssertTrue(owner.snapshot.manifest.events?.contains { $0.type == "othersSource" && $0.source == "browser" && $0.reason == "restored" } ?? false)
        // The refused declaration's failure stays in the outcome (D52: never silently missing).
        XCTAssertEqual(owner.snapshot.manifest.events?.last?.reason,"error")
        let guest = owner.snapshot.manifest.tracks.filter { $0.sourceTrackId == "guest" && $0.startOffsetMs != nil }
        XCTAssertEqual(guest.count,1,"one placed span for the key")
        XCTAssertGreaterThan(guest.first?.frames ?? 0,0)
    }
    /// D66 mac-P0-1: only returning PCM at or after the loss counts as a return. PCM a returning
    /// source stamps before the loss (a capture clock that lags) never makes the restore ready;
    /// the same source's PCM that reaches the loss does.
    @MainActor func testReturningPCMBeforeTheLossIsNoReturnUntilItReachesTheLoss() async throws {
        let (root,owner,_,_,inputs) = try await returnFixture(outcomes:true)
        defer { try? FileManager.default.removeItem(at:root) }
        try owner.browserLost(atMs:1000,transportAlive:true); try await inputs.fallback()
        try owner.browserTrack(id:"after",label:"Returned",kind:"remote",sampleRate:8000,channels:1,sourceTrackId:"guest")
        // 100 ms chunks from 500 ms: 500..900 lie before the loss at 1000.
        for sequence in 0..<5 {
            try owner.browserAudio(id:"after",sequence:sequence,offsetMs:500+Double(sequence)*100,pcm:Data(repeating:2,count:1600))
            XCTAssertFalse(owner.snapshot.restoreReady,"PCM at \(500+sequence*100) ms is before the loss")
        }
        try owner.browserAudio(id:"after",sequence:5,offsetMs:1000,pcm:Data(repeating:2,count:1600))
        XCTAssertTrue(owner.snapshot.restoreReady,"PCM at the loss is a return")
        try await inputs.stop(); try await owner.finish()
    }
    /// #143 review: without source-outcomes-v1 there is no ledger, so a source declared during the
    /// loss that never returns is recorded only by its inert track. It keeps that track: after
    /// Stop, the reloaded session still names its key and label.
    @MainActor func testWithoutSourceOutcomesASourceDeclaredDuringTheLossIsStillSaved() async throws {
        let (root,owner,_,_,inputs) = try await returnFixture(outcomes:false)
        defer { try? FileManager.default.removeItem(at:root) }
        try owner.browserLost(atMs:1000,transportAlive:true); try await inputs.fallback()
        try owner.browserTrack(id:"late",label:"Late guest",kind:"remote",sampleRate:8000,channels:1,sourceTrackId:"late-key")
        try await inputs.stop(); try await owner.finish()
        let saved = try RecordingLoader.load(directory:owner.snapshot.directory)
        let late = saved.tracks.filter { $0.sourceTrackId == "late-key" }
        XCTAssertEqual(late.count,1,"the never-restored source is still represented")
        XCTAssertEqual(late.first?.label,"Late guest"); XCTAssertEqual(late.first?.frames,0); XCTAssertEqual(late.first?.ended,true)
    }
    @MainActor func testRejectedReturnResumesTheExistingSystemSpanAndKeepsMicRunning() async throws {
        let (root,owner,mic,system,inputs) = try await returnFixture()
        defer { try? FileManager.default.removeItem(at:root) }
        try owner.browserLost(atMs:1000,transportAlive:true); try await inputs.fallback()
        // Without source-outcomes-v1 each declaration before the restore keeps its inert track.
        for index in 0..<(64-owner.snapshot.manifest.tracks.count) { try offerReturn(owner,id:"after-\(index)") }
        XCTAssertEqual(owner.snapshot.manifest.tracks.count,64)
        let events = owner.snapshot.manifest.events?.count
        system.firstAt = 2.1
        do { try await inputs.restoreBrowser(atMs:3000); XCTFail("Track limit must reject restoration") } catch {}
        XCTAssertFalse(owner.snapshot.browserAlive); XCTAssertTrue(owner.snapshot.usingSystem)
        XCTAssertEqual(owner.snapshot.manifest.events?.count,events)
        XCTAssertEqual(mic.stops,0); XCTAssertEqual(system.starts,2)
        mic.emit(at:0.1)
        try await inputs.stop(); try await owner.finish()
        XCTAssertEqual(owner.snapshot.manifest.tracks.filter { $0.kind == "system" }.count,1)
        XCTAssertEqual(owner.snapshot.manifest.tracks.first { $0.kind == "system" }?.frames,1600)
        XCTAssertNil(owner.snapshot.manifest.tracks.first { $0.kind == "microphone" })
        XCTAssertFalse(owner.snapshot.manifest.events?.contains { $0.reason == "restored" } ?? true)
    }
    @MainActor func testUnwritableRestoreCheckpointKeepsTheExistingSystemAndMicWriters() async throws {
        let (root,owner,mic,system,inputs) = try await returnFixture()
        defer { try? FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:owner.snapshot.directory.path); try? FileManager.default.removeItem(at:root) }
        try owner.browserLost(atMs:1000,transportAlive:true); try await inputs.fallback()
        try offerReturn(owner)
        let events = owner.snapshot.manifest.events?.count
        let files = try FileManager.default.contentsOfDirectory(atPath:owner.snapshot.directory.path).sorted()
        system.firstAt = 2.1
        try FileManager.default.setAttributes([.posixPermissions:0o500],ofItemAtPath:owner.snapshot.directory.path)
        do { try await inputs.restoreBrowser(atMs:3000); XCTFail("The actual private directory cannot accept a new source checkpoint") } catch {}
        try FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:owner.snapshot.directory.path)
        XCTAssertFalse(owner.snapshot.browserAlive); XCTAssertTrue(owner.snapshot.usingSystem)
        XCTAssertEqual(owner.snapshot.manifest.events?.count,events)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:owner.snapshot.directory.path).sorted(),files)
        XCTAssertEqual(system.starts,2); XCTAssertEqual(mic.stops,0)
        mic.emit(at:0.1)
        try await inputs.stop(); try await owner.finish()
        XCTAssertEqual(owner.snapshot.manifest.tracks.first { $0.kind == "system" }?.frames,1600)
        XCTAssertNil(owner.snapshot.manifest.tracks.first { $0.kind == "microphone" })
    }

    @MainActor func testOthersOffStaysOffOnReturnAndAnExplicitOnUsesTheBrowserWithoutStartingSystemAgain() async throws {
        for denied in [false,true] {
            let (root,owner,mic,system,inputs) = try await returnFixture(captureLocal:false)
            defer { try? FileManager.default.removeItem(at:root) }
            XCTAssertTrue(owner.nativeMe)
            try owner.browserLost(atMs:1000,transportAlive:true); try await inputs.fallback()
            try await inputs.select(me:true,others:false,atMs:3000)
            try offerReturn(owner,atMs:4000)
            XCTAssertTrue(owner.snapshot.restoreReady)
            XCTAssertFalse(owner.snapshot.others); XCTAssertFalse(owner.snapshot.browserAlive)
            let starts = system.starts, authorizations = system.authorized
            system.denied = denied
            let refused = try await inputs.select(me:true,others:true,atMs:5000)
            XCTAssertTrue(refused.isEmpty,"Returned browser audio needs no System Audio permission")
            XCTAssertTrue(owner.snapshot.browserAlive); XCTAssertTrue(owner.snapshot.others)
            XCTAssertEqual(system.starts,starts); XCTAssertEqual(system.authorized,authorizations)
            XCTAssertEqual(mic.stops,0)
            XCTAssertEqual(owner.snapshot.manifest.events?.last { $0.type == "othersSource" }?.source,"browser")
            XCTAssertEqual(owner.snapshot.manifest.events?.last { $0.type == "othersSource" }?.reason,"user")
            try await inputs.stop(); try await owner.finish()
        }
    }
    @MainActor func testAnOffOthersSideNeverRestoresOnBrowserReturn() async throws {
        let (root,owner,mic,system,inputs) = try await returnFixture()
        defer { try? FileManager.default.removeItem(at:root) }
        try await inputs.select(me:true,others:false,atMs:500)
        try owner.browserLost(atMs:1000,transportAlive:true)
        try offerReturn(owner,atMs:4000)
        XCTAssertTrue(owner.snapshot.restoreReady,"Returned PCM stays available for an explicit Both selection")
        do { try await inputs.restoreBrowser(atMs:4000); XCTFail("An unselected side cannot restore") } catch {}
        XCTAssertFalse(owner.snapshot.others)
        XCTAssertTrue(owner.needsBrowserMeLossStop,"The app saves this terminal Me-only loss")
        XCTAssertEqual(system.starts,0); XCTAssertEqual(mic.stops,0)
        try await inputs.stop(); try await owner.finish()
    }
    @MainActor func testRejectedFallbackDoesNotPublishSystemOrStopMicAndUserCanRetry() async throws {
        let (root,owner,mic,system,inputs) = try await returnFixture()
        defer { try? FileManager.default.removeItem(at:root) }
        try owner.browserLost(atMs:1000,transportAlive:true)
        system.failingAfterSamples = true
        do { try await inputs.fallback(); XCTFail("Generated system start must fail") } catch {}
        XCTAssertFalse(owner.snapshot.usingSystem); XCTAssertEqual(mic.stops,0)
        XCTAssertFalse(owner.snapshot.manifest.events?.contains { $0.source == "system" } ?? true)
        system.failingAfterSamples = false; try await inputs.retry(.others)
        XCTAssertTrue(owner.snapshot.usingSystem); XCTAssertEqual(mic.starts,0)
        try await inputs.stop(); try await owner.finish()
    }
    @MainActor func testADeadOriginalTransportCannotRestoreUsingAPagesDiscovery() async throws {
        let (root,owner,_,system,inputs) = try await returnFixture()
        defer { try? FileManager.default.removeItem(at:root) }
        try owner.browserLost(atMs:1000); try await inputs.fallback()
        XCTAssertFalse(owner.snapshot.transportAlive)
        XCTAssertThrowsError(try owner.browserTrack(id:"impostor",label:"Remote",kind:"remote",sampleRate:8000,channels:1))
        do { try await inputs.restoreBrowser(atMs:3000); XCTFail("A dead native transport cannot return") } catch {}
        XCTAssertTrue(owner.snapshot.usingSystem); XCTAssertEqual(system.stops,0)
        try await inputs.stop(); try await owner.finish()
    }

    @MainActor func testRestoringOneMeetingCannotChangeOrStopTheOtherMeetingsFallback() async throws {
        let (root1,one,mic1,system1,input1) = try await returnFixture()
        let (root2,two,mic2,system2,input2) = try await returnFixture()
        defer { try? FileManager.default.removeItem(at:root1); try? FileManager.default.removeItem(at:root2) }
        try one.browserLost(atMs:1000,transportAlive:true); try two.browserLost(atMs:1000,transportAlive:true)
        try await input1.fallback(); try await input2.fallback()
        try offerReturn(one,id:"returned")
        try await input1.restoreBrowser(atMs:3000)
        XCTAssertTrue(one.snapshot.browserAlive); XCTAssertTrue(two.snapshot.usingSystem)
        XCTAssertEqual(system1.stops,1); XCTAssertEqual(system2.stops,0)
        XCTAssertEqual(mic1.stops,0); XCTAssertEqual(mic2.stops,0)
        try await input1.stop(); try await one.finish()
        XCTAssertEqual(two.snapshot.phase,.recording)
        system2.emit(at:2.1); mic2.emit(at:0.1)
        try await input2.stop(); try await two.finish()
        XCTAssertNotEqual(one.snapshot.directory,two.snapshot.directory)
        XCTAssertEqual(two.snapshot.manifest.tracks.first { $0.kind == "system" }?.frames,1600)
        XCTAssertFalse(two.snapshot.manifest.events?.contains { $0.reason == "restored" } ?? true)
    }

    @MainActor func testReplacementFailureDuringOldInputDrainRollsBackToItsExistingWriter() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let owner = try OwnedBrowserCapture(parent:root,title:"Candidate lost during drain",microphone:true,browser:false)
        let origin = AVAudioTime.hostTime(forSeconds:ProcessInfo.processInfo.systemUptime)
        let mic = GeneratedInput("microphone",origin:origin), system = GeneratedInput("system",origin:origin)
        let inputs = CaptureInputLifecycle(capture:owner,originHostTime:origin,microphone:{ mic },system:{ system },failure:{ _ in })
        try await inputs.start(); try await inputs.select(me:true,others:false,atMs:100)
        let before = owner.snapshot.manifest
        mic.firstAt = 0.1
        mic.onStop = { system.failure?("Generated replacement lost during old input drain") }
        do { try await inputs.select(me:false,others:true,atMs:200); XCTFail("Lost replacement must reject the choice") } catch {}
        mic.onStop = nil
        XCTAssertTrue(owner.snapshot.me); XCTAssertFalse(owner.snapshot.others)
        XCTAssertEqual(owner.snapshot.manifest.events?.count,before.events?.count)
        XCTAssertEqual(mic.starts,2)
        try await inputs.stop(); try await owner.finish()
        let tracks = owner.snapshot.manifest.tracks.filter { $0.kind == "microphone" }
        XCTAssertEqual(tracks.count,1); XCTAssertEqual(tracks.first?.frames,9600)
    }
    @MainActor func testRejectedBrowserResumeNeverOpensNativeMic() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let owner = try OwnedBrowserCapture(parent:root,title:"Resume rollback",microphone:true)
        let origin = AVAudioTime.hostTime(forSeconds:ProcessInfo.processInfo.systemUptime)
        let mic = GeneratedInput("microphone",origin:origin), system = GeneratedInput("system",origin:origin)
        let inputs = CaptureInputLifecycle(capture:owner,originHostTime:origin,microphone:{ mic },system:{ system },failure:{ _ in })
        try await inputs.start()
        try await inputs.select(me:true,others:false,atMs:100)
        for index in 0..<64 { try owner.browserTrack(id:"r\(index)",label:"Other",kind:"remote",sampleRate:8000,channels:1) }
        let before = owner.snapshot.manifest
        mic.firstAt = 0.1
        do { try await inputs.select(me:false,others:true,atMs:200); XCTFail("Browser resume must exceed track limit") } catch {}
        XCTAssertTrue(owner.snapshot.me); XCTAssertFalse(owner.snapshot.others)
        XCTAssertEqual(owner.snapshot.manifest.events?.count,before.events?.count)
        XCTAssertEqual(mic.starts,0); XCTAssertEqual(mic.stops,0)
        XCTAssertFalse(inputs.failedSides.contains(.me))
        try await inputs.stop(); try await owner.finish()
        let tracks = owner.snapshot.manifest.tracks.filter { $0.kind == "microphone" }
        XCTAssertTrue(tracks.isEmpty)
    }
    @MainActor func testFailedSystemReplacementKeepsMicrophoneRunningInItsExistingTrack() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let owner = try OwnedBrowserCapture(parent:root,title:"Keep Me",microphone:true,browser:false)
        let origin = AVAudioTime.hostTime(forSeconds:ProcessInfo.processInfo.systemUptime)
        let mic = GeneratedInput("microphone",origin:origin), system = GeneratedInput("system",origin:origin)
        let inputs = CaptureInputLifecycle(capture:owner,originHostTime:origin,microphone:{ mic },system:{ system },failure:{ _ in })
        try await inputs.start()
        try await inputs.select(me:true,others:false,atMs:100)
        let before = owner.snapshot.manifest
        system.failingStart = true
        // D58: the refused Others turn-on would leave nothing selected, so Me stays as it was.
        let refused = try await inputs.select(me:false,others:true,atMs:200)
        XCTAssertEqual(refused,[.others:"deviceUnavailable"])
        XCTAssertEqual(owner.snapshot.manifest.refusals?.map { [$0.side,$0.code] },[["others","deviceUnavailable"]])
        XCTAssertEqual(owner.snapshot.manifest.refusals?.first?.atMs,200)
        XCTAssertTrue(owner.snapshot.me); XCTAssertFalse(owner.snapshot.others)
        XCTAssertEqual(owner.snapshot.manifest.events?.count,before.events?.count)
        XCTAssertEqual(mic.stops,0)
        mic.emit(at:0.1)
        try await inputs.stop(); try await owner.finish()
        let tracks = owner.snapshot.manifest.tracks.filter { $0.kind == "microphone" }
        XCTAssertEqual(tracks.count,1); XCTAssertEqual(tracks.first?.frames,9600)
    }
    @MainActor func testMeSelectionNeedsNoNativeTrackSlotAtBrowserTrackLimit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let owner = try OwnedBrowserCapture(parent:root,title:"Track limit",microphone:false)
        let origin = AVAudioTime.hostTime(forSeconds:ProcessInfo.processInfo.systemUptime)
        let mic = GeneratedInput("microphone",origin:origin), system = GeneratedInput("system",origin:origin)
        let inputs = CaptureInputLifecycle(capture:owner,originHostTime:origin,microphone:{ mic },system:{ system },failure:{ _ in })
        try await inputs.start()
        for index in 0..<64 { try owner.browserTrack(id:"r\(index)",label:"Other",kind:"remote",sampleRate:8000,channels:1) }
        let before = owner.snapshot.manifest
        let files = try FileManager.default.contentsOfDirectory(atPath:owner.snapshot.directory.path).sorted()
        try await inputs.select(me:true,others:false,atMs:100)
        XCTAssertTrue(owner.snapshot.me); XCTAssertFalse(owner.snapshot.others)
        XCTAssertEqual(owner.snapshot.manifest.events?.count,(before.events?.count ?? 0)+2)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:owner.snapshot.directory.path).sorted(),files)
        XCTAssertEqual(mic.starts,0); XCTAssertEqual(mic.stops,0)
        try owner.browserAudio(id:"r0",sequence:0,offsetMs:100,pcm:Data(repeating:1,count:1600))
        try await inputs.stop(); try await owner.finish()
        XCTAssertEqual(owner.snapshot.manifest.tracks.first?.frames,0)
    }
    @MainActor func testHardwareMicFailureCannotRefuseBrowserMeSelection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let owner = try OwnedBrowserCapture(parent:root,title:"Rejected source change",microphone:false)
        let origin = AVAudioTime.hostTime(forSeconds:ProcessInfo.processInfo.systemUptime)
        let mic = GeneratedInput("microphone",origin:origin), system = GeneratedInput("system",origin:origin)
        mic.failingStart = true
        let inputs = CaptureInputLifecycle(capture:owner,originHostTime:origin,microphone:{ mic },system:{ system },failure:{ _ in })
        try await inputs.start()
        try owner.browserTrack(id:"r",label:"Other",kind:"remote",sampleRate:8000,channels:1)
        try owner.browserAudio(id:"r",sequence:0,offsetMs:0,pcm:Data(repeating:1,count:1600))
        let before = owner.snapshot.manifest
        // D58: refused at 100, and the browser choice stands (the change would leave nothing).
        let refused = try await inputs.select(me:true,others:false,atMs:100)
        XCTAssertTrue(refused.isEmpty); XCTAssertEqual(mic.authorized,0)
        XCTAssertTrue(owner.snapshot.manifest.refusals?.isEmpty != false)
        XCTAssertTrue(owner.snapshot.me); XCTAssertFalse(owner.snapshot.others)
        XCTAssertEqual(owner.snapshot.manifest.events?.count,(before.events?.count ?? 0)+2)
        XCTAssertEqual(owner.snapshot.manifest.tracks.count,before.tracks.count)
        try owner.browserAudio(id:"r",sequence:1,offsetMs:100,pcm:Data(repeating:2,count:1600))
        try await inputs.stop(); try await owner.finish()
        XCTAssertEqual(owner.snapshot.manifest.tracks.first?.frames,800)
    }
    @MainActor func testTurningMeOffAfterACountedGapStillAppliesSelection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let owner = try OwnedBrowserCapture(parent:root,title:"Turn off after gap",microphone:true,browser:false)
        let origin = AVAudioTime.hostTime(forSeconds:ProcessInfo.processInfo.systemUptime)
        let mic = GeneratedInput("microphone",origin:origin), system = GeneratedInput("system",origin:origin)
        let inputs = CaptureInputLifecycle(capture:owner,originHostTime:origin,microphone:{ mic },system:{ system },failure:{ _ in })
        try await inputs.start()
        mic.emit(at:1.1)
        do { try await inputs.select(me:false,others:true,atMs:1200) }
        catch { try? await inputs.stop(); try? await owner.finish(); throw error }
        XCTAssertFalse(owner.snapshot.me); XCTAssertTrue(owner.snapshot.others)
        XCTAssertEqual(owner.snapshot.manifest.tracks.first { $0.kind == "microphone" }?.gapFrames,48000)
        XCTAssertEqual(owner.snapshot.manifest.tracks.first { $0.kind == "microphone" }?.ended,true)
        try await inputs.stop(); try await owner.finish()
        XCTAssertEqual(owner.snapshot.manifest.problemKind,"gap")
    }
    @MainActor func testRetryMePreservesSystemAndIgnoresFailureFromPreviousMic() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let owner = try OwnedBrowserCapture(parent:root,title:"Retry only Me",microphone:true,browser:false)
        let origin = AVAudioTime.hostTime(forSeconds:ProcessInfo.processInfo.systemUptime)
        let mic = GeneratedInput("microphone",origin:origin), system = GeneratedInput("system",origin:origin)
        let inputs = CaptureInputLifecycle(capture:owner,originHostTime:origin,microphone:{ mic },system:{ system },failure:{ _ in })
        mic.denied = true
        try await inputs.start()   // D58: refused, not failed.
        XCTAssertEqual(owner.snapshot.manifest.refusals?.map { [$0.side,$0.code] },[["me","permissionDenied"]])
        XCTAssertEqual(system.starts,1)
        mic.denied = false
        try await inputs.retry(.me)
        XCTAssertEqual(mic.starts,1); XCTAssertEqual(system.starts,1); XCTAssertEqual(system.stops,0)
        let previousFailure = mic.failure
        try await inputs.select(me:false,others:true,atMs:100)
        mic.firstAt = 0.3
        try await inputs.select(me:true,others:true,atMs:200)
        let handled = expectation(description:"Stale microphone callback handled")
        inputs.failureHandled = { inputs.failureHandled = nil; handled.fulfill() }
        previousFailure?("Late callback from the stopped microphone")
        await fulfillment(of:[handled],timeout:3)
        inputs.failureHandled = nil
        XCTAssertFalse(inputs.failedSides.contains(.me)); XCTAssertEqual(mic.stops,1)
        system.emit(at:0.1)
        try await inputs.stop(); try await owner.finish()
        XCTAssertEqual(owner.snapshot.manifest.tracks.first { $0.kind == "system" }?.frames,1600)
        XCTAssertEqual(owner.snapshot.manifest.state,"completed")
    }
    @MainActor func testLateMicFailureStopsOnlyItsInputAndRetainsSystemSamples() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let owner = try OwnedBrowserCapture(parent:root,title:"One input lost",microphone:true,browser:false)
        let origin = AVAudioTime.hostTime(forSeconds:ProcessInfo.processInfo.systemUptime)
        let mic = GeneratedInput("microphone",origin:origin), system = GeneratedInput("system",origin:origin)
        let inputs = CaptureInputLifecycle(capture:owner,originHostTime:origin,microphone:{ mic },system:{ system },failure:{ _ in })
        try await inputs.start()
        let handled = expectation(description:"Current microphone failure handled")
        inputs.failureHandled = { inputs.failureHandled = nil; handled.fulfill() }
        mic.failure?("Generated microphone failure")
        await fulfillment(of:[handled],timeout:3)
        inputs.failureHandled = nil
        XCTAssertTrue(inputs.failedSides.contains(.me)); XCTAssertEqual(mic.stops,1)
        XCTAssertEqual(system.stops,0)
        system.emit(at:0.1)
        try await inputs.stop(); try await owner.finish()
        XCTAssertEqual(owner.snapshot.manifest.tracks.first { $0.kind == "system" }?.frames,1600)
        XCTAssertEqual(owner.snapshot.manifest.state,"interrupted")
    }
    @MainActor func testDeniedMicrophoneDoesNotPreventSystemFallbackOrKeepRequestingPermission() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let owner = try OwnedBrowserCapture(parent:root,title:"Partial permission",microphone:true,browser:false)
        let origin = AVAudioTime.hostTime(forSeconds:ProcessInfo.processInfo.systemUptime)
        let mic = GeneratedInput("microphone",origin:origin), system = GeneratedInput("system",origin:origin)
        mic.denied = true
        let inputs = CaptureInputLifecycle(capture:owner,originHostTime:origin,microphone:{ mic },system:{ system },failure:{ _ in })
        // D58: a denied side is a refusal, not a failed start.
        try await inputs.start()
        XCTAssertEqual(owner.snapshot.manifest.refusals?.map { [$0.side,$0.code] },[["me","permissionDenied"]])
        try owner.browserLost(atMs:0)
        try await inputs.update(); try await inputs.update()
        XCTAssertEqual(mic.authorized,1); XCTAssertEqual(system.starts,1)
        XCTAssertEqual(inputs.failedSides,[.me])
        try await inputs.stop(); try await owner.finish()
        XCTAssertEqual(owner.snapshot.manifest.tracks.map(\.kind),["system"])
    }
    @MainActor func testTwoBrowserMeetingsNeverOpenNativeMeAndOnlyTheLostOneStartsSystem() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let a = try OwnedBrowserCapture(parent:root,title:"One",microphone:true)
        let b = try OwnedBrowserCapture(parent:root,title:"Two",microphone:true)
        let origin = AVAudioTime.hostTime(forSeconds:ProcessInfo.processInfo.systemUptime)
        let micA = GeneratedInput("microphone",origin:origin), micB = GeneratedInput("microphone",origin:origin)
        let systemA = GeneratedInput("system",origin:origin), systemB = GeneratedInput("system",origin:origin)
        let first = CaptureInputLifecycle(capture:a,originHostTime:origin,microphone:{ micA },system:{ systemA },failure:{ _ in })
        let second = CaptureInputLifecycle(capture:b,originHostTime:origin,microphone:{ micB },system:{ systemB },failure:{ _ in })
        try await first.start(); try await second.start()
        try b.browserTrack(id:"local",label:"Me",kind:"local",sampleRate:8000,channels:1)
        try b.browserAudio(id:"local",sequence:0,offsetMs:0,pcm:Data(repeating:0,count:1600))
        try a.browserLost(atMs:0); try await first.update()
        XCTAssertEqual(systemA.starts,1); XCTAssertEqual(systemB.starts,0)
        try await first.stop(); try await a.finish()
        XCTAssertEqual(micA.stops,0); XCTAssertEqual(micB.stops,0)
        try b.browserAudio(id:"local",sequence:1,offsetMs:100,pcm:Data(repeating:0,count:1600))
        try await second.stop(); try await b.finish()
        XCTAssertEqual(b.snapshot.manifest.tracks.count,1)
        XCTAssertEqual(b.snapshot.manifest.tracks[0].frames,1600)
        XCTAssertEqual(a.snapshot.manifest.tracks.map(\.kind),["system"])
    }
    @MainActor func testOthersOnlyDoesNotAuthorizeMicAndLossStartsOnlySystemInItsOwnFolder() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let owner = try OwnedBrowserCapture(parent:root,title:"Only others",microphone:false)
        let origin = AVAudioTime.hostTime(forSeconds:ProcessInfo.processInfo.systemUptime)
        let mic = GeneratedInput("microphone",origin:origin), system = GeneratedInput("system",origin:origin)
        let inputs = CaptureInputLifecycle(capture:owner,originHostTime:origin,microphone:{ mic },system:{ system },failure:{ _ in })
        try await inputs.start(); XCTAssertEqual(mic.authorized,0); XCTAssertEqual(system.starts,0)
        try owner.browserLost(atMs:0)
        try await inputs.update(); try await inputs.update()
        XCTAssertEqual(mic.authorized,0); XCTAssertEqual(system.starts,1)
        try await inputs.stop(); try await owner.finish()
        XCTAssertEqual(owner.snapshot.manifest.tracks.map(\.kind),["system"])
        XCTAssertEqual(owner.snapshot.manifest.tracks[0].frames,800)
        XCTAssertEqual(owner.snapshot.manifest.events?.last(where:{ $0.type == "othersSource" })?.source,"system")
        XCTAssertEqual(owner.snapshot.manifest.events?.last?.type,"end")
    }
    @MainActor func testNativeMeOffOnDrainsAndCreatesAFreshMicSpanWithoutStoppingSystem() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let owner = try OwnedBrowserCapture(parent:root,title:"Me toggle",microphone:true,browser:false)
        let origin = AVAudioTime.hostTime(forSeconds:ProcessInfo.processInfo.systemUptime)
        var microphones: [GeneratedInput] = []
        let system = GeneratedInput("system",origin:origin)
        let inputs = CaptureInputLifecycle(capture:owner,originHostTime:origin,microphone:{ let mic = GeneratedInput("microphone",origin:origin); mic.firstAt = Double(microphones.count)*0.3; microphones.append(mic); return mic },system:{ system },failure:{ _ in })
        try await inputs.start()
        try await inputs.select(me:false,others:true,atMs:100)
        XCTAssertEqual(microphones[0].stops,1)
        XCTAssertEqual(owner.snapshot.manifest.tracks.first { $0.kind == "microphone" }?.ended,true)
        microphones[0].emit(at:0.1) // Stopped driver has no route to a sink.
        try await inputs.select(me:true,others:true,atMs:200)
        XCTAssertEqual(microphones.count,2); XCTAssertEqual(system.starts,1)
        try await inputs.stop(); try await owner.finish()
        let tracks = owner.snapshot.manifest.tracks.filter { $0.kind == "microphone" }
        XCTAssertEqual(tracks.count,2); XCTAssertNotEqual(tracks[0].id,tracks[1].id)
        XCTAssertEqual(tracks[0].frames,4800)
        // D52.2: the reselected mic span starts at its 200 ms boundary; the wait for
        // its first buffer is a prefix (absence), never a gap.
        let reselected = owner.snapshot.manifest.events?.last { $0.type == "selection" && $0.me == true }?.atMs
        XCTAssertEqual(tracks[1].startOffsetMs,reselected); XCTAssertEqual(tracks[1].gaps?.map(\.kind),["prefix"])
        XCTAssertEqual(tracks[1].frames - (tracks[1].gaps?.first?.frames ?? 0),4800); XCTAssertNil(tracks[1].gapFrames)
        XCTAssertEqual(owner.snapshot.manifest.tracks.first { $0.kind == "system" }?.frames,800)
    }
    @MainActor func testDeniedMeSelectionLeavesTheWorkingSelectionAndBrowserUntouched() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let owner = try OwnedBrowserCapture(parent:root,title:"Denied mic",microphone:false,browser:false)
        let origin = AVAudioTime.hostTime(forSeconds:ProcessInfo.processInfo.systemUptime)
        let mic = GeneratedInput("microphone",origin:origin), system = GeneratedInput("system",origin:origin)
        mic.denied = true
        let inputs = CaptureInputLifecycle(capture:owner,originHostTime:origin,microphone:{ mic },system:{ system },failure:{ _ in })
        // D58: refused, and the working selection stands (the change would leave nothing).
        let refused = try await inputs.select(me:true,others:false,atMs:0)
        XCTAssertEqual(refused,[.me:"permissionDenied"])
        XCTAssertFalse(owner.snapshot.me); XCTAssertTrue(owner.snapshot.others); XCTAssertFalse(owner.snapshot.browserAlive)
        XCTAssertEqual(owner.snapshot.manifest.events?.count,2); XCTAssertEqual(mic.starts,0)
        try await inputs.stop(); try await owner.finish()
    }
    @MainActor func testStopDuringPermissionWaitPreventsALateMicrophoneStart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let owner = try OwnedBrowserCapture(parent:root,title:"Pending permission",microphone:true,browser:false)
        let origin = AVAudioTime.hostTime(forSeconds:ProcessInfo.processInfo.systemUptime)
        let mic = GeneratedInput("microphone",origin:origin), system = GeneratedInput("system",origin:origin)
        mic.holdPermission = true
        let permission = expectation(description:"Microphone OS permission requested")
        mic.onAuthorize = { mic.onAuthorize = nil; permission.fulfill() }
        let inputs = CaptureInputLifecycle(capture:owner,originHostTime:origin,microphone:{ mic },system:{ system },failure:{ _ in })
        defer { inputs.authorizationHandled = nil; mic.onAuthorize = nil; mic.releasePermissions() }
        let starting = Task { try await inputs.start() }
        await fulfillment(of:[permission],timeout:3)
        XCTAssertFalse(mic.permissions.isEmpty)
        let systemStartedBeforeReply = system.starts
        let stopped = expectation(description:"Stop completed without permission reply")
        let stopping = Task { try await inputs.stop(); stopped.fulfill() }
        await fulfillment(of:[stopped],timeout:3)
        let authorized = expectation(description:"Late microphone permission handled after Stop")
        inputs.authorizationHandled = { inputs.authorizationHandled = nil; authorized.fulfill() }
        mic.releasePermissions()
        await fulfillment(of:[authorized],timeout:3)
        inputs.authorizationHandled = nil
        try await starting.value; try await stopping.value; try await owner.finish()
        XCTAssertEqual(systemStartedBeforeReply,1,"Available Others must not wait for microphone permission")
        XCTAssertEqual(mic.starts,0); XCTAssertEqual(system.stops,1)
        XCTAssertEqual(owner.snapshot.manifest.tracks.map(\.kind),["system"])
    }
    @MainActor func testMicrophoneRateAndChannelChangeSurvivesInLiveAndStagedLifecycle() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Mic-bt-lifecycle-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = try OwnedBrowserCapture(parent: root, title: "Bluetooth mic lifecycle", microphone: true, browser: false)
        let origin = AVAudioTime.hostTime(forSeconds: ProcessInfo.processInfo.systemUptime)
        let center = NotificationCenter()
        var engines: [FakeLifecycleMicEngine] = []
        let system = GeneratedInput("system", origin: origin)
        final class FailureBox: @unchecked Sendable { let lock = NSLock(); var items: [String] = []; func add(_ s: String) { lock.withLock { items.append(s) } }; var snapshot: [String] { lock.withLock { items } } }
        let failures = FailureBox()
        let inputs = CaptureInputLifecycle(
            capture: owner,
            originHostTime: origin,
            microphone: {
                let engine = FakeLifecycleMicEngine(
                    sampleRate: engines.isEmpty ? 44_100 : 48_000,
                    channels: engines.isEmpty ? 2 : 1,
                    origin: origin,
                    initialOffsetSeconds: engines.isEmpty ? 0.0 : 0.6
                )
                engines.append(engine)
                return DriverBackedMicrophoneInput(engine: engine, notificationCenter: center)
            },
            system: { system },
            failure: { failures.add($0) }
        )

        // Live path (begin): 44.1 kHz stereo -> Bluetooth switch -> 16 kHz mono.
        try await inputs.start()
        XCTAssertEqual(engines.count, 1)
        let liveEngine = engines[0]
        liveEngine.emit(seconds: 0.1, durationSeconds: 0.1)
        liveEngine.currentFormat = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        center.post(name: .AVAudioEngineConfigurationChange, object: liveEngine.token)
        liveEngine.emit(seconds: 0.2, durationSeconds: 0.1)
        XCTAssertTrue(failures.snapshot.isEmpty, "Live microphone rate/channel change must not fail: \(failures.snapshot)")
        XCTAssertTrue(owner.snapshot.me)

        // Staged path (prepare -> activate): toggle Me off then back on, then switch 48 kHz mono -> 24 kHz stereo.
        try await inputs.select(me: false, others: true, atMs: 400)
        try await inputs.select(me: true, others: true, atMs: 500)
        XCTAssertEqual(engines.count, 2)
        let stagedEngine = engines[1]
        stagedEngine.emit(seconds: 0.7, durationSeconds: 0.1)
        stagedEngine.currentFormat = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 2)!
        center.post(name: .AVAudioEngineConfigurationChange, object: stagedEngine.token)
        stagedEngine.emit(seconds: 0.8, durationSeconds: 0.1)

        try await inputs.stop()
        try await owner.finish()

        XCTAssertTrue(failures.snapshot.isEmpty, "Staged microphone rate/channel change must not fail: \(failures.snapshot)")
        XCTAssertNil(owner.snapshot.manifest.problem)
        let micTracks = owner.snapshot.manifest.tracks.filter { $0.kind == "microphone" }
        XCTAssertEqual(micTracks.count, 2)
        for track in micTracks {
            XCTAssertEqual(track.sampleRate, 48_000)
            XCTAssertGreaterThan(track.frames, 8_000, "Track must include frames from before and after format change")
        }
    }
}

private final class FakeLifecycleMicEngine: MicrophoneAudioEngine {
    let token = NSObject()
    var notificationObject: AnyObject? { token }
    var currentFormat: AVAudioFormat
    let origin: UInt64
    let initialOffsetSeconds: Double
    private var tapBlock: (@Sendable (AVAudioPCMBuffer, UInt64) -> Void)?

    init(sampleRate: Double, channels: AVAudioChannelCount, origin: UInt64, initialOffsetSeconds: Double) {
        self.currentFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels)!
        self.origin = origin
        self.initialOffsetSeconds = initialOffsetSeconds
    }

    func inputFormat() -> AVAudioFormat { currentFormat }

    func installTap(bufferSize: AVAudioFrameCount, format: AVAudioFormat, block: @escaping @Sendable (AVAudioPCMBuffer, UInt64) -> Void) {
        tapBlock = block
    }

    func removeTap() { tapBlock = nil }

    func start() throws {
        emit(seconds: initialOffsetSeconds, durationSeconds: 0.1)
    }

    func stop() {}

    func emit(seconds: Double, durationSeconds: Double) {
        guard let tapBlock else { return }
        let frameCount = AVAudioFrameCount((currentFormat.sampleRate * durationSeconds).rounded())
        let buffer = AVAudioPCMBuffer(pcmFormat: currentFormat, frameCapacity: frameCount)!
        buffer.frameLength = frameCount
        let channels = Int(currentFormat.channelCount)
        for ch in 0..<channels {
            let ptr = buffer.floatChannelData![ch]
            for i in 0..<Int(frameCount) {
                ptr[i] = Float(sin(2 * Double.pi * 440 * Double(i) / currentFormat.sampleRate)) * 0.3
            }
        }
        tapBlock(buffer, origin + AVAudioTime.hostTime(forSeconds: seconds))
    }
}

@MainActor private final class DriverBackedMicrophoneInput: CaptureInput {
    private let driver: MicrophoneCaptureDriver
    init(engine: any MicrophoneAudioEngine, notificationCenter: NotificationCenter) {
        self.driver = MicrophoneCaptureDriver(makeEngine: { engine }, notificationCenter: notificationCenter)
    }
    func authorize() async throws {}
    func start(sink: RecordingSink, failure: @escaping @Sendable (String) -> Void) throws {
        try driver.start(
            sink: sink,
            label: "Your microphone",
            missingError: { RecordingError.invalid("missing") },
            changedMessage: "microphoneChanged",
            failure: failure
        )
    }
    func stop() { driver.stop() }
}

@MainActor private final class SignalInputGate { var allowed = true }
