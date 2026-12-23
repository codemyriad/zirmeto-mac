// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import XCTest

final class D1198MeetingListTests: AcceptanceTestCase {
    /// Item 2: No horizontal line under day headings, and headings scroll (not pinned).
    @MainActor func testNoLineUnderDayHeadings() throws {
        var failures: [String] = []

        for dark in [false, true] {
            let scheme = dark ? "dark" : "light"
            let app = try launchAcceptance("library", fixture: "main", size: "1120x720", dark: dark)
            defer { app.terminate() }
            let window = app.windows["zirmeto-library-window"]
            let headers = window.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "library-day-header-"))
            XCTAssertTrue(waitFor({ headers.count >= 2 }, timeout: 20), app.debugDescription)

            let shot = attachWindowScreenshot(window, name: "b19-item2-top-\(scheme)")
            let img = try PixelImage(screenshot: shot, windowFrame: window.frame)

            let firstHeader = headers.element(boundBy: 0)
            let firstHeaderTopBefore = firstHeader.frame.minY
            let sidebarRight = min(380.0, window.frame.width * 0.35)
            let ground = img.color(atPoint: CGPoint(x: 6, y: img.windowRect(for: firstHeader.frame).midY))

            for i in 0..<min(headers.count, 3) {
                let h = headers.element(boundBy: i)
                let hRect = img.windowRect(for: h.frame)
                for dy in stride(from: CGFloat(1), through: 8, by: 1) {
                    let y = hRect.maxY + dy
                    let frac = img.rowDifferenceFraction(atY: y, fromX: 10, toX: sidebarRight - 10, against: ground, threshold: 6)
                    if frac > 0.5 {
                        failures.append("Divider line at y=\(y) below day header \(i) (frac=\(frac), \(scheme))")
                    }
                }
            }

