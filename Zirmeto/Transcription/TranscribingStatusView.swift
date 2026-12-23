// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ZirmetoLibrary
import SwiftUI
import IOKit.ps

/// Keeps `Space` bound to audio Play/Pause when opening the details popover or hiding
/// `TranscribingStatusView` on stop/finish (L-45 / D121).
@MainActor enum TranscribingFocusSafety {
    static let popoverWindowIdentifier = "zirmeto-transcribing-details-popover"
    private static let protectedActionIDs: Set<String> = [
        "meeting-write-down",
        "meeting-stop-transcription",
        "transcribing-details",
        "transcribing-stop-keep-progress"
    ]

    static func clearPopoverInitialFocus(in window: NSWindow) {
        window.setAccessibilityIdentifier(popoverWindowIdentifier)
        window.initialFirstResponder = nil
        if window.firstResponder is NSText { return }
        if window.firstResponder !== window {
            window.makeFirstResponder(nil)
        }
    }

    /// Clears fallback button focus on the library window when `TranscribingStatusView`
    /// stops or hides, without disturbing active text editing or sidebar navigation.
    static func clearFallbackActionFocus(in window: NSWindow?) {
        guard let window else { return }
        if window.firstResponder is NSText || window.firstResponder is NSTableView {
            return
        }
        if let button = window.firstResponder as? NSButton {
            let id = button.accessibilityIdentifier()
            if id.isEmpty || protectedActionIDs.contains(id) {
                window.makeFirstResponder(nil)
                return
            }
        }
        if let focused = window.contentView?.accessibilityFocusedUIElement as? NSAccessibilityProtocol,
           focused.accessibilityRole() == .button {
            let id = focused.accessibilityIdentifier() ?? ""
            if id.isEmpty || protectedActionIDs.contains(id) {
                window.makeFirstResponder(nil)
            }
        }
    }

    static var libraryWindow: NSWindow? {
        NSApp.windows.first { $0.accessibilityIdentifier() == "zirmeto-library-window" } ?? NSApp.keyWindow
    }
}

/// Prevents the details `NSPopover` from auto-focusing `Stop and keep progress` on open
/// while keeping `Tab` navigation and VoiceOver intact.
private struct TranscribingPopoverFocusGuard: NSViewRepresentable {
    func makeNSView(context: Context) -> GuardView { GuardView() }
    func updateNSView(_ nsView: GuardView, context: Context) {}

    final class GuardView: NSView {
        private var keyObserver: NSObjectProtocol?
        private var didClearOnKey = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeObserver()
            didClearOnKey = false
            guard let window else { return }
            MainActor.assumeIsolated {
                TranscribingFocusSafety.clearPopoverInitialFocus(in: window)
            }
            keyObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification,
                object: window,
                queue: .main
            ) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    guard let self, let window, !self.didClearOnKey else { return }
                    self.didClearOnKey = true
                    TranscribingFocusSafety.clearPopoverInitialFocus(in: window)
                    self.removeObserver()
                }
            }
            DispatchQueue.main.async { [weak self, weak window] in
                MainActor.assumeIsolated {
                    guard let self, let window, !self.didClearOnKey else { return }
                    TranscribingFocusSafety.clearPopoverInitialFocus(in: window)
                }
            }
        }

        private func removeObserver() {
            if let keyObserver {
                NotificationCenter.default.removeObserver(keyObserver)
                self.keyObserver = nil
            }
        }

        deinit {
            if let keyObserver {
                NotificationCenter.default.removeObserver(keyObserver)
            }
        }
    }
}

/// Status belongs to the meeting pane; the Library keeps its compact row badge.
struct TranscribingStatusView: View {
    let meeting: LibraryMeeting
    var horizontalPadding: CGFloat = 28
    @State private var showingDetails = false
    @State private var queue = TranscriptionQueue.shared
    @State private var move = LibraryMoveCoordinator.shared
    @State private var batteryPercentAtFinish: Int?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var attemptSnapshot: TranscriptionAttemptSnapshot? {
        queue.attemptSnapshot(for: meeting.folder)
    }

