// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import ZirmetoSpectrogram
import ZirmetoLibrary
import ZirmetoTranscription

/// Slot 1 pinned status strip shown directly under `MeetingPaneHeader` during active Recording / Saving
/// (D130 / D-1694): live dot + tabular timer + subtle level meter + compact `Sources` popover trigger,
/// plus the L-47 amber no-sound warning when the microphone is silent.
struct RecordingStatusStrip: View {
    let model: RecordingPageModel
    let sourceProblem: Bool
    @Binding var showingSourcesPopover: Bool
    @Binding var changingCapture: Bool

    private var hasSourceWarning: Bool {
        model.microphoneSilent || sourceProblem || (model.owned?.presentation.failedSides.isEmpty == false)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                HStack(spacing: 12) {
                    Circle()
                        .fill(ZirmetoTheme.recordInk)
                        .frame(width: 8, height: 8)
                        .padding(4)
                        .background(ZirmetoTheme.recordTint, in: Circle())
                        .accessibilityHidden(true)

                    Text(LibraryFormat.liveBig(model.elapsedMs))
                        .font(.system(size: RecordingPaneMetrics.stripTimerSize, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(ZirmetoTheme.ink)
                        .accessibilityIdentifier("recording-big-timer")

                    RecordingStripLevelMeter(model: model)

                    Spacer(minLength: 8)

                    Button {
                        showingSourcesPopover.toggle()
                    } label: {
                        HStack(spacing: 6) {
                            if hasSourceWarning {
                                Circle()
                                    .fill(ZirmetoTheme.warnInk)
                                    .frame(width: 6, height: 6)
                                    .accessibilityHidden(true)
                            }
                            Image(systemName: "mic")
                                .font(.system(size: 11.5, weight: .semibold))
                                .accessibilityHidden(true)
                            Text(UXText.text("recording.sources"))
                                .font(.system(size: 12, weight: .semibold))
                            Image(systemName: showingSourcesPopover ? "chevron.up" : "chevron.down")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(ZirmetoTheme.ink3)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .foregroundStyle(hasSourceWarning ? ZirmetoTheme.warnInk : ZirmetoTheme.ink)
                        .background(
                            hasSourceWarning ? ZirmetoTheme.warnTint : ZirmetoTheme.controlFill,
                            in: Capsule()
                        )
                        .overlay {
                            Capsule().stroke(
                                hasSourceWarning ? ZirmetoTheme.warnInk.opacity(0.35) : ZirmetoTheme.cardStroke,
                                lineWidth: 1
                            )
                        }
                    }
                    .buttonStyle(.plain)
                    .help(UXText.text("recording.changeWhatIsRecorded"))
                    .accessibilityLabel(UXText.text("recording.sources"))
                    .accessibilityIdentifier("recording-sources-button")
                    .popover(isPresented: $showingSourcesPopover, arrowEdge: .bottom) {
                        RecordingSourcesPopoverContent(
                            model: model,
                            onChangeCapture: {
                                showingSourcesPopover = false
                                changingCapture = true
                            }
                        )
                    }
                }
            }

            if model.microphoneSilent {
                HStack(spacing: 10) {
                    Text(UXText.text("errors.micSilentRow.line"))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(ZirmetoTheme.warnInk)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button(UXText.text("errors.micSilentRow.action")) {
                        if !model.frozen {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension?input")!)
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(ZirmetoTheme.warnInk)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(ZirmetoTheme.controlFill, in: RoundedRectangle(cornerRadius: 6))
                    .overlay { RoundedRectangle(cornerRadius: 6).stroke(ZirmetoTheme.cardStroke, lineWidth: 1) }
                    .accessibilityIdentifier("recording-check-microphone")
                    .allowsHitTesting(!model.frozen)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(ZirmetoTheme.warnTint, in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ZirmetoTheme.meetingPageBackground)
        .overlay(alignment: .bottom) {
            Rectangle().fill(ZirmetoTheme.lineSoft).frame(height: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("recording-status-strip")
    }
}

/// Isolated child view so high-frequency level polling never invalidates `MeetingView`.
private struct RecordingStripLevelMeter: View {
    let model: RecordingPageModel

    var body: some View {
        let level = max(model.microphone, model.output)
        RecordingLevelMeter(
            level: level,
            silent: model.microphoneSilent,
            label: UXText.text("common.yourMicrophone")
        )
        .frame(width: 56, height: 6)
        .accessibilityIdentifier("recording-strip-level-meter")
    }
}

/// Compact `Sources` popover content showing live microphone/others meters and `WhatIsRecorded`.
struct RecordingSourcesPopoverContent: View {
    let model: RecordingPageModel
    let onChangeCapture: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            RecordingSourceRow(model: model, microphone: true)
            Rectangle().fill(ZirmetoTheme.lineSoft).frame(height: 1)
            RecordingSourceRow(model: model, microphone: false)
            Rectangle().fill(ZirmetoTheme.lineSoft).frame(height: 1)
            Button(action: onChangeCapture) {
                HStack(spacing: 8) {
                    Image(systemName: "mic").accessibilityHidden(true)
                    Text(UXText.text("recording.changeWhatIsRecorded"))
                    Spacer()
                    Image(systemName: "chevron.right").accessibilityHidden(true)
                }
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .font(.system(size: 13))
            .foregroundStyle(ZirmetoTheme.ink)
            .disabled(model.owned == nil && !model.frozen)
            .accessibilityIdentifier("recording-change-sources")
        }
        .frame(width: 360)
        .background(ZirmetoTheme.surface)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("recording-sources-popover")
    }
}

/// Slot 2 pinned bottom dock during active Recording / Saving (D130 / D-1694):
/// keeps red `Stop` and `"Mark a moment"` (with live count badge) pinned at the bottom.
struct RecordingBottomDock: View {
    let model: RecordingPageModel
    let meeting: LibraryMeeting
    let momentCount: Int

    var body: some View {
        HStack(spacing: 10) {
            Button { model.stop() } label: {
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(ZirmetoTheme.onRecord)
                        .frame(width: 8, height: 8)
                        .accessibilityHidden(true)
                    Text(UXText.text((model.saving || meeting.state.lifecycle == .saving) ? "states.badge.saving" : "common.stop"))
                        .font(.system(size: 12, weight: .semibold))
                }
                .padding(.horizontal, 14)
                .frame(height: RecordingPaneMetrics.stopHeight)
                .foregroundStyle(ZirmetoTheme.onRecord)
                .background(ZirmetoTheme.record, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(model.saving || meeting.state.lifecycle == .saving || (!model.canStop && !model.frozen))
            .allowsHitTesting(!model.frozen)
            .accessibilityIdentifier("recording-page-stop")

            Button { model.markMoment() } label: {
                HStack(spacing: 5) {
                    Image(systemName: "bookmark")
                        .font(.system(size: 11.5, weight: .semibold))
                        .accessibilityHidden(true)
                    Text(UXText.text("moments.markDuringRecording"))
                        .font(.system(size: 12, weight: .semibold))
                    if momentCount > 0 {
                        Text(String(momentCount))
                            .font(.system(size: 11.5))
                            .foregroundStyle(ZirmetoTheme.ink2)
                            .monospacedDigit()
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: RecordingPaneMetrics.stopHeight)
                .foregroundStyle(ZirmetoTheme.ink)
                .background(ZirmetoTheme.controlFill, in: Capsule())
                .overlay { Capsule().stroke(ZirmetoTheme.cardStroke, lineWidth: 1) }
            }
            .buttonStyle(.plain)
            .disabled(!model.canMarkMoment && !model.frozen)
            .allowsHitTesting(!model.frozen)
            .help(UXText.text("moments.markDuringRecording"))
            .accessibilityLabel(UXText.text("moments.markDuringRecording"))
            .accessibilityIdentifier("recording-mark-moment")
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 44)
        .modifier(FloatingGlassCapsuleModifier())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("recording-bottom-dock")
    }
}

/// Live recording notices (disk low, mic permission, source problem, others fallback).
struct RecordingNoticesView: View {
    let model: RecordingPageModel
    let sourceProblem: Bool
    @Binding var explainingFallback: Bool
    @State private var recorder = RecordingController.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let line = model.owned?.diskMinutes.map({ UXText.text("errors.diskLow.line", ["n": String($0)]) }) ?? (model.native ? recorder.diskLine : nil) {
                Text(line)
                    .foregroundStyle(ZirmetoTheme.warningNotice)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let owned = model.owned, owned.presentation.failedSides.contains(.me) {
                CapturePermissionNotice(side: .me, refusal: owned.presentation.refusedSides[.me])
            }
            if sourceProblem {
                Text(UXText.text("recording.sourceProblem"))
                    .foregroundStyle(ZirmetoTheme.warningNotice)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("recording-source-problem")
            }
            if let owned = model.owned, owned.presentation.others && !owned.presentation.browserAlive,
               owned.presentation.failedSides.contains(.others) || owned.presentation.fallbackReason != nil {
                HStack(alignment: .top, spacing: 8) {
                    // D58.1: the permission line and its settings action only for a denial.
                    let failed = owned.presentation.failedSides.contains(.others)
                    let denied = failed && owned.presentation.othersDenied
                    Text(UXText.text(!failed ? "errors.othersFallback.line" : denied ? "errors.othersPermission.line" : "errors.deviceUnavailable.others"))
                        .fixedSize(horizontal: false, vertical: true)
                    if denied {
                        Button(UXText.text("errors.othersPermission.action")) { CaptureSettings.open(.others) }
                            .buttonStyle(PageSecondaryButtonStyle())
                            .controlSize(.small)
                    } else if !failed {
                        Button(UXText.text("errors.othersFallback.action")) { explainingFallback = true }
                            .buttonStyle(PageSecondaryButtonStyle())
                            .controlSize(.small)
                    }
                }
                .font(.system(size: 11.5))
                .foregroundStyle(ZirmetoTheme.ink2)
                .accessibilityIdentifier("recording-source-notice")
            }
        }
    }
}

private struct RecordingSourceRow: View {
    let model: RecordingPageModel
    let microphone: Bool
    var body: some View {
        let silent = microphone && model.microphoneSilent
        let enabled = microphone ? model.me : model.others
        let browser = model.owned?.presentation.browserAlive ?? model.meeting.isBrowserCapture
        let amber = ZirmetoTheme.warnInk
        return HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(UXText.text(microphone ? "common.yourMicrophone" : "common.theOthers")).fontWeight(.semibold).foregroundStyle(silent ? amber : ZirmetoTheme.primaryInk)
                if !enabled { Text(UXText.text("whatIsRecorded.othersHeard.none.title")).font(.system(size: 11.5)).foregroundStyle(ZirmetoTheme.ink2) }
                else if silent {
                    Text(UXText.text("errors.micSilentRow.line")).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(amber).fixedSize(horizontal: false, vertical: true)
                } else if !microphone {
                    HStack(spacing: 4) {
                        if browser { Image(systemName: "checkmark").accessibilityHidden(true) }
                        Text(UXText.text(browser ? (model.voiceCount > 0 ? "recording.others.browserVoices" : "common.listeningInsideBrowser") : "recordFirst.sound.title", ["n": String(model.voiceCount)]))
                    }.font(.system(size: 11.5)).foregroundStyle(ZirmetoTheme.ink2)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            RecordingSpectrogramStrip(controller: model.spectrogram, lane: microphone ? .me : .others, silent: model.microphoneSilent)
                .frame(width: 96, height: 32)
                .accessibilityRepresentation {
                    ProgressView(value: Double(max(0, min(1, microphone ? model.microphone : model.output))))
                        .accessibilityLabel(UXText.text(microphone ? "common.yourMicrophone" : "common.theOthers"))
                }.accessibilityIdentifier(microphone ? "recording-microphone-meter" : "recording-others-meter")
            if silent {
                Button(UXText.text("errors.micSilentRow.action")) {
                    if !model.frozen { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension?input")!) }
                }.buttonStyle(.plain).font(.system(size: 11.5, weight: .bold)).foregroundStyle(amber).frame(width: 58, height: 30)
                    .background(ZirmetoTheme.controlFill, in: RoundedRectangle(cornerRadius: 6))
                    .overlay { RoundedRectangle(cornerRadius: 6).stroke(ZirmetoTheme.cardStroke, lineWidth: 1) }.accessibilityIdentifier("recording-check-microphone")
                    .allowsHitTesting(!model.frozen)
            }
        }.padding(.horizontal, 16).padding(.vertical, 12).frame(minHeight: 62)
            .background(silent ? ZirmetoTheme.warnTint : Color.clear)
            .accessibilityElement(children: .contain)
    }
}

struct RecordingLevelMeter: View {
    let level: Float
    var silent = false
    let label: String
    var body: some View {
        GeometryReader { geometry in
            Capsule().fill(silent ? ZirmetoTheme.warnInk.opacity(0.2) : ZirmetoTheme.secondaryColor.opacity(0.18))
                .overlay(alignment: .leading) { Capsule().fill(silent ? ZirmetoTheme.warningNotice : ZirmetoTheme.primaryInk).frame(width: geometry.size.width * Double(max(0, min(1, level)))) }
        }.accessibilityRepresentation { ProgressView(value: Double(max(0, min(1, level)))).accessibilityLabel(label) }
    }
}

// D130 / L-47 drawn Mac values; keep the compact controls adjustable in one place.
private enum RecordingPaneMetrics {
    static let stripTimerSize: CGFloat = 17
    static let stopHeight: CGFloat = 30
}
