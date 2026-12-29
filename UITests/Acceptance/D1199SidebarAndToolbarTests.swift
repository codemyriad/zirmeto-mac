// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import XCTest

final class D1199SidebarAndToolbarTests: AcceptanceTestCase {
    /// Items 20–22 (replacing items 5 and 6): Closed sidebar toolbar keeps sidebar toggle,
    /// one Import, and one Record (no overflow »), and shows toolbar-live-pill (with no Record) while recording.
    @MainActor func testClosedSidebarToolbar() throws {
        var failures: [String] = []

        for size in ["1120x720", "900x720", "560x720"] {
            let app = try launchAcceptance("meeting", fixture: "main", size: size, dark: false, extra: ["-ZirmetoFixtureActivity", "none"])
            defer { app.terminate() }
            let window = app.windows["zirmeto-library-window"]
            XCTAssertTrue(window.waitForExistence(timeout: 20), app.debugDescription)

            if size == "1120x720" {
                app.typeKey("s", modifierFlags: [.command, .control])
            }
            _ = attachWindowScreenshot(window, name: "b19-item5-6-closed-\(size)-light")

            let toggles = window.toolbars.buttons.matching(
                NSPredicate(format: "identifier CONTAINS[c] %@ OR label CONTAINS[c] %@", "Sidebar", "Sidebar")
            ).allElementsBoundByIndex.filter(\.isHittable)
            if toggles.isEmpty {
                failures.append("Closed sidebar at \(size) had 0 hittable sidebar toggle buttons (expected at least 1)")
            }

            let imports = window.buttons.matching(identifier: "toolbar-import").allElementsBoundByIndex.filter(\.isHittable)
            if imports.count != 1 {
                failures.append("Closed sidebar at \(size) had \(imports.count) hittable toolbar-import (expected 1)")
            }

            let records = window.buttons.matching(identifier: "toolbar-record").allElementsBoundByIndex.filter(\.isHittable)
            if records.count != 1 {
                failures.append("Closed sidebar at \(size) had \(records.count) hittable toolbar-record (expected 1)")
            }

            let overflow = window.toolbars.buttons.matching(NSPredicate(format: "label CONTAINS %@ OR title CONTAINS %@", "»", "»"))
            if overflow.count != 0 {
                failures.append("Closed sidebar at \(size) showed toolbar overflow (»)")
            }
        }

        // While recording (hosted fixture): toolbar-live-pill and no toolbar-record.
        do {
            let recApp = try launchAcceptance(
                "library",
                fixture: "main",
                size: "900x720",
                dark: false,
                extra: seededRecordingArgs()
            )
            defer { recApp.terminate() }
            let recWin = recApp.windows["zirmeto-library-window"]
            XCTAssertTrue(recWin.waitForExistence(timeout: 20), recApp.debugDescription)
            let recordBtn = recWin.buttons["toolbar-record"].firstMatch
            XCTAssertTrue(recordBtn.waitForExistence(timeout: 10), recApp.debugDescription)
            recordBtn.click()
            if recWin.sheets.buttons["record-first-start"].waitForExistence(timeout: 3) {
                recWin.sheets.buttons["record-first-start"].click()
            }
            let pillAppeared = recWin.descendants(matching: .any)["toolbar-live-pill"].firstMatch.waitForExistence(timeout: 10)
            _ = attachWindowScreenshot(recWin, name: "b19-item5-6-recording-900x720-light")
            if !pillAppeared {
                failures.append("Closed sidebar while recording at 900x720 did not show toolbar-live-pill")
            }
            let recCount = recWin.buttons.matching(identifier: "toolbar-record").allElementsBoundByIndex.filter(\.isHittable).count
            if recCount != 0 {
                failures.append("Closed sidebar while recording at 900x720 still showed \(recCount) hittable toolbar-record")
            }
        }

        XCTAssertTrue(failures.isEmpty, "[D-1199-items5-6] \(failures.joined(separator: "; "))")
    }

    /// Item 7: Floating sidebar at 900 and 560 matches docked sidebar at 1120.
    @MainActor func testFloatingSidebarMatchesDocked() throws {
        var failures: [String] = []

        let dockedSearchType: XCUIElement.ElementType
        let dockedSearchHeight: CGFloat
        let dockedFilterSize: CGSize
        let dockedShot: XCUIScreenshot
        do {
            let dockedApp = try launchAcceptance("meeting", fixture: "main", size: "1120x720", dark: false, extra: ["-ZirmetoFixtureActivity", "none"])
            defer { dockedApp.terminate() }
            let dockedWin = dockedApp.windows["zirmeto-library-window"]
            XCTAssertTrue(dockedWin.waitForExistence(timeout: 20), dockedApp.debugDescription)
            let dockedSearch = sidebarSearchField(in: dockedWin)
            XCTAssertTrue(dockedSearch.waitForExistence(timeout: 10), dockedApp.debugDescription)
            let dockedFilters = dockedWin.descendants(matching: .any)["library-filters"].firstMatch
            XCTAssertTrue(dockedFilters.waitForExistence(timeout: 10), dockedApp.debugDescription)

            dockedSearchType = dockedSearch.elementType
            dockedSearchHeight = dockedSearch.frame.height
            dockedFilterSize = dockedFilters.frame.size
            dockedShot = attachWindowScreenshot(dockedWin, name: "b19-item7-docked-light")
        }

        for size in ["900x720", "560x720"] {
            let app = try launchAcceptance("meeting", fixture: "main", size: size, dark: false, extra: ["-ZirmetoFixtureActivity", "none"])
            defer { app.terminate() }
            let win = app.windows["zirmeto-library-window"]
            XCTAssertTrue(win.waitForExistence(timeout: 20), app.debugDescription)

            openFloatingSidebar(in: app, window: win)

            let search = sidebarSearchField(in: win)
            XCTAssertTrue(search.waitForExistence(timeout: 10), app.debugDescription)
            let filters = win.descendants(matching: .any)["library-filters"].firstMatch
            XCTAssertTrue(filters.waitForExistence(timeout: 10), app.debugDescription)

            let floatShot = attachWindowScreenshot(win, name: "b19-item7-floating-\(size)-light")
            attachSideBySide(dockedShot, floatShot, name: "b19-item7-compare-\(size)-light")

            if search.elementType != dockedSearchType {
                failures.append("Floating search field type \(search.elementType) != docked \(dockedSearchType) at \(size)")
            }
            if abs(search.frame.height - dockedSearchHeight) > 0.5 {
                failures.append("Floating search height \(search.frame.height) != docked \(dockedSearchHeight) ±0.5 at \(size)")
            }
            if abs(filters.frame.width - dockedFilterSize.width) > 1.0 || abs(filters.frame.height - dockedFilterSize.height) > 1.0 {
                failures.append("Floating filters size \(filters.frame.size) != docked \(dockedFilterSize) ±1 at \(size)")
            }

            let imports = win.buttons.matching(identifier: "toolbar-import").allElementsBoundByIndex.filter(\.isHittable)
            let records = win.buttons.matching(identifier: "toolbar-record").allElementsBoundByIndex.filter(\.isHittable)
            if imports.count != 1 {
                failures.append("Floating sidebar at \(size) had \(imports.count) hittable Import (expected 1)")
            }
            if records.count != 1 {
                failures.append("Floating sidebar at \(size) had \(records.count) hittable Record (expected 1)")
            }
            if let imp = imports.first, let rec = records.first, imp.frame.intersects(rec.frame) {
                failures.append("Import and Record overlapped at \(size)")
            }

            win.typeKey(.escape, modifierFlags: [])
            if !waitFor({ !win.descendants(matching: .any)["floating-sidebar"].exists }, timeout: 5) {
                failures.append("Esc did not close floating sidebar at \(size)")
            }
        }

        XCTAssertTrue(failures.isEmpty, "[D-1199-item7] \(failures.joined(separator: "; "))")
    }

