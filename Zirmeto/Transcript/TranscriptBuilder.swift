// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ZirmetoKit
import ZirmetoLibrary

extension NSAttributedString.Key {
    /// Bool: exact words/chip of the current listening turn (D70).
    static let zirmetoListenCurrent = NSAttributedString.Key("zirmetoListenCurrent")
    /// Int: reading-turn id owned by an inline name's Listen to button.
    static let zirmetoListenSpeaker = NSAttributedString.Key("zirmetoListenSpeaker")
    /// Int: index into `Timeline.words`, on a word's characters.
    static let zirmetoWord = NSAttributedString.Key("zirmetoWord")
    /// Int: ms to seek to, on a turn's timestamp.
    static let zirmetoSeek = NSAttributedString.Key("zirmetoSeek")
    /// Int: index into `TranscriptLayout.chips`, on an interjection chip.
    static let zirmetoChip = NSAttributedString.Key("zirmetoChip")
}

struct ChipInfo {
    var range: NSRange
    var speaker: String
    var words: [Int]
    var startMs: Int
}

/// The transcript as one attributed string, with the ranges the view needs to restyle words.
/// The layout, not the timeline, says which turn displays a word: hiding a speaker promotes
/// interjections to turns of their own, and those have ids the timeline does not know.
struct TranscriptLayout {
    var text: NSAttributedString
    /// The turns shown, in order, with hidden speakers removed.
    var visibleTurns: [Turn] = []
    var wordRanges: [Int: NSRange] = [:]
    /// Turn id → the whole turn (header and body).
    var turnRanges: [Int: NSRange] = [:]
    /// Turn id → its body words in display order (interjection words excluded).
    var turnWords: [Int: [Int]] = [:]
    var turnSpeaker: [Int: String] = [:]
    /// Word index → id of the visible turn that displays it, as a body word or inside a chip.
    var displayTurnOfWord: [Int: Int] = [:]
    /// Word index → index into `chips`, for words shown as a chip.
    var chipOfWord: [Int: Int] = [:]
    var chips: [ChipInfo] = []

    var visibleTurnIds: [Int] { visibleTurns.map(\.id) }

    /// Search steps unique visible ranges in visual order, including an entire chip once.
    func matchingWords(_ query: String, in timeline: Timeline) -> [Int] {
        guard !query.isEmpty else { return [] }
        let needle = query.lowercased()
        let matchingIndices = timeline.words.indices.filter { timeline.words[$0].text.lowercased().contains(needle) }
        let candidates: [(Int,NSRange)] = matchingIndices.compactMap { i in displayRange(of:i).map { (i,$0) } }
        let ordered = candidates.sorted { $0.1.location == $1.1.location ? $0.0 < $1.0 : $0.1.location < $1.1.location }
        var seen: Set<NSRange> = []
        return ordered.filter { seen.insert($0.1).inserted }.map { $0.0 }
    }

    /// Where a word is drawn: its body range, or the chip holding it; nil when it is not shown.
    func displayRange(of word: Int) -> NSRange? {
        wordRanges[word] ?? chipOfWord[word].map { chips[$0].range }
    }
}

enum TranscriptBuilder {
    static let bodyFont = NSFont.systemFont(ofSize: 15)
    static let bodyLineHeight: CGFloat = 26  // 15 pt × 1.75
    static let nameFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
    static let timeFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    static let chipNameFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
    static let chipFont = NSFont.systemFont(ofSize: 12)
    static let noteFont = NSFont.systemFont(ofSize: 12)

