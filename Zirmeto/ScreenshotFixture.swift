// SPDX-License-Identifier: GPL-3.0-or-later
#if DEBUG
import AppKit
import Observation

/// Fixture-only entry point. Never starts capture or playback. Enabled solely by the
/// hosted screenshot test's launch environment, and absent from release builds.
@MainActor
enum ScreenshotFixture {
    nonisolated static var customDirectory: URL? {
        longMeetingDirectory ?? noSpeechDirectory ?? longLibraryDirectory
    }

    static let noSpeechDirectory: URL? = {
        guard ProcessInfo.processInfo.environment["ZIRMETO_HOSTED_SCREENSHOTS"] == "1",
              LibraryLaunchContext.argument("-ZirmetoNoSpeechFixture") == "YES" else { return nil }
        let source = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/Fixtures/Library/main")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ZirmetoNoSpeech-" + UUID().uuidString)
        do {
            try FileManager.default.copyItem(at: source, to: directory)
            let meetingDir = directory.appendingPathComponent("root/Recording-a0000000-0000-4000-8000-000000000001")
            let transcriptURL = meetingDir.appendingPathComponent("transcript.json")
            var transcript = try JSONSerialization.jsonObject(with: Data(contentsOf: transcriptURL)) as! [String: Any]
            transcript["items"] = []
            transcript["speakers"] = [:]
            try JSONSerialization.data(withJSONObject: transcript).write(to: transcriptURL, options: .atomic)
            // Write a short silent native output WAV so RecordingDetailsReport shows the permission hint ("Open System Settings").
            let silentWavURL = meetingDir.appendingPathComponent("track-output-silent.wav")
            let sampleRate: UInt32 = 16000
            let frames: UInt32 = 16000
            let dataSize: UInt32 = frames * 2
            var wav = Data()
            func putLE<T: FixedWidthInteger>(_ v: T) {
                var le = v.littleEndian
                withUnsafeBytes(of: &le) { wav.append(contentsOf: $0) }
            }
            wav.append(contentsOf: "RIFF".utf8); putLE(36 + dataSize)
            wav.append(contentsOf: "WAVEfmt ".utf8); putLE(UInt32(16)); putLE(UInt16(1)); putLE(UInt16(1))
            putLE(sampleRate); putLE(sampleRate * 2); putLE(UInt16(2)); putLE(UInt16(16))
            wav.append(contentsOf: "data".utf8); putLE(dataSize)
            wav.append(Data(count: Int(dataSize)))
            try wav.write(to: silentWavURL, options: .atomic)
            let sessionURL = meetingDir.appendingPathComponent("session.json")
            if var session = (try? JSONSerialization.jsonObject(with: Data(contentsOf: sessionURL))) as? [String: Any] {
                session["tracks"] = [[
                    "id": "output",
                    "label": "This computer",
                    "kind": "system",
                    "file": "track-output-silent.wav",
                    "sampleRate": 16000,
                    "channels": 1,
                    "frames": 16000,
                    "receivedFrames": 16000,
                    "startOffsetMs": 0
                ]]
                try JSONSerialization.data(withJSONObject: session).write(to: sessionURL, options: .atomic)
            }
            let meetingURL = meetingDir.appendingPathComponent("meeting.json")
            if var meeting = (try? JSONSerialization.jsonObject(with: Data(contentsOf: meetingURL))) as? [String: Any] {
                var details = (meeting["recordingDetails"] as? [String: Any]) ?? [:]
                var writingDown = (details["writingDown"] as? [String: Any]) ?? [:]
                writingDown["silentTracks"] = ["output"]
                details["writingDown"] = writingDown
                meeting["recordingDetails"] = details
                try JSONSerialization.data(withJSONObject: meeting, options: [.sortedKeys]).write(to: meetingURL, options: .atomic)
            }
            return directory
        } catch { preconditionFailure("Cannot prepare no-speech screenshot fixture: \(error)") }
    }()

    static let longLibraryDirectory: URL? = {
        guard ProcessInfo.processInfo.environment["ZIRMETO_HOSTED_SCREENSHOTS"] == "1",
              LibraryLaunchContext.argument("-ZirmetoLongLibraryFixture") == "YES" else { return nil }
        let source = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/Fixtures/Library/main")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ZirmetoLongLibrary-" + UUID().uuidString)
        do {
            try FileManager.default.copyItem(at: source, to: directory)
            let root = directory.appendingPathComponent("root")
            let template = root.appendingPathComponent("Recording-a0000000-0000-4000-8000-000000000001")
            let formatter = ISO8601DateFormatter()
            let baseDate = formatter.date(from: "2026-10-27T08:30:00Z")!
            for index in 1...30 {
                let uuid = String(format: "b0000000-0000-4000-8000-%012d", index)
                let dest = root.appendingPathComponent("Recording-\(uuid)")
                try FileManager.default.copyItem(at: template, to: dest)
                let meetingDate = baseDate.addingTimeInterval(TimeInterval(-index * 4 * 3600))
                let dateStr = formatter.string(from: meetingDate)
                let sessionURL = dest.appendingPathComponent("session.json")
                if var session = (try? JSONSerialization.jsonObject(with: Data(contentsOf: sessionURL))) as? [String: Any] {
                    session["id"] = uuid
                    session["title"] = "Fixture meeting \(index)"
                    session["createdAt"] = dateStr
                    try JSONSerialization.data(withJSONObject: session).write(to: sessionURL, options: .atomic)
                }
                let metaURL = dest.appendingPathComponent("metadata.json")
                if var meta = (try? JSONSerialization.jsonObject(with: Data(contentsOf: metaURL))) as? [String: Any] {
                    meta["id"] = uuid
                    meta["title"] = "Fixture meeting \(index)"
                    meta["recordedAtUtc"] = dateStr
                    try JSONSerialization.data(withJSONObject: meta).write(to: metaURL, options: .atomic)
                }
            }
            return directory
        } catch { preconditionFailure("Cannot prepare long library screenshot fixture: \(error)") }
    }()

    /// A long sealed input is copied and extended by the app inside its own
    /// sandbox. The UI runner cannot write another app's container.
    static let longMeetingDirectory: URL? = {
        guard ProcessInfo.processInfo.environment["ZIRMETO_HOSTED_SCREENSHOTS"] == "1",
              ["library", "meeting"].contains(LibraryLaunchContext.argument("-ZirmetoScreenshot") ?? ""),
              LibraryLaunchContext.argument("-ZirmetoLongMeetingFixture") == "YES" else { return nil }
        let source = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/Fixtures/Library/main")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ZirmetoLongMeeting-" + UUID().uuidString)
        do {
            try FileManager.default.copyItem(at: source, to: directory)
            for recordingID in ["Recording-a0000000-0000-4000-8000-000000000001", "Recording-a0000000-0000-4000-8000-000000000002"] {
                let file = directory.appendingPathComponent("root/\(recordingID)/transcript.json")
                guard FileManager.default.fileExists(atPath: file.path) else { continue }
                var body = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String:Any]
                var items = body["items"] as! [[String:Any]]
                for index in 0..<30 {
                    items.append(["speaker":["marta","dario","guest"][index % 3],"startMs":1_000_000 + index * 30_000,
                                  "endMs":1_008_000 + index * 30_000,
                                  "text":"We will review this decision with the team and keep the updated figures in the meeting notes."])
                }
                body["items"] = items
                try JSONSerialization.data(withJSONObject: body).write(to: file, options: .atomic)
            }
            return directory
        } catch { preconditionFailure("Cannot prepare long meeting screenshot fixture: \(error)") }
    }()
    static func launchIfRequested() -> Bool {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("-ZirmetoScreenshot") else { return false }
        let scheme = value("-ZirmetoScreenshotScheme", in: arguments) ?? "light"
        guard ProcessInfo.processInfo.environment["ZIRMETO_HOSTED_SCREENSHOTS"] == "1",
              let name = value("-ZirmetoScreenshot", in: arguments),
              ["window", "sheet", "library", "first-run", "meeting", "voices-question", "record-first", "test-recording-testing", "test-recording-result", "test-recording-refused", "recording", "received", "export", "search", "settings-recording", "settings-transcription", "settings-voices", "settings-library", "settings-browser", "settings-updates", "about"].contains(name),
              ["light", "dark"].contains(scheme),
              let directory = value("-ZirmetoFixture", in: arguments),
              let clock = value("-ZirmetoNow", in: arguments),
              ISO8601DateFormatter().date(from: clock) != nil else {
            NSLog("Invalid or non-hosted screenshot invocation")
            NSApp.terminate(nil)
            return true
        }
        if scheme == "dark" {
            NSApp.appearance = NSAppearance(named: .darkAqua)
        }
        // LibraryLaunchContext consumes the validated frozen clock for Library
        // boards; the legacy document capture has no wall-clock labels.
        let fixture = URL(fileURLWithPath: directory, isDirectory: true)
            .appendingPathComponent("meeting.opus")
        if let path = value("-ZirmetoOpenFile", in: arguments) { LegacyOpening.openDocument(URL(fileURLWithPath: path)) }
        if name == "window" || name == "sheet" {
            Task { @MainActor in
                // The normal facade dispatches now or retains the request until
                // its handler is installed. No timed startup polling is needed.
                LegacyOpening.openDocument(fixture)
            }
        }

        if name == "about" { Task { @MainActor in AboutPanel.show() } }
        if name.hasPrefix("settings-") {
            Task { @MainActor in
                SettingsNavigation.shared.tab = SettingsTab(rawValue:String(name.dropFirst("settings-".count))) ?? .recording
                if name == "settings-voices" {
                    SettingsNavigation.shared.tab = .transcription; SettingsNavigation.shared.savedVoices=true
                    RecordingPreferences.defaults.set(true,forKey:"ZirmetoVoicesSetupSeen")
                }
                ApplicationWindows.preferences()
                NSApp.activate(ignoringOtherApps: true)
            }
        }
        return true
    }

    private static func value(_ key: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: key), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    private nonisolated static let libraryScreenshotNames: Set<String> = [
        "library", "first-run", "meeting", "voices-question", "record-first",
        "test-recording-testing", "test-recording-result", "test-recording-refused",
        "recording", "received", "export", "search"
    ]
    private static var prepared = Set<ObjectIdentifier>()
    static func prepareLibrary(_ window: NSWindow) {
        guard libraryScreenshotNames.contains(LibraryLaunchContext.argument("-ZirmetoScreenshot") ?? ""),
              ProcessInfo.processInfo.environment["ZIRMETO_HOSTED_SCREENSHOTS"] == "1" else { return }
        guard prepared.insert(ObjectIdentifier(window)).inserted else { return }
        prepare(window, sheet: false, boardSize: true)
        window.setAccessibilityIdentifier("zirmeto-library-window")
        localBoardRender(window)
    }
    /// Explicit local workflow fallback for a locked console without XCTest
    /// automation. Renders only this app's fixture view, never the desktop.
    private static func localBoardRender(_ window: NSWindow) {
        guard ProcessInfo.processInfo.environment["ZIRMETO_LOCAL_WORKFLOW_TESTS"] == "1",
              let name = LibraryLaunchContext.argument("-ZirmetoScreenshot"), libraryScreenshotNames.contains(name),
              !RecordingFixture.enabled else { return }
        Task { @MainActor in
            @MainActor func ready() -> Bool {
                switch name {
                case "first-run": return LibraryStore.shared.loaded
                case "library": return LibraryStore.shared.loaded && MeetingNavigation.shared.detail != nil
                case "meeting": return MeetingNavigation.shared.detail != nil
                case "recording": return MeetingNavigation.shared.detail?.meeting.state.lifecycle == .recording
                case "received": return LibraryStore.shared.selected?.state.origin == .received
                case "search": return LibrarySearchModel.shared.hits.count == 4
                default: return window.attachedSheet != nil
                }
            }
            while !ready() {
                let (events, signal) = AsyncStream<Void>.makeStream()
                withObservationTracking { _ = ready() } onChange: { signal.yield(); signal.finish() }
                let observer = NotificationCenter.default.addObserver(forName:NSWindow.willBeginSheetNotification,object:window,queue:.main) { _ in signal.yield(); signal.finish() }
                var iterator = events.makeAsyncIterator(); _ = await iterator.next()
                NotificationCenter.default.removeObserver(observer)
            }
            if name == "meeting", CommandLine.arguments.contains("--speaker-editor-preview"),
               let meeting=MeetingNavigation.shared.detail?.meeting {
                await MeetingRenameCoordinator.shared.previewSpeaker(meeting)
            }
            if let query = LibraryLaunchContext.argument("-ZirmetoFindPreview"), !query.isEmpty,
               let detail = MeetingNavigation.shared.detail {
                await applyFindPreview(query, to: detail)
            }
            await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
            let customSize = LibraryLaunchContext.argument("-ZirmetoScreenshotSize") != nil
            guard (name != "first-run" || LibraryStore.shared.loaded && LibraryStore.shared.meetings.isEmpty),
                  (name != "recording" || MeetingNavigation.shared.detail?.meeting.state.lifecycle == .recording),
                  (name != "meeting" || MeetingNavigation.shared.detail != nil),
                  (name != "library" || MeetingNavigation.shared.detail != nil),
                  (name != "export" || window.attachedSheet != nil),
                  (name != "search" || LibrarySearchModel.shared.hits.count == 4),
                  (customSize || window.frame.size == NSSize(width:1120,height:720)),
                  let frame = window.contentView?.superview else { exit(1) }
            let width = Int(frame.bounds.width.rounded()), height = Int(frame.bounds.height.rounded())
            guard width > 0, height > 0,
                  let image = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:width,pixelsHigh:height,
                    bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0) else { exit(1) }
            image.size = frame.bounds.size
            frame.layoutSubtreeIfNeeded(); frame.cacheDisplay(in:frame.bounds,to:image)
            if let sheet = window.attachedSheet, let view = sheet.contentView?.superview,
               let overlay = view.bitmapImageRepForCachingDisplay(in:view.bounds) {
                view.layoutSubtreeIfNeeded(); view.cacheDisplay(in:view.bounds,to:overlay)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep:image)
                let sheetImage = NSImage(size:view.bounds.size); sheetImage.addRepresentation(overlay)
                sheetImage.draw(in:NSRect(x:sheet.frame.minX - window.frame.minX,
                    y:sheet.frame.minY - window.frame.minY,width:sheet.frame.width,height:sheet.frame.height))
                NSGraphicsContext.restoreGraphicsState()
            }
            guard let png = image.representation(using:.png,properties:[:]),
                  let output = try? JSONSerialization.data(withJSONObject:["board":name,"width":width,"height":height,"pngBase64":png.base64EncodedString()]) else { exit(1) }
            FileHandle.standardOutput.write(output + Data([10])); exit(0)
        }
    }
    static func applyFindPreview(_ query: String, to detail: MeetingDetailModel) async {
        let startRevision = detail.find.completedRevision
        detail.find.visible = true
        detail.find.query = query
        await detail.find.waitForCompletion(of: query, after: startRevision)
    }
    static func prepareLegacy(_ window: NSWindow) {
        guard let name = LibraryLaunchContext.argument("-ZirmetoScreenshot"), ["window", "sheet"].contains(name),
              ProcessInfo.processInfo.environment["ZIRMETO_HOSTED_SCREENSHOTS"] == "1" else { return }
        guard prepared.insert(ObjectIdentifier(window)).inserted else { return }
        prepare(window, sheet: name == "sheet", boardSize: LibraryLaunchContext.argument("-ZirmetoScreenshotSize") == "1120x720")
    }
    /// Initial frame requested for a hosted library screenshot launch, used by
    /// `ZirmetoApp` and `LibraryView` so narrow launches collapse before Frame 1.
    nonisolated static var requestedLibrarySize: NSSize? {
        guard let name = LibraryLaunchContext.argument("-ZirmetoScreenshot"),
              libraryScreenshotNames.contains(name) else { return nil }
        return requestedSize
    }

    private nonisolated static var requestedSize: NSSize? {
        guard ProcessInfo.processInfo.environment["ZIRMETO_HOSTED_SCREENSHOTS"] == "1",
              LibraryLaunchContext.argument("-ZirmetoScreenshot") != nil,
              let raw = LibraryLaunchContext.argument("-ZirmetoScreenshotSize") else { return nil }
        if raw == "narrow" { return NSSize(width: 560, height: 720) }
        let parts = raw.split(separator: "x")
        guard parts.count == 2, let w = Double(parts[0]), let h = Double(parts[1]), w >= 320, h >= 320 else { return nil }
        return NSSize(width: w, height: h)
    }

    private static func prepare(_ window: NSWindow, sheet: Bool, boardSize: Bool) {
        if LibraryLaunchContext.screenshotDark { window.appearance = NSAppearance(named: .darkAqua) }
        window.setAccessibilityIdentifier("zirmeto-screenshot-window")
        ScrollEdgeChrome.configureUnifiedWindow(window)
        guard let screen = window.screen ?? NSScreen.main else { NSApp.terminate(nil); return }
        // The board-size job selects a larger display mode before launch. Keep
        // every edge on screen; never pass by clipping an offscreen window.
        let size = requestedSize
        let frame = NSRect(x: screen.visibleFrame.minX + 24, y: screen.visibleFrame.minY + 16,
                           width: size?.width ?? (boardSize ? 1120 : 960),
                           height: size?.height ?? (boardSize ? 720 : 640))
        guard screen.visibleFrame.contains(frame) else { NSApp.terminate(nil); return }
        window.setFrame(frame, display: true)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if sheet {
            // HARMONY §7 confirmation 1. This presents the native sheet for the
            // capture spike only; it does not implement recording-close behavior.
            let alert = NSAlert()
            alert.messageText = "A recording is running"
            alert.informativeText = "Stop and keep it, or keep recording in the background?"
            alert.addButton(withTitle: "Stop and keep it").keyEquivalent = "\r"
            alert.addButton(withTitle: "Keep recording").keyEquivalent = "\u{1B}"
            alert.beginSheetModal(for: window) { response in
                // Expose only the fixture result to the keyboard regression tests.
                // Neither action starts or stops a real recording.
                window.setAccessibilityIdentifier(response == .alertFirstButtonReturn
                    ? "zirmeto-screenshot-stopped" : "zirmeto-screenshot-kept")
            }
        }
    }
}
#endif
