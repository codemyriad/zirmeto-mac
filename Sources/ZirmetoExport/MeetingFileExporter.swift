// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin
import CryptoKit
import ZirmetoKit
import ZirmetoLibrary

public final class ExportArtifact: @unchecked Sendable {
    public let url: URL
    private let directory: URL
    init(directory: URL, filename: String) { self.directory = directory; url = directory.appendingPathComponent(filename) }
    deinit { try? FileManager.default.removeItem(at:directory) }
}

public enum MeetingFileExporter {
    public static func estimatedBytes(_ meeting: LibraryMeeting) throws -> Int64? {
        if meeting.state.origin == .received, let file = meeting.audioFiles.first {
            return (try FileManager.default.attributesOfItem(atPath:file.path)[.size] as? NSNumber)?.int64Value
        }
        let inputs = try inputs(meeting)
        let frames = inputs.map { $0.offsetFrames + $0.outputFrames }.max() ?? 0
        guard frames > 0 else { return nil }
        let choice = AudioEncodeChoice.choose(inputs.map(\.source))
        let bytes = Double(frames) / 48000 * Double(choice.bitrateBps) / 8
        guard bytes < Double(Int64.max) else { return nil }; return Int64(bytes)
    }
    public static func markdown(_ meeting: LibraryMeeting, timeZone: TimeZone,
                                locale: Locale = .current, language: ZirmetoLanguage = .system,
                                temporaryRoot: URL = FileManager.default.temporaryDirectory) throws -> ExportArtifact {
        let artifact = try stage(in:temporaryRoot,filename:"meeting.md")
        let data = Data(MeetingMarkdown.render(meeting,timeZone:timeZone,locale:locale,language:language).utf8)
        guard data.count <= 64 * 1024 * 1024,
              FileManager.default.createFile(atPath:artifact.url.path,contents:data,attributes:[.posixPermissions:0o600]) else { throw MeetingExportError.tooLarge }
        return artifact
    }
    public static func text(_ meeting: LibraryMeeting, kind: MeetingExportKind,
                            temporaryRoot: URL = FileManager.default.temporaryDirectory) throws -> ExportArtifact {
        let data = Data(try MeetingTextExport.render(meeting, kind: kind).utf8)
        guard data.count <= 64 * 1024 * 1024 else { throw MeetingExportError.tooLarge }
        let artifact = try stage(in: temporaryRoot, filename: "meeting." + kind.suffix(for: meeting))
        try data.write(to: artifact.url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: artifact.url.path)
        return artifact
    }
    public static func originalAudio(_ meeting: LibraryMeeting,
                                     temporaryRoot: URL = FileManager.default.temporaryDirectory) throws -> ExportArtifact {
        guard meeting.state.lifecycle == .saved, meeting.state.origin == .received,
              !meeting.hasZirmetoFile, meeting.state.transcript != .done,
              meeting.userStartedAt == nil,
              meeting.audioFiles.count == 1, let source = meeting.audioFiles.first else { throw MeetingExportError.invalidSource }
        try regular(source)
        let artifact = try stage(in: temporaryRoot, filename: "meeting." + source.pathExtension)
        try FileManager.default.copyItem(at: source, to: artifact.url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: artifact.url.path)
        return artifact
    }
    /// `timeZone`: the Library device's zone for legacy namePrefix selection.
    /// A site-local label requires the offset actually recorded at capture start.
    /// `includePrivateData`: when `false`, strips all private `x` extensions (including
    /// `x["codemyriad.io"]` and `x["gocassini.com"]`) while preserving public attachments.
    /// Received non-OK opaque Zirmeto documents (states other than `.ok` and `.plainAudio`)
    /// cannot safely have untrusted metadata rewritten, so `includePrivateData: false`
    /// fails closed with `MeetingExportError.invalidSource` rather than copying them unchanged.
    public static func zirmeto(_ meeting: LibraryMeeting, assets: OpusAssets?,
                               temporaryRoot: URL = FileManager.default.temporaryDirectory,
                               timeZone: TimeZone = .current,
                               includePrivateData: Bool = true,
                               shouldCancel: () -> Bool = { false }) throws -> ExportArtifact {
        try zirmeto(meeting,assets:assets,temporaryRoot:temporaryRoot,timeZone:timeZone,includePrivateData:includePrivateData,shouldCancel:shouldCancel,afterRead:nil)
    }
    /// `afterRead` (tests): runs after each attempt has read the meeting, before its
    /// metadata is checked, with the attempt number.
    static func zirmeto(_ meeting: LibraryMeeting, assets: OpusAssets?, temporaryRoot: URL, timeZone: TimeZone,
                        includePrivateData: Bool = true,
                        shouldCancel: () -> Bool, exportTime: () -> Date = Date.init,
                        afterRead: ((Int) throws -> Void)?) throws -> ExportArtifact {
        guard meeting.state.lifecycle == .saved else { throw MeetingExportError.invalidSource }
        let artifact = try stage(in:temporaryRoot,filename:"meeting.opus")
        let directory = artifact.url.deletingLastPathComponent()
        let audio: Data, digest: AudioDigest, original: ZirmetoFile?, choice: AudioEncodeChoice?
        var dateTag: String?, originalTitle: String?, importedTranscript: [String:Any]?
        // A trusted original's own tags (DATE, ARTIST, …): a Zirmeto file's, or a plain Opus file's.
        var tagSource: ZirmetoFile?
        if meeting.state.origin == .received {
            guard meeting.audioFiles.count == 1, let url = meeting.audioFiles.first else { throw MeetingExportError.invalidSource }
            try regular(url)
            audio = try Data(contentsOf:url,options:.mappedIfSafe)
            try budget(bytes:Double(audio.count) * 2 + Double(256 << 20),directory:directory)
            let file = try ZirmetoReader.read(audio)
            // A non-OK Zirmeto document is an opaque original. Never replace its
            // identity, claims or transcripts with a fresh authenticated manifest.
            // D123: public-only export must strip `x`, which cannot be done safely
            // by rewriting an untrusted document, so fail closed before copying.
            if file.state != .ok && file.state != .plainAudio {
                if shouldCancel() {throw CancellationError()}
                guard includePrivateData else {throw MeetingExportError.invalidSource}
                guard FileManager.default.createFile(atPath:artifact.url.path,contents:audio,attributes:[.posixPermissions:0o600]) else {throw MeetingExportError.invalidSource}
                return artifact
            }
            guard case .success(let actual)? = file.audioDigest else { throw MeetingExportError.invalidSource }
            digest = actual; original = file.state == .ok ? file : nil; choice = nil
            tagSource = [.ok,.plainAudio].contains(file.state) ? file : nil
            importedTranscript = LibraryImport.importedTranscript(file)
            // #116 r4: a trusted file opened from outside the Library that carries our namespace
            // goes out byte-for-byte (nothing of it can change on Mac, and a rebuild could drop
            // its other transcripts under the same revision), once its namespace is one this app
            // can carry (D65) and its timestamps and mirror tags need no repair.
            let candidateExcludeLegacy = excludesLegacyImportTime(file:file,stored:nil)
            let candidateDate = candidateExcludeLegacy ? nil : file.tags?["DATE"]
            let candidateStartedAt = exportedStartedAt(meeting,original:file,excludeLegacyImportTime:candidateExcludeLegacy)
            let candidateUtc = exportedRecordedUtc(meeting,original:file,dateTag:candidateDate,excludeLegacyImportTime:candidateExcludeLegacy)
            let candidateCreated = createdAtUtc(meeting,original:file.manifest,dateTag:candidateDate,recordedUtc:candidateUtc,exportTime:exportTime)
            let candidateLocal = exportedRecordedLocal(meeting,original:file,excludeLegacyImportTime:candidateExcludeLegacy)
            let candidateMirror = MeetingTime.dateTag(startedAt:candidateStartedAt,recordedAtUtc:candidateUtc,createdAtUtc:candidateCreated.value,legacy:candidateDate)
            if includePrivateData, !LibraryScanner.isMeetingFolder(meeting.folder),
               timestampsMatchOriginal(file,created:candidateCreated,startedAt:candidateStartedAt,recordedUtc:candidateUtc,recordedLocal:candidateLocal,mirrorDate:candidateMirror,allowLegacyCreatedDate:!candidateExcludeLegacy),
               let namespace = file.manifest?.raw["x"]?[CodemyriadNamespace.key] {
                _ = try CodemyriadNamespace.validated(namespace)
                guard FileManager.default.createFile(atPath:artifact.url.path,contents:audio,attributes:[.posixPermissions:0o600]) else { throw MeetingExportError.invalidSource }
                let copied = try ZirmetoReader.read(contentsOf:artifact.url)
                guard copied.state == .ok, try copied.audioDigest?.get() == actual else { throw MeetingExportError.invalidSource }
                return artifact
            }
            // A plain Opus file (no manifest) is trusted on import too: its DATE and TITLE count.
            if file.state == .ok || file.state == .plainAudio {
                dateTag = file.tags?["DATE"]
                // Trimmed, blank skipped, as LibraryImport chooses the title.
                originalTitle = [file.manifest?.meeting.title,file.tags?["TITLE"]]
                    .compactMap { $0?.trimmingCharacters(in:.whitespacesAndNewlines) }.first { !$0.isEmpty }
            }
        } else {
            let inputs = try inputs(meeting)
            guard let assets else { throw MeetingExportError.invalidAssets }
            let selected = AudioEncodeChoice.choose(inputs.map(\.source))
            let bare = directory.appendingPathComponent("audio.opus")
            try encode(inputs:inputs,choice:selected,assets:assets,to:bare,shouldCancel:shouldCancel)
            audio = try Data(contentsOf:bare,options:.mappedIfSafe)
            digest = try OpusAudioDigest.compute(audio); original = nil; choice = selected
        }
        if shouldCancel() { throw CancellationError() }
        // D112: check legacy import-time exclusion before persistNamePrefix can write a new
        // import-time fallback prefix onto meeting.json during this export.
        let preExistingStored = try? CodemyriadNamespace.current(meeting)
        let excludeLegacy = excludesLegacyImportTime(file:original,stored:preExistingStored)
        // D55.1: the namePrefix is saved before the first export (our own namespace checks it
        // was; another writer's copy keeps its own prefix).
        let hasForeignNamespace = original?.manifest?.raw["x"]?[CodemyriadNamespace.key] != nil
        if includePrivateData {
            try? CodemyriadNamespace.persistNamePrefix(meeting,dateTag:excludeLegacy ? nil : dateTag,persistPrefix:!hasForeignNamespace,now:Date(),zone:timeZone)
        }
        // #116 r3: the words, speakers, title, notes and namespace all come from one read of
        // the meeting, never the caller's snapshot (Export may have opened before a Write down
        // finished). Every change to the words bumps meeting.json's revision, and the namespace
        // checks that revision (under the folder lock for another writer's copy): if it moved
        // since this read, the meeting is read again.
        var attempt = 0
        let tags: Data, items: [LibraryTranscriptItem]
        var carried = 0
        // One scanner: its cache keeps unchanged files (original.opus) cheap across attempts.
        let scanner = LibraryScanner(root:meeting.folder.deletingLastPathComponent())
        while true {
            if shouldCancel() { throw CancellationError() }
            // An external file (opened, not in the Library) has no metadata to read again.
            let reread = LibraryScanner.isMeetingFolder(meeting.folder)
                ? scanner.meeting(at:meeting.folder) : meeting
            guard let current = reread, current.state.lifecycle == .saved else { throw MeetingExportError.invalidSource }
            let complete = current.state.transcript == .done
            let words = complete ? current.writtenTranscriptItems : [] // D24: bodies keep their own ids
            // D53.2: body and descriptor carry the run's language, or "und" when unknown.
            let language = TranscriptLanguage.written(complete ? (current.transcriptLanguage ?? original?.defaultTranscript?.load.transcript?.language) : nil)
            // A portable reader can validate the payload without its index.
            struct Body: Encodable {
                let format = ZirmetoReader.wordsFormat
                let language: String
                let wordCount: Int
                let items: [LibraryTranscriptItem]
            }
            // A carried transcript already has a payload. Encode words only for a new default.
            func ownPayload() throws -> (Data, String, Int) {
                let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys,.withoutEscapingSlashes]
                let body = try encoder.encode(Body(language:language,wordCount:words.count,items:words))
                return (body,language,words.count)
            }
            do {
                try afterRead?(attempt)
                // #122 review: a received file's transcripts go out byte for byte while Mac hasn't
                // written it down; Mac's own words, once it has, become the default and every
                // original transcript stays beside them, unchanged. Nothing Mac doesn't model
                // (an item's attribution facts, a second transcript) is rebuilt or dropped.
                // Mac's words join the file only once its own Write down finished; while it is
                // queued, running or failed, Mac has no words and the originals go out as they are.
                let stored = try CodemyriadNamespace.current(current)
                let effectiveDateTag = excludeLegacy ? nil : dateTag
                let writtenOnMac = original != nil && CodemyriadNamespace.transcribedOnMac(stored,importedTranscript:importedTranscript)
                let mine = original == nil || (writtenOnMac && complete)
                let set = try PortableMeetingTags.transcripts(own:mine ? ownPayload() : nil,carried:original,shouldCancel:shouldCancel)
                let manifest = try self.manifest(current,digest:digest,original:original,choice:choice,dateTag:effectiveDateTag,originalTitle:originalTitle,
                                                 excludeLegacyImportTime:excludeLegacy,
                                                 timeZone:timeZone,importedTranscript:importedTranscript,transcripts:set,carriedOnly:!mine,
                                                 damaged:(original == nil || writtenOnMac) && current.state.transcript == .damaged,stored:stored,words:words,includePrivateData:includePrivateData,exportTime:exportTime)
                var carriedTags = tagSource.map { PortableMeetingTags.carriedTags($0,besides:set) } ?? []
                if excludeLegacy {
                    carriedTags.removeAll { $0.name.uppercased() == "DATE" }
                }
                tags = try PortableMeetingTags.make(manifest:manifest,transcripts:set,
                                                    carriedTags:carriedTags,shouldCancel:shouldCancel)
                items = mine ? words : []; carried = set.entries.count; break
            } catch is CodemyriadNamespace.MetadataChanged {
                attempt += 1
                guard attempt < 8 else { throw MeetingExportError.invalidSource }
            }
        }
        _ = try OpusStreamFile.rewrite(audio,tags:tags,to:artifact.url,shouldCancel:shouldCancel)
        let verified = try ZirmetoReader.read(contentsOf:artifact.url)
        guard verified.state == .ok, try verified.audioDigest?.get() == digest, verified.transcripts.count == carried,
              items.isEmpty || verified.defaultTranscript?.load.transcript?.items.count == items.count else { throw MeetingExportError.invalidSource }
        try? FileManager.default.removeItem(at:directory.appendingPathComponent("audio.opus"))
        return artifact
    }
    private static func encode(inputs: [PCMInput], choice: AudioEncodeChoice, assets: OpusAssets,
                               to url: URL, shouldCancel: () -> Bool) throws {
        let frames = inputs.map { $0.offsetFrames + $0.outputFrames }.max() ?? 0
        guard frames > 0 else { throw MeetingExportError.invalidSource }
        try budget(frames:frames,bitrate:choice.bitrateBps,directory:url.deletingLastPathComponent())
        let encoder = try OpusEncoder(assets:assets,choice:choice)
        let writer = try OpusPacketWriter(url:url,head:OpusPacketWriter.monoHead(preSkip:encoder.preSkip),tags:PortableMeetingTags.packet())
        var pending: [Float] = [], pendingAt = 0
        func emit(_ samples: [Float]) throws {
            pending.append(contentsOf:samples)
            while pending.count - pendingAt >= 960 {
                if shouldCancel() { throw CancellationError() }
                try writer.append(encoder.encode(Array(pending[pendingAt..<pendingAt + 960]))); pendingAt += 960
            }
            if pendingAt > 0 { pending.removeFirst(pendingAt); pendingAt = 0 }
        }
        try mix(inputs:inputs,shouldCancel:shouldCancel,emit:emit)
        try emit([Float](repeating:0,count:encoder.preSkip))
        if !pending.isEmpty { try emit([Float](repeating:0,count:960 - pending.count)) }
        try writer.finish(sampleCount:Int(frames))
    }
    /// Every track of an own meeting as the export mix reads it: placed (D55) and masked to the
    /// half-open ranges its source owns (D49/D33).
    static func inputs(_ meeting: LibraryMeeting) throws -> [PCMInput] {
        try meeting.audioTracks.map { try PCMInput($0,ownership:OthersOwnership(events:meeting.captureEvents)) }
    }
    /// The 48 kHz export mix before encoding: every input placed at its D55 frame (PCMInput),
    /// summed in 960-frame blocks and limited. `emit` receives the stream in order (shared test 9
    /// measures it there).
    static func mix(inputs: [PCMInput], shouldCancel: () -> Bool = { false }, emit: ([Float]) throws -> Void) throws {
        let frames = inputs.map { $0.offsetFrames + $0.outputFrames }.max() ?? 0
        var limiter = PeakLimiter(), position: Int64 = 0
        while position < frames {
            if shouldCancel() { throw CancellationError() }
            var block = [Float](repeating:0,count:Int(min(960,frames - position)))
            for input in inputs { try input.add(to:&block,position:position) }
            try emit(limiter.feed(block)); position += Int64(block.count)
        }
        try emit(limiter.finish())
    }
    private static func singleTag(_ tags: TagSet?, _ name: String, equals expected: String?) -> Bool {
        guard let tags else { return false }
        let matching = tags.comments.filter { $0.name.uppercased() == name }
        guard let expected else { return matching.isEmpty }
        return matching == [Comment(name:name,value:expected)]
    }
    private static func timestampsMatchOriginal(_ file: ZirmetoFile?, created: (value: String, exportTime: Bool),
                                                startedAt: String?, recordedUtc: String?, recordedLocal: String?, mirrorDate: String?,
                                                allowLegacyCreatedDate: Bool = false) -> Bool {
        guard let file, file.state == .ok, let rawMeeting = file.manifest?.raw["meeting"] else { return false }
        let dateMatches: Bool
        if let mirrorDate {
            dateMatches = singleTag(file.tags,"DATE",equals:mirrorDate)
        } else {
            dateMatches = singleTag(file.tags,"DATE",equals:nil)
                || (allowLegacyCreatedDate && singleTag(file.tags,"DATE",equals:created.value))
        }
        return !created.exportTime
            && rawMeeting["createdAtUtc"] == .string(created.value)
            && rawMeeting["startedAt"] == startedAt.map(JSON.string)
            && rawMeeting["recordedAtUtc"] == recordedUtc.map(JSON.string)
            && rawMeeting["recordedAtLocal"] == recordedLocal.map(JSON.string)
            && singleTag(file.tags,"CASSINI_CREATED_AT",equals:created.value)
            && singleTag(file.tags,"CASSINI_RECORDED_AT_UTC",equals:recordedUtc)
            && singleTag(file.tags,"CASSINI_RECORDED_AT_LOCAL",equals:recordedLocal)
            && dateMatches
    }
    private static func excludesLegacyImportTime(file: ZirmetoFile?, stored: JSON?) -> Bool {
        stored?["namePrefixSource"]?.string == "import-time"
            || file?.manifest?.raw["x"]?[CodemyriadNamespace.key]?["namePrefixSource"]?.string == "import-time"
    }
    private static func exportedStartedAt(_ meeting: LibraryMeeting, original file: ZirmetoFile?, excludeLegacyImportTime: Bool) -> String? {
        if let userStartedAt = meeting.userStartedAt, MeetingTime.isValidStartedAt(userStartedAt) {
            return userStartedAt
        }
        if let embeddedUserStartedAt = file?.userStartedAt {
            return embeddedUserStartedAt
        }
        if !excludeLegacyImportTime, let originalStartedAt = file?.manifest?.meeting.startedAt, MeetingTime.isValidStartedAt(originalStartedAt) {
            return originalStartedAt
        }
        return nil
    }
    private static func exportedRecordedUtc(_ meeting: LibraryMeeting, original file: ZirmetoFile?, dateTag: String?, excludeLegacyImportTime: Bool) -> String? {
        if let userStartedAt = meeting.userStartedAt, let utc = MeetingTime.canonicalUTC(userStartedAt) {
            return utc
        }
        if let embeddedUserStartedAt = file?.userStartedAt, let utc = MeetingTime.canonicalUTC(embeddedUserStartedAt) {
            return utc
        }
        if meeting.state.origin == .own { return meeting.start.map(MeetingTime.utcString) }
        if let original = file?.manifest {
            var utc = original.meeting.recordedAtUtc.flatMap(MeetingTime.normalizedUTC)
            // Repairing an invalid creation stamp must not make a known DATE
            // equal the replacement creation stamp and erase the recording time.
            if !excludeLegacyImportTime, utc == nil, MeetingTime.canonicalUTC(original.meeting.createdAtUtc) == nil,
               let known = file?.meetingTime(excludeLegacyImportTime: false), known.source == .date {
                utc = MeetingTime.canonicalUTC(known.value)
            }
            return utc
        }
        if excludeLegacyImportTime { return nil }
        return dateTag.flatMap(utcForLegacyDATE)
    }
    private static func exportedRecordedLocal(_ meeting: LibraryMeeting, original file: ZirmetoFile?, excludeLegacyImportTime: Bool) -> String? {
        if let userStartedAt = meeting.userStartedAt, let local = MeetingTime.localLabel(ofStartedAt: userStartedAt) {
            return local
        }
        if let embeddedUserStartedAt = file?.userStartedAt, let local = MeetingTime.localLabel(ofStartedAt: embeddedUserStartedAt) {
            return local
        }
        if meeting.state.origin == .own, let start = meeting.start,
           let offset = meeting.recordingUtcOffsetMinutes, let siteZone = TimeZone(secondsFromGMT:offset * 60) {
            let local = DateFormatter(); local.locale = Locale(identifier:"en_US_POSIX")
            local.calendar = Calendar(identifier:.gregorian); local.timeZone = siteZone
            local.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
            let second = Date(timeIntervalSince1970:start.timeIntervalSince1970.rounded(.down))
            return local.string(from:second)
        }
        if !excludeLegacyImportTime, let recorded = file?.manifest?.meeting.recordedAtLocal, validLocalRecordingLabel(recorded) {
            // The original label belongs to the recording site. An offset or fraction
            // is invalid in v1; discard it rather than inventing a replacement label.
            return recorded
        }
        return nil
    }
    private static func manifest(_ meeting: LibraryMeeting, digest: AudioDigest, original file: ZirmetoFile?, choice: AudioEncodeChoice?,
                                 dateTag: String?, originalTitle: String?, excludeLegacyImportTime: Bool, timeZone: TimeZone,
                                 importedTranscript: [String:Any]?, transcripts: PortableTranscripts, carriedOnly: Bool,
                                 damaged: Bool, stored: JSON?, words: [LibraryTranscriptItem], includePrivateData: Bool, exportTime: () -> Date) throws -> JSON {
        // D65: the file's creation time and DATE, decided before any revision is (#133 review): a
        // revision always covers them. Only an export-time fallback stays out of the comparison.
        let startedAt = exportedStartedAt(meeting,original:file,excludeLegacyImportTime:excludeLegacyImportTime)
        let recordedUtc = exportedRecordedUtc(meeting,original:file,dateTag:dateTag,excludeLegacyImportTime:excludeLegacyImportTime)
        let created = createdAtUtc(meeting,original:file?.manifest,dateTag:dateTag,recordedUtc:recordedUtc,exportTime:exportTime)
        let recordedLocal = exportedRecordedLocal(meeting,original:file,excludeLegacyImportTime:excludeLegacyImportTime)
        let mirrorDate = MeetingTime.dateTag(startedAt:startedAt,recordedAtUtc:recordedUtc,createdAtUtc:created.value,legacy:dateTag)
        let revisionDate = created.exportTime ? "" : (mirrorDate ?? "")
        let dated = [created.exportTime ? "" : created.value,revisionDate,startedAt ?? "",recordedUtc ?? "",recordedLocal ?? ""].joined(separator:"\u{0}")
        let timestampsUnchanged = timestampsMatchOriginal(file,created:created,startedAt:startedAt,recordedUtc:recordedUtc,recordedLocal:recordedLocal,mirrorDate:mirrorDate)
        // `damaged`: Mac's own words (a recording's, or a received file's Write down) were read as
        // damaged; a received file's originals go out as they came, whatever Mac read of them.
        let original = file?.manifest
        var extensions = original?.raw["x"] ?? .object([])
        var owned = extensions[ZirmetoReader.notesNamespace] ?? .object([])
        // D13, Q13: note objects in order, unknown members kept; absent means []. Another
        // writer's schema-1 copy (D55.1) takes the user's changes on Mac, with its revision and
        // the notes decided together under the folder lock; a Library meeting without one gets
        // our own copy (`make`), from the same read of meeting.json, and only from a real one.
        // A copy `merged` declines (an unknown schema or unusable revision), and any file opened
        // from outside the Library whose timestamps need no repair, stay unchanged.
        let originalNotes = includePrivateData ? extensions[ZirmetoReader.notesNamespace]?["notes"] : nil
        let foreign = includePrivateData ? extensions[CodemyriadNamespace.key] : nil
        // `stored` is meeting.json as this attempt read it (checked against the snapshot), for
        // every path: the notes, our own namespace, the untitled title and the speaker names.
        var notes: JSON?, namespace: JSON?, mergedCopy = false, own = false
        // D65: a namespace schema this app doesn't know is refused, never shipped next to
        // content its revision doesn't describe (also for a file opened from outside).
        let manifestSpeakerLabels = Dictionary(
            (original?.speakers ?? []).map { ($0.id, $0.label) },
            uniquingKeysWith: { first, _ in first }
        )
        let baseRevision = try foreign.map(CodemyriadNamespace.validated)
        if !includePrivateData {
            // Public-only export strips all private `x` namespaces (D123 / MAPPING.md).
            extensions = .object([])
            owned = .object([])
        } else if !LibraryScanner.isMeetingFolder(meeting.folder) {
            notes = originalNotes
            if let foreign, let baseRevision, !(carriedOnly && timestampsUnchanged) {
                guard !created.exportTime else { throw MeetingExportError.invalidSource }
                guard baseRevision < CodemyriadNamespace.maxRevision else { throw MeetingExportError.newerFormat }
                namespace = try foreign.setting("revision",to:.number(String(baseRevision + 1)))
            }
        } else if let foreign {
            let merged = try CodemyriadNamespace.merged(foreign,with:meeting,originalNotes:originalNotes,importedTranscript:importedTranscript,
                                                        manifestSpeakerLabels:manifestSpeakerLabels,
                                                        body:transcripts.digest + "\u{0}" + dated,bodyMatchesOriginal:carriedOnly && timestampsUnchanged,damaged:damaged)
            notes = merged.notes; namespace = merged.namespace; mergedCopy = true
        } else {
            let local = CodemyriadNamespace.localNotes(stored)
                ?? (meeting.notes.isEmpty ? nil : .array(meeting.notes.map { .object([("atMs",.number(String($0.atMs))),("text",.string($0.text))]) }))
            notes = CodemyriadNamespace.exportNotes(local:local,original:originalNotes).notes
            // Metadata Mac may not rewrite (unsupported or invalid) can't keep the baseline that
            // pins a revision to one content (words read from transcript.json, a namePrefix or
            // untitled title chosen per export), so it gets no namespace of ours (D65).
            // A namePrefix that could not be saved would be chosen again by each export, so one
            // revision could carry different names: an app-owned folder that can't be written
            // refuses (D65), and a read-only Library gets no namespace of ours instead. The same
            // for the untitled fallback (Q6b).
            let unsaved = stored.map { !($0["namePrefix"]?.string.map(LibraryNames.isPrefix) ?? false) || (meeting.titleIsUntitled && CodemyriadNamespace.untitled($0) == nil) } ?? false
            if unsaved, foreign == nil, !meeting.metadataReadOnly, !meeting.issues.contains(.invalidMetadata), CodemyriadNamespace.libraryWritable(meeting) {
                throw MeetingExportError.libraryFolderNotWritable
            }
            if foreign == nil, !unsaved, let stored, !meeting.metadataReadOnly, !meeting.issues.contains(.invalidMetadata) {
                namespace = try CodemyriadNamespace.make(meeting,stored:stored,dateTag:dateTag,originalTitle:originalTitle,manifestSpeakerLabels:manifestSpeakerLabels,now:Date(),zone:timeZone)
                    .map { try CodemyriadNamespace.marking($0,damaged:damaged) }
                own = namespace != nil
            }
        }
        // The displayed title (MAPPING: meeting.title, then automaticTitle): for another
        // writer's copy, the one its namespace implies, so a cleared title matches it.
        let implied = mergedCopy ? [namespace?["meeting"]?["title"]?.string,namespace?["automaticTitle"]?.string]
            .compactMap { $0?.trimmingCharacters(in:.whitespacesAndNewlines) }.first { !$0.isEmpty } : nil
        // D65 (Q6b): without a title, the untitled fallback in the language of the first export,
        // so a later language change never changes the title under the same revision.
        let untitled = meeting.titleIsUntitled ? CodemyriadNamespace.untitled(stored) : nil
        guard let title = implied ?? untitled ?? meeting.exportTitle ?? meeting.title, !title.isEmpty else { throw MeetingExportError.invalidSource }
        let audio: JSON = .object([("container",.string("ogg")),("codec",.string("opus")),("sampleRate",.number("48000")),
            ("channels",.number(String(digest.channels))),("sampleCount",.number(String(digest.sampleCount))),("durationMs",.number(String(digest.durationMs)))])
        let integrity: JSON = .object([("matchPolicy",.string("exact-opus-audio-v1")),("opusAudioSha256",.string(digest.sha256)),
            ("sampleRate",.number("48000")),("channels",.number(String(digest.channels))),("sampleCount",.number(String(digest.sampleCount))),("durationMs",.number(String(digest.durationMs)))])
        var info: JSON = .object([("id",.string(original?.meeting.id ?? "mtg_" + digest.sha256)),("title",.string(title)),
            ("createdAtUtc",.string(created.value)),("durationMs",.number(String(digest.durationMs)))])
        if let startedAt { info = try info.setting("startedAt",to:.string(startedAt)) }
        if let recordedUtc { info = try info.setting("recordedAtUtc",to:.string(recordedUtc)) }
        if let recordedLocal { info = try info.setting("recordedAtLocal",to:.string(recordedLocal)) }
        // Q2: one entry per speaker id the exported words use (none while they aren't exported).
        // MAPPING Q2 with speakerMerges (D24): the ids are the words' own, in first-speaking
        // order, and each label is the name of the speaker it resolves to, so merged ids share it.
        var used: [String] = []
        for word in words.enumerated().sorted(by:{ $0.element.startMs == $1.element.startMs ? $0.offset < $1.offset : $0.element.startMs < $1.element.startMs }).map(\.element) where !used.contains(word.speaker) { used.append(word.speaker) }
        let resolvedID = { (id: String) in meeting.mergedInto[id] ?? id }
        let shown = { (id: String) in meeting.speakers.first { $0.id == resolvedID(id) }?.displayName }
        let projected = used.compactMap { id in shown(id).map { (id:id,label:$0) } }
        var speakers: JSON = .array(projected.map { .object([("id",.string($0.id)),("label",.string($0.label))]) })
        // #122 review (MAPPING §6): a received file's speaker entries describe the transcripts it
        // carries, so they stay with their unknown members; Mac's name for one replaces its label,
        // and the speakers of Mac's own words follow.
        if let theirs = original?.raw["speakers"]?.array {
            var merged = theirs
            // A name the user gave on Mac (meeting.json), and Mac's label for a speaker of
            // Mac's own words, replace the original label; nothing else changes.
            let named = Dictionary((stored?["speakers"]?.array ?? []).compactMap { entry -> (String,String)? in
                guard entry["provenance"]?.string == "user", let id = entry["id"]?.string, let name = entry["name"]?.string else { return nil }
                return (id,name)
            },uniquingKeysWith:{ first,_ in first })
            // A name the user cleared on Mac (#122 r3): the speaker reads as unnamed, labelled as
            // the catalog's unnamed speaker numbered by its place in this list, as the namespace says.
            let cleared = Set((stored?["speakers"]?.array ?? []).compactMap { entry -> String? in
                entry["nameCleared"] == .bool(true) && entry["name"]?.string == nil ? entry["id"]?.string : nil
            })
            let listedIDs = theirs.map { $0["id"]?.string }
            let originalLabels = Dictionary(theirs.compactMap { entry -> (String, String)? in
                guard let id = entry["id"]?.string, let label = entry["label"]?.string else { return nil }
                return (id, label)
            }, uniquingKeysWith: { first, _ in first })
            let embeddedMerges = (LibraryImport.importedSpeakerMerges(original?.raw["x"]?[CodemyriadNamespace.key]) ?? []).compactMap { entry -> SpeakerMerges.Entry? in
                guard let from = entry["from"] as? String, let into = entry["into"] as? String else { return nil }
                return SpeakerMerges.Entry(from: from, into: into)
            }
            let originalKnown = Set(theirs.compactMap { $0["id"]?.string })
                .union(embeddedMerges.flatMap { [$0.from, $0.into] })
            let originalMergedInto = SpeakerMerges.resolve(embeddedMerges, known: originalKnown)
            for (index,entry) in merged.enumerated() {
                guard let id = entry["id"]?.string else { continue }
                // A merged-away id takes its target's name; a cleared target is numbered by its own place.
                let target = resolvedID(id), place = target == id ? index : (listedIDs.firstIndex(of:target) ?? index)
                let unnamed = cleared.contains(target)
                    ? (meeting.speakers.first { $0.id == target }?.label
                        ?? LibraryLocalization.shared.text("common.speaker.unnamed",["n":String(place + 1)]))
                    : nil
                let mergeChanged = originalMergedInto[id] != meeting.mergedInto[id]
                let targetWasMerged = originalMergedInto[target] != nil
                let projectedLabel: String?
                if !carriedOnly {
                    projectedLabel = projected.first { $0.id == id }?.label
                } else if target != id {
                    // Q2: a merged source id takes its target's public label even when the target was not renamed locally.
                    projectedLabel = (targetWasMerged ? nil : originalLabels[target]) ?? shown(id)
                } else if mergeChanged {
                    // Q2: a speaker restored by undoing an imported merge must be reprojected from its restored identity
                    // rather than keeping the former merge target's public label from the original manifest.
                    projectedLabel = shown(id)
                } else {
                    projectedLabel = nil
                }
                let label = named[target] ?? unnamed ?? projectedLabel
                guard let label, entry["label"]?.string != label else { continue }
                merged[index] = try entry.setting("label",to:.string(label))
            }
            // The speakers of Mac's own words follow; carried words keep the original list.
            if !carriedOnly {
                let listed = Set(theirs.compactMap { $0["id"]?.string })
                merged += projected.filter { !listed.contains($0.id) }.map { .object([("id",.string($0.id)),("label",.string($0.label))]) }
            }
            speakers = .array(merged)
        }
        // The original meeting's members Mac doesn't write stay (Mac's own facts win).
        for (name,value) in original?.raw["meeting"]?.object ?? [] where info[name] == nil && !["startedAt","recordedAtLocal","recordedAtUtc"].contains(name) {
            info = try info.setting(name,to:value)
        }
        var root: JSON = .object([("kind",.string(ZirmetoReader.manifestKind)),("version",.number("1")),("profile",.string("ogg-opus")),
            ("meeting",info),("audio",audio),("integrity",integrity),("speakers",speakers)])
        // ... and so do its top-level members Mac doesn't write (provenance, attachments, any
        // member a later format adds). The transcripts are carried separately, payloads and all.
        // Provenance describes the default transcript's words: once Mac's words are the default,
        // the original's no longer applies.
        for (name,value) in original?.raw.object ?? [] where root[name] == nil && !["transcripts","x","audioEncode"].contains(name) && (carriedOnly || name != "provenance") {
            root = try root.setting(name,to:value)
        }
        // The same audio: its members Mac doesn't write stay beside the measured facts.
        if let theirs = original?.raw["audio"]?.object {
            var merged = root["audio"]!
            for (name,value) in theirs where merged[name] == nil { merged = try merged.setting(name,to:value) }
            root = try root.setting("audio",to:merged)
        }
        if let choice { root = try root.setting("audioEncode",to:JSONParser.parse(JSONEncoder().encode(choice))) }
        else if let recorded = original?.raw["audioEncode"] { root = try root.setting("audioEncode",to:recorded) }
        if includePrivateData {
            if meeting.state.origin == .own, meeting.audioTracks.contains(where:{ $0.frameCount != 0 && $0.startOffsetMs == nil }) {
                owned = try owned.setting("recovery",to:.object([("offsetsAssumedZero",.bool(true))]))
            }
            if notes != nil || owned.object != nil {
                owned = try owned.setting("notes",to:notes)
                extensions = try extensions.setting(ZirmetoReader.notesNamespace,to:owned.object?.isEmpty == true ? nil : owned)
            }
            if let namespace { extensions = try extensions.setting(CodemyriadNamespace.key,to:namespace) }
            if extensions.object?.isEmpty != true { root = try root.setting("x",to:extensions) }
        }
        if own, var namespace {
            // #116 r4: the revision this content takes. The digest covers everything the file
            // carries except the export stamp and the revision itself.
            var content = created.exportTime ? try root.setting("meeting",to:root["meeting"]!.setting("createdAtUtc",to:nil)) : root
            content = try content.setting("x",to:extensions.setting(CodemyriadNamespace.key,to:namespace.setting("revision",to:nil)))
            var data = try content.encoded(); data.append(0); data.append(Data(transcripts.digest.utf8)); data.append(0); data.append(Data(revisionDate.utf8))
            do {
                let revision = try CodemyriadNamespace.ownRevision(meeting,digest:SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined())
                namespace = try namespace.setting("revision",to:.number(String(revision)))
                root = try root.setting("x",to:extensions.setting(CodemyriadNamespace.key,to:namespace))
            } catch MeetingExportError.libraryFolderNotWritable where !CodemyriadNamespace.libraryWritable(meeting) {
                // A read-only Library: no baseline, so no namespace of ours.
                let without = try extensions.setting(CodemyriadNamespace.key,to:nil)
                root = try root.setting("x",to:without.object?.isEmpty == false ? without : nil)
            }
        }
        return root
    }
    /// D65 (MAPPING): the meeting's own creation time, never the export time when it is known.
    /// A received Zirmeto file keeps its manifest's; any other received file takes its trusted
    /// DATE tag, else its import time; a Mac recording takes its recording start. Only a
    /// recording whose start is lost (no session.json) falls back to the export time.
    /// `exportTime`: the fallback for a recording whose start is lost (the only time known).
    private static func createdAtUtc(_ meeting: LibraryMeeting, original: Manifest?, dateTag: String?,
                                     recordedUtc: String? = nil,
                                     exportTime: () -> Date) -> (value: String, exportTime: Bool) {
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime,.withFractionalSeconds]
        if meeting.state.origin == .received {
            if let kept = original.flatMap({MeetingTime.canonicalUTC($0.meeting.createdAtUtc)}) { return (kept,false) }
            // The shared DATE rules (LibraryNames): an unknown or out-of-range offset names no instant.
            if let tag = dateTag, LibraryNames.dateTagInstant(tag) != nil,
               let utc=utcForLegacyDATE(tag) { return (utc,false) }
            if let imported = meeting.received?.importedAtMs { return (iso.string(from:Date(timeIntervalSince1970:Double(imported) / 1000)),false) }
            if let recordedUtc { return (recordedUtc,false) }
        } else if let start = meeting.start { return (iso.string(from:start),false) }
        return (iso.string(from:exportTime()),true)
    }
    /// Keep the legacy producer's minimum millisecond form without rounding
    /// away any additional precision supplied by DATE.
    private static func utcForLegacyDATE(_ value:String) -> String? {
        guard let utc=MeetingTime.canonicalUTC(value) else {return nil}
        let length=utc.utf8.count
        if length==20 {return String(utc.dropLast())+".000Z"}
        let digits=length-21
        return digits<3 ? String(utc.dropLast())+String(repeating:"0",count:3-digits)+"Z" : utc
    }
    private static func validLocalRecordingLabel(_ label: String) -> Bool {
        // Exact v1 schema shape. The length check also rejects a terminal newline,
        // which a regex '$' alone may accept. Readers remain lenient for older files.
        MeetingTime.isValidLocalLabel(label)
    }
    /// D95: DATE is the same UTC string as recordedAtUtc, including its precision.
    static func dateTag(_ start: Date?, zone: TimeZone) -> String? {
        guard let start else { return nil }
        return MeetingTime.utcString(start)
    }
    private static func regular(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path,&info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw MeetingExportError.invalidSource }
    }
    private static func stage(in root: URL, filename: String) throws -> ExportArtifact {
        let directory = root.appendingPathComponent("ZirmetoExport-\(getpid())-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        return .init(directory:directory,filename:filename)
    }
    private static func budget(frames: Int64, bitrate: Int, directory: URL) throws {
        let estimate = Double(frames) / 48000 * Double(bitrate) / 8 * 3 + Double(256 << 20)
        try budget(bytes:estimate,directory:directory)
    }
    private static func budget(bytes estimate: Double, directory: URL) throws {
        let info = try FileManager.default.attributesOfFileSystem(forPath:directory.path)
        let free = (info[.systemFreeSize] as? NSNumber)?.doubleValue ?? 0
        let total = (info[.systemSize] as? NSNumber)?.doubleValue ?? 0
        let reserve = max(Double(1 << 30),total / 50)
        guard estimate < free - reserve else { throw POSIXError(.ENOSPC) }
    }
}