    static func build(timeline: Timeline, hidden: Set<String>, label: (String) -> String, color: (String) -> NSColor) -> TranscriptLayout {
        let out = NSMutableAttributedString()
        var layout = TranscriptLayout(text: out)
        let turns = timeline.visibleTurns(hiding: hidden)
        layout.visibleTurns = turns

        let note = NSMutableParagraphStyle()
        note.paragraphSpacing = 6
        out.append(NSAttributedString(string: "Click any word to play from there.\n", attributes: [
            .font: noteFont, .foregroundColor: ZirmetoTheme.nsInk2, .paragraphStyle: note,
        ]))

        let header = NSMutableParagraphStyle()
        header.paragraphSpacingBefore = 14
        header.paragraphSpacing = 2
        header.lineBreakMode = .byTruncatingTail

        let body = NSMutableParagraphStyle()
        body.minimumLineHeight = bodyLineHeight
        body.maximumLineHeight = bodyLineHeight
        body.paragraphSpacing = 4

        for turn in turns {
            let start = out.length
            layout.turnSpeaker[turn.id] = turn.speaker
            // Header: ● Name  0:00
            if !turn.continuation { out.append(NSAttributedString(string: "●", attributes: [
                .font: NSFont.systemFont(ofSize: 9), .foregroundColor: color(turn.speaker),
                .baselineOffset: 1.5, .paragraphStyle: header,
            ]))
            out.append(NSAttributedString(string: "  " + label(turn.speaker), attributes: [
                .font: nameFont, .foregroundColor: color(turn.speaker), .paragraphStyle: header,
            ])) }
            let others = turn.over.map(label)
            let over = others.isEmpty ? "" : " " + UXText.text("meeting.turn.over",["names":LibraryFormat(locale:UXText.locale,language:UXText.language).list(others)])
            out.append(NSAttributedString(string: "  " + formatClock(turn.startMs) + over, attributes: [
                .font: timeFont, .foregroundColor: ZirmetoTheme.nsInk2, .paragraphStyle: header,
                .zirmetoSeek: turn.startMs, .cursor: NSCursor.pointingHand,
                .toolTip: "Play from \(formatClock(turn.startMs))",
            ]))
            out.append(NSAttributedString(string: "\n", attributes: [.font: nameFont, .paragraphStyle: header]))

            // Body
            let chipsBefore = turn.interjections.filter { $0.anchor < 0 }
            for j in chipsBefore { appendChip(j, host: turn.id, to: out, &layout, timeline: timeline, label: label, style: body) }
            let bodyText = turn.words.map { timeline.words[$0].text }
            var bodyWords: [Int] = []
            var previousWord: String?
            for (k, wordIndex) in turn.words.enumerated() {
                if !bodyText[k].isEmpty {
                    if !bodyWords.isEmpty || !chipsBefore.isEmpty {
                        let sep = previousWord.map { TranscriptText.wordSeparator(between: $0, and: bodyText[k]) } ?? " "
                        if !sep.isEmpty {
                            out.append(NSAttributedString(string: sep, attributes: [.font: bodyFont, .paragraphStyle: body]))
                        }
                    }
                    let w = timeline.words[wordIndex]
                    let loc = out.length
                    var attrs: [NSAttributedString.Key: Any] = [
                        .font: bodyFont, .foregroundColor: ZirmetoTheme.nsInk, .paragraphStyle: body,
                        .kern: -0.075, .zirmetoWord: wordIndex, .cursor: NSCursor.pointingHand,
                    ]
                    if w.lowConfidenceSpeaker {
                        attrs[.underlineStyle] = NSUnderlineStyle.patternDot.rawValue | NSUnderlineStyle.single.rawValue
                        attrs[.underlineColor] = ZirmetoTheme.nsInk3
                    }
                    out.append(NSAttributedString(string: bodyText[k], attributes: attrs))
                    layout.wordRanges[wordIndex] = NSRange(location: loc, length: out.length - loc)
                    layout.displayTurnOfWord[wordIndex] = turn.id
                    bodyWords.append(wordIndex)
                    previousWord = bodyText[k]
                }
                for j in turn.interjections where j.anchor == k {
                    appendChip(j, host: turn.id, to: out, &layout, timeline: timeline, label: label, style: body)
                    previousWord = nil
                }
            }
            out.append(NSAttributedString(string: "\n", attributes: [.font: bodyFont, .paragraphStyle: body]))
            layout.turnRanges[turn.id] = NSRange(location: start, length: out.length - start)
            layout.turnWords[turn.id] = bodyWords
        }
        layout.text = out
        return layout
    }

    /// Appends an interjection as a chip: non-breaking inside, so it wraps only as a whole.
    private static func appendChip(_ j: Interjection, host: Int, to out: NSMutableAttributedString, _ layout: inout TranscriptLayout,
                                   timeline: Timeline, label: (String) -> String, style: NSParagraphStyle) {
        guard !j.words.isEmpty else { return }
        let words = TranscriptText.join(j.words.map { timeline.words[$0].text })
        guard !words.isEmpty else { return }
        let chipIndex = layout.chips.count
        out.append(NSAttributedString(string: " ", attributes: [.font: bodyFont, .paragraphStyle: style]))
        let loc = out.length
        let marker = "\u{E000}"
        let template = UXText.text("meeting.turn.aside",["name":label(j.speaker),"text":marker]).components(separatedBy:marker)
        out.append(NSAttributedString(string: "(" + template[0], attributes: [
            .font: chipNameFont, .foregroundColor: ZirmetoTheme.nsInk, .paragraphStyle: style,
            .zirmetoChip: chipIndex, .cursor: NSCursor.pointingHand, .baselineOffset: 0.5,
        ]))
        out.append(NSAttributedString(string: words + template.dropFirst().joined(separator:marker) + ")", attributes: [
            .font: chipFont, .foregroundColor: ZirmetoTheme.nsInk2, .paragraphStyle: style,
            .zirmetoChip: chipIndex, .cursor: NSCursor.pointingHand, .baselineOffset: 0.5,
            .toolTip: "\(label(j.speaker)) at \(formatClock(j.startMs)): \(words)",
        ]))
        layout.chips.append(ChipInfo(range: NSRange(location: loc, length: out.length - loc), speaker: j.speaker,
                                     words: j.words, startMs: j.startMs))
        for i in j.words {
            layout.displayTurnOfWord[i] = host
            layout.chipOfWord[i] = chipIndex
        }
    }
}
