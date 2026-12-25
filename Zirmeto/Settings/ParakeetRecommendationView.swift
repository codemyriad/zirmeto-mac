// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import ZirmetoLibrary
import ZirmetoModels

/// D-1662 / D-1666: Single explicit user-initiated setup offering Cohere Transcribe 2 Nano,
/// Nemotron diarization ("Tell speakers apart"), and CAM++ saved-voice recognition together
/// with dynamic total missing bytes, expandable breakdown, disk needs, and "Not now".
struct DefaultSpeechSetupView: View {
    @State private var models = SpeechModelController.shared
    let inSettings: Bool
    var horizontalPadding: CGFloat = 0
    var bottomPadding: CGFloat = 0
    var background: Color? = nil
    @State private var showBreakdown = false

    private var shouldShow: Bool {
        if models.setupBusy { return true }
        guard !models.setupPlan.isComplete, !models.setupPlan.components.isEmpty else { return false }
        return inSettings || models.showsSetupBanner
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if shouldShow {
                let plan = models.setupPlan
                let transferSize = DefaultSpeechSetupPlan.formatRoundedTransferSize(plan.remainingCompressedBytes)
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top, spacing: 14) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(UXText.mac("setup.title"))
                                .font(.system(size: 13, weight: .semibold))
                            Text(UXText.mac("setup.body"))
                                .font(.system(size: 12))
                                .foregroundStyle(ZirmetoTheme.ink2)
                                .fixedSize(horizontal: false, vertical: true)
                            if !inSettings {
                                Text(UXText.mac("setup.recordingKept"))
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(ZirmetoTheme.ink3)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: 8)
                        VStack(alignment: .trailing, spacing: 6) {
                            if models.setupBusy {
                                Button(UXText.text("common.cancel")) { models.cancelDefaultSetup() }
                                    .accessibilityIdentifier(inSettings ? "settings-setup-cancel" : "library-setup-cancel")
                            } else {
                                Button(
                                    UXText.mac(
                                        models.setupFailed ? "setup.retryButton" : "setup.downloadButton",
                                        ["size": transferSize]
                                    )
                                ) {
                                    models.downloadDefaultSetup()
                                }
                                .inkProminentButton()
                                .disabled(models.anyBusy)
                                .accessibilityIdentifier(inSettings ? "settings-setup-download" : "library-setup-download")
                                if !inSettings {
                                    Button(UXText.mac("setup.notNow")) { models.dismissSetupBanner() }
                                        .buttonStyle(.plain)
                                        .font(.system(size: 12))
                                        .foregroundStyle(ZirmetoTheme.ink2)
                                        .accessibilityIdentifier("library-setup-not-now")
                                }
                            }
                        }
                    }

                    if let progress = models.setupProgress {
                        VStack(alignment: .leading, spacing: 4) {
                            ProgressView(value: progress)
                                .transferProgressBar()
                                .accessibilityLabel(UXText.mac("setup.title"))
                            Text(UXText.text("models.status.downloading", ["percent": String(Int(progress * 100))]))
                                .font(.system(size: 11))
                                .foregroundStyle(ZirmetoTheme.ink2)
                        }
                    }

                    if let setupMessage = models.setupMessage {
                        Text(setupMessage)
                            .font(.system(size: 11.5))
                            .foregroundStyle(ZirmetoTheme.warnInk)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("default-setup-message")
                    }

                    if !plan.missingComponents.isEmpty {
                        DisclosureGroup(UXText.mac("setup.breakdown.toggle"), isExpanded: $showBreakdown) {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(plan.missingComponents, id: \.kind) { component in
                                    HStack {
                                        Text(componentLabel(component.kind))
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(ZirmetoTheme.ink)
                                        Spacer()
                                        Text(DefaultSpeechSetupPlan.formatRoundedTransferSize(component.compressedBytes))
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(ZirmetoTheme.ink2)
                                    }
                                }
                                Text(UXText.mac("setup.spaceNeeded", ["size": LibraryFormat.size(bytes: Int64(plan.peakSpaceRequired))]))
                                    .font(.system(size: 11))
                                    .foregroundStyle(ZirmetoTheme.ink3)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(.top, 2)
                            }
                            .padding(.top, 4)
                        }
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(ZirmetoTheme.ink2)
                        .accessibilityIdentifier(inSettings ? "settings-setup-breakdown" : "library-setup-breakdown")
                    }
                }
                .padding(14)
                .background(ZirmetoTheme.chipFill, in: RoundedRectangle(cornerRadius: 8))
                .padding(.horizontal, horizontalPadding)
                .background(background ?? .clear, ignoresSafeAreaEdges: [])
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(inSettings ? "settings-default-setup" : "library-default-setup")
                .padding(.bottom, bottomPadding)
            }
        }
    }

    private func componentLabel(_ kind: DefaultSpeechSetupPlan.ComponentKind) -> String {
        switch kind {
        case .cohereNano:
            return UXText.text("models.cohereNano.name")
        case .nemotronDiarization:
            return UXText.text("models.tellSpeakersApart.name")
        case .savedVoices:
            return UXText.text("models.recogniseVoices.name")
        }
    }
}

/// Preserved wrapper for Library/FirstRun call sites; renders the unified default setup card.
struct ParakeetRecommendationView: View {
    let afterFirst: Bool
    var horizontalPadding: CGFloat = 0
    var bottomPadding: CGFloat = 0
    var background: Color? = nil

    var body: some View {
        DefaultSpeechSetupView(
            inSettings: !afterFirst,
            horizontalPadding: horizontalPadding,
            bottomPadding: bottomPadding,
            background: background
        )
    }
}

/// The first mounted surface claims the persisted notice. Its local visibility
/// lasts until leaving that surface or switching away from Parakeet; relaunch cannot repeat it.
struct ParakeetDefaultNotice: View {
    @State private var models = SpeechModelController.shared
    var horizontalPadding: CGFloat = 0
    var bottomPadding: CGFloat = 0
    var background: Color? = nil
    @State private var visible = false
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if visible {
                Text(UXText.text("models.parakeetUltra.nowDefault"))
                    .font(.system(size: 12)).foregroundStyle(ZirmetoTheme.ink2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
                    .padding(.horizontal, horizontalPadding)
                    .background(background ?? .clear, ignoresSafeAreaEdges: [])
                    .accessibilityIdentifier("parakeet-now-default")
                    .padding(.bottom, bottomPadding)
            }
        }
        .onAppear { claim() }
        .onChange(of: models.canAnnounceDefault) { _, available in if available { claim() } }
        .onChange(of: models.usesParakeet) { _, selected in if !selected { visible = false } }
        .onDisappear { visible = false }
    }
    private func claim() {
        #if DEBUG
        if ProcessInfo.processInfo.environment["ZIRMETO_HOSTED_SCREENSHOTS"] == "1",
           LibraryLaunchContext.argument("-ZirmetoShowParakeetNotice") == "YES" {
            visible = true
            return
        }
        #endif
        if models.takeDefaultAnnouncement() { visible = true }
    }
}