    /// Item 22 (Alex, 1 Dec / 4 Dec): Option E keeps Sidebar, Import, and Record as separate standard
    /// toolbar buttons at macOS's own spacing. On macOS 15, gaps are measured from button frames; on
    /// macOS 26+, macOS places its sidebar toggle trailing after Import and Record, so compare drawn
    /// Import-to-Record against Import-to-live-pill ±1 pt.
    private func drawnToolbarGap(in img: PixelImage, leading: XCUIElement, trailing: XCUIElement) -> CGFloat {
        let leadingRect = img.windowRect(for: leading.frame)
        let trailingRect = img.windowRect(for: trailing.frame)
        let ground = img.color(atPoint: CGPoint(x: trailingRect.maxX + 12, y: leadingRect.midY))
        let leadingRight = img.drawnHorizontalBounds(inPointRect: leadingRect, against: ground, threshold: 8)?.right ?? leadingRect.maxX
        let trailingLeft = img.drawnHorizontalBounds(inPointRect: trailingRect, against: ground, threshold: 8)?.left ?? trailingRect.minX
        return trailingLeft - leadingRight
    }

    @MainActor func testImportRecordGap() throws {
        let isMacOS26OrLater = ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26
        let importToRecordGap: CGFloat
        do {
            let app = try launchAcceptance("library", fixture: "main", size: "1120x720", dark: false, extra: ["-ZirmetoFixtureActivity", "none"])
            defer { app.terminate() }
            let window = app.windows["zirmeto-library-window"]
            let importBtn = window.buttons["toolbar-import"].firstMatch
            let recordBtn = window.buttons["toolbar-record"].firstMatch
            XCTAssertTrue(importBtn.waitForExistence(timeout: 20), app.debugDescription)
            XCTAssertTrue(recordBtn.waitForExistence(timeout: 10), app.debugDescription)

            if isMacOS26OrLater {
                let shot = attachWindowScreenshot(window, name: "b19-item13-idle-light")
                let img = try PixelImage(screenshot: shot, windowFrame: window.frame)
                importToRecordGap = drawnToolbarGap(in: img, leading: importBtn, trailing: recordBtn)
                XCTAssertGreaterThanOrEqual(importToRecordGap, 0.0, "[D-1199-item22] Import and Record overlapped (\(importToRecordGap))")
            } else {
                let toggleBtn = window.toolbars.buttons.matching(
                    NSPredicate(format: "identifier CONTAINS[c] %@ OR label CONTAINS[c] %@", "Sidebar", "Sidebar")
                ).firstMatch
                XCTAssertTrue(toggleBtn.waitForExistence(timeout: 20), app.debugDescription)
                let shot = attachWindowScreenshot(window, name: "b19-item13-idle-light")
                let img = try PixelImage(screenshot: shot, windowFrame: window.frame)
                let toggleRect = img.windowRect(for: toggleBtn.frame)
                let impRect = img.windowRect(for: importBtn.frame)
                let recRect = img.windowRect(for: recordBtn.frame)
                let sidebarToImportGap = impRect.minX - toggleRect.maxX
                importToRecordGap = recRect.minX - impRect.maxX
                print("[D-1199-item22] macOS <26 frame gaps: sidebarToImport=\(sidebarToImportGap), importToRecord=\(importToRecordGap) (toggle=\(toggleRect), import=\(impRect), record=\(recRect))")
                XCTAssertGreaterThanOrEqual(sidebarToImportGap, 0.0, "[D-1199-item22] Sidebar toggle and Import overlapped (\(sidebarToImportGap))")
                XCTAssertGreaterThanOrEqual(importToRecordGap, 0.0, "[D-1199-item22] Import and Record overlapped (\(importToRecordGap))")
                XCTAssertEqual(
                    importToRecordGap,
                    sidebarToImportGap,
                    accuracy: 1.0,
                    "[D-1199-item22] Import-to-Record frame gap (\(importToRecordGap)) must match Sidebar-to-Import (\(sidebarToImportGap)) ±1 pt"
                )
                return
            }
        }

        // macOS 26+: compare Import-to-Record against Import-to-live-pill ±1 pt.
        let recApp = try launchAcceptance("library", fixture: "main", size: "1120x720", dark: false, extra: seededRecordingArgs())
        defer { recApp.terminate() }
        let recWin = recApp.windows["zirmeto-library-window"]
        let recImportBtn = recWin.buttons["toolbar-import"].firstMatch
        let recRecordBtn = recWin.buttons["toolbar-record"].firstMatch
        XCTAssertTrue(recRecordBtn.waitForExistence(timeout: 20), recApp.debugDescription)
        XCTAssertTrue(recImportBtn.waitForExistence(timeout: 10), recApp.debugDescription)
        recRecordBtn.click()
        if recWin.sheets.buttons["record-first-start"].waitForExistence(timeout: 3) {
            recWin.sheets.buttons["record-first-start"].click()
        }
        let pill = recWin.descendants(matching: .any)["toolbar-live-pill"].firstMatch
        XCTAssertTrue(pill.waitForExistence(timeout: 10), recApp.debugDescription)
        let pillShot = recWin.screenshot()
        let pillImg = try PixelImage(screenshot: pillShot, windowFrame: recWin.frame)
        let importToPillGap = drawnToolbarGap(in: pillImg, leading: recImportBtn, trailing: pill)
        print("[D-1199-item22] macOS >=26 drawn gaps: importToRecord=\(importToRecordGap), importToPill=\(importToPillGap)")
        XCTAssertGreaterThanOrEqual(importToPillGap, 0.0, "[D-1199-item22] Import and live pill overlapped (\(importToPillGap))")
        XCTAssertEqual(
            importToPillGap,
            importToRecordGap,
            accuracy: 1.0,
            "[D-1199-item22] Import-to-live-pill drawn gap (\(importToPillGap)) must match Import-to-Record (\(importToRecordGap)) ±1 pt"
        )
    }

