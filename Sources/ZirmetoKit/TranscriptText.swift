// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Display-only punctuation, scoped to one turn. Piece boundaries (and the
/// corresponding word times/identities) survive; stored transcript text does not change.
public enum TranscriptText {
    public static func quotes(_ pieces: [String]) -> [String] {
        let count = pieces.reduce(0) { $0 + $1.filter { $0 == "\"" }.count }
        let paired = count - count % 2
        var index = 0
        return pieces.map { piece in
            var result = ""
            for character in piece {
                guard character == "\"" else { result.append(character); continue }
                if index < paired { result.append(index.isMultiple(of:2) ? "“" : "”") }
                index += 1
            }
            return result
        }
    }

    /// True for Han ideographs and Japanese kana, matching `transcribe.cpp`'s `is_cjk_or_kana`.
    public static func isCJKOrKana(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x2FA1F:
            return true
        default:
            return false
        }
    }

    private static let trailingCJKPunctuation: Set<UInt32> = [
        0x3002, 0xFF0C, 0x3001, 0xFF01, 0xFF1F, 0xFF1B, 0xFF1A, 0x300D, 0x300F, 0x201D, 0x2019,
        0x002E, 0x002C, 0x0021, 0x003F, 0x003B, 0x003A, 0x0022, 0x0027,
    ]

    /// Display separator between two adjacent words: empty between consecutive CJK/kana units
    /// (including after attached punctuation), single ASCII space otherwise.
    public static func wordSeparator(between left: String, and right: String) -> String {
        guard !left.isEmpty, let first = right.unicodeScalars.first else { return "" }
        guard isCJKOrKana(first) else { return " " }
        for scalar in left.unicodeScalars.reversed() {
            if trailingCJKPunctuation.contains(scalar.value) { continue }
            return isCJKOrKana(scalar) ? "" : " "
        }
        return " "
    }

    /// Join non-empty display words without inserting spaces inside CJK/kana runs.
    public static func join(_ pieces: [String]) -> String {
        var result = ""
        var previous: String?
        for piece in pieces where !piece.isEmpty {
            if let previous {
                result += wordSeparator(between: previous, and: piece)
            }
            result += piece
            previous = piece
        }
        return result
    }
}
