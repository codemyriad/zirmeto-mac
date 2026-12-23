// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import ZirmetoLibrary
import ZirmetoTranscription

/// Incremental live transcript preview shown below the recording sources card during
/// active recording and on the transcribing page before published words arrive (D-1335, D118 / D-1369).
///
/// Displays Tier 1 track speaker headers (`You`, Browser Companion participant names, `Others`)
/// and Tier 2 diarized/voice-matched speaker headers (`Speaker 1` -> `Alex` + `auto` tag).
/// Retroactive relabeling updates speaker headers in place without changing segment IDs,
/// preserving scroll position and avoiding flicker.
struct LiveTranscriptSectionView: View {
    let segments: [LiveTranscriptSegment]
    let speakers: [String: LiveSpeakerInfo]
    let durationMs: Int64?
    @State private var followingBottom = true

    init(
        segments: [LiveTranscriptSegment],
        speakers: [String: LiveSpeakerInfo] = [:],
        durationMs: Int64?
    ) {
        self.segments = segments
        self.speakers = speakers
        self.durationMs = durationMs
    }

    private var scrollerHeight: CGFloat {
        min(320, max(68, CGFloat(segments.count) * 44 + 24))
    }

    private func resolvedSpeaker(for segment: LiveTranscriptSegment) -> LiveSpeakerInfo? {
        if let speakerId = segment.speakerId, let updated = speakers[speakerId] {
            return updated
        }
        return segment.speaker
    }

    private func showsSpeakerHeader(at index: Int) -> Bool {
        guard let current = resolvedSpeaker(for: segments[index]) else { return false }
        guard index > 0 else { return true }
        let previous = resolvedSpeaker(for: segments[index - 1])
        return previous?.id != current.id
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(UXText.text("transcribing.transcriptSoFar"))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(ZirmetoTheme.ink2)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("live-transcript-heading")

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(Array(segments.enumerated()), id: \.element.id) { index, segment in
                            let speaker = resolvedSpeaker(for: segment)
                            let showHeader = showsSpeakerHeader(at: index)
                            VStack(alignment: .leading, spacing: 4) {
                                if showHeader, let speaker {
                                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                                        Text(speaker.name)
                                            .font(.system(size: 11.5, weight: .semibold))
                                            .foregroundStyle(
                                                ZirmetoTheme.speakerInk(
                                                    colourIndex: speaker.colourIndex,
                                                    unnamed: speaker.isProvisional
                                                )
                                            )
                                            .accessibilityIdentifier("live-transcript-speaker-\(index)")
                                        if speaker.isAutoRecognised {
                                            Text(UXText.text("common.autoTag"))
                                                .font(.system(size: 10.5))
                                                .foregroundStyle(ZirmetoTheme.secondaryInk)
                                                .padding(.horizontal, 4)
                                                .overlay(
                                                    RoundedRectangle(cornerRadius: 4)
                                                        .stroke(ZirmetoTheme.secondaryTagStroke)
                                                )
                                                .help(UXText.text("common.autoTag.tooltip"))
                                                .accessibilityIdentifier("live-transcript-auto-\(index)")
                                        }
                                    }
                                    .padding(.leading, 60)
                                }
                                HStack(alignment: .firstTextBaseline, spacing: 12) {
                                    Text(LibraryFormat.compactPosition(segment.startMs, durationMs: durationMs, locale: UXText.locale))
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(ZirmetoTheme.secondaryInk)
                                        .monospacedDigit()
                                        .frame(width: 48, alignment: .leading)
                                    Text(segment.text)
                                        .font(.system(size: 13))
                                        .foregroundStyle(ZirmetoTheme.ink)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                            .id(segment.id)
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("live-transcript-row-\(index)")
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
                .defaultScrollAnchor(.bottom)
                .frame(height: scrollerHeight)
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    let maxOffset = max(0, geometry.contentSize.height - geometry.containerSize.height)
                    return maxOffset <= 4 || geometry.contentOffset.y >= maxOffset - 24
                } action: { _, isAtBottom in
                    followingBottom = isAtBottom
                }
                .onChange(of: segments.last?.id) { _, lastID in
                    guard followingBottom, let lastID else { return }
                    proxy.scrollTo(lastID, anchor: .bottom)
                }
            }
            .background(ZirmetoTheme.surface, in: RoundedRectangle(cornerRadius: 10))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).stroke(ZirmetoTheme.cardStroke) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("live-transcript-section")
    }
}
