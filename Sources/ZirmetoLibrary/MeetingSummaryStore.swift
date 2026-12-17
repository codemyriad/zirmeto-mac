// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation

/// Persisted local LLM meeting summary stored atomically in `<meeting-folder>/summary.json`.
/// Kept outside `meeting.json` so `meeting.schema.json` v1 stays untouched and portable.
public struct MeetingSummaryRecord: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let markdown: String
    public let modelId: String
    public let promptVersion: String
    public let generatedAtUtc: String
    public let transcriptDigest: String

    public init(
        schemaVersion: Int = MeetingSummaryRecord.currentSchemaVersion,
        markdown: String,
        modelId: String,
        promptVersion: String,
        generatedAtUtc: String,
        transcriptDigest: String
    ) {
        self.schemaVersion = schemaVersion
        self.markdown = markdown
        self.modelId = modelId
        self.promptVersion = promptVersion
        self.generatedAtUtc = generatedAtUtc
        self.transcriptDigest = transcriptDigest
    }

    public var isValid: Bool {
        schemaVersion == Self.currentSchemaVersion
            && !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !modelId.isEmpty
            && modelId.unicodeScalars.count <= 256
            && !promptVersion.isEmpty
            && promptVersion.unicodeScalars.count <= 64
            && !generatedAtUtc.isEmpty
            && generatedAtUtc.unicodeScalars.count <= 64
            && transcriptDigest.utf8.count == 64
            && transcriptDigest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

public enum MeetingSummaryStoreError: Error, Equatable, Sendable {
    case invalidRecord
    case invalidFolder
}

public enum MeetingSummaryStore {
    public static let filename = "summary.json"
    public static let maxBytes = 4 * 1024 * 1024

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

        let fileFD = openat(dirFD, filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fileFD >= 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { Darwin.close(fileFD) }

        var info = stat()
        guard fstat(fileFD, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0,
              info.st_size <= maxBytes else {
            throw MeetingSummaryStoreError.invalidRecord
        }
        let data = try regularData(fileFD, limit: maxBytes)
        let record = try JSONDecoder().decode(MeetingSummaryRecord.self, from: data)
        guard record.isValid else {
            throw MeetingSummaryStoreError.invalidRecord
        }
        return record
    }

    public static func save(_ record: MeetingSummaryRecord, in directory: URL, id: UUID) throws {
        guard LibraryScanner.identity(directory.lastPathComponent)?.0 == id else {
            throw MeetingSummaryStoreError.invalidFolder
        }
        guard record.isValid else {
            throw MeetingSummaryStoreError.invalidRecord
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(record)
        guard data.count <= maxBytes else {
            throw POSIXError(.EFBIG)
        }

        let dirFD = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(dirFD) }

        while flock(dirFD, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { flock(dirFD, LOCK_UN) }

        let temporary = ".summary-\(UUID().uuidString).tmp"
        let output = openat(dirFD, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(output); unlinkat(dirFD, temporary, 0) }

        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let n = Darwin.write(output, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                offset += n
            }
        }
        guard fsync(output) == 0, renameat(dirFD, temporary, dirFD, filename) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if fsync(dirFD) != 0 && errno != EINVAL {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    public static func remove(in directory: URL, id: UUID) throws {
        guard LibraryScanner.identity(directory.lastPathComponent)?.0 == id else {
            throw MeetingSummaryStoreError.invalidFolder
        }
        let dirFD = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else {
            if errno == ENOENT { return }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { Darwin.close(dirFD) }

        while flock(dirFD, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { flock(dirFD, LOCK_UN) }

        if unlinkat(dirFD, filename, 0) != 0 && errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if fsync(dirFD) != 0 && errno != EINVAL {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// Atomically apply an automatically generated title to `meeting.json` ONLY when
    /// `titleSource != "user"`. Never overwrites user-edited titles.
    @discardableResult
    public static func applyAutomaticTitle(
        _ rawTitle: String,
        in directory: URL,
        id: UUID
    ) throws -> Bool {
        guard let normalized = MeetingRename.normalized(rawTitle) else {
            return false
        }
        var applied = false
        let writer = try MeetingMetadataWriter(directory: directory, id: id)
        try writer.transaction(skippingUnchanged: true) { doc in
            let currentSource = doc["titleSource"] as? String
            guard currentSource != "user" else { return }
            if (doc["title"] as? String) == normalized { return }
            doc["title"] = normalized
            doc["titleSource"] = "meeting-window"
            applied = true
        }
        return applied
    }

    /// Build a clean, deterministic speaker-attributed transcript string for local LLM summarization.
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
}
