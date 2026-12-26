// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ZirmetoLibrary
import ZirmetoSpectrogram
import QuartzCore
import SwiftUI

/// Native macOS sidebar material (`HARMONY 10.14`, `L-42`: Mac keeps the native sidebar material;
/// `sidebar` / `sidebar-mac` are reference values for mocks and tests, never a sidebar fill).
struct NativeSidebarMaterial: NSViewRepresentable {
    final class BackdropView: NSVisualEffectView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func isAccessibilityElement() -> Bool { false }
    }

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = BackdropView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = .sidebar
        nsView.blendingMode = .behindWindow
        nsView.state = .active
    }
}

/// Tinted macOS 15 sidebar backdrop layering the panel colour
/// over `NativeSidebarMaterial` at `ZirmetoTheme.legacySidebarTintOpacity` so cards stay on top
/// with subtle wallpaper bleed without overwhelming legibility. Animates both material and tint
/// together on AppKit `NSAnimationContext` when `fadeDuration > 0` so no raw-material flash occurs.
struct LegacyTintedSidebarBackground: NSViewRepresentable {
    var isVisible: Bool = true
    var fadeDuration: TimeInterval = 0

    final class BackdropEffectView: NSVisualEffectView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func isAccessibilityElement() -> Bool { false }
    }

    final class TintedBackdropView: NSView {
        private let visualEffect = BackdropEffectView()
        private let tintView = NSView()
        private var lastIsVisible: Bool?

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            canDrawSubviewsIntoLayer = false

            visualEffect.material = .sidebar
            visualEffect.blendingMode = .behindWindow
            visualEffect.state = .active
            visualEffect.autoresizingMask = [.width, .height]
            visualEffect.frame = bounds
            addSubview(visualEffect)

            tintView.wantsLayer = true
            tintView.autoresizingMask = [.width, .height]
            tintView.frame = bounds
            addSubview(tintView)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func isAccessibilityElement() -> Bool { false }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            updateTintColor()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            updateTintColor()
        }

        override func layout() {
            super.layout()
            visualEffect.frame = bounds
            tintView.frame = bounds
        }

        func updateTintColor() {
            tintView.layer?.backgroundColor = ZirmetoTheme.nsLegacySidebarTint(for: effectiveAppearance).cgColor
        }

        func apply(isVisible: Bool, fadeDuration: TimeInterval) {
            updateTintColor()
            let target: CGFloat = isVisible ? 1.0 : 0.0
            if lastIsVisible == nil {
                lastIsVisible = isVisible
                if fadeDuration > 0 && isVisible {
                    visualEffect.alphaValue = 0.0
                    tintView.alphaValue = 0.0
                    Task { @MainActor [weak self] in
                        await Task.yield()
                        guard let self, self.lastIsVisible == true else { return }
                        self.animateBackdrop(to: 1.0, duration: fadeDuration)
                    }
                } else {
                    visualEffect.alphaValue = target
                    tintView.alphaValue = target
                }
                return
            }
            guard lastIsVisible != isVisible else { return }
            lastIsVisible = isVisible
            if fadeDuration > 0 {
                animateBackdrop(to: target, duration: fadeDuration)
            } else {
                visualEffect.alphaValue = target
                tintView.alphaValue = target
            }
        }

        private func animateBackdrop(to target: CGFloat, duration: TimeInterval) {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = duration
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                visualEffect.animator().alphaValue = target
                tintView.animator().alphaValue = target
            }
        }
    }

    func makeNSView(context: Context) -> TintedBackdropView {
        let view = TintedBackdropView()
        view.apply(isVisible: isVisible, fadeDuration: fadeDuration)
        return view
    }

    func updateNSView(_ nsView: TintedBackdropView, context: Context) {
        nsView.apply(isVisible: isVisible, fadeDuration: fadeDuration)
    }
}

/// Semantic colour roles for the macOS app, backed by `ZirmetoTokens`.
enum ZirmetoTheme {
    /// All decided roles from `brand/tokens.json` are wired in Phase 1 WP1: Foundations.
    static let unappliedDecidedTokens: Set<String> = []