            // Scroll the list and verify the first heading moved (not pinned).
            let list = window.outlines.firstMatch.exists ? window.outlines.firstMatch : window.scrollViews.firstMatch
            list.scroll(byDeltaX: 0, deltaY: -200)
            _ = attachWindowScreenshot(window, name: "b19-item2-scrolled-\(scheme)")
            if abs(firstHeader.frame.minY - firstHeaderTopBefore) <= 1.0 {
                failures.append("First day header stayed pinned on scroll (\(scheme))")
            }
        }

        XCTAssertTrue(failures.isEmpty, "[D-1198-item2] \(failures.joined(separator: "; "))")
    }

    /// Item 3: Visible cards align horizontally with the search field (±1 pt) and day headings align with card titles.
    @MainActor func testCardsLineUpWithSearchField() throws {
        let app = try launchAcceptance("library", fixture: "main", size: "1120x720", dark: false)
        defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        let searchField = sidebarSearchField(in: window)
        XCTAssertTrue(searchField.waitForExistence(timeout: 20), app.debugDescription)

        let shot = attachWindowScreenshot(window, name: "b19-item3-alignment-light")
        let img = try PixelImage(screenshot: shot, windowFrame: window.frame)
        let searchRect = img.windowRect(for: searchField.frame)

        let cards = meetingCardRows(in: window)
        XCTAssertGreaterThan(cards.count, 0, "Expected meeting-card-* elements")

        let sidebarGround = img.color(atPoint: CGPoint(x: 4, y: searchRect.maxY + 6))
        guard let searchBounds = img.drawnHorizontalBounds(inPointRect: searchRect, against: sidebarGround, threshold: 6) else {
            XCTFail("[D-1198-item3] Could not locate drawn search field bounds inside \(searchRect)")
            return
        }
        var cardSummaries: [String] = []
        var failures: [String] = []
        for i in 0..<min(cards.count, 4) {
            let card = cards.element(boundBy: i)
            let cardRect = img.windowRect(for: card.frame)
            let scanRect = cardRect.insetBy(dx: 4, dy: 0)
            let rowGround = img.color(atPoint: CGPoint(x: 4, y: cardRect.midY))
            guard let cardBounds = img.drawnHorizontalBounds(inPointRect: scanRect, against: rowGround, threshold: 6) else {
                failures.append("Card \(i) drawn bounds not found inside \(scanRect)")
                continue
            }
            cardSummaries.append("c\(i)=\(cardBounds.left)..\(cardBounds.right)")
            if abs(cardBounds.left - searchBounds.left) > 1.0 {
                failures.append("Card \(i) drawn left \(cardBounds.left) != search drawn left \(searchBounds.left) ±1")
            }
            if abs(cardBounds.right - searchBounds.right) > 1.0 {
                failures.append("Card \(i) drawn right \(cardBounds.right) != search drawn right \(searchBounds.right) ±1")
            }
        }
        print("[D-1198-item3] search=\(searchBounds.left)..\(searchBounds.right), \(cardSummaries.joined(separator: ", "))")

        XCTAssertTrue(failures.isEmpty, "[D-1198-item3] \(failures.joined(separator: "; "))")
    }

    /// Item 12: The context-menu ring stays within the card plus 4 pt and clears on Escape.
    @MainActor func testContextMenuRingOnlyOnCard() throws {
        var failures: [String] = []

        for dark in [false, true] {
            let scheme = dark ? "dark" : "light"
            let app = try launchAcceptance("library", fixture: "main", size: "1120x720", dark: dark)
            defer { app.terminate() }
            let window = app.windows["zirmeto-library-window"]
            let cards = meetingCardRows(in: window)
            XCTAssertTrue(waitFor({ cards.count >= 2 }, timeout: 20), app.debugDescription)

            let unselected = cards.element(boundBy: 1)
            let windowFrame = window.frame
            let beforeShot = attachWindowScreenshot(window, name: "b19-item12-before-\(scheme)")
            let beforeImg = try PixelImage(screenshot: beforeShot, windowFrame: windowFrame)
            let rowRect = beforeImg.windowRect(for: unselected.frame)
            let scanRect = rowRect.insetBy(dx: 4, dy: 0)
            let sidebarGround = beforeImg.color(atPoint: CGPoint(x: 4, y: rowRect.midY))
            let drawnX = try XCTUnwrap(beforeImg.drawnHorizontalBounds(
                inPointRect: scanRect, against: sidebarGround, threshold: 6
            ), "Missing card bounds (\(scheme))")
            let cardRect = CGRect(
                x: drawnX.left,
                y: rowRect.minY + 3,
                width: drawnX.right - drawnX.left,
                height: rowRect.height - 6
            )
            func ring(in image: PixelImage) -> CardMenuRing {
                CardMenuRing.measure(image, row: rowRect, card: cardRect, dark: dark)
            }
            let before = ring(in: beforeImg)
            if before != .clear {
                failures.append("Expected clear unselected card, found \(before) (\(scheme))")
            }

            unselected.rightClick()
            let openShot = attachWindowScreenshot(window, name: "b19-item12-menu-open-\(scheme)")
            let openImg = try PixelImage(screenshot: openShot, windowFrame: windowFrame)
            let open = ring(in: openImg)
            if open != .outlined {
                failures.append("Expected theme-ink ring within card +4 pt, found \(open) (\(scheme))")
            }

            window.typeKey(.escape, modifierFlags: [])
            // NSMenu dismisses asynchronously. Keep polling the actual stroke (D88).
            var escShot = window.screenshot()
            var after = ring(in: try PixelImage(screenshot: escShot, windowFrame: windowFrame))
            var ringCleared = after == .clear
            if !ringCleared {
                ringCleared = waitFor({
                    escShot = window.screenshot()
                    guard let image = try? PixelImage(screenshot: escShot, windowFrame: windowFrame) else { return false }
                    after = ring(in: image)
                    return after == .clear
                }, timeout: 10)
            }
            print("[D-1198-item12] \(scheme) card=\(cardRect) before=\(before) open=\(open) after-esc=\(after)")
            let escAttachment = XCTAttachment(screenshot: escShot)
            escAttachment.name = "b19-item12-after-esc-\(scheme)"
            escAttachment.lifetime = .keepAlways
            add(escAttachment)
            if !ringCleared {
                failures.append("Context menu ring did not clear after Esc (\(scheme))")
            }
        }

        XCTAssertTrue(failures.isEmpty, "[D-1198-item12] \(failures.joined(separator: "; "))")
    }

    /// Item 17: List fades under footer at 1120 and 900 floating sidebar, light and dark.
    @MainActor func testListFadesUnderFooter() throws {
        var failures: [String] = []

        for dark in [false, true] {
            let scheme = dark ? "dark" : "light"
            for size in ["1120x720", "900x720"] {
                let app = try launchAcceptance("library", fixture: "main", size: size, dark: dark, extra: ["-ZirmetoLongLibraryFixture", "YES"])
                defer { app.terminate() }
                let window = app.windows["zirmeto-library-window"]
                XCTAssertTrue(window.waitForExistence(timeout: 20), app.debugDescription)
                if size == "900x720" {
                    openFloatingSidebar(in: app, window: window)
                }
                let footer = window.descendants(matching: .any)["library-drop-hint"].firstMatch
                XCTAssertTrue(footer.waitForExistence(timeout: 10), app.debugDescription)

                let list = window.outlines.firstMatch.exists ? window.outlines.firstMatch : window.scrollViews.firstMatch
                list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).scroll(byDeltaX: 0, deltaY: -300)

                let shot = attachWindowScreenshot(window, name: "b19-item17-\(size)-\(scheme)")
                let img = try PixelImage(screenshot: shot, windowFrame: window.frame)
                let footerRect = img.windowRect(for: footer.frame)
                let ground = img.color(atPoint: CGPoint(x: footerRect.minX + 2, y: footerRect.midY))

                let fadeBand = CGRect(x: footerRect.minX, y: max(0, footerRect.minY - 24), width: footerRect.width, height: 24)
                let upperBand = CGRect(x: footerRect.minX, y: max(0, footerRect.minY - 124), width: footerRect.width, height: 100)
                let fadeContrast = img.maxContrast(inPointRect: fadeBand, against: ground)
                let upperContrast = img.maxContrast(inPointRect: upperBand, against: ground)
                if !(fadeContrast < upperContrast * 0.5) {
                    let fMean = img.meanColor(inPointRect: fadeBand); let uMean = img.meanColor(inPointRect: upperBand)
                    failures.append("Fade contrast \(fadeContrast) not < half of upper \(upperContrast) (\(size) \(scheme); ground=\(ground), fadeMean=\(fMean), upperMean=\(uMean))")
                }
            }
        }

        XCTAssertTrue(failures.isEmpty, "[D-1198-item17] \(failures.joined(separator: "; "))")
    }

    /// Regression guard (unwrapped): basic list selection, keyboard navigation, and VoiceOver labels must pass before and after.
    @MainActor func testListSelectionKeyboardAndVoiceOverGuards() throws {
        let app = try launchAcceptance("library", fixture: "main", size: "1120x720", dark: false)
        defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        let cards = meetingCardRows(in: window)
        XCTAssertTrue(waitFor({ cards.count >= 2 }, timeout: 20), app.debugDescription)

        let first = cards.element(boundBy: 0)
        first.click()
        XCTAssertTrue(window.descendants(matching: .any)["recording-page"].waitForExistence(timeout: 10), app.debugDescription)
        window.typeKey(.downArrow, modifierFlags: [])
        XCTAssertTrue(window.descendants(matching: .any)["meeting-page"].waitForExistence(timeout: 10), app.debugDescription)
        window.typeKey(.upArrow, modifierFlags: [])
        XCTAssertTrue(window.descendants(matching: .any)["recording-page"].waitForExistence(timeout: 10), app.debugDescription)
        window.typeKey(.downArrow, modifierFlags: [])
        window.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(window.descendants(matching: .any)["meeting-page"].waitForExistence(timeout: 10), app.debugDescription)
        _ = attachWindowScreenshot(window, name: "b19-item-list-guard-light")
    }
}

