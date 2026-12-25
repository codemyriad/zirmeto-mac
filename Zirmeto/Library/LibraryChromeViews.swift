// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ObjectiveC
import QuartzCore
import SwiftUI
import ZirmetoLibrary

struct LibraryWindowTitleModifier: ViewModifier {
    let savedDetail: MeetingDetailModel?
    let showsFirstRun: Bool
    let searchVisible: Bool
    let format: LibraryFormat

    func body(content: Content) -> some View {
        let title: String
        let subtitle: String
        if let detail = savedDetail, !showsFirstRun, !searchVisible {
            title = detail.meeting.title ?? UXText.text("library.untitled")
            subtitle = format.previewSubtitle(
                detail.meeting.meetingTime,
                durationMs: detail.meeting.durationMs,
                received: detail.meeting.state.origin == .received,
                transcribedOnAnotherDevice: detail.meeting.transcribedOnAnotherDevice
            )
        } else {
            title = UXText.text("app.name")
            subtitle = ""
        }
        return content
            .navigationTitle(title)
            .navigationSubtitle(subtitle)
            .toolbar(removing: .title)
    }
}

/// Custom All / Starred segmented control (D-1197 item 4, L-107):
/// capsule track (ink at 6%, 2 pt padding), selected white/elevated capsule (22 pt tall,
/// 14 pt horizontal padding, 12 pt medium text, soft shadow and hairline), plain ink unselected.
/// Identical appearance in active and inactive windows; exposed as a single-choice radio group
/// for VoiceOver and arrow keys.
struct LibraryFilterSegmentedControl: NSViewRepresentable {
    @Binding var selection: LibraryPreferences.Filter

    func makeNSView(context: Context) -> FilterSegmentedView {
        let view = FilterSegmentedView()
        view.selection = selection
        view.onSelect = { newValue in
            selection = newValue
        }
        return view
    }

    func updateNSView(_ nsView: FilterSegmentedView, context: Context) {
        nsView.onSelect = { newValue in
            selection = newValue
        }
        nsView.update(selection: selection)
    }

    final class FilterSegmentedView: NSView {
        private static let segmentHeight: CGFloat = 22
        private static let trackPadding: CGFloat = 2
        private static let horizontalTextPadding: CGFloat = 14
        private static let font = NSFont.systemFont(ofSize: 12, weight: .medium)
        private static let darkSelectedFill: NSColor = {
            let base = ZirmetoTokens.surfaceEntry.resolvedNSColor(dark: true)
            let lift = ZirmetoTokens.inkEntry.resolvedNSColor(dark: true)
            return base.blended(withFraction: 0.18, of: lift) ?? ZirmetoTokens.raisedEntry.resolvedNSColor(dark: true)
        }()
        private static let lightSelectedFill = ZirmetoTokens.surfaceEntry.resolvedNSColor(dark: false)

        var selection: LibraryPreferences.Filter = .all
        var onSelect: ((LibraryPreferences.Filter) -> Void)?

        private var allTitle: String { UXText.text("library.filter.all") }
        private var starredTitle: String { UXText.text("library.filter.starred") }
        private lazy var allAccessibilityElement = FilterSegmentAccessibilityElement(parent: self, filter: .all)
        private lazy var starredAccessibilityElement = FilterSegmentAccessibilityElement(parent: self, filter: .starred)

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            setAccessibilityElement(true)
            setAccessibilityRole(.radioGroup)
            setAccessibilityIdentifier("library-filters")
            setAccessibilityLabel(UXText.text("library.filters.a11y"))
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override var isFlipped: Bool { true }
        override var acceptsFirstResponder: Bool { true }

        func update(selection newSelection: LibraryPreferences.Filter) {
            let changed = selection != newSelection
            selection = newSelection
            setAccessibilityLabel(UXText.text("library.filters.a11y"))
            allAccessibilityElement.refreshTitles()
            starredAccessibilityElement.refreshTitles()
            invalidateIntrinsicContentSize()
            needsDisplay = true
            if changed {
                NSAccessibility.post(element: self, notification: .valueChanged)
            }
        }

        private func segmentWidth(for title: String) -> CGFloat {
            let textSize = (title as NSString).size(withAttributes: [.font: Self.font])
            return ceil(textSize.width) + Self.horizontalTextPadding * 2
        }

        private func segmentRects() -> (all: NSRect, starred: NSRect) {
            let pad = Self.trackPadding
            let h = Self.segmentHeight
            let allW = segmentWidth(for: allTitle)
            let starredW = segmentWidth(for: starredTitle)
            let allRect = NSRect(x: pad, y: pad, width: allW, height: h)
            let starredRect = NSRect(x: allRect.maxX, y: pad, width: starredW, height: h)
            return (allRect, starredRect)
        }

        override var intrinsicContentSize: NSSize {
            let rects = segmentRects()
            return NSSize(
                width: rects.starred.maxX + Self.trackPadding,
                height: Self.segmentHeight + Self.trackPadding * 2
            )
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            needsDisplay = true
        }

        override func draw(_ dirtyRect: NSRect) {
            let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let trackRect = NSRect(origin: .zero, size: intrinsicContentSize)
            let trackRadius = trackRect.height / 2

            // Capsule track: ink at 6%
            let trackColor = ZirmetoTokens.inkEntry.resolvedNSColor(dark: isDark).withAlphaComponent(0.06)
            trackColor.setFill()
            NSBezierPath(roundedRect: trackRect, xRadius: trackRadius, yRadius: trackRadius).fill()

            let rects = segmentRects()
            let selectedRect = selection == .all ? rects.all : rects.starred
            let capsuleRadius = selectedRect.height / 2

            // Selected capsule with soft shadow and 0.5 pt hairline
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = ZirmetoTokens.shadowEntry.resolvedNSColor(dark: isDark)
            shadow.shadowBlurRadius = 1.5
            shadow.shadowOffset = NSSize(width: 0, height: -0.5)
            shadow.set()
            let selectedFill = isDark ? Self.darkSelectedFill : Self.lightSelectedFill
            selectedFill.setFill()
            NSBezierPath(roundedRect: selectedRect, xRadius: capsuleRadius, yRadius: capsuleRadius).fill()
            NSGraphicsContext.restoreGraphicsState()

            let hairlineColor = ZirmetoTokens.lineEntry.resolvedNSColor(dark: isDark)
            hairlineColor.setStroke()
            let strokePath = NSBezierPath(
                roundedRect: selectedRect.insetBy(dx: 0.25, dy: 0.25),
                xRadius: max(0, capsuleRadius - 0.25),
                yRadius: max(0, capsuleRadius - 0.25)
            )
            strokePath.lineWidth = 0.5
            strokePath.stroke()

            let inkColor = ZirmetoTokens.inkEntry.resolvedNSColor(dark: isDark)
            drawLabel(allTitle, in: rects.all, color: inkColor)
            drawLabel(starredTitle, in: rects.starred, color: inkColor)
        }

        private func drawLabel(_ title: String, in rect: NSRect, color: NSColor) {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: Self.font,
                .foregroundColor: color,
            ]
            let size = (title as NSString).size(withAttributes: attrs)
            let drawRect = NSRect(
                x: rect.minX + (rect.width - size.width) / 2,
                y: rect.minY + (rect.height - size.height) / 2,
                width: size.width,
                height: size.height
            )
            (title as NSString).draw(in: drawRect, withAttributes: attrs)
        }

        func select(_ value: LibraryPreferences.Filter) {
            guard selection != value else { return }
            selection = value
            needsDisplay = true
            onSelect?(value)
            NSAccessibility.post(element: self, notification: .valueChanged)
        }

        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            let pt = convert(event.locationInWindow, from: nil)
            let rects = segmentRects()
            if rects.all.contains(pt) {
                select(.all)
            } else if rects.starred.contains(pt) {
                select(.starred)
            }
        }

        override func keyDown(with event: NSEvent) {
            switch event.keyCode {
            case 123: // Left arrow
                select(.all)
            case 124: // Right arrow
                select(.starred)
            case 49, 36: // Space or Return
                select(selection == .all ? .starred : .all)
            default:
                super.keyDown(with: event)
            }
        }

        override func accessibilityChildren() -> [Any]? {
            allAccessibilityElement.refreshTitles()
            starredAccessibilityElement.refreshTitles()
            return [allAccessibilityElement, starredAccessibilityElement]
        }

        override func accessibilityHitTest(_ point: NSPoint) -> Any? {
            guard let window else { return super.accessibilityHitTest(point) }
            let windowPoint = window.convertPoint(fromScreen: point)
            let localPoint = convert(windowPoint, from: nil)
            let rects = segmentRects()
            if rects.all.contains(localPoint) {
                return allAccessibilityElement
            }
            if rects.starred.contains(localPoint) {
                return starredAccessibilityElement
            }
            return self
        }

        final class FilterSegmentAccessibilityElement: NSAccessibilityElement {
            weak var owner: FilterSegmentedView?
            let filter: LibraryPreferences.Filter

            init(parent: FilterSegmentedView, filter: LibraryPreferences.Filter) {
                self.owner = parent
                self.filter = filter
                super.init()
                setAccessibilityParent(parent)
                setAccessibilityRole(.radioButton)
                setAccessibilityEnabled(true)
                refreshTitles()
            }

            func refreshTitles() {
                let title = filter == .all ? UXText.text("library.filter.all") : UXText.text("library.filter.starred")
                setAccessibilityTitle(title)
                setAccessibilityLabel(title)
            }

            override func accessibilityFrame() -> NSRect {
                guard let owner, let window = owner.window else { return .zero }
                let rects = owner.segmentRects()
                let localRect = filter == .all ? rects.all : rects.starred
                let inWindow = owner.convert(localRect, to: nil)
                return window.convertToScreen(inWindow)
            }

            override func accessibilityValue() -> Any? {
                NSNumber(value: owner?.selection == filter ? 1 : 0)
            }

            override func isAccessibilitySelected() -> Bool {
                owner?.selection == filter
            }

            override func accessibilityPerformPress() -> Bool {
                guard let owner else { return false }
                owner.window?.makeFirstResponder(owner)
                owner.select(filter)
                return true
            }
        }
    }
}