    private static func adaptiveNS(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light }
    }

    // Scene tint: ignore macOS system accent colour (L-06, L-18, L-39)
    static let sceneTint: Color? = ZirmetoTokens.accent

    // Grounds, surfaces & text fields (L-16, L-17, L-18, L-19, L-42; HARMONY 10.9, 10.14)
    static let paneGround = ZirmetoTokens.ground
    static let nsPaneGround: NSColor = ZirmetoTokens.ns.ground
    static let windowGround = ZirmetoTokens.ground
    static let surface = ZirmetoTokens.surface
    /// First-run, meeting & recording page background (D-1199 item 33, D-1565): light mode stays
    /// white (`surface`), dark mode uses `ground` (`#110C08`).
    static let nsMeetingPageBackground: NSColor = adaptiveNS(
        light: ZirmetoTokens.surfaceEntry.resolvedNSColor(dark: false),
        dark: ZirmetoTokens.groundEntry.resolvedNSColor(dark: true)
    )
    static let meetingPageBackground = Color(nsColor: nsMeetingPageBackground)
    static let raised = ZirmetoTokens.raised
    static let subtleWash = ZirmetoTokens.sunken
    static let cardRest = ZirmetoTokens.cardRest
    static let controlFill = ZirmetoTokens.surface
    static let field = ZirmetoTokens.field
    static let nsField: NSColor = ZirmetoTokens.ns.field
    static let fieldLine = ZirmetoTokens.fieldLine
    static let nsFieldLine: NSColor = ZirmetoTokens.ns.fieldLine
    /// Mock/test reference values only (HARMONY 10.14: live Mac sidebars use `NativeSidebarMaterial`).
    static let sidebarReference = ZirmetoTokens.sidebar
    static let sidebarGnomeReference = ZirmetoTokens.sidebarGnome
    static let sidebarMacReference = ZirmetoTokens.sidebarMac
    /// Tunable opacity for the macOS 15 sidebar tint over `NativeSidebarMaterial` (D-1199, Alex 4 Dec).
    static let legacySidebarTintOpacity: Double = 0.60
    private static let legacySidebarPanelLight: NSColor = {
        let base = ZirmetoTokens.sidebarEntry.resolvedNSColor(dark: false)
        let surface = ZirmetoTokens.surfaceEntry.resolvedNSColor(dark: false)
        return base.blended(withFraction: 0.53, of: surface) ?? base
    }()
    private static let legacySidebarPanelDark: NSColor = {
        let base = ZirmetoTokens.sidebarEntry.resolvedNSColor(dark: true)
        let ground = ZirmetoTokens.groundEntry.resolvedNSColor(dark: true)
        return base.blended(withFraction: 0.27, of: ground) ?? base
    }()
    static let legacySidebarTint = Color(nsColor: adaptiveNS(
        light: legacySidebarPanelLight,
        dark: legacySidebarPanelDark
    )).opacity(legacySidebarTintOpacity)
    static func nsLegacySidebarTint(for appearance: NSAppearance) -> NSColor {
        let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let panel = dark ? legacySidebarPanelDark : legacySidebarPanelLight
        return panel.withAlphaComponent(legacySidebarTintOpacity)
    }

    // Neutral pills & secondary buttons: `ink` at 10% over whatever is behind (L-46, L-54; HARMONY 10.15)
    static let neutralPillFill = ZirmetoTokens.ink.opacity(0.10)
    static let nsNeutralPillFill = adaptiveNS(
        light: ZirmetoTokens.inkEntry.resolvedNSColor(dark: false).withAlphaComponent(0.10),
        dark: ZirmetoTokens.inkEntry.resolvedNSColor(dark: true).withAlphaComponent(0.10)
    )
    static let nsChipFill: NSColor = nsNeutralPillFill
    static let chipFill = neutralPillFill
    static let ratePillFill = neutralPillFill

    // Lines & borders (L-16, L-18, L-42)
    static let cardStroke = ZirmetoTokens.line
    static let modelCardStroke = ZirmetoTokens.line
    static let tagStroke = ZirmetoTokens.line
    static let secondaryTagStroke = ZirmetoTokens.line
    static let lineSoft = ZirmetoTokens.lineSoft
    static let nsSeparator: NSColor = ZirmetoTokens.ns.line

    // Inks & placeholders (L-16, L-18, L-36, L-42; HARMONY 10.8)
    static let ink = ZirmetoTokens.ink
    static let nsInk: NSColor = ZirmetoTokens.ns.ink
    static let primaryInk = ZirmetoTokens.ink
    static let ink2 = ZirmetoTokens.ink2
    static let secondaryInk = ZirmetoTokens.ink2
    static let secondaryColor = ZirmetoTokens.ink2
    static let ink3 = ZirmetoTokens.ink3
    static let nsInk2: NSColor = ZirmetoTokens.ns.ink2
    static let nsInk3: NSColor = ZirmetoTokens.ns.ink3
    static let nsUpcomingWordInk: NSColor = ZirmetoTokens.ns.ink3
    static func nsInactiveChipFill(dark: Bool) -> NSColor {
        ZirmetoTokens.inkEntry.resolvedNSColor(dark: dark).withAlphaComponent(0.10)
    }

    // D125 reserves colour for progress bars, recording, speakers and status.
    static let progress = ZirmetoTokens.progress
    static let sheetEdge = ZirmetoTokens.ink.opacity(0.14)
    static let sheetWell = Color(nsColor: adaptiveNS(
        light: ZirmetoTokens.sunkenEntry.resolvedNSColor(dark: false),
        dark: ZirmetoTokens.fieldEntry.resolvedNSColor(dark: true)
    ))
    static let accent = ZirmetoTokens.accent
    static let nsAccent: NSColor = ZirmetoTokens.ns.accent
    static let accentStrong = ZirmetoTokens.accentStrong
    static let onAccent = ZirmetoTokens.onAccent
    static let onAccentDim = ZirmetoTokens.onAccent.opacity(0.82)
    static let accentInk = ZirmetoTokens.accentInk
    static let accentTint = ZirmetoTokens.accentTint
    static let activeModelWash = ZirmetoTokens.accentTint
    static let listeningRowWash = ZirmetoTokens.accent.opacity(0.08)
    static let selectedOptionWash = ZirmetoTokens.accentTint

    // Highlights (L-24)
    static let highlight = ZirmetoTokens.highlight
    static let nsHighlight: NSColor = ZirmetoTokens.ns.highlight
    static let nsSearchHighlight: NSColor = ZirmetoTokens.ns.highlight
    static let nsHighlightInk: NSColor? = ZirmetoTokens.ns.highlightInk
    static let nsSelectedSearchHighlight = adaptiveNS(
        light: ZirmetoTokens.onAccentEntry.resolvedNSColor(dark: false).withAlphaComponent(0.28),
        dark: ZirmetoTokens.onAccentEntry.resolvedNSColor(dark: true).withAlphaComponent(0.14)
    )
    static func nsLegacyMatchFill(dark: Bool, isCurrent: Bool) -> NSColor {
        (isCurrent ? ZirmetoTokens.inkEntry : ZirmetoTokens.highlightEntry).resolvedNSColor(dark: dark)
    }

    // Record & spectrogram roles (L-07, L-20; HARMONY 10.2, 10.3)
    static let nsRecord: NSColor = ZirmetoTokens.ns.record
    static let record = ZirmetoTokens.record
    static let recordHover: Color = {
        let base = ZirmetoTokens.recordEntry.resolvedNSColor(dark: false).usingColorSpace(.sRGB) ?? ZirmetoTokens.ns.record
        let white = ZirmetoTokens.onRecordEntry.resolvedNSColor(dark: false).usingColorSpace(.sRGB) ?? NSColor.white
        return Color(nsColor: base.blended(withFraction: 0.10, of: white) ?? base)
    }()
    static let recordPressed: Color = {
        let base = ZirmetoTokens.recordEntry.resolvedNSColor(dark: false).usingColorSpace(.sRGB) ?? ZirmetoTokens.ns.record
        let black = NSColor.black.usingColorSpace(.sRGB) ?? NSColor.black
        return Color(nsColor: base.blended(withFraction: 0.12, of: black) ?? base)
    }()
    static let nsRecordInk: NSColor = ZirmetoTokens.ns.recordInk
    static let recordInk = ZirmetoTokens.recordInk
    static let recordTint = ZirmetoTokens.recordTint
    static let onRecord = ZirmetoTokens.onRecord
    static let nsOnRecord: NSColor = ZirmetoTokens.ns.onRecord
    static func nsLivePillInk(dark: Bool) -> NSColor {
        ZirmetoTokens.recordInkEntry.resolvedNSColor(dark: dark)
    }
    static func nsLivePillStopFill(dark: Bool) -> NSColor {
        ZirmetoTokens.recordEntry.resolvedNSColor(dark: dark)
    }
    static func nsLivePillWash(dark: Bool) -> NSColor {
        ZirmetoTokens.recordTintEntry.resolvedNSColor(dark: dark)
    }
    static let spectrogramColors = SpectrogramThemeColors(
        pillInkLight: ZirmetoTokens.recordInkEntry.lightRGB,
        pillInkDark: ZirmetoTokens.recordInkEntry.darkRGB,
        rowInkLight: ZirmetoTokens.inkEntry.lightRGB,
        rowInkDark: ZirmetoTokens.inkEntry.darkRGB,
        pillSilentLight: ZirmetoTokens.warnInkEntry.lightRGB,
        pillSilentDark: ZirmetoTokens.warnInkEntry.darkRGB,
        rowSilentLight: ZirmetoTokens.warnInkEntry.lightRGB,
        rowSilentDark: ZirmetoTokens.warnInkEntry.darkRGB
    )

    // Status, destructive/success fills & inverse roles (L-16, L-26, L-37, L-38, L-40, L-46; HARMONY 10.4–10.7, 10.15)
    static let warnInk = ZirmetoTokens.warnInk
    static let warnTint = ZirmetoTokens.warnTint
    static let inlineWarnInk = ZirmetoTokens.warnInk
    static let inlineWarnTint = ZirmetoTokens.warnTint
    static let warningNotice = ZirmetoTokens.warnInk
    static let neutralInk = ZirmetoTokens.neutralInk
    static let neutralTint = ZirmetoTokens.neutralTint
    static let success = ZirmetoTokens.success
    static let successTint = ZirmetoTokens.successTint
    static let successFill = ZirmetoTokens.successFill
    static let stepDoneFill = ZirmetoTokens.successFill
    static let onSuccess = ZirmetoTokens.onRecord
    static let error = ZirmetoTokens.error
    static let errorTint = ZirmetoTokens.errorTint
    static let errorFill = ZirmetoTokens.errorFill
    static let nsErrorFill: NSColor = ZirmetoTokens.ns.errorFill
    static let onErrorFill = ZirmetoTokens.onRecord
    static let inverse = ZirmetoTokens.inverse
    static let onInverse = ZirmetoTokens.onInverse
    static let inverseAccent = ZirmetoTokens.inverseAccent
    static let scrim = ZirmetoTokens.scrim
    static let shadow = ZirmetoTokens.shadow
    /// Floating sidebar right-edge-only shadow (D-1199 item 11: rgba(20,22,28,.16) light, rgba(0,0,0,.55) dark).
    static let floatingSidebarRightShadow: Color = {
        let light = ZirmetoTokens.inkEntry.resolvedNSColor(dark: false)
            .blended(withFraction: 0.38, of: ZirmetoTokens.groundEntry.resolvedNSColor(dark: true))
            ?? ZirmetoTokens.shadowEntry.resolvedNSColor(dark: false)
        let dark = ZirmetoTokens.shadowEntry.resolvedNSColor(dark: true)
        return Color(nsColor: adaptiveNS(
            light: light.withAlphaComponent(0.16),
            dark: dark.withAlphaComponent(0.55)
        ))
    }()
    static let toastUsesInverse = true

    // Speaker & avatar roles (L-14, L-41; HARMONY 10.10–10.12)
    static func speakerSlot(colourIndex: Int, unnamed: Bool) -> Int {
        guard !unnamed else { return 0 }
        return ((colourIndex % 6) + 6) % 6 + 1
    }

    static func speakerSlot(_ speaker: MeetingSpeaker?) -> Int {
        guard let speaker else { return 0 }
        let unnamed = speaker.provenance == .unnamed
            || (speaker.provenance == nil && speaker.name == nil && speaker.label == nil)
        return speakerSlot(colourIndex: speaker.colourIndex, unnamed: unnamed)
    }

    /// Saved-voice avatar/ink slot (HARMONY 10.12, L-41): assigned once in 0-based save order, invariant under sorting.
    static func savedVoiceSlot(saveOrder: Int) -> Int {
        ((saveOrder % 6) + 6) % 6 + 1
    }

    private static let speakerInks: [Color] = [
        ZirmetoTokens.speaker0,
        ZirmetoTokens.speaker1,
        ZirmetoTokens.speaker2,
        ZirmetoTokens.speaker3,
        ZirmetoTokens.speaker4,
        ZirmetoTokens.speaker5,
        ZirmetoTokens.speaker6,
    ]

    private static let nsSpeakerInks: [NSColor] = [
        ZirmetoTokens.ns.speaker0,
        ZirmetoTokens.ns.speaker1,
        ZirmetoTokens.ns.speaker2,
        ZirmetoTokens.ns.speaker3,
        ZirmetoTokens.ns.speaker4,
        ZirmetoTokens.ns.speaker5,
        ZirmetoTokens.ns.speaker6,
    ]

    private static let speakerWashes: [Color] = [
        ZirmetoTokens.avatar0,
        ZirmetoTokens.avatar1,
        ZirmetoTokens.avatar2,
        ZirmetoTokens.avatar3,
        ZirmetoTokens.avatar4,
        ZirmetoTokens.avatar5,
        ZirmetoTokens.avatar6,
    ]

    private static let nsSpeakerWashes: [NSColor] = [
        ZirmetoTokens.ns.avatar0,
        ZirmetoTokens.ns.avatar1,
        ZirmetoTokens.ns.avatar2,
        ZirmetoTokens.ns.avatar3,
        ZirmetoTokens.ns.avatar4,
        ZirmetoTokens.ns.avatar5,
        ZirmetoTokens.ns.avatar6,
    ]

    static func speakerInk(_ speaker: MeetingSpeaker?) -> Color {
        speakerInks[speakerSlot(speaker)]
    }

    static func nsSpeakerInk(_ speaker: MeetingSpeaker?) -> NSColor {
        nsSpeakerInks[speakerSlot(speaker)]
    }

    static func speakerWash(_ speaker: MeetingSpeaker?) -> Color {
        speakerWashes[speakerSlot(speaker)]
    }

    static func nsSpeakerWash(_ speaker: MeetingSpeaker?) -> NSColor {
        nsSpeakerWashes[speakerSlot(speaker)]
    }

    static func speakerInk(colourIndex: Int, unnamed: Bool = false) -> Color {
        speakerInks[speakerSlot(colourIndex: colourIndex, unnamed: unnamed)]
    }

    static func nsSpeakerInk(colourIndex: Int, unnamed: Bool = false) -> NSColor {
        nsSpeakerInks[speakerSlot(colourIndex: colourIndex, unnamed: unnamed)]
    }

    static func savedVoiceInk(saveOrder: Int) -> Color {
        speakerInks[savedVoiceSlot(saveOrder: saveOrder)]
    }

    static func savedVoiceWash(saveOrder: Int) -> Color {
        speakerWashes[savedVoiceSlot(saveOrder: saveOrder)]
    }
}

