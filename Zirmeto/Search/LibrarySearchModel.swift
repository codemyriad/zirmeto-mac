// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Observation
import ZirmetoLibrary
import ZirmetoSearch

@MainActor @Observable final class LibrarySearchModel {
    static let shared = LibrarySearchModel()
    var visible = false
    var query = "" { didSet { if !query.isEmpty { openedWithEmptyQuery = false } } }
    var speaker: String?
    var date = SearchDate.any
    var starred = false
    var own = false
    var selectedID: String?
    private(set) var openedWithEmptyQuery = false
    private(set) var hits: [SearchHit] = []
    private(set) var meetings: [LibraryMeeting] = []
    private(set) var focusRequest = 0
    private(set) var sidebarFocusRequest = 0
    private(set) var searching = false
    @ObservationIgnored private var task: Task<Void,Never>?
    @ObservationIgnored private var indexTask: Task<SearchIndex,Error>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var fixtureSelectionDone = false
    @ObservationIgnored private let makeIndex: @Sendable (URL, Bool) throws -> SearchIndex
    @ObservationIgnored private let reportFailure: @MainActor (Error) -> Void
    @ObservationIgnored private var errorShown = false
    init(makeIndex: @escaping @Sendable (URL, Bool) throws -> SearchIndex = { cache, semanticEnabled in
            let embedder: (any TextEmbedder)? = {
                guard semanticEnabled,
                      let manifest = Bundle.main.url(forResource:"voice-model-manifest",withExtension:"json",subdirectory:"UX"),
                      let data = try? Data(contentsOf:manifest),
                      let modelDir = EmbeddingGemmaPin.installedDirectory(in:SemanticModelController.appData,manifest:data),
                      let frameworks = Bundle.main.privateFrameworksURL
                else { return nil }
                let ort = frameworks.appendingPathComponent("libonnxruntime.1.23.2.dylib")
                guard FileManager.default.fileExists(atPath: ort.path) else { return nil }
                return try? EmbeddingGemmaRuntime(ortLibraryURL: ort, modelDirectory: modelDir)
            }()
            return try SearchIndex(cache: cache, embedder: embedder, coordinator: .shared)
         },
         reportFailure: @escaping @MainActor (Error) -> Void = { NSApp.presentError($0) }) {
        self.makeIndex = makeIndex; self.reportFailure = reportFailure
    }
    var selected: SearchHit? { hits.first { $0.id == selectedID } }
    private var cacheDirectory: URL {
        LibraryStore.shared.context.screenshot ? FileManager.default.temporaryDirectory.appendingPathComponent("ZirmetoSearchFixture-\(ProcessInfo.processInfo.processIdentifier)") :
            FileManager.default.urls(for:.cachesDirectory,in:.userDomainMask)[0].appendingPathComponent("MeetingSearch-v1")
    }
    /// Downloads and removal can happen after the first search. All later queries wait for
    /// the old foreground/background work to drain before opening the same SQLite cache.
    func modelAvailabilityChanged(installed: Bool) async {
        let previousQuery = task, previousIndex = indexTask
        previousQuery?.cancel(); generation &+= 1
        hits = []; selectedID = nil
        let create = makeIndex, cache = cacheDirectory
        let replacement = Task.detached {
            let old = try? await previousIndex?.value
            await old?.stopDenseIndexing()
            await previousQuery?.value
            await old?.shutdown()
            return try create(cache, installed)
        }
        indexTask = replacement
        _ = try? await replacement.value
        refresh()
    }
    var hasActiveFilters: Bool { speaker != nil || date != .any || starred || own }
    var names: [String] { SearchIndex.names(meetings) }
    var count: String { LibraryFormat.searchCount(places:Int64(hits.count),meetings:Int64(Set(hits.map(\.meetingKey)).count)) }
    func meeting(_ hit: SearchHit) -> LibraryMeeting? { meetings.first { $0.libraryKey == hit.meetingKey } }
    func reindexAfterMove(_ meetings: [LibraryMeeting]) async {
        self.meetings = meetings; hits = []; selectedID = nil
        if let ready = indexTask, let index = try? await ready.value { try? await index.replace(meetings) }
    }
    func requestSidebarFocus() {
        guard !LibraryMoveCoordinator.shared.busy else { return }
        sidebarFocusRequest &+= 1
        focusRequest &+= 1
        MeetingNavigation.shared.openLibrary?()
    }
    func open() {
        guard !LibraryMoveCoordinator.shared.busy else { return }
        if !visible { starred = LibraryStore.shared.preferences.filter == .starred }
        openedWithEmptyQuery = query.isEmpty
        visible = true; focusRequest &+= 1
        MeetingNavigation.shared.openLibrary?(); update(LibraryStore.shared.meetings)
    }
    func close() {
        task?.cancel(); generation &+= 1; visible = false; openedWithEmptyQuery = false; query = ""; speaker = nil; date = .any; own = false; starred = false
        selectedID = nil; hits = []; searching = false
    }
    func update(_ meetings: [LibraryMeeting]) { self.meetings = meetings; refresh() }
    func refresh() {
        task?.cancel(); generation &+= 1
        guard visible else { return }
        let revision = generation, snapshot = meetings, query = query, filter = SearchFilter(speaker:speaker,date:date,own:own,starredKeys:starred ? LibraryStore.shared.preferences.starredKeys : nil)
        let context = LibraryStore.shared.context, now = context.now ?? Date(), zone = context.timeZone
        if indexTask == nil {
            let cache = cacheDirectory
            let create = makeIndex
            indexTask = Task.detached { try create(cache, true) }
        }
        let ready = indexTask!
        searching = true
        task = Task {
            do {
                try await Task.sleep(for:.milliseconds(120))
                let index = try await ready.value
                try Task.checkCancellation(); try await index.replace(snapshot)
                try Task.checkCancellation()
                let results = try await index.search(query,filter:filter,now:now,timeZone:zone)
                guard !Task.isCancelled, revision == generation else { return }
                hits = results
                if let selectedID, !results.contains(where: { $0.id == selectedID }) {
                    self.selectedID = nil
                }
                #if DEBUG
                if context.screenshot, LibraryLaunchContext.argument("-ZirmetoScreenshot") == "search", !fixtureSelectionDone {
                    selectedID = results.first(where:{ $0.positionMs == 872000 })?.id ?? results.first?.id; fixtureSelectionDone = true
                }
                #endif
                searching = false; errorShown = false
                await index.waitForDenseIndexing()
                try Task.checkCancellation()
                let denseResults = try await index.search(query,filter:filter,now:now,timeZone:zone)
                guard !Task.isCancelled, revision == generation else { return }
                hits = denseResults
                if let selectedID, !denseResults.contains(where: { $0.id == selectedID }) { self.selectedID = nil }
            } catch is CancellationError {} catch {
                guard !Task.isCancelled, revision == generation else { return }
                indexTask = nil // A failed initialization must not poison later queries.
                hits = []; selectedID = nil; searching = false
                if !errorShown { errorShown = true; reportFailure(error) }
            }
        }
    }
    #if DEBUG
    func waitForFixtureSearch() async {
        while searching, let task {
            let revision = generation
            await task.value
            // A Library refresh can supersede the query while it is running.
            if generation == revision { return }
        }
    }
    #endif
    func openSelected(play: Bool) {
        guard !searching, let hit = selected, let meeting = meeting(hit) else { return }
        let context = LibraryStore.shared.context
        close(); LibraryStore.shared.selectedKey = meeting.libraryKey
        MeetingNavigation.shared.open(meeting,frozen:context.screenshot)
        MeetingNavigation.shared.detail?.tab = .transcript
        MeetingNavigation.shared.detail?.seek(Int(hit.positionMs))
        MeetingNavigation.shared.detail?.revealPositionMs = hit.positionMs
        MeetingNavigation.shared.detail?.revealTurnID = hit.context.first { $0.index == hit.turn }?.turn.id
        if play, MeetingNavigation.shared.detail?.isPlaying != true { MeetingNavigation.shared.detail?.toggle() }
    }
}