/// Window-wide click-away focus controller (D-1197 item 16, L-109):
/// clicking anywhere outside an actively edited text field ends editing by clearing the
/// window's first responder, while letting the click proceed normally to its target.
@MainActor final class WindowClickAwayFocusController {
    private static var associatedKey: UInt8 = 0
    private weak var window: NSWindow?
    private var monitor: Any?
    var onEndEditing: ((NSView) -> Void)?

    private init(window: NSWindow) {
        self.window = window
        installMonitor()
    }

    deinit {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    static func attach(to window: NSWindow, onEndEditing: @escaping (NSView) -> Void) {
        if let existing = objc_getAssociatedObject(window, &associatedKey) as? WindowClickAwayFocusController {
            existing.onEndEditing = onEndEditing
            return
        }
        let controller = WindowClickAwayFocusController(window: window)
        controller.onEndEditing = onEndEditing
        objc_setAssociatedObject(window, &associatedKey, controller, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    private func installMonitor() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, let window = self.window, event.window === window else { return event }
            if let editingView = Self.activeEditingView(in: window) {
                let point = editingView.convert(event.locationInWindow, from: nil)
                if !editingView.bounds.contains(point) {
                    window.makeFirstResponder(nil)
                    self.onEndEditing?(editingView)
                }
            }
            return event
        }
    }

    private static func activeEditingView(in window: NSWindow) -> NSView? {
        guard let responder = window.firstResponder else { return nil }
        if let textView = responder as? NSTextView, textView.isFieldEditor {
            if let delegateView = textView.delegate as? NSView {
                return delegateView
            }
            return textView
        }
        if let field = responder as? NSTextField, field.isEditable {
            return field
        }
        return nil
    }
}

/// Inline-editable meeting title and subtitle hosted in the detail toolbar's
/// leading `.navigation` placement. Clicking the title edits in place and routes
/// commits through `MeetingRenameCoordinator.renameInline` on both macOS 15 and 26.
struct MeetingWindowTitleView: View {
    let title: String
    let subtitle: String
    let canRename: Bool
    var maxWidth: CGFloat = 280
    var floatingPanelOpen: Bool = false
    let onCommit: (String) -> Void
    @State private var editing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            InlineEditableTitle(
                title: title,
                fontSize: 13,
                weight: .semibold,
                singleLine: true,
                canRename: canRename,
                identifier: "meeting-window-title",
                editorIdentifier: "meeting-window-title-editor",
                maxWidth: maxWidth,
                editing: $editing,
                onCommit: onCommit
            )
            Text(subtitle)
                .font(.system(size: 11))
                .foregroundStyle(ZirmetoTheme.secondaryInk)
                .lineLimit(1)
                .accessibilityIdentifier("meeting-window-subtitle")
        }
        .frame(maxWidth: maxWidth, alignment: .leading)
        .onChange(of: title) { _, _ in editing = false }
        .onChange(of: canRename) { _, allowed in if !allowed { editing = false } }
        .onChange(of: floatingPanelOpen) { _, isOpen in if isOpen { editing = false } }
    }
}

struct LegacyFloatingSidebarPanelView<Content: View>: NSViewRepresentable {
    let width: CGFloat
    let topContentPadding: CGFloat
    let isPresented: Bool
    let isInteractive: Bool
    let fadeDuration: TimeInterval
    let onVisualVisibilityCommit: (Bool) -> Void
    let content: Content

    init(
        width: CGFloat,
        topContentPadding: CGFloat,
        isPresented: Bool,
        isInteractive: Bool,
        fadeDuration: TimeInterval,
        onVisualVisibilityCommit: @escaping (Bool) -> Void,
        @ViewBuilder content: () -> Content
    ) {
        self.width = width
        self.topContentPadding = topContentPadding
        self.isPresented = isPresented
        self.isInteractive = isInteractive
        self.fadeDuration = fadeDuration
        self.onVisualVisibilityCommit = onVisualVisibilityCommit
        self.content = content()
    }

    final class PanelContainerView: NSView {
        private let backdropView = LegacyTintedSidebarBackground.TintedBackdropView()
        private let contentHost: NSHostingView<AnyView>
        private var panelWidth: CGFloat
        private var allowInteraction: Bool
        private var lastIsPresented: Bool?

        init(panelWidth: CGFloat, allowInteraction: Bool, rootView: AnyView) {
            self.panelWidth = panelWidth
            self.allowInteraction = allowInteraction
            self.contentHost = NSHostingView(rootView: rootView)
            super.init(frame: .zero)
            wantsLayer = true
            canDrawSubviewsIntoLayer = false

            backdropView.apply(isVisible: true, fadeDuration: 0)
            addSubview(backdropView)

            // Outer SwiftUI ignores safe area; clear AppKit regions here so topContentPadding isn't doubled.
            contentHost.safeAreaRegions = []
            contentHost.autoresizingMask = [.width, .height]
            addSubview(contentHost)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func layout() {
            super.layout()
            backdropView.frame = NSRect(x: 0, y: 0, width: panelWidth, height: bounds.height)
            contentHost.frame = bounds
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard allowInteraction, !isHidden, alphaValue > 0.01 else { return nil }
            let local = convert(point, from: superview)
            guard local.x >= 0, local.x <= panelWidth, bounds.contains(local) else { return nil }
            return super.hitTest(point)
        }

        func update(
            panelWidth: CGFloat,
            isPresented: Bool,
            isInteractive: Bool,
            fadeDuration: TimeInterval,
            rootView: AnyView,
            onCommit: @escaping (Bool) -> Void
        ) {
            if abs(self.panelWidth - panelWidth) > 0.5 {
                self.panelWidth = panelWidth
                needsLayout = true
            }
            self.allowInteraction = isInteractive
            contentHost.rootView = rootView

            let target: CGFloat = isPresented ? 1.0 : 0.0
            if lastIsPresented == nil {
                lastIsPresented = isPresented
                alphaValue = target
                return
            }
            guard lastIsPresented != isPresented else { return }
            lastIsPresented = isPresented
            if fadeDuration > 0 {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = fadeDuration
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    animator().alphaValue = target
                }
            } else {
                alphaValue = target
            }
            onCommit(isPresented)
        }
    }

