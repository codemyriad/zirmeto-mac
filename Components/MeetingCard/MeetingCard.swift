// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import SwiftUI

/// Neutral meeting card surface for desktop Library and Search lists (D-1199 item 32, D115 §6).
/// The host owns selection, keyboard navigation, context menus, and content.
struct MeetingCard<Content: View>: View {
    let isSelected: Bool
    var isContextMenuTarget: Bool = false
    var isPressed: Bool = false
    private let content: Content
    @Environment(\.colorScheme) private var scheme
    @Environment(\.appearsActive) private var appearsActive
    @State private var isHovered = false

    init(isSelected: Bool, isContextMenuTarget: Bool = false, isPressed: Bool = false, @ViewBuilder content: () -> Content) {
        self.isSelected = isSelected
        self.isContextMenuTarget = isContextMenuTarget
        self.isPressed = isPressed
        self.content = content()
    }

    enum Metrics {
        static var radius: CGFloat { 10 }
        static var horizontalPadding: CGFloat { 10 }
        static var verticalPadding: CGFloat { 8 }
        static var border: CGFloat { 1 }
        static var selectedBorder: CGFloat { 1.5 }
        static var interCardGap: CGFloat { 7 }
        static var restShadowRadius: CGFloat { 1 }
        static var restShadowY: CGFloat { 1 }
    }

    var body: some View {
        let dark = scheme == .dark
        let paint = MeetingCardPaint(
            dark: dark,
            selected: isSelected,
            hovered: isHovered,
            pressed: isPressed,
            windowActive: appearsActive
        )
        let shape = RoundedRectangle(cornerRadius: Metrics.radius, style: .continuous)
        let borderWidth: CGFloat = (isSelected || isPressed) ? Metrics.selectedBorder : Metrics.border
        content
            .foregroundStyle(Color(nsColor: paint.ink))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Metrics.horizontalPadding)
            .padding(.vertical, Metrics.verticalPadding)
            .padding(Metrics.border)
            .background {
                shape.fill(Color(nsColor: paint.fill))
                    .shadow(color: Color(nsColor: paint.shadow), radius: Metrics.restShadowRadius, y: Metrics.restShadowY)
            }
            .overlay {
                shape.strokeBorder(Color(nsColor: paint.border), lineWidth: borderWidth)
            }
            .overlay {
                if isContextMenuTarget {
                    shape
                        .strokeBorder(Color(nsColor: paint.ink), lineWidth: Metrics.selectedBorder)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(shape)
            .animation(.easeInOut(duration: 0.1), value: isHovered)
            .onHover { isHovered = $0 }
            .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Meeting card surface colours for rest, hover, pressed, selected (active & inactive) (D-1199 item 32).
struct MeetingCardPaint {
    let fill: NSColor
    let border: NSColor
    let ink: NSColor
    let shadow: NSColor

    init(
        dark: Bool,
        selected: Bool,
        hovered: Bool = false,
        pressed: Bool = false,
        windowActive: Bool = true
    ) {
        ink = ZirmetoTokens.inkEntry.resolvedNSColor(dark: dark)
        let restFill: NSColor = dark
            ? NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.045)
            : NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1.0)
        let restBorder: NSColor = dark
            ? NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.07)
            : NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.08)

        if pressed {
            fill = ink.withAlphaComponent(dark ? 0.28 : 0.18)
            border = ink
            shadow = .clear
        } else if selected {
            if windowActive {
                fill = ink.withAlphaComponent(dark ? 0.20 : 0.11)
                border = ink
                shadow = .clear
            } else {
                fill = restFill
                border = ink.withAlphaComponent(dark ? 0.78 : 0.68)
                shadow = dark ? .clear : NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.06)
            }
        } else if hovered {
            fill = dark
                ? NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.085)
                : ZirmetoTokens.cardRestEntry.resolvedNSColor(dark: false)
            border = dark
                ? NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.11)
                : NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.11)
            shadow = dark ? .clear : NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.06)
        } else {
            fill = restFill
            border = restBorder
            shadow = dark ? .clear : NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.06)
        }
    }

    #if DEBUG
    /// Validates D-1199 item 32 card state colours (rest, hover, active/inactive selection, pressed).
    static func nativeSelfTest() -> [String: Bool] {
        let restLight = MeetingCardPaint(dark: false, selected: false).fill
        let restDark = MeetingCardPaint(dark: true, selected: false).fill
        let hoverDark = MeetingCardPaint(dark: true, selected: false, hovered: true).fill
        let selectedDarkActive = MeetingCardPaint(dark: true, selected: true, windowActive: true).fill
        let selectedDarkInactive = MeetingCardPaint(dark: true, selected: true, windowActive: false).fill
        let pressedDark = MeetingCardPaint(dark: true, selected: true, pressed: true, windowActive: true).fill
        return [
            "meetingCardInkSelection": [false, true].allSatisfy { dark in
                let card = MeetingCardPaint(dark: dark, selected: true)
                return card.border == card.ink && card.fill == card.ink.withAlphaComponent(dark ? 0.20 : 0.11)
            },
            "meetingCardRestLightIsWhite": abs(restLight.redComponent - 1) < 0.01 && abs(restLight.alphaComponent - 1) < 0.01,
            "meetingCardRestDarkIsGlass": abs(restDark.alphaComponent - 0.045) < 0.01,
            "meetingCardHoverDarkLifts": hoverDark.alphaComponent > restDark.alphaComponent,
            "meetingCardSelectedActiveUsesAccentTint": abs(selectedDarkActive.alphaComponent - 0.20) < 0.01,
            "meetingCardSelectedInactiveKeepsRestFill": abs(selectedDarkInactive.alphaComponent - restDark.alphaComponent) < 0.005,
            "meetingCardPressedDeepensAccentTint": pressedDark.alphaComponent > selectedDarkActive.alphaComponent,
        ]
    }
    #endif
}
