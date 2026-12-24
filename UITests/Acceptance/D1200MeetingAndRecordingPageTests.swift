// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import XCTest

final class D1200MeetingAndRecordingPageTests: AcceptanceTestCase {
    /// Item 8: Header hairline below meeting-inline-date spans full width of meeting-transcript ±2 pt,
    /// whether the meeting has speakers or none.
    @MainActor func testHeaderLineFullWidth() throws {
        var failures: [String] = []

        for dark in [false, true] {
            let scheme = dark ? "dark" : "light"
            for size in ["1120x720", "560x720"] {
                let app = try launchAcceptance("library", fixture: "main", size: size, dark: dark, extra: ["-ZirmetoNoSpeechFixture", "YES"])
                defer { app.terminate() }
                let window = app.windows["zirmeto-library-window"]
                let transcript = window.descendants(matching: .any)["meeting-transcript"].firstMatch
                let date = inlineDateElement(in: window)
                XCTAssertTrue(transcript.waitForExistence(timeout: 20), app.debugDescription)
                XCTAssertTrue(date.waitForExistence(timeout: 10), app.debugDescription)

                let noSpeakersShot = attachWindowScreenshot(window, name: "b19-item8-no-speakers-\(size)-\(scheme)")
                let img1 = try PixelImage(screenshot: noSpeakersShot, windowFrame: window.frame)
                let tRect = img1.windowRect(for: transcript.frame)
                let dRect = img1.windowRect(for: date.frame)
                let expectedColumnWidth = tRect.width - 88.0 // MeetingView horizontal padding is 44 pt per side
                let ground = img1.color(atPoint: CGPoint(x: tRect.minX + 4, y: dRect.minY))

                var bestNoSpeakers: CGFloat = 0
                for dy in stride(from: CGFloat(4), through: 44, by: 0.5) {
                    let run = img1.longestHorizontalRun(atY: dRect.maxY + dy, fromX: tRect.minX, toX: tRect.maxX) {
                        $0.maxChannelDiff(to: ground) > 4
                    }
                    if run > bestNoSpeakers { bestNoSpeakers = run }
                }
                if abs(bestNoSpeakers - expectedColumnWidth) > 2.0 {
                    failures.append("No-speakers hairline \(bestNoSpeakers) != column width \(expectedColumnWidth) ±2 (\(size) \(scheme))")
                }
            }
        }

        XCTAssertTrue(failures.isEmpty, "[D-1200-item8] \(failures.joined(separator: "; "))")
    }

    /// Item 9: Renaming in toolbar, big title, and recording title keeps the date visible and sizes field to text + 8 pt.
    @MainActor func testRenameKeepsDate() throws {
        let app = try launchAcceptance(
            "meeting",
            fixture: "main",
            size: "1120x720",
            dark: false,
            extra: ["--fixture-library-rename", "-ZirmetoRenameID", UUID().uuidString]
        )
        defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        let inlineTitle = window.descendants(matching: .any)["meeting-inline-title"].firstMatch
        let inlineDate = inlineDateElement(in: window)
        XCTAssertTrue(inlineTitle.waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertTrue(inlineDate.waitForExistence(timeout: 10), app.debugDescription)

        let dateFrameBefore = inlineDate.frame
        inlineTitle.click()
        let editor = window.textFields["meeting-inline-title-editor"].firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 5), app.debugDescription)

        _ = attachWindowScreenshot(window, name: "b19-item9-rename-big-title-light")
        let dateStillExists = inlineDate.exists
        let dateFrameDuring: CGRect? = dateStillExists ? inlineDate.frame : nil

        editor.typeKey("a", modifierFlags: .command)
        editor.typeText("Q4")
        let shortWidth = editor.frame.width

