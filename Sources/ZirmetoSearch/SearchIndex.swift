// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit
import Darwin
import SQLite3
import ZirmetoLibrary
import ZirmetoKit

public enum SearchDate: Sendable, CaseIterable { case any, today, week, month, year
    public func contains(meetingTime: MeetingTime?, now: Date, timeZone: TimeZone) -> Bool {
        guard self != .any else { return true }
        guard let meetingTime else { return false }
        if let instant = meetingTime.instant { return contains(instant,now:now,timeZone:timeZone) }
        guard let components = meetingTime.localComponents, let civilDate = components.date else { return false }
        var viewer = Calendar(identifier:.gregorian); viewer.timeZone = timeZone
        var civil = Calendar(identifier:.gregorian); civil.timeZone = TimeZone(secondsFromGMT:0)!
        let today = civil.date(from:viewer.dateComponents([.year,.month,.day,.hour,.minute,.second],from:now))!
        return contains(civilDate,now:today,timeZone:civil.timeZone)
    }
    public func contains(_ date: Date?, now: Date, timeZone: TimeZone) -> Bool {
        guard self != .any else { return true }; guard let date else { return false }
        var calendar = Calendar(identifier:.gregorian); calendar.timeZone = timeZone
        guard let day = calendar.dateInterval(of:.day,for:now),
              let firstDay = calendar.date(byAdding:.day,value:self == .month ? -29 : self == .week ? -6 : 0,to:now) else { return false }
        if self == .year {
            guard let year = calendar.dateInterval(of:.year,for:now) else { return false }
            return date >= year.start && date < day.end
        }
        // A day may begin at 01:00. Adding days to that boundary leaks an hour
        // into tomorrow and drops an hour from an earlier day's range.
        return date >= calendar.startOfDay(for:firstDay) && date < day.end
    }
}
public struct SearchFilter: Sendable {
    public var speaker: String?
    public var date: SearchDate
    public var own: Bool
    /// nil means all meetings; an empty set means no starred meetings.
    public var starredKeys: Set<String>?
    public init(speaker: String? = nil, date: SearchDate = .any, own: Bool = false, starredKeys: Set<String>? = nil) { self.speaker = speaker; self.date = date; self.own = own; self.starredKeys = starredKeys }
}
public struct SearchSpan: Sendable, Equatable { public let start: Int; public let length: Int }
public struct SearchHit: Sendable, Identifiable {
    public let meetingKey: String
    public let turn: Int
    public let positionMs: Int64
    public let speaker: String
    public let text: String
    /// UTF16 positions in the inline paragraph text, including all matches.
    public let spans: [SearchSpan]
    public let occurrence: Int
    /// The hit's turn and its neighbours (index, turn), from the index's prepared turns, so the
    /// context view never prepares a transcript on the main actor (#118 review).
    public var context: [(index: Int, turn: MeetingPresentation.Turn)] = []
    public var contextText: [Int:String] = [:]
    /// A cropped context always introduces its first speaker, even mid-monologue.
    public func showsSpeakerHeader(at index: Int) -> Bool {
        guard let row = context.first(where:{ $0.index == index }) else { return false }
        return !row.turn.continuation || index == context.first?.index
    }
    public var id: String { meetingKey + ":\(turn):\(occurrence)" }
    public var excerpt: (text: String, spans: [SearchSpan]) {
        guard let selected = spans.dropFirst(occurrence).first,
              let range = Range(NSRange(location:selected.start,length:selected.length),in:text) else { return (text,[]) }
        let lower = text.index(range.lowerBound,offsetBy:-70,limitedBy:text.startIndex) ?? text.startIndex
        let upper = text.index(range.upperBound,offsetBy:100,limitedBy:text.endIndex) ?? text.endIndex
        let prefix = lower == text.startIndex ? "" : "…", suffix = upper == text.endIndex ? "" : "…"
        let skipped = text[..<lower].utf16.count
        let clipped = String(text[lower..<upper])
        let kept = clipped.utf16.count
        let highlights = spans.compactMap { span -> SearchSpan? in
            let a = max(span.start,skipped), b = min(span.start + span.length,skipped + kept)
            return b > a ? .init(start:a - skipped + prefix.utf16.count,length:b - a) : nil
        }
        return (prefix + clipped + suffix,highlights)
    }
}

