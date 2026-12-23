// SPDX-License-Identifier: GPL-3.0-or-later
#if DEBUG
import AppKit
import ZirmetoRecording

/// Hosted-only product proof. Chromium owns the real discovery, page lifecycle,
/// native channels and remote PCM; native sides use the guarded RAM fixture.
@MainActor enum BrowserReturnSelfTest {
    private static func report(_ value: [String:Any]) throws {
        try FileHandle.standardOutput.write(contentsOf:JSONSerialization.data(withJSONObject:value,options:[.sortedKeys]) + Data([10]))
    }
    private static func wait(_ message: String, timeout: Double = 35, _ condition: @escaping @MainActor () -> Bool) async throws {
        do {
            try await CaptureSelfTest.wait(timeout:timeout,condition)
        } catch {
            throw NSError(domain:"BrowserReturnSelfTest",code:1,userInfo:[NSLocalizedDescriptionKey:message])
        }
    }
    /// The owner, policy inputs and call row at the failure, so an intermittent CI failure says
    /// which gate held (no paths, URLs or device identities).
    private static func diagnostics(_ collection: CaptureCollection) -> String {
        guard let capture = collection.captures.values.first else { return "no capture\n" }
        let source = capture.owner.snapshot
        let meeting = collection.peers.flatMap(\.meetings).first { $0.key == capture.key }
        let status = collection.peers.flatMap { $0.captures + $0.interrupted }.first { $0.key == capture.key }
        let events = (source.manifest.events ?? []).suffix(12).map { "\($0.type)/\($0.source ?? "-")/\($0.reason ?? "-")@\(Int($0.atMs ?? -1))" }
        let tracks = source.manifest.tracks.map { "\($0.kind):\($0.frames)\($0.ended == true ? ":ended" : "")" }
        return "state: browserAlive=\(source.browserAlive) transportAlive=\(source.transportAlive) usingSystem=\(source.usingSystem) " +
            "restoreReady=\(source.restoreReady) returnPCMAt=\(source.browserReturnPCMAt.map { String(Int($0)) } ?? "nil") others=\(source.others) " +
            "fallbackReason=\(source.fallbackReason ?? "nil") lostUptime=\(source.browserLostUptime.map { String(format:"%.2f",$0) } ?? "nil") " +
            "now=\(String(format:"%.2f",ProcessInfo.processInfo.systemUptime))\n" +
            "row: page=\(meeting?.pageState?.rawValue ?? "nil")@\(meeting?.pageStateAt.map { String(format:"%.2f",$0) } ?? "nil") count=\(meeting.map { String($0.sourceCount) } ?? "nil") " +
            "known=\(meeting.map { String($0.sourceCountKnown) } ?? "nil") heard=\(meeting.map { String($0.heard) } ?? "nil") " +
            "status=\(status?.pageState?.rawValue ?? "nil")@\(status?.pageStateAt.map { String(format:"%.2f",$0) } ?? "nil")\n" +
            "events: \(events.joined(separator:" "))\ntracks: \(tracks.joined(separator:" "))\n" +
            "sources: \(capture.owner.sourceDiagnostics())\n"
    }
    static func run() async {
        guard CaptureFixture.enabled,
              ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true",
              ProcessInfo.processInfo.environment["RUNNER_ENVIRONMENT"] == "github-hosted" else { exit(77) }
        let collection = CaptureCollection.shared
        do {
            // The extension starts before host registration. Give its reconnect
            // loop the same setup budget as BrowserBackgroundSelfTest.
            try await wait("Browser companion did not connect", timeout:85) {
                collection.connected && CompanionSetup.shared.prepared
            }
            try report(["phase":"connected"])
            try await wait("Real browser did not discover the call") { collection.connected && collection.hasCalls }
            try await collection.record()
            try await wait("Real browser capture did not deliver PCM") {
                guard collection.captures.count == 1, let value = collection.captures.values.first, value.peerKnown else { return false }
                let tracks = value.owner.snapshot.manifest.tracks
                return tracks.contains { $0.kind == "remote" && $0.frames > 0 } && tracks.contains { $0.kind == "local" && $0.frames > 0 }
            }
            guard let capture = collection.first else { throw CocoaError(.fileReadUnknown) }
            let id = capture.snapshot.manifest.id, folder = capture.owner.snapshot.directory
            let before = Set(capture.owner.snapshot.manifest.tracks.filter { $0.kind == "remote" }.map(\.id))
            let localBefore = Set(capture.owner.snapshot.manifest.tracks.filter { $0.kind == "local" }.map(\.id))
            try report(["phase":"recording","id":id.uuidString])
            // D66 mac-P0-1: keep track of transport loss across the fallback
            // and restore events. The driver holds the returning call until fallback.
            var transportDied = false
            let navigated = ProcessInfo.processInfo.systemUptime
            try await wait("Navigation did not start computer-sound fallback") {
                transportDied = transportDied || !capture.owner.snapshot.transportAlive
                return capture.owner.snapshot.usingSystem
            }
            let fellBack = ProcessInfo.processInfo.systemUptime
            try report(["phase":"fallback","id":id.uuidString])
            try await wait("Same Chromium transport did not restore after navigation") {
                let source = capture.owner.snapshot
                transportDied = transportDied || !source.transportAlive
                return source.browserAlive && source.transportAlive && !source.usingSystem &&
                    source.manifest.events?.contains { $0.type == "othersSource" && $0.source == "browser" && $0.reason == "restored" } == true &&
                    source.manifest.tracks.contains { $0.kind == "remote" && !before.contains($0.id) && $0.frames > 0 } &&
                    source.manifest.tracks.contains { $0.kind == "local" && !localBefore.contains($0.id) && $0.frames > 0 }
            }
            guard collection.captures[id]?.captureID == capture.captureID,
                  capture.owner.snapshot.directory == folder,
                  CaptureFixture.microphoneStarts == 0, CaptureFixture.systemStarts == 1 else { throw CocoaError(.fileReadCorruptFile) }
            let restored = ProcessInfo.processInfo.systemUptime
            try report(["phase":"restored","id":id.uuidString])
            try await wait("Closed Chromium tab did not stop") { collection.captures.isEmpty }
            let manifest = try await Task.detached { try RecordingLoader.load(directory:folder) }.value
            guard manifest.id == id, manifest.events?.last?.type == "end", manifest.events?.last?.reason == "tabClosed",
                  !manifest.tracks.contains(where:{ $0.kind == "microphone" }),
                  manifest.tracks.filter({ $0.kind == "local" && $0.frames > 0 }).count >= 2,
                  manifest.tracks.filter({ $0.kind == "system" && $0.frames > 0 }).count == 1,
                  manifest.tracks.filter({ $0.kind == "remote" && $0.frames > 0 }).count >= 2 else { throw CocoaError(.fileReadCorruptFile) }
            try report(["phase":"complete","sameFolder":true,"originalTransport":!transportDied,"realPageLifecycle":true,
                        // From the recording report (the test then reloads the page) to the fallback, and on to the restore.
                        "secondsToFallback":((fellBack-navigated)*100).rounded()/100,"secondsToRestore":((restored-fellBack)*100).rounded()/100,
                        "systemFallback":true,"freshBrowserSpan":true,"browserMeRestored":true,"endReason":"tabClosed",
                        "nativeInputsGenerated":true,"audioDevicesOpened":false])
            CompanionSetup.shared.stop(); await collection.shutdown()
            if let root = RecordingFixture.root { try? FileManager.default.removeItem(at:root.deletingLastPathComponent()) }
            exit(0)
        } catch {
            try? FileHandle.standardError.write(contentsOf:Data(("Browser return proof failed: \(error)\n" + diagnostics(collection)).utf8))
            CompanionSetup.shared.stop(); await collection.shutdown(); exit(1)
        }
    }
}
#endif