/// High-contrast pill button style for inverse toasts (`inverse` + `inverse-accent`, L-16/L-39/L-42)
/// and warning banners (`warn-tint` + `warn-ink`), avoiding AppKit `.bordered` label mismatch in dark mode.
struct ToastButtonStyle: ButtonStyle {
    var warning: Bool = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let useInverse = !warning && ZirmetoTheme.toastUsesInverse
        let fg = warning ? ZirmetoTheme.warnInk : (useInverse ? ZirmetoTheme.inverseAccent : ZirmetoTheme.ink)
        let fillBase = warning ? ZirmetoTheme.warnInk : (useInverse ? ZirmetoTheme.onInverse : ZirmetoTheme.ink)
        configuration.label
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(fg)
            .padding(.horizontal, 10)
            .frame(minHeight: 24)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(fillBase.opacity(configuration.isPressed ? 0.22 : 0.12))
            )
            .opacity(isEnabled ? 1 : 0.45)
    }
}

/// Secondary button style for page actions ("Transcribe again", "Open System Settings",
/// "Try again", "Check", etc.; D-1197 item 15). Drawn by the app using fixed token colours
/// so it stays identical in active and inactive windows in both light and dark mode.
struct PageSecondaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlSize) private var controlSize

    func makeBody(configuration: Configuration) -> some View {
        let small = controlSize == .small || controlSize == .mini
        let fontSize: CGFloat = small ? 11.5 : 13
        let horizontalPadding: CGFloat = small ? 10 : 14
        let height: CGFloat = small ? 24 : 30
        configuration.label
            .font(.system(size: fontSize, weight: .semibold))
            .foregroundStyle(ZirmetoTheme.accentInk)
            .padding(.horizontal, horizontalPadding)
            .frame(minHeight: height)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(ZirmetoTheme.accent.opacity(configuration.isPressed ? 0.18 : 0.10))
            )
            .contentShape(RoundedRectangle(cornerRadius: 6))
            .opacity(isEnabled ? 1 : 0.45)
    }
}