    private var presentation: TranscribingPresentation {
        .init(state:meeting.state, readOnly:meeting.metadataReadOnly,
              wordCount:meeting.transcriptItems.count, durationMs:meeting.durationMs,
              batteryPercentAtFinish:batteryPercentAtFinish,
              progress:attemptSnapshot?.progress,
              hasPartialProgress:meeting.hasPartialTranscriptProgress,
              retainedAudioDoneMs:meeting.retainedAudioDoneMs > 0 ? meeting.retainedAudioDoneMs : nil,
              attemptResuming:attemptSnapshot?.resuming ?? false,
              language:UXText.language, locale:UXText.locale)
    }
    private var stopDisabled: Bool {
        !presentation.canStop || move.busy || queue.isStopping(meeting.folder)
    }
    private func stop() {
        showingDetails = false
        let window = TranscribingFocusSafety.libraryWindow
        TranscribingFocusSafety.clearFallbackActionFocus(in: window)
        Task { @MainActor in
            await Task.yield()
            TranscribingFocusSafety.clearFallbackActionFocus(in: window)
        }
        queue.stop(meeting)
    }
    var body: some View {
        VStack(alignment:.leading, spacing:10) {
            HStack(spacing:10) {
                StatusSpinner(ink:ZirmetoTheme.ink,size:12).accessibilityHidden(true)
                statusText.monospacedDigit()
                    .accessibilityIdentifier("transcribing-status")
                Button { showingDetails.toggle() } label: {
                    Image(systemName:"chevron.down").frame(width:28,height:28)
                }.buttonStyle(.plain)
                    .accessibilityLabel(UXText.text("transcribing.details.a11y"))
                    .accessibilityIdentifier("transcribing-details")
                    .popover(isPresented:$showingDetails, arrowEdge:.bottom) {
                        details.presentationBackground(ZirmetoTheme.raised)
                    }
                Spacer(minLength:8)
                if presentation.canStop {
                    Button(UXText.text("common.stop"), action:stop)
                        .buttonStyle(.plain).fontWeight(.semibold)
                        .padding(.horizontal,12).padding(.vertical,5)
                        .background(ZirmetoTheme.chipFill,in:Capsule())
                        .disabled(stopDisabled).accessibilityIdentifier("meeting-stop-transcription")
                }
            }
            if let fraction = presentation.progressFraction {
                ProgressView(value: fraction, total: 1.0)
                    .transferProgressBar()
                    .frame(height: 3)
                    .accessibilityLabel(presentation.status)
                    .accessibilityIdentifier("transcribing-progress-bar")
            } else {
                ProgressView().transferProgressBar()
                    .frame(height:3).accessibilityLabel(presentation.status)
            }
        }.padding(.horizontal,horizontalPadding).padding(.vertical,14)
            .font(.system(size:13)).foregroundStyle(ZirmetoTheme.ink)
            .accessibilityElement(children:.contain).accessibilityIdentifier("transcribing-controls")
            .onChange(of:meeting.libraryKey) { _,_ in showingDetails = false }
            .task(id:meeting.state.etaMinutes) {
                batteryPercentAtFinish = nil
                let eta = meeting.state.etaMinutes
                let estimate = await Task.detached { TranscribingBattery.estimate(etaMinutes:eta) }.value
                guard !Task.isCancelled else { return }
                batteryPercentAtFinish = estimate
            }
    }
    private var statusText: Text {
        if let etaSubtitle = presentation.etaSubtitle {
            return Text(presentation.heading).fontWeight(.semibold).foregroundColor(ZirmetoTheme.ink)
                + Text(" · " + etaSubtitle).foregroundColor(ZirmetoTheme.ink2)
        }
        return Text(presentation.status).fontWeight(.semibold).foregroundColor(ZirmetoTheme.ink)
    }
    @ViewBuilder
    private func stepIcon(_ state: TranscribingPresentation.StepState) -> some View {
        switch state {
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(ZirmetoTheme.ink)
                .frame(width: 12, height: 12)
                .accessibilityHidden(true)
        case .active:
            if reduceMotion {
                Image(systemName: "circle.inset.filled")
                    .font(.system(size: 11))
                    .foregroundStyle(ZirmetoTheme.ink)
                    .frame(width: 12, height: 12)
                    .accessibilityHidden(true)
            } else {
                StatusSpinner(ink: ZirmetoTheme.ink, size: 11)
                    .frame(width: 12, height: 12)
                    .accessibilityHidden(true)
            }
        case .upcoming:
            Image(systemName: "circle")
                .font(.system(size: 10))
                .foregroundStyle(ZirmetoTheme.ink3)
                .frame(width: 12, height: 12)
                .accessibilityHidden(true)
        }
    }
    private var details: some View {
        VStack(alignment:.leading, spacing:18) {
            Text(presentation.heading).font(.headline).accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("transcribing-details-heading")
            Grid(alignment:.leading, horizontalSpacing:24, verticalSpacing:14) {
                GridRow {
                    metric(presentation.primaryStatLabelKey, value:presentation.primaryStatValue)
                    metric("transcribing.stat.timeLeft",value:presentation.timeLeft)
                }
                GridRow {
                    metric("transcribing.stat.wordsSoFar",value:presentation.wordsSoFar)
                    metric("transcribing.stat.batteryAtFinish",value:presentation.batteryAtFinish)
                }
            }
            Divider()
            VStack(alignment:.leading, spacing:10) {
                ForEach(presentation.visibleSteps) { step in
                    HStack(spacing:8) {
                        stepIcon(step.state)
                        Text(UXText.text(step.key))
                            .fontWeight(step.state == .active ? .semibold : .regular)
                    }
                    .foregroundStyle(step.state == .active ? ZirmetoTheme.ink : ZirmetoTheme.ink2)
                    .accessibilityElement(children:.combine)
                    .accessibilityIdentifier("transcribing-step-\(step.stage.rawValue)")
                }
            }
            if presentation.canStop {
                Button(UXText.text("transcribing.stopAndKeepProgress"),action:stop)
                    .buttonStyle(.plain).fontWeight(.semibold)
                    .padding(.horizontal,12).padding(.vertical,8)
                    .background(ZirmetoTheme.chipFill,in:Capsule())
                    .disabled(stopDisabled).accessibilityIdentifier("transcribing-stop-keep-progress")
            }
            Text(UXText.text("transcribing.backgroundNote"))
                .font(.system(size:11.5)).foregroundStyle(ZirmetoTheme.ink2)
                .fixedSize(horizontal:false,vertical:true)
        }.padding(20).frame(width:340).font(.system(size:13))
            .foregroundStyle(ZirmetoTheme.ink).background(ZirmetoTheme.raised)
            .background(TranscribingPopoverFocusGuard())
            .accessibilityElement(children:.contain)
            .accessibilityLabel(UXText.text("transcribing.details.a11y"))
            .accessibilityIdentifier("transcribing-details-popover")
    }
    private func metric(_ id: String, value: String) -> some View {
        VStack(alignment:.leading,spacing:4) {
            Text(UXText.text(id)).font(.system(size:11.5)).foregroundStyle(ZirmetoTheme.ink2)
            Text(value).monospacedDigit().fontWeight(.semibold)
        }.accessibilityElement(children:.combine).accessibilityIdentifier(id)
    }
}

private enum TranscribingBattery {
    /// System power-source queries run off the UI actor. Only a discharging
    /// internal battery with a valid system runtime estimate supports projection.
    static func estimate(etaMinutes: Int64?) -> Int? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        let remaining = IOPSGetTimeRemainingEstimate()
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(info,source)?.takeUnretainedValue() as? [String:Any],
                  description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  description[kIOPSPowerSourceStateKey] as? String == kIOPSBatteryPowerValue,
                  let charge = description[kIOPSCurrentCapacityKey] as? Double,
                  let capacity = description[kIOPSMaxCapacityKey] as? Double, capacity > 0 else { continue }
            return TranscribingPresentation.batteryAtFinish(etaMinutes:etaMinutes,
                chargePercent:100 * charge / capacity,secondsRemaining:remaining)
        }
        return nil
    }
}