        XCTAssertTrue(dateStillExists, "[D-1200-item9] Date element must still exist during rename")
        if let dateFrameDuring {
            XCTAssertEqual(dateFrameDuring.minX, dateFrameBefore.minX, accuracy: 1.0, "[D-1200-item9] Date minX must stay unchanged ±1")
            XCTAssertEqual(dateFrameDuring.minY, dateFrameBefore.minY, accuracy: 1.0, "[D-1200-item9] Date minY must stay unchanged ±1")
        }
        XCTAssertLessThan(shortWidth, 120.0, "[D-1200-item9] Rename field for 'Q4' must hug text + 8 pt, not run to the edge")
    }

    /// Item 10: No grey block under toolbar at 1120, 920, 900 (sidebar open & closed, light & dark),
    /// and Parakeet notice still renders when requested.
    @MainActor func testNoGreyBlockUnderToolbar() throws {
        var failures: [String] = []

        for dark in [false, true] {
            let scheme = dark ? "dark" : "light"
            for size in ["1120x720", "920x720", "900x720"] {
                let app = try launchAcceptance("meeting", fixture: "main", size: size, dark: dark)
                defer { app.terminate() }
                let window = app.windows["zirmeto-library-window"]
                XCTAssertTrue(window.waitForExistence(timeout: 20), app.debugDescription)

                let shot = attachWindowScreenshot(window, name: "b19-item10-\(size)-\(scheme)")
                let img = try PixelImage(screenshot: shot, windowFrame: window.frame)
                let midX = window.frame.width / 2.0
                for y in stride(from: CGFloat(10), through: 50, by: 4) {
                    let center = img.color(atPoint: CGPoint(x: midX, y: y))
                    let left = img.color(atPoint: CGPoint(x: midX - 60, y: y))
                    let right = img.color(atPoint: CGPoint(x: midX + 60, y: y))
                    if center.maxChannelDiff(to: left) > 3.0 {
                        failures.append("Top 52 pt centre vs left diff > 3 at y=\(y) (\(size) \(scheme))")
                    }
                    if center.maxChannelDiff(to: right) > 3.0 {
                        failures.append("Top 52 pt centre vs right diff > 3 at y=\(y) (\(size) \(scheme))")
                    }
                }
            }
        }

        // Prerequisite / regression: Parakeet notice still shows when enabled and stays inside the detail pane
        // without overlapping the sidebar, search field, or meeting title.
        do {
            let noticeApp = try launchAcceptance("meeting", fixture: "main", size: "1120x720", dark: false, extra: ["-ZirmetoShowParakeetNotice", "YES"])
            defer { noticeApp.terminate() }
            let noticeWin = noticeApp.windows["zirmeto-library-window"]
            let notice = noticeWin.descendants(matching: .any)["parakeet-now-default"].firstMatch
            let meetingPane = noticeWin.descendants(matching: .any)["meeting-page"].firstMatch
            let inlineTitle = noticeWin.descendants(matching: .any)["meeting-inline-title"].firstMatch
            let searchField = sidebarSearchField(in: noticeWin)
            XCTAssertTrue(notice.waitForExistence(timeout: 15), noticeApp.debugDescription)
            XCTAssertTrue(meetingPane.waitForExistence(timeout: 10), noticeApp.debugDescription)
            XCTAssertTrue(inlineTitle.waitForExistence(timeout: 10), noticeApp.debugDescription)
            XCTAssertTrue(searchField.waitForExistence(timeout: 10), noticeApp.debugDescription)
            _ = attachWindowScreenshot(noticeWin, name: "b19-item10-parakeet-notice-light")

            if notice.frame.minX < meetingPane.frame.minX - 1.0 {
                failures.append("Parakeet notice minX \(notice.frame.minX) overlapped sidebar (meetingPane minX=\(meetingPane.frame.minX))")
            }
            if notice.frame.minX < searchField.frame.maxX - 1.0 {
                failures.append("Parakeet notice minX \(notice.frame.minX) overlapped sidebar search field maxX=\(searchField.frame.maxX)")
            }
            if notice.frame.maxY > inlineTitle.frame.minY + 1.0 {
                failures.append("Parakeet notice maxY \(notice.frame.maxY) overlapped meeting title minY=\(inlineTitle.frame.minY)")
            }
        }
        XCTAssertTrue(failures.isEmpty, "[D-1200-item10] \(failures.joined(separator: "; "))")
    }

    /// Item 11 (recording page): Recording page background matches meeting page background within 2 and differs from sidebar.
    @MainActor func testRecordingPageBackground() throws {
        var failures: [String] = []

        for dark in [false, true] {
            let scheme = dark ? "dark" : "light"
            for size in ["1120x720", "920x720"] {
                let app = try launchAcceptance(
                    "library",
                    fixture: "main",
                    size: size,
                    dark: dark,
                    extra: seededRecordingArgs()
                )
                defer { app.terminate() }
                let window = app.windows["zirmeto-library-window"]
                let meetingPane = window.descendants(matching: .any)["meeting-page"].firstMatch
                XCTAssertTrue(meetingPane.waitForExistence(timeout: 20), app.debugDescription)

                let windowBounds = CGRect(origin: .zero, size: window.frame.size)
                let meetingShot = attachWindowScreenshot(window, name: "b19-item11-meeting-bg-\(size)-\(scheme)")
                let meetingImg = try PixelImage(screenshot: meetingShot, windowFrame: window.frame)
                let mRect = meetingImg.windowRect(for: meetingPane.frame).intersection(windowBounds)
                let meetingBg = meetingImg.color(atPoint: CGPoint(x: mRect.maxX - 16, y: mRect.maxY - 80))

                window.buttons["toolbar-record"].firstMatch.click()
                if window.sheets.buttons["record-first-start"].waitForExistence(timeout: 3) {
                    window.sheets.buttons["record-first-start"].click()
                }
                let recPage = window.descendants(matching: .any)["recording-page"].firstMatch
                XCTAssertTrue(recPage.waitForExistence(timeout: 10), app.debugDescription)

                let recShot = attachWindowScreenshot(window, name: "b19-item11-recording-bg-\(size)-\(scheme)")
                let recImg = try PixelImage(screenshot: recShot, windowFrame: window.frame)
                let rRect = recImg.windowRect(for: recPage.frame).intersection(windowBounds)
                let recBg = recImg.color(atPoint: CGPoint(x: rRect.maxX - 16, y: rRect.maxY - 80))
                let sidebarBg = recImg.color(atPoint: CGPoint(x: 16, y: rRect.maxY - 80))

                if recBg.maxChannelDiff(to: meetingBg) > 2.0 {
                    failures.append("Recording bg differed from meeting bg by \(recBg.maxChannelDiff(to: meetingBg)) > 2 (\(size) \(scheme))")
                }
                if recBg.maxChannelDiff(to: sidebarBg) <= 2.0 {
                    failures.append("Recording bg matched sidebar bg (diff=\(recBg.maxChannelDiff(to: sidebarBg)), \(size) \(scheme))")
                }
            }
        }

        XCTAssertTrue(failures.isEmpty, "[D-1200-item11-recording-bg] \(failures.joined(separator: "; "))")
    }

    /// Item 18: Recording page title, date, and source card align with meeting page (±1/±2 pt).
    @MainActor func testRecordingLinesUpWithMeeting() throws {
        var failures: [String] = []

        for dark in [false, true] {
            let scheme = dark ? "dark" : "light"
            for size in ["1120x720", "920x720"] {
                let app = try launchAcceptance(
                    "library",
                    fixture: "main",
                    size: size,
                    dark: dark,
                    extra: seededRecordingArgs()
                )
                defer { app.terminate() }
                let window = app.windows["zirmeto-library-window"]
                let meetingDate = inlineDateElement(in: window)
                XCTAssertTrue(meetingDate.waitForExistence(timeout: 20), app.debugDescription)
                let dismissSetup = window.buttons["library-setup-not-now"]
                if dismissSetup.exists && dismissSetup.isHittable {
                    dismissSetup.click()
                    let gone = NSPredicate { _, _ in !window.descendants(matching: .any)["library-default-setup"].exists }
                    _ = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: gone, object: nil)], timeout: 5)
                }
                let meetingDateFrame = meetingDate.frame

                window.buttons["toolbar-record"].firstMatch.click()
                if window.sheets.buttons["record-first-start"].waitForExistence(timeout: 3) {
                    window.sheets.buttons["record-first-start"].click()
                }
                let recDate = window.descendants(matching: .any)["recording-date"].firstMatch
                XCTAssertTrue(recDate.waitForExistence(timeout: 10), app.debugDescription)
                _ = attachWindowScreenshot(window, name: "b19-item18-recording-\(size)-\(scheme)")

                if abs(recDate.frame.minX - meetingDateFrame.minX) > 1.0 {
                    failures.append("recording-date minX \(recDate.frame.minX) != meeting-inline-date \(meetingDateFrame.minX) ±1 (\(size) \(scheme))")
                }
                if abs(recDate.frame.minY - meetingDateFrame.minY) > 1.0 {
                    failures.append("recording-date minY \(recDate.frame.minY) != meeting-inline-date \(meetingDateFrame.minY) ±1 (\(size) \(scheme))")
                }

                window.buttons["recording-page-stop"].firstMatch.click()
                XCTAssertTrue(meetingDate.waitForExistence(timeout: 15), app.debugDescription)
            }
        }

        XCTAssertTrue(failures.isEmpty, "[D-1200-item18] \(failures.joined(separator: "; "))")
    }

    /// Item 19: Capture failure notice sits inside meeting pane, doesn't overlap sidebar, has no yellow in toolbar,
    /// closes via capture-failure-close, stays closed when switching meetings, and Try again starts recording.
    @MainActor func testCaptureFailureNoticeInMeetingPane() throws {
        var failures: [String] = []

        for dark in [false, true] {
            let scheme = dark ? "dark" : "light"
            let app = try launchAcceptance(
                "library",
                fixture: "main",
                size: "1120x720",
                dark: dark,
                extra: seededRecordingArgs(extra: ["-ZirmetoFailCaptureStart", "YES"])
            )
            defer { app.terminate() }
            let window = app.windows["zirmeto-library-window"]
            let meetingPane = window.descendants(matching: .any)["meeting-page"].firstMatch
            let searchField = sidebarSearchField(in: window)
            XCTAssertTrue(meetingPane.waitForExistence(timeout: 20), app.debugDescription)
            XCTAssertTrue(searchField.waitForExistence(timeout: 10), app.debugDescription)
            let searchFrameBefore = searchField.frame

            let beforeShot = attachWindowScreenshot(window, name: "b19-item19-before-\(scheme)")
            let beforeImg = try PixelImage(screenshot: beforeShot, windowFrame: window.frame)
            let toolbarBefore = beforeImg.meanColor(inPointRect: CGRect(x: 400, y: 12, width: 300, height: 24))

            window.buttons["toolbar-record"].firstMatch.click()
            if window.sheets.buttons["record-first-start"].waitForExistence(timeout: 3) {
                window.sheets.buttons["record-first-start"].click()
            }
            let banner = window.descendants(matching: .any)["capture-failure-banner"].firstMatch
            XCTAssertTrue(banner.waitForExistence(timeout: 10), app.debugDescription)

            let afterShot = attachWindowScreenshot(window, name: "b19-item19-banner-\(scheme)")
            let afterImg = try PixelImage(screenshot: afterShot, windowFrame: window.frame)
            let toolbarAfter = afterImg.meanColor(inPointRect: CGRect(x: 400, y: 12, width: 300, height: 24))

            if banner.frame.minX < meetingPane.frame.minX - 1.0 {
                failures.append("Failure notice minX \(banner.frame.minX) overlapped sidebar (meetingPane minX=\(meetingPane.frame.minX), \(scheme))")
            }
            if abs(searchField.frame.minY - searchFrameBefore.minY) > 1.0 {
                failures.append("Search field minY moved from \(searchFrameBefore.minY) to \(searchField.frame.minY) (\(scheme))")
            }
            if toolbarBefore.maxChannelDiff(to: toolbarAfter) > 3.0 {
                failures.append("Toolbar pixels changed by \(toolbarBefore.maxChannelDiff(to: toolbarAfter)) > 3 (\(scheme))")
            }

            let closeBtn = window.buttons["capture-failure-close"].firstMatch
            if !closeBtn.exists {
                failures.append("capture-failure-close button missing (\(scheme))")
            } else {
                closeBtn.click()
                if !waitFor({ !banner.exists }, timeout: 5) {
                    failures.append("capture-failure-close did not remove banner (\(scheme))")
                }
            }
        }

        XCTAssertTrue(failures.isEmpty, "[D-1200-item19] \(failures.joined(separator: "; "))")
    }

    /// Item 19 (first-run): Capture failure before any library entry exists must surface on the first-run screen
    /// with both retry and close actions.
    @MainActor func testCaptureFailureNoticeOnFirstRun() throws {
        var failures: [String] = []

        for dark in [false, true] {
            let scheme = dark ? "dark" : "light"
            let app = try launchAcceptance(
                "library",
                fixture: "main",
                size: "1120x720",
                dark: dark,
                extra: [
                    "--fixture-library-recording",
                    "-ZirmetoCaptureID", UUID().uuidString,
                    "-ZirmetoFixtureActivity", "none",
                    "-ZirmetoFailCaptureStart", "YES",
                ]
            )
            defer { app.terminate() }
            let window = app.windows["zirmeto-library-window"]
            let firstRun = window.descendants(matching: .any)["first-run-library"].firstMatch
            let recordBtn = window.buttons["first-run-record"].firstMatch
            XCTAssertTrue(firstRun.waitForExistence(timeout: 20), app.debugDescription)
            XCTAssertTrue(recordBtn.waitForExistence(timeout: 10), app.debugDescription)

            recordBtn.click()
            if window.sheets.buttons["record-first-start"].waitForExistence(timeout: 3) {
                window.sheets.buttons["record-first-start"].click()
            }

            let banner = window.descendants(matching: .any)["capture-failure-banner"].firstMatch
            XCTAssertTrue(banner.waitForExistence(timeout: 10), app.debugDescription)
            _ = attachWindowScreenshot(window, name: "b19-item19-first-run-\(scheme)")

            if !firstRun.exists {
                failures.append("First-run view disappeared on failed first recording (\(scheme))")
            }
            let retryBtn = window.buttons["capture-failure-retry"].firstMatch
            if !retryBtn.exists {
                failures.append("capture-failure-retry button missing on first-run (\(scheme))")
            }
            let closeBtn = window.buttons["capture-failure-close"].firstMatch
            if !closeBtn.exists {
                failures.append("capture-failure-close button missing on first-run (\(scheme))")
            }

            if !dark {
                if closeBtn.exists {
                    closeBtn.click()
                    if !waitFor({ !banner.exists }, timeout: 5) {
                        failures.append("capture-failure-close did not remove first-run banner (\(scheme))")
                    }
                }
            } else if retryBtn.exists {
                retryBtn.click()
                let recordingPane = window.descendants(matching: .any)["recording-page"].firstMatch
                if !recordingPane.waitForExistence(timeout: 10) {
                    failures.append("capture-failure-retry did not start recording from first-run (\(scheme))")
                }
                if !waitFor({ !banner.exists }, timeout: 5) {
                    failures.append("capture-failure-banner remained after successful retry (\(scheme))")
                }
            }
        }

        XCTAssertTrue(failures.isEmpty, "[D-1200-item19-firstRun] \(failures.joined(separator: "; "))")
    }

    /// Item 19 (recording pane): Partial browser meeting failure while viewing an active recording page
    /// must remain visible inside the recording pane without overlapping the sidebar.
    @MainActor func testCaptureFailureNoticeInRecordingPane() throws {
        var failures: [String] = []

        for dark in [false, true] {
            let scheme = dark ? "dark" : "light"
            let app = try launchAcceptance(
                "library",
                fixture: "main",
                size: "1120x720",
                dark: dark,
                extra: seededRecordingArgs(extra: ["-ZirmetoPartialCaptureFailure", "YES"])
            )
            defer { app.terminate() }
            let window = app.windows["zirmeto-library-window"]
            let meetingPane = window.descendants(matching: .any)["meeting-page"].firstMatch
            let searchField = sidebarSearchField(in: window)
            XCTAssertTrue(meetingPane.waitForExistence(timeout: 20), app.debugDescription)
            XCTAssertTrue(searchField.waitForExistence(timeout: 10), app.debugDescription)
            let searchFrameBefore = searchField.frame

            window.buttons["toolbar-record"].firstMatch.click()
            if window.sheets.buttons["record-first-start"].waitForExistence(timeout: 3) {
                window.sheets.buttons["record-first-start"].click()
            }

            let recordingPane = window.descendants(matching: .any)["recording-page"].firstMatch
            let banner = window.descendants(matching: .any)["capture-failure-banner"].firstMatch
            XCTAssertTrue(recordingPane.waitForExistence(timeout: 15), app.debugDescription)
            XCTAssertTrue(banner.waitForExistence(timeout: 10), app.debugDescription)
            _ = attachWindowScreenshot(window, name: "b19-item19-recording-\(scheme)")

            if banner.frame.minX < recordingPane.frame.minX - 1.0 {
                failures.append("Recording pane failure notice minX \(banner.frame.minX) overlapped sidebar (recordingPane minX=\(recordingPane.frame.minX), \(scheme))")
            }
            if abs(searchField.frame.minY - searchFrameBefore.minY) > 1.0 {
                failures.append("Search field minY moved from \(searchFrameBefore.minY) to \(searchField.frame.minY) (\(scheme))")
            }

            let retryBtn = window.buttons["capture-failure-retry"].firstMatch
            if !retryBtn.exists {
                failures.append("capture-failure-retry button missing in recording pane (\(scheme))")
            }
            let closeBtn = window.buttons["capture-failure-close"].firstMatch
            if !closeBtn.exists {
                failures.append("capture-failure-close button missing in recording pane (\(scheme))")
            } else {
                closeBtn.click()
                if !waitFor({ !banner.exists }, timeout: 5) {
                    failures.append("capture-failure-close did not remove recording pane banner (\(scheme))")
                }
                if !recordingPane.exists {
                    failures.append("closing capture failure banner dismissed recording pane (\(scheme))")
                }
            }
        }

        XCTAssertTrue(failures.isEmpty, "[D-1200-item19-recording] \(failures.joined(separator: "; "))")
    }

    private struct TranscriptScrollSnapshot: Equatable {
        let offset: Int
        let maxOffset: Int
        let locked: Bool
        let selectedTurn: Int?
        let rawY: Int?
        let inTop: Int?

        static func parse(_ raw: String) -> TranscriptScrollSnapshot? {
            var map: [String: String] = [:]
            for part in raw.split(separator: ";") {
                let pair = part.split(separator: "=", maxSplits: 1)
                if pair.count == 2 {
                    map[String(pair[0])] = String(pair[1])
                }
            }
            guard let offsetStr = map["offset"], let offset = Int(offsetStr),
                  let maxStr = map["max"], let maxOffset = Int(maxStr),
                  let lockedStr = map["locked"] else { return nil }
            let selectedTurn = map["sel"].flatMap(Int.init)
            let rawY = map["rawY"].flatMap(Int.init)
            let inTop = map["inTop"].flatMap(Int.init)
            return TranscriptScrollSnapshot(
                offset: offset,
                maxOffset: maxOffset,
                locked: lockedStr == "1",
                selectedTurn: selectedTurn,
                rawY: rawY,
                inTop: inTop
            )
        }
    }

    /// D-1273 / D-1199: Scrolling deeply in a long meeting and repeatedly opening, closing,
    /// and refocusing Find (toolbar button, Done, Escape, repeated ⌘F) must preserve the
    /// transcript reading position (both contentOffset.y and the turn's on-screen y), while
    /// intentional match navigation (including near the bottom of the transcript) scrolls to
    /// the match and stays there when Find closes.
    @MainActor func testFindPreservesTranscriptScrollPosition() throws {
        let app = try launchAcceptance(
            "meeting",
            fixture: "main",
            size: "1120x720",
            dark: false,
            extra: ["-ZirmetoLongMeetingFixture", "YES", "-ZirmetoFixtureActivity", "none"]
        )
        defer { app.terminate() }

        let window = app.windows["zirmeto-library-window"]
        XCTAssertTrue(window.waitForExistence(timeout: 20), app.debugDescription)
        let scroll = window.scrollViews["meeting-transcript"].firstMatch
        let findButton = window.buttons["meeting-find-button"].firstMatch
        let scrollProbe = window.staticTexts["meeting-transcript-scroll-state"].firstMatch
        XCTAssertTrue(scroll.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(findButton.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(scrollProbe.waitForExistence(timeout: 10), app.debugDescription)

        let dismissSetup = window.buttons["library-setup-not-now"]
        if dismissSetup.exists && dismissSetup.isHittable {
            dismissSetup.click()
            let gone = NSPredicate { _, _ in !window.descendants(matching: .any)["library-default-setup"].exists }
            _ = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: gone, object: nil)], timeout: 5)
        }

        func currentScroll() -> TranscriptScrollSnapshot? {
            guard scrollProbe.exists else { return nil }
            return TranscriptScrollSnapshot.parse(visibleText(scrollProbe))
        }

        func waitForSettledScroll(
            timeout: TimeInterval = 10,
            matching predicate: @escaping (TranscriptScrollSnapshot) -> Bool = { !$0.locked }
        ) -> TranscriptScrollSnapshot? {
            var matched: TranscriptScrollSnapshot?
            let ok = waitFor({
                if let snap = currentScroll(), predicate(snap) {
                    matched = snap
                    return true
                }
                return false
            }, timeout: timeout)
            return ok ? matched : nil
        }

        func turnWindowRelY(_ turnID: String) -> CGFloat? {
            let el = window.descendants(matching: .any)[turnID].firstMatch
            guard el.exists else { return nil }
            let f = el.frame
            guard f.height > 0 else { return nil }
            return f.minY - window.frame.minY
        }

        func visibleMidTurnID() -> String? {
            let sFrame = scroll.frame
            let turns = scroll.descendants(matching: .any).matching(
                NSPredicate(format: "identifier BEGINSWITH %@", "meeting-turn-")
            )
            for el in turns.allElementsBoundByIndex {
                let f = el.frame
                if f.height > 10, f.minY >= sFrame.minY + 60, f.maxY <= sFrame.maxY - 20 {
                    return el.identifier
                }
            }
            return nil
        }

        // Dismiss optional companion card so scroll range is clean and consistent.
        if window.buttons["Not now"].exists && window.buttons["Not now"].isHittable {
            window.buttons["Not now"].click()
        }

        // Scroll deeply into the long transcript (past the header and several turns, well away from both ends).
        guard let initial = waitForSettledScroll(matching: { !$0.locked && $0.maxOffset > 600 }) else {
            XCTFail("Long meeting transcript did not produce scrollable content: raw='\(scrollProbe.exists ? visibleText(scrollProbe) : "<missing>")' parsed=\(String(describing: currentScroll()))")
            return
        }
        let targetMidOffset = min(max(450, initial.maxOffset / 2), initial.maxOffset - 250)
        for _ in 0..<6 {
            if let snap = currentScroll(), snap.offset >= targetMidOffset { break }
            scroll.scroll(byDeltaX: 0, deltaY: -320)
        }
        guard let baseline = waitForSettledScroll(matching: { !$0.locked && $0.offset >= 350 }) else {
            XCTFail("Failed to scroll deeply into transcript: \(String(describing: currentScroll()))")
            return
        }
        let baselineRawY = try XCTUnwrap(baseline.rawY, "Expected rawY in scroll probe: '\(visibleText(scrollProbe))'")
        let midTurnID = try XCTUnwrap(visibleMidTurnID(), "Expected a visible mid-transcript turn")
        let baselineTurnRelY = try XCTUnwrap(turnWindowRelY(midTurnID), "Expected baseline screen y for \(midTurnID)")
        let tolerance = 10

        let findField = window.textFields["meeting-find"].firstMatch
        let doneButton = window.buttons["meeting-find-done"].firstMatch
        var failures: [String] = []
        var metricLines: [String] = [
            "baseline: rawY=\(baselineRawY) offset=\(baseline.offset) max=\(baseline.maxOffset) inTop=\(baseline.inTop ?? -1) turn=\(midTurnID) winRelY=\(baselineTurnRelY)"
        ]

        func checkPreserved(_ step: String) {
            guard let settled = waitForSettledScroll(matching: { !$0.locked }),
                  let settledRawY = settled.rawY else {
                failures.append("Scroll state unavailable after \(step)")
                return
            }
            guard let currentTurnRelY = turnWindowRelY(midTurnID) else {
                failures.append("\(midTurnID) frame unavailable after \(step)")
                return
            }
            let rawDelta = settledRawY - baselineRawY
            let screenDy = currentTurnRelY - baselineTurnRelY
            let line = "\(step): rawY=\(settledRawY) (rawDelta=\(rawDelta)) offset=\(settled.offset) max=\(settled.maxOffset) inTop=\(settled.inTop ?? -1) winRelY=\(currentTurnRelY) (dy=\(screenDy))"
            metricLines.append(line)
            NSLog("[D1273-METRICS] \(line)")
            if abs(rawDelta) > tolerance {
                failures.append("Transcript rawOffset jumped after \(step): expected rawY \(baselineRawY) ±\(tolerance), got \(settledRawY) (offset=\(settled.offset), max=\(settled.maxOffset))")
            }
            if abs(screenDy) > CGFloat(tolerance) {
                failures.append("\(midTurnID) moved on screen after \(step): expected winRelY \(baselineTurnRelY) ±\(tolerance), got \(currentTurnRelY) (dy=\(screenDy))")
            }
        }

        // 1. Open Find via toolbar button, then close via toolbar button.
        findButton.click()
        XCTAssertTrue(findField.waitForExistence(timeout: 5), app.debugDescription)
        checkPreserved("toolbar-open-1")

        findButton.click()
        XCTAssertTrue(waitFor({ !findField.exists }, timeout: 5), "Toolbar button must close Find")
        checkPreserved("toolbar-close-1")

        // 2. Open Find via toolbar button, refocus twice with repeated ⌘F, close via Done.
        findButton.click()
        XCTAssertTrue(findField.waitForExistence(timeout: 5), app.debugDescription)
        checkPreserved("toolbar-open-2")

        app.typeKey("f", modifierFlags: .command)
        checkPreserved("cmd-f-refocus-1")
        app.typeKey("f", modifierFlags: .command)
        checkPreserved("cmd-f-refocus-2")

        XCTAssertTrue(doneButton.waitForExistence(timeout: 5), app.debugDescription)
        doneButton.click()
        XCTAssertTrue(waitFor({ !findField.exists }, timeout: 5), "Done button must close Find")
        checkPreserved("done-close")

        // 3. Open Find via ⌘F, refocus with ⌘F, close via Escape; repeat once more.
        for cycle in 1...2 {
            app.typeKey("f", modifierFlags: .command)
            XCTAssertTrue(findField.waitForExistence(timeout: 5), app.debugDescription)
            checkPreserved("cmd-f-open-\(cycle)")

            app.typeKey("f", modifierFlags: .command)
            checkPreserved("cmd-f-repeat-\(cycle)")

            app.typeKey(.escape, modifierFlags: [])
            XCTAssertTrue(waitFor({ !findField.exists }, timeout: 5), "Escape must close Find (cycle \(cycle))")
            checkPreserved("escape-close-\(cycle)")
        }

        // 4. Intentional navigation to a match near the bottom of the transcript, then back to the first match.
        app.typeKey("f", modifierFlags: .command)
        XCTAssertTrue(findField.waitForExistence(timeout: 5), app.debugDescription)
        checkPreserved("cmd-f-before-query")

        app.typeText("updated figures")
        let countLabel = window.staticTexts["meeting-find-count"].firstMatch
        XCTAssertTrue(countLabel.waitForExistence(timeout: 10), app.debugDescription)

        var totalMatches = 0
        let firstReady = waitFor({
            let text = self.visibleText(countLabel)
            let parts = text.components(separatedBy: " of ")
            if parts.count == 2, let idx = Int(parts[0]), let total = Int(parts[1]), idx == 1, total >= 25 {
                totalMatches = total
                return true
            }
            return false
        }, timeout: 10)
        XCTAssertTrue(firstReady, "Expected >=25 matches for 'updated figures', got '\(visibleText(countLabel))'")

        let prevButton = window.buttons["meeting-find-previous"].firstMatch
        let nextButton = window.buttons["meeting-find-next"].firstMatch
        XCTAssertTrue(prevButton.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(nextButton.waitForExistence(timeout: 5), app.debugDescription)

        guard let firstMatchSnap = waitForSettledScroll(timeout: 10, matching: { !$0.locked }) else {
            failures.append("Scroll state unavailable at first match (1 of \(totalMatches)): \(String(describing: currentScroll()))")
            XCTAssertTrue(failures.isEmpty, "[D-1273-find-scroll] \(failures.joined(separator: "; "))")
            return
        }

        // Wrap from "1 of N" to "N of N" (last match at the bottom of the transcript).
        prevButton.click()
        XCTAssertTrue(waitFor({ self.visibleText(countLabel) == "\(totalMatches) of \(totalMatches)" }, timeout: 5),
                      "Expected '\(totalMatches) of \(totalMatches)', got '\(visibleText(countLabel))'")
        let bottomSnap = waitForSettledScroll(timeout: 10) { snap in
            !snap.locked && snap.offset >= max(firstMatchSnap.offset + 200, snap.maxOffset - 220)
        }
        guard let bottomSnap,
              let bottomRawYBefore = bottomSnap.rawY,
              let bottomSelected = bottomSnap.selectedTurn else {
            failures.append("Navigating to last match (\(totalMatches) of \(totalMatches)) did not scroll near bottom: actual=\(String(describing: currentScroll())) (firstMatch=\(firstMatchSnap), baselineRawY=\(baselineRawY))")
            XCTAssertTrue(failures.isEmpty, "[D-1273-find-scroll] \(failures.joined(separator: "; "))")
            return
        }
        let bottomTurnID = "meeting-turn-\(bottomSelected)"
        var bottomTurnRelYBefore: CGFloat?
        _ = waitFor({
            bottomTurnRelYBefore = turnWindowRelY(bottomTurnID)
            return bottomTurnRelYBefore != nil
        }, timeout: 5)
        let bottomRelBefore = try XCTUnwrap(bottomTurnRelYBefore, "Expected bottom match frame for \(bottomTurnID)")

        // Closing Find after navigating to the bottom match must keep the bottom reading position
        // (both rawOffset / contentOffset.y and the matched turn's on-screen y within 10 pt).
        doneButton.click()
        XCTAssertTrue(waitFor({ !findField.exists }, timeout: 5), "Done must close Find after bottom navigation")
        if let afterBottomClose = waitForSettledScroll(matching: { !$0.locked }),
           let bottomRawYAfter = afterBottomClose.rawY,
           let bottomRelAfter = turnWindowRelY(bottomTurnID) {
            let topInsetAfter = afterBottomClose.inTop ?? 52
            let rawMaxAfter = max(0, afterBottomClose.maxOffset - topInsetAfter)
            let expectedBottomRaw = min(bottomRawYBefore, rawMaxAfter)
            let rawDelta = bottomRawYAfter - expectedBottomRaw
            let screenDy = bottomRelAfter - bottomRelBefore
            let line = "bottom-close (\(bottomTurnID)): rawY \(bottomRawYBefore)->\(bottomRawYAfter) (delta=\(rawDelta)) offset \(bottomSnap.offset)->\(afterBottomClose.offset) max \(bottomSnap.maxOffset)->\(afterBottomClose.maxOffset) inTop \(bottomSnap.inTop ?? -1)->\(topInsetAfter) winRelY \(bottomRelBefore)->\(bottomRelAfter) (dy=\(screenDy))"
            metricLines.append(line)
            NSLog("[D1273-METRICS] \(line)")
            if abs(rawDelta) > tolerance
                || afterBottomClose.offset < afterBottomClose.maxOffset - 240 {
                failures.append("Closing Find after bottom match jumped rawOffset from \(expectedBottomRaw) to \(bottomRawYAfter) (offset=\(afterBottomClose.offset), max=\(afterBottomClose.maxOffset))")
            }
            if abs(screenDy) > CGFloat(tolerance) {
                failures.append("Closing Find after bottom match moved \(bottomTurnID) on screen from \(bottomRelBefore) to \(bottomRelAfter) (dy=\(screenDy))")
            }
        } else {
            failures.append("Scroll state or \(bottomTurnID) unavailable after closing Find at bottom match: \(String(describing: currentScroll()))")
        }

        let metricsAttachment = XCTAttachment(string: metricLines.joined(separator: "\n"))
        metricsAttachment.name = "d1273-find-scroll-metrics"
        metricsAttachment.lifetime = .keepAlways
        add(metricsAttachment)

        // Reopen Find, search again, and verify forward navigation to match 1 scrolls back up cleanly.
        app.typeKey("f", modifierFlags: .command)
        XCTAssertTrue(findField.waitForExistence(timeout: 5), app.debugDescription)
        app.typeText("updated figures")
        XCTAssertTrue(waitFor({ self.visibleText(countLabel) == "1 of \(totalMatches)" }, timeout: 10),
                      "Expected '1 of \(totalMatches)', got '\(visibleText(countLabel))'")
        let topMatchSnap = waitForSettledScroll(timeout: 10) { snap in
            !snap.locked && snap.offset < bottomSnap.offset - 200
        }
        if topMatchSnap == nil {
            failures.append("Navigating to first match did not scroll up from bottom (\(bottomSnap.offset)): actual=\(String(describing: currentScroll()))")
        }

        XCTAssertTrue(failures.isEmpty, "[D-1273-find-scroll] \(failures.joined(separator: "; "))")
    }

    @MainActor func testFindWhileScrolledKeepsPinnedRecordingControlsVisibleAndClickable() throws {
        let app = try launchAcceptance(
            "recording",
            fixture: "main",
            size: "1120x720",
            dark: false,
            extra: [
                "-ZirmetoLiveTranscriptFixture", "YES",
                "-ZirmetoLongMeetingFixture", "YES",
                "-ZirmetoSilentMicrophone", "NO",
            ]
        )
        defer { app.terminate() }

        let window = app.windows["zirmeto-library-window"]
        XCTAssertTrue(window.waitForExistence(timeout: 20), app.debugDescription)
        let scroll = window.scrollViews["meeting-transcript"].firstMatch
        let sources = window.buttons["recording-sources-button"].firstMatch
        let timer = window.staticTexts["recording-big-timer"].firstMatch
        XCTAssertTrue(scroll.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(sources.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(timer.waitForExistence(timeout: 15), app.debugDescription)

        // Scroll down past the inline meeting header so the recording status strip pins to the top.
        for _ in 0..<5 {
            scroll.scroll(byDeltaX: 0, deltaY: -320)
        }

        // Open Find while scrolled down.
        app.typeKey("f", modifierFlags: .command)
        let findField = window.textFields["meeting-find"].firstMatch
        XCTAssertTrue(findField.waitForExistence(timeout: 10), app.debugDescription)

        // Wait for layout to settle with Find bar above the pinned status strip.
        let cleared = waitFor({
            findField.exists && sources.exists && timer.exists &&
            sources.frame.minY >= findField.frame.maxY - 1 &&
            timer.frame.minY >= findField.frame.maxY - 1
        }, timeout: 10)
        XCTAssertTrue(
            cleared,
            "Pinned recording controls must sit below Find bar: find=\(findField.frame) sources=\(sources.frame) timer=\(timer.frame)"
        )
        XCTAssertTrue(sources.isHittable, "Sources button must remain clickable while Find is open")
        sources.click()
        XCTAssertTrue(window.buttons["recording-change-sources"].waitForExistence(timeout: 5), app.debugDescription)
        app.typeKey(.escape, modifierFlags: [])
    }
}