    private func makeHostedView(colorScheme: ColorScheme) -> AnyView {
        AnyView(
            VStack(spacing: 0) {
                content
                    .padding(.top, topContentPadding)
            }
            .frame(width: width)
            .frame(maxHeight: .infinity)
            .overlay(alignment: .trailing) {
                Rectangle()
                    .fill(ZirmetoTheme.cardStroke)
                    .frame(width: 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .background(alignment: .trailing) {
                FloatingSidebarRightShadow()
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(isInteractive ? "floating-sidebar" : "")
            .frame(width: width + 36, alignment: .leading)
            .frame(maxHeight: .infinity)
            .environment(\.colorScheme, colorScheme)
            .font(.system(size: 13))
        )
    }

    func makeNSView(context: Context) -> PanelContainerView {
        let initialRoot = makeHostedView(colorScheme: context.environment.colorScheme)
        let view = PanelContainerView(
            panelWidth: width,
            allowInteraction: isInteractive,
            rootView: initialRoot
        )
        view.update(
            panelWidth: width,
            isPresented: isPresented,
            isInteractive: isInteractive,
            fadeDuration: fadeDuration,
            rootView: initialRoot,
            onCommit: onVisualVisibilityCommit
        )
        return view
    }

    func updateNSView(_ nsView: PanelContainerView, context: Context) {
        nsView.update(
            panelWidth: width,
            isPresented: isPresented,
            isInteractive: isInteractive,
            fadeDuration: fadeDuration,
            rootView: makeHostedView(colorScheme: context.environment.colorScheme),
            onCommit: onVisualVisibilityCommit
        )
    }
}

private struct FloatingSidebarVisualCommitBridge: NSViewRepresentable {
    var isVisible: Bool
    var onCommit: ((Bool) -> Void)?

    final class ProbeView: NSView {
        var lastIsVisible: Bool?
        var onCommit: ((Bool) -> Void)?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func isAccessibilityElement() -> Bool { false }
    }

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.lastIsVisible = isVisible
        view.onCommit = onCommit
        return view
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        nsView.onCommit = onCommit
        guard nsView.lastIsVisible != isVisible else { return }
        nsView.lastIsVisible = isVisible
        onCommit?(isVisible)
    }
}

struct FloatingSidebarGlassModifier: ViewModifier {
    var cornerRadius: CGFloat = 0
    var isPresented: Bool = true
    var fadeDuration: TimeInterval = 0
    var onVisualVisibilityCommit: ((Bool) -> Void)? = nil

    @ViewBuilder
    private func legacyPanelContent(_ content: Content) -> some View {
        content
            .background(LegacyTintedSidebarBackground(
                isVisible: isPresented,
                fadeDuration: fadeDuration
            ))
            .background(FloatingSidebarVisualCommitBridge(isVisible: isPresented, onCommit: onVisualVisibilityCommit))
            .clipShape(Rectangle())
            .overlay(alignment: .trailing) {
                Rectangle()
                    .fill(ZirmetoTheme.cardStroke)
                    .frame(width: 1)
                    .opacity(isPresented ? 1 : 0)
                    .animation(.easeInOut(duration: fadeDuration), value: isPresented)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            if cornerRadius > 0 {
                let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                content
                    .clipShape(shape)
                    .glassEffect(.regular, in: shape)
                    .opacity(isPresented ? 1 : 0)
                    .animation(.easeInOut(duration: fadeDuration), value: isPresented)
                    .background(FloatingSidebarVisualCommitBridge(isVisible: isPresented, onCommit: onVisualVisibilityCommit))
            } else {
                content
                    .clipShape(Rectangle())
                    .glassEffect(.regular, in: Rectangle())
                    .opacity(isPresented ? 1 : 0)
                    .animation(.easeInOut(duration: fadeDuration), value: isPresented)
                    .background(FloatingSidebarVisualCommitBridge(isVisible: isPresented, onCommit: onVisualVisibilityCommit))
            }
        } else {
            legacyPanelContent(content)
        }
        #else
        legacyPanelContent(content)
        #endif
    }
}

/// Perimeter drop shadow for the macOS 26 inset floating sidebar card (`16 pt` continuous corners),
/// masked strictly outside the card bounds so no shadow darkens the translucent glass interior.
struct FloatingSidebarCardShadow: View {
    let cornerRadius: CGFloat

    var body: some View {
        let cardShape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        ZStack {
            cardShape
                .inset(by: 0.5)
                .fill(.black)
                .shadow(color: ZirmetoTheme.floatingSidebarRightShadow, radius: 12, x: 2, y: 2)
            cardShape
                .fill(.black)
                .blendMode(.destinationOut)
        }
        .compositingGroup()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Ensures AppKit's docked-sidebar titlebar `NSVisualEffectView` (top 52 pt on macOS 15) keeps
/// `state = .active` and our 60% `LegacyTintedSidebarBackground` tint in active, inactive,
/// scrolled, search, open, and reopened states so no 52 pt lighter strip or edge ever appears.
@MainActor final class LegacyDockedSidebarTitlebarChrome {
    private static var associatedKey: UInt8 = 0
    private weak var window: NSWindow?
    private var observers: [NSObjectProtocol] = []

    private final class TintOverlayView: NSView {
        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            autoresizingMask = [.width, .height]
            updateTintColor()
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
            updateTintColor()
        }

        func updateTintColor() {
            layer?.backgroundColor = ZirmetoTheme.nsLegacySidebarTint(for: effectiveAppearance).cgColor
        }
    }

    private init(window: NSWindow) {
        self.window = window
        let nc = NotificationCenter.default
        for name in [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification,
            NSWindow.didResizeNotification,
            NSApplication.didBecomeActiveNotification,
            NSApplication.didResignActiveNotification,
        ] {
            let targetObj: Any? = name.rawValue.hasPrefix("NSApplication") ? NSApp : window
            observers.append(nc.addObserver(forName: name, object: targetObj, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.apply()
                    await Task.yield()
                    self?.apply()
                }
            })
        }
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    static func update(window: NSWindow) {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) { return }
        #endif
        let controller: LegacyDockedSidebarTitlebarChrome
        if let existing = objc_getAssociatedObject(window, &associatedKey) as? LegacyDockedSidebarTitlebarChrome {
            controller = existing
        } else {
            let created = LegacyDockedSidebarTitlebarChrome(window: window)
            objc_setAssociatedObject(window, &associatedKey, created, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            controller = created
        }
        controller.apply()
        Task { @MainActor [weak controller] in
            await Task.yield()
            controller?.apply()
        }
    }

    func apply() {
        guard let window, let rootView = window.contentView?.superview else { return }
        var matching: [NSVisualEffectView] = []
        var allSystemEffectViews: [NSVisualEffectView] = []
        collectViews(in: rootView, windowSize: window.frame.size, matching: &matching, allSystemEffectViews: &allSystemEffectViews)
        let tintHost = matching.last
        for vev in allSystemEffectViews {
            let existingTints = vev.subviews.compactMap { $0 as? TintOverlayView }
            if vev === tintHost {
                vev.material = .sidebar
                vev.blendingMode = .behindWindow
                vev.state = .active
                let tint: TintOverlayView
                if let existing = existingTints.first {
                    tint = existing
                    for duplicate in existingTints.dropFirst() {
                        duplicate.removeFromSuperview()
                    }
                } else {
                    let created = TintOverlayView(frame: vev.bounds)
                    if let nonBackdrop = vev.subviews.first(where: {
                        !String(describing: type(of: $0)).contains("Backdrop")
                    }) {
                        vev.addSubview(created, positioned: .below, relativeTo: nonBackdrop)
                    } else {
                        vev.addSubview(created)
                    }
                    tint = created
                }
                tint.frame = vev.bounds
                tint.updateTintColor()
            } else {
                if matching.contains(where: { $0 === vev }) {
                    vev.material = .sidebar
                    vev.blendingMode = .behindWindow
                    vev.state = .active
                }
                for stale in existingTints {
                    stale.removeFromSuperview()
                }
            }
        }
    }

    private func collectViews(
        in view: NSView,
        windowSize: CGSize,
        matching: inout [NSVisualEffectView],
        allSystemEffectViews: inout [NSVisualEffectView]
    ) {
        if let vev = view as? NSVisualEffectView,
           !(vev is LegacyTintedSidebarBackground.BackdropEffectView),
           !(vev.superview is LegacyTintedSidebarBackground.TintedBackdropView) {
            allSystemEffectViews.append(vev)
            let rect = vev.convert(vev.bounds, to: nil)
            if !vev.isHiddenOrHasHiddenAncestor,
               vev.alphaValue > 0.01,
               rect.minX <= 2,
               rect.width >= 150,
               rect.width < windowSize.width - 10,
               rect.height > 20,
               rect.maxY >= windowSize.height - 2 {
                matching.append(vev)
            }
        }
        for subview in view.subviews {
            collectViews(in: subview, windowSize: windowSize, matching: &matching, allSystemEffectViews: &allSystemEffectViews)
        }
    }
}

/// Right-edge-only drop shadow for the full-height floating sidebar (D-1199 item 11:
/// 8px 0 22px, rgba(0,0,0,.55) dark / rgba(20,22,28,.16) light) with no spill behind
/// the translucent panel or onto the left, top, or bottom window edges.
struct FloatingSidebarRightShadow: View {
    private static let width: CGFloat = 36

    var body: some View {
        let base = ZirmetoTheme.floatingSidebarRightShadow
        LinearGradient(
            stops: [
                .init(color: base.opacity(0.77), location: 0.0),
                .init(color: base.opacity(0.64), location: 4.0 / Self.width),
                .init(color: base.opacity(0.50), location: 8.0 / Self.width),
                .init(color: base.opacity(0.36), location: 12.0 / Self.width),
                .init(color: base.opacity(0.23), location: 16.0 / Self.width),
                .init(color: base.opacity(0.10), location: 22.0 / Self.width),
                .init(color: base.opacity(0.03), location: 28.0 / Self.width),
                .init(color: .clear, location: 1.0),
            ],
            startPoint: .leading,
            endPoint: .trailing
        )
        .frame(width: Self.width)
        .frame(maxHeight: .infinity)
        .offset(x: Self.width)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct LibrarySidebarScrollState: Equatable {
    var hasContentBelow = false
    var topScrollOffset: CGFloat = 0
}

struct SidebarBottomScrollEdgeModifier: ViewModifier {
    @State private var scrollState = LibrarySidebarScrollState()

    private func fadeStops(
        height: CGFloat,
        topClearEnd: CGFloat,
        footerTop: CGFloat,
        topStrength: CGFloat,
        hasTopFade: Bool,
        hasBottomFade: Bool
    ) -> [Gradient.Stop] {
        var stops: [Gradient.Stop] = []
        if hasTopFade {
            let topFadeSpan: CGFloat = 26
            let topFadeEnd = min(footerTop, topClearEnd + topFadeSpan)
            let topAlpha: (CGFloat) -> CGFloat = { curve in
                1 - topStrength * (1 - curve)
            }
            stops.append(.init(color: .black.opacity(topAlpha(0.00)), location: 0))
            if topClearEnd > 0.5 {
                stops.append(.init(color: .black.opacity(topAlpha(0.00)), location: min(1, topClearEnd / height)))
            }
            stops.append(.init(color: .black.opacity(topAlpha(0.32)), location: min(1, (topClearEnd + topFadeSpan * 0.25) / height)))
            stops.append(.init(color: .black.opacity(topAlpha(0.76)), location: min(1, (topClearEnd + topFadeSpan * 0.60) / height)))
            stops.append(.init(color: .black, location: min(1, topFadeEnd / height)))
        } else {
            stops.append(.init(color: .black, location: 0))
        }
        if hasBottomFade {
            let fadeStart = max(hasTopFade ? min(footerTop, topClearEnd + 26) : 0, footerTop - 52)
            let fadeMid = max(fadeStart, footerTop - 24)
            stops.append(.init(color: .black, location: min(1, fadeStart / height)))
            stops.append(.init(color: .black.opacity(0.28), location: min(1, fadeMid / height)))
            stops.append(.init(color: .clear, location: min(1, footerTop / height)))
            stops.append(.init(color: .clear, location: 1))
        } else {
            stops.append(.init(color: .black, location: 1))
        }
        return stops
    }

    private var edgeFadeMask: some View {
        GeometryReader { proxy in
            let height = max(1, proxy.size.height)
            let footerInset = max(36, proxy.safeAreaInsets.bottom)
            let footerTop = max(0, height - footerInset)
            let topClearEnd = max(0, proxy.safeAreaInsets.top)
            let topStrength: CGFloat = scrollState.topScrollOffset > 1
                ? min(1, max(0, (scrollState.topScrollOffset - 1) / 18.0))
                : 0
            let hasTopFade = topStrength > 0.001 && footerTop > topClearEnd + 26
            let hasBottomFade = scrollState.hasContentBelow && footerTop > (hasTopFade ? topClearEnd + 50 : 24)

            if hasTopFade || hasBottomFade {
                LinearGradient(
                    stops: fadeStops(
                        height: height,
                        topClearEnd: topClearEnd,
                        footerTop: footerTop,
                        topStrength: topStrength,
                        hasTopFade: hasTopFade,
                        hasBottomFade: hasBottomFade
                    ),
                    startPoint: .top,
                    endPoint: .bottom
                )
            } else {
                Rectangle()
            }
        }
        .ignoresSafeArea(edges: [.top, .bottom])
    }

    func body(content: Content) -> some View {
        let tracked = content.onScrollGeometryChange(for: LibrarySidebarScrollState.self) { geometry in
            let canScroll = geometry.contentSize.height + geometry.contentInsets.top + geometry.contentInsets.bottom > geometry.containerSize.height + 1
            let rawTop = canScroll ? max(0, geometry.contentOffset.y + geometry.contentInsets.top) : 0
            let quantizedTop: CGFloat = rawTop <= 1 ? 0 : min(20, (rawTop * 2).rounded() / 2)
            let safeVisibleMaxY = geometry.visibleRect.maxY - geometry.contentInsets.bottom
            return LibrarySidebarScrollState(
                hasContentBelow: canScroll && (geometry.contentSize.height - safeVisibleMaxY > 1),
                topScrollOffset: quantizedTop
            )
        } action: { _, next in
            if scrollState != next {
                scrollState = next
            }
        }
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            tracked
                .scrollEdgeEffectHidden(true, for: [.top, .bottom])
                .mask { edgeFadeMask }
        } else {
            tracked
                .mask { edgeFadeMask }
        }
        #else
        tracked
            .mask { edgeFadeMask }
        #endif
    }
}

/// D-1199 item 24 / macOS 15: hides the opaque Sequoia window toolbar backdrop in every
/// state (docked, closed, and floating) so the detail page shows its own page background
/// without a `#262626` dark toolbar band, while the docked sidebar keeps `NativeSidebarMaterial`
/// and the floating panel runs full height behind the window buttons and toolbar.
struct LegacyLibraryToolbarTransparencyModifier: ViewModifier {
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            content
        } else {
            content.toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        }
        #else
        content.toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        #endif
    }
}

/// Item 30 & Item 18: pins the sidebar top controls (`Search` + `All / Starred`) cleanly above
/// the scrolling list on both macOS 15 and macOS 26+ (docked & floating) so nothing from the
/// list ever draws behind or touches `All / Starred`, while `SidebarBottomScrollEdgeModifier`
/// fades scrolled content out over 26 pt immediately below `All / Starred`.
struct SidebarTopControlsModifier<Header: View>: ViewModifier {
    let header: () -> Header

    func body(content: Content) -> some View {
        VStack(spacing: 0) {
            header()
            content
        }
    }
}

struct SidebarDropFooterModifier<Footer: View>: ViewModifier {
    let footer: () -> Footer

    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom, spacing: 0) {
            footer()
        }
    }
}

