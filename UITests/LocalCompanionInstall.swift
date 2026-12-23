// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import XCTest
import CoreGraphics

/// Real manual-install flow on a disposable hosted Mac. No extension-loading
/// flags, profile injection, fake peers or capture APIs participate in this gate.
final class LocalCompanionInstall: XCTestCase {
    @MainActor func testFreshBrowserCopyAddressInstallAndNewerAppFolder() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["ZIRMETO_LOCAL_GUIDE_GATE"] == "1", let configPath = env["ZIRMETO_LOCAL_GUIDE_CONFIG"] else {
            throw XCTSkip("Hosted local-companion job only")
        }
        continueAfterFailure = false // Never send the next HID event after a failed wait.
        let config = try JSONSerialization.jsonObject(with:Data(contentsOf:URL(fileURLWithPath:configPath))) as! [String:String]
        func value(_ key: String) throws -> String { try XCTUnwrap(config[key],key) }
        let installed = URL(fileURLWithPath:try value("installed")), output = URL(fileURLWithPath:try value("output"))
        let chrome = XCUIApplication(url:URL(fileURLWithPath:try value("browser")))
        chrome.launchArguments = ["--user-data-dir=" + (try value("profile")), "--no-first-run", "--no-default-browser-check",
            "--disable-background-networking", "--force-renderer-accessibility",
            "--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE localhost", "about:blank"]
        let appURL = URL(fileURLWithPath:try value("app"))
        let app = XCUIApplication(url:appURL)
        configure(app)
        defer {
            for (name,application) in [("zirmeto",app),("chromium",chrome)] {
                let tree = XCTAttachment(string:application.debugDescription); tree.name = name+"-final-tree"; tree.lifetime = .keepAlways; add(tree)
                if application.state != .notRunning { attach(application,name:name+"-final"); application.terminate() }
            }
        }
        addUIInterruptionMonitor(withDescription:"Hosted setup interruption diagnostics") { alert in
            print("Hosted interruption: " + alert.debugDescription)
            for text in alert.staticTexts.allElementsBoundByIndex { print("Hosted interruption text: \(text.value ?? text.label)") }
            return false // Preserve XCTest's normal handling; grant nothing here.
        }
        chrome.launch()
        app.launch()
        openSettings(app,at:appURL)
        let settings = app.windows["zirmeto-settings-window"]
        XCTAssertTrue(settings.waitForExistence(timeout:10),app.debugDescription)
        settings.toolbars.buttons["Browser companion"].click()
        let addButton = settings.buttons["browser-add"]
        XCTAssertTrue(addButton.waitForExistence(timeout:15),app.debugDescription)
        wait("Supported browser discovered") { addButton.isEnabled }
        XCTAssertEqual(addButton.label,"Add from Zirmeto","D107: until the store listing is public the button reads Add from Zirmeto: " + addButton.label)
        addButton.click()
        let guide = settings.sheets.firstMatch
        XCTAssertTrue(guide.buttons["companion-copy-address"].waitForExistence(timeout:10),app.debugDescription)
        guide.descendants(matching:.any).matching(identifier:"companion-browser-choice").firstMatch.click()
        app.menuItems["Chrome for Testing"].click()
        let done = guide.buttons["companion-local-done"]
        XCTAssertFalse(done.isEnabled,"A prepared folder alone is not a native handshake")
        attach(app,name:"companion-local-guide")
        guide.buttons["companion-copy-address"].click()
        XCTAssertEqual(NSPasteboard.general.string(forType:.string),"chrome://extensions/")
        print("Browser focus: XCTest=\(chrome.state.rawValue), frontmost=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none"), postAccess=\(CGPreflightPostEventAccess())")
        wait("The actual Copy Address action opens the browser",timeout:10) { chrome.state == .runningForeground }
        XCTAssertFalse(guide.buttons["Try again"].exists,"The guide must open its selected browser successfully")
        let address = chrome.textFields["Address and search bar"]
        wait("The guide opens its bundled empty page") { (address.value as? String)?.hasSuffix("/Zirmeto.html") == true }
        // Its native address-field value proves the actual page and paste target.
        key(0x25,flags:.maskCommand) // L
        wait("Chromium address bar has keyboard focus",timeout:10) {
            (address.value(forKey:"hasKeyboardFocus") as? Bool) == true
        }
        key(0x09,flags:.maskCommand) // V
        wait("Chromium receives the copied Extensions address") { (address.value as? String)?.hasPrefix("chrome://extensions") == true }
        key(0x24) // Return
        // Chromium has exposed cr-toggle as checkbox, switch and pressed button
        // across releases. The action and accessible name stay the same.
        let toggles = [chrome.checkBoxes["Developer mode"],chrome.switches["Developer mode"],chrome.buttons["Developer mode"]]
        wait("Extensions Developer mode control",timeout:20) { toggles.contains { $0.exists } }
        let developer = try XCTUnwrap(toggles.first { $0.exists },chrome.debugDescription)
        if !chrome.buttons["Load unpacked"].exists { developer.click() }
        let load = chrome.buttons["Load unpacked"]
        XCTAssertTrue(load.waitForExistence(timeout:10),chrome.debugDescription)
        app.activate()
        let copy = guide.buttons["companion-copy-folder"]
        wait("Bundled folder prepared by the real helper") { copy.isEnabled }
        copy.click()
        XCTAssertEqual(NSPasteboard.general.string(forType:.string),installed.path)
        XCTAssertFalse(done.isEnabled)
        chrome.activate()
        load.click()
        let choose = chrome.buttons["OKButton"]
        XCTAssertTrue(choose.waitForExistence(timeout:10),chrome.debugDescription)
        key(0x05,flags:[.maskCommand,.maskShift]) // G
        let goTo = chrome.sheets["GoToWindow"]
        let pathField = goTo.descendants(matching:.any).matching(identifier:"PathTextField").firstMatch
        wait("Go to Folder is ready for paste",timeout:10) {
            goTo.exists && pathField.exists && (pathField.value(forKey:"hasKeyboardFocus") as? Bool) == true
        }
        key(0x09,flags:.maskCommand)
        wait("Go to Folder received the copied installation path",timeout:10) {
            (pathField.value as? String)?.contains(installed.path) == true
        }
        key(0x24)
        wait("Go to Folder closed and Select is ready",timeout:10) {
            !goTo.exists && choose.exists && choose.isEnabled && choose.isHittable
        }
        choose.click()
        let extensionID = "pcafdaahfhjiolfpfnlhmljfgoabbaij"
        let identity = chrome.staticTexts.matching(NSPredicate(format:"value CONTAINS %@ OR label CONTAINS %@",extensionID,extensionID)).firstMatch
        XCTAssertTrue(identity.waitForExistence(timeout:20),chrome.debugDescription)
        attach(chrome,name:"companion-local-loaded-id")
        app.activate()
        wait("Real native messaging handshake enables Done",timeout:50) { done.isEnabled }
        attach(app,name:"companion-local-connected")
        done.click()
        wait("Done closes the guide",timeout:10) { !guide.exists }
        app.terminate(); chrome.terminate()