    /// Item 14: Sidebar glass stays translucent when inactive (mean colour diff <= 4, variance not near zero).
    @MainActor func testSidebarGlassWhenInactive() throws {
        let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
        var failures: [String] = []

        for dark in [false, true] {
            let scheme = dark ? "dark" : "light"
            let app = try launchAcceptance("library", fixture: "main", size: "1120x720", dark: dark)
            defer { app.terminate() }
            let window = app.windows["zirmeto-library-window"]
            XCTAssertTrue(window.waitForExistence(timeout: 20), app.debugDescription)

            let activeShot = attachWindowScreenshot(window, name: "b19-item14-active-\(scheme)")
            let activeImg = try PixelImage(screenshot: activeShot, windowFrame: window.frame)

            finder.activate()
            let inactiveShot = attachWindowScreenshot(window, name: "b19-item14-inactive-\(scheme)")
            let inactiveImg = try PixelImage(screenshot: inactiveShot, windowFrame: window.frame)
            app.activate()

            let sampleRect = CGRect(x: 12, y: 120, width: 120, height: 180)
            let activeMean = activeImg.meanColor(inPointRect: sampleRect)
            let inactiveMean = inactiveImg.meanColor(inPointRect: sampleRect)
            let inactiveVar = inactiveImg.colorVariance(inPointRect: sampleRect)
            let diff = activeMean.maxChannelDiff(to: inactiveMean)
            if diff > 4.0 {
                failures.append("Sidebar mean colour diff \(diff) > 4 active vs inactive (\(scheme))")
            }
            if inactiveVar <= 2.0 {
                failures.append("Inactive sidebar became flat grey (variance=\(inactiveVar), \(scheme))")
            }
        }

        XCTAssertTrue(failures.isEmpty, "[D-1199-item14] \(failures.joined(separator: "; "))")
    }

    /// Sidebar width: 390 pt ±2 at 1120 and 920 (meeting pane >= 520 at 920).
    @MainActor func testSidebarWidth() throws {
        var failures: [String] = []

        for size in ["1120x720", "920x720"] {
            let app = try launchAcceptance("meeting", fixture: "main", size: size, dark: false)
            defer { app.terminate() }
            let window = app.windows["zirmeto-library-window"]
            let meetingPane = window.descendants(matching: .any)["meeting-page"].firstMatch
            XCTAssertTrue(meetingPane.waitForExistence(timeout: 20), app.debugDescription)
            let shot = attachWindowScreenshot(window, name: "b19-sidebar-width-\(size)-light")

            let axSidebarWidth = meetingPane.frame.minX - window.frame.minX
            let sidebarWidth: CGFloat
            let visibleMeetingWidth: CGFloat
            if axSidebarWidth > 1.0 {
                sidebarWidth = axSidebarWidth
                visibleMeetingWidth = meetingPane.frame.width
            } else {
                // On macOS 26/27 (Liquid Glass), NavigationSplitView extends the detail column
                // underneath the translucent sidebar so meetingPane.frame.minX == window.frame.minX.
                // Measure the rendered sidebar-to-meeting boundary directly in the screenshot from
                // the meeting pane's leading white margin leftward to the sidebar edge.
                let inlineTitle = window.descendants(matching: .any)["meeting-inline-title"].firstMatch
                XCTAssertTrue(inlineTitle.waitForExistence(timeout: 10), app.debugDescription)
                let img = try PixelImage(screenshot: shot, windowFrame: window.frame)
                let startXPt = max(10.0, min(window.frame.width - 16.0, inlineTitle.frame.minX - window.frame.minX - 4.0))
                let startPx = Int((startXPt * img.scale).rounded(.down))
                var edges: [CGFloat] = []
                for yPt in [CGFloat(120), 200, 300, 400, 500] {
                    let py = max(0, min(img.height - 1, Int((yPt * img.scale).rounded())))
                    let ground = img.pixelColor(px: startPx, py: py)
                    for px in stride(from: startPx - 1, through: 0, by: -1) {
                        if img.pixelColor(px: px, py: py).maxChannelDiff(to: ground) > 4.0 {
                            edges.append(CGFloat(px + 1) / img.scale)
                            break
                        }
                    }
                }
                edges.sort()
                sidebarWidth = edges.isEmpty ? 0.0 : edges[edges.count / 2]
                visibleMeetingWidth = window.frame.width - sidebarWidth
            }

            if abs(sidebarWidth - 390.0) > 2.0 {
                failures.append("Sidebar width at \(size) was \(sidebarWidth), expected 390 ±2")
            }
            if size == "920x720" && visibleMeetingWidth < 520.0 {
                failures.append("Meeting pane width at 920 was \(visibleMeetingWidth), expected >= 520")
            }
        }

        XCTAssertTrue(failures.isEmpty, "[D-1199-sidebar-width] \(failures.joined(separator: "; "))")
    }

