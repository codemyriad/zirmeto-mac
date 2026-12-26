// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ApplicationServices
import XCTest

final class LibraryBoards: XCTestCase {
    @MainActor func testPhase2VoicesQuestionAndRememberPreference() throws {
        // D-1662 / D-1666: saved-voice recognition is default-on with no separate
        // opt-in modal sheet; opting out in Settings persists across relaunch.
        let identity = UUID().uuidString
        let args = ["-ZirmetoSettingsID",identity,"-ZirmetoAskVoices","YES"]
        let empty = try launch("first-run",fixture:"empty",extra:args); defer { empty.terminate() }
        XCTAssertTrue(empty.windows["zirmeto-library-window"].buttons["first-run-record"].waitForExistence(timeout:20))
        XCTAssertFalse(empty.buttons["voices-question-enable"].exists,"Never ask on first launch")
        empty.terminate()

        let app = try launch("voices-question",fixture:"main",extra:args); defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        let readable = NSPredicate { _,_ in
            window.buttons["meeting-find-button"].firstMatch.exists &&
            window.buttons["meeting-find-button"].firstMatch.isEnabled &&
            window.buttons["meeting-find-button"].firstMatch.isHittable
        }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:readable,object:nil)],timeout:20),.completed,app.debugDescription)
        XCTAssertFalse(window.sheets.buttons["voices-question-enable"].exists,"D-1666 retires the second opt-in modal sheet")
        XCTAssertFalse(window.sheets.buttons["voices-question-not-now"].exists)
        capture(window,name:"voices-question")
        app.terminate()

        let reopened = try launch("settings-transcription",fixture:"main",extra:args); defer { reopened.terminate() }
        let settings = reopened.windows["zirmeto-settings-window"]
        let toggle = settings.descendants(matching:.any).matching(identifier:"settings-remember-voices").matching(NSPredicate(format:"value != nil")).firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout:20),reopened.debugDescription)
        XCTAssertEqual(String(describing:try XCTUnwrap(toggle.value)),"1","Saved-voice recognition defaults to on")
        if !toggle.isHittable { settings.scrollViews.firstMatch.scroll(byDeltaX:0,deltaY:-400) }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:NSPredicate(format:"hittable == true"),object:toggle)],timeout:5),.completed)
        capture(settings,name:"qa-remember-voices")
        toggle.click()
        let disabled = NSPredicate { _,_ in String(describing:toggle.value ?? "") == "0" }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:disabled,object:nil)],timeout:5),.completed)
        reopened.terminate()

        let persisted = try launch("settings-transcription",fixture:"main",extra:args); defer { persisted.terminate() }
        let saved = persisted.windows["zirmeto-settings-window"].descendants(matching:.any).matching(identifier:"settings-remember-voices").matching(NSPredicate(format:"value != nil")).firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout:20),persisted.debugDescription)
        XCTAssertEqual(String(describing:try XCTUnwrap(saved.value)),"0","Opt-out persists across relaunch")
        persisted.terminate()
    }
    @MainActor func testPhase2SavedVoicesRowsAndMenuActions() throws {
        let app = try launch("settings-voices",fixture:"main",extra:["-ZirmetoSettingsID",UUID().uuidString,"-ZirmetoSavedVoicesFixture","YES"])
        defer { app.terminate() }
        let window = app.windows["zirmeto-settings-window"]
        let options = window.descendants(matching:.any).matching(NSPredicate(format:"label == %@","Options for Marta")).firstMatch
        XCTAssertTrue(window.descendants(matching:.any)["saved-voices-ready"].waitForExistence(timeout:20),app.debugDescription)
        XCTAssertTrue(options.waitForExistence(timeout:20),app.debugDescription)
        XCTAssertTrue(window.staticTexts["1 voice needs naming again"].exists)
        XCTAssertTrue(window.staticTexts["Needs naming again"].exists)
        XCTAssertTrue(window.buttons["saved-voices-add"].exists)
        capture(window,name:"settings-voices")
        options.click()
        XCTAssertTrue(options.menuItems["Play a sample"].waitForExistence(timeout:5),app.debugDescription)
        XCTAssertTrue(options.menuItems["Rename…"].exists)
        XCTAssertTrue(options.menuItems["Forget…"].exists)
        capture(window,name:"settings-voices-menu")
        // A native menu can extend beyond its parent window's screenshot bounds.
        capture(options.menus.firstMatch,name:"qa-saved-voices-menu-popup")
        XCTAssertTrue(options.menuItems["Play a sample"].isEnabled)
        options.menuItems["Play a sample"].click()
        let stopSample = window.buttons["Stop sample of Marta"]
        XCTAssertTrue(stopSample.waitForExistence(timeout:5),app.debugDescription);stopSample.click()
        options.click();options.menuItems["Rename…"].click()
        let field = window.sheets.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout:5));field.click();field.typeKey("a",modifierFlags:.command);field.typeText("Marta renamed")
        window.sheets.buttons["Save"].click()
        let renamed = window.descendants(matching:.any).matching(NSPredicate(format:"label == %@","Options for Marta renamed")).firstMatch
        XCTAssertTrue(renamed.waitForExistence(timeout:10),app.debugDescription)
        renamed.click();renamed.menuItems["Forget…"].click()
        let confirm = window.sheets.buttons["Forget"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout:5),app.debugDescription);confirm.click()
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:NSPredicate(format:"exists == false"),object:renamed)],timeout:10),.completed)
        let everyone = window.buttons["saved-voices-forget-everyone"]
        if !everyone.isHittable { window.scrollViews.firstMatch.scroll(byDeltaX:0,deltaY:-400) }
        XCTAssertTrue(everyone.isHittable);everyone.click()
        let confirmAll = window.sheets.buttons["Forget everyone"].firstMatch
        XCTAssertTrue(confirmAll.waitForExistence(timeout:5),app.debugDescription);confirmAll.click()
        XCTAssertTrue(window.staticTexts["saved-voices-empty"].waitForExistence(timeout:10),app.debugDescription)
        XCTAssertTrue(window.buttons["saved-voices-add"].exists)
        XCTAssertTrue(window.descendants(matching:.any)["saved-voices-footnote"].exists)
        capture(window,name:"settings-voices-empty")
    }
    @MainActor func testPhase2BrowserReadyState() throws {
        let app = try launch("settings-browser",fixture:"empty",extra:["-ZirmetoSettingsID",UUID().uuidString])
        defer { app.terminate() }
        let window = app.windows["zirmeto-settings-window"]
        let add = window.buttons["browser-add"]
        XCTAssertTrue(add.waitForExistence(timeout:20),app.debugDescription)
        XCTAssertTrue(add.isEnabled)
        XCTAssertEqual(add.label,"Add from Zirmeto")
        XCTAssertTrue(text("Not set up",in:window))
        capture(window,name:"settings-browser")
    }
    @MainActor func testPhase2BrowserPublicStoreListingState() throws {
        let app = try launch("settings-browser",fixture:"empty",extra:["-ZirmetoSettingsID",UUID().uuidString,"-ZirmetoStoreListingPublic","YES"])
        defer { app.terminate() }
        let window = app.windows["zirmeto-settings-window"]
        let add = window.buttons["browser-add"]
        XCTAssertTrue(add.waitForExistence(timeout:20),app.debugDescription)
        XCTAssertTrue(add.isEnabled)
        XCTAssertEqual(add.label,"Add to Chrome")
        XCTAssertTrue(text("Not set up",in:window))
    }
    @MainActor func testPhase2AboutAndLocalLicences() throws {
        let app = try launch("about",fixture:"empty",extra:["-ZirmetoSettingsID",UUID().uuidString])
        defer { app.terminate() }
        let about = app.descendants(matching:.any).matching(identifier:"zirmeto-about-window").firstMatch
        XCTAssertTrue(about.waitForExistence(timeout:20),app.debugDescription)
        let licences = about.descendants(matching:.any).matching(identifier:"about-licences").firstMatch
        XCTAssertTrue(licences.waitForExistence(timeout:5),about.debugDescription)
        let help = about.descendants(matching:.any).matching(identifier:"about-help").firstMatch
        let reportProblem = about.descendants(matching:.any).matching(identifier:"about-report-problem").firstMatch
        let privacy = about.descendants(matching:.any).matching(identifier:"about-privacy").firstMatch
        let sourceCode = about.descendants(matching:.any).matching(identifier:"about-source-code").firstMatch
        XCTAssertTrue(help.exists)
        XCTAssertTrue(reportProblem.exists)
        XCTAssertTrue(privacy.exists)
        XCTAssertTrue(sourceCode.exists)
        XCTAssertEqual(visibleText(reportProblem),"Report a problem")
        XCTAssertLessThan(help.frame.maxX,reportProblem.frame.minX,"Report a problem sits after Help")
        XCTAssertLessThan(reportProblem.frame.maxX,privacy.frame.minX,"Report a problem sits before Privacy")
        XCTAssertGreaterThan(licences.frame.minY,reportProblem.frame.maxY,"Licences and Source code sit on the second line")
        XCTAssertLessThan(licences.frame.maxX,sourceCode.frame.minX,"Source code sits after Licences")
        capture(about,name:"about")
        licences.click()
        XCTAssertTrue(about.sheets.firstMatch.waitForExistence(timeout:5),about.debugDescription)
        XCTAssertTrue(about.sheets.firstMatch.buttons["Close"].waitForExistence(timeout:5),about.debugDescription)
        about.sheets.firstMatch.buttons["Close"].click()
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:NSPredicate(format:"exists == false"),object:about.sheets.firstMatch)],timeout:5),.completed)
    }

    @MainActor func testStarsPersistAndSearchCarriesLibraryChoiceThenResetsOtherFilters() throws {
        let defaultsID = UUID().uuidString
        let app = try launch("library",fixture:"main",extra:["-ZirmetoDefaultsID",defaultsID])
        defer { app.terminate() }
        var window = app.windows["zirmeto-library-window"]
        XCTAssertTrue(window.buttons["meeting-star"].firstMatch.waitForExistence(timeout:20),app.debugDescription)
        window.buttons["meeting-star"].firstMatch.click()
        let filters = window.descendants(matching:.any)["library-filters"]
        XCTAssertTrue(filters.exists,app.debugDescription)
        filters.radioButtons["Starred"].click()
        XCTAssertFalse(window.staticTexts["library-starred-empty"].exists)
        capture(window,name:"library-starred")
        app.terminate()
        let relaunched = try launch("library",fixture:"main",extra:["-ZirmetoDefaultsID",defaultsID])
        defer { relaunched.terminate() }
        window = relaunched.windows["zirmeto-library-window"]
        let starredChoice = window.descendants(matching:.any)["library-filters"].radioButtons["Starred"]
        XCTAssertTrue(starredChoice.waitForExistence(timeout:20),relaunched.debugDescription)
        XCTAssertTrue(selected(starredChoice),starredChoice.debugDescription)
        let activeSearch = sidebarSearchField(in: window)
        XCTAssertTrue(activeSearch.waitForExistence(timeout:5),relaunched.debugDescription)
        activeSearch.click()
        activeSearch.typeText("budget")
        let starred = window.buttons["search-starred"]
        XCTAssertTrue(starred.waitForExistence(timeout:5),relaunched.debugDescription)
        XCTAssertTrue(selected(starred))
        window.descendants(matching:.any).matching(identifier:"search-date").firstMatch.click()
        XCTAssertTrue(relaunched.menuItems["This year"].exists); relaunched.menuItems["This year"].click()
        let count = window.staticTexts["search-count"]
        let ready = NSPredicate { _,_ in self.visibleText(count) == "2 places in 1 meeting" }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:ready,object:nil)],timeout:10),.completed)
        let firstHit = window.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@","search-hit-")).firstMatch
        XCTAssertTrue(firstHit.waitForExistence(timeout:5),relaunched.debugDescription)
        firstHit.click()
        XCTAssertTrue(window.buttons["search-play"].waitForExistence(timeout:5),relaunched.debugDescription)
        capture(window,name:"search-starred")
        relaunched.typeKey(.escape,modifierFlags:[])
        XCTAssertTrue(window.descendants(matching:.any)["library-filters"].waitForExistence(timeout:5),"Escape closes Search before reopening it")
        XCTAssertTrue(activeSearch.waitForExistence(timeout:5),relaunched.debugDescription)
        activeSearch.click()
        activeSearch.typeText("b")
        XCTAssertTrue(window.buttons["search-starred"].waitForExistence(timeout:5))
        XCTAssertTrue(selected(window.buttons["search-starred"]))
        let dateChoice = window.popUpButtons["search-date"]
        XCTAssertEqual(dateChoice.title,"Any date",dateChoice.debugDescription)
        relaunched.typeKey(.escape,modifierFlags:[])
        let row = window.outlines.staticTexts.matching(NSPredicate(format:"identifier BEGINSWITH %@","meeting-")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout:5)); row.rightClick()
        let unstar = window.menuItems["library-star"]
        XCTAssertTrue(unstar.waitForExistence(timeout:5),relaunched.debugDescription); unstar.click()
        XCTAssertTrue(window.staticTexts["library-starred-empty"].waitForExistence(timeout:5),relaunched.debugDescription)
        relaunched.terminate()
        let empty = try launch("library",fixture:"main",extra:["-ZirmetoDefaultsID",defaultsID])
        defer { empty.terminate() }
        let emptyWindow = empty.windows["zirmeto-library-window"]
        XCTAssertTrue(emptyWindow.staticTexts["library-starred-empty"].waitForExistence(timeout:20),empty.debugDescription)
        XCTAssertTrue(emptyWindow.staticTexts["meeting-empty-selection"].waitForExistence(timeout:5),"Refresh cannot select an unstarred meeting behind an empty Starred list")
    }

    /// D-963: both Stop routes preserve the meeting and expose Resume after the
    /// asynchronous metadata commit. Retained partial words are not a live draft.
    @MainActor func testActiveTranscribingStatusDetailsAndStopKeepsProgress() throws {
        for usePopover in [false,true] {
            let app = try launch("library",fixture:"main",extra:["--fixture-library-rename","-ZirmetoRenameID",UUID().uuidString])
            defer { app.terminate() }
            let window = app.windows["zirmeto-library-window"]
            let client = window.outlines.staticTexts.matching(identifier:"meeting-Recording-a0000000-0000-4000-8000-000000000002").firstMatch
            XCTAssertTrue(client.waitForExistence(timeout:20),app.debugDescription)
            client.click()
            XCTAssertTrue(window.descendants(matching:.any)["meeting-transcribing"].waitForExistence(timeout:5))
            XCTAssertTrue(window.buttons["speaker-name-marta"].exists,"Active transcription exposes published speakers for renaming (D130)")
            let status = window.staticTexts["transcribing-status"]
            XCTAssertTrue(status.waitForExistence(timeout:10),app.debugDescription)
            XCTAssertEqual(visibleText(status),"Transcribing · about 4 min left")
            XCTAssertEqual(window.buttons["meeting-stop-transcription"].firstMatch.label,"Stop")
            XCTAssertTrue(window.buttons["meeting-play"].isEnabled)
            XCTAssertTrue(window.buttons["meeting-find-button"].firstMatch.isHittable)
            XCTAssertGreaterThan(window.descendants(matching:.any).matching(NSPredicate(format:"identifier BEGINSWITH %@","meeting-turn-")).count,0,"Active transcription keeps showing partial transcript turns")
            if !usePopover { capture(window,name:"transcribing") }
            window.buttons["transcribing-details"].click()
            let stop = app.buttons["transcribing-stop-keep-progress"]
            XCTAssertTrue(stop.waitForExistence(timeout:5),app.debugDescription)
            let popover = app.descendants(matching:.any)["transcribing-details-popover"]
            XCTAssertTrue(window.frame.contains(popover.frame),"Details fit inside the window: \(popover.frame)")
            for (id,label) in [("audioDone","Audio done"),("timeLeft","Time left"),("wordsSoFar","Words so far"),("batteryAtFinish","Battery at finish")] {
                let metric = app.descendants(matching:.any).matching(identifier:"transcribing.stat." + id).firstMatch
                XCTAssertTrue(metric.exists,label)
                XCTAssertTrue(visibleText(metric).contains(label),metric.debugDescription)
            }
            for label in ["Reading","Preparing","Words","Speakers & matching","Saving"] {
                XCTAssertTrue(app.staticTexts[label].exists,label)
            }
            if !usePopover { capture(window,name:"transcribing-details") }
            if usePopover { stop.click() }
            else {
                app.typeKey(.escape,modifierFlags:[])
                window.buttons["meeting-stop-transcription"].firstMatch.click()
            }
            let resume = window.buttons["meeting-write-down"].firstMatch
            XCTAssertTrue(resume.waitForExistence(timeout:10),app.debugDescription)
            XCTAssertEqual(resume.label,"Resume")
            XCTAssertTrue(window.staticTexts["transcript-stopped-partial"].exists,app.debugDescription)
            XCTAssertFalse(status.exists)
            XCTAssertTrue(window.buttons["meeting-play"].isEnabled)
            app.terminate()
        }
    }
    @MainActor func testFrenchLibraryAndFirstRunFitAtBoardSize() throws {
        let app=try launch("library",fixture:"main",language:"fr",locale:"fr_FR")
        defer {if app.state != .notRunning {app.terminate()}}
        let window=app.windows["zirmeto-library-window"]
        let findButton=window.buttons["meeting-find-button"].firstMatch
        XCTAssertTrue(findButton.waitForExistence(timeout:20),app.debugDescription)
        XCTAssertEqual(findButton.label,"Rechercher dans cette réunion")
        XCTAssertFalse(window.buttons["preview-read-transcript"].exists,"Selection opens the page in one step")
        XCTAssertFalse(window.staticTexts["library-toolbar-title"].exists,"The detail toolbar has no Library title")
        let export=window.buttons["meeting-export"].firstMatch
        XCTAssertEqual(export.label,"Exporter…")
        for control in [findButton,export] {
            XCTAssertTrue(control.isHittable,app.debugDescription)
            XCTAssertTrue(window.frame.contains(control.frame),"French action remains inside the window")
        }
        XCTAssertTrue(hasWindowTitle("Budget review", in: window), "Stored meeting names remain verbatim")
        capture(window,name:"library-fr");app.terminate()
        let first=try launch("first-run",fixture:"empty",language:"fr",locale:"fr_FR")
        defer {first.terminate()}
        let empty=first.windows["zirmeto-library-window"],record=empty.buttons["first-run-record"]
        XCTAssertTrue(record.waitForExistence(timeout:20),first.debugDescription)
        XCTAssertEqual(record.label,"Enregistrer")
        XCTAssertEqual(empty.staticTexts["first-run-hero-title"].label,"Chaque mot transcrit.",first.debugDescription)
        XCTAssertEqual(empty.staticTexts["first-run-hero-subtitle"].label,"Ici même, sur cet ordinateur.",first.debugDescription)
        capture(empty,name:"first-run-fr")
        record.click()
        let start=empty.sheets.buttons["record-first-start"]
        XCTAssertTrue(start.waitForExistence(timeout:10),first.debugDescription)
        XCTAssertEqual(start.label,"Commencer l’enregistrement")
        XCTAssertTrue(empty.sheets.firstMatch.frame.contains(start.frame),"Long French primary action fits its sheet")
        let intrinsic=(start.label as NSString).size(withAttributes:[.font:NSFont.systemFont(ofSize:13,weight:.semibold)]).width
        XCTAssertGreaterThanOrEqual(start.frame.width,intrinsic)
        capture(empty,name:"record-first-fr")
    }
    @MainActor func testFrenchLibraryPhrasesWithAmericanRegionalSettings() throws {
        let app=try launch("library",fixture:"main",language:"fr",locale:"en_US")
        defer {if app.state != .notRunning {app.terminate()}}
        let window=app.windows["zirmeto-library-window"]
        XCTAssertTrue(window.buttons["meeting-find-button"].firstMatch.waitForExistence(timeout:20),app.debugDescription)
        let header=window.descendants(matching:.any).matching(identifier:"library-day-header-Recording-a0000000-0000-4000-8000-000000000003").firstMatch
        let today=NSPredicate {_,_ in header.exists && self.visibleText(header)=="Aujourd’hui"}
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:today,object:nil)],timeout:10),.completed,"French Today header with US region: "+app.debugDescription)
        // The outline's narrow status capsule truncates its AX value along with
        // the drawn text. Inspect the complete phrase in the selected meeting status.
        let client=window.outlines.staticTexts.matching(identifier:"meeting-Recording-a0000000-0000-4000-8000-000000000002").firstMatch
        XCTAssertTrue(client.waitForExistence(timeout:10),app.debugDescription);client.click()
        // Select the status text rather than the spinner in the shared status row.
        let eta=window.staticTexts["transcribing-status"]
        let etaReady=NSPredicate {_,_ in eta.exists && self.visibleText(eta)=="Transcription · environ 4 min restantes"}
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:etaReady,object:nil)],timeout:10),.completed,"French ETA in the selected meeting: "+app.debugDescription)
    }
    @MainActor func testFrenchSearchCountWithAmericanRegionalSettings() throws {
        // A separate test must still exercise Search if a Library check fails.
        let search=try launch("search",fixture:"main",language:"fr",locale:"en_US")
        defer {search.terminate()}
        let count=search.windows["zirmeto-library-window"].staticTexts["search-count"]
        let ready=NSPredicate {_,_ in count.exists && self.visibleText(count)=="4 occurrences dans 3 réunions"}
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:ready,object:nil)],timeout:20),.completed,"French Search count with US region: "+search.debugDescription)
    }
    @MainActor func testMoveToTrashMenusAndFirstRun() throws {
        let extra = ["--fixture-library-recording","-ZirmetoCaptureID",UUID().uuidString]
        let app = try launch("first-run",fixture:"empty",extra:extra); defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        XCTAssertTrue(window.buttons["first-run-record"].waitForExistence(timeout:20))
        window.buttons["first-run-record"].click()
        window.sheets.buttons["record-first-start"].click()
        XCTAssertTrue(window.buttons["recording-stop"].waitForExistence(timeout:10))
        app.menuBars.menuBarItems["File"].click()
        XCTAssertFalse(app.menuItems["Move to Trash"].isEnabled,"Recording cannot be trashed")
        XCTAssertFalse(app.menuItems["Recently Deleted"].exists)
        app.typeKey(.escape,modifierFlags:[])
        window.buttons["recording-stop"].click()
        XCTAssertTrue(window.buttons["meeting-play"].waitForExistence(timeout:10))
        let row = window.descendants(matching:.any).matching(NSPredicate(format:"identifier BEGINSWITH %@","meeting-Recording-")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout:10),app.debugDescription)
        row.rightClick()
        XCTAssertTrue(app.menuItems["Export…"].exists)
        XCTAssertTrue(window.menuItems["move-to-trash"].isEnabled)
        XCTAssertEqual(window.menuItems["move-to-trash"].title,"Move to Trash")
        capture(window,name:"trash")
        app.typeKey(.escape,modifierFlags:[])
        row.click()
        app.typeKey(XCUIKeyboardKey(rawValue:"\u{F70D}"),modifierFlags:.shift)
        XCTAssertTrue(app.menuItems["library-keyboard-trash"].waitForExistence(timeout:5),"Shift-F10 opens the selected row menu")
        XCTAssertTrue(app.menuItems["library-keyboard-trash"].isEnabled)
        XCTAssertEqual(app.menuItems["library-keyboard-trash"].title,"Move to Trash")
        app.typeKey(.escape,modifierFlags:[])
        app.typeKey(.delete,modifierFlags:.command)
        XCTAssertTrue(window.buttons["first-run-record"].waitForExistence(timeout:10),app.debugDescription)
        XCTAssertFalse(window.sheets.firstMatch.exists,"No confirmation")
        capture(window,name:"trash-after")
        app.typeKey("z", modifierFlags: .command)
        XCTAssertTrue(window.buttons["meeting-play"].waitForExistence(timeout: 10), app.debugDescription)
        capture(window, name: "qa-trash-undo")
    }
    /// D52.3a: Recording details opens from the meeting's More menu and closes again.
    @MainActor func testRecordingDetailsFromTheMoreMenu() throws {
        let app = try launch("meeting",fixture:"main"); defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        XCTAssertTrue(window.buttons["meeting-trash"].firstMatch.waitForExistence(timeout:20),app.debugDescription)
        app.menuBars.menuBarItems["File"].click()
        let item = app.menuItems["Recording details…"]
        XCTAssertTrue(item.waitForExistence(timeout:5),app.debugDescription)
        XCTAssertTrue(item.isEnabled)
        XCTAssertTrue(app.menuItems["Move to Trash"].exists)
        item.click()
        let sheet = window.sheets.firstMatch
        XCTAssertTrue(sheet.descendants(matching:.any)["recording-details-sheet"].waitForExistence(timeout:10),app.debugDescription)
        let loaded = NSPredicate { _,_ in
            sheet.staticTexts["recording-details-source-0"].exists || sheet.staticTexts["recording-details-sources-empty"].exists
        }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:loaded,object:nil)],timeout:10),.completed,"Sources render after the files are read")
        XCTAssertFalse(sheet.staticTexts["recording-details-end"].exists,"Unknown end is omitted (D-1172 §7)")
        XCTAssertTrue(sheet.staticTexts["Recording details"].exists)
        capture(window,name:"recording-details")
        sheet.buttons["recording-details-close"].click()
        let closed = NSPredicate { _,_ in !sheet.exists }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:closed,object:nil)],timeout:10),.completed)
    }
    /// codex #105: a call with many sources scrolls inside the sheet; How it ended and
    /// Done stay reachable and Done never leaves the sheet.
    @MainActor func testRecordingDetailsScrollsManySources() throws {
        let app = try launch("library",fixture:"main",extra:["--fixture-library-rename","--fixture-library-many-sources","-ZirmetoRenameID",UUID().uuidString])
        defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        let budget = window.outlines.staticTexts.matching(NSPredicate(format:"value == %@ OR label == %@","Budget review","Budget review")).firstMatch
        XCTAssertTrue(budget.waitForExistence(timeout:20),app.debugDescription); budget.click()
        let read = window.buttons["meeting-find-button"].firstMatch
        XCTAssertTrue(read.waitForExistence(timeout:10),app.debugDescription); XCTAssertTrue(window.descendants(matching:.any)["meeting-page"].exists)
        app.menuBars.menuBarItems["File"].click()
        let item = app.menuItems["Recording details…"]
        XCTAssertTrue(item.waitForExistence(timeout:5),app.debugDescription); item.click()
        let sheet = window.sheets.firstMatch
        let last = sheet.staticTexts["recording-details-source-39"].firstMatch, end = sheet.staticTexts["recording-details-end"].firstMatch
        XCTAssertTrue(last.waitForExistence(timeout:10) && end.waitForExistence(timeout:10),app.debugDescription)
        let body = sheet.descendants(matching:.any)["recording-details-body"], done = sheet.buttons["recording-details-close"]
        XCTAssertTrue(body.exists,app.debugDescription)
        let screen = NSScreen.screens.first { $0.frame.contains(CGPoint(x:window.frame.midX,y:window.frame.midY)) } ?? NSScreen.main!
        XCTAssertLessThanOrEqual(sheet.frame.height,screen.visibleFrame.height,"The sheet fits the screen")
        XCTAssertTrue(sheet.frame.contains(done.frame) && done.isHittable,"Done stays inside the sheet")
        XCTAssertGreaterThan(end.frame.minY,body.frame.maxY,"Forty sources need scrolling to reach How it ended")
        capture(window,name:"recording-details-many")
        let reached = NSPredicate { _,_ in
            let viewport = body.frame.insetBy(dx: -2, dy: -2)
            return viewport.contains(end.frame) && viewport.contains(last.frame)
        }
        var delta: CGFloat = -400
        for _ in 0..<30 where !reached.evaluate(with:nil) {
            let before = end.frame.minY
            body.scroll(byDeltaX:0,deltaY:delta)
            if end.frame.minY >= before { delta = -delta } // Scroll direction follows the system setting.
        }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:reached,object:nil)],timeout:10),.completed,"Scrolling reaches the last source and How it ended")
        XCTAssertTrue(sheet.frame.contains(done.frame) && done.isHittable,"Done is still inside the sheet after scrolling")
        done.click()
        let closed = NSPredicate { _,_ in !sheet.exists }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:closed,object:nil)],timeout:10),.completed)
    }
    @MainActor func testMeetingTrashAndSearchKeyboardGuard() throws {
        let app = try launch("meeting",fixture:"main"); defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        let trash = window.buttons["meeting-trash"].firstMatch
        XCTAssertTrue(trash.waitForExistence(timeout:20),app.debugDescription)
        capture(window,name:"trash-meeting")
        XCTAssertTrue(window.outlines.firstMatch.exists)
        app.typeKey("f",modifierFlags:.command)
        app.menuBars.menuBarItems["File"].click()
        XCTAssertFalse(app.menuItems["Move to Trash"].isEnabled,"Search and text focus retain delete")
        app.typeKey(.escape,modifierFlags:[])
    }
    @MainActor func testCompanionSetupBoard() throws {
        let app = try launch("meeting",fixture:"main",extra:["-ZirmetoCompanionBoard","YES"]); defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        let setup = window.buttons["Set up"]
        XCTAssertTrue(setup.waitForExistence(timeout:20),app.debugDescription); setup.click()
        XCTAssertTrue(window.sheets.staticTexts["Hear each person on their own"].waitForExistence(timeout:10),app.debugDescription)
        XCTAssertTrue(text("Done. Zirmeto is in Chrome.",in:window))
        XCTAssertFalse(window.sheets.buttons["companion-connect"].exists,"D31 setup proceeds without a Connect button")
        XCTAssertTrue(text("Setting up the connection…",in:window))
        XCTAssertFalse(window.sheets.buttons["Done"].isEnabled)
        capture(window,name:"companion-setup")
        window.sheets.buttons["Not now"].click()
        XCTAssertTrue(window.buttons["meeting-export"].firstMatch.exists)
    }
    @MainActor func testWhatIsRecordedBoard() throws {
        let app = try launch("recording",fixture:"main"); defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        let sources = window.buttons["recording-sources-button"]
        XCTAssertTrue(sources.waitForExistence(timeout:20),app.debugDescription); sources.click()
        let change = window.buttons["recording-change-sources"]
        XCTAssertTrue(change.waitForExistence(timeout:10),app.debugDescription); change.click()
        XCTAssertTrue(window.sheets.staticTexts["What is recorded"].waitForExistence(timeout:10),app.debugDescription)
        XCTAssertTrue(window.sheets.buttons["capture-choice-me"].exists)
        XCTAssertTrue(window.sheets.buttons["capture-choice-others"].exists)
        XCTAssertTrue(window.sheets.buttons["capture-choice-both"].exists)
        XCTAssertTrue(text("Listening inside your browser",in:window))
        capture(window,name:"what-is-recorded")
        window.sheets.buttons["Done"].click()
        XCTAssertTrue(sources.exists)
    }
    @MainActor func testSpeakerNamesClearMergeUndoAndReopen() throws {
        let fixtureID=UUID().uuidString
        let args=["--fixture-library-rename","-ZirmetoRenameID",fixtureID]
        let app=try launch("library",fixture:"main",extra:args);defer {app.terminate()}
        let window=app.windows["zirmeto-library-window"]
        let read=window.buttons["meeting-find-button"].firstMatch
        app.typeKey(.escape,modifierFlags:[])
        let budget=window.outlines.staticTexts.matching(NSPredicate(format:"value == %@ OR label == %@","Budget review","Budget review")).firstMatch
        XCTAssertTrue(budget.waitForExistence(timeout:20),app.debugDescription);budget.click()
        let readable=NSPredicate {_,_ in read.exists && read.isEnabled}
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:readable,object:nil)],timeout:10),.completed,app.debugDescription)
        XCTAssertTrue(window.descendants(matching:.any)["meeting-page"].exists)
        let nameSpeakers = window.buttons["speaker-name-guest"]
        XCTAssertTrue(nameSpeakers.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(nameSpeakers.isEnabled)
        nameSpeakers.click()
        let nameField = app.textFields["speaker-name-field"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(window.sheets.firstMatch.exists,"WP6 is a floating dialog")
        let quote=app.staticTexts["speaker-quote"]
        XCTAssertTrue(quote.waitForExistence(timeout:10),app.debugDescription)
        let remember=app.descendants(matching:.any).matching(identifier:"speaker-remember-voice").firstMatch
        XCTAssertTrue(remember.exists)
        XCTAssertFalse(remember.isEnabled,"Unprepared voices cannot be remembered")
        let explanation=app.staticTexts["speaker-remember-explanation"]
        XCTAssertEqual(explanation.value as? String ?? explanation.label,"Zirmeto hasn’t prepared this meeting’s voices yet. You can still save the name.")
        XCTAssertFalse(window.buttons["meeting-back"].exists,"The direct pane has no intermediate Back action")
        XCTAssertFalse(window.buttons["meeting-export"].firstMatch.isEnabled)
        capture(window,name:"speakers")
        // Tab moves from Name through Background voice to the dialog's merge menu,
        // never to an inline transcript button.
        app.typeKey(.tab,modifierFlags:[])
        app.typeKey(.tab,modifierFlags:[])
        app.typeKey("z",modifierFlags:.command)
        app.typeKey("z",modifierFlags:[.command,.shift])
        XCTAssertTrue(nameField.exists,"Undo/redo must stay inside the dialog")
        app.typeKey(.space,modifierFlags:[])
        XCTAssertTrue(app.menuItems["Marta"].waitForExistence(timeout:5),app.debugDescription)
        app.typeKey(.escape,modifierFlags:[])
        app.typeKey(.tab,modifierFlags:.shift)
        app.typeKey(.tab,modifierFlags:.shift)
        app.typeKey("[",modifierFlags:.command)
        XCTAssertTrue(nameField.exists,"Back must not navigate behind the modal dialog")
        app.typeKey("f",modifierFlags:.command)
        XCTAssertTrue(nameField.exists,"Find must not replace the meeting behind the dialog")
        // Focus enters the name field without a click; spaces belong to the editor.
        app.typeKey("a",modifierFlags:.command);app.typeText(" Draft name ")
        XCTAssertEqual(nameField.value as? String," Draft name ")
        app.typeKey(.escape, modifierFlags: [])
        let dismissed = NSPredicate { _,_ in !nameField.exists }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: dismissed, object: nil)], timeout: 10), .completed)
        XCTAssertFalse(window.buttons["listen-stop"].exists,"Modal keys must not start background speaker listening")
        let marta=window.buttons["speaker-name-marta"]
        XCTAssertTrue(marta.waitForExistence(timeout:10),app.debugDescription);marta.click()
        let field=app.textFields["speaker-name-field"],save=app.buttons["speaker-save-name"]
        XCTAssertTrue(field.waitForExistence(timeout:10),app.debugDescription)
        field.click();app.typeKey("a",modifierFlags:.command);field.typeText(" Ada ");save.click()
        let named=NSPredicate {_,_ in !field.exists && marta.exists && marta.label.contains("Ada")}
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:named,object:nil)],timeout:10),.completed,app.debugDescription)
        XCTAssertFalse(window.buttons["speaker-listen-marta"].exists,"D108 §7 removes play buttons from the speaker strip")
        XCTAssertTrue(marta.label.contains("Named by you"),"Inline speaker retains naming provenance")
        marta.click();XCTAssertTrue(field.waitForExistence(timeout:10))
        field.click();app.typeKey("a",modifierFlags:.command);field.typeText(String(repeating:"x",count:65))
        XCTAssertFalse(save.isEnabled,"Overlong names cannot be saved")
        app.typeKey(.escape,modifierFlags:[])
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:NSPredicate {_,_ in !field.exists},object:nil)],timeout:10),.completed)
        XCTAssertTrue(marta.label.contains("Ada"),"Cancel leaves the saved name intact")
        marta.click();XCTAssertTrue(field.waitForExistence(timeout:10))
        field.click();app.typeKey("a",modifierFlags:.command);app.typeKey(.delete,modifierFlags:[]);save.click()
        let cleared=NSPredicate {_,_ in !field.exists && marta.exists && !marta.label.contains("Ada")}
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:cleared,object:nil)],timeout:10),.completed,app.debugDescription)
        let dario=window.buttons["speaker-name-dario"]
        XCTAssertTrue(dario.exists);dario.click();XCTAssertTrue(field.waitForExistence(timeout:10))
        app.descendants(matching:.any).matching(identifier:"speaker-merge-menu").firstMatch.click();app.menuItems["Speaker 3"].click()
        let merged=NSPredicate {_,_ in !field.exists && !dario.exists && window.buttons["speaker-name-guest"].exists}
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:merged,object:nil)],timeout:10),.completed,app.debugDescription)
        app.menuBars.menuBarItems["File"].click();app.menuItems["Undo merge"].click()
        XCTAssertTrue(dario.waitForExistence(timeout:10),app.debugDescription)
        app.terminate()
        let reopened=try launch("library",fixture:"main",extra:args);defer {reopened.terminate()}
        let again=reopened.windows["zirmeto-library-window"]
        reopened.typeKey(.escape,modifierFlags:[])
        let budgetAgain=again.staticTexts.matching(NSPredicate(format:"value == %@ OR label == %@","Budget review","Budget review")).firstMatch
        XCTAssertTrue(budgetAgain.waitForExistence(timeout:20));budgetAgain.click()
        let readAgain=again.buttons["meeting-find-button"].firstMatch
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:NSPredicate {_,_ in readAgain.exists && readAgain.isEnabled},object:nil)],timeout:10),.completed)
        XCTAssertTrue(again.descendants(matching:.any)["meeting-page"].exists)
        XCTAssertTrue(again.buttons["speaker-name-dario"].waitForExistence(timeout:10))
        XCTAssertFalse(again.buttons["speaker-name-marta"].label.contains("Ada"),"The clear and Undo survive reopening")
    }

    @MainActor func testSpeakerDialogActionsAtMinimumWindowHeight() throws {
        let app=try launch("library",fixture:"main",extra:["--fixture-library-rename","-ZirmetoRenameID",UUID().uuidString,"-ZirmetoScreenshotSize","960x480"])
        defer {app.terminate()}
        let window=app.windows["zirmeto-library-window"]
        let budget=window.outlines.staticTexts.matching(NSPredicate(format:"value == %@ OR label == %@","Budget review","Budget review")).firstMatch
        XCTAssertTrue(budget.waitForExistence(timeout:20));budget.click()
        let read=window.buttons["meeting-find-button"].firstMatch
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:NSPredicate {_,_ in read.exists && read.isEnabled},object:nil)],timeout:10),.completed)
        let names=window.buttons["speaker-name-marta"]
        XCTAssertTrue(names.waitForExistence(timeout:10));names.click()
        let field=app.textFields["speaker-name-field"]
        XCTAssertTrue(field.waitForExistence(timeout:10))
        XCTAssertLessThanOrEqual(window.frame.height,540,"Exercise the minimum content height plus native chrome")
        field.click();app.typeKey("a",modifierFlags:.command);app.typeText("Short window")
        let save=app.buttons["speaker-save-name"]
        if !save.isHittable {window.scrollViews.firstMatch.scroll(byDeltaX:0,deltaY:-500)}
        XCTAssertTrue(save.isHittable && window.frame.contains(save.frame))
        let merge=app.descendants(matching:.any).matching(identifier:"speaker-merge-menu").firstMatch
        XCTAssertTrue(merge.isHittable && window.frame.contains(merge.frame))
        merge.click()
        XCTAssertTrue(app.menuItems["Speaker 3"].waitForExistence(timeout:5))
        app.typeKey(.escape,modifierFlags:[])
        save.click()
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:NSPredicate {_,_ in !field.exists},object:nil)],timeout:10),.completed)
        XCTAssertTrue(window.buttons["speaker-name-marta"].label.contains("Short window"))
    }

    @MainActor func testRenameFromFileAndWindowTitle() throws {
        let renameID = UUID().uuidString
        let app = try launch("library",fixture:"main",extra:["--fixture-library-rename","-ZirmetoRenameID",renameID])
        defer { if app.state != .notRunning { app.terminate() } }
        let window = app.windows["zirmeto-library-window"]
        let budget = window.outlines.staticTexts.matching(NSPredicate(format:"value == %@ OR label == %@","Budget review","Budget review")).firstMatch
        XCTAssertTrue(budget.waitForExistence(timeout:20),app.debugDescription); budget.click()
        budget.rightClick()
        XCTAssertTrue(window.menuItems["move-to-trash"].waitForExistence(timeout:5),app.debugDescription)
        capture(window,name:"qa-meeting-context-menu")
        app.typeKey(.escape,modifierFlags:[])
        // 1. File → Rename… sheet
        let fileMenuBarItem = app.menuBars.menuBarItems["File"]
        fileMenuBarItem.click()
        XCTAssertTrue(app.menuItems["Rename…"].waitForExistence(timeout:5),app.debugDescription)
        capture(fileMenuBarItem.menus.firstMatch,name:"qa-file-menu")
        app.menuItems["Rename…"].click()
        let field = app.textFields["rename-name"]
        XCTAssertTrue(field.waitForExistence(timeout:10),app.debugDescription)
        XCTAssertEqual(field.value as? String,"Budget review")
        XCTAssertFalse(app.buttons["rename-confirm"].isEnabled)
        field.typeText("Project review") // Initial contents must be selected.
        XCTAssertEqual(field.value as? String,"Project review")
        capture(window,name:"rename")
        app.typeKey(.return,modifierFlags:[])
        let updated = NSPredicate { _,_ in
            !field.exists && self.hasWindowTitle("Project review", in: window) && self.sidebarHasTitle("Project review", in: window)
        }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:updated,object:nil)],timeout:10),.completed,app.debugDescription)
        XCTAssertTrue(window.descendants(matching:.any)["meeting-page"].exists)

        // 2. Native editable window title (.navigationTitle($binding) -> renameInline):
        //    commit with surrounding whitespace trimming.
        let editor = openNativeTitleEditor(currentTitle: "Project review", in: window, app: app)
        XCTAssertFalse(app.textFields["rename-name"].exists, "Native window-title editing must not open the Rename sheet")
        // Avoid macOS's double-space-to-period substitution while still
        // proving the UI trims both ends. Core cases cover repeated whitespace.
        app.typeKey("a", modifierFlags: .command)
        app.typeText(" Board notes ")
        app.typeKey(.return, modifierFlags: [])
        let renamed = NSPredicate { _,_ in
            !editor.exists && self.hasWindowTitle("Board notes", in: window) && self.sidebarHasTitle("Board notes", in: window)
        }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:renamed,object:nil)],timeout:10),.completed,app.debugDescription)

        // 3. Escape cancellation leaves title unchanged.
        let cancelEditor = openNativeTitleEditor(currentTitle: "Board notes", in: window, app: app)
        app.typeKey("a", modifierFlags: .command)
        app.typeText("Cancelled name")
        app.typeKey(.escape, modifierFlags: [])
        let cancelled = NSPredicate { _,_ in
            !cancelEditor.exists && self.hasWindowTitle("Board notes", in: window) && self.sidebarHasTitle("Board notes", in: window)
        }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:cancelled,object:nil)],timeout:10),.completed,app.debugDescription)

        // 4. Whitespace-only input restores the automatic title.
        let blankEditor = openNativeTitleEditor(currentTitle: "Board notes", in: window, app: app)
        app.typeKey("a", modifierFlags: .command)
        app.typeText(" ")
        app.typeKey(.return, modifierFlags: [])
        let blank = NSPredicate { _,_ in
            !blankEditor.exists && self.hasWindowTitle("Budget review", in: window) && self.sidebarHasTitle("Budget review", in: window)
        }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:blank,object:nil)],timeout:10),.completed,app.debugDescription)

        // 5. Commit a new native title and verify persistence after reopening.
        let persistEditor = openNativeTitleEditor(currentTitle: "Budget review", in: window, app: app)
        app.typeKey("a", modifierFlags: .command)
        app.typeText("Quarterly planning")
        app.typeKey(.return, modifierFlags: [])
        let persisted = NSPredicate { _,_ in
            !persistEditor.exists && self.hasWindowTitle("Quarterly planning", in: window) && self.sidebarHasTitle("Quarterly planning", in: window)
        }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:persisted,object:nil)],timeout:10),.completed,app.debugDescription)
        app.terminate()

        let reopened = try launch("library",fixture:"main",extra:["--fixture-library-rename","-ZirmetoRenameID",renameID])
        defer { reopened.terminate() }
        let reopenedWindow = reopened.windows["zirmeto-library-window"]
        let persistedRow = reopenedWindow.outlines.staticTexts.matching(NSPredicate(format:"value == %@ OR label == %@","Quarterly planning","Quarterly planning")).firstMatch
        XCTAssertTrue(persistedRow.waitForExistence(timeout:20),reopened.debugDescription)
        persistedRow.click()
        let persistedAfterReopen = NSPredicate { _,_ in
            self.hasWindowTitle("Quarterly planning", in: reopenedWindow) && self.sidebarHasTitle("Quarterly planning", in: reopenedWindow)
        }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:persistedAfterReopen,object:nil)],timeout:10),.completed,reopened.debugDescription)
    }
    @MainActor func testRenameReceivedFromRowMenus() throws {
        let app = try launch("received",fixture:"received-only",extra:["--fixture-library-rename","-ZirmetoRenameID",UUID().uuidString])
        defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        let row = window.descendants(matching:.any).matching(NSPredicate(format:"identifier BEGINSWITH %@","meeting-Received-")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout:20),app.debugDescription)
        row.rightClick(); XCTAssertTrue(window.menuItems["library-rename"].isEnabled); window.menuItems["library-rename"].click()
        let field = app.textFields["rename-name"]
        XCTAssertTrue(field.waitForExistence(timeout:10),app.debugDescription)
        let original = field.value as? String
        field.typeText("Discarded lesson"); window.sheets.firstMatch.buttons["Cancel"].click()
        let cancelled = NSPredicate { _,_ in !field.exists }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:cancelled,object:nil)],timeout:10),.completed)
        row.click(); app.typeKey(XCUIKeyboardKey(rawValue:"\u{F70D}"),modifierFlags:.shift)
        XCTAssertTrue(app.menuItems["library-keyboard-rename"].waitForExistence(timeout:5),app.debugDescription)
        app.menuItems["library-keyboard-rename"].hover(); app.typeKey(.return,modifierFlags:[])
        XCTAssertTrue(field.waitForExistence(timeout:10),app.debugDescription)
        XCTAssertEqual(field.value as? String,original,"Cancel must not save when the field loses focus")
        field.typeText("Imported lesson"); app.typeKey(.return,modifierFlags:[])
        let updated = NSPredicate { _,_ in !field.exists && window.staticTexts.matching(NSPredicate(format:"value == %@ OR label == %@","Imported lesson","Imported lesson")).count >= 2 }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:updated,object:nil)],timeout:10),.completed,app.debugDescription)
        XCTAssertTrue(window.buttons["meeting-play"].isEnabled)
    }
    @MainActor func testConsentRecognisesAnAlreadyAllowedMicrophoneAndKeepsTheAppShortcut() throws {
        let app = try launch("first-run",fixture:"empty",extra:["--fixture-library-recording","-ZirmetoCaptureID",UUID().uuidString,"-ZirmetoConsentAllowed","YES"])
        defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        XCTAssertTrue(window.buttons["first-run-record"].waitForExistence(timeout:20))
        let shortcut = window.descendants(matching:.any).matching(identifier:"first-run-shortcut").firstMatch
        XCTAssertEqual(shortcut.label,"⌘R records from anywhere in Zirmeto.")
        window.buttons["first-run-record"].click()
        XCTAssertTrue(window.sheets.staticTexts["Before you record"].waitForExistence(timeout:10))
        XCTAssertTrue(text("Allowed",in:window.sheets.firstMatch))
        XCTAssertTrue(text("macOS asks once more, for Screen & System Audio Recording.",in:window.sheets.firstMatch))
        XCTAssertFalse(text("macOS asks you to allow this next.",in:window.sheets.firstMatch))
        app.typeKey(.escape,modifierFlags:[])
        XCTAssertTrue(window.buttons["first-run-record"].exists)
        XCTAssertFalse(app.buttons["recording-stop"].exists,"Reading consent captions must never start a capture")
        let helpMenu = app.menuBars.menuBarItems["Help"]
        XCTAssertTrue(helpMenu.exists)
        helpMenu.click()
        XCTAssertEqual(helpMenu.menus.menuItems.matching(NSPredicate(format:"title == %@", "Zirmeto Help")).count, 1)
        helpMenu.menus.menuItems["Zirmeto Help"].click()
        let helpWindow = app.windows["zirmeto-help-window"]
        XCTAssertTrue(helpWindow.waitForExistence(timeout:10),app.debugDescription)
        for topic in ["help-topic-record","help-topic-library","help-topic-trash","help-topic-voices"] {
            XCTAssertTrue(helpWindow.descendants(matching:.any)[topic].exists,topic)
        }
        let trashBody = "Deleted meetings go to the Trash. Choose Edit › Undo right away, or later open the Trash in Finder and choose Put Back."
        XCTAssertTrue(helpWindow.staticTexts.matching(NSPredicate(format:"value CONTAINS %@ OR label CONTAINS %@",trashBody,trashBody)).firstMatch.waitForExistence(timeout:5))
        XCTAssertEqual(helpWindow.staticTexts.matching(NSPredicate(format:"label CONTAINS[c] %@ OR value CONTAINS[c] %@","30 days","30 days")).count,0)
        // Opening Help again reuses the single scene.
        helpMenu.click()
        helpMenu.menus.menuItems["Zirmeto Help"].click()
        XCTAssertEqual(app.windows.matching(identifier:"zirmeto-help-window").count,1)
        helpWindow.buttons[XCUIIdentifierCloseWindow].click()
        app.menuBars.menuBarItems["Zirmeto"].click()
        XCTAssertEqual(app.menuItems.matching(identifier:"Saved Voices…").count,1)
        app.menuItems["Saved Voices…"].click()
        let settingsWindow = app.windows["zirmeto-settings-window"]
        XCTAssertTrue(settingsWindow.waitForExistence(timeout:10),app.debugDescription)
        XCTAssertTrue(settingsWindow.buttons["saved-voices-back"].waitForExistence(timeout:10),app.debugDescription)
        XCTAssertTrue(settingsWindow.descendants(matching:.any)["saved-voices-footnote"].exists)
        settingsWindow.buttons[XCUIIdentifierCloseWindow].click()
    }
    @MainActor func testBrowserStatesBeforeFirstConnectionAndAfterFailure() throws {
        for kind in ["absent","first","lost"] {
            let app = try launch("library",fixture:"main",extra:["--fixture-library-rename","-ZirmetoRenameID",UUID().uuidString,"-ZirmetoBrowserCase",kind])
            let window = app.windows["zirmeto-library-window"]
            XCTAssertTrue(waitForPresent(window.buttons["meeting-play"],timeout:20),app.debugDescription)
            XCTAssertFalse(window.descendants(matching:.any)["capture-failure-banner"].exists)
            if kind == "lost" {
                XCTAssertTrue(waitForPresent(window.buttons["browser-try-again"],timeout:10),app.debugDescription)
                XCTAssertTrue(window.staticTexts["library-browser-status"].exists)
            } else { XCTAssertFalse(window.staticTexts["library-browser-status"].exists) }
            app.typeKey(",",modifierFlags:.command)
            let settings = app.windows["zirmeto-settings-window"]
            XCTAssertTrue(waitForPresent(settings,timeout:10))
            settings.toolbars.buttons["Browser companion"].click()
            if kind == "absent" {
                let add = settings.buttons["browser-add"]
                XCTAssertTrue(waitForPresent(add,timeout:10),app.debugDescription); XCTAssertFalse(add.isEnabled)
                XCTAssertTrue(text("Browser meetings need Chrome, Edge, Brave or Chromium.",in:settings))
                XCTAssertFalse(settings.buttons["browser-try-again"].exists)
                app.typeKey("w",modifierFlags:.command)
                let budget = window.outlines.staticTexts.matching(NSPredicate(format:"value == %@ OR label == %@","Budget review","Budget review")).firstMatch
                budget.click()
                XCTAssertTrue(window.buttons["meeting-find-button"].firstMatch.isEnabled)
                XCTAssertTrue(window.descendants(matching:.any)["meeting-page"].exists)
                XCTAssertTrue(waitForPresent(window.buttons["Set up"],timeout:15),app.debugDescription)
                window.buttons["Set up"].click()
                XCTAssertTrue(waitForPresent(window.sheets.buttons["companion-add"],timeout:10),app.debugDescription)
                XCTAssertFalse(window.sheets.buttons["companion-add"].isEnabled)
                XCTAssertFalse(window.sheets.buttons["companion-connect"].exists)
                XCTAssertFalse(text("Couldn’t connect.",in:window.sheets.firstMatch))
                window.sheets.buttons["Not now"].click()
            } else if kind == "first" {
                XCTAssertTrue(waitForPresent(settings.buttons["browser-add"],timeout:10)); XCTAssertTrue(settings.buttons["browser-add"].isEnabled)
                XCTAssertFalse(settings.buttons["browser-try-again"].exists)
            } else { XCTAssertTrue(waitForPresent(settings.buttons["browser-try-again"],timeout:10)) }
            app.terminate()
        }
    }
    @MainActor func testListeningBarSteppingAndEscapeLeaveThePositionInPlace() throws {
        let app = try launch("meeting",fixture:"main",extra:["-ZirmetoListeningPreview","playing","-ZirmetoListeningSpeaker","marta"])
        defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        let bar = window.descendants(matching:.any)["listening-bar"]
        XCTAssertTrue(bar.waitForExistence(timeout:20),app.debugDescription)
        XCTAssertFalse(window.buttons["listen.previousTurn"].isEnabled)
        XCTAssertTrue(window.buttons["listen.nextTurn"].isEnabled)
        XCTAssertTrue(window.buttons["listen.nextTurn"].isHittable,"The listening bar must expose a real mouse target")
        window.buttons["listen.nextTurn"].click()
        let last = NSPredicate { _,_ in !window.buttons["listen.nextTurn"].isEnabled && self.text("Turn 2 of 2 · 00:03:20",in:window) }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:last,object:nil)],timeout:5),.completed)
        app.typeKey(.downArrow,modifierFlags:[.option,.shift,.command])
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:NSPredicate { _,_ in self.text("Turn 1 of 2 · 00:02:55",in:window) },object:nil)],timeout:5),.completed)
        let name=bar.buttons["listen-name"]
        let merge=bar.descendants(matching:.any).matching(identifier:"listen-merge").firstMatch
        XCTAssertTrue(name.exists && merge.exists)
        XCTAssertFalse(name.isEnabled,"The screenshot's read-only fixture cannot be renamed")
        XCTAssertFalse(merge.isEnabled,"The screenshot's read-only fixture cannot be merged")
        window.buttons["meeting-export"].firstMatch.click()
        XCTAssertTrue(window.sheets.firstMatch.waitForExistence(timeout:10))
        app.typeKey(.escape,modifierFlags:[])
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:NSPredicate(format:"exists == false"),object:window.sheets.firstMatch)],timeout:5),.completed)
        XCTAssertTrue(bar.exists,"Escape belongs to the export sheet before listening")
        // These must recover after AppKit finishes dismissing the sheet.
        for (key, modifiers, label) in [
            (XCUIKeyboardKey.downArrow, XCUIElement.KeyModifierFlags([.option,.command]), "Turn 2 of 2 · 00:03:31"),
            (.upArrow, [.option,.command], "Turn 1 of 2 · 00:02:55"),
            (.downArrow, [.option,.shift,.command], "Turn 1 of 1 · 00:03:08"),
            (.upArrow, [.option,.shift,.command], "Turn 1 of 2 · 00:02:55")
        ] {
            app.typeKey(key,modifierFlags:modifiers)
            XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:NSPredicate { _,_ in self.text(label,in:window) },object:nil)],timeout:5),.completed)
        }
        let before = window.sliders["meeting-seek"].value as? String
        app.typeKey(.escape,modifierFlags:[])
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:NSPredicate(format:"exists == false"),object:bar)],timeout:5),.completed)
        XCTAssertEqual(window.sliders["meeting-seek"].value as? String,before)
    }
    @MainActor func testListeningBarOffersPlayAgainAfterItsLastTurn() throws {
        let app = try launch("meeting",fixture:"main",extra:["-ZirmetoListeningPreview","finished","-ZirmetoListeningSpeaker","guest"])
        defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"], again = window.buttons["listen-again"]
        XCTAssertTrue(again.waitForExistence(timeout:20),app.debugDescription)
        // The label can reach the accessibility tree after the button.
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:NSPredicate { _,_ in self.text("Turn 1 of 1 · 00:03:08",in:window) },object:nil)],timeout:5),.completed)
        XCTAssertFalse(window.buttons["listen.nextTurn"].isEnabled)
        capture(window,name:"listening-bar-finished")
        XCTAssertTrue(again.isHittable,"Play again must expose a real mouse target")
        again.click()
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:NSPredicate(format:"exists == false"),object:again)],timeout:5),.completed)
        XCTAssertTrue(window.descendants(matching:.any)["listening-bar"].exists)
    }
    @MainActor func testListeningScrubberSnapsWithinSixPointsAndStopClearsSnapping() throws {
        let app = try launch("meeting",fixture:"main",extra:["-ZirmetoListeningPreview","playing","-ZirmetoListeningSpeaker","guest"])
        defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"], slider = window.sliders["meeting-seek"]
        XCTAssertTrue(slider.waitForExistence(timeout:20),app.debugDescription)
        let thumb = slider.valueIndicators.firstMatch
        XCTAssertTrue(thumb.waitForExistence(timeout:5),slider.debugDescription)
        let frame = slider.frame
        let point = slider.coordinate(withNormalizedOffset:.zero).withOffset(
            CGVector(dx:thumb.frame.midX-frame.minX+5,dy:thumb.frame.midY-frame.minY))
        let far = slider.coordinate(withNormalizedOffset:CGVector(dx:0.8,dy:0.5))
        far.click()
        let moved = NSPredicate { _,_ in slider.value as? String != "00:03:08" }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:moved,object:nil)],timeout:5),.completed)
        let farValue = slider.value as? String
        point.click()
        let snapped = NSPredicate { _,_ in slider.value as? String == "00:03:08" }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:snapped,object:nil)],timeout:5),.completed,"A five-point near miss selects the exact turn")
        XCTAssertTrue(window.descendants(matching:.any)["listening-bar"].exists)
        window.buttons["listen-stop"].click()
        let stopped = NSPredicate { _,_ in !window.descendants(matching:.any)["listening-bar"].exists }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:stopped,object:nil)],timeout:5),.completed)
        XCTAssertEqual(slider.value as? String,"00:03:08","The snap survives completion of the Stop event")
        far.click()
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:NSPredicate { _,_ in slider.value as? String == farValue },object:nil)],timeout:5),.completed)
        point.click()
        let free = NSPredicate { _,_ in slider.value as? String != "00:03:08" && slider.value as? String != farValue }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:free,object:nil)],timeout:5),.completed,"Stopping listening clears pointer snapping")
    }
    @MainActor func testScrubberDragClampsAtBothEndsWithAnOffCenterThumbGrab() throws {
        let app = try launch("meeting",fixture:"main",extra:["-ZirmetoListeningPreview","finished","-ZirmetoListeningSpeaker","guest"])
        defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"], slider = window.sliders["meeting-seek"]
        XCTAssertTrue(slider.waitForExistence(timeout:20),app.debugDescription)
        let thumb = slider.valueIndicators.firstMatch
        XCTAssertTrue(thumb.waitForExistence(timeout:5),slider.debugDescription)
        let frame = slider.frame
        let anchor = slider.coordinate(withNormalizedOffset:.zero)
        func grab(_ offset:CGFloat) -> XCUICoordinate {
            anchor.withOffset(CGVector(dx:thumb.frame.midX-frame.minX+offset,dy:thumb.frame.midY-frame.minY))
        }
        let before = try XCTUnwrap(slider.value as? String)
        XCTAssertNotEqual(before,"00:03:08","The finished readout must differ from the turn start so a wrong seek is visible")
        XCTAssertTrue(window.buttons["listen-again"].exists,"Finished Listening is the regression precondition")
        grab(5).click()
        XCTAssertEqual(slider.value as? String,before,"An off-center stationary thumb grab must not snap to 00:03:08")
        XCTAssertTrue(window.buttons["listen-again"].exists,"A stationary grab must preserve finished Listening")
        window.buttons["listen-stop"].click()
        let stopped = NSPredicate { _,_ in !window.descendants(matching:.any)["listening-bar"].exists }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:stopped,object:nil)],timeout:5),.completed)
        grab(5).press(forDuration:0,
            thenDragTo:anchor.withOffset(CGVector(dx:frame.width+40,dy:frame.height/2)))
        let atEnd = NSPredicate { _,_ in slider.value as? String == "00:47:05" }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:atEnd,object:nil)],timeout:5),.completed)
        grab(-5).press(forDuration:0,
            thenDragTo:anchor.withOffset(CGVector(dx:-40,dy:frame.height/2)))
        let atStart = NSPredicate { _,_ in slider.value as? String == "00:00:00" }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:atStart,object:nil)],timeout:5),.completed)
    }

    @MainActor func testTranscriptTimePlaysAndSpeakerNameStartsListening() throws {
        let app = try launch("meeting",fixture:"main")
        defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        let play = window.buttons["turn-play-2"], listen = window.buttons["turn-listen-2"]
        XCTAssertTrue(play.waitForExistence(timeout:20),app.debugDescription)
        XCTAssertTrue(listen.isEnabled && play.isEnabled,"Read-only transcript actions stay available")
        XCTAssertEqual(play.label,"Play from here, 03:08")
        XCTAssertTrue(listen.label.hasPrefix("Listen to "))
        play.click()
        let played = NSPredicate { _,_ in window.sliders["meeting-seek"].value as? String == "00:03:08" }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:played,object:nil)],timeout:5),.completed)
        XCTAssertFalse(window.descendants(matching:.any)["listening-bar"].exists)
        listen.click()
        XCTAssertTrue(window.descendants(matching:.any)["listening-bar"].waitForExistence(timeout:5))
        XCTAssertTrue(text("Turn 1 of 1 · 00:03:08",in:window))
        capture(window,name:"listening-transcript-highlight")
        window.buttons["listen-stop"].click()
        XCTAssertEqual(window.sliders["meeting-seek"].value as? String,"00:03:08")
    }
    @MainActor func testPlaybackMenuPlaysFocusedTranscriptAndYieldsToSheetsAndSearch() throws {
        let app = try launch("meeting",fixture:"main")
        defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        let row = window.descendants(matching:.any).matching(identifier:"meeting-turn-0").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout:20),app.debugDescription)
        window.buttons["meeting-play"].click() // pause the frozen fixture first
        row.coordinate(withNormalizedOffset:CGVector(dx:0.55,dy:0.2)).click()
        app.menuBars.menuBarItems["Playback"].click()
        XCTAssertTrue(app.menuItems["Play this turn"].isEnabled,app.debugDescription)
        XCTAssertFalse(app.menuItems["Next turn"].isEnabled,"Stepping remains listening-only")
        app.menuItems["Play this turn"].click()
        let played = NSPredicate { _,_ in window.buttons["meeting-play"].label == "Pause" && window.sliders["meeting-seek"].value as? String == "00:02:41" }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:played,object:nil)],timeout:5),.completed)
        // The same native text focus also handles the visible ⇧Return shortcut.
        window.buttons["meeting-play"].click()
        row.coordinate(withNormalizedOffset:CGVector(dx:0.55,dy:0.2)).click()
        app.typeKey(.return,modifierFlags:.shift)
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:played,object:nil)],timeout:5),.completed)
        window.buttons["meeting-export"].firstMatch.click()
        XCTAssertTrue(window.sheets.firstMatch.waitForExistence(timeout:10))
        app.menuBars.menuBarItems["Playback"].click()
        for title in ["Play this turn","Previous turn","Next turn","Previous speaker","Next speaker"] {
            XCTAssertFalse(app.menuItems[title].isEnabled,"A sheet owns keyboard input: " + title)
        }
        app.typeKey(.escape,modifierFlags:[]) // menu
        app.typeKey(.escape,modifierFlags:[]) // export sheet
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:NSPredicate(format:"exists == false"),object:window.sheets.firstMatch)],timeout:5),.completed)
        app.typeKey("f",modifierFlags:.command)
        XCTAssertTrue(window.textFields["meeting-find"].waitForExistence(timeout:5))
        app.menuBars.menuBarItems["Playback"].click()
        for title in ["Play this turn","Previous turn","Next turn","Previous speaker","Next speaker"] {
            XCTAssertFalse(app.menuItems[title].isEnabled,"Search owns keyboard input: " + title)
        }
        app.typeKey(.escape,modifierFlags:[]) // menu
        app.typeKey(.escape,modifierFlags:[]) // search
        XCTAssertTrue(window.buttons["meeting-find-button"].firstMatch.waitForExistence(timeout:5))
        XCTAssertFalse(window.textFields["meeting-find"].exists)
        XCTAssertTrue(window.buttons["meeting-export"].firstMatch.exists,"Find keeps the meeting open")
        let searchField = sidebarSearchField(in: window)
        XCTAssertTrue(searchField.waitForExistence(timeout:5),window.debugDescription)
        searchField.click()
        searchField.typeText("budget")
        XCTAssertTrue(window.staticTexts["search-count"].waitForExistence(timeout:5))
        app.menuBars.menuBarItems["Playback"].click()
        XCTAssertFalse(app.menuItems["Play this turn"].isEnabled,"Global search clears the focused transcript action")
    }
    @MainActor func testCompanionHealthUsesExplicitTabAdviceAndFileCheckedSetup() throws {
        for kind in ["health-ready","health-idle","health-reload","health-reload-no-action","health-reload-no-capability","health-reload-active","health-files","health-outdated","health-legacy"] {
            let app = try launch("library",fixture:"main",extra:["--fixture-library-rename","-ZirmetoRenameID",UUID().uuidString,"-ZirmetoBrowserCase",kind])
            let window = app.windows["zirmeto-library-window"]
            XCTAssertTrue(waitForPresent(window.buttons["meeting-play"],timeout:20),app.debugDescription)
            app.typeKey(",",modifierFlags:.command)
            let settings = app.windows["zirmeto-settings-window"]
            XCTAssertTrue(waitForPresent(settings,timeout:10))
            settings.toolbars.buttons["Browser companion"].click()
            if kind == "health-ready" {
                let remove = settings.buttons["settings-remove-companion"]
                XCTAssertTrue(waitForPresent(remove,timeout:10),"A connected companion offers Remove…: " + app.debugDescription)
                XCTAssertTrue(remove.isEnabled)
                remove.click()
                XCTAssertTrue(waitForPresent(settings.sheets.staticTexts["settings-remove-companion-howto"],timeout:10),app.debugDescription)
                settings.sheets.buttons["settings-remove-companion-done"].click()
                let howToClosed = XCTNSPredicateExpectation(predicate:NSPredicate(format:"exists == false"),object:settings.sheets.firstMatch)
                XCTAssertEqual(XCTWaiter.wait(for:[howToClosed],timeout:5),.completed,app.debugDescription)
            }
            let message = settings.staticTexts["companion-reload-message"]
            if kind == "health-reload" {
                XCTAssertTrue(waitForPresent(message,timeout:10),app.debugDescription)
                XCTAssertEqual(visibleText(message),"Reload the meeting tab so Zirmeto can record it.")
                XCTAssertTrue(settings.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@","companion-reload-tab-")).firstMatch.isEnabled)
            } else { XCTAssertFalse(message.exists,"An idle or healthy browser must not get reload advice") }
            if kind != "health-reload" {
                XCTAssertFalse(settings.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@","companion-reload-tab-")).firstMatch.exists,"Ineligible reload guidance has no dead action")
            }
            let setupAgain = settings.buttons["companion-setup-again"]
            XCTAssertEqual(settings.staticTexts["companion-files-missing"].exists,kind == "health-files","Only explicit filesOk=false shows the missing-files line")
            if ["health-files","health-outdated"].contains(kind) {
                XCTAssertTrue(waitForPresent(setupAgain,timeout:10)); setupAgain.click()
                let done = settings.sheets.buttons["companion-local-done"]
                XCTAssertTrue(waitForPresent(done,timeout:10),app.debugDescription)
                XCTAssertFalse(settings.sheets.buttons["companion-setup-again"].exists,"The open local guide already offers Prepare folder")
                XCTAssertEqual(done.isEnabled,kind == "health-outdated","Done requires connection and no explicit file failure; versions do not gate capabilities")
                if kind == "health-files" { XCTAssertTrue(settings.sheets.staticTexts["companion-files-missing"].exists) }
                app.typeKey(.escape,modifierFlags:[])
                XCTAssertTrue(waitForPresent(setupAgain,timeout:5),"Repair remains available after closing the local guide")
            } else { XCTAssertFalse(setupAgain.exists) }
            app.terminate()
        }
    }
    @MainActor func testMeetingAccessibility() throws {
        let app = try launch("meeting",fixture:"main",extra:["-ZirmetoFixtureActivity","none"]); defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        XCTAssertTrue(window.buttons["meeting-export"].firstMatch.waitForExistence(timeout:20),app.debugDescription)
        let tree = XCTAttachment(string:app.debugDescription)
        tree.name = "meeting-accessibility-tree"; tree.lifetime = .keepAlways; add(tree)
        XCTAssertFalse(window.buttons["meeting-back"].exists,"No intermediate preview or Back hop")
        XCTAssertTrue(window.buttons["toolbar-record"].firstMatch.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertGreaterThanOrEqual(window.buttons.matching(identifier:"toolbar-record").count,1)
        XCTAssertEqual(window.buttons["toolbar-record"].firstMatch.label,"Record")
        let recordWidth = window.buttons["toolbar-record"].firstMatch.frame.width
        XCTAssertGreaterThanOrEqual(recordWidth,80,"Idle Record retains its minimum hit width")
        XCTAssertLessThanOrEqual(recordWidth,120,"The English label keeps a compact pill instead of stretching across the sidebar")
        XCTAssertGreaterThanOrEqual(window.buttons.matching(identifier:"toolbar-import").count,1)
        XCTAssertEqual(window.buttons["toolbar-import"].firstMatch.label,"Import Audio…")
        XCTAssertEqual(window.buttons["meeting-export"].firstMatch.label,"Export…")
        XCTAssertFalse(window.buttons["meeting-more-actions"].exists,"D108 §5 removes the ⋯ toolbar menu")
        XCTAssertEqual(window.buttons["meeting-find-button"].firstMatch.label,"Find in this meeting")
        XCTAssertTrue(window.buttons["meeting-star"].firstMatch.exists)
        XCTAssertEqual(window.buttons["meeting-trash"].firstMatch.label,"Move to Trash")
        XCTAssertEqual(window.sliders["meeting-seek"].label,"Position")
        XCTAssertEqual(window.sliders["meeting-seek"].value as? String,"00:03:12")
        XCTAssertEqual(window.buttons["meeting-speed"].label,"Playback speed, 1×")
        for id in ["marta","giulia","guest"] {
            XCTAssertFalse(window.buttons["speaker-listen-" + id].exists,"D108 §7 removes play buttons from the speaker strip")
        }
        let turns = window.descendants(matching:.any).matching(NSPredicate(format:"identifier BEGINSWITH %@","meeting-turn-"))
        XCTAssertGreaterThan(turns.count,0,app.debugDescription)
        XCTAssertTrue(turns.firstMatch.label.contains(":"))
        XCTAssertEqual(window.links.count,0,"VoiceOver sees complete turns, while pointer word links stay visual")
        XCTAssertFalse(window.descendants(matching:.any)["capture-failure-banner"].exists)
        let slider = window.sliders["meeting-seek"]
        slider.coordinate(withNormalizedOffset:CGVector(dx:0.6,dy:0.5)).click()
        let sought = NSPredicate { _,_ in
            guard let value = slider.value as? String, value != "00:03:12", value.split(separator:":").count == 3 else { return false }
            return window.staticTexts["meeting-elapsed"].value as? String != "3:12"
        }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:sought,object:nil)],timeout:5),.completed,"Seeking still updates playback and its accessible time")
    }
    @MainActor func testOpeningMeetingWithoutWords() throws {
        let app = try launch("library",fixture:"main",extra:["--fixture-library-rename","--fixture-library-no-words","-ZirmetoRenameID",UUID().uuidString]); defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        let weekly = window.outlines.staticTexts.matching(identifier:"meeting-Recording-a0000000-0000-4000-8000-000000000008").firstMatch
        XCTAssertTrue(weekly.waitForExistence(timeout:20)); weekly.click()
        XCTAssertTrue(window.buttons["meeting-write-down"].firstMatch.waitForExistence(timeout:5),"This private copy must have no transcript before testing opening")
        XCTAssertFalse(window.descendants(matching:.any).matching(NSPredicate(format:"identifier BEGINSWITH %@","meeting-turn-")).firstMatch.exists,"A meeting without words has no fabricated transcript")
        weekly.doubleClick()
        XCTAssertTrue(window.buttons["meeting-write-down"].firstMatch.waitForExistence(timeout:10),app.debugDescription)
        XCTAssertTrue(window.buttons["meeting-play"].isEnabled)
        XCTAssertTrue(window.buttons["meeting-export"].firstMatch.isEnabled)
        app.menuBars.menuBarItems["File"].click(); XCTAssertTrue(app.menuItems["Rename…"].isEnabled); app.typeKey(.escape,modifierFlags:[])
        XCTAssertTrue(window.outlines.firstMatch.exists)
        let client = window.outlines.staticTexts.matching(identifier:"meeting-Recording-a0000000-0000-4000-8000-000000000002").firstMatch
        client.click(); XCTAssertTrue(window.descendants(matching:.any)["meeting-transcribing"].waitForExistence(timeout:5))
        let budget = window.outlines.staticTexts.matching(identifier:"meeting-Recording-a0000000-0000-4000-8000-000000000001").firstMatch
        budget.click(); app.typeKey(.return,modifierFlags:[])
        XCTAssertTrue(window.buttons["meeting-export"].firstMatch.waitForExistence(timeout:10),app.debugDescription)
        let budgetOpen = NSPredicate { _,_ in self.hasWindowTitle("Budget review", in: window) }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:budgetOpen,object:nil)],timeout:10),.completed,app.debugDescription)
    }
    @MainActor func testMeetingFindIsLocalAndKeepsTransportAndSidebar() throws {
        let app = try launch("library", fixture: "main"); defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        let findButton = window.buttons["meeting-find-button"].firstMatch
        XCTAssertTrue(findButton.waitForExistence(timeout:20),app.debugDescription)
        XCTAssertFalse(window.textFields["meeting-find"].exists,"D108 §6: nothing is pinned under the toolbar at rest")
        XCTAssertTrue(window.outlines.firstMatch.exists)
        XCTAssertFalse(window.buttons["preview-read-transcript"].exists)
        XCTAssertFalse(window.buttons["Summary"].exists)
        if window.buttons["library-setup-not-now"].exists { window.buttons["library-setup-not-now"].click() }
        if window.buttons["meeting-suggestion-not-now"].exists { window.buttons["meeting-suggestion-not-now"].click() }
        XCTAssertGreaterThanOrEqual(window.buttons["meeting-export"].firstMatch.frame.minX,window.frame.minX + 340,"Meeting actions belong to the detail toolbar")
        capture(window,name:"meeting-open")
        let before = visibleText(window.staticTexts["meeting-elapsed"])
        let beforePlay = window.buttons["meeting-play"].label
        app.typeKey("f",modifierFlags:.command)
        let find = window.textFields["meeting-find"]
        XCTAssertTrue(find.waitForExistence(timeout:5),app.debugDescription)
        app.typeText("budget")
        let count = window.staticTexts["meeting-find-count"]
        let first = NSPredicate { _,_ in find.value as? String == "budget" && self.visibleText(count) == "1 of 2" }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:first,object:nil)],timeout:10),.completed,app.debugDescription)
        XCTAssertFalse(window.staticTexts["search-count"].exists,"Cmd-F searches this meeting")
        window.buttons["meeting-find-next"].click()
        let second = NSPredicate { _,_ in self.visibleText(count) == "2 of 2" }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:second,object:nil)],timeout:5),.completed)
        let countWidth = (visibleText(count) as NSString).size(withAttributes:[.font:NSFont.systemFont(ofSize:11.5)]).width
        XCTAssertGreaterThanOrEqual(count.frame.width + 1, countWidth,"The match count must be drawn, not squeezed to zero beside the native field")
        XCTAssertTrue(count.isHittable && window.frame.contains(count.frame))
        capture(window,name:"meeting-find")
        window.buttons["meeting-find-next"].click()
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:first,object:nil)],timeout:5),.completed)
        window.buttons["meeting-find-previous"].click()
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:second,object:nil)],timeout:5),.completed)
        XCTAssertEqual(visibleText(window.staticTexts["meeting-elapsed"]),before,"Finding and navigation never seek or start playback")
        XCTAssertTrue(window.buttons["meeting-play"].isHittable)
        window.buttons["meeting-find-done"].click()
        let closed = NSPredicate { _,_ in !find.exists }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:closed,object:nil)],timeout:5),.completed)
        app.typeKey("f",modifierFlags:.command)
        XCTAssertTrue(find.waitForExistence(timeout:5))
        app.typeText("budget review")
        XCTAssertEqual(find.value as? String,"budget review","Space belongs to the Find field")
        XCTAssertEqual(window.buttons["meeting-play"].label,beforePlay,"Typing a phrase does not toggle playback")
    }

    @MainActor func testMeetingScrolledHeaderKeepsFindAndFloatingPlayerReachable() throws {
        let app = try launch("library",fixture:"main",extra:["-ZirmetoLongMeetingFixture","YES"]); defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        XCTAssertTrue(window.buttons["meeting-find-button"].firstMatch.waitForExistence(timeout:20),app.debugDescription)
        if window.buttons["library-setup-not-now"].exists { window.buttons["library-setup-not-now"].click() }
        if window.buttons["meeting-suggestion-not-now"].exists { window.buttons["meeting-suggestion-not-now"].click() }
        let scroll = window.scrollViews["meeting-transcript"]
        XCTAssertTrue(scroll.exists)
        scroll.scroll(byDeltaX:0,deltaY:-1200)
        XCTAssertFalse(window.descendants(matching:.any)["meeting-compact-header"].exists,"D108 §4: title stays in the native toolbar with no compact header")
        XCTAssertGreaterThanOrEqual(window.buttons["meeting-export"].firstMatch.frame.minX,window.frame.minX + 340)
        XCTAssertTrue(window.buttons["meeting-find-button"].firstMatch.isHittable,"Find button stays reachable while reading")
        XCTAssertTrue(window.buttons["meeting-play"].isHittable,"Floating transport stays in the hit-test tree")
        XCTAssertTrue(window.outlines.firstMatch.exists)
        capture(window,name:"meeting-scrolled")
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ZIRMETO_HOSTED_SCREENSHOTS"] == "1" && ProcessInfo.processInfo.environment["ZIRMETO_LIBRARY_BOARDS"] == "1", "Hosted-only Library boards")
    }
    @MainActor func testSettingsTranscriptionModelChoices() throws {
        let app = try launch("settings-transcription",fixture:"main",extra:["-ZirmetoSettingsID",UUID().uuidString]); defer { app.terminate() }
        let window = app.windows["zirmeto-settings-window"]
        XCTAssertTrue(window.descendants(matching:.any).matching(identifier:"settings-cohere-row").firstMatch.waitForExistence(timeout:20),app.debugDescription)
        XCTAssertTrue(window.descendants(matching:.any).matching(identifier:"settings-speech-models-ready").firstMatch.waitForExistence(timeout:20),app.debugDescription)
        XCTAssertTrue(text("Transcription",in:window))
        XCTAssertTrue(text("Transcribed on this computer. Your meetings never leave it.",in:window))
        XCTAssertTrue(window.buttons["settings-download-cohere"].waitForExistence(timeout:5))
        XCTAssertTrue(window.buttons["settings-download-parakeet"].waitForExistence(timeout:5))
        XCTAssertTrue(window.descendants(matching:.any).matching(identifier:"settings-semantic-row").firstMatch.waitForExistence(timeout:5))
        XCTAssertTrue(window.buttons["settings-download-semantic"].exists)
        XCTAssertFalse(window.buttons["settings-remove-semantic"].exists)
        XCTAssertTrue(text("Parakeet Ultra",in:window)); XCTAssertTrue(text("Tell speakers apart",in:window))
        XCTAssertTrue(window.buttons["settings-download-diarization-model"].exists)
        XCTAssertFalse(window.buttons["settings-remove-diarization-model"].exists)
        let parakeet = window.radioButtons["settings-parakeet-radio"]
        XCTAssertTrue(parakeet.waitForExistence(timeout:5),app.debugDescription)
        XCTAssertFalse(parakeet.isEnabled)
        let cohere = window.radioButtons["settings-cohere-radio"]
        XCTAssertTrue(cohere.exists)
        XCTAssertFalse(cohere.isEnabled)
        XCTAssertEqual(String(describing:try XCTUnwrap(cohere.value)),"1")
        XCTAssertTrue(text("444 MB download",in:window))
        XCTAssertFalse(text("To check for updates. No meeting data is sent.",in:window))
        capture(window,name:"settings-transcription")
    }
    @MainActor func testParakeetRecommendationCapabilityAndPersistedDismissal() throws {
        for (language,locale) in [("en-GB","en_GB"),("fr-FR","fr_FR"),("pt-PT","pt_PT")] {
            let identity = UUID().uuidString
            let arguments = ["-ZirmetoSettingsID",identity,"-ZirmetoSpeechMemoryBytes",String(UInt64(8) << 30)]
            let app = try launch("settings-transcription",fixture:"main",extra:arguments,language:language,locale:locale)
            let window = app.windows["zirmeto-settings-window"]
            XCTAssertTrue(window.descendants(matching:.any).matching(identifier:"settings-speech-models-ready").firstMatch.waitForExistence(timeout:20),app.debugDescription)
            let card = window.descendants(matching:.any).matching(identifier:"settings-default-setup").firstMatch
            XCTAssertTrue(card.waitForExistence(timeout:5),app.debugDescription)
            let downloadButton = window.buttons["settings-setup-download"]
            XCTAssertTrue(downloadButton.waitForExistence(timeout:5),card.debugDescription)
            XCTAssertTrue(downloadButton.label.contains("390"),downloadButton.debugDescription)
            XCTAssertTrue(downloadButton.isHittable)
            capture(window,name:"settings-parakeet-recommendation-"+language)
            app.terminate()
        }
        // Persisted "Not now" dismissal on the Library unified setup banner.
        let dismissIdentity = UUID().uuidString
        let dismissArgs = ["-ZirmetoSettingsID",dismissIdentity]
        let library = try launch("library",fixture:"main",extra:dismissArgs)
        let libraryWindow = library.windows["zirmeto-library-window"]
        let banner = libraryWindow.descendants(matching:.any).matching(identifier:"library-default-setup").firstMatch
        XCTAssertTrue(banner.waitForExistence(timeout:20),library.debugDescription)
        let notNow = libraryWindow.descendants(matching:.any).matching(identifier:"library-setup-not-now").firstMatch
        XCTAssertTrue(notNow.waitForExistence(timeout:5),libraryWindow.debugDescription)
        XCTAssertTrue(notNow.isHittable)
        notNow.click()
        let hidden = NSPredicate { _,_ in !banner.exists }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:hidden,object:nil)],timeout:5),.completed)
        library.terminate()
        let relaunched = try launch("library",fixture:"main",extra:dismissArgs)
        let restored = relaunched.windows["zirmeto-library-window"]
        XCTAssertTrue(restored.outlines.firstMatch.waitForExistence(timeout:20),relaunched.debugDescription)
        // Open Settings -> Transcription and wait for `settings-default-setup` so we know
        // asynchronous model inventory has completed before asserting the Library banner stays hidden.
        relaunched.typeKey(",",modifierFlags:.command)
        let settingsWindow = relaunched.windows["zirmeto-settings-window"]
        let transcriptionTab = settingsWindow.toolbars.buttons["Transcription"]
        XCTAssertTrue(transcriptionTab.waitForExistence(timeout:10),relaunched.debugDescription)
        transcriptionTab.click()
        XCTAssertTrue(
            settingsWindow.descendants(matching:.any).matching(identifier:"settings-default-setup").firstMatch.waitForExistence(timeout:20),
            relaunched.debugDescription
        )
        relaunched.typeKey("w",modifierFlags:.command)
        XCTAssertTrue(restored.outlines.firstMatch.waitForExistence(timeout:5),relaunched.debugDescription)
        XCTAssertFalse(restored.descendants(matching:.any).matching(identifier:"library-default-setup").firstMatch.exists)
        relaunched.terminate()
    }
    @MainActor func testSettingsRecordingPreferenceAndTabs() throws {
        let app = try launch("settings-recording",fixture:"main",extra:["-ZirmetoSettingsID",UUID().uuidString]); defer { app.terminate() }
        let window = app.windows["zirmeto-settings-window"]
        let toggle = window.descendants(matching:.any).matching(identifier:"settings-explain-recording")
            .matching(NSPredicate(format:"value != nil")).firstMatch
        XCTAssertTrue(window.buttons["settings-change-shortcut"].waitForExistence(timeout:20),app.debugDescription)
        capture(window,name:"settings-recording")
        XCTAssertTrue(toggle.waitForExistence(timeout:5),app.debugDescription)
        let value = try XCTUnwrap(toggle.value)
        toggle.click()
        let changed = NSPredicate { _,_ in
            guard let current = toggle.value else { return false }
            return String(describing:current) != String(describing:value)
        }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:changed,object:nil)],timeout:5),.completed,app.debugDescription)
        window.buttons["settings-change-shortcut"].click()
        XCTAssertTrue(window.sheets.firstMatch.waitForExistence(timeout:5))
        app.typeKey(.escape,modifierFlags:[])
        let shortcutClosed = XCTNSPredicateExpectation(predicate:NSPredicate(format:"exists == false"),object:window.sheets.firstMatch)
        XCTAssertEqual(XCTWaiter.wait(for:[shortcutClosed],timeout:5),.completed,app.debugDescription)
        XCTAssertFalse(window.sheets.firstMatch.exists)
        XCTAssertTrue(window.toolbars.buttons["Updates"].exists,"D103 puts Updates in the last tab")
        for title in ["Recording", "Transcription", "Library", "Browser companion", "Updates"] {
            XCTAssertTrue(window.toolbars.buttons[title].exists,window.debugDescription)
        }
        window.toolbars.buttons["Updates"].click()
        let updatesToggle = window.descendants(matching:.any).matching(identifier:"settings-automatic-updates").firstMatch
        XCTAssertTrue(updatesToggle.waitForExistence(timeout:5),window.debugDescription)
        XCTAssertTrue(window.buttons["settings-check-updates"].exists,window.debugDescription)
        capture(window,name:"settings-updates")
        window.toolbars.buttons["Library"].click()
        XCTAssertTrue(window.buttons["settings-move-library"].waitForExistence(timeout:5))
        XCTAssertTrue(window.descendants(matching:.any)["settings-library-stats"].waitForExistence(timeout:10))
        capture(window,name:"settings-library")
        window.buttons["settings-move-library"].click()
        let chooser = app.windows["open-panel"]
        XCTAssertTrue(chooser.waitForExistence(timeout:5),app.debugDescription)
        app.typeKey(.escape,modifierFlags:[])
        let chooserClosed = XCTNSPredicateExpectation(predicate:NSPredicate(format:"exists == false"),object:chooser)
        XCTAssertEqual(XCTWaiter.wait(for:[chooserClosed],timeout:5),.completed,app.debugDescription)
        XCTAssertFalse(chooser.exists)
        let exportAll = window.buttons["settings-export-all-zip"]
        XCTAssertTrue(exportAll.waitForExistence(timeout:5),window.debugDescription)
        XCTAssertTrue(exportAll.isEnabled,window.debugDescription)
        exportAll.click()
        let savePresented = NSPredicate { _,_ in window.sheets.firstMatch.exists || app.windows["save-panel"].exists }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:savePresented,object:nil)],timeout:5),.completed,app.debugDescription)
        app.typeKey(.escape,modifierFlags:[])
        let saveClosed = NSPredicate { _,_ in !window.sheets.firstMatch.exists && !app.windows["save-panel"].exists }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:saveClosed,object:nil)],timeout:5),.completed,app.debugDescription)
        window.toolbars.buttons["Browser companion"].click()
        XCTAssertTrue(text("Setting up the connection…",in:window))
        XCTAssertFalse(window.buttons["browser-try-again"].exists)
        app.typeKey("w",modifierFlags:.command)
        app.typeKey(",",modifierFlags:.command)
        XCTAssertTrue(window.waitForExistence(timeout:5))
    }
    @MainActor func testLibrary() throws { try board("library", fixture: "main") }
    @MainActor func testFirstRun() throws { try board("first-run", fixture: "empty") }
    @MainActor func testFirstRunChangeFolderUsesLibraryChooserAndCancels() throws {
        let app = try launch("first-run",fixture:"empty"); defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        let pencil = window.buttons["first-run-change-folder"]
        XCTAssertTrue(pencil.waitForExistence(timeout:20),app.debugDescription)
        pencil.click()
        let chooser = app.windows["open-panel"]
        XCTAssertTrue(chooser.waitForExistence(timeout:5),app.debugDescription)
        app.typeKey(.escape,modifierFlags:[])
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(
            predicate:NSPredicate(format:"exists == false"),object:chooser)],timeout:5),.completed)
        XCTAssertTrue(pencil.isEnabled)
        XCTAssertTrue(text("Transcribed on this computer, kept in Music/Zirmeto",in:window))
    }
    @MainActor func testFirstRunHeroFitsMinimumWindow() throws {
        let app = try launch("first-run",fixture:"empty",extra:["-ZirmetoScreenshotSize","760x480"],language:"fr",locale:"fr_FR")
        defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        let record = window.buttons["first-run-record"]
        XCTAssertTrue(record.waitForExistence(timeout:20),app.debugDescription)
        XCTAssertTrue(record.isHittable,"Record stays reachable in the compact hero")
        for id in ["first-run-hero-title","first-run-hero-subtitle"] {
            let line = window.staticTexts[id]
            XCTAssertTrue(line.exists,app.debugDescription)
            XCTAssertTrue(window.frame.contains(line.frame),app.debugDescription)
            XCTAssertLessThan(line.frame.height,100,"The localized sentence stays on one line")
        }
    }

    @MainActor func testSearchClickOpensSidebarBeforeTyping() throws {
        let app = try launch("library",fixture:"main"); defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        let searchField = sidebarSearchField(in: window)
        XCTAssertTrue(searchField.waitForExistence(timeout:20),app.debugDescription)
        searchField.click()
        app.typeText("budget")
        let count = window.staticTexts["search-count"]
        XCTAssertTrue(count.waitForExistence(timeout:5),app.debugDescription)
        let value = NSPredicate { _,_ in searchField.value as? String == "budget" }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:value,object:nil)],timeout:5),.completed,app.debugDescription)
        // Move focus away from the active global search field, then verify both
        // ⌘F and ⌥⌘F refocus the sidebar search field while search is visible.
        let hit = window.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@","search-hit-")).firstMatch
        XCTAssertTrue(hit.waitForExistence(timeout:10),app.debugDescription)
        hit.click()
        window.descendants(matching:.any).matching(identifier:"search-date").firstMatch.click()
        XCTAssertTrue(app.menuItems["Any date"].waitForExistence(timeout:5),app.debugDescription)
        app.menuItems["Any date"].click()
        app.typeKey("f",modifierFlags:.command)
        app.typeText("s")
        let refocusedCmdF = NSPredicate { _,_ in searchField.value as? String == "budgets" }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:refocusedCmdF,object:nil)],timeout:5),.completed,"Cmd-F must refocus active global search: " + app.debugDescription)
        window.descendants(matching:.any).matching(identifier:"search-speaker").firstMatch.click()
        XCTAssertTrue(app.menuItems["Any speaker"].waitForExistence(timeout:5),app.debugDescription)
        app.menuItems["Any speaker"].click()
        app.typeKey("f",modifierFlags:[.option,.command])
        app.typeKey(.delete,modifierFlags:[])
        let refocusedOptCmdF = NSPredicate { _,_ in searchField.value as? String == "budget" }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:refocusedOptCmdF,object:nil)],timeout:5),.completed,"Opt-Cmd-F must refocus active global search: " + app.debugDescription)
        app.typeKey(.escape,modifierFlags:[])
        XCTAssertTrue(window.buttons["meeting-find-button"].firstMatch.waitForExistence(timeout:5))
        XCTAssertTrue(searchField.waitForExistence(timeout:5),app.debugDescription)
        searchField.click()
        app.typeText("Daniel")
        XCTAssertEqual(searchField.value as? String,"Daniel",app.debugDescription)
        app.typeKey(.escape,modifierFlags:[])
        app.typeKey("f",modifierFlags:.command)
        XCTAssertTrue(window.textFields["meeting-find"].waitForExistence(timeout:5))
        app.typeText("budget")
        XCTAssertEqual(window.textFields["meeting-find"].value as? String,"budget","Cmd-F searches this meeting")
    }
    @MainActor func testMeetingTranscriptSelectionAndCopy() throws {
        let app = try launch("meeting",fixture:"main"); defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        let turn = window.descendants(matching:.any).matching(NSPredicate(format:"identifier BEGINSWITH %@","meeting-turn-")).firstMatch
        XCTAssertTrue(turn.waitForExistence(timeout:20),app.debugDescription)
        // The text is to the right of the speaker column. Select with the
        // pointer, then use the real Edit actions through the responder chain.
        let start = turn.coordinate(withNormalizedOffset:CGVector(dx:0.35,dy:0.35))
        let end = turn.coordinate(withNormalizedOffset:CGVector(dx:0.80,dy:0.35))
        let initialPosition = visibleText(window.staticTexts["meeting-elapsed"])
        XCTAssertEqual(initialPosition,"3:12")
        start.press(forDuration:0.1,thenDragTo:end)
        XCTAssertEqual(visibleText(window.staticTexts["meeting-elapsed"]),initialPosition,"Dragging selects without seeking")
        app.menuBars.menuBarItems["Edit"].click()
        XCTAssertTrue(app.menuItems["Copy"].isEnabled,app.debugDescription)
        XCTAssertTrue(app.menuItems["Select All"].isEnabled,app.debugDescription)
        app.menuItems["Select All"].click()
        NSPasteboard.general.clearContents()
        app.typeKey("c",modifierFlags:.command)
        let copied = NSPredicate { _,_ in !(NSPasteboard.general.string(forType:.string) ?? "").isEmpty }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:copied,object:nil)],timeout:5),.completed)
        let text = NSPasteboard.general.string(forType:.string) ?? ""
        // Native Select All selects the focused text view (this first turn),
        // rather than unrelated turns elsewhere in the transcript.
        XCTAssertEqual(text,"Thanks for making the time. We wanted to go through the delivery dates before the end of the month.")
        XCTAssertFalse(text.contains("zirmeto-seek:"),"Copy carries readable words, not playback URLs")
        XCTAssertTrue(window.buttons["meeting-export"].firstMatch.exists,"Copy keeps the meeting open")
        start.click()
        // This exact sentence in the shared main fixture starts at 161000 ms (2:41 player time).
        let sought = NSPredicate { _,_ in self.visibleText(window.staticTexts["meeting-elapsed"]) == "2:41" }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:sought,object:nil)],timeout:5),.completed,"Selecting text must preserve click-to-seek: " + app.debugDescription)
    }
    @MainActor func testSearchBoardFiltersAndOpeningTheHit() throws {
        let app = try launch("search",fixture:"main"); defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"], count = window.staticTexts["search-count"]
        XCTAssertTrue(count.waitForExistence(timeout:20),window.debugDescription)
        let ready = NSPredicate { _,_ in self.visibleText(count) == "4 places in 3 meetings" }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:ready,object:nil)],timeout:10),.completed)
        XCTAssertFalse(window.buttons["Has summary"].exists)
        XCTAssertTrue(window.buttons["search-play"].exists)
        capture(window,name:"search")
        window.descendants(matching:.any).matching(identifier:"search-date").firstMatch.click()
        app.menuItems["Today"].click()
        let today = NSPredicate { _,_ in self.visibleText(count) == "2 places in 1 meeting" }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:today,object:nil)],timeout:5),.completed)
        window.descendants(matching:.any).matching(identifier:"search-date").firstMatch.click(); app.menuItems["Any date"].click()
        window.descendants(matching:.any).matching(identifier:"search-speaker").firstMatch.click(); app.menuItems["Dario"].click()
        let noHits = NSPredicate { _,_ in self.visibleText(count) == "0 places in 0 meetings" }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:noHits,object:nil)],timeout:5),.completed)
        window.descendants(matching:.any).matching(identifier:"search-speaker").firstMatch.click(); app.menuItems["Marta"].click()
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:ready,object:nil)],timeout:5),.completed)
        let hit = window.buttons.matching(NSPredicate(format:"identifier CONTAINS %@",":4:0")).firstMatch
        XCTAssertTrue(hit.exists); hit.click()
        window.buttons["search-open-meeting"].click()
        XCTAssertTrue(window.buttons["meeting-export"].firstMatch.waitForExistence(timeout:5))
        let revealed = NSPredicate { _,_ in self.visibleText(window.staticTexts["meeting-elapsed"]) == "14:32" }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:revealed,object:nil)],timeout:5),.completed,window.debugDescription)
        app.typeKey("f",modifierFlags:.command)
        let localFind = window.textFields["meeting-find"]
        XCTAssertTrue(localFind.waitForExistence(timeout:5))
        app.typeText("budget")
        XCTAssertEqual(localFind.value as? String,"budget","Cmd-F after opening a hit searches the meeting")
        let activeSearch = sidebarSearchField(in: window)
        XCTAssertTrue(activeSearch.waitForExistence(timeout:5),window.debugDescription)
        activeSearch.click()
        app.typeText("budget")
        XCTAssertEqual(activeSearch.value as? String,"budget")
        app.typeKey(.escape,modifierFlags:[])
        XCTAssertTrue(window.buttons["meeting-play"].waitForExistence(timeout:5),window.debugDescription)
    }
    @MainActor func testReceivedBoard() throws {
        let app = try launch("received",fixture:"received-only"); defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        XCTAssertTrue(window.buttons["meeting-find-button"].firstMatch.waitForExistence(timeout:20),window.debugDescription)
        XCTAssertTrue(window.staticTexts.matching(NSPredicate(format:"label CONTAINS %@ OR value CONTAINS %@","Imported · Transcribed on another device","Imported · Transcribed on another device")).firstMatch.exists,window.debugDescription)
        XCTAssertFalse(window.descendants(matching:.any)["received-folder-card"].exists)
        XCTAssertFalse(window.descendants(matching:.any)["meeting-status-badge"].exists)
        XCTAssertFalse(window.descendants(matching:.any)["import-summary"].exists)
        XCTAssertTrue(window.buttons["meeting-play"].isEnabled)
        XCTAssertTrue(text("Record your own meetings with the button above.",in:window))
        capture(window,name:"received")
    }
    @MainActor func testExportBoardAndKeyboardChoices() throws {
        let app = try launch("export",fixture:"main"); defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"], sheet = window.sheets.firstMatch
        XCTAssertTrue(sheet.buttons["export-confirm"].waitForExistence(timeout:20),app.debugDescription)
        XCTAssertEqual(sheet.frame.width,540,accuracy:2)
        XCTAssertEqual(selected(sheet.radioButtons["Zirmeto file .opus"]),true)
        XCTAssertFalse(sheet.radioButtons["Markdown .md"].isSelected)
        capture(window,name:"export")
        XCTAssertFalse(sheet.radioButtons["Plain text .txt"].exists)
        XCTAssertTrue(sheet.buttons["export-more-formats"].waitForExistence(timeout: 5), app.debugDescription)
        sheet.buttons["export-more-formats"].click()
        capture(window, name: "qa-export-more-formats")
        for label in ["Plain text .txt", "Subtitles .srt", "Subtitles .vtt"] {
            XCTAssertTrue(sheet.radioButtons[label].waitForExistence(timeout: 5), app.debugDescription)
            sheet.radioButtons[label].click()
            XCTAssertEqual(selected(sheet.radioButtons[label]), true)
            XCTAssertEqual(selected(sheet.radioButtons["Zirmeto file .opus"]), false)
        }
        sheet.radioButtons["Markdown .md"].click()
        XCTAssertEqual(selected(sheet.radioButtons["Markdown .md"]),true)
        app.typeKey(.escape,modifierFlags:[])
        let dismissed = NSPredicate { _,_ in !sheet.exists }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:dismissed,object:nil)],timeout:5),.completed,app.debugDescription)
        app.typeKey("e",modifierFlags:[.command,.shift])
        XCTAssertTrue(sheet.buttons["export-confirm"].waitForExistence(timeout:5))
        XCTAssertEqual(selected(sheet.radioButtons["Zirmeto file .opus"]),true)
        sheet.buttons["export-confirm"].click()
        // NSSavePanel is exposed as a sheet on some supported macOS versions.
        XCTAssertTrue(nativeSaveButton(in:app).waitForExistence(timeout:10),app.debugDescription)
        app.typeKey(.escape,modifierFlags:[])
        let saveButton = nativeSaveButton(in:app)
        let closed = NSPredicate { _,_ in !saveButton.exists }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:closed,object:nil)],timeout:5),.completed,app.debugDescription)
    }
    @MainActor private func nativeSaveButton(in app: XCUIApplication) -> XCUIElement {
        // App-wide queries also match the Touch Bar Save button. The panel
        // itself may be exposed as either a sheet or a window.
        app.descendants(matching:.any).matching(identifier:"save-panel").firstMatch.buttons["OKButton"]
    }
    @MainActor func testExportReceivedAudioThroughAFileOnlySaveGrant() throws {
        // Keep the 52-minute board fixture out of this publication test. The
        // received fixture copies genuine Opus packets through the same saver.
        let app = try launch("received",fixture:"received-only"); defer { app.terminate() }
        XCTAssertTrue(app.buttons["meeting-play"].waitForExistence(timeout:20),app.debugDescription)
        app.typeKey("e",modifierFlags:[.command,.shift])
        XCTAssertTrue(app.buttons["export-confirm"].waitForExistence(timeout:10),app.debugDescription)
        app.buttons["export-choose-folder"].click()
        XCTAssertTrue(nativeSaveButton(in:app).waitForExistence(timeout:10),app.debugDescription)
        // The runner can create/inspect its own folder; Zirmeto receives a
        // file-only Powerbox grant, with no added entitlement or directory grant.
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZirmetoPanelExport-" + UUID().uuidString)
        try FileManager.default.createDirectory(at:destination,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer { try? FileManager.default.removeItem(at:destination) }
        app.typeKey("g",modifierFlags:[.command,.shift])
        app.typeText(destination.path); app.typeKey(.return,modifierFlags:[])
        nativeSaveButton(in:app).click()
        XCTAssertTrue(app.buttons["export-confirm"].waitForExistence(timeout:10),app.debugDescription)
        XCTAssertFalse(nativeSaveButton(in:app).exists,"Choose is the sole Save panel")
        app.buttons["export-confirm"].click()
        let output = destination.appendingPathComponent("Onboarding walkthrough.opus")
        let saved = NSPredicate { _,_ in FileManager.default.fileExists(atPath:output.path) }
        let result = XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:saved,object:nil)],timeout:20)
        if result != .completed {
            let screenshot = XCTAttachment(screenshot:app.screenshot()); screenshot.name = "save-panel-failure"; screenshot.lifetime = .keepAlways; add(screenshot)
        }
        XCTAssertEqual(result,.completed,app.debugDescription + "\nDestination: " + String(describing:try? FileManager.default.contentsOfDirectory(atPath:destination.path)))
        XCTAssertTrue(app.staticTexts["export-success"].waitForExistence(timeout:10),app.debugDescription)
        XCTAssertTrue(app.buttons["export-show"].exists)
        XCTAssertFalse(nativeSaveButton(in:app).exists)
        capture(app.windows["zirmeto-library-window"],name:"export-success")
        let bytes = try Data(contentsOf:output)
        XCTAssertEqual(bytes.prefix(4),Data("OggS".utf8))
        XCTAssertNotNil(bytes.range(of:Data("CASSINI_FORMAT=org.cassini.portable-meeting/1".utf8)))
    }
    @MainActor func testRecordingBoard() throws {
        let app = try launch("recording",fixture:"main"); defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        XCTAssertTrue(window.staticTexts["recording-title"].waitForExistence(timeout:20),app.debugDescription)
        XCTAssertTrue(text("00:12:48",in:window))
        XCTAssertEqual(visibleText(window.staticTexts["recording-date"]),"Today, 14:05")
        let title = window.staticTexts["recording-title"]
        let timer = window.staticTexts["recording-big-timer"]
        let stop = window.buttons["recording-page-stop"]
        let sources = window.buttons["recording-sources-button"]
        XCTAssertGreaterThan(title.frame.minX - window.frame.minX,400,"Recording stays beside the Library list")
        XCTAssertLessThan(title.frame.minY,timer.frame.minY,"Heading precedes the compact timer")
        XCTAssertEqual(stop.frame.height,30,accuracy:1)
        XCTAssertEqual(stop.label,"Stop")
        XCTAssertTrue(sources.exists)
        XCTAssertTrue(text("No sound. Check your sound settings.",in:window))
        XCTAssertTrue(window.buttons["recording-check-microphone"].exists)
        let exact = NSPredicate { _,_ in abs(window.frame.width - 1120) < 0.1 && abs(window.frame.height - 720) < 0.1 }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:exact,object:nil)],timeout:10),.completed)
        XCTAssertFalse(window.textViews["recording-notes"].exists)
        XCTAssertFalse(text("Pinned to the moment you type it.",in:window))
        capture(window,name:"recording")
        XCTAssertFalse(window.staticTexts["library-toolbar-title"].exists)
        XCTAssertGreaterThanOrEqual(window.buttons["recording-more-actions"].frame.maxX,window.frame.maxX - 48)
        XCTAssertFalse(window.staticTexts["recording-header-title"].exists)
        XCTAssertFalse(window.buttons["recording-back"].exists)
        XCTAssertTrue(window.buttons["toolbar-import"].firstMatch.exists)
        sources.click()
        XCTAssertTrue(window.buttons["recording-change-sources"].waitForExistence(timeout:5))
        XCTAssertTrue(text("Listening inside your browser · 4 voices",in:window))
        XCTAssertTrue(window.buttons["Change what is recorded"].isEnabled)
        for id in ["recording-microphone-meter","recording-others-meter"] {
            XCTAssertGreaterThanOrEqual(window.progressIndicators[id].frame.width,96)
        }
        app.typeKey(.escape,modifierFlags:[])
        let liveRow = window.outlines.staticTexts.matching(identifier:"meeting-Recording-a0000000-0000-4000-8000-000000000003").firstMatch
        let savedRow = window.outlines.staticTexts.matching(identifier:"meeting-Recording-a0000000-0000-4000-8000-000000000002").firstMatch
        savedRow.click()
        XCTAssertTrue(window.buttons["meeting-find-button"].firstMatch.waitForExistence(timeout:5))
        liveRow.click()
        XCTAssertTrue(title.waitForExistence(timeout:5))
        app.typeKey(XCUIKeyboardKey(rawValue:"\u{F70D}"),modifierFlags:.shift)
        let keyboardMenu = app.menuItems["library-keyboard-rename"]
        XCTAssertTrue(keyboardMenu.waitForExistence(timeout:5),"Live selection retains the Library keyboard menu")
        app.typeKey(.escape,modifierFlags:[])
        let dismissed = NSPredicate { _,_ in !keyboardMenu.exists }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:dismissed,object:nil)],timeout:5),.completed)
        app.typeKey("f",modifierFlags:[.option,.command])
        XCTAssertTrue(sidebarSearchField(in: window).waitForExistence(timeout:5))
        app.typeText("budget")
        XCTAssertTrue(window.staticTexts["search-count"].waitForExistence(timeout:5))
        app.typeKey(.escape,modifierFlags:[])
        XCTAssertTrue(title.waitForExistence(timeout:5),"Search cancellation preserves the live pane")
        app.typeKey("[",modifierFlags:.command)
        XCTAssertTrue(title.exists,"Back preserves the selected live pane")
    }
    @MainActor func testKeyboardSelectionOfRecordingRetiresSavedCommands() throws {
        let app = try launch("recording", fixture: "main"); defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        XCTAssertTrue(window.staticTexts["recording-title"].waitForExistence(timeout: 20))
        let saved = window.outlines.staticTexts.matching(identifier: "meeting-Recording-a0000000-0000-4000-8000-000000000002").firstMatch
        saved.click()
        XCTAssertTrue(window.buttons["meeting-export"].firstMatch.waitForExistence(timeout: 5))
        app.typeKey(.upArrow, modifierFlags: [])
        XCTAssertTrue(window.staticTexts["recording-title"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(window.buttons["meeting-export"].firstMatch.exists)
        app.menuBars.menuBarItems["File"].click()
        XCTAssertFalse(app.menuItems["Move to Trash"].isEnabled)
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey(.delete, modifierFlags: .command)
        XCTAssertTrue(window.staticTexts["recording-title"].exists)
        XCTAssertTrue(saved.exists, "The previously open saved meeting survives Command-Delete")
    }

    @MainActor func testRecordingNonSilentBoard() throws {
        let app = try launch("recording",fixture:"main",extra:["-ZirmetoSilentMicrophone","NO"])
        defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        XCTAssertTrue(window.staticTexts["recording-title"].waitForExistence(timeout:20))
        XCTAssertFalse(window.buttons["recording-check-microphone"].exists)
        XCTAssertFalse(window.staticTexts["library-toolbar-title"].exists)
        XCTAssertGreaterThanOrEqual(window.buttons["recording-more-actions"].frame.maxX,window.frame.maxX - 48)
        capture(window,name:"recording-non-silent")
        window.buttons["recording-sources-button"].click()
        for id in ["recording-microphone-meter","recording-others-meter"] {
            XCTAssertTrue(window.progressIndicators[id].waitForExistence(timeout:5))
            XCTAssertGreaterThanOrEqual(window.progressIndicators[id].frame.width,96)
        }
    }
    @MainActor func testRecordingEditedTitleSurvivesSavedSelection() throws {
        let app = try launch("first-run",fixture:"empty",extra:["--fixture-library-recording","-ZirmetoCaptureID",UUID().uuidString,"-ZirmetoHoldFinalization","YES"])
        defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        XCTAssertTrue(window.buttons["first-run-record"].waitForExistence(timeout:20))
        window.buttons["first-run-record"].click()
        XCTAssertTrue(window.sheets.buttons["record-first-start"].waitForExistence(timeout:10))
        window.sheets.checkBoxes["Don’t show again"].click()
        window.sheets.buttons["record-first-start"].click()
        let title = window.staticTexts["recording-title"]
        XCTAssertTrue(title.waitForExistence(timeout:10))
        let editor = window.textFields["recording-title-editor"]
        title.click()
        XCTAssertTrue(editor.waitForExistence(timeout:5))
        app.typeKey("a",modifierFlags:.command); editor.typeText("Saved meeting for switch"); app.typeKey(.return,modifierFlags:[])
        window.buttons["recording-page-stop"].click()
        XCTAssertTrue(window.buttons["recording-fixture-finish"].waitForExistence(timeout:5))
        window.buttons["recording-fixture-finish"].click()
        let saved = NSPredicate { _,_ in window.buttons["meeting-play"].exists && window.buttons["meeting-play"].isEnabled }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:saved,object:nil)],timeout:10),.completed)
        app.typeKey("r",modifierFlags:.command)
        XCTAssertTrue(title.waitForExistence(timeout:10))
        title.click()
        XCTAssertTrue(editor.waitForExistence(timeout:5))
        app.typeKey("a",modifierFlags:.command); editor.typeText("Title retained across selection"); app.typeKey(.return,modifierFlags:[])
        let liveRow = window.outlines.staticTexts["Title retained across selection"]
        XCTAssertTrue(liveRow.waitForExistence(timeout:10))
        window.outlines.staticTexts["Saved meeting for switch"].click()
        XCTAssertTrue(window.buttons["meeting-find-button"].firstMatch.waitForExistence(timeout:5))
        liveRow.click()
        XCTAssertTrue(title.waitForExistence(timeout:5))
        XCTAssertEqual(visibleText(title),"Title retained across selection")
        window.buttons["recording-page-stop"].click()
        XCTAssertTrue(title.exists,"Stop retains the live pane while Saving starts")
        XCTAssertTrue(window.staticTexts["Saving…"].waitForExistence(timeout:5))
        // Re-select while the producer is flushing; completion must stay in split.
        window.outlines.staticTexts["Saved meeting for switch"].click()
        liveRow.click()
        window.buttons["recording-fixture-finish"].click()
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:saved,object:nil)],timeout:10),.completed)
        XCTAssertFalse(window.buttons["meeting-back"].exists)
    }
    @MainActor func testRecordingTitleAndHiddenControls() throws {
        let app = try launch("first-run",fixture:"empty",extra:["--fixture-library-recording","-ZirmetoCaptureID",UUID().uuidString])
        defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        XCTAssertTrue(waitForPresent(window.buttons["first-run-record"],timeout:20))
        window.buttons["first-run-record"].click()
        XCTAssertTrue(waitForPresent(window.sheets.buttons["record-first-start"],timeout:10))
        window.sheets.checkBoxes["Don’t show again"].click()
        window.sheets.buttons["record-first-start"].click()
        let title = window.staticTexts["recording-title"]
        XCTAssertTrue(waitForPresent(title,timeout:10),app.debugDescription)
        app.menuBars.menuBarItems["File"].click()
        XCTAssertFalse(app.menuItems["Rename…"].isEnabled,"Use the Recording page field while live")
        app.typeKey(.escape,modifierFlags:[])
        let openRecording = window.buttons["recording-open-current"]
        let openLabel = openRecording.label
        XCTAssertTrue(openLabel.hasPrefix("Open recording, "))
        XCTAssertEqual(window.buttons["recording-stop"].label,"Stop recording")
        for key in ["w","q"] {
            app.typeKey(key,modifierFlags:.command)
            XCTAssertTrue(waitForPresent(window.sheets.staticTexts["A recording is running"],timeout:10),app.debugDescription)
            app.typeKey(.escape,modifierFlags:[])
            let stayed = NSPredicate { _,_ in window.exists && !window.sheets.firstMatch.exists && window.buttons["recording-page-stop"].exists }
            XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:stayed,object:nil)],timeout:5),.completed,app.debugDescription)
        }
        let labelUpdated = NSPredicate(format:"exists == true AND label BEGINSWITH %@ AND label != %@", "Open recording, ", openLabel)
        let update = XCTNSPredicateExpectation(predicate:labelUpdated,object:openRecording)
        XCTAssertEqual(XCTWaiter.wait(for:[update],timeout:5),.completed,"Elapsed accessible time advances while the recording runs")
        let editor = window.textFields["recording-title-editor"]
        title.click()
        XCTAssertTrue(editor.waitForExistence(timeout:5))
        app.typeKey("a",modifierFlags:.command); editor.typeText("Title from the live page"); app.typeKey(.return,modifierFlags:[])
        XCTAssertFalse(window.textViews["recording-notes"].exists)
        app.typeKey("f",modifierFlags:[.option,.command])
        XCTAssertTrue(sidebarSearchField(in: window).waitForExistence(timeout:5))
        app.typeText("Title")
        XCTAssertTrue(window.staticTexts["search-count"].waitForExistence(timeout:5))
        app.typeKey(.escape,modifierFlags:[])
        // The recording remains a Library pane across the title's scan refresh.
        let renamedRow = window.outlines.staticTexts.matching(NSPredicate(
            format:"label == %@ OR value == %@","Title from the live page","Title from the live page")).firstMatch
        XCTAssertTrue(renamedRow.waitForExistence(timeout:10),window.debugDescription)
        XCTAssertTrue(title.exists)
        window.buttons["recording-open-current"].click()
        XCTAssertTrue(waitForPresent(title,timeout:10))
        XCTAssertEqual(visibleText(title),"Title from the live page")
        XCTAssertFalse(window.textViews["recording-notes"].exists)
        app.typeKey("q",modifierFlags:.command)
        XCTAssertTrue(waitForPresent(window.sheets.buttons["Keep recording"],timeout:10),app.debugDescription)
        window.sheets.buttons["Keep recording"].click()
        let backgrounded = NSPredicate { _,_ in !window.exists }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:backgrounded,object:nil)],timeout:10),.completed,app.debugDescription)
        let status = app.descendants(matching:.any)["recording-menu-bar"]
        XCTAssertTrue(waitForPresent(status,timeout:10),app.debugDescription); status.click()
        let payload = app.staticTexts["recording-menu-fixture-payload"]
        XCTAssertTrue(waitForPresent(payload,timeout:10),app.debugDescription)
        let json = try XCTUnwrap(payload.value as? String)
        let data = try XCTUnwrap(json.data(using:.utf8))
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with:data) as? [String:Any])
        XCTAssertEqual(body["assertionHeld"] as? Bool,true)
        XCTAssertEqual(body["title"] as? String,"Title from the live page")
        XCTAssertEqual(body["noSleep"] as? String,"Your Mac will not sleep while Zirmeto records.")
        let actions = try XCTUnwrap(body["actions"] as? [[String:Any]])
        XCTAssertEqual(actions.compactMap { $0["id"] as? String },["markMoment","stop","open","settings","quit"])
        XCTAssertEqual(actions.first(where: { ($0["id"] as? String) == "markMoment" })?["shortcut"] as? String,"⇧⌘M")
        XCTAssertEqual(actions.first(where: { ($0["id"] as? String) == "stop" })?["shortcut"] as? String,"⌥⌘R")
        let dump = XCTAttachment(data:data,uniformTypeIdentifier:"public.json")
        dump.name = "recording-menu.json"; dump.lifetime = .keepAlways; add(dump)
        app.buttons["recording-menu-open"].click()
        XCTAssertTrue(waitForPresent(title,timeout:10))
        app.typeKey("h",modifierFlags:.command)
        let finder = XCUIApplication(bundleIdentifier:"com.apple.finder"); finder.activate()
        finder.typeKey("r",modifierFlags:[.option,.command])
        app.activate()
        let saved = NSPredicate { _,_ in window.buttons["meeting-play"].exists && window.buttons["meeting-play"].isEnabled }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:saved,object:nil)],timeout:15),.completed,app.debugDescription)
        XCTAssertFalse(window.buttons["recording-stop"].exists)
        let notified = NSPredicate { _,_ in
            let value = window.staticTexts["recording-notification-fixture"]
            return (value.value as? String ?? value.label).contains("Recording saved: Title from the live page")
        }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:notified,object:nil)],timeout:5),.completed,"The global shortcut posts feedback after the file is saved")
        // Start from another app too; persisted first-record consent is reused.
        app.typeKey("h",modifierFlags:.command); finder.activate()
        finder.typeKey("r",modifierFlags:[.option,.command]); app.activate()
        XCTAssertTrue(waitForPresent(window.buttons["recording-stop"],timeout:10),app.debugDescription)
        XCTAssertFalse(window.sheets.firstMatch.exists)
        window.buttons["recording-stop"].click()
    }
    @MainActor func testRecordFirstBoard() throws {
        let app = try launch("record-first", fixture: "first-record"); defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        XCTAssertTrue(window.sheets.staticTexts["Before you record"].waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertTrue(window.sheets.checkBoxes["Don’t show again"].exists)
        XCTAssertTrue(window.sheets.buttons["record-first-start"].exists)
        XCTAssertTrue(text("macOS asks you to allow this.", in: window.sheets.firstMatch))
        XCTAssertFalse(text("macOS asks you to allow this next.",in:window.sheets.firstMatch))
        let explanation = window.sheets.staticTexts["The others in your meeting app, so they are on the recording too."]
        XCTAssertTrue(explanation.exists)
        XCTAssertTrue(window.sheets.firstMatch.frame.contains(explanation.frame), "The plain explanation fits inside the sheet")
        XCTAssertTrue(window.sheets.staticTexts["Not sure it hears both?"].exists)
        XCTAssertTrue(window.sheets.buttons["record-first-test"].isHittable)
        XCTAssertEqual(window.sheets.buttons["record-first-test"].label, "Test")
        XCTAssertEqual(window.toolbars.staticTexts.matching(NSPredicate(format: "value == %@ OR label == %@", "Library", "Library")).count,0)
        XCTAssertTrue(window.descendants(matching:.any).matching(identifier:"first-run-library").firstMatch.exists,
                      "First-run consent keeps Library as an accessibility heading")
        capture(window, name: "record-first")
        XCTAssertEqual(window.frame.width, 1120, accuracy: 0.1)
        XCTAssertEqual(window.frame.height, 720, accuracy: 0.1)
        window.sheets.buttons["Not now"].click()
        XCTAssertFalse(window.buttons["recording-stop"].exists)
    }
    @MainActor func testQASettingsPagesAndSavedVoicesMenu() throws {
        let app = try launch("settings-recording", fixture: "empty", extra: ["-ZirmetoSettingsID", UUID().uuidString])
        defer { app.terminate() }
        let window = app.windows["zirmeto-settings-window"]
        XCTAssertTrue(window.buttons["settings-change-shortcut"].waitForExistence(timeout: 20), app.debugDescription)
        for title in ["Recording", "Transcription", "Library", "Browser companion", "Updates"] {
            window.toolbars.buttons[title].click()
            capture(window, name: "qa-settings-" + title)
        }
        app.menuBars.menuBarItems["Zirmeto"].click()
        let voices = app.menuItems["Saved Voices…"]
        XCTAssertTrue(voices.waitForExistence(timeout: 5), app.debugDescription)
        voices.click()
        let back = window.buttons["Back to Transcription settings"]
        XCTAssertTrue(back.waitForExistence(timeout: 10), app.debugDescription)
        capture(window, name: "qa-saved-voices")
        back.click()
        XCTAssertTrue(window.descendants(matching: .any)["settings-cohere-row"].waitForExistence(timeout: 5), app.debugDescription)
    }

    /// D-1055: retain rendered evidence without navigating away to refresh a row.
    /// Inputs are generated PCM; this checks the app workflow, not hardware consent.
    @MainActor func testQAConsecutiveRecordingsRetireLiveRows() throws {
        let app = try launch("first-run", fixture: "empty", extra: [
            "--fixture-library-recording", "-ZirmetoCaptureID", UUID().uuidString
        ])
        defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        XCTAssertTrue(window.buttons["first-run-record"].waitForExistence(timeout: 20), app.debugDescription)
        capture(window, name: "qa-first-launch")
        for number in 1...2 {
            app.typeKey("r", modifierFlags: .command)
            let start = window.sheets.buttons["record-first-start"]
            XCTAssertTrue(start.waitForExistence(timeout: 10), app.debugDescription)
            capture(window, name: "qa-consent-\(number)")
            start.click()
            XCTAssertTrue(window.buttons["recording-stop"].waitForExistence(timeout: 10), app.debugDescription)
            let advanced = NSPredicate { _, _ in self.recordedSeconds(window) >= 2 }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: advanced, object: nil)], timeout: 10), .completed)
            capture(window, name: "qa-live-\(number)")
            XCTAssertEqual(meetingRowCount(window, prefix: "meeting-Recording-"), number, window.debugDescription)
            window.buttons["recording-stop"].click()
            let saved = NSPredicate { _, _ in
                window.buttons["meeting-play"].exists && window.buttons["meeting-play"].isEnabled
                    && !window.staticTexts["Saving…"].exists
            }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: saved, object: nil)], timeout: 15), .completed, app.debugDescription)
            // Capture BEFORE another selection/search/relaunch could repair SwiftUI caching.
            capture(window, name: "qa-immediate-saved-\(number)")
            XCTAssertFalse(window.buttons["recording-stop"].exists)
            XCTAssertEqual(meetingRowCount(window, prefix: "meeting-Recording-"), number)
            let stale = window.outlines.staticTexts.matching(NSPredicate(format: "value BEGINSWITH %@ OR label BEGINSWITH %@", "Recording ", "Recording "))
            XCTAssertEqual(stale.count, 0, window.debugDescription)
        }
    }

    @MainActor func testQAImportFormatsThroughOpenPanel() throws {
        let app = try launch("first-run", fixture: "empty", extra: [
            "--fixture-library-recording", "-ZirmetoCaptureID", UUID().uuidString
        ])
        defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        XCTAssertTrue(window.buttons["first-run-record"].waitForExistence(timeout: 20))
        let fixtures = try fixtureDirectory()
        for name in ["tone-wav.wav", "tone-m4a.m4a", "tone-mp3.mp3", "tone-flac.flac", "tone-opus.opus"] {
            let before = meetingRowIdentifiers(window, prefix: "meeting-Received-")
            let file = fixtures.appendingPathComponent("qa-imports/" + name)
            let expectedTitle = file.deletingPathExtension().lastPathComponent
            app.typeKey("o", modifierFlags: .command)
            let panel = app.windows["open-panel"]
            XCTAssertTrue(panel.waitForExistence(timeout: 10), app.debugDescription)
            app.typeKey("g", modifierFlags: [.command, .shift])
            app.typeText(file.path)
            app.typeKey(.return, modifierFlags: [])
            let open = app.buttons["Open"].firstMatch
            XCTAssertTrue(open.waitForExistence(timeout: 5), app.debugDescription)
            capture(panel, name: "qa-import-picker-\(name)")
            open.click()
            let imported = NSPredicate { _, _ in
                let added = self.meetingRowIdentifiers(window, prefix: "meeting-Received-").subtracting(before)
                guard added.count == 1, let identifier = added.first else { return false }
                let fragments = window.outlines.staticTexts.matching(identifier: identifier).allElementsBoundByIndex
                let nativeRow = window.outlines.outlineRows.containing(.staticText, identifier: identifier).firstMatch
                return nativeRow.exists && nativeRow.isSelected
                    && self.hasWindowTitle(expectedTitle, in: window)
                    && window.buttons["meeting-play"].exists
                    && !fragments.isEmpty && fragments.allSatisfy { self.sidebarVisible($0, in: window) }
            }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: imported, object: nil)], timeout: 20), .completed, app.debugDescription)
            XCTAssertTrue(hasWindowTitle(expectedTitle, in: window))
            XCTAssertTrue(text("Imported", in: window), window.debugDescription)
            capture(window, name: "qa-imported-\(name)")
        }
        // A mixed batch must preserve successful imports and expose the failed
        // item, without manufacturing a meeting from a truncated container.
        let batch = FileManager.default.temporaryDirectory.appendingPathComponent("ZirmetoQABatch-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: batch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: batch) }
        try FileManager.default.copyItem(at: fixtures.appendingPathComponent("qa-imports/tone-wav.wav"), to: batch.appendingPathComponent("duplicate.wav"))
        try FileManager.default.copyItem(at: fixtures.appendingPathComponent("qa-imports/tone-batch.wav"), to: batch.appendingPathComponent("tone-batch.wav"))
        try Data("fLaC".utf8).write(to: batch.appendingPathComponent("truncated.flac"))
        app.typeKey("o", modifierFlags: .command)
        let panel = app.windows["open-panel"]
        XCTAssertTrue(panel.waitForExistence(timeout: 10))
        app.typeKey("g", modifierFlags: [.command, .shift])
        app.typeText(batch.path + "/")
        app.typeKey(.return, modifierFlags: [])
        // Go to Folder leaves the folder selected in the preceding column.
        // Focus a file before Select All so Open receives the batch contents.
        let firstFile = panel.textFields.matching(NSPredicate(format: "value == %@", "duplicate.wav")).firstMatch
        XCTAssertTrue(firstFile.waitForExistence(timeout: 5), app.debugDescription)
        firstFile.click()
        app.typeKey("a", modifierFlags: .command)
        XCTAssertTrue(panel.buttons["Open"].isEnabled, app.debugDescription)
        capture(panel, name: "qa-mixed-batch-picker")
        panel.buttons["Open"].click()
        // SwiftUI propagates the card identifier over its child button's ID.
        let failed = window.outlines.buttons.matching(NSPredicate(
            format: "identifier == %@ AND label == %@", "failed-import-truncated.flac", "Done"
        )).firstMatch
        let completed = NSPredicate { _, _ in
            self.meetingRowCount(window, prefix: "meeting-Received-") == 6
                && self.sidebarVisible(failed, in: window)
                && window.staticTexts.matching(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@",
                    "Skipped 1 duplicate", "Skipped 1 duplicate")).firstMatch.exists
        }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: completed, object: nil)], timeout: 30), .completed, app.debugDescription)
        // No manual scrolling: Done and every fragment of the attention card
        // must be inside the live sidebar viewport below All/Starred.
        let card = window.outlines.descendants(matching: .any).matching(identifier: "failed-import-truncated.flac")
        XCTAssertGreaterThan(card.count, 0)
        for fragment in card.allElementsBoundByIndex {
            XCTAssertTrue(sidebarVisible(fragment, in: window), fragment.debugDescription)
        }
        capture(window, name: "qa-mixed-batch-failure")
        failed.click()
        let dismissed = NSPredicate { _, _ in !failed.exists }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: dismissed, object: nil)], timeout: 5), .completed)
        capture(window, name: "qa-mixed-batch-dismissed")

        // Back up all six imported meetings through the actual Save panel,
        // then restore the resulting archive into a different fresh Library.
        let backupDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("ZirmetoQABackup-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: backupDirectory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: backupDirectory) }
        app.menuBars.menuBarItems["File"].click()
        let exportAll = app.menuItems["Export All as ZIP…"]
        XCTAssertTrue(exportAll.isEnabled, app.debugDescription)
        exportAll.click()
        XCTAssertTrue(nativeSaveButton(in: app).waitForExistence(timeout: 10), app.debugDescription)
        app.typeKey("g", modifierFlags: [.command, .shift])
        app.typeText(backupDirectory.path + "/")
        app.typeKey(.return, modifierFlags: [])
        // The Save panel's AX container alone renders an empty backing view.
        // Capture its parent window, including the attached native sheet.
        capture(window, name: "qa-backup-save-panel")
        nativeSaveButton(in: app).click()
        let receipt = window.staticTexts["export-zip-success"]
        XCTAssertTrue(receipt.waitForExistence(timeout: 30), app.debugDescription)
        XCTAssertTrue(visibleText(receipt).contains("6"), receipt.debugDescription)
        capture(window, name: "qa-backup-exported")
        let archives = try FileManager.default.contentsOfDirectory(at: backupDirectory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "zip" }
        XCTAssertEqual(archives.count, 1)
        let archive = try XCTUnwrap(archives.first)
        XCTAssertGreaterThan(try Data(contentsOf: archive).count, 0)
        app.terminate()

        let restoredApp = try launch("first-run", fixture: "empty", extra: [
            "--fixture-library-recording", "-ZirmetoCaptureID", UUID().uuidString
        ])
        defer { restoredApp.terminate() }
        let restoredWindow = restoredApp.windows["zirmeto-library-window"]
        XCTAssertTrue(restoredWindow.buttons["first-run-record"].waitForExistence(timeout: 20))
        capture(restoredWindow, name: "qa-backup-fresh-library")
        restoredApp.typeKey("o", modifierFlags: .command)
        let restorePanel = restoredApp.windows["open-panel"]
        XCTAssertTrue(restorePanel.waitForExistence(timeout: 10), restoredApp.debugDescription)
        restoredApp.typeKey("g", modifierFlags: [.command, .shift])
        restoredApp.typeText(archive.path)
        restoredApp.typeKey(.return, modifierFlags: [])
        capture(restorePanel, name: "qa-backup-import-panel")
        restorePanel.buttons["Open"].click()
        let restored = NSPredicate { _, _ in
            self.meetingRowCount(restoredWindow, prefix: "meeting-Received-") == 6
                && restoredWindow.buttons["meeting-play"].exists
        }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: restored, object: nil)], timeout: 30), .completed, restoredApp.debugDescription)
        capture(restoredWindow, name: "qa-backup-restored")
        XCTAssertTrue(text("Imported", in: restoredWindow), restoredWindow.debugDescription)
    }

    private func sidebarVisible(_ element: XCUIElement, in window: XCUIElement) -> Bool {
        guard element.exists, element.isHittable else { return false }
        let filters = window.descendants(matching: .any)["library-filters"]
        let outline = window.outlines.firstMatch
        guard filters.exists, outline.exists else { return false }
        let viewport = outline.frame.intersection(window.frame)
        let frame = element.frame
        return !frame.isEmpty && viewport.contains(frame) && frame.minY >= filters.frame.maxY
    }

    private func meetingRowIdentifiers(_ window: XCUIElement, prefix: String) -> Set<String> {
        // A row's title, duration and badge share an identifier.
        let fragments = window.outlines.staticTexts.matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix))
        return Set(fragments.allElementsBoundByIndex.map(\.identifier))
    }

    private func meetingRowCount(_ window: XCUIElement, prefix: String) -> Int {
        meetingRowIdentifiers(window, prefix: prefix).count
    }

    @MainActor func testCaptureWritesIntoLibraryAndSaves() throws {
        let id = UUID().uuidString
        let app = try launch("first-run", fixture: "empty", extra: ["--fixture-library-recording", "-ZirmetoCaptureID", id,"-ZirmetoHoldFinalization","YES"])
        defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        XCTAssertTrue(window.buttons["first-run-record"].waitForExistence(timeout: 20), app.debugDescription)
        window.buttons["first-run-record"].click()
        XCTAssertTrue(window.sheets.buttons["record-first-start"].waitForExistence(timeout: 10))
        window.sheets.buttons["record-first-start"].click()
        XCTAssertTrue(window.buttons["recording-stop"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertEqual(app.windows.count, 1)
        XCTAssertFalse(app.windows["open-panel"].exists)
        let sources = window.buttons["recording-sources-button"]
        XCTAssertTrue(sources.waitForExistence(timeout: 5), window.debugDescription)
        sources.click()
        let mic = window.progressIndicators["recording-microphone-meter"]
        let output = window.progressIndicators["recording-others-meter"]
        XCTAssertTrue(mic.waitForExistence(timeout: 5), window.debugDescription)
        XCTAssertTrue(output.waitForExistence(timeout: 5), window.debugDescription)
        func value(_ meter: XCUIElement) -> Double {
            (meter.value as? NSNumber)?.doubleValue ?? Double(meter.value as? String ?? "") ?? .nan
        }
        let meterReady = NSPredicate { _, _ in abs(value(mic) - 0.12) < 0.005 && abs(value(output) - 0.38) < 0.005 }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: meterReady, object: nil)], timeout: 5), .completed, window.debugDescription)
        app.typeKey(.escape, modifierFlags: [])
        window.buttons["recording-stop"].click()
        XCTAssertTrue(window.staticTexts["recording-title"].exists,"Keep the recording pane during tail flush")
        XCTAssertFalse(window.buttons["preview-play"].exists)
        XCTAssertTrue(window.staticTexts["Saving…"].waitForExistence(timeout: 5), window.debugDescription)
        XCTAssertTrue(window.buttons["recording-fixture-finish"].waitForExistence(timeout:5))
        window.buttons["recording-fixture-finish"].click()
        let saved = NSPredicate { _, _ in window.buttons["meeting-play"].exists && window.buttons["meeting-play"].isEnabled && !window.staticTexts["Saving…"].exists }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: saved, object: nil)], timeout: 10), .completed, window.debugDescription)
        XCTAssertFalse(window.buttons["recording-stop"].exists)
        XCTAssertFalse(app.windows["open-panel"].exists)
    }
    @MainActor func testRecordFirstPreferenceSurvivesRelaunch() throws {
        let extra = ["--fixture-library-recording", "-ZirmetoCaptureID", UUID().uuidString]
        var app = try launch("first-run", fixture: "empty", extra: extra)
        defer { if app.state != .notRunning { app.terminate() } }
        var window = app.windows["zirmeto-library-window"]
        XCTAssertTrue(window.buttons["first-run-record"].waitForExistence(timeout: 20))
        window.buttons["first-run-record"].click()
        let checkbox = window.sheets.checkBoxes["Don’t show again"]
        XCTAssertTrue(checkbox.waitForExistence(timeout: 10)); checkbox.click()
        window.sheets.buttons["Not now"].click()
        app.terminate()
        app = try launch("first-run", fixture: "empty", extra: extra)
        window = app.windows["zirmeto-library-window"]
        XCTAssertTrue(window.buttons["first-run-record"].waitForExistence(timeout: 20))
        app.typeKey("r", modifierFlags: .command)
        XCTAssertTrue(window.buttons["recording-stop"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(window.sheets.firstMatch.exists)
        app.typeKey("r", modifierFlags: .command)
        let saved = NSPredicate { _, _ in window.buttons["meeting-play"].exists && window.buttons["meeting-play"].isEnabled && !window.staticTexts["Saving…"].exists }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: saved, object: nil)], timeout: 10), .completed)
    }
    @MainActor func testDiskReserveStopsAndKeepsTheRecording() throws {
        let extra = ["--fixture-library-recording", "-ZirmetoCaptureID", UUID().uuidString,
                     "-ZirmetoDiskFree", "1073741824", "-ZirmetoDiskTotal", "10000000000"]
        let app = try launch("first-run", fixture: "empty", extra: extra); defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        XCTAssertTrue(window.buttons["first-run-record"].waitForExistence(timeout: 20), app.debugDescription)
        window.buttons["first-run-record"].click()
        XCTAssertTrue(window.sheets.staticTexts["Only 0 minutes of space left."].waitForExistence(timeout: 10))
        XCTAssertFalse(window.sheets.buttons["Choose another folder"].exists)
        window.sheets.buttons["record-first-start"].click()
        let line = "Zirmeto stopped recording to keep some space free on this computer. Everything up to now is saved."
        XCTAssertTrue(window.staticTexts[line].waitForExistence(timeout: 10), app.debugDescription)
        let saved = NSPredicate { _, _ in window.buttons["meeting-play"].exists && window.buttons["meeting-play"].isEnabled && !window.staticTexts["Saving…"].exists }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: saved, object: nil)], timeout: 10), .completed)
        XCTAssertFalse(window.buttons["recording-stop"].exists)
    }
    @MainActor func testStopWritesDownAndRetryKeepsAudio() throws {
        let extra = ["--fixture-library-recording", "-ZirmetoCaptureID", UUID().uuidString,
                     "-ZirmetoTranscriptionFixture", "YES", "-ZirmetoFailTranscriptionOnce", "YES"]
        let app = try launch("first-run", fixture: "empty", extra: extra); defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        XCTAssertTrue(waitForPresent(window.buttons["first-run-record"],timeout: 20), app.debugDescription)
        window.buttons["first-run-record"].click()
        XCTAssertTrue(waitForPresent(window.sheets.buttons["record-first-start"],timeout: 10))
        window.sheets.buttons["record-first-start"].click()
        XCTAssertTrue(waitForPresent(window.buttons["recording-stop"],timeout: 10), app.debugDescription)
        let speech = NSPredicate { _, _ in self.recordedSeconds(window) >= 5 }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: speech, object: nil)], timeout: 10), .completed)
        window.buttons["recording-stop"].click()
        let retry = window.buttons["Try again"]
        XCTAssertTrue(waitForPresent(retry,timeout: 20), app.debugDescription)
        XCTAssertTrue(text("Could not transcribe this meeting. The audio is fine.", in: window))
        XCTAssertTrue(window.buttons["meeting-play"].isEnabled)
        capture(window, name: "qa-transcription-retry")
        retry.click()
        // Completion must publish real transcript rows and clear the running/error state.
        let transcribing = window.descendants(matching: .any)["meeting-transcribing"]
        let readable = NSPredicate { _, _ in window.descendants(matching:.any).matching(NSPredicate(format:"identifier BEGINSWITH %@","meeting-turn-")).firstMatch.exists && !retry.exists && !transcribing.exists }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: readable, object: nil)], timeout: 40), .completed, app.debugDescription)
        XCTAssertTrue(window.descendants(matching:.any)["meeting-page"].exists)
        XCTAssertTrue(waitForPresent(window.buttons["meeting-export"].firstMatch,timeout: 10))
        let me=window.buttons["speaker-name-me"]
        XCTAssertTrue(me.waitForExistence(timeout:10),app.debugDescription)
        XCTAssertTrue(me.label.hasPrefix("Me,"),me.label)
        XCTAssertFalse(window.buttons["meeting-write-down"].firstMatch.exists)
        capture(window, name: "qa-transcription-ready")
    }
    @MainActor func testQuitPausesWritingDownAndResumesOnRelaunch() throws {
        let base = ["--fixture-library-recording", "-ZirmetoCaptureID", UUID().uuidString, "-ZirmetoTranscriptionFixture", "YES"]
        var app = try launch("first-run",fixture:"empty",extra:base + ["-ZirmetoSlowTranscription","YES"])
        defer { if app.state != .notRunning { app.terminate() } }
        var window = app.windows["zirmeto-library-window"]
        XCTAssertTrue(waitForPresent(window.buttons["first-run-record"],timeout:20),app.debugDescription)
        window.buttons["first-run-record"].click()
        XCTAssertTrue(waitForPresent(window.sheets.buttons["record-first-start"],timeout:10))
        window.sheets.buttons["record-first-start"].click()
        XCTAssertTrue(waitForPresent(window.buttons["recording-stop"],timeout:10))
        let speech = NSPredicate { _,_ in self.recordedSeconds(window) >= 5 }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:speech,object:nil)],timeout:10),.completed)
        window.buttons["recording-stop"].click()
        XCTAssertTrue(waitForPresent(window.descendants(matching:.any)["Transcribing…"],timeout:10),app.debugDescription)
        capture(window, name: "qa-transcription-running")
        app.typeKey("q",modifierFlags:.command)
        let exited = NSPredicate { _,_ in app.state == .notRunning }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:exited,object:nil)],timeout:5),.completed)
        app = try launch("first-run",fixture:"empty",extra:base)
        window = app.windows["zirmeto-library-window"]
        let resumed = NSPredicate { _,_ in window.descendants(matching:.any).matching(NSPredicate(format:"identifier BEGINSWITH %@","meeting-turn-")).firstMatch.exists && !window.descendants(matching:.any)["meeting-transcribing"].exists }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:resumed,object:nil)],timeout:40),.completed,app.debugDescription)
        XCTAssertFalse(window.buttons["Try again"].exists)
        XCTAssertTrue(window.buttons["meeting-play"].isEnabled)
    }
    @MainActor func testMeetingSummaryIsFirstAndFindOpensTranscript() throws {
        // D108: Mac is transcript-only (no Summary / Transcript tabs).
        let app = try launch("meeting", fixture: "main", extra: ["-ZirmetoSummaryFixture", "YES", "-ZirmetoTranscribingPreview", "YES"])
        defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        XCTAssertTrue(window.buttons["meeting-find-button"].firstMatch.waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertFalse(window.descendants(matching: .any)["meeting-tabs"].exists)
        XCTAssertTrue(window.descendants(matching: .any)["meeting-transcribing"].exists)
        XCTAssertTrue(window.buttons["meeting-play"].isHittable)
        capture(window, name: "meeting-summary")
        app.typeKey("f", modifierFlags: .command)
        let find = window.textFields["meeting-find"]
        XCTAssertTrue(find.waitForExistence(timeout: 10), window.debugDescription)
        app.typeText("figures")
        XCTAssertEqual(find.value as? String, "figures")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !find.exists }, object: nil)], timeout: 5), .completed)
        let before = window.buttons["meeting-play"].label
        app.typeKey(.space, modifierFlags: [])
        XCTAssertNotEqual(window.buttons["meeting-play"].label, before, "Closing Find returns spacebar to playback")
    }
    @MainActor func testSummaryTimestampRevealsOffscreenTranscriptWhilePaused() throws {
        // D108: Mac is transcript-only; verify the long meeting opens directly to its transcript.
        let app = try launch("library", fixture: "main", extra: ["-ZirmetoLongMeetingFixture", "YES", "-ZirmetoSummaryFixture", "YES"])
        defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        XCTAssertTrue(window.buttons["meeting-find-button"].firstMatch.waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertFalse(window.descendants(matching: .any)["meeting-tabs"].exists)
        let play = window.buttons["meeting-play"]
        if play.label == "Pause" { play.click() }
        XCTAssertEqual(play.label, "Play")
    }
    @MainActor func testMeetingBoard() throws {
        let app = try launch("meeting", fixture: "main"); defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        XCTAssertTrue(window.buttons["meeting-export"].firstMatch.waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertTrue(window.staticTexts["meeting-elapsed"].waitForExistence(timeout: 10))
        XCTAssertTrue(window.buttons["meeting-find-button"].firstMatch.exists)
        XCTAssertTrue(window.buttons["meeting-star"].firstMatch.exists)
        XCTAssertTrue(window.buttons["meeting-trash"].firstMatch.exists)
        XCTAssertFalse(window.descendants(matching: .any)["meeting-tabs"].exists)
        let meetingReady = NSPredicate { _, _ in
            self.hasWindowTitle("Client call, Rossi & Partners", in: window)
                && self.hasWindowSubtitle("Today, 11:30 · 47 min", in: window)
        }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: meetingReady, object: nil)], timeout: 10), .completed, window.debugDescription)
        let nameSpeakers = window.buttons["speaker-name-guest"]
        XCTAssertFalse(nameSpeakers.exists,"Read-only inline speakers stay plain text")
        capture(window, name: "meeting")
        for value in ["Marta", "Giulia Rossi", "Speaker 3", "3:12", "47:05"] {
            XCTAssertTrue(text(value, in: window), value)
        }
        for (speaker,provenance) in [("marta","Named by you"),("giulia","Recognised from saved voices"),("guest","Not named yet")] {
            XCTAssertFalse(window.buttons["speaker-name-" + speaker].exists,"Read-only speaker rows must not render as disabled buttons")
            let row = window.descendants(matching:.any).matching(identifier:"speaker-row-" + speaker).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout:5),speaker)
            XCTAssertTrue(row.label.contains(provenance),row.label)
            XCTAssertTrue(row.label.contains("%"),"Speaking share remains accessible in the inline row")
            XCTAssertFalse(window.buttons["speaker-listen-" + speaker].exists,"D108 §7 removes play buttons from the speaker strip")
        }
        XCTAssertFalse(window.buttons["Inspector"].exists)
        XCTAssertEqual(window.frame.width, 1120, accuracy: 0.1)
        XCTAssertEqual(window.frame.height, 720, accuracy: 0.1)
        window.buttons["Forward 10 seconds"].click()
        XCTAssertTrue(text("3:22", in: window))
        window.buttons["Back 10 seconds"].click()
        XCTAssertTrue(text("3:12", in: window))
    }
    @MainActor func testLibraryWindowReopensSelectedMeetingWithBulkExport() throws {
        let app = try launch("library", fixture: "main")
        defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        let client = window.outlines.staticTexts.matching(identifier:"meeting-Recording-a0000000-0000-4000-8000-000000000002").firstMatch
        XCTAssertTrue(client.waitForExistence(timeout:20))
        client.click()
        let selected = NSPredicate { _, _ in
            self.hasWindowTitle("Client call, Rossi & Partners", in: window)
                && self.hasWindowSubtitle("Today, 11:30 · 47 min", in: window)
        }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:selected,object:nil)],timeout:10),.completed)
        app.menuBars.menuBarItems["File"].click()
        let exportSelected = app.menuItems["Export Selected as ZIP…"]
        XCTAssertTrue(exportSelected.exists, app.debugDescription)
        XCTAssertTrue(exportSelected.isEnabled)
        app.typeKey(.escape, modifierFlags: [])
        window.buttons["_XCUI:CloseWindow"].click()
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:NSPredicate(format:"exists == false"),object:window)],timeout:5),.completed)
        let windowMenu = app.menuBars.menuBarItems["Window"]
        windowMenu.click()
        windowMenu.menus.menuItems["Zirmeto"].click()
        XCTAssertTrue(window.waitForExistence(timeout:10))
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:selected,object:nil)],timeout:10),.completed)
        XCTAssertTrue(window.buttons["meeting-find-button"].firstMatch.exists)
        XCTAssertTrue(window.buttons["meeting-export"].firstMatch.exists)
        XCTAssertFalse(window.staticTexts["meeting-empty-selection"].exists)
    }
    @MainActor func testTranscriptCanBeClosedAndReopened() throws {
        let app = try launch("library", fixture: "main"); defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        let budget = window.outlines.staticTexts.matching(identifier:"meeting-Recording-a0000000-0000-4000-8000-000000000001").firstMatch
        let client = window.outlines.staticTexts.matching(identifier:"meeting-Recording-a0000000-0000-4000-8000-000000000002").firstMatch
        XCTAssertTrue(budget.waitForExistence(timeout:20))
        for _ in 0..<3 {
            client.click()
            let clientOpen = NSPredicate { _,_ in
                self.hasWindowTitle("Client call, Rossi & Partners", in: window)
                    && self.hasWindowSubtitle("Today, 11:30 · 47 min", in: window)
            }
            XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:clientOpen,object:nil)],timeout:10),.completed,app.debugDescription)
            budget.click()
            let budgetOpen = NSPredicate { _,_ in
                self.hasWindowTitle("Budget review", in: window)
                    && self.hasWindowSubtitle("Today, 09:00 · 52 min", in: window)
            }
            XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:budgetOpen,object:nil)],timeout:10),.completed,app.debugDescription)
            XCTAssertTrue(window.buttons["meeting-find-button"].firstMatch.exists)
            XCTAssertEqual(app.windows.count,1)
            XCTAssertFalse(window.buttons["preview-read-transcript"].exists)
        }
    }
    @MainActor func testOpenAndFinderRoutingWithLibraryClosed() async throws {
        let app = try launch("first-run", fixture: "empty",extra:["--fixture-library-recording","-ZirmetoCaptureID",UUID().uuidString]); defer { app.terminate() }
        let library = app.windows["zirmeto-library-window"]
        XCTAssertTrue(library.waitForExistence(timeout: 20))
        library.buttons["_XCUI:CloseWindow"].click()
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: library)
        XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 5), .completed)
        app.typeKey("o", modifierFlags: .command)
        XCTAssertTrue(app.windows["open-panel"].waitForExistence(timeout: 5), app.debugDescription)
        app.typeKey(.escape, modifierFlags: [])
        let cancelled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: app.windows["open-panel"])
        XCTAssertEqual(XCTWaiter.wait(for: [cancelled], timeout: 5), .completed)
        XCTAssertFalse(library.exists)
        let fixture = try fixtureDirectory().appendingPathComponent("meeting.opus")
        for attempt in 0..<2 {
            try await finderOpen(fixture)
            XCTAssertTrue(library.buttons["meeting-find-button"].firstMatch.waitForExistence(timeout: 15), app.debugDescription)
            XCTAssertFalse(library.descendants(matching:.any)["received-folder-card"].exists)
            if attempt == 0 {
                let summary = library.staticTexts["import-summary"]
                XCTAssertTrue(summary.waitForExistence(timeout:5),library.debugDescription)
                XCTAssertEqual(visibleText(summary),"Imported from Fixtures. A copy is kept in your Meeting Library.")
                XCTAssertTrue(library.buttons["import-notice-done"].exists)
                capture(library,name:"received-first")
            } else {
                let silent = NSPredicate { _,_ in !library.descendants(matching:.any)["import-summary"].exists }
                XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:silent,object:nil)],timeout:5),.completed,library.debugDescription)
            }
            XCTAssertEqual(app.windows.count, 1)
        }
        library.buttons["_XCUI:CloseWindow"].click()
        let closedAgain = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: library)
        XCTAssertEqual(XCTWaiter.wait(for: [closedAgain], timeout: 5), .completed)
        try await finderOpen(fixture)
        XCTAssertTrue(library.buttons["meeting-find-button"].firstMatch.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertEqual(app.windows.count, 1)
    }
    @MainActor func testReceivedReadAndPlayReuseOneViewer() throws {
        let app = try launch("library", fixture: "main"); defer { app.terminate() }
        let library = app.windows["zirmeto-library-window"]
        let received = library.descendants(matching: .any).matching(identifier: "meeting-Received-a0000000-0000-4000-8000-000000000006").firstMatch
        XCTAssertTrue(received.waitForExistence(timeout: 20), app.debugDescription)
        received.click()
        let selectedReceived = NSPredicate { _,_ in self.hasWindowTitle("Onboarding walkthrough", in: library) && library.staticTexts.matching(NSPredicate(format:"label CONTAINS %@ OR value CONTAINS %@","Imported · Transcribed on another device","Imported · Transcribed on another device")).firstMatch.exists }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:selectedReceived,object:nil)],timeout:5),.completed,library.debugDescription)
        XCTAssertTrue(library.descendants(matching:.any)["meeting-page"].exists)
        XCTAssertTrue(library.buttons["meeting-export"].firstMatch.waitForExistence(timeout: 15))
        XCTAssertEqual(app.windows.count, 1)
        XCTAssertTrue(library.outlines.firstMatch.exists)
        XCTAssertTrue(library.buttons["meeting-play"].waitForExistence(timeout: 10))
        library.buttons["meeting-play"].click()
        XCTAssertTrue(library.buttons["meeting-export"].firstMatch.waitForExistence(timeout: 15))
        XCTAssertEqual(app.windows.count, 1)
    }
    @MainActor func testSuggestionDismissalPersistsAcrossNavigation() throws {
        let app = try launch("library", fixture: "main"); defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        XCTAssertTrue(window.buttons["meeting-find-button"].firstMatch.waitForExistence(timeout:20))
        let suggestionNotNow = window.buttons["meeting-suggestion-not-now"]
        XCTAssertTrue(suggestionNotNow.waitForExistence(timeout:10))
        suggestionNotNow.click()
        window.outlines.staticTexts.matching(identifier:"meeting-Recording-a0000000-0000-4000-8000-000000000002").firstMatch.click()
        let client = NSPredicate { _,_ in
            self.hasWindowTitle("Client call, Rossi & Partners", in: window)
                && self.hasWindowSubtitle("Today, 11:30 · 47 min", in: window)
        }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:client,object:nil)],timeout:10),.completed,app.debugDescription)
        window.outlines.staticTexts.matching(identifier:"meeting-Recording-a0000000-0000-4000-8000-000000000001").firstMatch.click()
        let budget = NSPredicate { _,_ in
            self.hasWindowTitle("Budget review", in: window)
                && self.hasWindowSubtitle("Today, 09:00 · 52 min", in: window)
        }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:budget,object:nil)],timeout:10),.completed,app.debugDescription)
        XCTAssertFalse(suggestionNotNow.exists)
    }
    @MainActor func testCloseAndQuitConfirmationKeyboardRoles() throws {
        let app = try launch("first-run", fixture: "empty", extra: ["--fixture-recording-active"])
        defer { if app.state != .notRunning { app.terminate() } }
        let window = app.windows["zirmeto-library-window"]
        XCTAssertTrue(window.waitForExistence(timeout: 20))
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(window.sheets.staticTexts["A recording is running"].waitForExistence(timeout: 10))
        app.typeKey(.escape, modifierFlags: [])
        let cancelled = NSPredicate { _, _ in window.exists && !window.sheets.firstMatch.exists }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate:cancelled,object:nil)], timeout: 5), .completed)
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["A recording is running"].waitForExistence(timeout: 10))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(app.state != .notRunning)
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["A recording is running"].waitForExistence(timeout: 10))
        app.typeKey(.return, modifierFlags: [])
        let ended = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in app.state == .notRunning }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ended], timeout: 10), .completed)
    }
    @MainActor func testCloseConfirmationKeepsTheWindowUntilStopAndKeepIsChosen() throws {
        let app = try launch("first-run", fixture: "empty", extra: ["--fixture-recording-active"])
        defer { if app.state != .notRunning { app.terminate() } }
        let window = app.windows["zirmeto-library-window"]
        XCTAssertTrue(window.waitForExistence(timeout:20))
        app.typeKey("w",modifierFlags:.command)
        XCTAssertTrue(window.sheets.buttons["Keep recording"].waitForExistence(timeout:10),app.debugDescription)
        window.sheets.buttons["Keep recording"].click()
        let kept = NSPredicate { _,_ in window.exists && !window.sheets.firstMatch.exists }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:kept,object:nil)],timeout:5),.completed)
        app.typeKey("w",modifierFlags:.command)
        XCTAssertTrue(window.sheets.staticTexts["A recording is running"].waitForExistence(timeout:10))
        app.typeKey(.return,modifierFlags:[])
        let closed = XCTNSPredicateExpectation(predicate:NSPredicate(format:"exists == false"),object:window)
        XCTAssertEqual(XCTWaiter.wait(for:[closed],timeout:10),.completed)
    }
    @MainActor func testFailedReadClosesLoadingViewer() throws {
        let app = XCUIApplication(); defer { app.terminate() }
        app.launchEnvironment["ZIRMETO_HOSTED_SCREENSHOTS"] = "1"
        // Legacy fixture routing intentionally points to a nonexistent file.
        // That mode skips the real Library scanner and never starts playback.
        let absent = try fixtureDirectory().appendingPathComponent("absent-fixture")
        app.launchArguments = ["-ZirmetoScreenshot", "first-run", "-ZirmetoFixture", try fixtureDirectory().appendingPathComponent("Library/empty").path, "-ZirmetoOpenFile", absent.appendingPathComponent("meeting.opus").path,
                               "-ZirmetoNow", "2026-10-27T13:18:00Z", "-ApplePersistenceIgnoreState", "YES",
                               "-AppleLanguages", "(en-GB)", "-AppleLocale", "en_GB"]
        app.launch()
        let okay = app.dialogs.firstMatch.buttons["OK"]
        XCTAssertTrue(okay.waitForExistence(timeout: 15), app.debugDescription)
        okay.click()
        let settled = NSPredicate { _, _ in app.progressIndicators.count == 0 && app.windows.count == 1 }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: settled, object: nil)], timeout: 10), .completed, app.debugDescription)
        XCTAssertTrue(app.windows["zirmeto-library-window"].exists)
    }
    @MainActor private func finderOpen(_ url: URL) async throws {
        let appURL = try fixtureDirectory().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        XCTAssertEqual(appURL.pathExtension, "app")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        _ = try await NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: configuration)
    }
    @MainActor func launch(_ name: String, fixture: String, extra: [String] = [], language:String="en-GB",locale:String="en_GB") throws -> XCUIApplication {
        let app = XCUIApplication()
        let root = try fixtureDirectory().appendingPathComponent("Library/" + fixture)
        let dark = ProcessInfo.processInfo.environment["ZIRMETO_SCREENSHOT_SCHEME"] == "dark"
        app.launchEnvironment["ZIRMETO_HOSTED_SCREENSHOTS"] = "1"
        app.launchArguments = ["-ZirmetoScreenshot", name, "-ZirmetoFixture", root.path,
                               "-ZirmetoNow", "2026-10-27T13:18:00Z", "-ApplePersistenceIgnoreState", "YES",
                               "-AppleLanguages", "(\(language))", "-AppleLocale", locale, "-AppleInterfaceStyle", dark ? "Dark" : "Light"]
        if let accent = ProcessInfo.processInfo.environment["ZIRMETO_SCREENSHOT_ACCENT"], !accent.isEmpty {
            app.launchArguments += ["-AppleAccentColor", accent]
        }
        if dark { app.launchArguments += ["-ZirmetoScreenshotScheme", "dark"] }
        if !extra.contains("-ZirmetoSettingsID") && !extra.contains("-ZirmetoCaptureID") && !extra.contains("-ZirmetoDefaultsID") {
            app.launchArguments += ["-ZirmetoDefaultsID", UUID().uuidString]
        }
        app.launchArguments += extra
        if extra.contains("--fixture-library-recording"), !extra.contains("-ZirmetoDiskFree") {
            app.launchArguments += ["-ZirmetoDiskFree",String(20 << 30),"-ZirmetoDiskTotal",String(100 << 30)]
        }
        app.launch()
        if extra.contains("--fixture-library-recording") || extra.contains("--fixture-library-rename"),
           !app.windows.firstMatch.waitForExistence(timeout: 2) {
            app.menuBars.menuBarItems["Window"].click()
            app.menuBars.menuBarItems["Window"].menus.menuItems["Zirmeto"].click()
        }
        return app
    }
    @MainActor private func board(_ name: String, fixture: String) throws {
        let app = try launch(name, fixture: fixture); defer { app.terminate() }
        let window = app.windows["zirmeto-library-window"]
        XCTAssertTrue(window.waitForExistence(timeout: 20), app.debugDescription)
        if name != "library" {
            // First-run hides the window title, so its AX label is empty.
            // Window's own menu still exposes the actual NSWindow title.
            app.menuBars.menuBarItems["Window"].click()
            XCTAssertTrue(app.menuItems["Zirmeto"].exists, app.debugDescription)
            app.typeKey(.escape, modifierFlags: [])
        }
        let productMenu = app.menuBars.menuBarItems["Zirmeto"]
        XCTAssertTrue(productMenu.exists, app.debugDescription)
        productMenu.click()
        XCTAssertTrue(app.menuItems["About Zirmeto"].exists, app.debugDescription)
        XCTAssertTrue(app.menuItems["Check for Updates…"].exists, app.debugDescription)
        app.typeKey(.escape, modifierFlags: [])
        let expectedControl = name == "library" ? "meeting-play" : "first-run-record"
        XCTAssertTrue(window.buttons[expectedControl].waitForExistence(timeout: 20), window.debugDescription)
        let exactFrame = NSPredicate { _, _ in abs(window.frame.width - 1120) < 0.1 && abs(window.frame.height - 720) < 0.1 }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: exactFrame, object: nil)], timeout: 10), .completed, window.debugDescription)
        if name == "library" {
            let findButton = window.buttons["meeting-find-button"].firstMatch
            let ready = NSPredicate { _, _ in
                findButton.exists && findButton.isHittable
                    && self.hasWindowTitle("Budget review", in: window)
                    && self.hasWindowSubtitle("Today, 09:00 · 52 min", in: window)
            }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: ready, object: nil)], timeout: 20), .completed, window.debugDescription)
            capture(window, name: name)
            XCTAssertTrue(text("52 min", in: window), window.debugDescription)
            XCTAssertTrue(text("Marta, Dario, Speaker 3", in: window), window.debugDescription)
            XCTAssertTrue(text("Today, 09:00", in: window), window.debugDescription)
            XCTAssertTrue(window.buttons["turn-play-0"].label.contains("00:04"))
            XCTAssertTrue(text("Listening inside your browser", in: window))
            XCTAssertTrue(window.buttons["toolbar-import"].firstMatch.exists, window.debugDescription)
            XCTAssertEqual(window.buttons["toolbar-import"].firstMatch.label, "Import Audio…")
            XCTAssertTrue(text("Drop audio files here to import", in: window), window.debugDescription)
            XCTAssertTrue(window.buttons["meeting-play"].isEnabled)
            XCTAssertFalse(window.staticTexts["library-toolbar-title"].exists)
            XCTAssertFalse(window.buttons["preview-read-transcript"].exists)
        } else {
            capture(window, name: name)
            XCTAssertTrue(window.buttons["first-run-record"].waitForExistence(timeout: 20), window.debugDescription)
            let primary = window.staticTexts["first-run-hero-title"]
            let secondary = window.staticTexts["first-run-hero-subtitle"]
            XCTAssertEqual(primary.label,"Every word written down.")
            XCTAssertEqual(secondary.label,"Right here, on this computer.")
            XCTAssertFalse(window.buttons["toolbar-record"].firstMatch.exists,"First run has one Record action under the hero")
            XCTAssertTrue(window.buttons["toolbar-import"].firstMatch.exists)
            XCTAssertGreaterThan(window.buttons["toolbar-import"].firstMatch.frame.minX,window.frame.midX,"Import stays at the trailing edge")
            XCTAssertEqual(primary.frame.minX,secondary.frame.minX,accuracy:1)
            for line in [primary,secondary] {
                XCTAssertTrue(window.frame.contains(line.frame),window.debugDescription)
                XCTAssertLessThan(line.frame.height,100,"Each headline stays on one line")
            }
            XCTAssertTrue(text("Transcribed on this computer, kept in Music/Zirmeto", in: window))
            let pencil = window.buttons["first-run-change-folder"]
            XCTAssertEqual(pencil.label,"Change Library folder")
            XCTAssertTrue(pencil.isEnabled)
            XCTAssertTrue(window.frame.contains(pencil.frame))
            XCTAssertEqual(primary.frame.minX,window.buttons["first-run-record"].frame.minX,accuracy:1)
            XCTAssertFalse(text("Press Record when the meeting starts. Press Stop when it ends.",in:window))
            let title = window.staticTexts["library-toolbar-title"]
            XCTAssertFalse(title.exists,"Library is an accessible heading, without a visible toolbar title")
            XCTAssertTrue(window.descendants(matching:.any).matching(identifier:"first-run-library").firstMatch.exists)
        }
        XCTAssertEqual(window.frame.width, 1120, accuracy: 0.1)
        XCTAssertEqual(window.frame.height, 720, accuracy: 0.1)
    }
    private func visibleText(_ element: XCUIElement) -> String {
        if let value = element.value as? String, !value.isEmpty { return value }
        return element.label
    }
    private func selected(_ element: XCUIElement) -> Bool {
        if let value = element.value as? NSNumber { return value.intValue == 1 }
        return element.value as? String == "1" || element.isSelected
    }
    private func recordedSeconds(_ window: XCUIElement) -> Int {
        let timer = window.staticTexts["recording-big-timer"]
        guard timer.exists else { return 0 }
        let values = visibleText(timer).split(separator:":").compactMap { Int($0) }
        guard values.count == 3 else { return 0 }; return values[0] * 3600 + values[1] * 60 + values[2]
    }
    private func capture(_ window: XCUIElement, name: String) {
        // Retain an exact-size, fully laid-out board even if a content check fails.
        let attachment = XCTAttachment(screenshot: window.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
    private func text(_ value: String, in window: XCUIElement) -> Bool {
        window.staticTexts.matching(NSPredicate(format: "value == %@ OR label == %@", value, value)).firstMatch.exists
    }
    /// Native window titlebar text element for `expected`, excluding sidebar and
    /// transcript descendants (which live inside the split view).
    ///
    /// macOS 15 vs macOS 26 AX difference: macOS 15 exposes window title/subtitle
    /// as direct `window.children`, whereas macOS 26 unified toolbar chrome hosts
    /// them inside `window.toolbars`. Both locations are checked in order.
    private func nativeTitleElement(_ expected: String, in window: XCUIElement) -> XCUIElement {
        let match = NSPredicate(format: "value == %@ OR label == %@", expected, expected)
        let directStatic = window.children(matching: .staticText).matching(match).firstMatch
        if directStatic.exists { return directStatic }
        let toolbarStatic = window.toolbars.staticTexts.matching(match).firstMatch
        if toolbarStatic.exists { return toolbarStatic }
        let directField = window.children(matching: .textField).matching(match).firstMatch
        if directField.exists { return directField }
        return window.toolbars.textFields.matching(match).firstMatch
    }
    /// True only when the native window titlebar displays `expected` — never
    /// satisfied by a matching sidebar row.
    private func hasWindowTitle(_ expected: String, in window: XCUIElement) -> Bool {
        if nativeTitleElement(expected, in: window).exists { return true }
        let title = window.title
        return title == expected || title.hasPrefix(expected + " – ") || title.hasPrefix(expected + " - ")
    }
    /// True only when the native window titlebar subtitle displays `expected`
    /// (checking both macOS 15 `window.children` and macOS 26 `window.toolbars`).
    private func hasWindowSubtitle(_ expected: String, in window: XCUIElement) -> Bool {
        let match = NSPredicate(format: "value == %@ OR label == %@", expected, expected)
        if window.children(matching: .staticText).matching(match).firstMatch.exists { return true }
        if window.toolbars.staticTexts.matching(match).firstMatch.exists { return true }
        let title = window.title
        return title.hasSuffix(" – " + expected) || title.hasSuffix(" - " + expected)
    }
    /// Sidebar search field across macOS 15 (embedded `LibrarySearchField` inside
    /// the sidebar) and macOS 26 (native `.searchable(placement: .sidebar)` hosted
    /// in the toolbar). Window-wide `searchFields.firstMatch` resolves both.
    func sidebarSearchField(in window: XCUIElement) -> XCUIElement {
        window.searchFields.firstMatch
    }
    /// True when a sidebar row in the outline displays `expected`.
    private func sidebarHasTitle(_ expected: String, in window: XCUIElement) -> Bool {
        window.outlines.staticTexts.matching(NSPredicate(format: "value == %@ OR label == %@", expected, expected)).firstMatch.exists
    }
    /// Clicks the inline-editable meeting title (in the inline header at rest, or
    /// the compact toolbar title when scrolled) and returns its active text field.
    @MainActor private func openNativeTitleEditor(currentTitle: String, in window: XCUIElement, app: XCUIApplication) -> XCUIElement {
        let inlineTitle = window.descendants(matching: .any)["meeting-inline-title"].firstMatch
        if inlineTitle.waitForExistence(timeout: 5) {
            XCTAssertEqual(visibleText(inlineTitle), currentTitle, "Expected inline meeting title '\(currentTitle)': " + window.debugDescription)
            inlineTitle.click()
            let editor = window.textFields["meeting-inline-title-editor"].firstMatch
            XCTAssertTrue(editor.waitForExistence(timeout: 5), "Clicking inline title should open inline title editor: " + app.debugDescription)
            return editor
        }
        let titleElement = nativeTitleElement(currentTitle, in: window)
        XCTAssertTrue(titleElement.waitForExistence(timeout: 10), "Expected native window title '\(currentTitle)': " + window.debugDescription)
        titleElement.click()
        let editor = window.toolbars.textFields["meeting-window-title-editor"].firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 5), "Clicking window title should open inline title editor: " + app.debugDescription)
        return editor
    }
    /// Regression test (D-1198 review): right-click and Control-click over a background
    /// sidebar card while the speaker editor is open must not open a context menu or
    /// discard unsaved speaker drafts.
    @MainActor func testContextMenuBlockedDuringSpeakerEditing() throws {
        let app = try launch("library", fixture: "main", extra: ["--fixture-library-rename", "-ZirmetoRenameID", UUID().uuidString, "-ZirmetoDefaultsID", UUID().uuidString])
        defer { if app.state != .notRunning { app.terminate() } }
        let window = app.windows["zirmeto-library-window"]
        let budget = window.outlines.staticTexts.matching(NSPredicate(format: "value == %@ OR label == %@", "Budget review", "Budget review")).firstMatch
        XCTAssertTrue(budget.waitForExistence(timeout: 20), app.debugDescription)
        let cardFrame = budget.frame
        let winFrame = window.frame
        let cardOffset = CGVector(
            dx: (cardFrame.midX - winFrame.minX) / winFrame.width,
            dy: (cardFrame.midY - winFrame.minY) / winFrame.height
        )
        budget.click()

        let read = window.buttons["meeting-find-button"].firstMatch
        XCTAssertEqual(
            XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in read.exists && read.isEnabled }, object: nil)], timeout: 10),
            .completed
        )
        let names = window.buttons["speaker-name-marta"]
        XCTAssertTrue(names.waitForExistence(timeout: 10), app.debugDescription)
        names.click()

        let field = app.textFields["speaker-name-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 10), app.debugDescription)
        field.click()
        app.typeKey("a", modifierFlags: .command)
        app.typeText("Unsaved draft")
        XCTAssertEqual(field.value as? String, "Unsaved draft")

        let bgCoord = window.coordinate(withNormalizedOffset: cardOffset)
        bgCoord.rightClick()
        XCTAssertFalse(window.menuItems["move-to-trash"].exists, "Right-click over sidebar card must not open context menu while speaker editor is open")
        XCTAssertFalse(window.menuItems["library-rename"].exists, "Right-click over sidebar card must not open context menu while speaker editor is open")
        XCTAssertTrue(field.exists, "Speaker editor must remain open after right-click on covered sidebar")
        XCTAssertEqual(field.value as? String, "Unsaved draft")

        XCUIElement.perform(withKeyModifiers: .control) {
            bgCoord.click()
        }
        XCTAssertFalse(window.menuItems["move-to-trash"].exists, "Control-click over sidebar card must not open context menu while speaker editor is open")
        XCTAssertFalse(window.menuItems["library-rename"].exists, "Control-click over sidebar card must not open context menu while speaker editor is open")
        XCTAssertTrue(field.exists, "Speaker editor must remain open after Control-click on covered sidebar")
        XCTAssertEqual(field.value as? String, "Unsaved draft")
    }

    /// Regression test (D-1198 review): Right-clicking an unselected meeting row opens its
    /// context menu and targets that unselected row (not the currently selected row).
    @MainActor func testRightClickMenuOnUnselectedRow() throws {
        try verifyUnselectedRowContextMenu(viaVoiceOverShowMenu: false)
    }

    /// Regression test (D-1198 review): VoiceOver's accessibility Show Menu action (`AXShowMenu`)
    /// must remain available on each meeting row and activate the context menu for an unselected row.
    @MainActor func testVoiceOverShowMenuOnUnselectedRow() throws {
        try XCTSkipUnless(AXIsProcessTrusted(), "Accessibility not trusted")
        try verifyUnselectedRowContextMenu(viaVoiceOverShowMenu: true)
    }

    @MainActor private func verifyUnselectedRowContextMenu(viaVoiceOverShowMenu: Bool) throws {
        let app = try launch("library", fixture: "main", extra: ["--fixture-library-rename", "-ZirmetoRenameID", UUID().uuidString, "-ZirmetoDefaultsID", UUID().uuidString])
        defer { if app.state != .notRunning { app.terminate() } }
        let window = app.windows["zirmeto-library-window"]
        let menuTargets = window.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "meeting-menu-")
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in menuTargets.count >= 2 }, object: nil)], timeout: 20),
            .completed,
            app.debugDescription
        )

        let firstMenuId = menuTargets.element(boundBy: 0).identifier
        let unselectedTarget = menuTargets.element(boundBy: 1)
        let unselectedMenuId = unselectedTarget.identifier
        XCTAssertTrue(firstMenuId.hasPrefix("meeting-menu-"), "Unexpected identifier: \(firstMenuId)")
        XCTAssertTrue(unselectedMenuId.hasPrefix("meeting-menu-"), "Unexpected identifier: \(unselectedMenuId)")
        XCTAssertNotEqual(firstMenuId, unselectedMenuId)
        let unselectedKey = String(unselectedMenuId.dropFirst("meeting-menu-".count))

        // Select the first row so the second row is guaranteed unselected.
        let firstRow = window.outlines.firstMatch.outlineRows.containing(
            NSPredicate(format: "identifier == %@", firstMenuId)
        ).firstMatch
        firstRow.click()

        XCTAssertFalse(unselectedTarget.label.isEmpty, "VoiceOver menu anchor \(unselectedMenuId) must expose an accessibility label")

        if viaVoiceOverShowMenu {
            var locatedTarget: AXUIElement?
            _ = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "io.codemyriad.zirmeto")
                    .filter { !$0.isTerminated }
                    .sorted { $0.isActive && !$1.isActive }
                for running in apps {
                    let axApp = AXUIElementCreateApplication(running.processIdentifier)
                    var windowsRef: CFTypeRef?
                    let axRoots: [AXUIElement]
                    if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
                       let windows = windowsRef as? [AXUIElement], !windows.isEmpty {
                        axRoots = windows
                    } else {
                        axRoots = [axApp]
                    }
                    if let found = axRoots.lazy.compactMap({ self.findAXElement(in: $0, identifier: unselectedMenuId) }).first {
                        locatedTarget = found
                        return true
                    }
                }
                return false
            }, object: nil)], timeout: 5)
            guard let axMenuTarget = locatedTarget else {
                let pids = NSRunningApplication.runningApplications(withBundleIdentifier: "io.codemyriad.zirmeto")
                    .map { "\($0.processIdentifier)(active=\($0.isActive),term=\($0.isTerminated))" }
                XCTFail("Could not locate AXUIElement for \(unselectedMenuId) (trusted=\(AXIsProcessTrusted()), pids=\(pids))")
                return
            }

            var actionsRef: CFArray?
            let copyActionsResult = AXUIElementCopyActionNames(axMenuTarget, &actionsRef)
            XCTAssertEqual(copyActionsResult, AXError.success)
            let actions = (actionsRef as? [String]) ?? []
            XCTAssertTrue(actions.contains(kAXShowMenuAction as String), "Expected AXShowMenu on \(unselectedMenuId), got \(actions)")

            let performResult = AXUIElementPerformAction(axMenuTarget, kAXShowMenuAction as CFString)
            XCTAssertEqual(performResult, AXError.success, "AXShowMenu action failed on unselected row \(unselectedMenuId)")
        } else {
            let unselectedRow = window.outlines.firstMatch.outlineRows.containing(
                NSPredicate(format: "identifier == %@", unselectedMenuId)
            ).firstMatch
            XCTAssertTrue(unselectedRow.waitForExistence(timeout: 5), app.debugDescription)
            unselectedRow.rightClick()
        }

        let starItem = window.menuItems["library-star"]
        XCTAssertTrue(starItem.waitForExistence(timeout: 5), "Context menu did not open for unselected row: " + app.debugDescription)
        starItem.click()

        // Switch to the Starred filter to verify the unselected row (and not the selected row)
        // was starred; row-level `.accessibilityIdentifier("meeting-...")` intentionally owns child
        // view identifiers inside the card, while the Starred filter reflects LibraryStore state.
        let starredFilter = window.descendants(matching: .any)["library-filters"].radioButtons["Starred"]
        XCTAssertTrue(starredFilter.waitForExistence(timeout: 5), app.debugDescription)
        starredFilter.click()

        XCTAssertTrue(
            window.descendants(matching: .any)[unselectedMenuId].waitForExistence(timeout: 5),
            "Context menu Star action must target the unselected row (\(unselectedKey)), not the selected row: " + app.debugDescription
        )
        XCTAssertFalse(
            window.descendants(matching: .any)[firstMenuId].exists,
            "Context menu Star action must not star the selected row (\(firstMenuId))"
        )
    }

    private func findAXElement(in root: AXUIElement, identifier: String, depth: Int = 0) -> AXUIElement? {
        guard depth < 24 else { return nil }
        var idRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(root, kAXIdentifierAttribute as CFString, &idRef) == .success,
           let id = idRef as? String, id == identifier {
            return root
        }
        var next: [AXUIElement] = []
        for attr in [kAXChildrenAttribute as CFString, kAXRowsAttribute as CFString] {
            var ref: CFTypeRef?
            if AXUIElementCopyAttributeValue(root, attr, &ref) == .success,
               let items = ref as? [AXUIElement] {
                next.append(contentsOf: items)
            }
        }
        for child in next {
            if let found = findAXElement(in: child, identifier: identifier, depth: depth + 1) {
                return found
            }
        }
        return nil
    }

    private func fixtureDirectory() throws -> URL {
        var ancestor = Bundle(for: Self.self).bundleURL
        for _ in 0..<8 {
            let directory = ancestor.appendingPathComponent("Zirmeto.app/Contents/Resources/Fixtures")
            if FileManager.default.fileExists(atPath: directory.appendingPathComponent("Library/main/activity.json").path) { return directory }
            ancestor.deleteLastPathComponent()
        }
        throw NSError(domain: "ZirmetoLibraryBoards", code: 1)
    }
}