struct UpdateReadyFooter: View {
    let updates: ApplicationUpdates
    var body: some View {
        if updates.readyWhenIdle {
            Text(UXText.text("updates.readyWhenIdle")).font(.system(size: 11.5)).foregroundStyle(ZirmetoTheme.ink2)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 18).padding(.vertical, 8)
                .accessibilityIdentifier("library-update-ready")
        }
    }
}

struct ConditionalNativeSidebarSearch: ViewModifier {
    let enabled: Bool
    @Binding var query: String
    @Binding var isPresented: Bool
    let prompt: String

    func body(content: Content) -> some View {
        if enabled {
            content.searchable(
                text: $query,
                isPresented: $isPresented,
                placement: .sidebar,
                prompt: prompt
            )
        } else {
            content
        }
    }
}

private struct ShowMeetingsButtonStyle: ButtonStyle {
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        let fillAlpha = configuration.isPressed ? 0.14 : (isHovered ? 0.10 : 0.06)
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(ZirmetoTheme.ink)
            .padding(.horizontal, 12)
            .frame(height: 28)
            .background(ZirmetoTheme.ink.opacity(fillAlpha), in: Capsule())
            .overlay {
                Capsule().strokeBorder(ZirmetoTheme.cardStroke, lineWidth: 1)
            }
            .contentShape(Capsule())
            .onHover { isHovered = $0 }
    }
}

/// Centered "No meeting selected" + optional "Show Meetings" group (D-1199 item 35 / Item 9).
/// Keeps the button in the same centered VStack with an animated vertical slot so the line and
/// button never drift horizontally or linger in a detached transition across sidebar toggles.
struct LibraryEmptySelectionView: View {
    let isSidebarVisible: Bool
    let hasFailure: Bool
    let animation: Animation
    let onShowMeetings: () -> Void
    @State private var buttonSlotHeight: CGFloat = 40
    @State private var buttonMounted = false
    @State private var buttonVisualVisible = false
    @State private var buttonMountToken = 0

    private var showsButton: Bool { !isSidebarVisible }

    var body: some View {
        VStack(spacing: 0) {
            if hasFailure {
                CaptureFailureBanner()
                    .padding(.horizontal, 44)
                    .padding(.top, 12)
            }
            VStack(spacing: 0) {
                Text(UXText.text("meeting.emptySelection"))
                    .foregroundStyle(ZirmetoTheme.ink2)
                    .fixedSize()
                    .accessibilityIdentifier("meeting-empty-selection")
                Group {
                    if buttonMounted {
                        Button(action: onShowMeetings) {
                            HStack(spacing: 6) {
                                Image(systemName: "sidebar.left")
                                    .accessibilityHidden(true)
                                Text(UXText.mac("meeting.showMeetings"))
                            }
                        }
                        .buttonStyle(ShowMeetingsButtonStyle())
                        .fixedSize()
                        .disabled(!showsButton)
                        .help("\(UXText.mac("meeting.showMeetings")) (⌃⌘S)")
                        .accessibilityHidden(!showsButton)
                        .accessibilityIdentifier(showsButton ? "meeting-show-meetings" : "")
                        .padding(.top, 12)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measured in
                            if measured > 0, abs(buttonSlotHeight - measured) > 0.5 {
                                buttonSlotHeight = measured
                            }
                        }
                        .opacity(buttonVisualVisible ? 1 : 0)
                        .allowsHitTesting(showsButton)
                    }
                }
                .frame(height: buttonVisualVisible ? buttonSlotHeight : 0, alignment: .top)
                .clipped()
            }
            .animation(animation, value: buttonVisualVisible)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ZirmetoTheme.paneGround)
        .onChange(of: showsButton, initial: true) { oldValue, visible in
            buttonMountToken &+= 1
            let token = buttonMountToken
            if visible {
                if !buttonMounted {
                    buttonVisualVisible = false
                    buttonMounted = true
                    if oldValue != visible {
                        Task { @MainActor in
                            await Task.yield()
                            guard buttonMountToken == token, showsButton else { return }
                            withAnimation(animation) {
                                buttonVisualVisible = true
                            }
                        }
                    } else {
                        buttonVisualVisible = true
                    }
                } else {
                    withAnimation(animation) {
                        buttonVisualVisible = true
                    }
                }
            } else {
                withAnimation(animation) {
                    buttonVisualVisible = false
                }
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(480))
                    guard buttonMountToken == token, !showsButton else { return }
                    buttonMounted = false
                }
            }
        }
    }
}

/// Fills the content area strictly below `window.contentLayoutRect.maxY` with `ZirmetoTheme.scrim`
/// so the transparent titlebar strip above `contentLayoutRect.maxY` is dimmed solely by
/// `SpeakerTitlebarShade`, producing one even dim layer top-to-bottom.
struct SpeakerContentScrimView: NSViewRepresentable {
    @Environment(\.colorScheme) private var colorScheme

    final class ScrimView: NSView {
        private let fillLayer = CALayer()
        private var resizeObservers: [NSObjectProtocol] = []
        var preferredColorScheme: ColorScheme? {
            didSet { updateColor() }
        }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            setAccessibilityElement(false)
            layer?.addSublayer(fillLayer)
            updateColor()
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        deinit {
            for token in resizeObservers {
                NotificationCenter.default.removeObserver(token)
            }
        }

        override var isFlipped: Bool { false }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func isAccessibilityElement() -> Bool { false }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            updateColor()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            rebuildObservers()
            updateColor()
            layoutFillLayer()
        }

        override func layout() {
            super.layout()
            layoutFillLayer()
        }

        private func rebuildObservers() {
            for token in resizeObservers {
                NotificationCenter.default.removeObserver(token)
            }
            resizeObservers.removeAll()
            guard let window else { return }
            resizeObservers.append(NotificationCenter.default.addObserver(
                forName: NSWindow.didResizeNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.layoutFillLayer() }
            })
        }

        private func updateColor() {
            let appearance: NSAppearance = switch preferredColorScheme {
            case .dark: NSAppearance(named: .darkAqua) ?? effectiveAppearance
            case .light: NSAppearance(named: .aqua) ?? effectiveAppearance
            case nil: effectiveAppearance
            @unknown default: effectiveAppearance
            }
            appearance.performAsCurrentDrawingAppearance {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                fillLayer.backgroundColor = NSColor(ZirmetoTheme.scrim).cgColor
                CATransaction.commit()
            }
        }

        private func layoutFillLayer() {
            let cutoff: CGFloat
            if let window {
                let localY = convert(NSPoint(x: 0, y: window.contentLayoutRect.maxY), from: nil).y
                cutoff = max(0, min(bounds.height, localY))
            } else {
                cutoff = bounds.height
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            fillLayer.frame = CGRect(x: 0, y: 0, width: bounds.width, height: cutoff)
            CATransaction.commit()
        }
    }

    func makeNSView(context: Context) -> ScrimView {
        let view = ScrimView()
        view.preferredColorScheme = colorScheme
        return view
    }

    func updateNSView(_ nsView: ScrimView, context: Context) {
        nsView.preferredColorScheme = colorScheme
        nsView.needsLayout = true
    }
}