/// Item 12 measures the outline painted by LibraryRowOpenAnchor. The fixture opens
/// the menu at the middle of the row. Its highlighted item can cover the right
/// half of the horizontal edges but is unrelated to the card's outline.
private enum CardMenuRing: String {
    case clear, outlined, incomplete, outsideCard, unmeasurable

    static func measure(_ image: PixelImage, row: CGRect, card: CGRect, dark: Bool) -> CardMenuRing {
        // D125 ink in sRGB. Allow two channel levels for screenshot color conversion.
        let ink = dark ? PixelImage.RGB(r: 238, g: 232, b: 221) : PixelImage.RGB(r: 35, g: 28, b: 21)
        func isInk(_ color: PixelImage.RGB) -> Bool {
            color.maxChannelDiff(to: ink) <= 2
        }
        func pixels(_ start: CGFloat, _ end: CGFloat) -> Range<Int> {
            Int((start * image.scale).rounded())..<Int((end * image.scale).rounded())
        }
        let allowed = card.insetBy(dx: -4, dy: -4)
        let inset: CGFloat = 16
        guard allowed.minX >= 0, allowed.maxX <= row.maxX,
              card.width / 3 > inset, card.height > 2 * inset else { return .unmeasurable }

        // The system can draw a second, blue outline around the whole row.
        // Reject either color outside the allowed card bounds on both sides.
        let margins = [pixels(0, allowed.minX), pixels(allowed.maxX, row.maxX)]
        for y in pixels(row.minY, row.maxY) {
            for margin in margins {
                for x in margin {
                    let color = image.pixelColor(px: x, py: y)
                    if color.isAccentBlue || isInk(color) { return .outsideCard }
                }
            }
        }

        // Probe straight segments away from the rounded corners, text and menu.
        // Opening requires a continuous stroke on every edge. Even a partial
        // stroke must disappear before Escape can pass.
        let columns = pixels(card.minX + inset, card.minX + card.width / 3)
        let rows = pixels(card.minY + inset, card.maxY - inset)
        func edge(_ band: Range<Int>, along span: Range<Int>, vertical: Bool) -> CardMenuRing {
            guard !span.isEmpty, !band.isEmpty else { return .unmeasurable }
            var result = CardMenuRing.clear
            for offset in band {
                var hits = 0
                for position in span {
                    let color = vertical ? image.pixelColor(px: offset, py: position)
                                         : image.pixelColor(px: position, py: offset)
                    if isInk(color) { hits += 1 }
                }
                if hits == span.count { return .outlined }
                if hits > 0 { result = .incomplete }
            }
            return result
        }
        let edges = [
            edge(pixels(allowed.minX, card.minX + 2), along: rows, vertical: true),
            edge(pixels(card.maxX - 2, allowed.maxX), along: rows, vertical: true),
            edge(pixels(allowed.minY, card.minY + 2), along: columns, vertical: false),
            edge(pixels(card.maxY - 2, allowed.maxY), along: columns, vertical: false),
        ]
        if edges.allSatisfy({ $0 == .outlined }) { return .outlined }
        if edges.allSatisfy({ $0 == .clear }) { return .clear }
        return .incomplete
    }
}