/// The only writer is this actor. The cache is derived from read-only scanner
/// snapshots; no session file is ever opened for writing by Search.
public actor SearchIndex {
    private let database: SearchDatabase
    private let semantic: SemanticPassageIndex
    private let hasDenseEmbedder: Bool
    private var meetings: [String:LibraryMeeting] = [:]
    private var fingerprints: [String:Data] = [:]
    private var turns: [String:[MeetingPresentation.Turn]] = [:]
    private var prose: [String:[MeetingPresentation.Prose]] = [:]
    private struct SpokenRow {
        let visibleIndex: Int
        let speaker: String
        let seeks: [MeetingPresentation.Prose.Seek]
        let ranges: [Range<Int>]
    }
    private var spoken: [String:[SpokenRow]] = [:]
    private var wordToVisibleTurn: [String:[Int:Int]] = [:]
    public init(cache: URL, embedder: (any TextEmbedder)? = nil, coordinator: SemanticIndexCoordinator = .shared) throws {
        database = try SearchDatabase(cache:cache)
        semantic = try SemanticPassageIndex(cache:cache, embedder:embedder, coordinator:coordinator)
        hasDenseEmbedder = embedder != nil
    }
    public static func names(_ meetings: [LibraryMeeting]) -> [String] {
        var names: [String:String] = [:]
        for speaker in meetings.flatMap(\.speakers) where speaker.provenance != .unnamed && !speaker.background {
            guard let name = speaker.name, !name.isEmpty else { continue }
            let key = name.folding(options:[.caseInsensitive],locale:Locale(identifier:"en_GB"))
            if names[key] == nil { names[key] = name }
        }
        return names.values.sorted { $0.compare($1,options:[.caseInsensitive,.numeric],locale:Locale(identifier:"en_GB")) == .orderedAscending }
    }
    public func shutdown() async { await semantic.shutdown() }
    public func stopDenseIndexing() async { await semantic.stopDenseIndexing() }

    /// Let the UI show lexical results immediately, then refresh when dense rows are published.
    public func waitForDenseIndexing() async { await semantic.waitForDenseIndexing() }
    public func replace(_ snapshot: [LibraryMeeting], visibleKeys: Set<String>? = nil, embedSynchronously: Bool = false) async throws {
        await semantic.attachCoordinator()
        let incoming = Dictionary(uniqueKeysWithValues:snapshot.map { ($0.libraryKey,$0) })
        try database.execute("BEGIN IMMEDIATE")
        do {
            for removed in Set(meetings.keys).subtracting(incoming.keys) { try database.remove(removed) }
            var nextFingerprints: [String:Data] = [:], nextTurns: [String:[MeetingPresentation.Turn]] = [:], nextProse: [String:[MeetingPresentation.Prose]] = [:]
            var nextSpoken: [String:[SpokenRow]] = [:], nextWordToVisibleTurn: [String:[Int:Int]] = [:]
            for meeting in snapshot {
                // D63 #2: the turns also follow the speakers' gap ranges, so they are in the fingerprint.
                // D112 (L-86): background speaker flags also affect what is indexed, so include them.
                let gaps = meeting.speakerGaps
                let ranges = gaps.keys.sorted().map { key in [key] + gaps[key]!.map { "\($0.lowerBound)-\($0.upperBound)" } }
                let backgroundIDs = meeting.backgroundSpeakerIDs
                let hash = Data(SHA256.hash(data:try JSONEncoder().encode(meeting.transcriptItems) + JSONEncoder().encode(ranges) + JSONEncoder().encode(meeting.speakers.map(\.displayName)) + JSONEncoder().encode(meeting.speakers.map(\.background)) + JSONEncoder().encode(meeting.wordEndsBoundedByAudio)))
                nextFingerprints[meeting.libraryKey] = hash
                if fingerprints[meeting.libraryKey] == hash { nextTurns[meeting.libraryKey] = turns[meeting.libraryKey]; nextProse[meeting.libraryKey] = prose[meeting.libraryKey]; nextSpoken[meeting.libraryKey] = spoken[meeting.libraryKey]; nextWordToVisibleTurn[meeting.libraryKey] = wordToVisibleTurn[meeting.libraryKey]; continue }
                let all = MeetingPresentation.turns(meeting.transcriptItems,gaps:gaps,endsBoundedByAudio:meeting.wordEndsBoundedByAudio)
                let grouped = MeetingPresentation.foregroundTurns(in:all,background:backgroundIDs)
                let names = Dictionary(uniqueKeysWithValues:meeting.speakers.map { ($0.id,$0.displayName) })
                let text = grouped.map { MeetingPresentation.prose($0,in:all,names:names,excluding:backgroundIDs) }
                try database.remove(meeting.libraryKey)
                var rows: [SpokenRow] = []
                var wordMap: [Int:Int] = [:]
                wordMap.reserveCapacity(meeting.transcriptItems.count)
                for (index,turn) in grouped.enumerated() {
                    for source in [turn] + turn.asides.map({ all[$0.turn] }) where !backgroundIDs.contains(source.speaker) {
                        for wordIndex in source.wordIndices {
                            wordMap[wordIndex] = index
                        }
                        // Labels and other speakers never interrupt a speaker's spoken phrase.
                        let seeks = text[index].seeks.filter { $0.turnID == source.id }
                        var indexedText = ""
                        var ranges: [Range<Int>] = []
                        ranges.reserveCapacity(seeks.count)
                        var offset = 0
                        for (i,seek) in seeks.enumerated() {
                            if i > 0 {
                                let separator = TranscriptText.wordSeparator(between:seeks[i - 1].item.text,and:seek.item.text)
                                indexedText += separator
                                offset += separator.utf16.count
                            }
                            let length = seek.item.text.utf16.count
                            indexedText += seek.item.text
                            ranges.append(offset..<(offset + length))
                            offset += length
                        }
                        try database.insert(text:indexedText,meeting:meeting.libraryKey,turn:rows.count)
                        rows.append(.init(visibleIndex:index,speaker:source.speaker,seeks:seeks,ranges:ranges))
                    }
                }
                nextSpoken[meeting.libraryKey] = rows
                nextTurns[meeting.libraryKey] = grouped
                nextProse[meeting.libraryKey] = text
                nextWordToVisibleTurn[meeting.libraryKey] = wordMap
            }
            try database.execute("COMMIT")
            fingerprints = nextFingerprints; turns = nextTurns; prose = nextProse; spoken = nextSpoken; wordToVisibleTurn = nextWordToVisibleTurn; meetings = incoming
        } catch { try? database.execute("ROLLBACK"); throw error }
        try await semantic.replace(snapshot, visibleKeys: visibleKeys, embedSynchronously: embedSynchronously)
    }
    /// D119 `search_passages(query, speaker?, date_from?, date_to?, recording_id?)` query API
    /// backing the Search UI and future edge LLM semantic-search tool.
    public func searchPassages(
        query: String,
        speaker: PassageSpeakerFilter? = nil,
        dateFrom: String? = nil,
        dateTo: String? = nil,
        recordingID: String? = nil,
        limit: Int? = nil,
        timeZone: TimeZone = .current
    ) async throws -> [PassageSearchResult] {
        try await semantic.searchPassages(
            query: query,
            speaker: speaker,
            dateFrom: dateFrom,
            dateTo: dateTo,
            recordingID: recordingID,
            limit: limit,
            timeZone: timeZone
        )
    }
    public func search(_ query: String, filter: SearchFilter = .init(), now: Date = Date(), timeZone: TimeZone = .current) async throws -> [SearchHit] {
        let lexicalHits = try searchLexical(query, filter: filter, now: now, timeZone: timeZone)
        guard hasDenseEmbedder else { return lexicalHits }
        let passages = try await semantic.searchPassages(query: query, timeZone: timeZone)
        guard !passages.isEmpty else { return lexicalHits }

        var hitsByKeyTurn: [String: [SearchHit]] = [:]
        for hit in lexicalHits {
            hitsByKeyTurn["\(hit.meetingKey):\(hit.turn)", default: []].append(hit)
        }

        var combined: [SearchHit] = []
        var emittedTurnKeys: Set<String> = []
        for passage in passages {
            guard filter.starredKeys?.contains(passage.recordingID) != false,
                  let meeting = meetings[passage.recordingID],
                  !filter.own || meeting.state.origin == .own,
                  filter.date.contains(meetingTime: meeting.meetingTime, now: now, timeZone: timeZone)
            else { continue }
            if let name = filter.speaker {
                guard let spk = meeting.speaker(for: passage.resolvedSpeaker),
                      spk.provenance != .unnamed,
                      spk.name?.compare(name, options: .caseInsensitive) == .orderedSame
                else { continue }
            }
            let mappedTurns = visibleTurnIndices(for: passage, in: passage.recordingID)
            guard let primaryTurn = mappedTurns.first else { continue }
            var matchedLexical = false
            for turnIndex in mappedTurns {
                let turnKey = "\(passage.recordingID):\(turnIndex)"
                if let existing = hitsByKeyTurn[turnKey] {
                    matchedLexical = true
                    if emittedTurnKeys.insert(turnKey).inserted {
                        combined.append(contentsOf: existing)
                    }
                }
            }
            if !matchedLexical {
                let paragraphText = prose[passage.recordingID].flatMap { $0.indices.contains(primaryTurn) ? $0[primaryTurn].text : nil } ?? passage.text
                var hit = SearchHit(
                    meetingKey: passage.recordingID,
                    turn: primaryTurn,
                    positionMs: passage.startMs,
                    speaker: passage.resolvedSpeaker,
                    text: paragraphText,
                    spans: [],
                    occurrence: passage.ordinal
                )
                if let all = turns[passage.recordingID], all.indices.contains(primaryTurn) {
                    let backgroundIDs = meeting.backgroundSpeakerIDs
                    let range = (max(0, primaryTurn - 1)...min(all.count - 1, primaryTurn + 1)).filter { !backgroundIDs.contains(all[$0].speaker) }
                    hit.context = range.map { ($0, all[$0]) }
                    hit.contextText = Dictionary(uniqueKeysWithValues: range.map { ($0, prose[passage.recordingID]?[$0].text ?? "") })
                }
                combined.append(hit)
            }
        }
        return combined
    }
    private func visibleTurnIndices(for passage: PassageSearchResult, in key: String) -> [Int] {
        guard let wordMap = wordToVisibleTurn[key] else { return [] }
        var seen: Set<Int> = []
        var result: [Int] = []
        for pos in passage.positions {
            if let turnIndex = wordMap[pos], seen.insert(turnIndex).inserted {
                result.append(turnIndex)
            }
        }
        return result
    }
    private func searchLexical(_ query: String, filter: SearchFilter = .init(), now: Date = Date(), timeZone: TimeZone = .current) throws -> [SearchHit] {
        let query = query.replacingOccurrences(of:"\0",with:" ").trimmingCharacters(in:.whitespacesAndNewlines)
        guard !query.isEmpty, query.count <= 512 else { return [] }
        // All user text is one literal phrase. Quotes/operators cannot become
        // SQL or FTS syntax; the binding is separate from the SQL statement.
        let phrase = "\"" + query.replacingOccurrences(of:"\"",with:"\"\"") + "\""
        let begin = "\u{F0000}" + UUID().uuidString, end = "\u{F0001}" + UUID().uuidString
        let statement = try database.prepare("SELECT meeting, turnIndex, highlight(turns,0,?,?) FROM turns WHERE turns MATCH ?")
        try statement.bind([begin,end,phrase])
        struct Paragraph: Hashable { let key: String; let index: Int }
        struct Match { let position: Int64; let speaker: String; let spans: [SearchSpan] }
        var matchesByParagraph: [Paragraph:[Match]] = [:]
        while try statement.next() {
            let key = statement.text(0), rowIndex = statement.integer(1)
            guard rowIndex >= 0, let rows = spoken[key], rows.indices.contains(rowIndex) else { continue }
            let row = rows[rowIndex], index = row.visibleIndex
            guard filter.starredKeys?.contains(key) != false,
                  let meeting = meetings[key], !filter.own || meeting.state.origin == .own,
                  filter.date.contains(meetingTime:meeting.meetingTime,now:now,timeZone:timeZone),
                  let turn = turns[key]?.dropFirst(index).first else { continue }
            let highlighted = statement.text(2)
            let parsed = Self.unmark(highlighted,begin:begin,end:end)
            guard prose[key]?[index] != nil else { continue }
            let matches = parsed.spans.map { span in
                let pieces = zip(row.ranges,row.seeks).compactMap { range,seek -> SearchSpan? in
                    let lower = max(span.start,range.lowerBound), upper = min(span.start+span.length,range.upperBound)
                    guard lower < upper else { return nil }
                    return .init(start:seek.range.lowerBound+lower-range.lowerBound,length:upper-lower)
                }
                var joined: [SearchSpan] = []
                for piece in pieces {
                    if let last = joined.last, piece.start >= last.start + last.length, piece.start <= last.start + last.length + 1 {
                        joined[joined.count-1] = .init(start:last.start,length:piece.start+piece.length-last.start)
                    } else { joined.append(piece) }
                }
                return joined
            }
            for (match,span) in zip(matches,parsed.spans) where !match.isEmpty {
                let matched = zip(row.ranges,row.seeks).first { $0.0.overlaps(span.start..<(span.start+span.length)) }?.1
                matchesByParagraph[.init(key:key,index:index),default:[]].append(.init(position:matched?.item.startMs ?? turn.startMs,speaker:row.speaker,spans:match))
            }
        }
        var hits: [SearchHit] = []
        for (group,matches) in matchesByParagraph {
            let key = group.key, index = group.index
            guard let meeting = meetings[key], let paragraph = prose[key]?[index] else { continue }
            let ordered = matches.sorted {
                if $0.spans[0].start != $1.spans[0].start { return $0.spans[0].start < $1.spans[0].start }
                return $0.position == $1.position ? $0.speaker < $1.speaker : $0.position < $1.position
            }
            let spans = ordered.flatMap(\.spans)
            var occurrence = 0
            for match in ordered {
                defer { occurrence += match.spans.count }
                if let name = filter.speaker {
                    guard let speaker = meeting.speaker(for:match.speaker), speaker.provenance != .unnamed,
                          speaker.name?.compare(name,options:.caseInsensitive) == .orderedSame else { continue }
                }
                var hit = SearchHit(meetingKey:key,turn:index,positionMs:match.position,speaker:match.speaker,text:paragraph.text,spans:spans,occurrence:occurrence)
                if let all = turns[key] {
                    let backgroundIDs = meeting.backgroundSpeakerIDs
                    let range = (max(0,index-1)...min(all.count-1,index+1)).filter { !backgroundIDs.contains(all[$0].speaker) }
                    hit.context = range.map { ($0,all[$0]) }
                    hit.contextText = Dictionary(uniqueKeysWithValues:range.map { ($0,prose[key]?[$0].text ?? "") })
                }
                hits.append(hit)
            }
        }
        return hits.sorted {
            if $0.meetingKey != $1.meetingKey {
                let a = meetings[$0.meetingKey]?.timeSortKey ?? "", b = meetings[$1.meetingKey]?.timeSortKey ?? ""
                return a == b ? $0.meetingKey < $1.meetingKey : a > b
            }
            return $0.turn == $1.turn ? $0.occurrence < $1.occurrence : $0.turn < $1.turn
        }
    }
    private static func unmark(_ value: String, begin: String, end: String) -> (text: String, spans: [SearchSpan]) {
        var text = "", spans: [SearchSpan] = [], rest = value[...]
        while let open = rest.range(of:begin) {
            text += rest[..<open.lowerBound]; rest = rest[open.upperBound...]
            guard let close = rest.range(of:end) else { return (value,[]) }
            let start = text.utf16.count; text += rest[..<close.lowerBound]
            spans.append(.init(start:start,length:text.utf16.count - start)); rest = rest[close.upperBound...]
        }
        text += rest; return (text,spans)
    }
}

