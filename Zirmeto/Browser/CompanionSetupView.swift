// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import Observation
import ZirmetoBrowserSetup
import ZirmetoLibrary

@MainActor @Observable private final class PreparedCompanionFolder {
    var path: String?
}

@MainActor @Observable final class CompanionSetup {
    enum Presenter { case library, settings }
    static let shared = CompanionSetup()
    var presenter: Presenter?
    @ObservationIgnored let background: BackgroundBrowserSetup
    @ObservationIgnored let localBackground: BackgroundBrowserSetup
    @ObservationIgnored private let preparedFolder: PreparedCompanionFolder
    var showingLocalGuide = false
    var copiedNotice: String?
    var copyRevision = UUID()
    var launchFailed = false
    private(set) var selectedBrowser: BrowserSetupInstallation.Browser?
    private(set) var installedBrowsers: [BrowserSetupInstallation.Browser] = []
    static let bundledCompanionVersion: String? = {
        guard let url = Bundle.main.url(forResource:"manifest",withExtension:"json",subdirectory:"BrowserCompanion"),
              let data = try? Data(contentsOf:url), let value = try? JSONSerialization.jsonObject(with:data) as? [String:Any] else { return nil }
        return value["version"] as? String
    }()
    static var storeListingPublic: Bool {
        #if DEBUG
        if (MeetingRenameFixture.enabled || RecordingFixture.enabled || LibraryLaunchContext.current.screenshot),
           let override = LibraryLaunchContext.argument("-ZirmetoStoreListingPublic") {
            return override == "YES"
        }
        #endif
        let flag = Bundle.main.object(forInfoDictionaryKey:"ZirmetoStoreListingPublic")
        return flag as? Bool == true || flag as? String == "YES"
    }
    var prepared: Bool { localBackground.state == .waiting && preparedFolder.path != nil }
    var preparationFailed: Bool { if case .failed = localBackground.state { return true }; return false }
    var selectedBrowserName: String { selectedBrowser?.name ?? suggestedBrowser ?? "" }
    private static var fixtureKind: String? {
        #if DEBUG
        if let kind = LibraryLaunchContext.argument("-ZirmetoBrowserCase"),
           (MeetingRenameFixture.enabled || RecordingFixture.enabled || LibraryLaunchContext.current.screenshot),
           ["absent","first","lost","health-ready","health-idle","health-reload","health-reload-no-action","health-reload-no-capability","health-reload-active","health-files","health-outdated","health-legacy"].contains(kind) {
            return kind
        }
        if ProcessInfo.processInfo.environment["ZIRMETO_HOSTED_SCREENSHOTS"] == "1",
           LibraryLaunchContext.argument("-ZirmetoScreenshot") == "settings-browser" { return "first" }
        return nil
        #else
        return nil
        #endif
    }
    private init() {
        let folder = PreparedCompanionFolder()
        preparedFolder = folder
        if let kind = Self.fixtureKind {
            background = BackgroundBrowserSetup {
                if kind == "absent" { throw BrowserSetupFailure.noBrowser }
                if kind == "lost" { throw BrowserSetupFailure.unwritable }
            }
            localBackground = BackgroundBrowserSetup { }
            selectedBrowser = kind == "absent" ? nil : BrowserSetupInstallation.supportedBrowsers.first
            suggestedBrowser = kind == "absent" ? nil : "Chrome"
            discovered = true; hasConnected = kind == "lost"; started = true
            background.trigger(); localBackground.trigger()
        } else {
            background = BackgroundBrowserSetup { try await BrowserSetupClient().connect() }
            localBackground = BackgroundBrowserSetup {
                try await BrowserSetupClient().prepareCompanion()
                // Directory-backed account lookup can block. Resolve during
                // preparation on a utility task, never in the clipboard action.
                let path = try await Task.detached(priority:.utility) {
                    guard let home = BrowserSetupInstallation.accountHome else { throw BrowserSetupError.unavailable }
                    return home.appendingPathComponent(LocalCompanionInstallation.relativePath).path
                }.value
                try Task.checkCancellation()
                await MainActor.run { folder.path = path }
            }
        }
    }
    private(set) var started = false
    private(set) var suggestedBrowser: String?
    private(set) var discovered = false
    private(set) var hasConnected = RecordingPreferences.defaults.bool(forKey:"ZirmetoCompanionHasConnected")
    var noBrowser: Bool { background.state == .failed(.noBrowser) || discovered && suggestedBrowser == nil }
    var canAdd: Bool { discovered && suggestedBrowser != nil && !noBrowser }
    var showLibraryState: Bool { !noBrowser && (CaptureCollection.shared.connected || CaptureCollection.shared.needsUpdate || hasConnected && discovered) }
    var working: Bool { background.state == .settingUp }
    var failed: Bool { if case .failed = background.state { !noBrowser } else { false } }
    func didConnect() {
        guard !hasConnected else { return }
        hasConnected = true; RecordingPreferences.defaults.set(true,forKey:"ZirmetoCompanionHasConnected")
    }
    func start() {
        // AppDelegate excludes screenshot fixtures before calling this path.
        // Do not resolve Library locations/bookmarks just to start browser setup.
        guard !started else { return }
        started = true; trigger()
    }
    func trigger() {
        guard started else { return }
        background.trigger(); localBackground.trigger()
        guard Self.fixtureKind == nil else { return }
        Task {
            let browsers = await Task.detached(priority:.utility) { () -> [BrowserSetupInstallation.Browser] in
                let installed = BrowserSetupInstallation.installedBrowsers()
                let preferred = NSWorkspace.shared.urlForApplication(toOpen:URL(string:"https://example.invalid/")!)
                return installed.sorted { a,b in
                    let x = NSWorkspace.shared.urlForApplication(withBundleIdentifier:a.bundleID) == preferred
                    let y = NSWorkspace.shared.urlForApplication(withBundleIdentifier:b.bundleID) == preferred
                    return x && !y
                }
            }.value
            installedBrowsers = browsers
            let browser = selectedBrowser.flatMap { current in browsers.first { $0.bundleID == current.bundleID } } ?? browsers.first
            selectedBrowser = browser; suggestedBrowser = browser?.name; discovered = true
        }
    }
    func connect() { trigger() }
    func close() { presenter = nil; showingLocalGuide = false; copiedNotice = nil; launchFailed = false }
    func stop() { background.stop(); localBackground.stop() }
    var stateLine: String {
        if noBrowser { return UXText.text("browser.state.needsBrowser") }
        if CaptureCollection.shared.needsUpdate { return UXText.text("browser.state.needsUpdate") }
        let names = Set(CaptureCollection.shared.peers.filter { $0.reconciled && $0.supportsMultiStream }.compactMap(\.browser))
        if CaptureCollection.shared.connected {
            return names.count == 1 ? UXText.text("browser.state.connected",["browser":names.first!]) : UXText.text("browser.state.connectedGeneric")
        }
        switch background.state {
        case .settingUp: return UXText.text("browser.state.settingUp")
        case .waiting: return UXText.text("browser.state.waiting")
        case .failed(let failure):
            let key: String = switch failure {
            case .noBrowser: "browser.state.reason.noBrowser"
            case .unwritable: "browser.state.reason.unwritable"
            case .unsafe: "browser.state.reason.unsafe"
            case .temporary: "browser.state.reason.temporary"
            }
            return UXText.text("browser.state.failed",["reason":UXText.text(key)])
        }
    }
    var connectedStatusText: String {
        let names = Set(CaptureCollection.shared.peers.filter { $0.reconciled && $0.supportsMultiStream }.compactMap(\.browser))
        if names.count == 1, let browser = names.first {
            return UXText.text("settings.browser.status.connected", ["browser": browser])
        }
        return UXText.text("settings.browser.status.connectedGeneric")
    }
    var addLabel: String {
        if !Self.storeListingPublic { return UXText.text("companion.local.add") }
        return suggestedBrowser.map { UXText.text("browser.state.add",["browser":$0]) } ?? UXText.text("browser.state.addGeneric")
    }
    func openExtensionsPageForConnectedBrowser() {
        guard !LibraryLaunchContext.current.screenshot, Self.fixtureKind == nil else { return }
        let connectedName = CaptureCollection.shared.peers
            .first(where: { $0.reconciled && $0.supportsMultiStream && $0.browser != nil })?.browser
        let browser = connectedName.flatMap { name in
            BrowserSetupInstallation.supportedBrowsers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        } ?? selectedBrowser
        guard let browser else { return }
        openExtensionsPage(for: browser)
    }
    private func openExtensionsPage(for browser: BrowserSetupInstallation.Browser) {
        let address = browser.bundleID == "com.microsoft.edgemac" ? "edge://extensions/" : browser.bundleID == "com.brave.Browser" ? "brave://extensions/" : "chrome://extensions/"
        let pasteboard = NSPasteboard.general; pasteboard.clearContents()
        guard pasteboard.setString(address,forType:.string) else { return }
        copiedNotice = UXText.text("companion.local.extensionsCopied"); copyRevision = UUID(); launchFailed = false
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier:browser.bundleID),
              let blank = Bundle.main.url(forResource:"Zirmeto",withExtension:"html") else { launchFailed = true; return }
        // Sandboxed callers cannot send the undeclared "about" scheme to Chrome
        // (kLSAppDoesNotClaimTypeErr). A bundled empty HTML document opens a new
        // tab without a network request. The person pastes the address (D39.1).
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.promptsUserIfNeeded = false // Approved inline failure, no second OS alert.
        NSWorkspace.shared.open([blank],withApplicationAt:app,configuration:configuration) { running,error in
            let failed = running == nil || error != nil
            Task { @MainActor in self.launchFailed = failed }
        }
    }
    func add(from owner: Presenter = .library) {
        guard !LibraryLaunchContext.current.screenshot, Self.fixtureKind == nil, canAdd else { return }
        if !Self.storeListingPublic { showLocalGuide(from:owner); return }
        let url = URL(string:"https://chromewebstore.google.com/detail/pcafdaahfhjiolfpfnlhmljfgoabbaij")!
        let identifiers = BrowserSetupInstallation.supportedBrowsers.map(\.bundleID)
        let preferred = NSWorkspace.shared.urlForApplication(toOpen:url)
        let apps = identifiers.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier:$0) }
        if let app = preferred.flatMap({ apps.contains($0) ? $0 : nil }) ?? apps.first {
            NSWorkspace.shared.open([url],withApplicationAt:app,configuration:NSWorkspace.OpenConfiguration())
        }
    }
    func showLocalGuide(from owner: Presenter) {
        guard canAdd else { return }
        showingLocalGuide = true; presenter = presenter ?? owner
        localBackground.trigger()
    }
    func selectBrowser(_ browser: BrowserSetupInstallation.Browser) {
        guard installedBrowsers.contains(where:{ $0.bundleID == browser.bundleID }) else { return }
        selectedBrowser = browser; suggestedBrowser = browser.name; launchFailed = false
    }
    func copyAddressAndOpen() {
        guard let browser = selectedBrowser else { return }
        openExtensionsPage(for: browser)
    }
    func copyFolder() {
        guard prepared, let path = preparedFolder.path else { return }
        let pasteboard = NSPasteboard.general; pasteboard.clearContents()
        guard pasteboard.setString(path,forType:.string) else { return }
        copiedNotice = UXText.text("companion.local.copied"); copyRevision = UUID()
    }
}
struct CompanionSetupView: View {
    @State private var setup = CompanionSetup.shared
    @State private var captures = CaptureCollection.shared
    private var sample: Bool {
        #if DEBUG
        LibraryLaunchContext.current.screenshot && LibraryLaunchContext.argument("-ZirmetoCompanionBoard") == "YES"
        #else
        false
        #endif
    }
    private var connected: Bool { !sample && captures.connected }
    private var setupComplete: Bool { !sample && captures.setupComplete }
    private var browsers: [String] { sample ? ["Chrome"] : Array(Set(captures.peers.filter(\.reconciled).compactMap(\.browser))).sorted() }
    private var added: Bool { sample || connected }
    var body: some View {
        if setup.showingLocalGuide { LocalCompanionGuide() }
        else { standard }
    }
    private var standard: some View {
        VStack(alignment:.leading,spacing:20) {
            VStack(alignment:.leading,spacing:6) {
                Text(UXText.text("companion.title")).font(.system(size:20,weight:.bold)).accessibilityAddTraits(.isHeader)
                Text(UXText.text("companion.body")).foregroundStyle(ZirmetoTheme.ink2).lineSpacing(4).fixedSize(horizontal:false,vertical:true)
            }
            VStack(spacing:0) {
                step(1,done:added,title:"companion.addStep.title",caption:addCaption) {
                    if !added { Button(setup.addLabel) { setup.add() }.inkProminentButton().disabled(!setup.canAdd).accessibilityIdentifier("companion-add") }
                }
                Divider()
                step(2,done:setupComplete,title:"companion.connectStep.title",caption:connectCaption) {
                    if added && !connected && setup.failed {
                        Button(UXText.text("common.tryAgain")) { setup.connect() }
                            .inkProminentButton().disabled(setup.working).accessibilityIdentifier("companion-connect")
                    }
                }
            }.background(ZirmetoTheme.field,in:RoundedRectangle(cornerRadius:8))
                .overlay { RoundedRectangle(cornerRadius:8).stroke(ZirmetoTheme.cardStroke) }
            BrowserCompanionHealthView(presenter:setup.presenter ?? .library)
            if CompanionSetup.storeListingPublic {
                Button(UXText.text("companion.local.add")) { setup.showLocalGuide(from:setup.presenter ?? .library) }.buttonStyle(.link).disabled(!setup.canAdd)
            }
            HStack(alignment:.top,spacing:10) {
                Image(systemName:"lock").frame(width:14).accessibilityHidden(true)
                Text(UXText.text("companion.privacy.folder", ["folder": LibraryLocationModel.shared.displayPath])).fixedSize(horizontal:false,vertical:true)
            }.font(.system(size:11.5)).foregroundStyle(ZirmetoTheme.ink2)
            HStack(spacing:10) {
                Spacer()
                Button(UXText.text("common.notNow")) { setup.close() }.keyboardShortcut(.cancelAction)
                let done = Button(UXText.text("common.done")) { setup.close() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("companion-done")
                if setupComplete {
                    done.inkProminentButton()
                } else {
                    done.buttonStyle(.bordered).disabled(true)
                }
            }.controlSize(.large)
        }.font(.system(size:13)).padding(26).frame(width:540)
            .centerSheetSurface()
            .accessibilityElement(children:.contain).accessibilityLabel(UXText.text("companion.title"))
            .accessibilityIdentifier("companion-setup-dialog")
    }
    private var addCaption: String {
        if !sample && setup.noBrowser { return UXText.text("browser.state.needsBrowser") }
        if !added { return UXText.text("companion.addStep.notAdded") }
        if browsers.count == 1 { return UXText.text("companion.addStep.done",["browser":browsers[0]]) }
        if browsers.isEmpty { return UXText.text("settings.browser.status.connectedGeneric") }
        return UXText.text("companion.addStep.doneSeveral",["browsers":LibraryFormat(locale:UXText.locale,language:UXText.language).list(browsers)])
    }
    private var connectCaption: String { added ? setup.stateLine : "" }
    private func step<Content:View>(_ number: Int, done: Bool, title: String, caption: String, @ViewBuilder action: () -> Content) -> some View {
        HStack(spacing:14) {
            ZStack {
                if done { Circle().fill(ZirmetoTheme.stepDoneFill); Image(systemName:"checkmark").fontWeight(.bold).foregroundStyle(ZirmetoTheme.onSuccess) }
                else {
                    Circle().stroke(ZirmetoTheme.accent,lineWidth:2)
                    if number == 2 && added && setup.working { ProgressView().controlSize(.small) }
                    else { Text(String(number)).fontWeight(.bold).foregroundStyle(ZirmetoTheme.accentInk) }
                }
            }.frame(width:28,height:28)
                .accessibilityElement(children:.ignore).accessibilityLabel(UXText.text(done ? "companion.step.a11y.done" : number == 2 && added && setup.working ? "companion.step.a11y.working" : "companion.step.a11y.pending",["n":String(number)]))
            VStack(alignment:.leading,spacing:3) {
                Text(UXText.text(title)).fontWeight(.semibold)
                if !caption.isEmpty { Text(caption).font(.system(size:11.5)).foregroundStyle(number == 2 && setup.failed && !done ? ZirmetoTheme.warnInk : ZirmetoTheme.ink2).fixedSize(horizontal:false,vertical:true) }
            }
            Spacer(minLength:4)
            action().controlSize(.large)
        }.padding(.horizontal,16).padding(.vertical,14).frame(minHeight:62)
    }
}
