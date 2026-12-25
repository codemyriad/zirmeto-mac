// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
import ZirmetoKit
@testable import ZirmetoLibrary

struct TurnDisplayTests {
    private let turns = MeetingPresentation.turns([
        .init(speaker: "host", startMs: 0, endMs: 800, text: "Agreed."),
        .init(speaker: "guest", startMs: 750, endMs: 1100, text: "Yes."),
        .init(speaker: "host", startMs: 1000, endMs: 1800, text: "Thanks."),
        .init(speaker: "other", startMs: 2500, endMs: 3000, text: "Next."),
        .init(speaker: "silent", startMs: 2000, endMs: 2000, text: ".")
    ])

    @Test func playbackMatchesLastSoundingRowAtWordBoundaries() throws {
        let guest = try #require(turns.first { $0.speaker == "guest" })
        #expect(guest.host != nil)
        let backgrounds: [Set<String>] = [[], ["host"], ["guest"], ["host", "guest", "other"]]
        for background in backgrounds {
            let visible = MeetingPresentation.foregroundTurns(in: turns, background: background)
            let index = MeetingPresentation.TurnPlaybackIndex(visibleTurns: visible, allTurns: turns, background: background)
            for word in turns.flatMap(\.items) {
                for position in [word.startMs - 1, word.startMs, word.endMs - 1, word.endMs] {
                    let expected = visible.last { row in
                        let asides = row.asides.map { turns[$0.turn] }.filter { !background.contains($0.speaker) }
                        return (row.items + asides.flatMap(\.items)).contains {
                            $0.startMs <= position && position < $0.endMs
                        }
                    }?.id
                    #expect(index.turnID(at: position) == expected)
                }
            }
        }
    }

    @Test func preparedLabelsRespectBackgroundAndDurationChanges() throws {
        let host = try #require(turns.firstIndex { $0.speaker == "host" })
        let locale = Locale(identifier: "en_US")
        for hidden in [false, true, false] {
            let inputs = MeetingPresentation.TurnDisplayInputs(
                durationMs: hidden ? 3_600_000 : 3000, speakers: [], mergedInto: [:],
                backgroundSpeakers: hidden ? ["guest"] : [], language: .system, locale: locale)
            let displays = try MeetingPresentation.turnDisplays(for: turns, inputs: inputs)
            #expect(displays.count == turns.count)
            #expect(displays[host].accessibilityLabel.contains("Yes.") == !hidden)
            #expect(displays[host].time == (hidden ? "0:00:00" : "00:00"))
            #expect(displays[host].playFromHereAccessibilityLabel.hasSuffix(displays[host].time))
        }
    }
}