enum ToolbarOverlayEdgeRole {
    case leadingEnd
    case trailingStart
}

/// Passive anchor inside leading (`Record` / live pill) and trailing (`Find` / `Star` / `More`)
/// toolbar controls so `MeetingTitlebarOverlayController` measures their exact window coordinates.
struct ToolbarOverlayEdgeAnchor: NSViewRepresentable {
    let role: ToolbarOverlayEdgeRole
    let window: NSWindow?

    final class AnchorView: NSView {
        var role: ToolbarOverlayEdgeRole = .leadingEnd
        weak var targetWindow: NSWindow?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func isAccessibilityElement() -> Bool { false }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            postsFrameChangedNotifications = true
            let controllerWindow = window ?? targetWindow
            if let controllerWindow {
                MeetingTitlebarOverlayController.controller(for: controllerWindow).register(anchor: self)
            }
        }

        override func layout() {
            super.layout()
            if let controllerWindow = window ?? targetWindow {
                MeetingTitlebarOverlayController.controller(for: controllerWindow).noteAnchorLayout()
            }
        }
    }

    func makeNSView(context: Context) -> AnchorView {
        let view = AnchorView(frame: .zero)
        view.role = role
        view.targetWindow = window
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ nsView: AnchorView, context: Context) {
        nsView.role = role
        nsView.targetWindow = window
        if let controllerWindow = nsView.window ?? window {
            MeetingTitlebarOverlayController.controller(for: controllerWindow).register(anchor: nsView)
        }
    }
}

struct MeetingTitlebarOverlayState: Equatable {
    var mounted: Bool = false
    var splitActive: Bool = true
    var meetingKey: String = ""
    var title: String = ""
    var subtitle: String = ""
    var canRename: Bool = false
    var progress: CGFloat = 0
    var modalOpen: Bool = false
    var colorScheme: ColorScheme? = nil
    var floatingPanelOpen: Bool = false
    var floatingPanelMounted: Bool = false
    var floatingPanelVisualVisible: Bool = false
    var floatingPanelWidth: CGFloat = 0
    var floatingCardInset: CGFloat = 0
    var floatingCardCornerRadius: CGFloat = 0
    var usesMacOS26UnderGlassStyle: Bool = false
}

@MainActor @Observable
fileprivate final class MeetingTitlebarOverlayModel {
    var visible: Bool = false
    var meetingKey: String = ""
    var title: String = ""
    var subtitle: String = ""
    var canRename: Bool = false
    var maxWidth: CGFloat = 0
    var progress: CGFloat = 0
    var modalOpen: Bool = false
    var colorScheme: ColorScheme? = nil
    var floatingPanelOpen: Bool = false
}

/// Bridges `LibraryView` compact-header state into a per-window AppKit titlebar overlay
/// hosted inside `NSToolbarView`. Positioning is recomputed synchronously on every split,
/// toolbar, and window layout change plus a short vsync display link during sidebar slides,
/// keeping the title anchored to `max(sidebarEdgeX + 12, leadingControlsMaxX + 12)` and
/// truncating or hiding before trailing buttons can overflow. When a floating sidebar panel
/// covers the leading portion of the title, only the covered slice fades out/in synchronously
/// with the panel via CoreAnimation while clicks on the uncovered slice dismiss the panel without renaming.
@MainActor final class MeetingTitlebarOverlayController: NSObject {
    private static var associatedKey: UInt8 = 0
    private static let minReadableTitleWidth: CGFloat = 52
    private static let maxDesiredTitleWidth: CGFloat = 320
    private static let horizontalEdgeSpacing: CGFloat = 12
    private static let hoverBleed: CGFloat = 4
    private static let coverFadeDuration: TimeInterval = 0.45

    private struct OverlayRootView: View {
        let model: MeetingTitlebarOverlayModel
        let blurRadius: CGFloat
        let onCommit: (String) -> Void
        let onSizeChange: ((CGSize) -> Void)?

        var body: some View {
            Group {
                if model.visible && model.maxWidth > 0 {
                    let base = MeetingWindowTitleView(
                        title: model.title,
                        subtitle: model.subtitle,
                        canRename: model.canRename,
                        maxWidth: model.maxWidth,
                        floatingPanelOpen: model.floatingPanelOpen,
                        onCommit: onCommit
                    )
                    .id(model.meetingKey)
                    .padding(MeetingTitlebarOverlayController.hoverBleed)

                    Group {
                        if blurRadius > 0 {
                            base
                                .blur(radius: blurRadius)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        } else {
                            base
                                .background {
                                    if let onSizeChange {
                                        GeometryReader { proxy in
                                            Color.clear
                                                .onAppear { onSizeChange(proxy.size) }
                                                .onChange(of: proxy.size) { _, next in onSizeChange(next) }
                                        }
                                    }
                                }
                                .allowsHitTesting(!model.modalOpen && !model.floatingPanelOpen && model.progress > 0.01)
                                .accessibilityHidden(model.modalOpen || model.floatingPanelOpen || model.progress <= 0.01)
                        }
                    }
                    .opacity(model.progress)
                }
            }
            .preferredColorScheme(model.colorScheme)
        }
    }

    private class FlippedFalseHostView: NSView {
        override var isFlipped: Bool { false }
    }