    /// Item 11 (live pill): toolbar-live-pill always appears reliably in sidebar toolbar across
    /// all 5 D-1195 scenarios x 5 iterations at 1120x720 and 920x720.
    @MainActor func testLivePillAlwaysInSidebarToolbar() throws {
        let isMacOS26OrLater = ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26
        let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
        var failures: [String] = []

        for size in ["1120x720", "920x720"] {
            let app = try launchAcceptance(
                "library",
                fixture: "main",
                size: size,
                dark: false,
                extra: seededRecordingArgs()
            )
            defer { app.terminate() }
            let window = app.windows["zirmeto-library-window"]
            let importBtn = window.buttons["toolbar-import"].firstMatch
            let recordBtn = window.buttons["toolbar-record"].firstMatch
            let cards = meetingCardRows(in: window)
            XCTAssertTrue(recordBtn.waitForExistence(timeout: 20), app.debugDescription)
            XCTAssertTrue(importBtn.waitForExistence(timeout: 10), app.debugDescription)
            XCTAssertTrue(waitFor({ cards.count >= 2 }, timeout: 10), "Expected at least 2 meeting cards")

            let sidebarToggle = window.toolbars.buttons.matching(
                NSPredicate(format: "identifier CONTAINS[c] %@ OR label CONTAINS[c] %@", "Sidebar", "Sidebar")
            ).firstMatch
            let idleImportFrame = importBtn.frame
            let idleRecordFrame = recordBtn.frame
            let idleSidebarFrame = sidebarToggle.exists ? sidebarToggle.frame : nil
            var idleImportToRecordGap: CGFloat?
            if isMacOS26OrLater {
                let idleShot = window.screenshot()
                if let idleImg = try? PixelImage(screenshot: idleShot, windowFrame: window.frame) {
                    idleImportToRecordGap = drawnToolbarGap(in: idleImg, leading: importBtn, trailing: recordBtn)
                }
            }

            var skippedRecordFirstSheet = false
            func dismissRecordFirstSheetIfNeeded() {
                guard !skippedRecordFirstSheet else { return }
                let startBtn = window.sheets.buttons["record-first-start"].firstMatch
                if waitForElement(startBtn, timeout: 3) {
                    let dontShow = window.sheets.checkBoxes.firstMatch
                    if dontShow.exists && dontShow.isHittable {
                        dontShow.click()
                        skippedRecordFirstSheet = true
                    }
                    startBtn.click()
                }
            }

            func stopRecording() {
                let stopBtn = window.buttons["recording-stop"].firstMatch
                let pageStopBtn = window.buttons["recording-page-stop"].firstMatch
                if stopBtn.exists && stopBtn.isHittable {
                    stopBtn.click()
                } else if pageStopBtn.exists && pageStopBtn.isHittable {
                    pageStopBtn.click()
                } else {
                    let pill = window.descendants(matching: .any)["toolbar-live-pill"].firstMatch
                    if pill.exists && pill.isHittable {
                        pill.click()
                    }
                    if waitForElement(stopBtn, timeout: 5) {
                        stopBtn.click()
                    } else if waitForElement(pageStopBtn, timeout: 5) {
                        pageStopBtn.click()
                    }
                }
                XCTAssertTrue(
                    waitFor({ recordBtn.exists && recordBtn.isHittable }, timeout: 10),
                    "toolbar-record should return after stopping (\(size))"
                )
            }

            func checkLivePill(scenario: String, iteration: Int) {
                let pill = window.descendants(matching: .any)["toolbar-live-pill"].firstMatch
                _ = waitFor({ pill.exists && pill.isHittable && pill.frame.width >= 40.0 }, timeout: 10)
                if !pill.exists {
                    failures.append("toolbar-live-pill missing (\(scenario) iter \(iteration) \(size))")
                    return
                }
                if !pill.isHittable {
                    failures.append("toolbar-live-pill not hittable (\(scenario) iter \(iteration) \(size))")
                }
                let pillFrame = pill.frame
                if pillFrame.width < 40.0 {
                    failures.append("toolbar-live-pill width \(pillFrame.width) < 40 (\(scenario) iter \(iteration) \(size))")
                }
                // Option E (Alex, 1 Dec): Sidebar toggle, Import, and Record/live pill stay leading
                // next to the window buttons in every state. Import never moves; the live pill sits
                // immediately after Import at macOS's toolbar spacing.
                let importFrame = importBtn.frame
                if pillFrame.minX < importFrame.maxX - 1.0 {
                    failures.append("Live pill overlapped Import (pill minX=\(pillFrame.minX), import maxX=\(importFrame.maxX)) (\(scenario) iter \(iteration) \(size))")
                }
                if !importBtn.isHittable
                    || abs(importFrame.minX - idleImportFrame.minX) > 1.0
                    || abs(importFrame.minY - idleImportFrame.minY) > 1.0 {
                    failures.append("Import button moved unexpectedly from idle frame \(idleImportFrame) to \(importFrame) (pill \(pillFrame), idle record \(idleRecordFrame)) (\(scenario) iter \(iteration) \(size))")
                }
                if let expectedSidebar = idleSidebarFrame, sidebarToggle.exists {
                    let sidebarFrame = sidebarToggle.frame
                    if abs(sidebarFrame.minX - expectedSidebar.minX) > 1.0 || abs(sidebarFrame.minY - expectedSidebar.minY) > 1.0 {
                        failures.append("Sidebar button moved from idle frame \(expectedSidebar) to \(sidebarFrame) (\(scenario) iter \(iteration) \(size))")
                    }
                }
            }

            // D-1647: Import and the live pill intentionally stay visible with the
            // sidebar closed. Require the actual list before moving to another scenario.
            let commands = window.staticTexts["sidebar-command-count"].firstMatch
            var expectedCommands = 0
            func verifySidebar(open: Bool, phase: String, iteration: Int) -> Bool {
                let outline = window.outlines.firstMatch
                let pill = window.descendants(matching: .any)["toolbar-live-pill"].firstMatch
                let ready = waitFor({
                    guard window.exists, importBtn.exists, importBtn.isHittable,
                          pill.exists, pill.isHittable, commands.exists,
                          self.visibleText(commands) == String(expectedCommands) else { return false }
                    if isMacOS26OrLater {
                        guard sidebarToggle.exists, sidebarToggle.isHittable,
                              sidebarToggle.label == (open ? "Hide Sidebar" : "Show Sidebar") else { return false }
                    }
                    if !open { return !outline.exists }
                    guard outline.exists, cards.count >= 2,
                          cards.element(boundBy: 0).isHittable,
                          cards.element(boundBy: 1).isHittable else { return false }
                    // AX existence can precede the end of the animation. Keep the
                    // one-point idle anchor contract before measuring the live pill.
                    let frame = importBtn.frame
                    return abs(frame.minX - idleImportFrame.minX) <= 1.0
                        && abs(frame.minY - idleImportFrame.minY) <= 1.0
                }, timeout: 10)
                guard ready else {
                    let label = sidebarToggle.exists ? sidebarToggle.label : "missing"
                    let rows = outline.exists ? "\(cards.count) cards" : "no outline"
                    if window.exists {
                        _ = attachWindowScreenshot(window, name: "d1647-\(phase)-\(size)-\(iteration)")
                    }
                    let received = commands.exists ? visibleText(commands) : "missing"
                    XCTFail("[D-1647] \(phase) failed at \(size) iteration \(iteration), toggle \(label), \(rows), commands \(received)/\(expectedCommands)")
                    return false
                }
                return true
            }

            for iteration in 1...5 {
                // Scenario 1: start and stop twice from toolbar-record.
                for sub in 1...2 {
                    recordBtn.click()
                    dismissRecordFirstSheetIfNeeded()
                    checkLivePill(scenario: "start-stop-\(sub)", iteration: iteration)
                    if iteration == 1 && sub == 1 {
                        let pillShot = attachWindowScreenshot(window, name: "b19-item11-live-pill-\(size)-light")
                        if let img = try? PixelImage(screenshot: pillShot, windowFrame: window.frame) {
                            let pill = window.descendants(matching: .any)["toolbar-live-pill"].firstMatch
                            if isMacOS26OrLater {
                                let importToPill = drawnToolbarGap(in: img, leading: importBtn, trailing: pill)
                                if let importToRecord = idleImportToRecordGap {
                                    print("[D-1199-item11-live-pill] macOS >=26 (\(size)) drawn gaps: importToRecord=\(importToRecord), importToPill=\(importToPill)")
                                    if abs(importToPill - importToRecord) > 1.0 {
                                        failures.append("Live pill drawn gap (\(importToPill)) != Import-to-Record (\(importToRecord)) ±1 pt (\(size))")
                                    }
                                } else {
                                    failures.append("Could not measure idle Import-to-Record drawn gap (\(size))")
                                }
                            } else if sidebarToggle.exists {
                                let tRect = img.windowRect(for: sidebarToggle.frame)
                                let iRect = img.windowRect(for: importBtn.frame)
                                let pRect = img.windowRect(for: pill.frame)
                                let sidebarToImport = iRect.minX - tRect.maxX
                                let importToPill = pRect.minX - iRect.maxX
                                print("[D-1199-item11-live-pill] macOS <26 (\(size)) frame gaps: sidebarToImport=\(sidebarToImport), importToPill=\(importToPill) (toggle=\(tRect), import=\(iRect), pill=\(pRect))")
                                if abs(importToPill - sidebarToImport) > 1.0 {
                                    failures.append("Live pill frame gap (\(importToPill)) != Sidebar-to-Import (\(sidebarToImport)) ±1 pt (\(size))")
                                }
                            } else {
                                failures.append("Sidebar toggle missing while recording (\(size))")
                            }
                        }
                    }
                    stopRecording()
                }

                // Scenario 2: start with another meeting open.
                XCTAssertTrue(
                    waitFor({ cards.count >= 2 && cards.element(boundBy: 1).isHittable }, timeout: 10),
                    "Expected at least 2 hittable meeting cards before Scenario 2 (iter \(iteration) \(size))"
                )
                cards.element(boundBy: 1).click()
                recordBtn.click()
                dismissRecordFirstSheetIfNeeded()
                checkLivePill(scenario: "start-other-meeting", iteration: iteration)
                stopRecording()

                // Scenario 3: switch meetings while recording.
                recordBtn.click()
                dismissRecordFirstSheetIfNeeded()
                checkLivePill(scenario: "switch-before", iteration: iteration)
                XCTAssertTrue(
                    waitFor({ cards.count >= 2 && cards.element(boundBy: 0).isHittable && cards.element(boundBy: 1).isHittable }, timeout: 10),
                    "Expected at least 2 hittable meeting cards before Scenario 3 switching (iter \(iteration) \(size))"
                )
                cards.element(boundBy: 0).click()
                checkLivePill(scenario: "switch-to-0", iteration: iteration)
                cards.element(boundBy: 1).click()
                checkLivePill(scenario: "switch-to-1", iteration: iteration)
                stopRecording()

                // Scenario 4: close and reopen the sidebar while recording.
                recordBtn.click()
                dismissRecordFirstSheetIfNeeded()
                checkLivePill(scenario: "sidebar-before-close", iteration: iteration)
                // Keep the commands adjacent to exercise a reopen during collapse.
                app.typeKey("s", modifierFlags: [.command, .control])
                app.typeKey("s", modifierFlags: [.command, .control])
                expectedCommands += 2
                guard verifySidebar(open: true, phase: "rapid-reopen", iteration: iteration) else { return }
                checkLivePill(scenario: "sidebar-reopened", iteration: iteration)
                if iteration == 1 {
                    // Separately prove each shortcut takes effect, once per window size.
                    app.typeKey("s", modifierFlags: [.command, .control])
                    expectedCommands += 1
                    guard verifySidebar(open: false, phase: "close", iteration: iteration) else { return }
                    app.typeKey("s", modifierFlags: [.command, .control])
                    expectedCommands += 1
                    guard verifySidebar(open: true, phase: "reopen", iteration: iteration) else { return }
                    checkLivePill(scenario: "sidebar-normal-reopened", iteration: iteration)
                }
                stopRecording()

                // Scenario 5: ⌘R with Finder active.
                finder.activate()
                app.typeKey("r", modifierFlags: .command)
                dismissRecordFirstSheetIfNeeded()
                checkLivePill(scenario: "cmd-r-finder-active", iteration: iteration)
                stopRecording()
            }
        }

        XCTAssertTrue(failures.isEmpty, "[D-1199-item11-live-pill] \(failures.joined(separator: "; "))")
    }

