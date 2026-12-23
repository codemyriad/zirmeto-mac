// SPDX-License-Identifier: GPL-3.0-or-later
#if DEBUG
import AppKit
import ZirmetoBrowserSetup

/// Hosted installed-app check only: the browser supplies the real management
/// connection. This entry point neither registers a fixture host nor captures.
@MainActor enum BrowserBackgroundSelfTest {
    static var controlRoot: URL {
        guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true",
              ProcessInfo.processInfo.environment["RUNNER_ENVIRONMENT"] == "github-hosted",
              ProcessInfo.processInfo.environment["ZIRMETO_HOSTED_SCREENSHOTS"] == "1",
              let path = ProcessInfo.processInfo.environment["ZIRMETO_CONTROL_PIPE_ROOT"], path.contains("/browser-background-") else { exit(77) }
        return URL(fileURLWithPath:path,isDirectory:true)
    }
    static func run() async {
        do {
            try await CaptureSelfTest.wait(timeout:85) {
                CaptureCollection.shared.connected && CompanionSetup.shared.prepared
            }
            guard CaptureCollection.shared.connected, CompanionSetup.shared.started, CompanionSetup.shared.prepared else { throw BrowserSetupError.unavailable }
            guard let instance = CaptureCollection.shared.peers.first(where:{ $0.reconciled })?.browserInstance else {
                throw BrowserSetupError.unavailable
            }
            let report: [String:Any] = ["connectedWithoutClick":true,"bundledSetupService":true,"capturedAudio":false,
                "uiActions":0,"state":CompanionSetup.shared.stateLine,"localCompanionPrepared":true,"browserPid":instance.pid,
                "browserStartSeconds":instance.startSeconds,"browserStartMicroseconds":instance.startMicroseconds]
            try FileHandle.standardOutput.write(contentsOf:JSONSerialization.data(withJSONObject:report,options:[.sortedKeys]) + Data([10]))
            CompanionSetup.shared.stop(); await CaptureCollection.shared.shutdown(); exit(0)
        } catch {
            try? FileHandle.standardError.write(contentsOf:Data(("Background setup failed: \(CompanionSetup.shared.background.state) / \(error)\n").utf8)); exit(1)
        }
    }
}
#endif