    private final class PassiveBlurHostView: FlippedFalseHostView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func isAccessibilityElement() -> Bool { false }
    }

    private final class ContainerView: NSView {
        var allowsInteraction = false
        var floatingPanelOpen = false
        var coveredWindowRect: NSRect = .zero
        var floatingCardCornerRadius: CGFloat = 0
        var onNeedsLayout: (() -> Void)?
        var onDismissFloatingSidebar: (() -> Void)?

        override var isFlipped: Bool { false }

        private func isCoveredWindowPoint(_ windowPoint: NSPoint) -> Bool {
            guard coveredWindowRect.width > 0.5, coveredWindowRect.height > 0.5 else { return false }
            guard coveredWindowRect.contains(windowPoint) else { return false }
            guard floatingCardCornerRadius > 0 else { return true }
            let path = CGPath(
                roundedRect: coveredWindowRect,
                cornerWidth: floatingCardCornerRadius,
                cornerHeight: floatingCardCornerRadius,
                transform: nil
            )
            return path.contains(windowPoint)
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard allowsInteraction, !isHidden, alphaValue > 0.01 else { return nil }
            let local = convert(point, from: superview)
            guard bounds.contains(local) else { return nil }
            if floatingPanelOpen {
                let windowPoint = convert(local, to: nil)
                if isCoveredWindowPoint(windowPoint) {
                    return nil
                }
                return self
            }
            return super.hitTest(point)
        }

        override func mouseDown(with event: NSEvent) {
            if floatingPanelOpen {
                onDismissFloatingSidebar?()
                return
            }
            super.mouseDown(with: event)
        }

        override func rightMouseDown(with event: NSEvent) {
            if floatingPanelOpen {
                return
            }
            super.rightMouseDown(with: event)
        }

        override func layout() {
            super.layout()
            onNeedsLayout?()
        }
    }

    private weak var window: NSWindow?
    private weak var toolbarView: NSView?
    private var containerView: ContainerView?
    private var maskHostView: FlippedFalseHostView?
    private var hostingView: NSHostingView<OverlayRootView>?
    private var blurMaskHostView: PassiveBlurHostView?
    private var blurHostingView: NSHostingView<OverlayRootView>?
    private let titleMaskRootLayer = CALayer()
    private let coveredMaskLayer: CAShapeLayer = {
        let layer = CAShapeLayer()
        layer.fillColor = NSColor.black.cgColor
        layer.opacity = 1.0
        return layer
    }()
    private let uncoveredMaskLayer: CAShapeLayer = {
        let layer = CAShapeLayer()
        layer.fillColor = NSColor.black.cgColor
        layer.fillRule = .evenOdd
        layer.opacity = 1.0
        return layer
    }()
    private let blurMaskLayer: CAShapeLayer = {
        let layer = CAShapeLayer()
        layer.fillColor = NSColor.black.cgColor
        layer.opacity = 1.0
        return layer
    }()
    private let overlayModel = MeetingTitlebarOverlayModel()
    private var state = MeetingTitlebarOverlayState()
    private var committedFloatingPanelVisualVisible = false
    private var measuredContentSize: CGSize = .zero
    private var lastLayoutMeasureKey: String = ""
    private var onCommit: (String) -> Void = { _ in }
    private var onDismissFloatingSidebar: () -> Void = {}
    private var anchors: [ToolbarOverlayEdgeAnchor.AnchorView] = []
    private var cachedLeadingControlsMaxX: CGFloat = 0
    private var observedViews: Set<ObjectIdentifier> = []
    private var viewObserverTokens: [NSObjectProtocol] = []
    private var windowObserverTokens: [NSObjectProtocol] = []
    private var collapseObservation: NSKeyValueObservation?
    private weak var observedSplitView: NSSplitView?
    private weak var observedSidebarItem: NSSplitViewItem?
    private weak var cachedGlassView: NSView?
    private weak var cachedGlassWrapper: NSView?
    private var cutoutEffectsActive = false
    nonisolated(unsafe) private var displayLink: CADisplayLink?
    private var transitionDeadline: CFTimeInterval = 0
    private var sidebarSettlement: (show: Bool, deadline: CFTimeInterval, finish: () -> Void)?
    private var isUpdatingLayout = false
    private var titleMaskAnimationToken = 0
    private var titleMaskAnimating = false
    private var lastNotifiedTitleMaskState = ""
    var onTitleMaskStateChange: ((String) -> Void)?

    var titleMaskState: String {
        guard state.mounted else { return "hidden" }
        if titleMaskAnimating { return "animating" }
        guard let maskHostView else { return "unmasked" }
        if maskHostView.layer?.mask === titleMaskRootLayer && coveredMaskLayer.opacity <= 0.01 {
            return "masked"
        }
        if maskHostView.layer?.mask == nil {
            return "unmasked"
        }
        return "animating"
    }

    private func notifyTitleMaskStateIfNeeded() {
        guard onTitleMaskStateChange != nil else { return }
        let next = titleMaskState
        guard next != lastNotifiedTitleMaskState else { return }
        lastNotifiedTitleMaskState = next
        onTitleMaskStateChange?(next)
    }

    private init(window: NSWindow) {
        self.window = window
        super.init()
        titleMaskRootLayer.addSublayer(coveredMaskLayer)
        titleMaskRootLayer.addSublayer(uncoveredMaskLayer)
        installWindowObservers(window)
    }

    deinit {
        displayLink?.invalidate()
        collapseObservation?.invalidate()
        for token in windowObserverTokens { NotificationCenter.default.removeObserver(token) }
        for token in viewObserverTokens { NotificationCenter.default.removeObserver(token) }
    }

    static func controller(for window: NSWindow) -> MeetingTitlebarOverlayController {
        if let existing = objc_getAssociatedObject(window, &associatedKey) as? MeetingTitlebarOverlayController {
            return existing
        }
        let created = MeetingTitlebarOverlayController(window: window)
        objc_setAssociatedObject(window, &associatedKey, created, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return created
    }

    func update(
        state: MeetingTitlebarOverlayState,
        onCommit: @escaping (String) -> Void,
        onDismissFloatingSidebar: @escaping () -> Void = {}
    ) {
        self.onCommit = onCommit
        self.onDismissFloatingSidebar = onDismissFloatingSidebar
        let splitChanged = self.state.splitActive != state.splitActive
        let mountedChanged = self.state.mounted != state.mounted
        if self.state.meetingKey != state.meetingKey || self.state.title != state.title || self.state.subtitle != state.subtitle {
            measuredContentSize = .zero
        }
        if !state.floatingPanelMounted {
            resetFloatingCutoutAnimations()
        }
        var syncedState = state
        syncedState.floatingPanelVisualVisible = committedFloatingPanelVisualVisible
        self.state = syncedState
        if !syncedState.splitActive || !syncedState.mounted {
            if !syncedState.splitActive { cachedLeadingControlsMaxX = 0 }
        }
        if splitChanged || mountedChanged {
            noteTransition(duration: 0.65)
        }
        layoutNow()
    }

    func setFloatingPanelVisualVisible(_ visible: Bool) {
        guard state.floatingPanelMounted else {
            resetFloatingCutoutAnimations()
            return
        }
        guard committedFloatingPanelVisualVisible != visible else { return }
        cutoutEffectsActive = true
        committedFloatingPanelVisualVisible = visible
        state.floatingPanelVisualVisible = visible

        let targetCover: Float = visible ? 0.0 : 1.0
        let currentCover = coveredMaskLayer.presentation()?.opacity ?? coveredMaskLayer.opacity
        let targetBlur: Float = (visible && state.usesMacOS26UnderGlassStyle) ? 0.18 : 0.0
        let currentBlur = blurMaskHostView?.layer?.presentation()?.opacity ?? blurMaskHostView?.layer?.opacity ?? 0.0

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        coveredMaskLayer.opacity = targetCover
        if let blurLayer = blurMaskHostView?.layer {
            blurLayer.opacity = targetBlur
        }
        CATransaction.commit()

        let trackTitleMask = onTitleMaskStateChange != nil
        if trackTitleMask {
            titleMaskAnimationToken &+= 1
            let animToken = titleMaskAnimationToken
            titleMaskAnimating = true
            notifyTitleMaskStateIfNeeded()

            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.titleMaskAnimationToken == animToken else { return }
                    self.titleMaskAnimating = false
                    self.notifyTitleMaskStateIfNeeded()
                }
            }
        }
        let coverAnim = CABasicAnimation(keyPath: "opacity")
        coverAnim.fromValue = currentCover
        coverAnim.toValue = targetCover
        coverAnim.duration = Self.coverFadeDuration
        coverAnim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        coveredMaskLayer.add(coverAnim, forKey: "coverOpacity")

        if state.usesMacOS26UnderGlassStyle, let blurLayer = blurMaskHostView?.layer {
            let blurAnim = CABasicAnimation(keyPath: "opacity")
            blurAnim.fromValue = currentBlur
            blurAnim.toValue = targetBlur
            blurAnim.duration = Self.coverFadeDuration
            blurAnim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            blurLayer.add(blurAnim, forKey: "coverBlurOpacity")
        }
        if trackTitleMask {
            CATransaction.commit()
        }
    }

    private func resetFloatingCutoutAnimations() {
        guard cutoutEffectsActive || committedFloatingPanelVisualVisible else { return }
        cutoutEffectsActive = false
        committedFloatingPanelVisualVisible = false
        titleMaskAnimationToken &+= 1
        titleMaskAnimating = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        coveredMaskLayer.removeAllAnimations()
        coveredMaskLayer.opacity = 1.0
        uncoveredMaskLayer.path = nil
        maskHostView?.layer?.mask = nil
        if let blurHost = blurMaskHostView {
            blurHost.isHidden = true
            blurHost.layer?.removeAllAnimations()
            blurHost.layer?.opacity = 0.0
        }
        blurMaskLayer.path = nil
        CATransaction.commit()
        notifyTitleMaskStateIfNeeded()
    }

    func noteTransition(duration: TimeInterval = 0.65) {
        transitionDeadline = max(transitionDeadline, CACurrentMediaTime() + duration)
        ensureDisplayLinkRunning()
        layoutNow()
    }

    /// The split can outlive SwiftUI's animation. Sample on the window's
    /// existing display link, including when there is no meeting title.
    func whenSidebarSettled(show: Bool, finish: @escaping () -> Void) {
        noteTransition()
        guard displayLink != nil else { finish(); return }
        sidebarSettlement = (show, transitionDeadline, finish)
    }

    func register(anchor: ToolbarOverlayEdgeAnchor.AnchorView) {
        anchors.removeAll { $0.window == nil && $0.targetWindow == nil }
        if !anchors.contains(where: { $0 === anchor }) {
            anchors.append(anchor)
        }
        observeViewFrame(anchor)
        layoutNow()
    }

    func noteAnchorLayout() {
        layoutNow()
    }

    private func installWindowObservers(_ window: NSWindow) {
        let nc = NotificationCenter.default
        windowObserverTokens.append(nc.addObserver(
            forName: NSWindow.didResizeNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.layoutNow() }
        })
        windowObserverTokens.append(nc.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopDisplayLink() }
        })
        windowObserverTokens.append(nc.addObserver(
            forName: .zirmetoToggleSidebar,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.noteTransition(duration: 0.70) }
        })
    }

    private func ensureDisplayLinkRunning() {
        guard displayLink == nil, let hostView = toolbarView ?? window?.contentView?.superview else { return }
        let link = hostView.displayLink(target: self, selector: #selector(handleDisplayLink(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        sidebarSettlement = nil
    }

    @objc private func handleDisplayLink(_ sender: CADisplayLink) {
        layoutNow()
        // Use the same instant for both deadlines. Reading the clock again
        // after inspecting the split can drop the last tick without finishing.
        let now = CACurrentMediaTime()
        if let pending = sidebarSettlement,
           now >= pending.deadline || settledSidebarVisibility() == pending.show {
            sidebarSettlement = nil
            pending.finish()
        }
        // The completion may itself have started the reverse transition.
        if now >= transitionDeadline {
            stopDisplayLink()
        }
    }

    private func observeViewFrame(_ view: NSView) {
        let id = ObjectIdentifier(view)
        guard observedViews.insert(id).inserted else { return }
        view.postsFrameChangedNotifications = true
        viewObserverTokens.append(NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification,
            object: view,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.layoutNow() }
        })
    }

    private func ensureSplitObservers(splitView: NSSplitView, sidebarItem: NSSplitViewItem?, watchedViews: [NSView]) {
        if observedSplitView !== splitView {
            observedSplitView = splitView
            let nc = NotificationCenter.default
            viewObserverTokens.append(nc.addObserver(
                forName: NSSplitView.willResizeSubviewsNotification,
                object: splitView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.noteTransition(duration: 0.70) }
            })
            viewObserverTokens.append(nc.addObserver(
                forName: NSSplitView.didResizeSubviewsNotification,
                object: splitView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.layoutNow() }
            })
        }
        if let sidebarItem, observedSidebarItem !== sidebarItem {
            observedSidebarItem = sidebarItem
            collapseObservation?.invalidate()
            collapseObservation = sidebarItem.observe(\.isCollapsed, options: [.old, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    self?.noteTransition(duration: 0.70)
                }
            }
        }
        for v in watchedViews {
            observeViewFrame(v)
        }
    }

    func layoutNow() {
        guard !isUpdatingLayout else { return }
        isUpdatingLayout = true
        defer { isUpdatingLayout = false }

        guard let window, let themeFrame = window.contentView?.superview else { return }
        let toolbarView: NSView?
        if let cached = self.toolbarView, cached.window === window, Self.isDescendant(cached, of: themeFrame) {
            toolbarView = cached
        } else if let found = Self.findToolbarView(in: themeFrame) {
            self.toolbarView = found
            observeViewFrame(found)
            toolbarView = found
        } else {
            self.toolbarView = nil
            toolbarView = nil
        }
        guard let toolbarView else { return }

        guard state.mounted && state.progress > 0.001 else {
            if let containerView, let hostingView {
                hideOverlay(containerView: containerView, hostingView: hostingView)
            }
            return
        }

        ensureOverlayViews(attachedTo: toolbarView)
        guard let containerView, let hostingView else { return }

        let sidebarEdgeX = measureSidebarEdgeX(in: window, themeFrame: themeFrame)
        let leadingControlsMaxX = measureLeadingControlsMaxX(in: window, toolbarView: toolbarView)
        let trailingMinX = measureTrailingButtonsMinX(in: window, toolbarView: toolbarView)

        let titleX = max(sidebarEdgeX, leadingControlsMaxX) + Self.horizontalEdgeSpacing
        let maxRightX = trailingMinX - Self.horizontalEdgeSpacing
        let availableWidth = max(0, maxRightX - titleX)

        guard availableWidth >= Self.minReadableTitleWidth else {
            hideOverlay(containerView: containerView, hostingView: hostingView)
            return
        }

        let allowedWidth = min(Self.maxDesiredTitleWidth, availableWidth)
        let measureKey = "\(state.meetingKey)|\(state.title)|\(state.subtitle)|\(Int((allowedWidth * 10).rounded()))|\(String(describing: state.colorScheme))"
        let needsMeasureLayout = !overlayModel.visible || lastLayoutMeasureKey != measureKey
        lastLayoutMeasureKey = measureKey

        var modelChanged = false
        func setIfChanged<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<MeetingTitlebarOverlayModel, Value>, _ newValue: Value) {
            if overlayModel[keyPath: keyPath] != newValue {
                overlayModel[keyPath: keyPath] = newValue
                modelChanged = true
            }
        }

        setIfChanged(\.visible, true)
        setIfChanged(\.meetingKey, state.meetingKey)
        setIfChanged(\.title, state.title)
        setIfChanged(\.subtitle, state.subtitle)
        setIfChanged(\.canRename, state.canRename)
        setIfChanged(\.maxWidth, allowedWidth)
        setIfChanged(\.progress, state.progress)
        setIfChanged(\.modalOpen, state.modalOpen)
        setIfChanged(\.colorScheme, state.colorScheme)
        setIfChanged(\.floatingPanelOpen, state.floatingPanelOpen)

        if needsMeasureLayout {
            hostingView.invalidateIntrinsicContentSize()
            hostingView.layoutSubtreeIfNeeded()
        }

        let fitting = hostingView.fittingSize
        let rawW = fitting.width > 1 ? fitting.width : measuredContentSize.width
        let rawH = fitting.height > 1 ? fitting.height : max(30, measuredContentSize.height)
        let clampedW = max(Self.minReadableTitleWidth, min(allowedWidth + Self.hoverBleed * 2, ceil(rawW)))
        let clampedH = max(28, min(toolbarView.bounds.height, ceil(rawH)))

        let titleOriginX = toolbarView.convert(NSPoint(x: titleX, y: 0), from: nil).x - Self.hoverBleed
        let centeredY = (toolbarView.bounds.height - clampedH) / 2
        let riseOffset = (1 - state.progress) * 6
        let originY = toolbarView.isFlipped ? (centeredY + riseOffset) : (centeredY - riseOffset)

        let cardWindowRect = floatingCardAppKitWindowRect(for: window)
        containerView.allowsInteraction = !state.modalOpen && state.progress > 0.01
        containerView.floatingPanelOpen = state.floatingPanelOpen
        containerView.coveredWindowRect = cardWindowRect
        containerView.floatingCardCornerRadius = state.floatingCardCornerRadius
        containerView.onDismissFloatingSidebar = { [weak self] in
            self?.onDismissFloatingSidebar()
        }
        containerView.isHidden = false
        containerView.alphaValue = 1

        let targetFrame = NSRect(x: titleOriginX, y: originY, width: clampedW, height: clampedH)
        let hostBounds = NSRect(origin: .zero, size: targetFrame.size)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if containerView.frame != targetFrame {
            containerView.frame = targetFrame
        }
        if let maskHostView, maskHostView.frame != hostBounds {
            maskHostView.frame = hostBounds
        }
        if hostingView.frame != hostBounds {
            hostingView.frame = hostBounds
        }
        if let blurMaskHostView, blurMaskHostView.frame != hostBounds {
            blurMaskHostView.frame = hostBounds
        }
        if let blurHostingView, blurHostingView.frame != hostBounds {
            blurHostingView.frame = hostBounds
        }
        updateFloatingCutoutGeometry(hostBounds: hostBounds, cardWindowRect: cardWindowRect)
        CATransaction.commit()

        if modelChanged {
            hostingView.rootView = makeRootView()
            if state.usesMacOS26UnderGlassStyle, let blurHostingView {
                blurHostingView.rootView = makeBlurRootView()
            }
        }
        if modelChanged && !needsMeasureLayout {
            hostingView.layoutSubtreeIfNeeded()
        }
        if state.usesMacOS26UnderGlassStyle && state.floatingPanelMounted, let blurHostingView {
            blurHostingView.layoutSubtreeIfNeeded()
        }
    }

    private func updateFloatingCutoutGeometry(hostBounds: NSRect, cardWindowRect: NSRect) {
        guard let maskHostView else { return }
        let localCover = cardWindowRect.width > 0.5 && cardWindowRect.height > 0.5
            ? maskHostView.convert(cardWindowRect, from: nil)
            : .zero
        if state.floatingPanelMounted && localCover.width > 0.5 && localCover.height > 0.5 {
            cutoutEffectsActive = true
            titleMaskRootLayer.frame = hostBounds
            coveredMaskLayer.frame = hostBounds
            coveredMaskLayer.path = CGPath(rect: hostBounds, transform: nil)
            uncoveredMaskLayer.frame = hostBounds
            let uncoveredPath = CGMutablePath()
            uncoveredPath.addRect(hostBounds)
            let radius = min(state.floatingCardCornerRadius, min(localCover.width, localCover.height) / 2)
            if radius > 0 {
                uncoveredPath.addRoundedRect(in: localCover, cornerWidth: radius, cornerHeight: radius)
            } else {
                uncoveredPath.addRect(localCover)
            }
            uncoveredMaskLayer.path = uncoveredPath
            if maskHostView.layer?.mask !== titleMaskRootLayer {
                maskHostView.layer?.mask = titleMaskRootLayer
            }
            if state.usesMacOS26UnderGlassStyle, let blurMaskHostView {
                blurMaskHostView.isHidden = false
                blurMaskLayer.frame = hostBounds
                let insetRect = localCover.insetBy(dx: 1, dy: 1)
                if insetRect.width > 0.5 && insetRect.height > 0.5 {
                    let blurR = min(max(0, state.floatingCardCornerRadius - 1), min(insetRect.width, insetRect.height) / 2)
                    blurMaskLayer.path = blurR > 0
                        ? CGPath(roundedRect: insetRect, cornerWidth: blurR, cornerHeight: blurR, transform: nil)
                        : CGPath(rect: insetRect, transform: nil)
                } else {
                    blurMaskLayer.path = nil
                }
            } else {
                blurMaskHostView?.isHidden = true
            }
        } else {
            maskHostView.layer?.mask = nil
            uncoveredMaskLayer.path = nil
            blurMaskHostView?.isHidden = true
            blurMaskLayer.path = nil
        }
        notifyTitleMaskStateIfNeeded()
    }

    private func floatingCardAppKitWindowRect(for window: NSWindow) -> NSRect {
        guard state.floatingPanelMounted, state.floatingPanelWidth > 0 else { return .zero }
        let inset = state.floatingCardInset
        let cardWidth = inset > 0 ? max(260, state.floatingPanelWidth - inset) : state.floatingPanelWidth
        let cardHeight = max(0, window.frame.height - inset * 2)
        return NSRect(x: inset, y: inset, width: cardWidth, height: cardHeight)
    }

    private func hideOverlay(containerView: ContainerView, hostingView: NSHostingView<OverlayRootView>) {
        containerView.allowsInteraction = false
        containerView.floatingPanelOpen = false
        containerView.coveredWindowRect = .zero
        containerView.floatingCardCornerRadius = 0
        containerView.isHidden = true
        lastLayoutMeasureKey = ""
        resetFloatingCutoutAnimations()
        var changed = false
        if overlayModel.visible { overlayModel.visible = false; changed = true }
        if overlayModel.colorScheme != state.colorScheme { overlayModel.colorScheme = state.colorScheme; changed = true }
        if overlayModel.floatingPanelOpen { overlayModel.floatingPanelOpen = false; changed = true }
        if changed {
            hostingView.rootView = makeRootView()
            hostingView.layoutSubtreeIfNeeded()
        }
    }

    private func makeRootView() -> OverlayRootView {
        OverlayRootView(
            model: overlayModel,
            blurRadius: 0,
            onCommit: { [weak self] newTitle in
                self?.onCommit(newTitle)
            },
            onSizeChange: { [weak self] size in
                guard let self else { return }
                if abs(self.measuredContentSize.width - size.width) > 0.5 || abs(self.measuredContentSize.height - size.height) > 0.5 {
                    self.measuredContentSize = size
                    self.layoutNow()
                }
            }
        )
    }

    private func makeBlurRootView() -> OverlayRootView {
        OverlayRootView(
            model: overlayModel,
            blurRadius: 5,
            onCommit: { _ in },
            onSizeChange: nil
        )
    }

    private func ensureOverlayViews(attachedTo toolbarView: NSView) {
        if containerView == nil || hostingView == nil {
            let container = ContainerView(frame: .zero)
            container.identifier = NSUserInterfaceItemIdentifier("zirmeto-titlebar-overlay-container")
            container.wantsLayer = true
            container.isHidden = true

            let maskHost = FlippedFalseHostView(frame: .zero)
            maskHost.wantsLayer = true
            maskHost.autoresizingMask = [.width, .height]
            let host = NSHostingView(rootView: makeRootView())
            host.translatesAutoresizingMaskIntoConstraints = true
            host.autoresizingMask = [.width, .height]
            maskHost.addSubview(host)
            container.addSubview(maskHost)

            let blurHostContainer = PassiveBlurHostView(frame: .zero)
            blurHostContainer.wantsLayer = true
            blurHostContainer.layer?.opacity = 0.0
            blurHostContainer.layer?.mask = blurMaskLayer
            blurHostContainer.autoresizingMask = [.width, .height]
            blurHostContainer.isHidden = true
            let blurHost = NSHostingView(rootView: makeBlurRootView())
            blurHost.translatesAutoresizingMaskIntoConstraints = true
            blurHost.autoresizingMask = [.width, .height]
            blurHostContainer.addSubview(blurHost)
            container.addSubview(blurHostContainer)

            self.containerView = container
            self.maskHostView = maskHost
            self.hostingView = host
            self.blurMaskHostView = blurHostContainer
            self.blurHostingView = blurHost
        }
        if let containerView,
           containerView.superview !== toolbarView || toolbarView.subviews.last !== containerView {
            toolbarView.addSubview(containerView, positioned: .above, relativeTo: nil)
        }
    }

    /// Require AppKit's collapse state and the presented sidebar to agree.
    /// During the slide the model frame can already be at the destination.
    private func settledSidebarVisibility() -> Bool? {
        guard let window, let content = window.contentView,
              let split = Self.findSplitView(in: content),
              let controller = split.delegate as? NSSplitViewController,
              let item = controller.splitViewItems.first(where: { $0.behavior == .sidebar })
                  ?? controller.splitViewItems.first else { return nil }
        var view = item.viewController.view
        while let parent = view.superview, parent !== split { view = parent }
        if view.superview !== split || view.isHiddenOrHasHiddenAncestor {
            return item.isCollapsed ? false : nil
        }
        let frame = Self.effectiveWindowRect(of: view, in: window, themeFrame: content.superview)
        if item.isCollapsed { return frame.maxX <= 1 || frame.width <= 1 ? false : nil }
        let destination = view.convert(view.bounds, to: nil)
        guard frame.width > 1, frame.maxX > 1, abs(frame.maxX - destination.maxX) <= 1 else { return nil }
        return true
    }

    private func measureSidebarEdgeX(in window: NSWindow, themeFrame: NSView) -> CGFloat {
        guard state.splitActive,
              let contentView = window.contentView else {
            return 0
        }
        let splitView: NSSplitView?
        if let cached = self.observedSplitView, cached.window === window, Self.isDescendant(cached, of: contentView) {
            splitView = cached
        } else {
            splitView = Self.findSplitView(in: contentView)
        }
        guard let splitView,
              let splitController = splitView.delegate as? NSSplitViewController,
              let sidebarItem = splitController.splitViewItems.first(where: { $0.behavior == .sidebar })
                ?? splitController.splitViewItems.first else {
            return 0
        }

        let sidebarContent = sidebarItem.viewController.view
        var wrapper = sidebarContent
        while let parent = wrapper.superview, parent !== splitView {
            wrapper = parent
        }
        guard wrapper.superview === splitView else { return 0 }

        var watched: [NSView] = [wrapper]
        var glassView: NSView?
        if #available(macOS 26.0, *) {
            if let existing = cachedGlassView,
               cachedGlassWrapper === wrapper,
               existing.window === window,
               Self.isDescendant(existing, of: wrapper) {
                glassView = existing
            } else if let found = Self.findGlassView(in: wrapper) {
                cachedGlassView = found
                cachedGlassWrapper = wrapper
                glassView = found
            } else {
                cachedGlassView = nil
                cachedGlassWrapper = nil
            }
            if let glassView { watched.append(glassView) }
        }

        let detailItem = splitController.splitViewItems.first { $0 !== sidebarItem }
        var detailWrapper: NSView?
        if let detailContent = detailItem?.viewController.view {
            var dw = detailContent
            while let parent = dw.superview, parent !== splitView {
                dw = parent
            }
            if dw.superview === splitView {
                detailWrapper = dw
                watched.append(dw)
            }
        }
        ensureSplitObservers(splitView: splitView, sidebarItem: sidebarItem, watchedViews: watched)

        if wrapper.isHiddenOrHasHiddenAncestor { return 0 }
        let wrapperRect = Self.effectiveWindowRect(of: wrapper, in: window, themeFrame: themeFrame)
        if wrapperRect.width <= 0.5 || wrapperRect.maxX <= 0.5 { return 0 }

        if #available(macOS 26.0, *) {
            if let glassView {
                let glassRect = Self.effectiveWindowRect(of: glassView, in: window, themeFrame: themeFrame)
                return max(0, min(wrapperRect.maxX, glassRect.maxX))
            }
            return max(0, wrapperRect.maxX)
        } else {
            if let detailWrapper {
                let detailRect = Self.effectiveWindowRect(of: detailWrapper, in: window, themeFrame: themeFrame)
                if detailRect.minX >= wrapperRect.maxX - 0.5 {
                    return detailRect.minX
                }
            }
            return wrapperRect.maxX + (wrapperRect.maxX > 1 ? splitView.dividerThickness : 0)
        }
    }

    private func measureLeadingControlsMaxX(in window: NSWindow, toolbarView: NSView) -> CGFloat {
        anchors.removeAll { $0.window == nil && $0.targetWindow == nil }
        var maxX: CGFloat = 0
        for anchor in anchors where anchor.role == .leadingEnd && anchor.window === window {
            guard !anchor.isHiddenOrHasHiddenAncestor, anchor.bounds.width > 0 else { continue }
            let rect = Self.effectiveWindowRect(of: anchor, in: window, themeFrame: window.contentView?.superview)
            if rect.maxX > 1 {
                maxX = max(maxX, rect.maxX)
            }
        }
        if maxX > 1 {
            cachedLeadingControlsMaxX = maxX
            return maxX
        }
        if cachedLeadingControlsMaxX > 1 {
            return cachedLeadingControlsMaxX
        }
        // Fallback before anchor mounts: scan left non-spacer toolbar item viewers.
        let limitX = window.frame.width * 0.72
        for sub in toolbarView.subviews where NSStringFromClass(type(of: sub)).contains("ToolbarItemViewer") {
            guard !sub.isHidden else { continue }
            let r = Self.effectiveWindowRect(of: sub, in: window, themeFrame: window.contentView?.superview)
            if r.minX < limitX && r.width >= 20 && r.maxX < limitX {
                maxX = max(maxX, r.maxX)
            }
        }
        return maxX
    }

    private func measureTrailingButtonsMinX(in window: NSWindow, toolbarView: NSView) -> CGFloat {
        anchors.removeAll { $0.window == nil && $0.targetWindow == nil }
        var minX = window.frame.width - 16
        var found = false
        for anchor in anchors where anchor.role == .trailingStart && anchor.window === window {
            guard !anchor.isHiddenOrHasHiddenAncestor else { continue }
            let targetView = Self.enclosingToolbarButtonView(for: anchor, inside: toolbarView) ?? anchor
            let r = Self.effectiveWindowRect(of: targetView, in: window, themeFrame: window.contentView?.superview)
            if r.width >= 14 && r.minX > max(180, cachedLeadingControlsMaxX) {
                minX = min(minX, r.minX)
                found = true
            }
        }
        if found { return minX }

        let mid = max(200, cachedLeadingControlsMaxX)
        for sub in toolbarView.subviews where NSStringFromClass(type(of: sub)).contains("ToolbarItemViewer") {
            guard !sub.isHidden else { continue }
            let r = Self.effectiveWindowRect(of: sub, in: window, themeFrame: window.contentView?.superview)
            if r.minX > mid && r.width >= 20 && r.width <= 160 {
                minX = min(minX, r.minX)
            }
        }
        return minX
    }

    private static func enclosingToolbarButtonView(for view: NSView, inside toolbarView: NSView) -> NSView? {
        var glassOrControl: NSView?
        var viewer: NSView?
        var current: NSView? = view
        while let node = current, node !== toolbarView {
            let cls = NSStringFromClass(type(of: node))
            if glassOrControl == nil && (cls == "NSGlassEffectView" || node is NSControl) {
                glassOrControl = node
            }
            if cls.contains("ToolbarItemViewer") {
                viewer = node
                break
            }
            current = node.superview
        }
        return glassOrControl ?? viewer
    }

    private static func effectiveWindowRect(of view: NSView, in window: NSWindow, themeFrame: NSView?) -> NSRect {
        if let themeFrame,
           let rootLayer = themeFrame.layer,
           let viewLayer = view.layer,
           hasActiveLayerAnimation(from: viewLayer, upTo: rootLayer),
           let pres = viewLayer.presentation(),
           let rootPres = rootLayer.presentation() {
            let rectInRoot = pres.convert(pres.bounds, to: rootPres)
            return themeFrame.convert(rectInRoot, to: nil)
        }
        return view.convert(view.bounds, to: nil)
    }

    private static func hasActiveLayerAnimation(from leaf: CALayer, upTo root: CALayer) -> Bool {
        var current: CALayer? = leaf
        while let layer = current {
            if !(layer.animationKeys()?.isEmpty ?? true) {
                return true
            }
            if layer === root { break }
            current = layer.superlayer
        }
        return false
    }

    private static func isDescendant(_ view: NSView, of ancestor: NSView) -> Bool {
        var current: NSView? = view
        while let node = current {
            if node === ancestor { return true }
            current = node.superview
        }
        return false
    }

    private static func findToolbarView(in root: NSView) -> NSView? {
        let cls = NSStringFromClass(type(of: root))
        if cls == "NSToolbarView" || cls.contains("ToolbarView") {
            return root
        }
        for sub in root.subviews {
            if let found = findToolbarView(in: sub) { return found }
        }
        return nil
    }

    private static func findSplitView(in root: NSView) -> NSSplitView? {
        if let split = root as? NSSplitView { return split }
        for sub in root.subviews {
            if let found = findSplitView(in: sub) { return found }
        }
        return nil
    }

    private static func findGlassView(in root: NSView) -> NSView? {
        if NSStringFromClass(type(of: root)) == "NSGlassEffectView" { return root }
        for sub in root.subviews {
            if let found = findGlassView(in: sub) { return found }
        }
        return nil
    }
}