private struct InkProminentButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlSize) private var controlSize

    func makeBody(configuration: Configuration) -> some View {
        let small = controlSize == .small || controlSize == .mini
        let height: CGFloat = small ? 24 : (controlSize == .large ? 34 : 30)
        let shape = RoundedRectangle(cornerRadius: 6)
        configuration.label
            .font(.system(size: small ? 11.5 : 13, weight: .semibold))
            .foregroundStyle(isEnabled ? ZirmetoTheme.onAccent : ZirmetoTheme.ink2)
            .padding(.horizontal, small ? 10 : 14)
            .frame(minHeight: height)
            .background(shape.fill(isEnabled ? ZirmetoTheme.ink : ZirmetoTheme.neutralPillFill))
            .contentShape(shape)
            .opacity(configuration.isPressed ? 0.85 : 1)
    }
}

extension View {
    func inkProminentButton() -> some View {
        buttonStyle(InkProminentButtonStyle())
    }

    func centerSheetSurface() -> some View {
        background(ZirmetoTheme.raised)
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(ZirmetoTheme.sheetEdge, lineWidth: 1)
                    .allowsHitTesting(false)
            }
    }

    func transferProgressBar() -> some View {
        progressViewStyle(TransferProgressStyle())
    }

    /// Keep native switch sizing, focus, dragging, and accessibility. The system
    /// thumb stays white even on birch, so paint the on state over the control.
    func inkSwitch(isOn: Bool) -> some View {
        modifier(InkSwitchModifier(isOn: isOn))
    }
}

