// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin
import CryptoKit
import ZirmetoKit

/// Read-only R1–R10 derivation. Root/activity are injected. UI clients use
/// scanInBackground; watcher folder URLs select an incremental scan.
public struct LibraryScanner: Sendable {
    public let root: URL
    public let activity: any CaptureActivityProviding
    let cache = LibraryFileCache()
    private let snapshot = Snapshot()
    private final class Snapshot: @unchecked Sendable {
        let lock = NSLock()
        var root: URL?
        var meetings: [URL: LibraryMeeting] = [:]
        var files: [URL: Set<URL>] = [:]
        var issues: [URL: [LibraryReadIssue]] = [:]
    }
    public init(root: URL = LibraryLocation.standardRoot,
                activity: any CaptureActivityProviding = CaptureActivitySnapshot()) {
        self.root = URL(fileURLWithPath: root.standardizedFileURL.path, isDirectory: false); self.activity = activity
    }
    public func scan(now: Date = Date()) throws -> LibraryScan { try scan(affected: nil, now: now) }
    public func scan(affected: URL?, now: Date = Date()) throws -> LibraryScan {
        snapshot.lock.lock(); defer { snapshot.lock.unlock() }
        let original = try pathInfo(root)
        if original == nil {
            snapshot.root = root; snapshot.meetings = [:]; snapshot.files = [:]; snapshot.issues = [:]
            cache.prune(keeping: [])
            return .init(meetings: [], issues: [])
        }
        let resolved = try physicalURL(root)
        guard let info = try pathInfo(resolved), info.st_mode & S_IFMT == S_IFDIR else { throw MetadataError.invalid }
        let activities = activity.snapshot()
        let incremental = affected.flatMap { url -> URL? in
            guard snapshot.root == resolved, (try? physicalURL(url.deletingLastPathComponent()).path) == resolved.path,
                  Self.identity(url.lastPathComponent) != nil else { return nil }
            return URL(fileURLWithPath: resolved.path + "/" + url.lastPathComponent, isDirectory: false)
        }
        let children: [URL]
        if let incremental {
            children = [incremental]
            snapshot.meetings.removeValue(forKey: incremental); snapshot.files.removeValue(forKey: incremental); snapshot.issues.removeValue(forKey: incremental)
        } else {
            children = try FileManager.default.contentsOfDirectory(at: resolved, includingPropertiesForKeys: nil).map { URL(fileURLWithPath: resolved.path + "/" + $0.lastPathComponent, isDirectory: false) }
            snapshot.meetings = [:]; snapshot.files = [:]; snapshot.issues = [:]
        }
        for folder in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let (id, received) = Self.identity(folder.lastPathComponent) else { continue }
            if !received, case .preparing? = activities[id] { continue }
            guard let info = try? pathInfo(folder) else { continue }
            if info.st_mode & S_IFMT == S_IFLNK { snapshot.issues[folder] = [.unsafePath]; continue }
            guard info.st_mode & S_IFMT == S_IFDIR else { continue }
            var seen = Set<URL>()
            if let meeting = read(folder: folder, id: id, received: received, activity: activities[id], now: now, seen: &seen) {
                snapshot.meetings[folder] = meeting
            }
            snapshot.files[folder] = seen
        }
        snapshot.root = resolved
        cache.prune(keeping: Set(snapshot.files.values.flatMap { $0 }))
        return .init(meetings: snapshot.meetings.values.sorted(by: Self.ordered), issues: snapshot.issues.values.flatMap { $0 })
    }
    /// A Library meeting folder name (Recording-<uuid> or Received-<uuid>).
    public static func isMeetingFolder(_ folder: URL) -> Bool { identity(folder.lastPathComponent) != nil }
    /// One meeting folder, read as `scan` reads it (meeting.json first, then its words), with
    /// the meeting.json revision that read saw. nil when it is not a readable meeting folder.
    public func meeting(at folder: URL, now: Date = Date()) -> LibraryMeeting? {
        guard let (id, received) = Self.identity(folder.lastPathComponent),
              let info = try? pathInfo(folder), info.st_mode & S_IFMT == S_IFDIR else { return nil }
        var seen = Set<URL>()
        return read(folder: folder, id: id, received: received, activity: activity.snapshot()[id], now: now, seen: &seen)
    }
    /// Imported meeting folders by the SHA-256 in their meeting.json. Accepts and skips the same
    /// folders as `scan`, but reads no audio or words.
    func importedFolders() throws -> [String: [URL]] {
        guard try pathInfo(root) != nil else { return [:] }
        let resolved = try physicalURL(root)
        guard let info = try pathInfo(resolved), info.st_mode & S_IFMT == S_IFDIR else { throw MetadataError.invalid }
        var folders: [String: [URL]] = [:]
        var seen = Set<URL>()
        for child in try FileManager.default.contentsOfDirectory(at: resolved, includingPropertiesForKeys: nil) {
            let folder = URL(fileURLWithPath: resolved.path + "/" + child.lastPathComponent, isDirectory: false)
            guard let (id, received) = Self.identity(folder.lastPathComponent), received,
                  let info = try? pathInfo(folder), info.st_mode & S_IFMT == S_IFDIR,
                  let metadata = try? committedMetadata(in: folder, id: id, received: received, seen: &seen),
                  let digest = metadata.received?.sha256 else { continue }
            folders[digest, default: []].append(folder)
        }
        return folders
    }
    /// Reads these folders in full and returns the one `scan` lists first that still holds `digest`.
    func firstImport(in folders: [URL], digest: String) -> LibraryMeeting? {
        folders.compactMap { meeting(at: $0) }.filter { $0.received?.sha256 == digest }.min(by: Self.ordered)
    }
    public func scanInBackground(affected: URL? = nil, now: Date = Date()) async throws -> LibraryScan {
        try await Task.detached(priority: .userInitiated) { try scan(affected: affected, now: now) }.value
    }
    static func identity(_ name: String) -> (UUID, Bool)? {
        let received = name.hasPrefix("Received-")
        guard received || name.hasPrefix("Recording-") else { return nil }
        let text = String(name.dropFirst(received ? 9 : 10))
        guard let id = UUID(uuidString: text), id.uuidString.lowercased() == text else { return nil }
        return (id, received)
    }
    static func ordered(_ a: LibraryMeeting, _ b: LibraryMeeting) -> Bool {
        if let x = a.timeSortKey, let y = b.timeSortKey { return x == y ? identityOrdered(a,b) : x > y }
        if a.timeSortKey != nil || b.timeSortKey != nil { return a.timeSortKey != nil }
        let x = (a.title ?? "").folding(options: .caseInsensitive, locale: Locale(identifier: "en_GB"))
        let y = (b.title ?? "").folding(options: .caseInsensitive, locale: Locale(identifier: "en_GB"))
        if x != y { return x < y }
        if a.title != b.title { return (a.title ?? "") < (b.title ?? "") }
        return identityOrdered(a, b)
    }
    private static func identityOrdered(_ a: LibraryMeeting, _ b: LibraryMeeting) -> Bool {
        a.id == b.id ? a.libraryKey < b.libraryKey : a.id.uuidString < b.id.uuidString
    }
    /// The folder's valid meeting.json; nil when it has none.
    private func committedMetadata(in folder: URL, id: UUID, received: Bool, seen: inout Set<URL>) throws -> AppMetadata? {
        let url = try safeFile("meeting.json", in: folder); seen.insert(url)
        guard try pathInfo(url) != nil else { return nil }
        let metadata = try cache.read(url) { try AppMetadata.parse(regularData($0, limit: MeetingMetadataLimit.bytes)) }
        try metadata.validate(id: id, received: received)
        return metadata
    }
    private func read(folder: URL, id: UUID, received: Bool, activity: CaptureActivity?, now: Date,
                      seen: inout Set<URL>) -> LibraryMeeting? {
        var meeting = LibraryMeeting(id: id, folder: folder, state: .init(origin: received ? .received : .own),
                                     title: nil, start: nil, durationMs: nil, speakers: [], quote: nil, notes: [], audioFiles: [], issues: [])
        var metadata: AppMetadata?
        do {
            metadata = try committedMetadata(in: folder, id: id, received: received, seen: &seen)
        } catch MetadataError.unsupportedVersion {
            meeting.metadataReadOnly = true; meeting.issues.append(.unsupportedVersion)
        } catch { metadata = nil; meeting.issues.append(.invalidMetadata) }
        guard !received || metadata != nil else { return nil } // R1.4: import not committed.
        meeting.metadataRevision = metadata?.revision
        meeting.titleSource = metadata?.titleSource ?? "meeting-window"
        meeting.notes = metadata?.notes ?? []
        if let rawMoments = metadata?.moments {
            var decoded: [(Int, MeetingMoment)] = []
            decoded.reserveCapacity(rawMoments.count)
            for (offset, item) in rawMoments.enumerated() {
                let id = (item.id?.isEmpty == false) ? item.id! : "missing-\(offset)-\(item.atMs)"
                decoded.append((offset, MeetingMoment(id: id, atMs: item.atMs, label: MeetingMoments.normalizedLabel(item.label))))
            }
            decoded.sort { lhs, rhs in
                lhs.1.atMs == rhs.1.atMs ? lhs.0 < rhs.0 : lhs.1.atMs < rhs.1.atMs
            }
            meeting.moments = decoded.map(\.1)
        }
        if let value = metadata?.received {
            meeting.received = .init(originalName:value.originalName,originalFolderName:value.originalFolderName,sha256:value.sha256,importedAtMs:value.importedAtMs)
        }
        meeting.state.transcript = metadata?.transcript.status ?? .none
        meeting.transcriptModel = metadata?.transcript.model
        meeting.transcriptReferenced = metadata?.transcript.reference != nil
        meeting.transcriptPaused = metadata?.transcript.paused == true && meeting.state.transcript == .none
        meeting.state.etaMinutes = metadata?.etaMinutes
        meeting.state.error = metadata?.error
        var titleCandidates: [String?] = [metadata?.title]
        var file: ZirmetoFile?
        var original: URL?
        if received, let receivedMetadata = metadata?.received {
            do {
                let url = try safeFile(receivedMetadata.originalName, in: folder); original = url; seen.insert(url)
                file = try cache.read(url) { try ZirmetoReader.read(regularData($0)) }
                if let file {
                    meeting.hasZirmetoFile = file.state != .plainAudio
                    // R6 permits these display fallbacks even when a payload is
                    // damaged; they do not authenticate its words or notes.
                    titleCandidates += [file.manifest?.meeting.title, file.tags?["TITLE"]]
                    let resolvedTime = file.meetingTime(excludeLegacyImportTime: metadata?.namePrefixSource == "import-time")
                    meeting.start = resolvedTime?.instant
                    meeting.recordedTime = resolvedTime
                    meeting.sortingFallback = file.manifest.flatMap { MeetingTime.parseInstant($0.meeting.createdAtUtc) }
                    if case .success(let digest)? = file.audioDigest {
                        meeting.durationMs = Int64(digest.durationMs); meeting.audioFiles = [url]
                    } else { meeting.issues.append(.invalidAudio) }
                    if file.state == .unknownZirmetoFormat { meeting.issues.append(.unsupportedVersion) }
                    if file.state == .ok {
                        meeting.publicSummaryMarkdown = file.manifest?.summaryMarkdown
                        meeting.summaryMarkdown = file.manifest?.summaryMarkdown
                        if metadata?.moments == nil,
                           let embeddedMoments = MeetingMoments.read(from: file.manifest?.raw["x"]?["codemyriad.io"]) {
                            meeting.moments = MeetingMoments.decodedMoments(from: embeddedMoments)
                        }
                    }
                }
            } catch { meeting.issues.append(.invalidAudio) }
            titleCandidates.append((receivedMetadata.originalName as NSString).deletingPathExtension)
            meeting.exportTitle = [metadata?.title,file?.state == .ok ? file?.manifest?.meeting.title : nil,
                file?.state == .plainAudio ? file?.tags?["TITLE"] : nil,
                (receivedMetadata.originalName as NSString).deletingPathExtension]
                .compactMap { $0?.trimmingCharacters(in:.whitespacesAndNewlines) }.first { !$0.isEmpty }
            if meeting.sortingFallback == nil { meeting.sortingFallback = Date(timeIntervalSince1970: Double(receivedMetadata.importedAtMs) / 1000) }
        } else {
            let capture = capture(folder: folder, id: id, seen: &seen)
            meeting.issues += capture.issues; meeting.captureSource = capture.source; meeting.captureEvents = capture.events; meeting.captureFinalized = capture.finalized
            titleCandidates.append(capture.title)
            if metadata?.titleSource == "meeting-window", metadata?.title != nil,
               capture.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
                meeting.titleGeneration = metadata?.titleGeneration.flatMap(GeneratedTitle.Stage.init(rawValue:))
            }
            meeting.start = capture.start; meeting.audioFiles = capture.files; meeting.audioTracks = capture.tracks; meeting.durationMs = capture.endMs
            meeting.recordingUtcOffsetMinutes = capture.utcOffsetMinutes
            switch activity {
            case .preparing?: return nil
            case .recording?: meeting.state.lifecycle = .recording
            case .saving?: meeting.state.lifecycle = .saving
            case nil: meeting.state.lifecycle = .saved
            }
            if capture.interrupted || (capture.unfinalized && activity == nil) { meeting.state.interruptedAtMs = capture.endMs }
            if let start = meeting.start, meeting.state.lifecycle == .recording {
                meeting.state.liveMs = max(0, Int64((now.timeIntervalSince(start) * 1000).rounded(.down)))
            }
        }
        // D112 (L-87): a date the person set (`startedAt` with `startedAtSource == "user"`)
        // wins over everything (session.json createdAt, embedded DATE, recordedAtLocal, etc.).
        if metadata?.startedAtSource == "user",
           let userStartedAt = metadata?.startedAt,
           let parsed = MeetingTime.userStartedAt(userStartedAt) {
            meeting.userStartedAt = userStartedAt
            meeting.start = parsed.instant
            meeting.recordedTime = parsed
            meeting.recordingUtcOffsetMinutes = MeetingTime.utcOffsetMinutes(of: userStartedAt)
        }
        meeting.state.audioAvailable = !meeting.audioFiles.isEmpty
        let titled = titleCandidates.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
        meeting.title = titled ?? LibraryLocalization.shared.text("library.untitled"); meeting.titleIsUntitled = titled == nil

        var words: [LibraryTranscriptItem] = []
        var readable = false
        var bodyPresent = false
        do {
            if let reference = metadata?.transcript.reference {
                bodyPresent = true
                if received {
                    guard let file, ![.staleAudio, .unknownZirmetoFormat].contains(file.state),
                          case .success? = file.audioDigest else { throw MetadataError.invalid }
                }
                if reference.kind == "sidecar" {
                    let url = try safeFile(reference.file, in: folder)
                    seen.insert(url)
                    let (body, digest) = try cache.read(url) { fd in
                        let data = try regularData(fd, limit: 64 * 1024 * 1024)
                        return (try LibraryWords.parse(data), Data(SHA256.hash(data: data)))
                    }
                    meeting.sidecarDigest = digest
                    try body.validate(); words = body.items; meeting.transcriptLanguage = body.language; readable = true
                } else {
                    guard received, reference.file == metadata?.received?.originalName, original != nil, let file,
                          file.state == .ok,
                          case .success? = file.audioDigest else { throw MetadataError.invalid }
                    let selected: (entry: TranscriptEntry, load: TranscriptLoad)?
                    if let requested = reference.transcriptId { selected = file.transcripts.first { $0.entry.id == requested } }
                    else { selected = file.defaultTranscript }
                    guard let body = selected?.load.transcript else { throw MetadataError.invalid }
                    words = body.items.map { .init(speaker: $0.speaker, startMs: Int64($0.startMs), endMs: Int64($0.endMs), text: $0.text, lowConfidenceSpeaker:$0.lowConfidenceSpeaker ? true : nil) }
                    meeting.transcriptLanguage = body.language
                    meeting.wordEndsBoundedByAudio = file.manifest?.wordEndsBoundedByAudio == true
                    readable = true
                }
            } else if metadata == nil {
                let url = try safeFile("transcript.json", in: folder)
                if try pathInfo(url) != nil {
                    bodyPresent = true
                    seen.insert(url)
                    let body = try cache.read(url) { try LibraryWords.parse(regularData($0, limit: 64 * 1024 * 1024)) }
                    try body.validate(); words = body.items; readable = true
                }
            }
        } catch { words = []; meeting.issues.append(.invalidTranscript) }
        if metadata == nil { meeting.state.transcript = readable ? .done : (bodyPresent ? .damaged : .none) }
        switch meeting.state.transcript {
        case .queued, .running: break // R3: missing body means no words yet, not damage.
        case .failed:
            if meeting.state.error == nil { meeting.state.error = .init(id: "transcribe-failed", action: "Try again") }
        case .done: if !readable { damage(&meeting) }
        case .damaged: damage(&meeting)
        case .none: break // Never promote an explicit none just because a body exists.
        }
        meeting.transcribedOnAnotherDevice = received && readable && meeting.state.transcript == .done && metadata?.transcript.reference?.kind == "embedded"
        if ![.queued, .running].contains(meeting.state.transcript) { meeting.state.etaMinutes = nil }
        if meeting.state.transcript == .damaged { words = [] }
        // D84: readable grouping precedes display sorting in the viewer. Preserve canonical
        // producer order here; playback/listening indices sort their own timed projections.
        let sorted = words
        // D24: merges are applied once, here; the stored words keep their own speaker ids.
        let localMerges = metadata?.speakerMerges?.map { SpeakerMerges.Entry(from: $0.from, into: $0.into) }
        let speakerOverrides = (metadata?.speakers ?? []).map {
            SpeakerMerges.SpeakerOverride(
                id: $0.id,
                name: $0.name,
                provenance: $0.provenance,
                colourIndex: $0.colourIndex,
                label: $0.label,
                nameCleared: $0.nameCleared == true,
                background: $0.background == true
            )
        }
        let projection = SpeakerMerges.project(
            words: sorted,
            localMerges: localMerges,
            isReceived: received,
            embeddedFile: file,
            overrides: speakerOverrides
        )
        meeting.speakerMergeCount = projection.mergeCount
        meeting.mergedInto = projection.mergedInto
        meeting.writtenTranscriptItems = sorted
        meeting.transcriptItems = projection.resolvedWords
        meeting.retainedAudioDoneMs = projection.resolvedWords.reduce(Int64(0)) { max($0, $1.endMs) }
        if meeting.state.transcript != .done,
           let cacheURL = try? safeFile(".recognition-cache.json", in: folder) {
            seen.insert(cacheURL)
            if (try? pathInfo(cacheURL)) != nil {
                meeting.hasRecognitionCache = (try? cache.read(cacheURL) { fd in
                    Self.isValidRecognitionCacheData(try regularData(fd, limit: 16 * 1024 * 1024))
                }) ?? false
            }
        }
        meeting.speakers = projection.speakers
        if [.done, .queued, .running].contains(meeting.state.transcript) || meeting.transcriptPaused, !words.isEmpty {
            meeting.quote = normalizedOverride(metadata?.quoteOverride) ?? defaultQuote(projection.chronologicalWords)
        }
        // D123: resolve private summary from meeting.json (or embedded x["codemyriad.io"] for
        // received files before local write, unless explicitly removed locally) and show it ONLY
        // when its transcriptDigest matches the current resolved transcript (including speaker
        // labels & excluding background speech). Otherwise fall back to public summary.md.
        let summaryRemovedLocally = metadata?.received?.summaryRemoved == true
        let candidateSummary: MeetingSummaryRecord? = metadata?.summary
            ?? (received && !summaryRemovedLocally && file?.state == .ok
                ? MeetingSummaryStore.read(from: file?.manifest?.raw["x"]?["codemyriad.io"])
                : nil)
        if let candidate = candidateSummary, candidate.isValid,
           let currentDigest = MeetingSummaryStore.transcriptDigest(for: meeting) {
            meeting.resolvedTranscriptDigest = currentDigest
            if candidate.transcriptDigest == currentDigest {
                meeting.summaryRecord = candidate
                meeting.summaryMarkdown = candidate.markdown
            } else {
                meeting.summaryRecord = nil
                meeting.summaryMarkdown = meeting.publicSummaryMarkdown
            }
        } else {
            meeting.summaryRecord = nil
            meeting.summaryMarkdown = meeting.publicSummaryMarkdown
        }
        return meeting
    }
    private func damage(_ meeting: inout LibraryMeeting) {
        meeting.state.transcript = .damaged; meeting.state.etaMinutes = nil
        if meeting.state.error?.action == nil { meeting.state.error = .init(id: "transcript-damaged") }
        if !meeting.issues.contains(.invalidTranscript) { meeting.issues.append(.invalidTranscript) }
    }
    private struct Capture {
        var source: String?; var title: String?; var start: Date?; var endMs: Int64?; var files: [URL] = []
        var utcOffsetMinutes: Int?
        var tracks: [LibraryAudioTrack] = []
        var events: [CaptureEvent] = []
        var unfinalized = false; var finalized = false; var interrupted = false; var issues: [LibraryReadIssue] = []
    }
    private struct Manifest: Decodable {
        let version: Int; let id: UUID; let title: String?; let createdAt: String?; let state: String; let problemKind: String?
        var tracks: [Track]
        var source: String?
        var events: [CaptureEvent] = []
        /// D69.2: the only problem is D69 writer loss; shown as a normal recording.
        var writerOnly = false
        var utcOffsetMinutes: Int? = nil
        enum CodingKeys: CodingKey { case version, id, title, createdAt, state, problemKind, tracks }
        struct Track: Decodable {
            let sourceID: String?; let sourceKind: String?; let sourceTrackID: String?
            let file: String?; let sampleRate: Int?; let channels: Int?; var startOffsetMs: DisplayOffset?; let gapFrames: Double?
            var gaps: [TrackPresence.Gap]? = nil
            let participantName: String?
            let labelSource: String?
            enum CodingKeys: CodingKey { case file, sampleRate, channels, startOffsetMs, gapFrames, id, kind, sourceTrackId, gaps, label, labelSource }
            struct GapRow: Decodable {
                let atMs: Double; let durationMs: Double?; let frames: UInt64?; let kind: String
            }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                let id = try? c.decode(String.self,forKey:.id)
                sourceID = id.flatMap { value in
                    !value.isEmpty && value.utf8.count <= 128 && value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45,95].contains($0) } ? value : nil
                }
                sourceKind = try? c.decode(String.self,forKey:.kind)
                sourceTrackID = (try? c.decode(String.self,forKey:.sourceTrackId)).flatMap { !$0.isEmpty && $0.utf8.count <= 200 ? $0 : nil }
                file = try? c.decode(String.self, forKey: .file)
                sampleRate = try? c.decode(Int.self, forKey: .sampleRate); channels = try? c.decode(Int.self, forKey: .channels)
                startOffsetMs = nil; gapFrames = try? c.decode(Double.self, forKey: .gapFrames)
                // A malformed or null list is unknown, like a missing one.
                gaps = (try? c.decode([GapRow].self, forKey: .gaps)).flatMap { rows in
                    rows.count <= 1001 && rows.allSatisfy({ $0.atMs.isFinite && $0.atMs >= 0 && !$0.kind.isEmpty }) ? rows.map { .init(atMs:$0.atMs,durationMs:$0.durationMs,frames:$0.frames,kind:$0.kind) } : nil
                }
                let label = try? c.decode(String.self, forKey: .label)
                let decodedLabelSource = try? c.decode(String.self, forKey: .labelSource)
                labelSource = decodedLabelSource
                participantName = LibraryAudioTrack.participantName(label: label, labelSource: decodedLabelSource, kind: sourceKind)
            }
            /// D52.2 Q4: with ranges, only a range of at least 1 s that is not a selection
            /// prefix, writer loss (R70, io) or the overflow marker flags the meeting.
            /// Without ranges (missing, null or malformed), any counted gap still does.
            var flagsGap: Bool {
                guard let gaps else { return (gapFrames ?? 0) > 0 }
                return gaps.contains { gap in
                    guard !["prefix","writer","overflow"].contains(gap.kind) else { return false }
                    if let frames = gap.frames, let rate = sampleRate, rate > 0 { return frames >= UInt64(rate) }
                    return (gap.durationMs ?? 0) >= 1000
                }
            }
        }
        static func parse(_ data: Data) throws -> Self {
            let raw = try JSONParser.parse(data)
            var manifest = try JSONDecoder().decode(Self.self, from: data)
            manifest.source = raw["source"]?.string
            manifest.events = CaptureEvent.read(raw["events"])
            manifest.writerOnly = WriterLoss.isWriterOnly(raw)
            if let offset = raw["startedAtUtcOffsetMinutes"]?.int, (-720...840).contains(offset) { manifest.utcOffsetMinutes = offset }
            if let tracks = raw["tracks"]?.array {
                for index in manifest.tracks.indices { manifest.tracks[index].startOffsetMs = DisplayOffset(tracks[index]["startOffsetMs"]) }
            }
            return manifest
        }
    }
    private func capture(folder: URL, id: UUID, seen: inout Set<URL>) -> Capture {
        var result = Capture()
        do {
            let session = try safeFile("session.json", in: folder); seen.insert(session)
            let manifest = try cache.read(session) { try Manifest.parse(regularData($0, limit: SessionManifestLimit.bytes)) }
            if manifest.version > 1 { result.issues.append(.unsupportedVersion) }
            guard manifest.version == 1, manifest.id == id, manifest.tracks.count <= 64,
                  ["recording", "completed", "interrupted"].contains(manifest.state) else { throw MetadataError.invalid }
            result.source = manifest.source; result.events = manifest.events; result.title = manifest.title; result.start = manifest.createdAt.flatMap(recordingDate)
            result.utcOffsetMinutes = manifest.utcOffsetMinutes
            result.unfinalized = manifest.state == "recording"; result.finalized = manifest.state != "recording"
            // D69.2: writer-only loss is not an interruption to show; the file still says D69's.
            result.interrupted = (manifest.state == "interrupted" && !manifest.writerOnly) || manifest.problemKind == "gap" || manifest.tracks.contains(where:\.flagsGap)
            var ends: [Int64] = []
            for track in manifest.tracks {
                do {
                    guard let name = track.file, name.hasPrefix("track-"), name.hasSuffix(".wav") else { throw MetadataError.invalid }
                    let url = try safeFile(name, in: folder)
                    let wave = try Self.wave(url)
                    guard wave.rate == track.sampleRate, wave.channels == track.channels else { throw MetadataError.invalid }
                    result.files.append(url)
                    result.tracks.append(.init(url: url, startOffsetMs: track.startOffsetMs?.milliseconds, frameCount: wave.frames, sourceID:track.sourceID, sourceKind:track.sourceKind, sourceTrackID:track.sourceTrackID, sampleRate:wave.rate, gaps:track.gaps, participantName:track.participantName, labelSource:track.labelSource))
                    if wave.frames > 0, track.startOffsetMs == nil { result.issues.append(.unknownStartOffset) }
                    ends.append((track.startOffsetMs ?? .zero).end(frames: wave.frames, rate: wave.rate))
                } catch { result.issues.append(.invalidAudio) } // R4: a completed session is trusted.
            }
            result.endMs = ends.max() // R5: no counted track is unknown, never zero.
        } catch {
            result.issues.append(.invalidCapture); result.interrupted = true
            let candidates = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            var lengths: [Int64] = []
            for url in candidates.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where url.lastPathComponent.hasPrefix("track-") && url.pathExtension == "wav" {
                if let safe = try? safeFile(url.lastPathComponent, in: folder), let wave = try? Self.wave(safe) {
                    result.files.append(safe); result.tracks.append(.init(url: safe, startOffsetMs: nil, frameCount: wave.frames, sampleRate: wave.rate)); lengths.append(Int64(wave.frames * 1000 / UInt64(wave.rate)))
                }
            }
            result.endMs = lengths.max()
            if !lengths.isEmpty { result.issues.append(.unknownStartOffset) }
        }
        return result
    }
    private static func wave(_ url: URL) throws -> (rate: Int, channels: Int, frames: UInt64) {
        let (fd, key) = try openRegular(url); defer { Darwin.close(fd) }
        let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: 44) ?? Data()
        guard data.count == 44, key.size >= 44, UInt64(key.size) <= UInt64(UInt32.max) + 8,
              data[0..<4] == Data("RIFF".utf8), data[8..<16] == Data("WAVEfmt ".utf8), data[36..<40] == Data("data".utf8) else { throw MetadataError.invalid }
        func n16(_ at: Int) -> Int { data.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset: at, as: UInt16.self).littleEndian) } }
        func n32(_ at: Int) -> Int { data.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset: at, as: UInt32.self).littleEndian) } }
        let rate = n32(24), channels = n16(22)
        guard n32(16) == 16, n16(20) == 1, n16(34) == 16, (8000...192000).contains(rate), (1...2).contains(channels),
              n16(32) == channels * 2, n32(28) == rate * channels * 2 else { throw MetadataError.invalid }
        return (rate, channels, UInt64(key.size - 44) / UInt64(channels * 2))
    }
}
extension LibraryScanner {
    /// D67.2: how many words a meeting folder's own transcript.json holds, through the validated
    /// reader, whether or not meeting.json references it. A failed write-down leaves its partial
    /// words there unreferenced for Try again, so the reader-visible words are not this count. A
    /// missing, unsafe, oversized or invalid body holds none.
    public static func sidecarWordCount(folder: URL) -> Int {
        guard let url = try? safeFile("transcript.json", in: folder),
              let (fd, _) = try? openRegular(url) else { return 0 }
        defer { Darwin.close(fd) }
        guard let data = try? regularData(fd, limit: 64 * 1024 * 1024),
              let body = try? LibraryWords.parse(data), (try? body.validate()) != nil else { return 0 }
        return body.items.count
    }