        // The next app is a private copy of this signed product with only its
        // bundled manifest/build version advanced. Shared CI products stay sealed.
        let nextURL = URL(fileURLWithPath:try value("nextApp"))
        let next = XCUIApplication(url:nextURL)
        configure(next)
        defer { if next.state != .notRunning { next.terminate() } }
        let expectedVersion = try value("newVersion")
        let manifest = installed.appendingPathComponent("manifest.json")
        next.launch()
        wait("New app replaces the stable folder") {
            guard let data = try? Data(contentsOf:manifest), let object = try? JSONSerialization.jsonObject(with:data) as? [String:Any] else { return false }
            return object["version"] as? String == expectedVersion
        }
        let before = try FileManager.default.attributesOfItem(atPath:manifest.path)
        next.terminate(); next.launch()
        // A second actual launch must finish its preparation without rewriting
        // the equal-version copy. Observe the product's real Copy folder state.
        openSettings(next,at:nextURL)
        let nextSettings = next.windows["zirmeto-settings-window"]
        XCTAssertTrue(nextSettings.waitForExistence(timeout:10))
        nextSettings.toolbars.buttons["Browser companion"].click()
        let nextAdd = nextSettings.buttons["browser-add"]
        wait("Updated app discovers the installed browser") { nextAdd.isEnabled }
        nextAdd.click()
        wait("Repeat launch preparation finished") { nextSettings.sheets.buttons["companion-copy-folder"].isEnabled }
        let after = try FileManager.default.attributesOfItem(atPath:manifest.path)
        XCTAssertEqual(before[.systemFileNumber] as? NSNumber,after[.systemFileNumber] as? NSNumber)
        XCTAssertEqual(before[.modificationDate] as? Date,after[.modificationDate] as? Date)
        let report: [String:Any] = ["freshProfile":true,"copyAddressFlow":true,"openedBrowserFromGuide":true,
            "openedBundledBlankPage":true,"extensionLoadFlags":false,
            "profileInjection":false,"storeDNSDisabled":true,"loadedID":extensionID,"realNativeHandshake":true,
            "newerAppFolderReplaced":true,"repeatLaunchDidNotRewrite":true,"newVersion":expectedVersion,"audioCaptured":false]
        try JSONSerialization.data(withJSONObject:report,options:[.sortedKeys,.prettyPrinted]).write(to:output)
    }
    @MainActor private func openSettings(_ app: XCUIApplication, at url: URL) {
        let path = url.resolvingSymlinksInPath().path
        app.activate()
        wait("Zirmeto is foreground before its Settings shortcut") {
            NSWorkspace.shared.frontmostApplication?.bundleURL?.resolvingSymlinksInPath().path == path
        }
        XCTAssertTrue(app.menuBars.menuBarItems["Zirmeto"].waitForExistence(timeout: 10), app.debugDescription)
        // App-directed XCTest keys can stall before dispatch on hosted VMs.
        // Preserve Cmd-comma through the guide's existing trusted HID helper.
        key(0x2B,flags:.maskCommand)
    }
    @MainActor private func configure(_ app: XCUIApplication) {
        app.launchEnvironment["ZIRMETO_HOSTED_SCREENSHOTS"] = "1"
        app.launchArguments = ["--fixture-library-rename","-ZirmetoRenameID",UUID().uuidString,
            "-ApplePersistenceIgnoreState","YES","-AppleLanguages","(en-GB)","-AppleLocale","en_GB"]
    }
    @MainActor private func wait(_ message: String, timeout: TimeInterval = 25, condition: @escaping () -> Bool) {
        let predicate = NSPredicate { _,_ in condition() }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:predicate,object:nil)],timeout:timeout),.completed,message)
    }
    @MainActor private func attach(_ app: XCUIApplication, name: String) {
        let screenshot = XCTAttachment(screenshot:app.screenshot()); screenshot.name = name; screenshot.lifetime = .keepAlways; add(screenshot)
    }
    @MainActor private func key(_ code: CGKeyCode, flags: CGEventFlags = []) {
        // XCTest's app-directed typeKey stalls without delivering keys to this
        // pinned Chromium. Send test-person HID events on the hosted desktop.
        guard let path = ProcessInfo.processInfo.environment["ZIRMETO_LOCAL_GUIDE_KEYS"] else { XCTFail("Missing hosted keyboard helper"); return }
        let process = Process(); process.executableURL = URL(fileURLWithPath:"/usr/bin/sudo")
        process.arguments = [path,String(code),String(flags.rawValue)]
        do { try process.run(); process.waitUntilExit(); XCTAssertEqual(process.terminationStatus,0) }
        catch { XCTFail("Hosted keyboard failed: \(error)") }
    }
}
