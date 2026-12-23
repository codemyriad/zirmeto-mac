// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
import ZirmetoKit
@testable import ZirmetoBrowserControl

@Suite struct CallsV2PolicyConformanceTests {
    private static func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    /// Runs every macOS-applicable literal vector from `browser-protocol/conformance/calls/policy-vectors.json`
    /// directly against production `CallsV2Policy`.
    @Test func conformancePolicyVectors() throws {
        let url = Self.repoRoot().appendingPathComponent("browser-protocol/conformance/calls/policy-vectors.json")
        let data = try Data(contentsOf: url)
        let root = try JSONParser.parse(data)
        let cases = try #require(root["cases"]?.array)
        var executed = 0

        for item in cases {
            let name = try #require(item["name"]?.string)
            let platform = item["platform"]?.string ?? "linux"
            let steps = try #require(item["steps"]?.array)
            let expected = try #require(item["expect"]?.array)

            // PipeWire fallback is Linux-only; run all non-pipewire cases plus explicit mac cases.
            let usesPipewire = platform == "linux" && (
                steps.contains { $0["pipewire"] != nil } ||
                expected.contains { $0["route"]?.string == "pipewire" }
            )
            if usesPipewire { continue }

            let autoRecord = item["autoRecord"]?.bool ?? true
            var policy = CallsV2Policy(autoRecord: autoRecord)
            var actual: [[String: String]] = []

            func record(_ actions: [CallsV2Policy.Action]) {
                for action in actions {
                    switch action {
                    case let .start(tabId, callId, automatic, atMs):
                        var dict: [String: String] = [
                            "atMs": String(atMs),
                            "action": "start",
                            "route": "browser",
                            "tabId": String(tabId),
                            "automatic": automatic ? "true" : "false"
                        ]
                        if let callId { dict["callId"] = callId }
                        actual.append(dict)
                    case let .stop(tabId, reason, atMs):
                        actual.append([
                            "atMs": String(atMs),
                            "action": "stop",
                            "route": "browser",
                            "tabId": String(tabId),
                            "reason": reason.rawValue
                        ])
                    case let .discard(tabId, atMs):
                        actual.append([
                            "atMs": String(atMs),
                            "action": "discard",
                            "route": "browser",
                            "tabId": String(tabId)
                        ])
                    case let .hold(tabId, atMs):
                        actual.append([
                            "atMs": String(atMs),
                            "action": "hold",
                            "route": "browser",
                            "tabId": String(tabId)
                        ])
                    case let .continueCall(tabId, callId, atMs):
                        actual.append([
                            "atMs": String(atMs),
                            "action": "continue",
                            "route": "browser",
                            "tabId": String(tabId),
                            "callId": callId
                        ])
                    }
                }
            }

            for step in steps {
                let atMs = Int64(try #require(step["atMs"]?.int))
                if let started = step["callStarted"] {
                    let tabId = try #require(started["tabId"]?.int)
                    let callId = try #require(started["callId"]?.string)
                    record(policy.callStarted(tabId: tabId, callId: callId, atMs: atMs))
                } else if let ended = step["callEnded"] {
                    let tabId = try #require(ended["tabId"]?.int)
                    let callId = try #require(ended["callId"]?.string)
                    let reason = try #require(ended["reason"]?.string.flatMap(CallsV2Policy.EndReason.init(rawValue:)))
                    record(policy.callEnded(tabId: tabId, callId: callId, reason: reason, atMs: atMs))
                } else if let rows = step["meetings"]?.array {
                    let mapped = try rows.map { row -> CallsV2Policy.MeetingRow in
                        let tabId = try #require(row["tabId"]?.int)
                        let callId = row["callId"]?.string
                        return .init(tabId: tabId, callId: callId)
                    }
                    record(policy.reconcile(meetings: mapped, atMs: atMs))
                } else if let tabId = step["userRecord"]?.int {
                    record(policy.userRecord(tabId: tabId, callId: step["callId"]?.string, atMs: atMs))
                } else if let tabId = step["userStop"]?.int {
                    record(policy.userStop(tabId: tabId, atMs: atMs))
                } else if let tabId = step["userDiscard"]?.int {
                    record(policy.userDiscard(tabId: tabId, atMs: atMs))
                } else if let tabId = step["remoteSpeech"]?.int {
                    record(policy.remoteSpeech(tabId: tabId, atMs: atMs))
                } else if step["disconnected"]?.bool == true {
                    record(policy.disconnected(atMs: atMs))
                } else if step["pipewire"] != nil || step["tick"]?.bool == true || step["localSpeech"] != nil {
                    // macOS ignores pipewire; advance timers only.
                    record(policy.advance(atMs: atMs))
                }
            }

            let expectedNormalized: [[String: String]] = expected.map { item in
                var dict: [String: String] = [:]
                for (k, v) in item.object ?? [] {
                    if let s = v.string { dict[k] = s }
                    else if let i = v.int { dict[k] = String(i) }
                    else if let b = v.bool { dict[k] = b ? "true" : "false" }
                }
                return dict
            }
            #expect(actual == expectedNormalized, "Vector failed: \(name)")
            executed += 1
        }
        #expect(executed == 16, "Expected all 16 non-PipeWire + mac policy vectors to run")
    }

    @Test func mutedJoinSustainedMuteRemoteSilenceAndHangup() {
        var policy = CallsV2Policy(autoRecord: true)
        // Join muted: callStarted fires immediately with no mic/energy requirement.
        let started = policy.callStarted(tabId: 7, callId: "call-muted", atMs: 1_000)
        #expect(started == [.start(tabId: 7, callId: "call-muted", automatic: true, atMs: 1_000)])

        // Stay muted for 5 minutes (300_000 ms): no stop!
        #expect(policy.advance(atMs: 301_000).isEmpty)
        #expect(policy.recordings[7] != nil)

        // Remote silence for another 2 minutes (120_000 ms): no stop!
        #expect(policy.advance(atMs: 421_000).isEmpty)
        #expect(policy.recordings[7] != nil)

        // Hangup: peersClosed ends with callEnded and is NOT discarded (> 60 s).
        let ended = policy.callEnded(tabId: 7, callId: "call-muted", reason: .peersClosed, atMs: 422_000)
        #expect(ended == [.stop(tabId: 7, reason: .callEnded, atMs: 422_000)])
        #expect(policy.recordings.isEmpty)
    }

    @Test func shortFalseStartWithoutRemoteSpeechDiscardsWhileWithSpeechKeeps() {
        // Without remote speech (< 60 s): discarded automatically.
        var silent = CallsV2Policy(autoRecord: true)
        _ = silent.callStarted(tabId: 1, callId: "c1", atMs: 0)
        let silentEnd = silent.callEnded(tabId: 1, callId: "c1", reason: .peersClosed, atMs: 15_000)
        #expect(silentEnd == [
            .stop(tabId: 1, reason: .callEnded, atMs: 15_000),
            .discard(tabId: 1, atMs: 15_000)
        ])

        // With remote speech (< 60 s): kept!
        var spoken = CallsV2Policy(autoRecord: true)
        _ = spoken.callStarted(tabId: 1, callId: "c2", atMs: 0)
        _ = spoken.remoteSpeech(tabId: 1, atMs: 5_000)
        let spokenEnd = spoken.callEnded(tabId: 1, callId: "c2", reason: .peersClosed, atMs: 15_000)
        #expect(spokenEnd == [.stop(tabId: 1, reason: .callEnded, atMs: 15_000)])
    }
}