private enum SearchError: Error { case database(Int32) }
// Confined to SearchIndex. This wrapper also makes deterministic close possible
// from the actor's nonisolated deinitializer under Swift6.
private final class SearchDatabase: @unchecked Sendable {
    let handle: OpaquePointer
    init(cache: URL) throws {
        try FileManager.default.createDirectory(at:cache,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        var info = stat()
        guard lstat(cache.path,&info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { throw POSIXError(.EACCES) }
        guard chmod(cache.path,0o700) == 0 else { throw POSIXError(.EACCES) }
        // Foundation canonicalises /private/var back to the /var alias on
        // macOS. realpath supplies the actual no-symlink path SQLite needs.
        guard let canonical = realpath(cache.path,nil) else { throw POSIXError(.ENOENT) }
        let path = String(cString:canonical) + "/transcripts.sqlite"; free(canonical)
        var existing = stat()
        if lstat(path,&existing) == 0 {
            guard existing.st_mode & S_IFMT == S_IFREG, existing.st_uid == getuid(), existing.st_nlink == 1 else { throw POSIXError(.EACCES) }
        } else if errno != ENOENT { throw POSIXError(.EIO) }
        do { handle = try Self.connect(path) }
        catch SearchError.database(let code) where [SQLITE_CORRUPT,SQLITE_NOTADB].contains(code & 0xff) {
            // A corrupt derived cache can be rebuilt. Only remove this app's
            // exact regular cache files after closing the failed connection.
            for name in [path,path + "-journal"] {
                var file = stat()
                if lstat(name,&file) == 0 {
                    guard file.st_mode & S_IFMT == S_IFREG, file.st_uid == getuid(), file.st_nlink == 1 else { throw POSIXError(.EACCES) }
                    guard unlink(name) == 0 else { throw POSIXError(.EIO) }
                } else if errno != ENOENT { throw POSIXError(.EIO) }
            }
            handle = try Self.connect(path)
        }
    }
    private static func connect(_ path: String) throws -> OpaquePointer {
        var db: OpaquePointer?
        let result = sqlite3_open_v2(path,&db,SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW,nil)
        guard result == SQLITE_OK, let db else { if let db { sqlite3_close(db) }; throw SearchError.database(result) }
        _ = chmod(path,0o600); sqlite3_busy_timeout(db,2000)
        let sql = "PRAGMA journal_mode=DELETE; PRAGMA synchronous=NORMAL; PRAGMA secure_delete=ON; PRAGMA trusted_schema=OFF; PRAGMA temp_store=MEMORY; DROP TABLE IF EXISTS turns; CREATE VIRTUAL TABLE turns USING fts5(text,meeting UNINDEXED,turnIndex UNINDEXED,tokenize='unicode61 remove_diacritics 2')"
        let code = sqlite3_exec(db,sql,nil,nil,nil)
        guard code == SQLITE_OK else { sqlite3_close(db); throw SearchError.database(code) }
        return db
    }
    deinit { sqlite3_close(handle) }
    func execute(_ sql: String) throws { let code = sqlite3_exec(handle,sql,nil,nil,nil); guard code == SQLITE_OK else { throw SearchError.database(code) } }
    func prepare(_ sql: String) throws -> SearchStatement { try .init(database:handle,sql:sql) }
    func remove(_ meeting: String) throws { let s = try prepare("DELETE FROM turns WHERE meeting = ?"); try s.bind([meeting]); _ = try s.next() }
    func insert(text: String, meeting: String, turn: Int) throws {
        let s = try prepare("INSERT INTO turns(text,meeting,turnIndex) VALUES(?,?,?)")
        try s.bind([text,meeting,String(turn)]); _ = try s.next()
    }
}
private final class SearchStatement {
    let handle: OpaquePointer
    init(database: OpaquePointer, sql: String) throws {
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(database,sql,-1,&statement,nil)
        guard code == SQLITE_OK, let statement else { throw SearchError.database(code) }; handle = statement
    }
    deinit { sqlite3_finalize(handle) }
    func bind(_ values: [String]) throws {
        let transient = unsafeBitCast(-1,to:sqlite3_destructor_type.self)
        for (index,value) in values.enumerated() {
            let data = Array(value.utf8CString)
            let code = data.withUnsafeBufferPointer { sqlite3_bind_text(handle,Int32(index + 1),$0.baseAddress,Int32(data.count - 1),transient) }
            guard code == SQLITE_OK else { throw SearchError.database(code) }
        }
    }
    func next() throws -> Bool {
        let code = sqlite3_step(handle)
        guard [SQLITE_ROW,SQLITE_DONE].contains(code) else { throw SearchError.database(code) }; return code == SQLITE_ROW
    }
    func text(_ column: Int32) -> String {
        guard let bytes = sqlite3_column_text(handle,column) else { return "" }
        return String(decoding:UnsafeBufferPointer(start:bytes,count:Int(sqlite3_column_bytes(handle,column))),as:UTF8.self)
    }
    func integer(_ column: Int32) -> Int { Int(sqlite3_column_int64(handle,column)) }
}
