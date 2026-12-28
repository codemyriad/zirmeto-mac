// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ZirmetoKit

/// D24/UX16: meeting.json `speakerMerges` is an ordered history of `{from, into}` overlays.
/// Readers apply the entries in order and resolve chains (A→B then B→C shows A and B as C);
/// transcript bodies are never rewritten. An entry whose `from` or `into` is not a known speaker
/// id, or that would merge a speaker into itself or close a cycle, is ignored. A later entry for
/// the same `from` replaces the earlier one (GNOME `resolve_merges` parity).
public enum SpeakerMerges {
    public struct Entry: Equatable, Sendable {
        public let from: String
        public let into: String
        public init(from: String, into: String) { self.from = from; self.into = into }
    }

    /// Local `meeting.json` speaker override fields consumed by `project(...)`.
    public struct SpeakerOverride: Equatable, Sendable {
        public let id: String
        public let name: String?
        public let provenance: NameProvenance?
        public let colourIndex: Int?
        public let label: String?
        public let nameCleared: Bool
        public let background: Bool

        public init(
            id: String,
            name: String? = nil,
            provenance: NameProvenance? = nil,
            colourIndex: Int? = nil,
            label: String? = nil,
            nameCleared: Bool = false,
            background: Bool = false
        ) {
            self.id = id
            self.name = name
            self.provenance = provenance
            self.colourIndex = colourIndex
            self.label = label
            self.nameCleared = nameCleared
            self.background = background
        }

        public init?(dictionary: [String: Any]) {
            guard let id = dictionary["id"] as? String else { return nil }
            self.init(
                id: id,
                name: dictionary["name"] as? String,
                provenance: (dictionary["provenance"] as? String).flatMap(NameProvenance.init(rawValue:)),
                colourIndex: (dictionary["colourIndex"] as? NSNumber)?.intValue,
                label: dictionary["label"] as? String,
                nameCleared: (dictionary["nameCleared"] as? Bool) == true,
                background: (dictionary["background"] as? Bool) == true
            )
        }
    }

    /// Result of resolving effective `speakerMerges`, applying them to transcript words,
    /// and projecting the speaker roster with stable unmerged `colourIndex` values.
    public struct Projection: Sendable {
        public let mergeCount: Int
        public let mergedInto: [String: String]
        public let resolvedWords: [LibraryTranscriptItem]
        public let chronologicalWords: [LibraryTranscriptItem]
        public let speakers: [MeetingSpeaker]
    }

    /// Parse valid `{from, into}` merge entries from raw JSON dictionaries.
    public static func entries(from dictionaries: [[String: Any]]) -> [Entry] {
        dictionaries.compactMap { entry in
            guard let from = entry["from"] as? String, let into = entry["into"] as? String else { return nil }
            return Entry(from: from, into: into)
        }
    }

    /// Extract local `speakerMerges` entries from a `meeting.json` dictionary when the key is
    /// present (including an explicit empty `[]` after Undo), or `nil` when absent.
    public static func localEntries(in document: [String: Any]) -> [Entry]? {
        guard document["speakerMerges"] != nil else { return nil }
        return entries(from: document["speakerMerges"] as? [[String: Any]] ?? [])
    }

    /// Local `speakerMerges` dictionaries when present (including explicit empty `[]` after Undo),
    /// or trusted embedded `x["codemyriad.io"].meeting.speakerMerges` when absent locally.
    public static func effectiveMergeDictionaries(
        document: [String: Any],
        trustedEmbeddedFile: ZirmetoFile?
    ) -> [[String: Any]] {
        if document["speakerMerges"] != nil {
            return document["speakerMerges"] as? [[String: Any]] ?? []
        }
        guard let file = trustedEmbeddedFile,
              file.state == .ok,
              let embedded = LibraryImport.importedSpeakerMerges(file.manifest?.raw["x"]?["codemyriad.io"]) else {
            return []
        }
        return embedded
    }

    /// Local `speakerMerges` dictionaries for a metadata document on disk, loading the received
    /// container only when `speakerMerges` is absent locally.
    static func effectiveMergeDictionaries(
        in directory: URL,
        document: [String: Any],
        fileCache: LibraryFileCache = LibraryFileCache()
    ) -> [[String: Any]] {
        if document["speakerMerges"] != nil {
            return document["speakerMerges"] as? [[String: Any]] ?? []
        }
        guard let received = document["received"] as? [String: Any],
              let originalName = received["originalName"] as? String,
              let originalURL = try? safeFile(originalName, in: directory),
              let file = try? fileCache.read(originalURL, parse: { try ZirmetoReader.read(regularData($0)) }),
              file.state == .ok,
              case .success? = file.audioDigest else {
            return []
        }
        return effectiveMergeDictionaries(document: document, trustedEmbeddedFile: file)
    }

    /// Local `speakerMerges` entries when present (including explicit empty `[]` after Undo), or
    /// trusted embedded `x["codemyriad.io"].meeting.speakerMerges` when absent locally.
    public static func effectiveEntries(
        local: [Entry]?,
        trustedEmbeddedFile: ZirmetoFile?
    ) -> [Entry] {
        if let local { return local }
        guard let file = trustedEmbeddedFile,
              file.state == .ok,
              let embedded = LibraryImport.importedSpeakerMerges(file.manifest?.raw["x"]?["codemyriad.io"]) else {
            return []
        }
        return entries(from: embedded)
    }

