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
            && !promptVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
        let year = Int(bytes[0] - 48) * 1000 + Int(bytes[1] - 48) * 100 + Int(bytes[2] - 48) * 10 + Int(bytes[3] - 48)
        let month = Int(bytes[5] - 48) * 10 + Int(bytes[6] - 48)
        let day = Int(bytes[8] - 48) * 10 + Int(bytes[9] - 48)
        let hour = Int(bytes[11] - 48) * 10 + Int(bytes[12] - 48)
        let minute = Int(bytes[14] - 48) * 10 + Int(bytes[15] - 48)
        let second = Int(bytes[17] - 48) * 10 + Int(bytes[18] - 48)
        guard (1...12).contains(month),
              (0...23).contains(hour),
              (0...59).contains(minute),
              (0...59).contains(second) else {
            return false
        }
        let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
        let maxDay: Int
        switch month {
        case 2: maxDay = isLeap ? 29 : 28
        case 4, 6, 9, 11: maxDay = 30
        default: maxDay = 31
        }
        return (1...maxDay).contains(day)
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
    /// Local-only optional boolean marker inside `meeting.json`'s `received` object recording
    /// an explicit local `remove` on a Received meeting, distinct from untouched pre-feature
    /// imports. Never written to shared schema keys and never propagated on export.
    public static let localSummaryRemovedKey = "summaryRemoved"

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

    /// Decode and validate a D123 `MeetingSummaryRecord` from a raw `summary` JSON object.
    public static func decodeValid(from raw: JSON?) -> MeetingSummaryRecord? {
        guard let raw,
              raw.object != nil,
              let data = try? raw.encoded(maximumBytes: MeetingMetadataLimit.bytes),
              let record = try? JSONDecoder().decode(MeetingSummaryRecord.self, from: data),
              record.isValid else {
            return nil
        }
        return record
    }

    private static func decodeValidSummary(from value: Any?) -> MeetingSummaryRecord? {
        guard let dict = value as? [String: Any],
              JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict),
              let record = try? JSONDecoder().decode(MeetingSummaryRecord.self, from: data),
              record.isValid else {
            return nil
        }
        return record
    }

    /// Decode and validate a D123 `MeetingSummaryRecord` from `x["codemyriad.io"]`.
    public static func read(from namespace: JSON?) -> MeetingSummaryRecord? {
        decodeValid(from: readJSON(from: namespace))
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
        locale: Locale = .current,
        shouldCommit: @Sendable () -> Bool = { true }
    ) throws -> MeetingSummarySaveResult {
        try save(
            record,
            for: meeting,
            expectedRevision: expectedRevision,
            language: language,
            locale: locale,
            shouldCommit: shouldCommit,
            beforeReplaceHook: nil
        )
    }

    @discardableResult
    static func save(
        _ record: MeetingSummaryRecord,
        for meeting: LibraryMeeting,
        expectedRevision: Int64? = nil,
        language: ZirmetoLanguage = .system,
        locale: Locale = .current,
        shouldCommit: @Sendable () -> Bool = { true },
        beforeReplaceHook: (@Sendable () -> Void)?
    ) throws -> MeetingSummarySaveResult {
        _ = (language, locale)
        guard !Task.isCancelled, shouldCommit() else { throw CancellationError() }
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
        let expectedPriorForDigest: MeetingSummaryRecord? =
            meeting.summaryRecord?.transcriptDigest == record.transcriptDigest ? meeting.summaryRecord : nil
        var sawFirstCall = false

        try writer.transaction(
            skippingUnchanged: true,
            beforeReplace: {
                beforeReplaceHook?()
                guard !Task.isCancelled, shouldCommit() else { throw CancellationError() }
            }
        ) { document in
            guard !Task.isCancelled, shouldCommit() else { throw CancellationError() }
            let revNow = (document["revision"] as? NSNumber)?.int64Value

            guard let live = liveTranscriptDigest(
                in: meeting.folder,
                document: document,
                audioTracks: meeting.audioTracks,
                isReceivedOrigin: meeting.state.origin == .received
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

            let currentSummary = decodeValidSummary(from: document["summary"]) ?? live.effectiveEmbeddedSummary
            if let expectedPrior = expectedPriorForDigest {
                guard currentSummary == expectedPrior else {
                    return
                }
            } else if let currentSummary, currentSummary.transcriptDigest == record.transcriptDigest {
                return
            }
            guard !Task.isCancelled, shouldCommit() else { throw CancellationError() }

            var mergedSummary = (document["summary"] as? [String: Any]) ?? [:]
            for (key, value) in record.dictionaryRepresentation {
                mergedSummary[key] = value
            }
            document["summary"] = mergedSummary
            if var received = document["received"] as? [String: Any],
               received.removeValue(forKey: Self.localSummaryRemovedKey) != nil {
                document["received"] = received
            }

            if !sawFirstCall {
                sawFirstCall = true
                expectedMatched = (expectedRev != nil && revNow == expectedRev)
            }
            finalRevision = revNow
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
            if var received = document["received"] as? [String: Any] {
                received[Self.localSummaryRemovedKey] = true
                document["received"] = received
            }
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

    /// Canonical, locale-independent speaker label shared across generation, under-lock
    /// digest confirmation, display, and `LibraryScanner` so unnamed speaker labels never
    /// produce locale-dependent digests on reopen or across devices.
    public static func canonicalSpeakerLabel(for speaker: MeetingSpeaker?) -> String {
        if let name = speaker?.name, !name.isEmpty {
            return name
        }
        if let label = speaker?.label, !label.isEmpty {
            return label
        }
        let number = (speaker?.speakingOrder ?? speaker?.colourIndex ?? 0) + 1
        return "Speaker \(number)"
    }

    private static func formatForegroundTranscript(
        turns: [MeetingPresentation.Turn],
        backgroundIDs: Set<String>,
        speakerForID: (String) -> MeetingSpeaker?
    ) -> String {
        let foreground = turns.filter { !backgroundIDs.contains($0.speaker) }
        guard !foreground.isEmpty else { return "" }

        var lines: [String] = []
        lines.reserveCapacity(foreground.count)
        for turn in foreground {
            let speakerName = canonicalSpeakerLabel(for: speakerForID(turn.speaker))
            let text = turn.items.map(\.text).joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            lines.append("\(speakerName): \(text)")
        }
        return lines.joined(separator: "\n")
    }

    /// Build a clean, deterministic speaker-attributed transcript string for local LLM summarization.
    /// Includes canonical speaker labels and excludes hidden background speakers.
    public static func transcriptText(
        for meeting: LibraryMeeting,
        language: ZirmetoLanguage = .system,
        locale: Locale = .current
    ) -> String {
        _ = (language, locale)
        let turns = MeetingPresentation.turns(
            meeting.transcriptItems,
            gaps: meeting.speakerGaps,
            endsBoundedByAudio: meeting.wordEndsBoundedByAudio
        )
        return formatForegroundTranscript(
            turns: turns,
            backgroundIDs: meeting.backgroundSpeakerIDs,
            speakerForID: { meeting.speaker(for: $0) }
        )
    }

    // MARK: - Trusted Embedded Speaker Resolution

    struct EmbeddedSpeakerInfo {
        let name: String?
        let provenance: NameProvenance?
        let label: String?
        let background: Bool
        let isExplicitlyUnnamed: Bool
    }

    /// Parse trusted `x["codemyriad.io"].meeting.speakers` (schema 1) so scan, direct open,
    /// and under-lock digest confirmation agree on explicit null-name/unnamed provenance,
    /// named speakers (`user`, `recognised`, `source`), track labels, and hidden background flags.
    static func embeddedSpeakerInfo(from namespace: JSON?) -> [String: EmbeddedSpeakerInfo] {
        guard namespace?["schema"]?.int == 1,
              let xSpeakers = namespace?["meeting"]?["speakers"]?.array else {
            return [:]
        }
        var result: [String: EmbeddedSpeakerInfo] = [:]
        result.reserveCapacity(xSpeakers.count)
        for entry in xSpeakers {
            guard let id = entry["id"]?.string, !id.isEmpty else { continue }
            let provenance = (entry["provenance"]?.string).flatMap(NameProvenance.init(rawValue:))
            let isExplicitlyUnnamed = entry["name"] == .null && provenance == .unnamed
            let rawName = entry["name"]?.string
            let name = (!isExplicitlyUnnamed && rawName?.isEmpty == false) ? rawName : nil
            let rawLabel = entry["label"]?.string
            let label = (rawLabel?.isEmpty == false) ? rawLabel : nil
            let background = entry["background"] == .bool(true)
            result[id] = EmbeddedSpeakerInfo(
                name: name,
                provenance: provenance,
                label: label,
                background: background,
                isExplicitlyUnnamed: isExplicitlyUnnamed
            )
        }
        return result
    }

    /// Returns the trusted local `label` for a speaker, ignoring legacy unverified labels
    /// persisted in `meeting.json` for received meetings when copied from the source file's
    /// display projection (`manifest.speakers[].label` or `x.meeting.speakers[].name`)
    /// without an authentic D48 producer track `label`.
    public static func trustedOverrideLabel(
        _ overrideLabel: String?,
        isReceived: Bool,
        manifestLabel: String?,
        authenticLabel: String?,
        embeddedName: String?
    ) -> String? {
        guard let overrideLabel, !overrideLabel.isEmpty else { return nil }
        guard isReceived else { return overrideLabel }
        if let authenticLabel, !authenticLabel.isEmpty, overrideLabel == authenticLabel {
            return overrideLabel
        }
        if overrideLabel == manifestLabel || overrideLabel == embeddedName {
            return nil
        }
        return overrideLabel
    }

    /// Resolve a `MeetingSpeaker` consistently across `LibraryScanner`, `MeetingPresentation.external`,
    /// and under-lock digest verification. When trusted `x.meeting.speakers` explicitly marks a speaker
    /// as unnamed (`name: null`, `provenance: "unnamed"`), the Q2-projected localized manifest label
    /// (e.g. "Voce 1") is never promoted to a name or track label; only an explicit D48 `label` is kept.
    static func resolveSpeaker(
        id: String,
        speakingOrder: Int,
        defaultColourIndex: Int,
        isReceived: Bool,
        manifestLabel: String?,
        embeddedInfo: EmbeddedSpeakerInfo?,
        hasOverride: Bool,
        overrideName: String?,
        overrideProvenance: NameProvenance?,
        overrideColourIndex: Int?,
        overrideLabel: String?,
        overrideNameCleared: Bool,
        overrideBackground: Bool
    ) -> MeetingSpeaker {
        let storedLabel: String?
        let embeddedName: String?
        let embeddedProvenance: NameProvenance?
        if let embeddedInfo {
            if embeddedInfo.isExplicitlyUnnamed {
                storedLabel = embeddedInfo.label
                embeddedName = nil
                embeddedProvenance = .unnamed
            } else if let xName = embeddedInfo.name {
                storedLabel = embeddedInfo.label
                embeddedName = xName
                embeddedProvenance = embeddedInfo.provenance
            } else {
                storedLabel = embeddedInfo.label ?? manifestLabel
                let classification = storedLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
                embeddedName = classification.flatMap {
                    $0.isEmpty || $0.range(of: "^Speaker [0-9]+$", options: .regularExpression) != nil ? nil : storedLabel
                }
                embeddedProvenance = embeddedName == nil ? .unnamed : embeddedInfo.provenance
            }
        } else {
            storedLabel = manifestLabel
            let classification = storedLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
            embeddedName = classification.flatMap {
                $0.isEmpty || $0.range(of: "^Speaker [0-9]+$", options: .regularExpression) != nil ? nil : storedLabel
            }
            embeddedProvenance = embeddedName == nil ? .unnamed : nil
        }

        let name = hasOverride ? overrideName : embeddedName
        let provenance: NameProvenance?
        if hasOverride {
            provenance = overrideName != nil ? overrideProvenance : .unnamed
        } else {
            provenance = embeddedProvenance
        }
        let colourIndex = overrideColourIndex ?? defaultColourIndex
        let effectiveOverrideLabel = trustedOverrideLabel(
            overrideLabel,
            isReceived: isReceived,
            manifestLabel: manifestLabel,
            authenticLabel: embeddedInfo?.label,
            embeddedName: embeddedInfo?.name
        )
        let label = effectiveOverrideLabel ?? (overrideNameCleared ? embeddedInfo?.label : storedLabel)
        let background = hasOverride ? overrideBackground : (embeddedInfo?.background == true)

        return MeetingSpeaker(
            id: id,
            name: name,
            provenance: provenance,
            colourIndex: colourIndex,
            label: label,
            speakingOrder: speakingOrder,
            background: background
        )
    }

    // MARK: - Under-Lock Digest Recomputation

    private static func liveTranscriptDigest(
        in folder: URL,
        document: [String: Any],
        audioTracks: [LibraryAudioTrack],
        isReceivedOrigin: Bool
    ) -> (digest: String, sidecarDigest: Data?, effectiveEmbeddedSummary: MeetingSummaryRecord?)? {
        guard let transcriptDict = document["transcript"] as? [String: Any],
              transcriptDict["status"] as? String == "done",
              let refDict = transcriptDict["reference"] as? [String: Any],
              let kind = refDict["kind"] as? String,
              let refFile = refDict["file"] as? String else {
            return nil
        }

        let receivedDict = document["received"] as? [String: Any]
        let isReceived = receivedDict != nil
        let summaryRemovedLocally = (receivedDict?[Self.localSummaryRemovedKey] as? Bool) == true
        var embeddedNames: [String: String] = [:]
        var embeddedSpeakers: [String: EmbeddedSpeakerInfo] = [:]
        var effectiveEmbeddedSummary: MeetingSummaryRecord?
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
                let xCodemyriad = file.manifest?.raw["x"]?["codemyriad.io"]
                embeddedSpeakers = embeddedSpeakerInfo(from: xCodemyriad)
                if !summaryRemovedLocally {
                    effectiveEmbeddedSummary = Self.read(from: xCodemyriad)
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
        let mergeDicts: [[String: Any]]
        if document["speakerMerges"] != nil {
            mergeDicts = document["speakerMerges"] as? [[String: Any]] ?? []
        } else if isReceived, let file = receivedFile, file.state == .ok,
                  let imported = LibraryImport.importedSpeakerMerges(file.manifest?.raw["x"]?["codemyriad.io"]) {
            mergeDicts = imported
        } else {
            mergeDicts = []
        }
        let merges = mergeDicts.compactMap { entry -> SpeakerMerges.Entry? in
            guard let from = entry["from"] as? String, let into = entry["into"] as? String else { return nil }
            return SpeakerMerges.Entry(from: from, into: into)
        }
        let known = Set(speakerDicts.compactMap { $0["id"] as? String })
            .union(embeddedNames.keys)
            .union(embeddedSpeakers.keys)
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
            return resolveSpeaker(
                id: speakerID,
                speakingOrder: index,
                defaultColourIndex: firstSpeechColourIndex[speakerID] ?? index,
                isReceived: isReceived,
                manifestLabel: embeddedNames[speakerID],
                embeddedInfo: embeddedSpeakers[speakerID],
                hasOverride: override != nil,
                overrideName: override?["name"] as? String,
                overrideProvenance: (override?["provenance"] as? String).flatMap(NameProvenance.init(rawValue:)),
                overrideColourIndex: (override?["colourIndex"] as? NSNumber)?.intValue,
                overrideLabel: override?["label"] as? String,
                overrideNameCleared: (override?["nameCleared"] as? Bool) == true,
                overrideBackground: (override?["background"] as? Bool) == true
            )
        }

        let backgroundIDs = Set(speakers.filter(\.background).map(\.id))
        let gaps = SpeakerMerges.gaps(
            SpeakerGapRanges.of(audioTracks, received: isReceivedOrigin),
            mergedInto
        )
        let turns = MeetingPresentation.turns(
            resolvedWords,
            gaps: gaps,
            endsBoundedByAudio: wordEndsBoundedByAudio
        )
        let speakerByID = Dictionary(uniqueKeysWithValues: speakers.map { ($0.id, $0) })
        let joined = formatForegroundTranscript(
            turns: turns,
            backgroundIDs: backgroundIDs,
            speakerForID: { speakerByID[mergedInto[$0] ?? $0] }
        )
        guard !joined.isEmpty else { return nil }
        return (transcriptDigest(for: joined), sidecarDigest, effectiveEmbeddedSummary)
    }
}
