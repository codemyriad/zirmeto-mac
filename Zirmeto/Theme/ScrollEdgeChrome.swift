// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import SwiftUI

/// L-32 (D-1011): macOS 26 soft top scroll-edge chrome for sidebar lists, search results,
/// and the meeting/recording panes, with zero drawn permanent header hairlines on older macOS.
enum ScrollEdgeChrome {
    @MainActor
    static func configureUnifiedWindow(_ window: NSWindow) {
        if window.toolbarStyle != .unified {
            window.toolbarStyle = .unified
        }
        if window.titlebarSeparatorStyle != .none {
            window.titlebarSeparatorStyle = .none
        }
    }

    @MainActor
    static func suppressTitlebarHairline(_ window: NSWindow?) {
        guard let window, window.titlebarSeparatorStyle != .none else { return }
        window.titlebarSeparatorStyle = .none
    }
}

#if DEBUG
private struct ForceLegacyScrollEdgeKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var zirmetoForceLegacyScrollEdge: Bool {
        get { self[ForceLegacyScrollEdgeKey.self] }
        set { self[ForceLegacyScrollEdgeKey.self] = newValue }
    }
}
#endif

private struct ZirmetoTopScrollEdgeState: Equatable {
    var scrollOffset: CGFloat = 0
    var topInset: CGFloat = 0
}

private struct ZirmetoTopScrollEdgeModifier: ViewModifier {
    var pinnedHeaderActive = false
    var pinnedHeaderHeight: CGFloat = 44
    var headerApproaching = false
    var fadeRampDistance: CGFloat = 30
    var extraTopInset: CGFloat = 0
    @State private var edgeState = ZirmetoTopScrollEdgeState()
    #if DEBUG
    @Environment(\.zirmetoForceLegacyScrollEdge) private var forceLegacy
    #endif

    private var usesLegacyFallback: Bool {
        #if DEBUG
        forceLegacy
        #else
        false
        #endif
    }

    @ViewBuilder
    private func scrollEdgeFadeContent<Inner: View>(_ inner: Inner) -> some View {
        inner
            .onScrollGeometryChange(for: ZirmetoTopScrollEdgeState.self) { geometry in
                ZirmetoTopScrollEdgeState(
                    scrollOffset: max(0, geometry.contentOffset.y + geometry.contentInsets.top),
                    topInset: max(0, geometry.contentInsets.top)
                )
            } action: { _, updated in
                edgeState = updated
            }
            .mask {
                GeometryReader { proxy in
                    let height = max(1, proxy.size.height)
                    // D-1199 item 26: no fade at the top of the page; ramps in smoothly over the first 30 pt
                    // (or 18 pt while the Find bar is open so scrolled content clears the field completely).
                    let fadeStrength = min(1, max(0, edgeState.scrollOffset / max(1, fadeRampDistance)))
                    if fadeStrength > 0.001 {
                        let topInset = edgeState.topInset + extraTopInset
                        let headerEnd = min(height, topInset + pinnedHeaderHeight)
                        let clearEnd = pinnedHeaderActive ? headerEnd : max(0, topInset - 8)
                        let fadeSpan: CGFloat = pinnedHeaderActive ? 20 : 56
                        let fadeEnd = min(height, clearEnd + fadeSpan)
                        if pinnedHeaderActive {
                            // The controls stay opaque; only the transcript beneath them fades.
                            VStack(spacing: 0) {
                                Color.clear.frame(height: topInset)
                                Rectangle().frame(height: max(0, headerEnd - topInset))
                                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                                    .frame(height: max(0, fadeEnd - headerEnd))
                                Rectangle()
                            }
                        } else if headerApproaching {
                            // Keep the approaching controls opaque without exposing content in the toolbar.
                            VStack(spacing: 0) {
                                Color.clear.frame(height: topInset)
                                Rectangle()
                            }
                        } else {
                            // Eased 56 pt fade (most of the change near the toolbar), blended by fadeStrength.
                            let span = max(0.001, fadeEnd - clearEnd)
                            let alpha: (CGFloat) -> CGFloat = { curve in
                                1 - fadeStrength * (1 - curve)
                            }
                            LinearGradient(
                                stops: [
                                    .init(color: .black.opacity(alpha(0.00)), location: 0),
                                    .init(color: .black.opacity(alpha(0.00)), location: clearEnd / height),
                                    .init(color: .black.opacity(alpha(0.32)), location: (clearEnd + span * 0.15) / height),
                                    .init(color: .black.opacity(alpha(0.64)), location: (clearEnd + span * 0.35) / height),
                                    .init(color: .black.opacity(alpha(0.89)), location: (clearEnd + span * 0.60) / height),
                                    .init(color: .black.opacity(alpha(0.98)), location: (clearEnd + span * 0.82) / height),
                                    .init(color: .black, location: fadeEnd / height),
                                    .init(color: .black, location: 1),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        }
                    } else {
                        Rectangle()
                    }
                }
                .ignoresSafeArea(edges: .top)
            }
    }

    func body(content: Content) -> some View {
        if usesLegacyFallback {
            content
        } else {
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                scrollEdgeFadeContent(
                    content
                        .scrollEdgeEffectStyle(.soft, for: .top)
                        .scrollEdgeEffectHidden(pinnedHeaderActive || headerApproaching, for: .top)
                )
            } else {
                scrollEdgeFadeContent(content)
            }
            #else
            scrollEdgeFadeContent(content)
            #endif
        }
    }
}

#if compiler(>=6.2)
@available(macOS 26.0, *)
private struct ToolbarChromeWindowBridge: NSViewRepresentable {
    let transparentTitlebar: Bool

