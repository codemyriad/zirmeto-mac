// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

@main struct CheckHost {
    static func main() {
        let hosted = ["GITHUB_ACTIONS":"true", "RUNNER_ENVIRONMENT":"github-hosted"]
        precondition(SpectrogramFixtureHost.admits(hosted, uid:501, consoleUID:501, aqua:false))
        let outsideActions = hosted.filter { $0.key != "GITHUB_ACTIONS" }
        precondition(!SpectrogramFixtureHost.admits(outsideActions, uid:501, consoleUID:501, aqua:true))

        let dedicated = ["GITHUB_ACTIONS":"true", "RUNNER_ENVIRONMENT":"self-hosted"]
        precondition(!SpectrogramFixtureHost.admits(dedicated, uid:503, consoleUID:503, aqua:true))
        let invalidSessions: [(UInt32, UInt32, Bool)] = [
            (501,503,true), (501,501,true), (503,501,true), (503,503,false)
        ]
        for marker in ["ZIRMETO_CI_GUI", "CASSINI_CI_GUI"] {
            var gui = dedicated
            gui[marker] = "1"
            precondition(SpectrogramFixtureHost.admits(gui, uid:503, consoleUID:503, aqua:true))
            for (uid, console, aqua) in invalidSessions {
                precondition(!SpectrogramFixtureHost.admits(gui, uid:uid, consoleUID:console, aqua:aqua))
            }
            for key in ["GITHUB_ACTIONS", "RUNNER_ENVIRONMENT"] {
                let missing = gui.filter { $0.key != key }
                precondition(!SpectrogramFixtureHost.admits(missing, uid:503, consoleUID:503, aqua:true))
            }
            gui[marker] = "true"
            precondition(!SpectrogramFixtureHost.admits(gui, uid:503, consoleUID:503, aqua:true))
        }
        print("PASS hosted and dedicated Aqua admission with both runner markers")
    }
}
