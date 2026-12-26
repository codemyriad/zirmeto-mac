// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin
import ZirmetoKit

/// D24/UX16: edits only meeting.json. Stored transcript IDs and audio never change.
public enum SpeakerEdits {
    /// D112 (L-86): one speaker's pending changes in a batch Save from the speaker card.
    public struct BatchChange: Sendable, Equatable {
        public let speaker: String
        /// nil means leave the stored name and provenance unchanged (e.g. when toggling background).
        public let name: String?
        /// nil means leave the stored background flag unchanged; true sets `background: true`, false removes it.
        public let background: Bool?
        public init(speaker: String, name: String? = nil, background: Bool? = nil) {
            self.speaker = speaker; self.name = name; self.background = background
        }
    }
    /// Exact pre-edit JSON bytes for each speaker id touched by a batch edit (nil if absent before).
    public struct BatchSnapshot: Sendable, Equatable {
        public let entries: [String: Data?]
        public init(entries: [String: Data?]) { self.entries = entries }
    }
    public enum Edit: Sendable {
        case name(speaker:String,value:String)
        case merge(from:String,into:String)
        case undoMerge
        case batch([BatchChange])
        case restore(BatchSnapshot)
    }
    public static func normalizedName(_ value:String) -> String? {
        let name=value.trimmingCharacters(in:.whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }
    public static func validName(_ value:String) -> Bool {
        let name=normalizedName(value) ?? ""
        return name.unicodeScalars.count <= 64 && !name.unicodeScalars.contains {
            $0.properties.generalCategory == .control || $0.properties.generalCategory == .format
        }
    }
    /// Published speakers can be renamed/marked background during Transcribing and Completed
    /// (D130 / HARMONY §3.1), while provisional recording labels stay read-only.
    public static func canEdit(_ meeting: LibraryMeeting) -> Bool {
        meeting.metadataRevision != nil && !meeting.metadataReadOnly &&
        meeting.state.lifecycle == .saved && !meeting.speakers.isEmpty
    }
    /// Speaker merges and undo-merge remain disabled while transcription is queued or running
    /// so speaker IDs are never mutated underneath an active transcription pass.
    public static func canMerge(_ meeting: LibraryMeeting) -> Bool {
        canEdit(meeting) && ![.queued, .running].contains(meeting.state.transcript)
    }
    /// Fresh validation runs inside the metadata transaction's directory lock.
    /// The UI supplies security-scoped Library roots and serializes against move/Trash/Quit.
    public static func apply(_ edit:Edit,to meeting:LibraryMeeting,roots:[URL],scanner:LibraryScanner? = nil) throws {
        _ = try applyReturningSnapshot(edit,to:meeting,roots:roots,scanner:scanner)
    }
    /// Applies `edit` and, for `.batch`, returns the pre-edit speaker snapshot for exact Undo.
    public static func applyReturningSnapshot(_ edit:Edit,to meeting:LibraryMeeting,roots:[URL],scanner:LibraryScanner? = nil) throws -> BatchSnapshot? {
        let directory=meeting.folder
        let parent=try physicalURL(directory.deletingLastPathComponent())
        guard let info=try pathInfo(directory),info.st_mode & S_IFMT == S_IFDIR,
              roots.contains(where:{ (try? physicalURL($0)) == parent }) else {throw POSIXError(.EACCES)}
        let scanner=scanner ?? LibraryScanner(root:directory.deletingLastPathComponent())
        var snapshot: BatchSnapshot?
        try MeetingMetadataWriter(directory:directory,id:meeting.id).transaction(skippingUnchanged:true) { document in
            guard let fresh=scanner.meeting(at:directory),fresh.id==meeting.id,
                  fresh.metadataRevision != nil,!fresh.metadataReadOnly,fresh.state.lifecycle == .saved else {throw POSIXError(.EPERM)}
            let activeTranscription = [.queued,.running].contains(fresh.state.transcript)
            switch edit {
            case .merge, .undoMerge:
                if activeTranscription { throw POSIXError(.EPERM) }
            case .name, .batch, .restore:
                break
            }
            switch edit {
            case .name(let id,let value):
                guard validName(value),let speaker=fresh.speakers.first(where:{$0.id==id}) else {throw POSIXError(.EINVAL)}
                var speakers=document["speakers"] as? [[String:Any]] ?? []
                let index=speakers.firstIndex(where:{$0["id"] as? String == id})
                var entry=index.map {speakers[$0]} ?? ["id":id,"colourIndex":speaker.colourIndex]
                if index == nil, speaker.background { entry["background"] = true }
                let name=normalizedName(value)
                entry["name"]=name.map {$0 as Any} ?? NSNull()
                entry["provenance"]=name == nil ? "unnamed" : "user"
                if name == nil {entry["nameCleared"]=true}
                else {entry.removeValue(forKey:"nameCleared")}
                // D48: a producer's original label survives Save/Clear and Merge/Undo.
                if let index {speakers[index]=entry} else {speakers.append(entry)}
                document["speakers"]=speakers
            case .merge(let from,let into):
                let visible=Set(fresh.speakers.map(\.id))
                guard from != into,visible.contains(from),visible.contains(into) else {throw POSIXError(.EINVAL)}
                var history=currentMergeHistory(in: directory, document: document)
                history.append(["from":from,"into":into]);document["speakerMerges"]=history
            case .undoMerge:
                var history=currentMergeHistory(in: directory, document: document)
                guard !history.isEmpty else {return}
                history.removeLast();document["speakerMerges"]=history
            case .batch(let changes):
                guard !changes.isEmpty else { return }
                var speakers=document["speakers"] as? [[String:Any]] ?? []
                var captured: [String: Data?] = [:]
                for change in changes {
                    guard let speaker=fresh.speakers.first(where:{$0.id==change.speaker}) else {throw POSIXError(.EINVAL)}
                    if let rawName = change.name { guard validName(rawName) else {throw POSIXError(.EINVAL)} }
                    let index=speakers.firstIndex(where:{$0["id"] as? String == change.speaker})
                    if captured[change.speaker] == nil {
                        if let index {
                            captured[change.speaker] = try JSONSerialization.data(withJSONObject: speakers[index])
                        } else {
                            captured[change.speaker] = .some(nil)
                        }
                    }
                    var entry: [String: Any]
                    if let index {
                        entry = speakers[index]
                    } else {
                        entry = [
                            "id": change.speaker,
                            "name": speaker.name.map { $0 as Any } ?? NSNull(),
                            "provenance": (speaker.provenance ?? (speaker.name == nil ? .unnamed : .user)).rawValue,
                            "colourIndex": speaker.colourIndex
                        ]
                        if speaker.background { entry["background"] = true }
                        // D48: own-recording track labels already live in speakers[index], and received
                        // D48 labels stay in original.opus; never copy a manifest label into meeting.json.
                    }
                    if let rawName = change.name {
                        let name=normalizedName(rawName)
                        entry["name"]=name.map {$0 as Any} ?? NSNull()
                        entry["provenance"]=name == nil ? "unnamed" : "user"
                        if name == nil {entry["nameCleared"]=true}
                        else {entry.removeValue(forKey:"nameCleared")}
                    }
                    if let background = change.background {
                        if background { entry["background"] = true }
                        else { entry.removeValue(forKey: "background") }
                    }
                    if let index {speakers[index]=entry} else {speakers.append(entry)}
                }
                document["speakers"]=speakers
                snapshot = BatchSnapshot(entries: captured)
            case .restore(let previous):
                var speakers=document["speakers"] as? [[String:Any]] ?? []
                for (id, data) in previous.entries {
                    let index=speakers.firstIndex(where:{$0["id"] as? String == id})
                    if let data, let restored = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        if let index { speakers[index] = restored } else { speakers.append(restored) }
                    } else if let index {
                        speakers.remove(at: index)
                    }
                }
                document["speakers"]=speakers
            }
        }
        return snapshot
    }
    /// Local `speakerMerges` when present (including explicit empty `[]` after Undo), or
    /// trusted embedded `x["codemyriad.io"].meeting.speakerMerges` for upgraded imports whose
    /// older importer omitted the key.
    private static func currentMergeHistory(in directory: URL, document: [String: Any]) -> [[String: Any]] {
        if let local = document["speakerMerges"] as? [[String: Any]] {
            return local
        }
        guard document["speakerMerges"] == nil,
              let received = document["received"] as? [String: Any],
              let originalName = received["originalName"] as? String,
              let originalURL = try? safeFile(originalName, in: directory),
              let file = try? LibraryFileCache().read(originalURL, parse: { try ZirmetoReader.read(regularData($0)) }),
              file.state == .ok,
              case .success? = file.audioDigest,
              let embedded = LibraryImport.importedSpeakerMerges(file.manifest?.raw["x"]?["codemyriad.io"]) else {
            return []
        }
        return embedded
    }
    /// A bounded excerpt from the longest audible turn, including chip-only speakers.
    /// Derived off the main actor alongside sample preparation, never while rendering.
    public static func quote(_ meeting:LibraryMeeting,speaker:String) -> String? {
        let turns=SpeakerTurn.grouping(meeting.transcriptItems.filter {$0.endMs > $0.startMs})
        var longest:SpeakerTurn?
        for turn in turns where turn.speaker == speaker {
            if longest == nil || turn.endMs-turn.startMs > longest!.endMs-longest!.startMs {longest=turn}
        }
        guard let longest else {return nil}
        let text=longest.text.split(whereSeparator: { $0.isWhitespace }).joined(separator:" ")
        guard !text.isEmpty else {return nil}
        return String(text.prefix(240)) + (text.count > 240 ? "…" : "")
    }
    public static func talkTime(_ meeting:LibraryMeeting,speaker:String) -> Int64 {
        MeetingPresentation.spans(meeting.transcriptItems.filter {$0.speaker==speaker}).reduce(0) {$0+$1.end-$1.start}
    }
    /// The longest chronological turn, capped at ten seconds; ties keep first appearance.
    public static func sample(_ meeting:LibraryMeeting,speaker:String) -> Range<Int64>? {
        let turns=SpeakerTurn.grouping(meeting.transcriptItems.filter {$0.endMs>$0.startMs}).filter {$0.speaker==speaker && $0.endMs>$0.startMs}
        var longest:SpeakerTurn?
        for turn in turns where longest == nil || turn.endMs-turn.startMs > longest!.endMs-longest!.startMs {longest=turn}
        guard let turn=longest else {return nil}
        return turn.startMs..<min(turn.endMs,turn.startMs+10_000)
    }
}