    /// Item 28: Clicking × in the sidebar search field clears the query, closes search results,
    /// and restores the meeting list; Esc does the same.
    @MainActor func testSearchCancelButtonClearsSearch() throws {
        var failures: [String] = []

        for dark in [false, true] {
            let scheme = dark ? "dark" : "light"
            let app = try launchAcceptance("library", fixture: "main", size: "1120x720", dark: dark, extra: ["-ZirmetoFixtureActivity", "none"])
            defer { app.terminate() }
            let window = app.windows["zirmeto-library-window"]
            XCTAssertTrue(window.waitForExistence(timeout: 20), app.debugDescription)

            let field = sidebarSearchField(in: window)
            XCTAssertTrue(field.waitForExistence(timeout: 10), app.debugDescription)

            // 1. Type query and click ×
            field.click()
            field.typeText("budget")
            let hits = window.descendants(matching: .any).matching(
                NSPredicate(format: "identifier BEGINSWITH %@", "search-hit-")
            )
            if !waitFor({ hits.count > 0 }, timeout: 10) {
                failures.append("Search hits did not appear after typing 'budget' (\(scheme))")
                continue
            }
            _ = attachWindowScreenshot(window, name: "d1199-item28-before-cancel-\(scheme)")

            let cancelBtn = field.buttons.matching(
                NSPredicate(format: "label CONTAINS[c] %@ OR title CONTAINS[c] %@ OR identifier CONTAINS[c] %@", "cancel", "cancel", "cancel")
            ).firstMatch
            if cancelBtn.exists && cancelBtn.isHittable {
                cancelBtn.click()
            } else {
                // Click the × centre 14 pt from the trailing end of the 28 pt search field.
                let dx = max(0.05, (field.frame.width - 14.0) / max(1.0, field.frame.width))
                field.coordinate(withNormalizedOffset: CGVector(dx: dx, dy: 0.5)).click()
            }

            if !waitFor({ (field.value as? String ?? "").isEmpty && hits.count == 0 }, timeout: 10) {
                failures.append("Clicking × did not clear search field and close results (value='\(field.value as? String ?? "")', hits=\(hits.count), \(scheme))")
            }
            let cards = meetingCardRows(in: window)
            if !waitFor({ cards.count > 0 }, timeout: 10) {
                failures.append("Meeting list did not return after clicking × (\(scheme))")
            }
            _ = attachWindowScreenshot(window, name: "d1199-item28-after-cancel-\(scheme)")

            // 2. Type query and press Esc
            field.click()
            field.typeText("budget")
            if !waitFor({ hits.count > 0 }, timeout: 10) {
                failures.append("Search hits did not appear before Esc (\(scheme))")
                continue
            }
            window.typeKey(.escape, modifierFlags: [])
            if !waitFor({ (field.value as? String ?? "").isEmpty && hits.count == 0 && cards.count > 0 }, timeout: 10) {
                failures.append("Pressing Esc did not clear search field and restore meeting list (\(scheme))")
            }
        }

        XCTAssertTrue(failures.isEmpty, "[D-1199-item28] \(failures.joined(separator: "; "))")
    }

    private struct SidebarTransitionSnapshot: Equatable {
        let mode: String
        let docked: String
        let floating: String
        let mounted: Bool
        let animating: Bool
        let titleMask: String