    /// D121 (D-1408): true when `.recognition-cache.json` is a regular file (<= 16 MiB)
    /// containing a valid `cassini.recognition-cache.v2` envelope with at least one cached segment.
    public static func hasValidRecognitionCache(in folder: URL) -> Bool {
        guard let url = try? safeFile(".recognition-cache.json", in: folder),
              let (fd, _) = try? openRegular(url) else { return false }
        defer { Darwin.close(fd) }
        guard let data = try? regularData(fd, limit: 16 * 1024 * 1024) else { return false }
        return isValidRecognitionCacheData(data)
    }

    private static func isValidRecognitionCacheData(_ data: Data) -> Bool {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              (root["format"] as? String) == RecognitionCacheFormat.version2,
              let model = root["model"] as? String, !model.isEmpty,
              let segments = root["segments"] as? [String: Any],
              !segments.isEmpty else { return false }
        return segments.contains { key, value in
            key.utf8.count == 64 &&
            key.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }) &&
            (value as? [String: Any]) != nil
        }
    }
}
struct LibraryWords: Decodable {
    let items: [LibraryTranscriptItem]
    let language: String?
    enum CodingKeys: CodingKey { case items, language }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy:CodingKeys.self)
        items = try values.decode([LibraryTranscriptItem].self,forKey:.items)
        language = try? values.decode(String.self,forKey:.language)
    }
    /// Reads the words from the strict parser's value. Anything but the plain form (say, a time
    /// written as 1e3) goes to JSONDecoder, so what it accepts and rejects stays the same.
    /// Tests pass `unusual` to count those documents.
    static func parse(_ data: Data, unusual: (Data) throws -> Self = { try JSONDecoder().decode(LibraryWords.self, from: $0) }) throws -> Self {
        let value = try JSONParser.parse(data)
        if let words = Self(plain: value) { return words }
        return try unusual(data)
    }
    init?(plain value: JSON) {
        guard let values = value["items"]?.array else { return nil }
        var items: [LibraryTranscriptItem] = []
        items.reserveCapacity(values.count)
        for value in values {
            guard let item = LibraryTranscriptItem(plain: value) else { return nil }
            items.append(item)
        }
        self.items = items
        language = value["language"]?.string
    }
    func validate() throws {
        guard items.allSatisfy({ !$0.speaker.isEmpty && $0.startMs >= 0 && $0.endMs >= $0.startMs && $0.endMs <= AppMetadata.safe }) else { throw MetadataError.invalid }
    }
}
public struct LibraryTranscriptItem: Codable, Equatable, Sendable {
    public let speaker: String; public let startMs: Int64; public let endMs: Int64; public let text: String
    public let lowConfidenceSpeaker: Bool?
    public init(speaker: String, startMs: Int64, endMs: Int64, text: String, lowConfidenceSpeaker: Bool? = nil) {
        self.speaker = speaker; self.startMs = startMs; self.endMs = endMs; self.text = text; self.lowConfidenceSpeaker = lowConfidenceSpeaker
    }
    /// Nil unless every field has its plain form: strings, unsigned whole numbers, and a Bool, null or no flag.
    init?(plain value: JSON) {
        func milliseconds(_ key: String) -> Int64? {
            guard case .number(let digits)? = value[key], digits.utf8.first != UInt8(ascii: "-") else { return nil }
            return Int64(digits) // Nil for a fraction, an exponent or a number out of range.
        }
        guard let speaker = value["speaker"]?.string, let text = value["text"]?.string,
              let startMs = milliseconds("startMs"), let endMs = milliseconds("endMs") else { return nil }
        let flag = value["lowConfidenceSpeaker"] ?? JSON.null
        guard flag.isNull || flag.bool != nil else { return nil }
        self.init(speaker: speaker, startMs: startMs, endMs: endMs, text: text, lowConfidenceSpeaker: flag.bool)
    }
}
private func collapsed(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
private func normalizedOverride(_ quote: MeetingQuote?) -> MeetingQuote? {
    guard let quote else { return nil }
    var text = collapsed(quote.text)
    if (text.hasPrefix("\"") && text.hasSuffix("\"")) || (text.hasPrefix("“") && text.hasSuffix("”")) {
        text = collapsed(String(text.dropFirst().dropLast()))
    }
    return text.isEmpty ? nil : MeetingQuote(atMs: quote.atMs, text: text)
}
private func defaultQuote(_ words: [LibraryTranscriptItem]) -> MeetingQuote? {
    struct Turn { var speaker: String; var start: Int64; var end: Int64; var text: [String]; var ordinal: Int }
    var turns: [Turn] = []
    for (index, word) in words.enumerated() {
        if turns.last?.speaker == word.speaker {
            turns[turns.count - 1].end = word.endMs
            turns[turns.count - 1].text.append(word.text)
        } else { turns.append(.init(speaker: word.speaker, start: word.startMs, end: word.endMs, text: [word.text], ordinal: index)) }
    }
    let selected = turns.filter { $0.start < 600000 }.sorted {
        if $0.end - $0.start != $1.end - $1.start { return $0.end - $0.start > $1.end - $1.start }
        return $0.start == $1.start ? $0.ordinal < $1.ordinal : $0.start < $1.start
    }.first
    guard let selected else { return nil }
    let text = collapsed(selected.text.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: " "))
    return text.isEmpty ? nil : MeetingQuote(atMs: selected.start, text: text)
}
