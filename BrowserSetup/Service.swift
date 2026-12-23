// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ZirmetoBrowserSetup

final class BrowserSetupConnection: NSObject, ZirmetoBrowserSetupService, @unchecked Sendable {
    private static let queue = DispatchQueue(label:"io.codemyriad.zirmeto.browser-install",qos:.utility)
    func prepareCompanion(bookmark: Data, reply: @escaping @Sendable (NSError?) -> Void) {
        Self.queue.async {
            do {
                guard var home = BrowserSetupInstallation.accountHome else { throw BrowserSetupError.unavailable }
                #if DEBUG
                if let fixture = Bundle.main.object(forInfoDictionaryKey:"ZirmetoSetupFixtureHome") as? String {
                    guard fixture.contains("/build/browser-connect-fixture-"), fixture.hasPrefix(home.path+"/") else { throw BrowserSetupError.unsafePath }
                    home = URL(fileURLWithPath:fixture,isDirectory:true)
                }
                #endif
                let contents = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
                let source = try HostAccess(bookmark,expected:contents.appendingPathComponent("Resources/BrowserCompanion"))
                defer { withExtendedLifetime(source) {} }
                _ = try LocalCompanionInstallation(home:home,source:source.url).install()
                reply(nil)
            } catch { reply(BrowserSetupFailure(error).nsError) }
        }
    }
    func connect(audioHostBookmark: Data, controlHostBookmark: Data, reply: @escaping @Sendable (Int,NSError?) -> Void) {
        Self.queue.async {
            do {
                guard var home = BrowserSetupInstallation.accountHome else { throw BrowserSetupError.unavailable }
                var browsers: [String]? = nil
                #if DEBUG
                // Only signed fixture metadata chooses a generated home. The
                // production RPC has no path/command arguments, even in Debug.
                if let fixture = Bundle.main.object(forInfoDictionaryKey:"ZirmetoSetupFixtureHome") as? String {
                    guard fixture.contains("/build/browser-connect-fixture-"), fixture.hasPrefix(home.path + "/") else { throw BrowserSetupError.unsafePath }
                    home = URL(fileURLWithPath:fixture,isDirectory:true)
                    browsers = (Bundle.main.object(forInfoDictionaryKey:"ZirmetoSetupFixtureBrowsers") as? [String]) ?? BrowserSetupInstallation.browsers
                }
                #endif
                let contents = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
                let audio = try HostAccess(audioHostBookmark,expected:contents.appendingPathComponent("MacOS/zirmeto-browser-host"))
                let control = try HostAccess(controlHostBookmark,expected:contents.appendingPathComponent("MacOS/zirmeto-control-host"))
                defer { withExtendedLifetime((audio,control)) {} }
                let count = try BrowserSetupInstallation(home:home,contents:contents,browsers:browsers).install()
                reply(count,nil)
            } catch {
                reply(0,BrowserSetupFailure(error).nsError)
            }
        }
    }
}
private final class HostAccess {
    let url: URL
    private let started: Bool
    init(_ bookmark: Data, expected: URL) throws {
        var stale = false
        url = try URL(resolvingBookmarkData:bookmark,options:[.withoutUI],relativeTo:nil,bookmarkDataIsStale:&stale)
        guard !stale, url.isFileURL, url.resolvingSymlinksInPath().path == expected.resolvingSymlinksInPath().path else { throw BrowserSetupError.invalidHost }
        started = url.startAccessingSecurityScopedResource()
    }
    deinit { if started { url.stopAccessingSecurityScopedResource() } }
}
final class BrowserSetupListener: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with:ZirmetoBrowserSetupService.self)
        connection.exportedObject = BrowserSetupConnection()
        connection.resume(); return true
    }
}
