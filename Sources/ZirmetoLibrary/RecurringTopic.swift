// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// D-1528 cold start. No meeting history, model, or summary required.
public enum RecurringTopic {
    // Both languages are boundaries even within a code-switched turn.
    private static let english = Set("""
    a an the and or but so for on of in at to by from with it this that these those about
    i we they he she you our your my their us is was were be are am have has had do did
    can may could will would should need want not now just today yes no yeah okay ok
    hello hi thanks thank um uh like really going discuss discussed talking talk
    meeting call sync agreed agree decide decided approve approved reject rejected
    confirm confirmed cancel cancelled canceled chose voted signed committed
    me mine myself yours yourself yourselves him his himself her hers herself its itself
    ours ourselves them theirs themselves who whom whose which what when where why how
    here there then if as than because while though although until unless since whether
    nor either neither both each every any some all more most much many few other another
    only same such too very also even still already again ever never always sometimes
    into out up down over under off through before after between during around against
    without across above below beyond near away back further once yet well quite rather
    been being having does doing done might must shall cannot ought let lets think thinking
    thought know knows mean means see saw say says said saying tell told guess suppose
    feel believe understand remember sorry please sure right actually basically probably
    maybe perhaps exactly obviously definitely simply pretty kind sort something anything
    nothing everything someone anyone everyone somebody anybody everybody nobody else
    go goes gone went get gets got getting make makes made making take taking look looking
    come coming give put try trying use using way thing things good great fine cool nice
    alright yep yup oh ah hmm mhm umm uhm er hey bye gonna wanna one two own
    don doesn isn won didn wasn wouldn shouldn couldn aren haven hasn weren hadn ain
    """.split(whereSeparator: \.isWhitespace).map(String.init))
    private static let italian = Set("""
    il la lo gli le un una uno e o ma per su di da in con tra fra che al alla del della
    dei delle degli nel nella sul sulla questo questa io noi voi loro nostro nostra
    è sono era siamo abbiamo hanno ha si sì non anche quindi allora oggi ciao grazie
    bene cioè come facciamo possiamo dobbiamo parliamo parlare riunione chiamata
    deciso decisa decidiamo approvato approvata approviamo confermato confermata
    scelto scelta rifiutato annullato
    allo ai agli alle dal dallo dalla dai dagli dalle dello nei negli nelle nello
    sullo sui sugli sulle col coi ed od oppure però perché perchè perche se quando
    mentre dove chi cui cosa quale quali quanto quanta quanti quante mai senza
    ancora già gia poi prima dopo sempre solo più piu meno molto molta molti molte
    tanto tanta tanti tante poco poca pochi poche tutto tutti tutta tutte ogni qualche
    qualcosa qualcuno niente nessuno nulla altro altra altri altre stesso stessa stessi stesse
    questi queste quello quella quelli quelle quel quei quegli qui qua lì là ci ne mi ti
    vi me te tu lui lei mio mia miei mie tuo tua tuoi tue suo sua suoi sue nostri nostre
    vostro vostra vostri vostre così cosi pure proprio infatti invece comunque
    sei siete ero erano stato stata stati state essere sia siano sarà sarebbe ho hai avete
    avere aveva fare fa fai fanno fatto posso può puoi potete possono devo deve
    dire dico dici dice detto diciamo penso credo sembra so sai sa sappiamo vedere vediamo
    visto andare va vai andiamo voglio vuole vogliamo serve bisogna capire capito tipo
    magari insomma ecco praticamente veramente certo giusto esatto beh eh boh mh
    dunque vabbè vabbé vabbene adesso sto stai sta stiamo stanno vado faccio dell nell dall sull
    """.split(whereSeparator: \.isWhitespace).map(String.init))
    private static let stop = english.union(italian)
    private static let elisions: Set<String> = [
        "l", "d", "all", "dall", "dell", "nell", "sull", "c", "un", "quest", "quell", "anch", "cos", "com"
    ]

    private struct Pair: Hashable {
        let left: String
        let right: String
        func overlaps(_ other: Pair) -> Bool {
            left == other.left || left == other.right || right == other.left || right == other.right
        }
    }