        static func parse(_ raw: String) -> SidebarTransitionSnapshot? {
            var map: [String: String] = [:]
            for part in raw.split(separator: ";") {
                let pair = part.split(separator: "=", maxSplits: 1)
                if pair.count == 2 {
                    map[String(pair[0])] = String(pair[1])
                }
            }
            guard let mode = map["mode"],
                  let docked = map["docked"],
                  let floating = map["floating"],
                  let mounted = map["mounted"],
                  let animating = map["animating"],
                  let titleMask = map["titleMask"] else { return nil }
            return SidebarTransitionSnapshot(
                mode: mode,
                docked: docked,
                floating: floating,
                mounted: mounted == "1",
                animating: animating == "1",
                titleMask: titleMask
            )
        }
    }

    /// Step 1 visual proof (Option E): drives close & open transitions at 1120, 900, and 560 pt,
    /// light and dark, idle and recording, recorded by Xcode's native UI-test screen recording
    /// (`ScreenCaptureFormat = screenRecording`, `SystemAttachmentLifetime = keepAlways`).
    /// Synchronizes purely on observable animation/layout completion (no fixed sleeps) and asserts
    /// stationary leading toolbar coordinates and title-mask state across transitions.
    @MainActor func testStep1SidebarTransitionRecordings() throws {
        var failures: [String] = []

        func sidebarToggle(in window: XCUIElement) -> XCUIElement {
            window.toolbars.buttons.matching(
                NSPredicate(format: "identifier CONTAINS[c] %@ OR label CONTAINS[c] %@", "Sidebar", "Sidebar")
            ).firstMatch
        }

        func transitionState(in window: XCUIElement) -> SidebarTransitionSnapshot? {
            let probe = window.staticTexts["sidebar-transition-state"].firstMatch
            guard probe.exists else { return nil }
            return SidebarTransitionSnapshot.parse(visibleText(probe))
        }

        @discardableResult
        func waitForTransitionState(
            in window: XCUIElement,
            timeout: TimeInterval = 10,
            matching predicate: @escaping (SidebarTransitionSnapshot) -> Bool
        ) -> SidebarTransitionSnapshot? {
            var matched: SidebarTransitionSnapshot?
            let ok = waitFor({
                if let snap = transitionState(in: window), predicate(snap) {
                    matched = snap
                    return true
                }
                return false
            }, timeout: timeout)
            return ok ? matched : transitionState(in: window)
        }

        struct ToolbarFrames {
            let toggle: CGRect
            let importBtn: CGRect
            let trailing: CGRect
            let trailingName: String
        }

        func captureToolbarFrames(in window: XCUIElement, trailingID: String) -> ToolbarFrames? {
            let toggle = sidebarToggle(in: window)
            let importBtn = window.buttons["toolbar-import"].firstMatch
            let trailing = window.descendants(matching: .any)[trailingID].firstMatch
            guard toggle.waitForExistence(timeout: 10),
                  importBtn.waitForExistence(timeout: 10),
                  trailing.waitForExistence(timeout: 10) else { return nil }
            return ToolbarFrames(
                toggle: toggle.frame,
                importBtn: importBtn.frame,
                trailing: trailing.frame,
                trailingName: trailingID
            )
        }

        func assertStationaryToolbar(
            in window: XCUIElement,
            baseline: ToolbarFrames,
            context: String
        ) {
            let toggle = sidebarToggle(in: window)
            let importBtn = window.buttons["toolbar-import"].firstMatch
            let trailing = window.descendants(matching: .any)[baseline.trailingName].firstMatch
            guard toggle.waitForExistence(timeout: 5),
                  importBtn.waitForExistence(timeout: 5),
                  trailing.waitForExistence(timeout: 5) else {
                failures.append("Toolbar control missing (\(context))")
                return
            }
            let tol: CGFloat = 2.0
            for (name, before, after) in [
                ("sidebar-toggle", baseline.toggle, toggle.frame),
                ("toolbar-import", baseline.importBtn, importBtn.frame),
                (baseline.trailingName, baseline.trailing, trailing.frame),
            ] {
                if abs(after.minX - before.minX) > tol || abs(after.minY - before.minY) > tol {
                    failures.append("\(name) moved from \(before) to \(after) (\(context))")
                }
            }
        }

        func exerciseTransitions(
            window: XCUIElement,
            toggle: XCUIElement,
            size: String,
            trailingID: String,
            context: String,
            afterFirstToggle: (() -> Void)? = nil
        ) {
            let isNarrow = size != "1120x720"
            let initial = waitForTransitionState(in: window) { snap in
                !snap.animating && (isNarrow
                    ? (snap.mode == "narrow" && snap.floating == "closed" && !snap.mounted)
                    : (snap.mode == "wide" && snap.docked == "open"))
            }
            if initial == nil {
                failures.append("Initial sidebar state did not settle (\(context))")
            }
            guard let baseline = captureToolbarFrames(in: window, trailingID: trailingID) else {
                failures.append("Could not capture baseline toolbar frames (\(context))")
                return
            }

            toggle.click()
            let afterFirst = waitForTransitionState(in: window) { snap in
                !snap.animating && (isNarrow
                    ? (snap.floating == "open" && snap.mounted)
                    : (snap.docked == "closed"))
            }
            if isNarrow {
                if afterFirst?.floating != "open" || afterFirst?.mounted != true || afterFirst?.animating != false {
                    failures.append("Floating sidebar did not settle open: \(String(describing: afterFirst)) (\(context))")
                }
            } else {
                if afterFirst?.docked != "closed" || afterFirst?.animating != false {
                    failures.append("Docked sidebar did not settle closed: \(String(describing: afterFirst)) (\(context))")
                }
            }
            assertStationaryToolbar(in: window, baseline: baseline, context: "\(context) after-first-toggle")
            afterFirstToggle?()

            toggle.click()
            let afterSecond = waitForTransitionState(in: window) { snap in
                !snap.animating && (isNarrow
                    ? (snap.floating == "closed" && !snap.mounted)
                    : (snap.docked == "open"))
            }
            if isNarrow {
                if afterSecond?.floating != "closed" || afterSecond?.mounted != false || afterSecond?.animating != false {
                    failures.append("Floating sidebar did not settle closed/unmounted: \(String(describing: afterSecond)) (\(context))")
                }
            } else {
                if afterSecond?.docked != "open" || afterSecond?.animating != false {
                    failures.append("Docked sidebar did not settle reopened: \(String(describing: afterSecond)) (\(context))")
                }
            }
            assertStationaryToolbar(in: window, baseline: baseline, context: "\(context) after-second-toggle")
        }

        for dark in [false, true] {
            let scheme = dark ? "dark" : "light"
            for size in ["1120x720", "900x720", "560x720"] {
                let app = try launchAcceptance("meeting", fixture: "main", size: size, dark: dark, extra: ["-ZirmetoFixtureActivity", "none", "-ZirmetoSidebarTransitionProbe", "YES"])
                defer { app.terminate() }
                let window = app.windows["zirmeto-library-window"]
                XCTAssertTrue(window.waitForExistence(timeout: 20), app.debugDescription)
                let toggle = sidebarToggle(in: window)
                XCTAssertTrue(toggle.waitForExistence(timeout: 10), app.debugDescription)
                if size == "1120x720" {
                    _ = waitForTransitionState(in: window) { !$0.animating && $0.docked == "open" }
                    _ = attachWindowScreenshot(window, name: "item10-11-docked-1120-\(scheme)")
                }
                exerciseTransitions(
                    window: window,
                    toggle: toggle,
                    size: size,
                    trailingID: "toolbar-record",
                    context: "idle-\(size)-\(scheme)",
                    afterFirstToggle: size == "900x720" ? {
                        _ = self.attachWindowScreenshot(window, name: "item10-11-floating-900-\(scheme)")
                    } : nil
                )
            }

            for size in ["1120x720", "900x720"] {
                let recApp = try launchAcceptance("library", fixture: "main", size: size, dark: dark, extra: seededRecordingArgs() + ["-ZirmetoSidebarTransitionProbe", "YES"])
                defer { recApp.terminate() }
                let recWin = recApp.windows["zirmeto-library-window"]
                XCTAssertTrue(recWin.waitForExistence(timeout: 20), recApp.debugDescription)
                let recordBtn = recWin.buttons["toolbar-record"].firstMatch
                XCTAssertTrue(recordBtn.waitForExistence(timeout: 10), recApp.debugDescription)
                recordBtn.click()
                if recWin.sheets.buttons["record-first-start"].waitForExistence(timeout: 3) {
                    recWin.sheets.buttons["record-first-start"].click()
                }
                let pill = recWin.descendants(matching: .any)["toolbar-live-pill"].firstMatch
                XCTAssertTrue(pill.waitForExistence(timeout: 10), recApp.debugDescription)
                let toggle = sidebarToggle(in: recWin)
                XCTAssertTrue(toggle.waitForExistence(timeout: 10), recApp.debugDescription)
                exerciseTransitions(
                    window: recWin,
                    toggle: toggle,
                    size: size,
                    trailingID: "toolbar-live-pill",
                    context: "recording-\(size)-\(scheme)"
                )
            }
        }

        // Visual proof (Alex, 5 Dec): Scrolled meeting at 900 pt (long compact title visible across panel edge) opening & closing the floating panel.
        for dark in [false, true] {
            let scheme = dark ? "dark" : "light"
            let scrolledApp = try launchAcceptance(
                "meeting",
                fixture: "main",
                size: "900x720",
                dark: dark,
                extra: ["-ZirmetoLongMeetingFixture", "YES", "-ZirmetoFixtureActivity", "none", "-ZirmetoSidebarTransitionProbe", "YES"]
            )
            defer { scrolledApp.terminate() }
            let win = scrolledApp.windows["zirmeto-library-window"]
            XCTAssertTrue(win.waitForExistence(timeout: 20), scrolledApp.debugDescription)
            let scroll = win.scrollViews["meeting-transcript"].firstMatch
            XCTAssertTrue(scroll.waitForExistence(timeout: 15), scrolledApp.debugDescription)
            let toggle = sidebarToggle(in: win)
            XCTAssertTrue(toggle.waitForExistence(timeout: 10), scrolledApp.debugDescription)

            // The transcript can still lose a scroll right after it appears.
            var beforeOpen: SidebarTransitionSnapshot?
            for _ in 0..<3 where beforeOpen?.titleMask != "unmasked" {
                scroll.scroll(byDeltaX: 0, deltaY: -1200)
                beforeOpen = waitForTransitionState(in: win, timeout: 5) {
                    !$0.animating && $0.floating == "closed" && !$0.mounted && $0.titleMask == "unmasked"
                }
            }
            if beforeOpen?.titleMask != "unmasked" {
                failures.append("Scrolled compact title was not mounted+unmasked before opening floating panel: \(String(describing: beforeOpen)) (\(scheme))")
            }
            guard let baseline = captureToolbarFrames(in: win, trailingID: "toolbar-record") else {
                failures.append("Could not capture scrolled 900 toolbar frames (\(scheme))")
                continue
            }
            _ = attachWindowScreenshot(win, name: "item10-scrolled-closed-900-\(scheme)")

            toggle.click()
            let whileOpen = waitForTransitionState(in: win) {
                !$0.animating && $0.floating == "open" && $0.mounted && $0.titleMask == "masked"
            }
            if whileOpen?.titleMask != "masked" || whileOpen?.floating != "open" || whileOpen?.mounted != true {
                failures.append("Compact title mask did not settle to masked while floating panel open: \(String(describing: whileOpen)) (\(scheme))")
            }
            assertStationaryToolbar(in: win, baseline: baseline, context: "scrolled-900-\(scheme) floating-open")
            _ = attachWindowScreenshot(win, name: "item10-scrolled-floating-900-\(scheme)")

            toggle.click()
            let afterClose = waitForTransitionState(in: win) {
                !$0.animating && $0.floating == "closed" && !$0.mounted && $0.titleMask == "unmasked"
            }
            if afterClose?.titleMask != "unmasked" || afterClose?.floating != "closed" || afterClose?.mounted != false {
                failures.append("Compact title mask did not return to unmasked after closing floating panel: \(String(describing: afterClose)) (\(scheme))")
            }
            assertStationaryToolbar(in: win, baseline: baseline, context: "scrolled-900-\(scheme) floating-closed")
            _ = attachWindowScreenshot(win, name: "item10-scrolled-reclosed-900-\(scheme)")
        }

        // Visual proof (Alex, 4 Dec): Item 4 click opening a search result (docked + narrow).
        do {
            let searchApp = try launchAcceptance("library", fixture: "main", size: "1120x720", dark: false, extra: ["-ZirmetoFixtureActivity", "none"])
            defer { searchApp.terminate() }
            let searchWin = searchApp.windows["zirmeto-library-window"]
            let field = sidebarSearchField(in: searchWin)
            XCTAssertTrue(field.waitForExistence(timeout: 20), searchApp.debugDescription)
            field.click()
            field.typeText("budget")
            let firstHit = searchWin.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "search-hit-")).firstMatch
            XCTAssertTrue(firstHit.waitForExistence(timeout: 10), searchApp.debugDescription)
            XCTAssertTrue(waitFor({ firstHit.isHittable }, timeout: 5), searchApp.debugDescription)
            firstHit.click()
            let openMeeting = searchWin.buttons["search-open-meeting"].firstMatch
            XCTAssertTrue(openMeeting.waitForExistence(timeout: 5), searchApp.debugDescription)
            XCTAssertTrue(waitFor({ openMeeting.isHittable }, timeout: 5), searchApp.debugDescription)
            _ = attachWindowScreenshot(searchWin, name: "item4-search-preview-light")
            openMeeting.click()
            let exportBtn = searchWin.buttons["meeting-export"].firstMatch
            XCTAssertTrue(exportBtn.waitForExistence(timeout: 5), searchApp.debugDescription)
            XCTAssertTrue(waitFor({ !openMeeting.exists && exportBtn.isHittable }, timeout: 5), searchApp.debugDescription)
            _ = attachWindowScreenshot(searchWin, name: "item4-search-opened-light")
        }

        do {
            let narrowSearchApp = try launchAcceptance("meeting", fixture: "main", size: "900x720", dark: false, extra: ["-ZirmetoFixtureActivity", "none", "-ZirmetoSidebarTransitionProbe", "YES"])
            defer { narrowSearchApp.terminate() }
            let narrowWin = narrowSearchApp.windows["zirmeto-library-window"]
            XCTAssertTrue(narrowWin.waitForExistence(timeout: 20), narrowSearchApp.debugDescription)
            openFloatingSidebar(in: narrowSearchApp, window: narrowWin)
            _ = waitForTransitionState(in: narrowWin) { !$0.animating && $0.floating == "open" && $0.mounted }
            let field = sidebarSearchField(in: narrowWin)
            XCTAssertTrue(field.waitForExistence(timeout: 10), narrowSearchApp.debugDescription)
            field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
            narrowSearchApp.typeText("budget")
            let firstHit = narrowWin.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "search-hit-")).firstMatch
            XCTAssertTrue(firstHit.waitForExistence(timeout: 10), narrowSearchApp.debugDescription)
            XCTAssertTrue(waitFor({ firstHit.frame.width > 10 && firstHit.frame.height > 10 }, timeout: 5), narrowSearchApp.debugDescription)
            firstHit.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
            let openMeeting = narrowWin.buttons["search-open-meeting"].firstMatch
            XCTAssertTrue(openMeeting.waitForExistence(timeout: 5), narrowSearchApp.debugDescription)
            XCTAssertTrue(waitFor({ openMeeting.isHittable }, timeout: 5), narrowSearchApp.debugDescription)
            _ = attachWindowScreenshot(narrowWin, name: "item4-search-narrow-preview-light")
        }

        // Visual proof (Alex, 4 Dec): Item 6 Record pill rest, hover, and press states (light & dark).
        for dark in [false, true] {
            let scheme = dark ? "dark" : "light"
            let app = try launchAcceptance("library", fixture: "main", size: "1120x720", dark: dark, extra: ["-ZirmetoFixtureActivity", "none"])
            defer { app.terminate() }
            let win = app.windows["zirmeto-library-window"]
            let recordBtn = win.buttons["toolbar-record"].firstMatch
            XCTAssertTrue(recordBtn.waitForExistence(timeout: 20), app.debugDescription)
            XCTAssertTrue(waitFor({ recordBtn.isHittable }, timeout: 5), app.debugDescription)
            _ = attachWindowScreenshot(win, name: "item6-record-rest-\(scheme)")
            recordBtn.hover()
            XCTAssertTrue(waitFor({ recordBtn.isHittable }, timeout: 5), app.debugDescription)
            _ = attachWindowScreenshot(win, name: "item6-record-hover-\(scheme)")
            let awayCoord = win.coordinate(withNormalizedOffset: .zero).withOffset(
                CGVector(dx: recordBtn.frame.maxX + 60 - win.frame.minX, dy: recordBtn.frame.midY - win.frame.minY)
            )
            recordBtn.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 0.7, thenDragTo: awayCoord)
            XCTAssertTrue(waitFor({ recordBtn.isHittable && !win.descendants(matching: .any)["toolbar-live-pill"].exists }, timeout: 5), app.debugDescription)
        }

        // Visual proof (Alex, 4 Dec): Item 9 empty-selection line + "Show Meetings" at 1120 (light & dark).
        for dark in [false, true] {
            let scheme = dark ? "dark" : "light"
            let emptyApp = try launchAcceptance("library", fixture: "main", size: "1120x720", dark: dark, extra: ["-ZirmetoFixtureActivity", "none", "-ZirmetoSidebarTransitionProbe", "YES"])
            defer { emptyApp.terminate() }
            let emptyWin = emptyApp.windows["zirmeto-library-window"]
            let firstMeeting = emptyWin.outlines.staticTexts.matching(
                NSPredicate(format: "identifier BEGINSWITH %@", "meeting-")
            ).firstMatch
            XCTAssertTrue(firstMeeting.waitForExistence(timeout: 20), emptyApp.debugDescription)
            XCTAssertTrue(waitFor({ firstMeeting.isHittable }, timeout: 5), emptyApp.debugDescription)
            firstMeeting.click()
            XCTAssertTrue(emptyWin.descendants(matching: .any)["meeting-page"].firstMatch.waitForExistence(timeout: 5), emptyApp.debugDescription)
            XCUIElement.perform(withKeyModifiers: .command) {
                firstMeeting.click()
            }
            let emptyText = emptyWin.staticTexts["meeting-empty-selection"].firstMatch
            if !emptyText.waitForExistence(timeout: 2) {
                let starred = emptyWin.descendants(matching: .any).matching(
                    NSPredicate(format: "label == %@", "Starred")
                ).firstMatch
                if starred.exists { starred.click() }
                if let row = emptyWin.outlines.staticTexts.matching(
                    NSPredicate(format: "identifier BEGINSWITH %@", "meeting-")
                ).allElementsBoundByIndex.first {
                    row.rightClick()
                    let unstar = emptyWin.menuItems["library-star"].firstMatch
                    if unstar.waitForExistence(timeout: 3) { unstar.click() }
                }
            }
            XCTAssertTrue(emptyText.waitForExistence(timeout: 5), emptyApp.debugDescription)
            XCTAssertTrue(waitFor({ emptyText.frame.width > 10 }, timeout: 5), emptyApp.debugDescription)
            _ = attachWindowScreenshot(emptyWin, name: "item9-empty-open-\(scheme)")
            let toggle = sidebarToggle(in: emptyWin)
            XCTAssertTrue(toggle.waitForExistence(timeout: 5), emptyApp.debugDescription)
            toggle.click()
            let showBtn = emptyWin.buttons["meeting-show-meetings"].firstMatch
            XCTAssertTrue(showBtn.waitForExistence(timeout: 5), emptyApp.debugDescription)
            _ = waitForTransitionState(in: emptyWin) { !$0.animating && $0.docked == "closed" }
            XCTAssertEqual(emptyText.frame.midX, showBtn.frame.midX, accuracy: 2.0, "Empty line and Show Meetings button must share centre X (\(scheme))")
            _ = attachWindowScreenshot(emptyWin, name: "item9-empty-closed-\(scheme)")
            showBtn.click()
            XCTAssertTrue(waitFor({ !showBtn.exists }, timeout: 5), "Show Meetings button must disappear when sidebar opens (\(scheme))")
            _ = waitForTransitionState(in: emptyWin) { !$0.animating && $0.docked == "open" }
            _ = attachWindowScreenshot(emptyWin, name: "item9-empty-reopened-\(scheme)")
        }

        XCTAssertTrue(failures.isEmpty, "[D-1199-step1-transitions] \(failures.joined(separator: "; "))")
    }
}
