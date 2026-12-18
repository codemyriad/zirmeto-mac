// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Darwin
import Foundation
import ZirmetoKit

/// D123 verified local LLM summary stored in `meeting.json` (`summary`) and
/// `x["codemyriad.io"].meeting.summary`. Never written to public `summary.md`.
public struct MeetingSummaryRecord: Codable, Equatable, Sendable {
    public let markdown: String
    public let modelId: String
    public let promptVersion: String
    public let generatedAtUtc: String
    public let transcriptDigest: String

    public init(
        markdown: String,
        modelId: String,
        promptVersion: String,
        generatedAtUtc: String,
        transcriptDigest: String
    ) {
        self.markdown = markdown
        self.modelId = modelId
        self.promptVersion = promptVersion
        self.generatedAtUtc = generatedAtUtc
        self.transcriptDigest = transcriptDigest
    }

    public var isValid: Bool {
        !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !modelId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && modelId.unicodeScalars.count <= 256
            && !promptVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && promptVersion.unicodeScalars.count <= 64
            && Self.isValidUtcSecondsTimestamp(generatedAtUtc)
            && transcriptDigest.utf8.count == 64
            && transcriptDigest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// Exact D123 UTC timestamp floored to seconds (`YYYY-MM-DDTHH:mm:ssZ`, 20 ASCII chars).
    public static func isValidUtcSecondsTimestamp(_ value: String) -> Bool {
        guard value.utf8.count == 20 else { return false }
        let bytes = Array(value.utf8)
        func isDigit(_ i: Int) -> Bool { (48...57).contains(bytes[i]) }
        guard isDigit(0), isDigit(1), isDigit(2), isDigit(3),
              bytes[4] == 45, // '-'
              isDigit(5), isDigit(6),
              bytes[7] == 45, // '-'
              isDigit(8), isDigit(9),
              bytes[10] == 84, // 'T'
              isDigit(11), isDigit(12),
              bytes[13] == 58, // ':'
              isDigit(14), isDigit(15),
              bytes[16] == 58, // ':'
              isDigit(17), isDigit(18),
              bytes[19] == 90 else { // 'Z'
            return false
        }
        let month = Int(bytes[5] - 48) * 10 + Int(bytes[6] - 48)
        let day = Int(bytes[8] - 48) * 10 + Int(bytes[9] - 48)
        let hour = Int(bytes[11] - 48) * 10 + Int(bytes[12] - 48)
        let minute = Int(bytes[14] - 48) * 10 + Int(bytes[15] - 48)
        let second = Int(bytes[17] - 48) * 10 + Int(bytes[18] - 48)
        return (1...12).contains(month)
            && (1...31).contains(day)
            && (0...23).contains(hour)
            && (0...59).contains(minute)
            && (0...59).contains(second)
    }

    var dictionaryRepresentation: [String: Any] {
        [
            "markdown": markdown,
            "modelId": modelId,
            "promptVersion": promptVersion,
            "generatedAtUtc": generatedAtUtc,
            "transcriptDigest": transcriptDigest,
        ]
    }
}

public enum MeetingSummaryStoreError: Error, Equatable, Sendable {
    case invalidRecord
    case invalidFolder
    case staleTranscript
}

public struct MeetingSummarySaveResult: Equatable, Sendable {
    public let saved: Bool
    public let revision: Int64?
    public let expectedRevisionMatched: Bool

