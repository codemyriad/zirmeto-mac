// SPDX-License-Identifier: GPL-3.0-or-later
import ZirmetoKit
import SwiftUI

/// Transport controls, pinned to the bottom of the content column.
struct PlayerBar: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var session: SessionModel
    @Bindable var player: PlayerController

    var body: some View {
        VStack(spacing: 6) {
            if let error = player.playbackError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(ZirmetoTheme.secondaryInk)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
            }
            controls
        }
        .background {
            let dark = scheme == .dark
            Rectangle().fill(.bar)
                .overlay((dark ? ZirmetoTokens.line : ZirmetoTheme.surface).opacity(0.8))
                .overlay(Rectangle().strokeBorder(ZirmetoTheme.ink.opacity(dark ? 0.30 : 0.20)))
                .shadow(color: dark ? .clear : ZirmetoTheme.ink.opacity(0.18), radius: 16, y: 7)
        }
    }

    private var controls: some View {
        HStack(spacing: 14) {
            HStack(spacing: 4) {
                Button {
                    session.seek(toMs: player.currentMs - PlayerController.skipMs)
                } label: {
                    Image(systemName: "gobackward.10")
                        .font(.system(size: 20))
                        .frame(width: 36, height: 36)
                }
                .help(UXText.text("player.back10"))
                .accessibilityLabel(UXText.text("player.back10"))

                Button {
                    player.toggle()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(ZirmetoTheme.onAccent)
                        .frame(width: 40, height: 40)
                        .background(ZirmetoTheme.accentStrong, in: Circle())
                        .contentShape(Circle())
                }
                .help(UXText.text(player.isPlaying ? "player.pause" : "common.play"))
                .accessibilityLabel(UXText.text(player.isPlaying ? "player.pause" : "common.play"))

                Button {
                    session.seek(toMs: player.currentMs + PlayerController.skipMs)
                } label: {
                    Image(systemName: "goforward.10")
                        .font(.system(size: 20))
                        .frame(width: 36, height: 36)
                }
                .help(UXText.text("player.forward10"))
                .accessibilityLabel(UXText.text("player.forward10"))
            }
            .buttonStyle(.borderless)

            Text(formatClock(player.currentMs))
                .font(.caption.monospacedDigit())
                .foregroundStyle(ZirmetoTheme.secondaryInk)
                .frame(minWidth: 34, alignment: .trailing)

            Slider(
                value: Binding(
                    get: { Double(player.currentMs) },
                    set: { session.seek(toMs: Int($0)) }
                ),
                in: 0...Double(max(player.durationMs, 1))
            )
            .controlSize(.small)
            .tint(ZirmetoTheme.ink)
            .accessibilityLabel(UXText.text("player.position"))

            Text("-" + formatClock(max(0, player.durationMs - player.currentMs)))
                .font(.caption.monospacedDigit())
                .foregroundStyle(ZirmetoTheme.secondaryInk)
                .frame(minWidth: 42, alignment: .leading)

            Button {
                player.cycleSpeed()
            } label: {
                Text(speedLabel)
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .frame(minWidth: 36)
            }
            .buttonStyle(PageSecondaryButtonStyle())
            .controlSize(.small)
            .help(UXText.text("player.speed.a11y",["rate":speedLabel]))
            .accessibilityLabel(UXText.text("player.speed.a11y",["rate":speedLabel]))

            Toggle(UXText.text("mac.legacy.followAlong"), isOn: $session.follow)
                .toggleStyle(.switch)
                .overlay(alignment: .trailing) {
                    // Measure only the switch, leaving its native label visible.
                    Toggle("", isOn: .constant(false)).labelsHidden().toggleStyle(.switch)
                        .hidden().inkSwitch(isOn: session.follow).allowsHitTesting(false)
                }
                .controlSize(.small)
                .disabled(session.timeline == nil)
                .onChange(of: session.follow) { _, on in
                    if on { session.jumpToCurrent() }
                }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .disabled(player.playbackError != nil)
    }

    /// format.playbackRate with the rate written for the region (D50.3), as on the meeting page.
    private var speedLabel: String {
        UXText.text("format.playbackRate",["rate":Double(player.speed).formatted(.number.precision(.fractionLength(0...2)).locale(UXText.locale))])
    }
}