private struct InkSwitchModifier: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled
    let isOn: Bool

    func body(content: Content) -> some View {
        content.overlay {
            if isOn {
                Capsule().fill(ZirmetoTheme.ink)
                    .overlay(alignment: .trailing) {
                        Circle().fill(ZirmetoTheme.onAccent).aspectRatio(1, contentMode: .fit).padding(2)
                    }
                    .opacity(isEnabled ? 1 : 0.45)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

private struct TransferProgressStyle: ProgressViewStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        if let fraction = configuration.fractionCompleted {
            ProgressView(configuration).progressViewStyle(.linear)
                .mask(Color.clear) // Preserve native measurements and accessible value.
                .overlay {
                    GeometryReader { proxy in
                        Capsule().fill(ZirmetoTokens.line)
                            .overlay(alignment: .leading) {
                                Rectangle().fill(ZirmetoTheme.progress)
                                    .frame(width: proxy.size.width * min(1, max(0, fraction)))
                            }
                            .clipShape(Capsule())
                            .frame(height: min(4, proxy.size.height))
                            .frame(maxHeight: .infinity)
                    }
                }
        } else {
            Capsule().fill(ZirmetoTokens.line)
                .frame(idealHeight: 4, maxHeight: 4)
                .overlay {
                    GeometryReader { proxy in
                        TimelineView(.animation(paused: reduceMotion)) { context in
                            let phase = context.date.timeIntervalSinceReferenceDate * .pi
                            let position = reduceMotion ? 0.5 : CGFloat((1 - cos(phase)) / 2)
                            let width = proxy.size.width / 3
                            Capsule().fill(ZirmetoTheme.progress)
                                .frame(width: width)
                                .offset(x: (proxy.size.width - width) * position)
                        }
                    }
                }
                .accessibilityRepresentation { ProgressView(configuration).progressViewStyle(.circular) }
        }
    }
}
