// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ZirmetoKit
import CryptoKit

/// D123. Generation never takes ownership of an imported, captured or edited name.
public enum GeneratedTitle {
    public enum Stage: String, Sendable { case instant, refined }

    public static func publishDraft(for meeting: LibraryMeeting) throws {
        guard meeting.titleIsUntitled, meeting.state.origin != .received,
              meeting.state.transcript == .done,
              let title = RecurringTopic.draft(items: meeting.transcriptItems,
                  excluding: meeting.backgroundSpeakerIDs, language: meeting.transcriptLanguage,
                  day: RecurringTopic.recordingDay(meeting)) else { return }
        try commit(title, stage: .instant, for: meeting)
    }

    private enum CommitAborted: Error { case ownershipLost }

    @discardableResult
    public static func commit(
        _ title: String,
        stage: Stage,
        for meeting: LibraryMeeting,
        shouldCommit: @Sendable () -> Bool = { true }
    ) throws -> Int64? {
        try commit(title, stage: stage, for: meeting, shouldCommit: shouldCommit, beforeReplaceHook: nil)
    }

    @discardableResult
    static func commit(
        _ title: String,
        stage: Stage,
        for meeting: LibraryMeeting,
        shouldCommit: @Sendable () -> Bool = { true },
        beforeReplaceHook: (@Sendable () -> Void)?
    ) throws -> Int64? {
        guard !Task.isCancelled, shouldCommit() else { return nil }
        guard !meeting.metadataReadOnly, meeting.state.lifecycle == .saved,
              meeting.state.origin != .received, let revision = meeting.metadataRevision,
              let digest = meeting.sidecarDigest,
              let normalized = MeetingRename.normalized(title) else { return nil }
        let writer = try MeetingMetadataWriter(directory: meeting.folder, id: meeting.id)
        var committedRevision: Int64?
        do {
            try writer.transaction(
                ifRevision: revision,
                beforeReplace: {
                    beforeReplaceHook?()
                    guard !Task.isCancelled, shouldCommit() else { throw CommitAborted.ownershipLost }
                }
            ) { metadata in
                guard !Task.isCancelled, shouldCommit(),
                      metadata["titleSource"] as? String == "meeting-window",
                      metadata["received"] is NSNull,
                      (metadata["transcript"] as? [String: Any])?["status"] as? String == "done" else { return }
                if !(metadata["title"] is NSNull) {
                    guard stage == .refined, let marker = metadata["titleGeneration"] as? String,
                          Stage(rawValue: marker) != nil else { return }
                }
                // Re-read the producer's title under the directory lock. Fail closed on
                // an unreadable or replaced capture, even if the scanner saw no name.
                let session = try safeFile("session.json", in: meeting.folder)
                let raw = try LibraryFileCache().read(session) {
                    try JSONParser.parse(regularData($0, limit: SessionManifestLimit.bytes))
                }
                guard raw["id"]?.string.flatMap(UUID.init(uuidString:)) == meeting.id,
                      raw["version"]?.int == 1,
                      raw["title"] == nil || raw["title"] == .null ||
                        raw["title"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true else { return }
                let sidecar = try safeFile("transcript.json", in: meeting.folder)
                let current = try LibraryFileCache().read(sidecar) {
                    Data(SHA256.hash(data: try regularData($0, limit: 64 * 1024 * 1024)))
                }
                guard current == digest, !Task.isCancelled, shouldCommit() else { return }
                metadata["title"] = normalized
                metadata["titleSource"] = "meeting-window"
                metadata["titleGeneration"] = stage.rawValue
                committedRevision = revision + 1
            }
        } catch CommitAborted.ownershipLost {
            return nil
        }
        return committedRevision
    }
}