    public static func draft(items: [LibraryTranscriptItem], excluding hidden: Set<String> = [],
                             language: String?, room: String? = nil, day: String?) -> String? {
        if let topic = extract(items: items, excluding: hidden, language: language) { return topic.draft }
        guard let day else { return nil }
        let name = room?.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return MeetingRename.normalized([name, day].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
    }

    package struct Topic: Sendable {
        package let draft: String
        package let inferredLanguage: String
        let text: String
        let offsets: [Int]

        package var evidence: String {
            let points = Array(text.unicodeScalars)
            guard points.count > 1200 else { return text }
            let size = offsets.count == 1 ? 1200 : 599
            return offsets.map { offset in
                let start = min(max(0, offset - size / 2), points.count - size)
                return String(String.UnicodeScalarView(points[start..<(start + size)]))
            }.joined(separator: "\n")
        }
    }

    private static var token: Regex<Substring> {
        /(?:\p{L}\p{M}*)+(?:[-'’](?:\p{L}\p{M}*)+)*|\S/.matchingSemantics(.unicodeScalar)
    }

    private static func isLetter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: true
        default: false
        }
    }

    package static func words(_ text: String) -> [String] {
        text.precomposedStringWithCanonicalMapping.matches(of: token).compactMap {
            $0.output.unicodeScalars.first.map(isLetter) == true ? String($0.output) : nil
        }
    }

    package static func contentKeys(_ words: [String]) -> Set<String> {
        Set(words.compactMap { word in
            let key = word.lowercased()
            return word == "AI" || !stop.contains(key) ? key : nil
        })
    }

    package static func extract(items: [LibraryTranscriptItem], excluding hidden: Set<String> = [],
                                language: String?) -> Topic? {
        let primary = (language ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix { $0 != "-" && $0 != "_" }.lowercased()
        let unknown = primary.isEmpty || primary == "und"
        guard unknown || primary == "en" || primary == "it" else { return nil }
        var total = 0, hits = 0, balance = 0
        var counts: [Pair: Int] = [:]
        var ordered: [(pair: Pair, spelling: String, offset: Int)] = []
        var previous: (key: String, spelling: String, offset: Int)?
        // ASR already separates speaker IDs. Coalesce only contiguous words
        // from the same speaker, then handle labels embedded in pasted turns.
        var lines: [String] = []
        var run: [String] = []
        var speaker: String?
        for item in items {
            let visible = item.endMs > item.startMs && !hidden.contains(item.speaker)
            if !visible || item.speaker != speaker {
                if !run.isEmpty { lines.append(run.joined(separator: " ")); run.removeAll(keepingCapacity: true) }
                speaker = item.speaker
            }
            if visible { run.append(item.text) }
        }
        if !run.isEmpty { lines.append(run.joined(separator: " ")) }
        let prefix = /^(?:\[[^\]\n]*\]\s*)*(?:\d{1,2}:\d\d(?::\d\d)?\s+)?(?:[^:\n]{1,80}:\s+)?/
        let tokenizer = token
        var spoken: [String] = []
        var offset = 0
        for line in lines.lazy.flatMap({ $0.split(whereSeparator: \.isNewline) }) {
            previous = nil
            let body = String(line).precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespaces)
                .replacing(prefix, with: "")
            spoken.append(body)
            let scalars = body.unicodeScalars
            var cursor = scalars.startIndex
            for match in body.matches(of: tokenizer) {
                var word = match.output
                guard word.unicodeScalars.first.map(isLetter) == true else {
                    previous = nil
                    continue
                }
                if unknown {
                    total += 1
                    let key = word.lowercased()
                    if word != "AI" && stop.contains(key) {
                        hits += 1
                        // Shared stop words count toward the threshold but cast no vote.
                        if english.contains(key) { balance += 1 }
                        if italian.contains(key) { balance -= 1 }
                    }
                }
                if let quote = word.firstIndex(where: { $0 == "'" || $0 == "’" }),
                   elisions.contains(word[..<quote].lowercased()) {
                    previous = nil
                    word = word[word.index(after: quote)...]
                }
                let key = word.lowercased()
                guard word.unicodeScalars.count <= 40,
                      !word.contains("'"), !word.contains("’"),
                      word.unicodeScalars.count >= 3 || (word.uppercased() == word && key != word),
                      word == "AI" || !stop.contains(key) else {
                    previous = nil
                    continue
                }
                if let previous, previous.key != key {
                    let pair = Pair(left: previous.key, right: key)
                    if counts[pair] == nil { ordered.append((pair, previous.spelling + " " + String(word), previous.offset)) }
                    counts[pair, default: 0] += 1
                }
                offset += scalars.distance(from: cursor, to: word.startIndex)
                cursor = word.startIndex
                previous = (key, String(word), offset)
            }
            offset += scalars.distance(from: cursor, to: scalars.endIndex) + 1
        }
        guard !unknown || (total > 0 && 100 * hits >= 40 * total) else { return nil }

        // Two linear scans, with ties broken by first mention.
        func best(disjointFrom used: Pair? = nil) -> (pair: Pair, spelling: String, offset: Int)? {
            var winner: (pair: Pair, spelling: String, offset: Int)?
            var high = 1
            for entry in ordered {
                guard let count = counts[entry.pair], count > high,
                      used?.overlaps(entry.pair) != true else { continue }
                winner = entry
                high = count
            }
            return winner
        }
        if let first = best() {
            var winners = [first]
            if let second = best(disjointFrom: first.pair) { winners.append(second) }
            return Topic(draft: winners.map { $0.spelling }.joined(separator: " · "),
                         inferredLanguage: balance < 0 ? "it" : "en",
                         text: spoken.joined(separator: "\n"), offsets: winners.map { $0.offset })
        }
        return nil
    }

    public static func recordingDay(_ meeting: LibraryMeeting) -> String? {
        guard let start = meeting.start else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: (meeting.recordingUtcOffsetMinutes ?? 0) * 60)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: start)
    }
}
