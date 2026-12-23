// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import Foundation
import ZirmetoKit
@testable import ZirmetoBrowserControl

final class ControlRegistryTests: XCTestCase {
    func testSuccessfulStopRetiresItsCaptureDespiteAnInterveningStatus() throws {
        var state = BrowserControlRegistry(); try ready(&state,tabs:[2,3])
        try send(status([2,3]),&state)
        let stopped = try XCTUnwrap(state.stop(.init(peer:peer,tabID:2)))
        // A still-recording snapshot can arrive while Stop is flushing. Its
        // revision must not make a successful Stop leave the old capture live.
        try send(status([2,3]),&state)
        try result(stopped,&state,status:status([3]))
        XCTAssertEqual(state.snapshots.first?.captures.map(\.key.tabID),[3])
        XCTAssertEqual(state.stopAll().map(\.key.tabID),[3],"Stop all must not enqueue another Stop for the completed capture")
    }
    func testOldStopAcknowledgementPreservesAReplacementCapture() throws {
        var state = BrowserControlRegistry(); try ready(&state)
        try send(status([2]),&state)
        let stopped = try XCTUnwrap(state.stop(.init(peer:peer,tabID:2)))
        var newer = status([2])
        var sessions = newer["sessions"] as! [[String:Any]]
        sessions[0]["captureId"] = "replacement-capture"
        newer["sessions"] = sessions
        try send(newer,&state)
        try result(stopped,&state,status:status([]))
        XCTAssertEqual(state.snapshots.first?.captures.first?.captureID,"replacement-capture")
    }
    func testStopWhileStartIsPendingBindsTheStartedCaptureIdentity() throws {
        var state = BrowserControlRegistry(); try ready(&state)
        let started = try state.start(.init(peer:peer,tabID:2),microphone:true)
        let stopped = try XCTUnwrap(state.stop(started.key))
        try result(started,&state,status:status([2]))
        try send(status([2]),&state)
        try result(stopped,&state,status:status([]))
        XCTAssertTrue(state.snapshots.first?.captures.isEmpty == true)
        XCTAssertTrue(state.stopAll().isEmpty,"An acknowledged queued Stop must not leave a duplicate command for the next call")
    }
    func testTransientZeroDiscoveryCannotArmAnActiveCallForAutoRestart() throws {
        var state = BrowserControlRegistry(); try ready(&state)
        try send(status([2]),&state)
        try send(["type":"meetings","meetings":[["tabId":2,"title":"Wake-up","url":"https://meet.example/2","sourceCount":0]]],&state)
        // The extension's own Stop reports status; it does not call the app's
        // explicit stop(), which would independently re-arm suppression.
        try send(status([]),&state)
        try meetings([2],&state)
        XCTAssertTrue(state.automaticStarts(microphone:true).isEmpty)
    }
    func testTransientZeroDiscoveryPreservesRetainedInterruptedCallSuppression() throws {
        var state = BrowserControlRegistry(); try ready(&state)
        state.setRetainedCaptureIDs(["capture-2"])
        var snapshot = status([])
        snapshot["interrupted"] = [["recording":false,"tabId":2,"captureId":"capture-2","path":NSNull(),"message":"Interrupted"]]
        try send(snapshot,&state)
        try meetings([],&state)
        state.setRetainedCaptureIDs([])
        try send(status([]),&state)
        try meetings([2],&state)
        XCTAssertTrue(state.automaticStarts(microphone:true).isEmpty)
    }
    func testCommandSnapshotsRespectIssueOrderWithoutAnInterveningStatus() throws {
        for reversed in [false,true] {
            var state = BrowserControlRegistry(); try ready(&state,tabs:[2,3])
            let requests = state.startAll(microphone:true)
            if reversed {
                try result(requests[1],&state,status:status([2,3]))
                try result(requests[0],&state,status:status([2]))
            } else {
                try result(requests[0],&state,status:status([2]))
                try result(requests[1],&state,status:status([2,3]))
            }
            XCTAssertEqual(state.snapshots.first?.captures.map { $0.key.tabID },[2,3])
        }
    }
    func testResultSnapshotIncludesRetainedInterruptedCaptures() throws {
        var state = BrowserControlRegistry(); try ready(&state)
        let request = try XCTUnwrap(state.startAll(microphone:true).first)
        state.setRetainedCaptureIDs(["capture-2"])
        var snapshot = status([])
        snapshot["interrupted"] = [["recording":false,"tabId":2,"captureId":"capture-2","path":NSNull(),"message":"Interrupted"]]
        try result(request,&state,ok:false,status:snapshot)
        XCTAssertEqual(state.snapshots.first?.interrupted.first?.captureID,"capture-2")
    }
    func testBatchUsesEachMeetingsMicrophoneChoice() throws {
        var state = BrowserControlRegistry(); try ready(&state,tabs:[2,3])
        let requests = state.startAll(microphone:true,choices:[.init(peer:peer,tabID:2):false])
        XCTAssertEqual(requests.count,2)
        for request in requests { XCTAssertEqual(try JSONParser.parse(request.data)["microphone"]?.bool,request.key.tabID == 3) }
    }
    func testRecoveredWorkerCannotRestartTheSameCallWhileItsOwnedFolderUsesFallback() throws {
        var state = BrowserControlRegistry()
        state.setRetainedCaptureIDs(["capture-2"])
        try hello(&state); try meetings([2,3],&state)
        var snapshot = status([])
        snapshot["interrupted"] = [["recording":false,"tabId":2,"captureId":"capture-2","path":"/untrusted-advisory","message":"Interrupted"]]
        try send(snapshot,&state)
        XCTAssertEqual(state.snapshots.first?.interrupted.first?.captureID,"capture-2")
        XCTAssertTrue(state.snapshots.first?.captures.isEmpty == true)
        XCTAssertThrowsError(try state.start(.init(peer:peer,tabID:2),microphone:true))
        XCTAssertEqual(state.automaticStarts(microphone:true).map { $0.key.tabID },[3])
        state.setRetainedCaptureIDs([])
        XCTAssertTrue(state.automaticStarts(microphone:true).isEmpty,"Saving fallback must not auto-restart the same call")
        XCTAssertEqual(try state.start(.init(peer:peer,tabID:2),microphone:false).key.tabID,2,"Explicit Record may start again after Stop")
    }
    func testRetainedCaptureIdentityDoesNotSuppressSameTabInAnotherProfile() throws {
        var state = BrowserControlRegistry(); try hello(&state); try meetings([2],&state)
        var snapshot = status([])
        snapshot["interrupted"] = [["recording":false,"tabId":2,"captureId":"retained","path":NSNull(),"message":"Interrupted"]]
        try send(snapshot,&state)
        state.setRetainedCaptureIDs(["retained"])
        let other = UUID(); try hello(&state,peer:other); try meetings([2],&state,peer:other); try send(status([]),&state,peer:other)
        XCTAssertEqual(state.startAll(microphone:false).map { $0.key.peer },[other])
    }
    func testEvidenceAwareAutoWaitsForAudioWhileManualRecordStillWorks() throws {
        for manual in [false,true] {
            var state = BrowserControlRegistry()
            try evidenceHello(&state)
            try evidenceMeeting(&state,heard:false)
            try send(status([]),&state)
            XCTAssertEqual(state.snapshots.first?.meetings.count,1,"Pre-join stays listed")
            XCTAssertTrue(state.automaticStarts(microphone:false).isEmpty)
            if manual {
                XCTAssertEqual(state.startAll(microphone:false).map { $0.key.tabID },[2],"Explicit Record is unchanged")
            } else {
                try evidenceMeeting(&state,heard:true)
                let requests = state.automaticStarts(microphone:false)
                XCTAssertEqual(requests.map { $0.key.tabID },[2])
                XCTAssertTrue(state.automaticStarts(microphone:false).isEmpty,"One auto attempt per call")
            }
        }
    }
    func testEvidenceMissingFailsClosedForAutoOnly() throws {
        var state = BrowserControlRegistry(); try evidenceHello(&state)
        try meetings([2],&state); try send(status([]),&state)
        XCTAssertTrue(state.automaticStarts(microphone:true).isEmpty)
        XCTAssertEqual(try state.start(.init(peer:peer,tabID:2),microphone:true).key.tabID,2)
    }
    func testEvidenceNeverChangesLegacyAutoPolicyOrSourceCountGate() throws {
        var legacy = BrowserControlRegistry(); try ready(&legacy)
        try evidenceMeeting(&legacy,heard:false)
        XCTAssertEqual(legacy.automaticStarts(microphone:true).count,1)
        var aware = BrowserControlRegistry(); try evidenceHello(&aware)
        try evidenceMeeting(&aware,heard:true,count:0); try send(status([]),&aware)
        XCTAssertTrue(aware.automaticStarts(microphone:true).isEmpty)
        XCTAssertTrue(aware.startAll(microphone:true).isEmpty)
    }
    func testEvidenceHandoffAndTransientLossCannotRestartStoppedCall() throws {
        var state = BrowserControlRegistry(); try evidenceHello(&state)
        try evidenceMeeting(&state,heard:true); try send(status([]),&state)
        let start = try XCTUnwrap(state.automaticStarts(microphone:true).first)
        try result(start,&state,status:status([2]))
        // Connected peer replacement keeps the extension's heard latch. Neither
        // handoff nor a transient false value changes the app's Stop suppression.
        try evidenceMeeting(&state,heard:true)
        XCTAssertTrue(state.automaticStarts(microphone:true).isEmpty)
        let stop = try XCTUnwrap(state.stop(start.key)); try result(stop,&state,status:status([]))
        try evidenceMeeting(&state,heard:false); try evidenceMeeting(&state,heard:true)
        XCTAssertTrue(state.automaticStarts(microphone:true).isEmpty)
        XCTAssertTrue(state.snapshots.first?.captures.isEmpty == true)
    }
    func testEvidenceIsStrictBooleanAndScopedToCompanion() throws {
        var state = BrowserControlRegistry(); try evidenceHello(&state)
        try evidenceMeeting(&state,heard:false); try send(status([]),&state)
        let other = UUID(); try hello(&state,peer:other); try meetings([2],&state,peer:other); try send(status([]),&state,peer:other)
        XCTAssertEqual(state.automaticStarts(microphone:true).map { $0.key.peer },[other])
        for invalid: Any in [1,"true",NSNull()] {
            XCTAssertThrowsError(try send(["type":"meetings","meetings":[["tabId":2,"title":"Pre-join","url":"https://meet.example/2","sourceCount":1,"heard":invalid]]],&state))
        }
    }
    /// D51 (Mac): with requireMultiStream an older companion is never asked to start a capture,
    /// manually, for all meetings or automatically; a 0.2.12 hello still starts.
    func testAnAppRequiringMultiStreamStartsNothingOnAnOlderCompanion() throws {
        var state = BrowserControlRegistry(); state.requireMultiStream = true
        try ready(&state)
        XCTAssertThrowsError(try state.start(.init(peer:peer,tabID:2),microphone:true)) {
            XCTAssertEqual($0 as? BrowserControlStateError,.incompatible)
        }
        XCTAssertTrue(state.startAll(microphone:true).isEmpty)
        XCTAssertTrue(state.automaticStarts(microphone:true).isEmpty)
        var current = BrowserControlRegistry(); current.requireMultiStream = true
        try current.connect(.init(id:peer,role:.control,browser:"Chrome"))
        try send(["type":"hello","version":1,"capabilities":["independent-sessions-v1","page-state-v1","multi-stream-v1"]],&current)
        try meetings([2],&current); try send(status([]),&current)
        XCTAssertEqual(current.startAll(microphone:true).count,1)
        // The protocol's default still starts an older companion (the shared auto-start vectors).
        var protocolDefault = BrowserControlRegistry()
        try ready(&protocolDefault)
        XCTAssertEqual(protocolDefault.startAll(microphone:true).count,1)
    }
    func evidenceHello(_ state: inout BrowserControlRegistry) throws {
        try state.connect(.init(id:peer,role:.control,browser:"Chrome"))
        try send(["type":"hello","version":1,"capabilities":["independent-sessions-v1","call-evidence-v1"]],&state)
    }
    func evidenceMeeting(_ state: inout BrowserControlRegistry, heard: Bool, count: Int = 1) throws {
        try send(["type":"meetings","meetings":[["tabId":2,"title":"Pre-join","url":"https://meet.example/2","sourceCount":count,"heard":heard]]],&state)
    }
    let peer = UUID()
    func send(_ value: [String:Any], _ state: inout BrowserControlRegistry, peer: UUID? = nil) throws {
        try state.receive(JSONSerialization.data(withJSONObject:value),from:peer ?? self.peer)
    }
    func hello(_ state: inout BrowserControlRegistry, peer: UUID? = nil, independent: Bool = true) throws {
        let id = peer ?? self.peer
        try state.connect(.init(id:id,role:.control,browser:"Chrome"))
        try send(["type":"hello","version":1,"capabilities":independent ? ["independent-sessions-v1"] : []],&state,peer:id)
    }
    func meetings(_ tabs: [Int], _ state: inout BrowserControlRegistry, peer: UUID? = nil) throws {
        try send(["type":"meetings","meetings":tabs.map { ["tabId":$0,"title":"Meeting \($0)","url":"https://meet.example/\($0)","sourceCount":1] }],&state,peer:peer)
    }
    func status(_ tabs: [Int], sessions: Bool = true) -> [String:Any] {
        var value: [String:Any] = ["type":"status","recording":!tabs.isEmpty,"tabId":tabs.first.map { $0 as Any } ?? NSNull(),"path":NSNull(),"message":"Ready"]
        if sessions { value["sessions"] = tabs.map { ["recording":true,"tabId":$0,"captureId":"capture-\($0)","path":"/advisory/\($0)","message":"Recording","tracks":1,"stopping":false] } }
        return value
    }
    func ready(_ state: inout BrowserControlRegistry, tabs: [Int] = [2], independent: Bool = true) throws {
        try hello(&state,independent:independent); try meetings(tabs,&state); try send(status([]),&state)
    }
    func result(_ request: BrowserControlRequest, _ state: inout BrowserControlRegistry, ok: Bool = true, status: [String:Any]? = nil) throws {
        var json: [String:Any] = ["type":"result","requestId":request.id,"ok":ok]
        if let status { json["status"] = status }
        try send(json,&state,peer:request.key.peer)
    }
    func testExplicitRecordNamespacesTwoProfilesAndPreservesMicrophoneChoice() throws {
        var state = BrowserControlRegistry(); try ready(&state)
        let other = UUID(); try hello(&state,peer:other); try meetings([2],&state,peer:other); try send(status([]),&state,peer:other)
        let requests = state.startAll(microphone:false)
        XCTAssertEqual(requests.count,2); XCTAssertEqual(Set(requests.map(\.id)).count,2)
        XCTAssertEqual(Set(requests.map { $0.key.peer }),Set([peer,other]))
        for request in requests {
            let json = try JSONParser.parse(request.data)
            XCTAssertEqual(json["tabId"]?.int,2); XCTAssertEqual(json["independent"]?.bool,true)
            XCTAssertEqual(json["captureLocal"]?.bool,false); XCTAssertEqual(json["microphone"]?.bool,false)
            XCTAssertEqual(json["mode"]?.string,"tracks"); XCTAssertNil(json["path"])
        }
        XCTAssertTrue(state.startAll(microphone:true).isEmpty)
    }
    func testFirstStatusReconcilesExistingCaptureBeforeAutoStartAndNeverRestartsIt() throws {
        var state = BrowserControlRegistry(); try hello(&state); try meetings([2],&state)
        XCTAssertTrue(state.automaticStarts(microphone:true).isEmpty)
        XCTAssertThrowsError(try state.start(.init(peer:peer,tabID:2),microphone:true))
        try send(status([2]),&state); XCTAssertTrue(state.automaticStarts(microphone:true).isEmpty)
        try send(status([]),&state); XCTAssertTrue(state.automaticStarts(microphone:true).isEmpty)
        try meetings([],&state); try meetings([2],&state)
        XCTAssertEqual(state.automaticStarts(microphone:true).count,1)
    }
    func testEmptySessionsOverridesLegacyTopLevelRecording() throws {
        var state = BrowserControlRegistry(); try hello(&state); try meetings([2],&state)
        var value = status([2]); value["sessions"] = [] as [Any]
        try send(value,&state)
        XCTAssertTrue(try XCTUnwrap(state.snapshots.first).captures.isEmpty)
        XCTAssertEqual(state.startAll(microphone:true).count,1)
    }
    func testStopCancelsPendingStartOnlyOnceAndDoesNotTargetOtherPeer() throws {
        var state = BrowserControlRegistry(); try ready(&state,tabs:[2,3])
        _ = state.startAll(microphone:true)
        let key = BrowserMeetingKey(peer:peer,tabID:2)
        let stop = try XCTUnwrap(state.stop(key)); XCTAssertEqual(stop.action,.stop)
        XCTAssertEqual(try JSONParser.parse(stop.data)["tabId"]?.int,2)
        XCTAssertNil(try state.stop(key))
        XCTAssertEqual(state.stopAll().map { $0.key.tabID },[3])
    }
    func testAutoStartFailureDoesNotLoopButFutureMeetingCanStart() throws {
        var state = BrowserControlRegistry(); try ready(&state)
        let request = try XCTUnwrap(state.automaticStarts(microphone:true).first)
        try result(request,&state,ok:false)
        XCTAssertTrue(state.automaticStarts(microphone:true).isEmpty)
        try meetings([],&state); try meetings([2],&state)
        XCTAssertEqual(state.automaticStarts(microphone:false).count,1)
        XCTAssertEqual(state.outcomes.last?.ok,false)
    }
    func testOutOfOrderResultsCorrelateByRequestAndDoNotResurrectNewerStatus() throws {
        var state = BrowserControlRegistry(); try ready(&state,tabs:[2,3])
        let starts = state.startAll(microphone:true)
        try send(status([2,3]),&state); try send(status([]),&state)
        try result(starts[1],&state,status:status([2,3]))
        try result(starts[0],&state,status:status([2]))
        XCTAssertEqual(state.outcomes.map(\.requestID),[starts[1].id,starts[0].id])
        XCTAssertTrue(try XCTUnwrap(state.snapshots.first).captures.isEmpty)
    }
    func testControlLossDropsDiscoveryWithoutInventingStopAndLeavesOtherPeerUsable() throws {
        var state = BrowserControlRegistry(); try ready(&state)
        let first = try XCTUnwrap(state.startAll(microphone:true).first)
        let other = UUID(); try hello(&state,peer:other); try meetings([2],&state,peer:other); try send(status([]),&state,peer:other)
        state.disconnect(peer)
        XCTAssertEqual(state.outcomes.last?.requestID,first.id)
        XCTAssertEqual(state.snapshots.count,1)
        XCTAssertEqual(state.startAll(microphone:true).first?.key.peer,other)
    }
    func testLegacyPeerCanStopExistingCaptureButCannotStartIndependentCapture() throws {
        var state = BrowserControlRegistry(); try ready(&state,independent:false)
        XCTAssertTrue(state.startAll(microphone:true).isEmpty)
        try send(status([2],sessions:false),&state)
        let stop = try XCTUnwrap(state.stop(.init(peer:peer,tabID:2)))
        XCTAssertNil(try JSONParser.parse(stop.data)["independent"])
        XCTAssertEqual(try JSONParser.parse(stop.data)["tabId"]?.int,2)
    }
    func testMalformedReplacementIsAtomicAndUnknownMessagesOrResultsAreHarmless() throws {
        var state = BrowserControlRegistry(); try ready(&state)
        for raw in ["{\"type\":\"meetings\",\"meetings\":[{\"tabId\":true}]}",
                    "{\"type\":\"status\",\"recording\":false,\"tabId\":1.0,\"path\":null,\"message\":\"Ready\"}",
                    "{\"type\":\"status\",\"recording\":false,\"tabId\":null,\"path\":null,\"message\":\"Ready\",\"sessions\":false}"] {
            XCTAssertThrowsError(try state.receive(Data(raw.utf8),from:peer))
            XCTAssertEqual(state.snapshots.first?.meetings.count,1)
            XCTAssertTrue(state.snapshots.first?.reconciled == true)
        }
        try send(["type":"result","requestId":42,"ok":true],&state)
        try send(["type":"result","requestId":"old","ok":true],&state)
        try send(["type":"future","action":"start","tabId":2],&state)
        XCTAssertTrue(state.outcomes.isEmpty)
    }
    func testStopAllIntentSurvivesThe128CommandWindow() throws {
        var state = BrowserControlRegistry(); try ready(&state,tabs:Array(0..<100))
        let starts = state.startAll(microphone:true); XCTAssertEqual(starts.count,100)
        var stops = state.stopAll(); XCTAssertEqual(stops.count,28)
        for request in starts { try result(request,&state) }
        stops += state.drainStops()
        XCTAssertEqual(stops.count,100); XCTAssertEqual(Set(stops.map(\.key)).count,100)
        for request in stops { try result(request,&state) }
        XCTAssertTrue(state.drainStops().isEmpty)
    }
}