    final class ProbeView: NSView {
        var transparentTitlebar = false {
            didSet { apply() }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }

        private func apply() {
            guard let window, window.titlebarAppearsTransparent != transparentTitlebar else { return }
            window.titlebarAppearsTransparent = transparentTitlebar
        }
    }

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.transparentTitlebar = transparentTitlebar
        return view
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        nsView.transparentTitlebar = transparentTitlebar
    }
}
#endif

private struct ZirmetoUnifiedToolbarChromeModifier: ViewModifier {
    #if compiler(>=6.2)
    #if DEBUG
    @Environment(\.zirmetoForceLegacyScrollEdge) private var forceLegacy
    #endif

    private var usesLegacyFallback: Bool {
        #if DEBUG
        forceLegacy
        #else
        false
        #endif
    }
    #endif

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), !usesLegacyFallback {
            // Suppress AppKit's ThinFilmPocket / NSScrollPocket permanent 1px toolbar separator
            // at rest on macOS 26+; each pane applies its own soft top scroll-edge fade via zirmetoTopScrollEdge().
            content
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
                .background(ToolbarChromeWindowBridge(transparentTitlebar: true))
        } else if #available(macOS 26.0, *) {
            content
                .background(ToolbarChromeWindowBridge(transparentTitlebar: false))
        } else {
            content
        }
        #else
        content
        #endif
    }
}

private struct ZirmetoSidebarBackgroundModifier: ViewModifier {
    #if compiler(>=6.2)
    #if DEBUG
    @Environment(\.zirmetoForceLegacyScrollEdge) private var forceLegacy
    #endif

    private var usesLegacyFallback: Bool {
        #if DEBUG
        forceLegacy
        #else
        false
        #endif
    }
    #endif

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), !usesLegacyFallback {
            // On macOS 26+, let the system's sidebar glass show rather than painting
            // NativeSidebarMaterial (.followsWindowActiveState) over it (D-1199 item 14).
            content
        } else {
            content.background(LegacyTintedSidebarBackground())
        }
        #else
        content.background(LegacyTintedSidebarBackground())
        #endif
    }
}

struct ZirmetoColumnDivider: View {
    #if compiler(>=6.2)
    #if DEBUG
    @Environment(\.zirmetoForceLegacyScrollEdge) private var forceLegacy
    #endif

    private var usesLegacyFallback: Bool {
        #if DEBUG
        forceLegacy
        #else
        false
        #endif
    }
    #endif

    var body: some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), !usesLegacyFallback {
            Divider()
                .background(alignment: .bottom) {
                    GeometryReader { proxy in
                        ZirmetoTheme.cardStroke
                            .frame(width: 1, height: proxy.size.height + 100)
                            .offset(y: -100)
                    }
                }
        } else {
            Divider()
        }
        #else
        Divider()
        #endif
    }
}

private struct ZirmetoPinnedTopBarModifier<Bar: View>: ViewModifier {
    let alignment: HorizontalAlignment
    let bar: () -> Bar

    func body(content: Content) -> some View {
        VStack(alignment: alignment, spacing: 0) {
            bar()
            content
        }
    }
}

extension View {
    /// Applies the soft top scroll-edge fade (plus native macOS 26 soft pocket effect when available).
    func zirmetoTopScrollEdge(
        pinnedHeaderActive: Bool = false,
        pinnedHeaderHeight: CGFloat = 44,
        headerApproaching: Bool = false,
        fadeRampDistance: CGFloat = 30,
        extraTopInset: CGFloat = 0
    ) -> some View {
        modifier(ZirmetoTopScrollEdgeModifier(
            pinnedHeaderActive: pinnedHeaderActive,
            pinnedHeaderHeight: pinnedHeaderHeight,
            headerApproaching: headerApproaching,
            fadeRampDistance: fadeRampDistance,
            extraTopInset: extraTopInset
        ))
    }

    /// Suppresses the unified window toolbar's permanent thin-film separator on macOS 26+ while
    /// keeping Sequoia's titlebar backdrop intact on macOS <26.
    func zirmetoUnifiedToolbarChrome() -> some View {
        modifier(ZirmetoUnifiedToolbarChromeModifier())
    }

    /// Applies `NativeSidebarMaterial`, extending cleanly behind the unified toolbar on macOS 26+
    /// without bleeding below the pane's bottom edge.
    func zirmetoSidebarBackground() -> some View {
        modifier(ZirmetoSidebarBackgroundModifier())
    }

    /// Pins a header bar above a scrolling pane with zero permanent hairline at rest, preserving
    /// main-tree accessibility hit testing across macOS 15 and macOS 26+.
    func zirmetoPinnedTopBar<Bar: View>(
        alignment: HorizontalAlignment = .leading,
        @ViewBuilder bar: @escaping () -> Bar
    ) -> some View {
        modifier(ZirmetoPinnedTopBarModifier(alignment: alignment, bar: bar))
    }
}