    public init(saved: Bool, revision: Int64?, expectedRevisionMatched: Bool) {
        self.saved = saved
        self.revision = revision
        self.expectedRevisionMatched = expectedRevisionMatched
    }
}

public enum MeetingSummaryStore {
    /// Read the verified D123 `summary` object from `meeting.json` in `directory`.
    public static func read(in directory: URL) throws -> MeetingSummaryRecord? {
        let dirFD = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { Darwin.close(dirFD) }

        while flock(dirFD, LOCK_SH) != 0 {
            if errno == EINTR { continue }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { flock(dirFD, LOCK_UN) }

        let fileFD = openat(dirFD, "meeting.json", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fileFD >= 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { Darwin.close(fileFD) }

        var info = stat()
        guard fstat(fileFD, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0,
              info.st_size <= MeetingMetadataLimit.bytes else {
            throw MeetingSummaryStoreError.invalidRecord
        }
        let data = try regularData(fileFD, limit: MeetingMetadataLimit.bytes)
        let metadata = try AppMetadata.parse(data)
        guard let summary = metadata.summary else { return nil }
        guard summary.isValid else { throw MeetingSummaryStoreError.invalidRecord }
        return summary
    }

    /// D123: extract the `summary` object from `x["codemyriad.io"]`, preferring `meeting.summary`
    /// and falling back to legacy `passthrough.summary` when `meeting.summary` is absent.
    /// Rejects duplicates (present in both `meeting` and `passthrough`).
    public static func readJSON(from namespace: JSON?) -> JSON? {
        guard namespace?["schema"]?.int == 1 else { return nil }
        let inMeeting = namespace?["meeting"]?["summary"]
        let inPassthrough = namespace?["passthrough"]?["summary"]
        if inMeeting != nil && inPassthrough != nil {
            return nil
        }
        return inMeeting ?? inPassthrough
    }

    /// Decode and validate a D123 `MeetingSummaryRecord` from `x["codemyriad.io"]`.
    public static func read(from namespace: JSON?) -> MeetingSummaryRecord? {
        guard let raw = readJSON(from: namespace),
              raw.object != nil,
              let data = try? raw.encoded(maximumBytes: MeetingMetadataLimit.bytes),
              let record = try? JSONDecoder().decode(MeetingSummaryRecord.self, from: data),
              record.isValid else {
            return nil
        }
        return record
    }

    /// Extract a validated `summary` dictionary (preserving unknown fields) from `x["codemyriad.io"]`
    /// for `meeting.json` import.
    public static func importedSummary(from namespace: JSON?) -> [String: Any]? {
        guard let raw = readJSON(from: namespace),
              raw.object != nil,
              let data = try? raw.encoded(maximumBytes: MeetingMetadataLimit.bytes),
              let record = try? JSONDecoder().decode(MeetingSummaryRecord.self, from: data),
              record.isValid,
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return dict
    }

    /// Atomically commit a verified D123 summary into `meeting.json` under the directory lock.
    ///
    /// Recomputes the current resolved transcript digest (including resolved speaker labels,
    /// speaker merges, and excluding hidden background speakers) under the writer lock
    /// immediately before persisting. Rejects deleted, replaced, cancelled, read-only, or
    /// stale work without modifying `meeting.json`, preserving unrelated edits and never
    /// truncating to fit the 1 MiB record limit.
    @discardableResult
    public static func save(
        _ record: MeetingSummaryRecord,
        for meeting: LibraryMeeting,
        expectedRevision: Int64? = nil,
        language: ZirmetoLanguage = .system,
        locale: Locale = .current
    ) throws -> MeetingSummarySaveResult {
        guard !Task.isCancelled else { throw CancellationError() }
        guard !meeting.metadataReadOnly,
              meeting.state.lifecycle == .saved,
              LibraryScanner.isMeetingFolder(meeting.folder),
              LibraryScanner.identity(meeting.folder.lastPathComponent)?.0 == meeting.id else {
            throw MeetingSummaryStoreError.invalidFolder
        }
        guard record.isValid else {
            throw MeetingSummaryStoreError.invalidRecord
        }

        let writer = try MeetingMetadataWriter(directory: meeting.folder, id: meeting.id)
        var saved = false
        var finalRevision: Int64?
        var expectedMatched = false
        let expectedRev = expectedRevision ?? meeting.metadataRevision

        try writer.transaction(skippingUnchanged: true) { document in
            guard !Task.isCancelled else { throw CancellationError() }
            let revBefore = (document["revision"] as? NSNumber)?.int64Value
            guard let live = liveTranscriptDigest(
                in: meeting.folder,
                document: document,
                gaps: meeting.speakerGaps,
                language: language,
                locale: locale
            ) else {
                return
            }
            if let expectedSidecar = meeting.sidecarDigest,
               let actualSidecar = live.sidecarDigest,
               expectedSidecar != actualSidecar {
                return
            }
            guard live.digest == record.transcriptDigest else {
                return
            }
            guard !Task.isCancelled else { throw CancellationError() }
            document["summary"] = record.dictionaryRepresentation
            if !saved {
                expectedMatched = (expectedRev != nil && revBefore == expectedRev)
                if let revBefore {
                    finalRevision = revBefore + 1
                }
            }
            saved = true
        }
        return MeetingSummarySaveResult(
            saved: saved,
            revision: finalRevision,
            expectedRevisionMatched: expectedMatched
        )
    }

    /// Remove `summary` from `meeting.json` atomically.
    public static func remove(in directory: URL, id: UUID) throws {
        guard LibraryScanner.identity(directory.lastPathComponent)?.0 == id else {
            throw MeetingSummaryStoreError.invalidFolder
        }
        let writer = try MeetingMetadataWriter(directory: directory, id: id)
        try writer.transaction(skippingUnchanged: true) { document in
            document.removeValue(forKey: "summary")
        }
    }

    /// D123 digest: lowercase SHA-256 of the UTF-8 bytes of the complete model input
    /// transcript before compression or prompting. LF line endings, no BOM, no trimming
    /// or Unicode normalization.
    public static func transcriptDigest(for transcript: String) -> String {
        let lf = transcript
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        return SHA256.hash(data: Data(lf.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    /// Recompute the D123 transcript digest for a resolved `LibraryMeeting`, or `nil`
    /// when the meeting has no completed foreground transcript.
    public static func transcriptDigest(
        for meeting: LibraryMeeting,
        language: ZirmetoLanguage = .system,
        locale: Locale = .current
    ) -> String? {
        guard meeting.state.transcript == .done, !meeting.transcriptItems.isEmpty else {
            return nil
        }
        let text = transcriptText(for: meeting, language: language, locale: locale)
        guard !text.isEmpty else { return nil }
        return transcriptDigest(for: text)
    }

    /// Build a clean, deterministic speaker-attributed transcript string for local LLM summarization.
    /// Includes resolved speaker labels and excludes hidden background speakers.
    public static func transcriptText(
        for meeting: LibraryMeeting,
        language: ZirmetoLanguage = .system,
        locale: Locale = .current
    ) -> String {
        let background = meeting.backgroundSpeakerIDs
        let turns = MeetingPresentation.turns(
            meeting.transcriptItems,
            gaps: meeting.speakerGaps,
            endsBoundedByAudio: meeting.wordEndsBoundedByAudio
        )
        let foreground = turns.filter { !background.contains($0.speaker) }
        guard !foreground.isEmpty else { return "" }

        var lines: [String] = []
        lines.reserveCapacity(foreground.count)
        for turn in foreground {
            let speakerName = meeting.speaker(for: turn.speaker)?
                .displayName(language: language, locale: locale)
                ?? LibraryLocalization.shared.text("common.speaker.unnamed", ["n": "1"], language: language, locale: locale)
            let text = turn.items.map(\.text).joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            lines.append("\(speakerName): \(text)")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Under-Lock Digest Recomputation

    private static func liveTranscriptDigest(
        in folder: URL,
        document: [String: Any],
        gaps: SpeakerGapRanges.Ranges,
        language: ZirmetoLanguage,
        locale: Locale
    ) -> (digest: String, sidecarDigest: Data?)? {
        guard let transcriptDict = document["transcript"] as? [String: Any],
              transcriptDict["status"] as? String == "done",
              let refDict = transcriptDict["reference"] as? [String: Any],
              let kind = refDict["kind"] as? String,
              let refFile = refDict["file"] as? String else {
            return nil
        }

        let receivedDict = document["received"] as? [String: Any]
        let isReceived = receivedDict != nil
        var embeddedNames: [String: String] = [:]
        var embeddedBackground: Set<String> = []
        var words: [LibraryTranscriptItem] = []
        var sidecarDigest: Data?
        var wordEndsBoundedByAudio = false
        let fileCache = LibraryFileCache()

        var receivedFile: ZirmetoFile?
        if isReceived, let originalName = receivedDict?["originalName"] as? String {
            guard let originalURL = try? safeFile(originalName, in: folder),
                  let file = try? fileCache.read(originalURL, parse: { try ZirmetoReader.read(regularData($0)) }) else {
                return nil
            }
            guard ![.staleAudio, .unknownZirmetoFormat].contains(file.state),
                  case .success? = file.audioDigest else {
                return nil
            }
            receivedFile = file
            if file.state == .ok {
                for speaker in file.manifest?.speakers ?? [] {
                    embeddedNames[speaker.id] = speaker.label
                }
                if let xSpeakers = file.manifest?.raw["x"]?["codemyriad.io"]?["meeting"]?["speakers"]?.array {
                    for entry in xSpeakers where entry["background"] == .bool(true) {
                        if let speakerID = entry["id"]?.string {
                            embeddedBackground.insert(speakerID)
                        }
                    }
                }
            }
        }

        if kind == "sidecar" {
            guard refFile == "transcript.json",
                  let url = try? safeFile(refFile, in: folder),
                  let loaded = try? fileCache.read(url, parse: { fd -> (LibraryWords, Data) in
                      let data = try regularData(fd, limit: 64 * 1024 * 1024)
                      let body = try decodeJSON(LibraryWords.self, data: data)
                      try body.validate()
                      return (body, Data(SHA256.hash(data: data)))
                  }) else {
                return nil
            }
            words = loaded.0.items
            sidecarDigest = loaded.1
        } else if kind == "embedded" {
            guard isReceived,
                  refFile == (receivedDict?["originalName"] as? String),
                  let file = receivedFile,
                  file.state == .ok else {
                return nil
            }
            let selected: (entry: TranscriptEntry, load: TranscriptLoad)?
            if let requested = refDict["transcriptId"] as? String {
                selected = file.transcripts.first { $0.entry.id == requested }
            } else {
                selected = file.defaultTranscript
            }
            guard let body = selected?.load.transcript else { return nil }
            words = body.items.map {
                LibraryTranscriptItem(
                    speaker: $0.speaker,
                    startMs: Int64($0.startMs),
                    endMs: Int64($0.endMs),
                    text: $0.text,
                    lowConfidenceSpeaker: $0.lowConfidenceSpeaker ? true : nil
                )
            }
            wordEndsBoundedByAudio = file.manifest?.wordEndsBoundedByAudio == true
        } else {
            return nil
        }

        guard !words.isEmpty else { return nil }

        // Resolve speaker merges and speaker display names identically to LibraryScanner.
        let speakerDicts = document["speakers"] as? [[String: Any]] ?? []
        let mergeDicts = document["speakerMerges"] as? [[String: Any]] ?? []
        let merges = mergeDicts.compactMap { entry -> SpeakerMerges.Entry? in
            guard let from = entry["from"] as? String, let into = entry["into"] as? String else { return nil }
            return SpeakerMerges.Entry(from: from, into: into)
        }
        let known = Set(speakerDicts.compactMap { $0["id"] as? String })
            .union(embeddedNames.keys)
            .union(words.map(\.speaker))
        let mergedInto = SpeakerMerges.resolve(merges, known: known)
        let resolvedWords = SpeakerMerges.apply(words, mergedInto)

        let unmergedChronological = words.enumerated().sorted {
            $0.element.startMs == $1.element.startMs ? $0.offset < $1.offset : $0.element.startMs < $1.element.startMs
        }.map(\.element)
        var firstSpeechColourIndex: [String: Int] = [:]
        for word in unmergedChronological where firstSpeechColourIndex[word.speaker] == nil {
            firstSpeechColourIndex[word.speaker] = firstSpeechColourIndex.count
        }
        let chronological = resolvedWords.enumerated().sorted {
            $0.element.startMs == $1.element.startMs ? $0.offset < $1.offset : $0.element.startMs < $1.element.startMs
        }.map(\.element)
        var ids: [String] = []
        for word in chronological where !ids.contains(word.speaker) {
            ids.append(word.speaker)
        }
        var overrides: [String: [String: Any]] = [:]
        for entry in speakerDicts {
            if let id = entry["id"] as? String { overrides[id] = entry }
        }
        let speakers: [MeetingSpeaker] = ids.enumerated().map { index, speakerID in
            let override = overrides[speakerID]
            let storedLabel = embeddedNames[speakerID]
            let classification = storedLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
            let embedded = classification.flatMap {
                $0.isEmpty || $0.range(of: "^Speaker [0-9]+$", options: .regularExpression) != nil ? nil : storedLabel
            }
            let overrideName = override?["name"] as? String
            let name = override != nil ? overrideName : embedded
            let provenance: NameProvenance?
            if overrideName != nil {
                provenance = (override?["provenance"] as? String).flatMap(NameProvenance.init(rawValue:))
            } else {
                provenance = name == nil ? .unnamed : nil
            }
            let colourIndex = (override?["colourIndex"] as? NSNumber)?.intValue ?? firstSpeechColourIndex[speakerID] ?? index
            let nameCleared = (override?["nameCleared"] as? Bool) == true
            let label = (override?["label"] as? String) ?? (nameCleared ? nil : storedLabel)
            let background: Bool
            if let override {
                background = (override["background"] as? Bool) == true
            } else {
                background = embeddedBackground.contains(speakerID)
            }
            return MeetingSpeaker(
                id: speakerID,
                name: name,
                provenance: provenance,
                colourIndex: colourIndex,
                label: label,
                speakingOrder: index,
                background: background
            )
        }

        let backgroundIDs = Set(speakers.filter(\.background).map(\.id))
        let turns = MeetingPresentation.turns(
            resolvedWords,
            gaps: gaps,
            endsBoundedByAudio: wordEndsBoundedByAudio
        )
        let foreground = turns.filter { !backgroundIDs.contains($0.speaker) }
        guard !foreground.isEmpty else { return nil }

        let speakerByID = Dictionary(uniqueKeysWithValues: speakers.map { ($0.id, $0) })
        var lines: [String] = []
        lines.reserveCapacity(foreground.count)
        for turn in foreground {
            let resolvedSpeakerID = mergedInto[turn.speaker] ?? turn.speaker
            let speakerName = speakerByID[resolvedSpeakerID]?
                .displayName(language: language, locale: locale)
                ?? LibraryLocalization.shared.text("common.speaker.unnamed", ["n": "1"], language: language, locale: locale)
            let text = turn.items.map(\.text).joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            lines.append("\(speakerName): \(text)")
        }
        let joined = lines.joined(separator: "\n")
        guard !joined.isEmpty else { return nil }
        return (transcriptDigest(for: joined), sidecarDigest)
    }
}
