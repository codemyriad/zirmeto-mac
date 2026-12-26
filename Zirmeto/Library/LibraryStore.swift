// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Darwin
import ZirmetoLibrary
import ZirmetoLibraryWatchers
import Observation

struct LibraryLaunchContext {
    var root: URL = LibraryLocation.standardRoot
    var previousRoots: [URL] = []
    var locationProblem: String?
    var now: Date?
    var timeZone = TimeZone.current
    var activity: [UUID: CaptureActivity] = [:]
    var screenshot = false
    var screenshotDark = false
    var scansLibrary = true
    var automaticallyConsidersTranscriptions = true
    static var screenshotDark: Bool { argument("-ZirmetoScreenshotScheme") == "dark" }
    static var current: Self {
        var context = Self()
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--browser-capture-self-test") { context.scansLibrary = CaptureFixture.enabled }
        if arguments.contains("--import-lifecycle-self-test") { context.automaticallyConsidersTranscriptions = false }
        if arguments.contains(where: { ["--test-recording-self-test", "--recording-saving-self-test", "--parakeet-self-test", "--models-network-self-test", "--whistle-self-test", "--recording-self-test", "--recording-sink-self-test", "--export-self-test"].contains($0) }) ||
            ["window", "sheet"].contains(argument("-ZirmetoScreenshot") ?? "") {
            context.scansLibrary = false
        }
        if ProcessInfo.processInfo.environment["ZIRMETO_HOSTED_SCREENSHOTS"] == "1",
           let name = argument("-ZirmetoScreenshot"), ["library", "first-run", "meeting", "voices-question", "record-first", "test-recording-testing", "test-recording-result", "test-recording-refused", "recording", "received", "export", "search", "settings-recording", "settings-transcription", "settings-library", "settings-browser", "settings-updates", "settings-voices", "about"].contains(name),
           let path = argument("-ZirmetoFixture"), let clock = argument("-ZirmetoNow"),
           let date = ISO8601DateFormatter().date(from: clock) {
            let directory = ScreenshotFixture.customDirectory ?? URL(fileURLWithPath: path)
            context.root = directory.appendingPathComponent("root")
            context.now = date; context.timeZone = TimeZone(identifier: "Europe/Rome")!; context.screenshot = true; context.screenshotDark = screenshotDark
            if let bytes = try? Data(contentsOf: directory.appendingPathComponent("activity.json")),
               let phases = try? JSONDecoder().decode([String: String].self, from: bytes) {
                for (id, phase) in phases { if let id = UUID(uuidString: id) { context.activity[id] = phase == "saving" ? .saving : .recording } }
            }
            // Accessibility checks for the idle Record action use the same
            // read-only meetings with no capture activity, rather than a live header.
            if argument("-ZirmetoFixtureActivity") == "none" { context.activity = [:] }
        }
        #endif
        #if DEBUG
        if let root = RecordingFixture.root { context.root = root; context.screenshot = false; context.screenshotDark = false; context.now = nil }
        if let root = MeetingRenameFixture.root { context.root = root; context.screenshot = false; context.screenshotDark = false; context.now = nil; context.activity = [:] }
        #endif
        if context.scansLibrary {
            do {
                let location = try LibraryLocation.read(file:locationFile,defaultRoot:context.root)
                context.root = location.primary; context.previousRoots = Array(location.roots.dropFirst())
            } catch { context.locationProblem = error.localizedDescription }
        }
        return context
    }
    static var locationFile: URL {
        #if DEBUG
        if ProcessInfo.processInfo.environment["ZIRMETO_HOSTED_SCREENSHOTS"] == "1" {
            let id = MeetingRenameFixture.id?.uuidString ?? SettingsFixture.id?.uuidString ?? argument("-ZirmetoCaptureID").flatMap { UUID(uuidString:$0)?.uuidString } ?? String(ProcessInfo.processInfo.processIdentifier)
            return SettingsFixture.temporaryDirectory.appendingPathComponent("ZirmetoSettingsFixture-" + id + "/library-location.json")
        }
        #endif
        return LibraryLocation.standardFile
    }
    static func argument(_ key: String) -> String? {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: key), index + 1 < args.count else { return nil }
        return args[index + 1]
    }
}
private final class NativeActivity: CaptureActivityProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var phases: [UUID: CaptureActivity]
    init(_ phases: [UUID: CaptureActivity]) { self.phases = phases }
    func replace(_ phases: [UUID: CaptureActivity]) -> [UUID:CaptureActivity] {
        lock.lock(); defer { lock.unlock() }
        let before = self.phases; self.phases = phases; return before
    }
    func snapshot() -> [UUID: CaptureActivity] {
        lock.lock(); let value = phases; lock.unlock()
        return value.merging(CaptureActivityStore.shared.snapshot()) { _,owned in owned }
    }
}
@MainActor @Observable
final class LibraryStore {
    private struct GroupsCacheKey: Equatable {
        let snapshotGeneration: UInt64
        let filter: LibraryPreferences.Filter
        let starredKeys: Set<String>
        let fixedNow: Date?
        let currentDayStart: Date
        let timeZone: TimeZone
        let locale: Locale
        let language: ZirmetoLanguage
    }
    private struct GroupsCache {
        let key: GroupsCacheKey
        let groups: [LibraryDayGroup]
    }
    static let shared = LibraryStore()
    private(set) var context: LibraryLaunchContext
    private(set) var snapshot: LibraryScan? {
        didSet { snapshotGeneration &+= 1 }
    }
    @ObservationIgnored private var snapshotGeneration: UInt64 = 0
    @ObservationIgnored private var cachedGroups: GroupsCache?
    var selectedKeys: Set<String> = [] {
        didSet {
            importedSelectionRequest.selectionChanged(to: selectedKeys,
                awaitingPublication: selectionFolderWhenAvailable != nil)
        }
    }
    var selectedKey: String? {
        get { selectedKeys.count == 1 ? selectedKeys.first : nil }
        set { selectedKeys = newValue.map { [$0] } ?? [] }
    }
    var primarySelectedKey: String? {
        if let single = selectedKey { return single }
        guard !selectedKeys.isEmpty else { return nil }
        return meetings.first { selectedKeys.contains($0.libraryKey) }?.libraryKey
    }
    var selectedMeetings: [LibraryMeeting] {
        guard !selectedKeys.isEmpty else { return [] }
        return meetings.filter { selectedKeys.contains($0.libraryKey) }
    }
    @discardableResult
    func stepSelection(_ delta: Int) -> Bool {
        let ordered = groups.flatMap { $0.meetings.map(\.libraryKey) }
        guard !ordered.isEmpty else { return false }
        guard let current = primarySelectedKey, let index = ordered.firstIndex(of: current) else {
            selectedKey = delta >= 0 ? ordered.first : ordered.last
            return true
        }
        let next = min(max(index + delta, 0), ordered.count - 1)
        selectedKey = ordered[next]
        return true
    }
    private(set) var loaded = false
    private(set) var revision = 0
    private(set) var offline = false
    @ObservationIgnored private let activity: NativeActivity
    @ObservationIgnored private var scanners: [URL:LibraryScanner] = [:]
    @ObservationIgnored private var watchers: [LibraryWatcher] = []
    @ObservationIgnored private var rootSnapshots: [URL:LibraryScan] = [:]
    @ObservationIgnored private var epoch = 0
    @ObservationIgnored private var started = false
    @ObservationIgnored private var pending = Set<URL>()
    @ObservationIgnored private var scanning = false
    // A completed capture is discovered and queued for transcription inside
    // this scan. Keep update installation out of the saving-to-queue handoff.
    var isRefreshing: Bool { scanning || !pending.isEmpty }
    @ObservationIgnored private var selectionWhenAvailable: String?
    @ObservationIgnored private var selectionFolderWhenAvailable: URL?
    var preferences: LibraryPreferences {
        didSet { preferences.save(to:RecordingPreferences.defaults) }
    }
    func toggleStar(_ meeting: LibraryMeeting) {
        preferences.toggle(meeting.libraryKey)
        if preferences.filter == .starred && !preferences.starredKeys.contains(meeting.libraryKey) {
            selectedKeys.remove(meeting.libraryKey)
        }
        LibrarySearchModel.shared.refresh()
    }
    func isStarred(_ meeting: LibraryMeeting) -> Bool { preferences.starredKeys.contains(meeting.libraryKey) }
    var visibleMeetings: [LibraryMeeting] {
        preferences.filter == .all ? meetings : meetings.filter { isStarred($0) }
    }
    var meetings: [LibraryMeeting] { snapshot?.meetings ?? [] }
    var groups: [LibraryDayGroup] {
        let currentSnapshot = snapshot
        let prefs = preferences
        let currentContext = context
        let now = currentContext.now ?? Date()
        let timeZone = currentContext.timeZone == .autoupdatingCurrent ? TimeZone.current : currentContext.timeZone
        let language = UXText.language
        let locale = currentContext.screenshot && language == .en ? Locale(identifier: "en_GB") : Locale.current
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let key = GroupsCacheKey(
            snapshotGeneration: snapshotGeneration,
            filter: prefs.filter,
            starredKeys: prefs.filter == .starred ? prefs.starredKeys : [],
            fixedNow: currentContext.now,
            currentDayStart: calendar.startOfDay(for: now),
            timeZone: timeZone,
            locale: locale,
            language: language
        )
        if let cached = cachedGroups, cached.key == key {
            return cached.groups
        }
        let currentMeetings = currentSnapshot?.meetings ?? []
        let visible = prefs.filter == .all ? currentMeetings : currentMeetings.filter { prefs.starredKeys.contains($0.libraryKey) }
        let currentFormat = LibraryFormat(timeZone: timeZone, now: now, locale: locale, language: language)
        let built = LibraryScan(meetings: visible, issues: []).groups(format: currentFormat)
        cachedGroups = GroupsCache(key: key, groups: built)
        return built
    }
    var selected: LibraryMeeting? { meetings.first { $0.libraryKey == selectedKey } }
    var format: LibraryFormat { .init(timeZone: context.timeZone, now: context.now ?? Date(),locale:context.screenshot && UXText.language == .en ? Locale(identifier:"en_GB") : .current) }
    init(context: LibraryLaunchContext = .current) {
        self.context = context
        preferences = LibraryPreferences(defaults:RecordingPreferences.defaults)
        let activity = NativeActivity(context.activity); self.activity = activity
        for root in [context.root] + context.previousRoots { scanners[root] = LibraryScanner(root:root,activity:activity) }
    }
    func start() {
        guard context.scansLibrary else { loaded = true; return }
        guard !started else { return }; started = true
        guard context.locationProblem == nil else { loaded = true; offline = true; revision &+= 1; return }
        if !context.screenshot { observeNativeRecorder() }
        for root in [context.root] + context.previousRoots {
            let watcher = LibraryWatcher(root:root); watchers.append(watcher)
            do { try watcher.start { [weak self] folder in Task { @MainActor in self?.refresh(affected:folder) } } }
            catch { /* A read-only snapshot remains useful. */ }
        }
        refresh()
    }
    func stop() { started = false; epoch &+= 1; watchers.forEach { $0.stop() }; watchers = []; pending.removeAll(); scanning = false }
    func reloadLocation() {
        importedSelectionRequest.reset()
        let selection = selected
        let folder = selectionFolderWhenAvailable ?? selection.map { LibraryLocation.canonical($0.folder) }
        selectionFolderWhenAvailable = folder
        selectionWhenAvailable = folder?.lastPathComponent
        stop(); LibraryLocationModel.shared.reload(); context = LibraryLocationModel.shared.context()
        scanners = [:]; rootSnapshots = [:]; loaded = false
        for root in [context.root] + context.previousRoots { scanners[root] = LibraryScanner(root:root,activity:activity) }
        selectedKey = selection?.libraryKey ?? selectedKey; start()
    }
    private var importedSelectionRequest = ImportedSelectionRequest()
    var importedSelection: String? { importedSelectionRequest.key }
    func consumeImportedSelection(_ key: String) { importedSelectionRequest.consume(key) }
    @discardableResult func selectImported(_ meeting: LibraryMeeting) -> LibraryMeeting {
        let folder = LibraryLocation.canonical(meeting.folder)
        // A restored/readable retained folder may not be in the last watcher
        // snapshot. Apply the same collision rule as a full scan to fresh input.
        let others = meetings.filter { LibraryLocation.canonical($0.folder) != folder }
        let retained = Set(LibraryLocationModel.shared.location.pendingMoves.map { LibraryLocation.canonical(URL(fileURLWithPath:$0.id)) })
        let displayed = LibraryScan.merging([.init(meetings:others,issues:[]),.init(meetings:[meeting],issues:[])],retaining:retained)
            .meetings.first { LibraryLocation.canonical($0.folder) == folder } ?? meeting
        selectionFolderWhenAvailable = folder; selectionWhenAvailable = nil
        preferences.filter = .all
        importedSelectionRequest.request(displayed.libraryKey)
        selectedKey = displayed.libraryKey
        refresh(affected:meeting.folder)
        return displayed
    }
    /// Reuse the loaded scanner/cache when deriving an automatic name after a
    /// metadata edit. A rename must not re-read every received audio file.
    func scannerForRename(_ meeting: LibraryMeeting) -> LibraryScanner? {
        let root = LibraryLocation.canonical(meeting.folder.deletingLastPathComponent())
        return scanners.first { LibraryLocation.canonical($0.key) == root }?.value
    }
    func refresh(affected: URL? = nil) {
        pending.insert(affected ?? context.root)
        guard !scanning else { return }; scanning = true
        let generation = epoch
        Task {
            while started, generation == epoch, !pending.isEmpty {
                let target: URL
                if pending.contains(context.root) { target = context.root; pending.removeAll() }
                else { target = pending.sorted { $0.path < $1.path }.first!; pending.remove(target) }
                let primaryRoot = context.root
                let roots = [primaryRoot] + context.previousRoots
                let scannersSnapshot = scanners
                let previousSnapshots = rootSnapshots
                let pendingMovePaths = LibraryLocationModel.shared.location.pendingMoves.map(\.id)
                let selectionFolder = selectionFolderWhenAvailable
                let scanNow = context.now ?? Date()
                let outcome = await Task.detached(priority: .userInitiated) { () -> (snapshots: [URL: LibraryScan], primaryFailed: Bool, merged: LibraryScan, matchedSelectionKey: String?) in
                    var updatedSnapshots = previousSnapshots
                    var primaryFailed = false
                    let selected = LibraryRefreshPlan.selectTargets(target: target, primaryRoot: primaryRoot, roots: roots)
                    for item in selected {
                        guard let scanner = scannersSnapshot[item.root] else { continue }
                        do {
                            updatedSnapshots[item.root] = try scanner.scan(affected: item.affected, now: scanNow)
                        } catch {
                            if item.root == primaryRoot { primaryFailed = true }
                        }
                    }
                    let retained = Set(pendingMovePaths.map { LibraryLocation.canonical(URL(fileURLWithPath: $0)) })
                    let merged = LibraryScan.merging(roots.compactMap { updatedSnapshots[$0] }, retaining: retained)
                    let matchedSelectionKey = selectionFolder.flatMap { folder in
                        merged.meetings.first(where: { LibraryLocation.canonical($0.folder) == folder })?.libraryKey
                    }
                    return (updatedSnapshots, primaryFailed, merged, matchedSelectionKey)
                }.value
                guard started, generation == epoch else { return }
                rootSnapshots = outcome.snapshots
                var result = outcome.merged
                let primaryFailed = outcome.primaryFailed
                #if DEBUG
                // Reading boards use the completed fixture; active status has its
                // own launch flag. Normalize snapshots, never vendored bytes.
                if context.screenshot, LibraryLaunchContext.argument("-ZirmetoScreenshot") == "meeting",
                   LibraryLaunchContext.argument("-ZirmetoTranscribingPreview") != "YES" {
                    for index in result.meetings.indices where result.meetings[index].title == "Client call, Rossi & Partners" {
                        result.meetings[index].state.transcript = .done
                        result.meetings[index].state.etaMinutes = nil
                    }
                }
                // Keep the summary fixture in every snapshot, so navigation refresh
                // exercises the same summary-bearing model as initial selection.
                if context.screenshot, ProcessInfo.processInfo.environment["ZIRMETO_HOSTED_SCREENSHOTS"] == "1",
                   LibraryLaunchContext.argument("-ZirmetoSummaryFixture") == "YES" {
                    let timestamp = LibraryLaunchContext.argument("-ZirmetoLongMeetingFixture") == "YES" ? "00:31:10" : "00:03:12"
                    result.meetings = result.meetings.map { meeting in
                        var meeting = meeting
                        let decision = LibraryLaunchContext.argument("-ZirmetoLongMeetingFixture") == "YES" ? "\n\n\(timestamp)" : "\n- Review the decision at \(timestamp)."
                        meeting.summaryMarkdown = "# Meeting summary\n\nReview the budget and agree on the next steps.\n\n- [ ] Share the updated figures." + decision
                        meeting.publicSummaryMarkdown = meeting.summaryMarkdown
                        return meeting
                    }
                }
                #endif
                snapshot = result; offline = primaryFailed
                if let matched = outcome.matchedSelectionKey, selectionFolderWhenAvailable == selectionFolder {
                    selectedKey = matched; selectionFolderWhenAvailable = nil; selectionWhenAvailable = nil
                } else if let key = selectionWhenAvailable, result.meetings.contains(where:{ $0.libraryKey == key }) {
                    selectedKey = key; selectionWhenAvailable = nil; selectionFolderWhenAvailable = nil
                }
                TranscriptionQueue.shared.consider(result.meetings,automatic:context.automaticallyConsidersTranscriptions && !context.screenshot && !MeetingRenameFixture.enabled && (!RecordingFixture.enabled || RecordingFixture.transcribes))
                let validKeys = Set(meetings.map(\.libraryKey))
                let surviving = selectedKeys.intersection(validKeys)
                if surviving.isEmpty {
                    let initial = context.screenshot ? (visibleMeetings.first(where:{ $0.title == "Budget review" })?.libraryKey ?? visibleMeetings.first?.libraryKey) : (visibleMeetings.first(where: { $0.state.lifecycle == .saved }) ?? visibleMeetings.first)?.libraryKey
                    selectedKeys = initial.map { [$0] } ?? []
                } else if surviving != selectedKeys {
                    selectedKeys = surviving
                }
                loaded = true; revision &+= 1
                LibraryMoveCoordinator.shared.maybeRetryDeferred()
            }
            if generation == epoch { scanning = false }
        }
    }
    private func observeNativeRecorder() {
        guard started else { return }
        let recorder = RecordingController.shared
        var phases: [UUID: CaptureActivity] = [:]
        let generation = epoch
        withObservationTracking {
            phases = CaptureCollection.shared.activity
            if recorder.isRecording || recorder.isSaving, let folder = recorder.directory,
               let id = UUID(uuidString: String(folder.lastPathComponent.dropFirst("Recording-".count))) { phases[id] = recorder.isSaving ? .saving : .recording }
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.started, self.epoch == generation else { return }
                self.observeNativeRecorder()
            }
        }
        let changedIDs = Set(activity.snapshot().keys).union(phases.keys)
        let before = activity.replace(phases)
        let newlyRecording = Set(phases.filter { $0.value == .recording && before[$0.key] != .recording }.keys)
        var newestOwner: URL?
        if recorder.isRecording, let folder = recorder.directory, let id = UUID(uuidString:String(folder.lastPathComponent.dropFirst("Recording-".count))),newlyRecording.contains(id) { newestOwner = folder }
        if let owned = CaptureCollection.shared.captures.values.filter({ newlyRecording.contains($0.snapshot.manifest.id) }).min(by:{ $0.originUptime < $1.originUptime }) { newestOwner = owned.snapshot.directory }
        if let folder = newestOwner, selected?.state.lifecycle != .saved {
            selectedKey = folder.lastPathComponent; selectionFolderWhenAvailable = LibraryLocation.canonical(folder)
        }
        for id in changedIDs {
            for root in [context.root] + context.previousRoots { refresh(affected:root.appendingPathComponent("Recording-" + id.uuidString.lowercased())) }
        }
    }
    func removed(_ meeting: LibraryMeeting) {
        let ordered = groups.flatMap(\.meetings)
        let index = ordered.firstIndex { $0.libraryKey == meeting.libraryKey }
        let next = index.flatMap { ordered.dropFirst($0 + 1).first ?? ordered.prefix($0).last }
        stop() // An in-flight old snapshot must not resurrect the removed row.
        for (root, scan) in rootSnapshots {
            rootSnapshots[root] = .init(meetings:scan.meetings.filter { $0.folder != meeting.folder },issues:scan.issues)
        }
        if let snapshot { self.snapshot = .init(meetings:snapshot.meetings.filter { $0.folder != meeting.folder },issues:snapshot.issues) }
        selectedKey = next?.libraryKey; selectionWhenAvailable = nil; selectionFolderWhenAvailable = nil
        revision &+= 1; start()
    }
    func excerpt(_ meeting: LibraryMeeting) -> [LibraryTranscriptTurn] { Array(meeting.transcriptTurns.prefix(3)) }
}