    /// Single source of truth for resolving local-vs-trusted-embedded `speakerMerges`, applying
    /// them to canonical words, and projecting the chronologically ordered speaker roster with
    /// stable first-speech colour indices (`LibraryScanner`, `MeetingSummaryStore`, and
    /// `MeetingPresentation.external`).
    public static func project(
        words: [LibraryTranscriptItem],
        localMerges: [Entry]?,
        isReceived: Bool,
        embeddedFile: ZirmetoFile?,
        overrides: [SpeakerOverride] = []
    ) -> Projection {
        let trustedFile = isReceived && embeddedFile?.state == .ok ? embeddedFile : nil
        var embeddedNames: [String: String] = [:]
        var embeddedSpeakers: [String: MeetingSummaryStore.EmbeddedSpeakerInfo] = [:]
        if let trustedFile {
            for speaker in trustedFile.manifest?.speakers ?? [] {
                embeddedNames[speaker.id] = speaker.label
            }
            embeddedSpeakers = MeetingSummaryStore.embeddedSpeakerInfo(
                from: trustedFile.manifest?.raw["x"]?["codemyriad.io"]
            )
        }

        let merges = effectiveEntries(local: localMerges, trustedEmbeddedFile: trustedFile)
        // Known ids (GNOME parity): meeting.json speakers, the received file's speakers, and the words'.
        let known = Set(overrides.map(\.id))
            .union(embeddedNames.keys)
            .union(embeddedSpeakers.keys)
            .union(words.map(\.speaker))
        let mergedInto = resolve(merges, known: known)
        let resolvedWords = apply(words, mergedInto)

        // R3 first-speaking roster and stored pull-quote selection keep their chronological
        // semantics. D84 display grouping consumes canonical word order instead.
        // HARMONY 10.11 / L-41: colourIndex is fixed at first speech in unmerged transcript
        // order and never shifts when speakers are named, cleared, or merged.
        let unmergedChronological = words.enumerated().sorted {
            $0.element.startMs == $1.element.startMs ? $0.offset < $1.offset : $0.element.startMs < $1.element.startMs
        }.map(\.element)
        var firstSpeechColourIndex: [String: Int] = [:]
        for word in unmergedChronological where firstSpeechColourIndex[word.speaker] == nil {
            firstSpeechColourIndex[word.speaker] = firstSpeechColourIndex.count
        }

        let chronologicalWords = resolvedWords.enumerated().sorted {
            $0.element.startMs == $1.element.startMs ? $0.offset < $1.offset : $0.element.startMs < $1.element.startMs
        }.map(\.element)
        var ids: [String] = []
        var seenIDs: Set<String> = []
        for word in chronologicalWords where seenIDs.insert(word.speaker).inserted {
            ids.append(word.speaker)
        }

        let overrideByID = Dictionary(overrides.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let speakers = ids.enumerated().map { index, id in
            let override = overrideByID[id]
            return MeetingSummaryStore.resolveSpeaker(
                id: id,
                speakingOrder: index,
                defaultColourIndex: firstSpeechColourIndex[id] ?? index,
                isReceived: isReceived,
                manifestLabel: embeddedNames[id],
                embeddedInfo: embeddedSpeakers[id],
                hasOverride: override != nil,
                overrideName: override?.name,
                overrideProvenance: override?.provenance,
                overrideColourIndex: override?.colourIndex,
                overrideLabel: override?.label,
                overrideNameCleared: override?.nameCleared == true,
                overrideBackground: override?.background == true
            )
        }

        return Projection(
            mergeCount: merges.count,
            mergedInto: mergedInto,
            resolvedWords: resolvedWords,
            chronologicalWords: chronologicalWords,
            speakers: speakers
        )
    }

    /// Each merged-away id mapped to its final target, chains resolved. Ids that stay are absent.
    public static func resolve(_ entries: [Entry], known: Set<String>) -> [String: String] {
        var links: [String: String] = [:]
        func final(_ id: String) -> String {
            var current = id
            while let next = links[current] { current = next }
            return current
        }
        for entry in entries {
            guard known.contains(entry.from), known.contains(entry.into) else { continue }
            let target = final(entry.into)
            guard target != entry.from else { continue } // a self edge, or one that would close a cycle
            links[entry.from] = target
        }
        return Dictionary(uniqueKeysWithValues: links.keys.map { ($0, final($0)) })
    }
    /// The words with each speaker id replaced by its final target; order and timing unchanged.
    public static func apply(_ words: [LibraryTranscriptItem], _ merged: [String: String]) -> [LibraryTranscriptItem] {
        guard !merged.isEmpty else { return words }
        return words.map { word in
            guard let target = merged[word.speaker] else { return word }
            return .init(speaker: target, startMs: word.startMs, endMs: word.endMs, text: word.text, lowConfidenceSpeaker:word.lowConfidenceSpeaker)
        }
    }
    /// D63 #2 after merges: a target splits on its own gap ranges and on those of every speaker
    /// merged into it. Reads the unmerged ranges, so the order of the entries changes nothing.
    public static func gaps(_ ranges: SpeakerGapRanges.Ranges, _ merged: [String: String]) -> SpeakerGapRanges.Ranges {
        guard !merged.isEmpty else { return ranges }
        var result = ranges
        for (source, target) in merged.sorted(by: { $0.key < $1.key }) {
            guard let own = ranges[source], !own.isEmpty else { continue }
            result[target, default: []] += own
        }
        return result.mapValues { $0.sorted { ($0.lowerBound, $0.upperBound) < ($1.lowerBound, $1.upperBound) } }
    }
}
