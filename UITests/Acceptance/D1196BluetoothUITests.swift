// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import XCTest

final class D1196BluetoothUITests: AcceptanceTestCase {
    @MainActor func testFailedTranscriptionShowsNeedsAttention() throws {
        let extra = [
            "--fixture-library-recording",
            "-ZirmetoCaptureID", UUID().uuidString,
            "-ZirmetoTranscriptionFixture", "YES",
            "-ZirmetoFailTranscriptionOnce", "YES",
        ]
        let app = try launchAcceptance("first-run", fixture: "empty", size: "1120x720", dark: false, extra: extra)
        defer { app.terminate() }

        let window = app.windows["zirmeto-library-window"]
        XCTAssertTrue(waitForElement(window.buttons["first-run-record"], timeout: 20), app.debugDescription)
        window.buttons["first-run-record"].click()
        XCTAssertTrue(waitForElement(window.sheets.buttons["record-first-start"], timeout: 10), app.debugDescription)
        window.sheets.buttons["record-first-start"].click()
        XCTAssertTrue(waitForElement(window.buttons["recording-stop"], timeout: 10), app.debugDescription)

        // Wait for a few seconds of fixture speech to be recorded, then stop.
        let recorded = waitFor({
            let timer = window.staticTexts["recording-big-timer"]
            guard timer.exists else { return false }
            let parts = self.visibleText(timer).split(separator: ":").compactMap { Int($0) }
            guard parts.count == 3 else { return false }
            return parts[0] * 3600 + parts[1] * 60 + parts[2] >= 2
        }, timeout: 10)
        XCTAssertTrue(recorded, "Fixture recording should advance timer")
        window.buttons["recording-stop"].click()

        // Observe transcription failure state, attach screenshot, then assert behavior.
        let retry = window.buttons["Try again"]
        let retryAppeared = waitForElement(retry, timeout: 20)

        let settled = retryAppeared && waitFor({
            let needsAttention = window.staticTexts.matching(
                NSPredicate(format: "value CONTAINS[c] %@ OR label CONTAINS[c] %@", "Needs attention", "Needs attention")
            ).firstMatch.exists
            let transcribingGone = !window.descendants(matching: .any)["transcribing-status"].exists
            return needsAttention && retry.exists && transcribingGone
        }, timeout: 2.0)

        _ = attachWindowScreenshot(window, name: "b19-d1196-needs-attention-light")

        XCTAssertTrue(retryAppeared, "[D-1196-item5] Meeting should show Try again after failed transcription")
        XCTAssertTrue(settled, "[D-1196-item5] Within 2 s of failure, row must show Needs attention, meeting must show Try again, and transcribing-status must be gone")
    }
}
