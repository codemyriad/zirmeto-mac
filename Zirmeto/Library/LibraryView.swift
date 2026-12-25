// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import ZirmetoLibrary

@MainActor @Observable
final class LibrarySidebarState {
    static let shared = LibrarySidebarState()
    var isVisible: Bool = true
}

@MainActor
private final class LibraryWindowRef {
    weak var window: NSWindow?
}

struct LibraryView: View {
    @State private var search = LibrarySearchModel.shared
    @State private var trash = MeetingTrashCoordinator.shared
    @Environment(\.undoManager) private var undoManager
    @State private var exporter = MeetingExportCoordinator.shared
    @State private var bulkExporter = BulkZipExportCoordinator.shared
    @State private var recordingDetails = RecordingDetailsCoordinator.shared
    @State private var store = LibraryStore.shared
    @State private var sessionPlayback = SessionPlaybackController()
    @State private var navigation = MeetingNavigation.shared
    #if DEBUG
    @State private var searchFixturePrepared = false
    @State private var screenshotTestSheet = false
    #endif
    private static let narrowSidebarThreshold: CGFloat = 920
    /// D-1199 item 7 (L-108): docked and floating sidebars share one `sidebarColumn`
    /// and one `LibrarySearchField` component so both presentations match identically.
    private static let usesNativeSidebarSearch = false
    private static var initialWindowWidth: CGFloat {
        #if DEBUG
        if let width = ScreenshotFixture.requestedLibrarySize?.width {
            return width
        }
        #endif
        return 1120
    }
    private static var initialIsNarrow: Bool { initialWindowWidth < narrowSidebarThreshold }
    @State private var toolbarWidth: CGFloat = Self.initialWindowWidth
    @State private var columnVisibility: NavigationSplitViewVisibility = Self.initialIsNarrow ? .detailOnly : .all
    @State private var dockedToggles = DockedSidebarToggles()
    #if DEBUG
    @State private var fixtureSidebarCommands = 0
    #endif
    @State private var toolbarInSidebar = !Self.initialIsNarrow
    @State private var userHidSidebar = false
    @State private var autoCollapsedSidebar = Self.initialIsNarrow
    @State private var floatingSidebarOpen = false
    @State private var floatingSidebarMounted = false
    @State private var floatingSidebarVisualVisible = false
    @State private var floatingSidebarCloseToken = 0
    #if DEBUG
    private static let tracksTransitionProbe = ProcessInfo.processInfo.arguments.contains("-ZirmetoSidebarTransitionProbe")
    @State private var transitionProbe: SidebarTransitionProbeState? = Self.tracksTransitionProbe ? SidebarTransitionProbeState() : nil
    @State private var dockedSidebarAnimToken = 0
    #endif
    @State private var windowRef = LibraryWindowRef()
    @State private var contextMenuMeetingKey: String?
    @State private var sidebarSearchPresented = false
    @State private var sidebarWidth: CGFloat = 390
    @State private var modernSidebarMounted = true
    @State private var collapsedWithoutAnimation = Self.initialIsNarrow
    private static var isMacOS26Only: Bool {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 26
    }
    private static let macOS26FloatingCardInset: CGFloat = 8
    private static let macOS26FloatingCardCornerRadius: CGFloat = 16
    private static let standardTitlebarHeight: CGFloat = 52
    private var shouldAnimateWidthTransition: Bool {
        windowRef.window?.inLiveResize == true
    }
    private var isNarrowWindow: Bool { toolbarWidth < Self.narrowSidebarThreshold }
    private var isFloatingSidebarVisible: Bool { isNarrowWindow && floatingSidebarOpen }
    private var isSidebarVisible: Bool { isNarrowWindow ? floatingSidebarOpen : (columnVisibility != .detailOnly) }
    private var showsToolbarGlassCircles: Bool {
        if isNarrowWindow {
            return !floatingSidebarVisualVisible
        }
        return columnVisibility == .detailOnly
    }
    private var toolbarGlassCircleFadeAnimation: Animation? {
        (isNarrowWindow || !collapsedWithoutAnimation) ? Self.sidebarSlideAnimation : nil
    }
    private var showsToolbarInSidebar: Bool {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            return toolbarInSidebar || modernSidebarMounted || (!isNarrowWindow && columnVisibility != .detailOnly)
        }
        #endif
        return toolbarInSidebar || (!isNarrowWindow && columnVisibility != .detailOnly)
    }
    private var sidebarToggleLabel: String { UXText.mac(isSidebarVisible ? "sidebar.hide" : "sidebar.show") }
    private var floatingOverlayWidth: CGFloat { min(390, max(280, toolbarWidth - 60)) }
    private static let sidebarFadeDuration: TimeInterval = 0.45
    private static let sidebarSlideAnimation: Animation = .easeInOut(duration: sidebarFadeDuration)
    private var showsEmbeddedSidebarSearch: Bool { true }
    @State private var recordCoordinator = RecordCoordinator.shared
    @State private var recorder = RecordingController.shared
    @State private var companionSetup = CompanionSetup.shared
    @State private var rename = MeetingRenameCoordinator.shared
    @State private var dateTime = MeetingDateTimeCoordinator.shared
    @State private var updates = ApplicationUpdates.shared
    @State private var speechModels = SpeechModelController.shared
    @State private var importer = LibraryImportCoordinator.shared
    @State private var dropState: LibraryDropState = .idle
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.appearsActive) private var appearsActive
    private var legacyToolbarInactiveOpacity: Double {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) { return 1.0 }
        #endif
        return appearsActive ? 1.0 : 0.45
    }
    private var showsFirstRun: Bool {
        store.loaded && store.meetings.isEmpty && importer.transientItems.isEmpty && !store.offline
    }
    private var showsSplit: Bool { !navigation.loading && !search.visible && !showsFirstRun }
    private var recordingSelected: Bool {
        store.selected.map { $0.state.lifecycle != .saved } == true && !search.visible && !showsFirstRun
    }
    private var rootSurface: some View {
        GeometryReader { geometry in
            Group {
                if navigation.loading { ProgressView() }
                else if showsFirstRun {
                    LibraryFirstRunView(
                        root: store.context.root,
                        screenshot: store.context.screenshot,
                        dropState: dropState
                    ) {
                        sessionPlayback.stop()
                        RecordCoordinator.shared.request(parent: store.context.root)
                    }
                }
                else {
                    split
                        .onAppear { handleWindowWidthChange(geometry.size.width, animate: false) }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
                .onAppear { handleWindowWidthChange(geometry.size.width, animate: false) }
                .onChange(of: geometry.size.width) { _, width in
                    handleWindowWidthChange(width, animate: shouldAnimateWidthTransition)
                }
        }
        .modifier(VoicesQuestionPresentation())
        .font(.system(size: 13))
        .safeAreaInset(edge:.bottom,spacing:0) {
            UpdateReadyFooter(updates:updates)
        }
        .safeAreaInset(edge:.top,spacing:0) {
            trashFailure

            if !store.context.screenshot && companionSetup.showLibraryState && showsSplit && !search.visible {
                BrowserConnectionStateView(identifier:"library-browser-status",presenter:.library)
                    .font(.system(size:11.5)).foregroundStyle(ZirmetoTheme.ink2).padding(.horizontal,18).padding(.vertical,8)
                    .background(ZirmetoTheme.paneGround, ignoresSafeAreaEdges: [])
            }
        }
        .task { await speechModels.refresh() }
        .onChange(of:scenePhase) { _, phase in
            if phase == .active { Task { await speechModels.refreshRecommendation() } }
        }
        .onChange(of: search.sidebarFocusRequest) { _, _ in
            handleSidebarSearchFocusRequest()
        }
        .onChange(of: columnVisibility) { _, newValue in
            if isNarrowWindow {
                if newValue != .detailOnly {
                    var reset = Transaction()
                    reset.disablesAnimations = true
                    withTransaction(reset) {
                        columnVisibility = .detailOnly
                    }
                    setFloatingSidebarOpen(!floatingSidebarOpen)
                }
            } else {
                autoCollapsedSidebar = false
                userHidSidebar = (newValue == .detailOnly)
                if newValue != .detailOnly {
                    toolbarInSidebar = true
                }
            }
            LibrarySidebarState.shared.isVisible = isSidebarVisible
            if let window = windowRef.window {
                removeModernSystemSidebarToggleIfNeeded(in: window)
                LegacyDockedSidebarTitlebarChrome.update(window: window)
                MeetingTitlebarOverlayController.controller(for: window).noteTransition()
                Task { @MainActor [weak window] in
                    for delayMs in [200, 450, 700] {
                        try? await Task.sleep(for: .milliseconds(delayMs))
                        if let window {
                            removeModernSystemSidebarToggleIfNeeded(in: window)
                            LegacyDockedSidebarTitlebarChrome.update(window: window)
                            if delayMs >= 450 {
                                handOverLegacyToolbarIfNeeded()
                            }
                        }
                    }
                }
            }
        }
        .onChange(of: sidebarWidth) { _, _ in
            if let window = windowRef.window {
                LegacyDockedSidebarTitlebarChrome.update(window: window)
            }
        }
        .onChange(of: floatingSidebarOpen) { _, _ in
            LibrarySidebarState.shared.isVisible = isSidebarVisible
            if let window = windowRef.window {
                removeModernSystemSidebarToggleIfNeeded(in: window)
            }
        }
        .onChange(of: showsToolbarInSidebar) { _, _ in
            if let window = windowRef.window {
                removeModernSystemSidebarToggleIfNeeded(in: window)
            }
        }
        .onChange(of: appearsActive) { _, _ in
            if let window = windowRef.window {
                LegacyDockedSidebarTitlebarChrome.update(window: window)
            }
        }
        .onChange(of: search.query) { _, query in
            if !query.isEmpty {
                if !search.visible { search.open() }
                else { search.refresh() }
            } else if search.visible && !search.hasActiveFilters && !search.openedWithEmptyQuery {
                search.close()
            } else if search.visible {
                search.refresh()
            }
        }
        .onChange(of: search.visible) { _, visible in
            if !visible { sidebarSearchPresented = false }
            if let window = windowRef.window {
                LegacyDockedSidebarTitlebarChrome.update(window: window)
            }
        }
        .onChange(of: sidebarSearchPresented) { _, presented in
            if !presented && search.visible && search.query.isEmpty && !search.hasActiveFilters && !search.openedWithEmptyQuery {
                search.close()
            }
        }
    }

    private var chromeWrappedSurface: some View {
        rootSurface
            .frame(minWidth: 560, minHeight: 480)
            .modifier(LibraryWindowTitleModifier(
                savedDetail: navigation.savedDetail,
                showsFirstRun: showsFirstRun,
                searchVisible: search.visible,
                format: store.format
            ))
            .toolbar {
                if showsFirstRun {
                    ToolbarItem(placement:.automatic) { Spacer() }
                    ToolbarItem(id:"first-run-actions",placement:.primaryAction) { toolbarControl }
                }
            }
            .zirmetoUnifiedToolbarChrome()
            .modifier(LegacyLibraryToolbarTransparencyModifier())
            .background(WindowAccessor { window in
                guard let window else { return }
                windowRef.window = window
                if window.accessibilityIdentifier() != "zirmeto-library-window" {
                    window.setAccessibilityIdentifier("zirmeto-library-window")
                }
                let targetBg = showsFirstRun ? ZirmetoTheme.nsMeetingPageBackground : .windowBackgroundColor
                if window.backgroundColor != targetBg {
                    window.backgroundColor = targetBg
                }
                ScrollEdgeChrome.configureUnifiedWindow(window)
                #if compiler(>=6.2)
                if #available(macOS 26.0, *) {
                    removeModernSystemSidebarToggleIfNeeded(in: window)
                } else if !window.titlebarAppearsTransparent {
                    window.titlebarAppearsTransparent = true
                }
                #else
                if !window.titlebarAppearsTransparent {
                    window.titlebarAppearsTransparent = true
                }
                #endif
                if window.titleVisibility != .hidden {
                    window.titleVisibility = .hidden
                }
                LegacyDockedSidebarTitlebarChrome.update(window: window)
                RecordingConfirmation.attach(to: window)
                WindowClickAwayFocusController.attach(to: window) { endedControl in
                    if endedControl is NSSearchField,
                       search.visible,
                       search.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       !search.hasActiveFilters,
                       !search.openedWithEmptyQuery {
                        search.close()
                    }
                }
                SpeakerEditorChrome.update(window,visible:rename.presentation == .speakers)
                updateTitlebarOverlay(in: window, state: titlebarOverlayState)
                #if DEBUG
                if store.loaded { ScreenshotFixture.prepareLibrary(window) }
                #endif
            })
            .onChange(of: titlebarOverlayState) { _, nextState in
                if let window = windowRef.window {
                    updateTitlebarOverlay(in: window, state: nextState)
                }
            }
            .onChange(of: toolbarWidth) { _, _ in
                if let window = windowRef.window {
                    MeetingTitlebarOverlayController.controller(for: window).layoutNow()
                }
            }
            .onChange(of: isNarrowWindow) { _, _ in
                if let window = windowRef.window {
                    MeetingTitlebarOverlayController.controller(for: window).noteTransition()
                }
            }
            .disabled(rename.presentation == .speakers)
            .accessibilityHidden(rename.presentation == .speakers)
    }

    @ViewBuilder private var probedChromeSurface: some View {
        #if DEBUG
        if let transitionProbe {
            chromeWrappedSurface
                .overlay(alignment: .topLeading) {
                    SidebarTransitionProbeOverlay(
                        probe: transitionProbe,
                        mode: isNarrowWindow ? "narrow" : "wide",
                        docked: columnVisibility != .detailOnly ? "open" : "closed",
                        floating: floatingSidebarOpen ? "open" : "closed",
                        mounted: floatingSidebarMounted ? "1" : "0"
                    )
                }
        } else {
            chromeWrappedSurface
        }
        #else
        chromeWrappedSurface
        #endif
    }

    var body: some View {
        probedChromeSurface
        .overlay(alignment: .leading) {
            ZStack(alignment: .leading) {
                Group {
                    if isFloatingSidebarVisible {
                        Color.black.opacity(0.001)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .ignoresSafeArea(edges: [.horizontal, .bottom])
                            .contentShape(Rectangle())
                            .onTapGesture {
                                setFloatingSidebarOpen(false)
                            }
                            .accessibilityHidden(true)
                            .transition(.opacity)
                    }
                }
                .animation(Self.sidebarSlideAnimation, value: isFloatingSidebarVisible)

                if isNarrowWindow && floatingSidebarMounted {
                    let panelWidth = floatingOverlayWidth
                    let clipWidth = min(max(1, toolbarWidth - 1), floatingSidebarExtentWidth(for: panelWidth) + 44)
                    ZStack(alignment: .leading) {
                        floatingSidebarPanel
                    }
                    .frame(width: clipWidth, alignment: .leading)
                    .frame(maxHeight: .infinity)
                    .clipped()
                    .ignoresSafeArea(edges: .vertical)
                    .zIndex(1)
                    .allowsHitTesting(floatingSidebarOpen)
                    .accessibilityHidden(!floatingSidebarOpen)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .onExitCommand {
                if isFloatingSidebarVisible {
                    setFloatingSidebarOpen(false)
                }
            }
            .background(alignment: .topLeading) {
                if isFloatingSidebarVisible && !search.visible && search.query.isEmpty {
                    FloatingSidebarEscapeMonitor(isActive: true) {
                        setFloatingSidebarOpen(false)
                    }
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            .disabled(rename.presentation == .speakers)
            .accessibilityHidden(rename.presentation == .speakers)
        }
        .overlay {
            if rename.presentation == .speakers {
                ZStack {
                    Color.clear
                        .contentShape(Rectangle())
                        .background { SpeakerContentScrimView() }
                        .ignoresSafeArea()
                    GeometryReader { geometry in
                        ScrollView {
                            SpeakerEditorView().padding(24)
                                .frame(maxWidth:.infinity)
                                .frame(minHeight:geometry.size.height)
                        }
                    }
                }
            }
        }
         .sheet(isPresented:Binding(get:{ rename.presentation == .sheet },set:{ if !$0 { rename.cancel() } })) {
            MeetingRenameView()
        }
        .sheet(isPresented:Binding(get:{ dateTime.showing },set:{ if !$0 { dateTime.cancel() } })) {
            MeetingDateTimeView()
        }
        .sheet(isPresented:$exporter.showing) { if let meeting = exporter.meeting { MeetingExportSheet(meeting:meeting) } }
        .sheet(isPresented:$recordingDetails.showing) { RecordingDetailsSheet() }
        .overlay(alignment:.bottom) { MeetingExportNotice() }
        .overlay(alignment:.bottom) { SpeakerEditFailureNotice() }
        .overlay(alignment:.bottom) { SpeakerEditToastView() }
        #if DEBUG
        .overlay(alignment:.topLeading) {
            if RecordingFixture.enabled {
                Text(CaptureNotifications.savedFixtureTitles.joined(separator:"\n")).font(.system(size:1))
                    .frame(width:1,height:1).opacity(0.01).accessibilityIdentifier("recording-notification-fixture")
                Text(verbatim: String(fixtureSidebarCommands)).font(.system(size:1))
                    .frame(width:1,height:1).opacity(0.01).accessibilityIdentifier("sidebar-command-count")
            }
        }
        #endif
        .sheet(isPresented: $recordCoordinator.showingFirst) { RecordFirstView() }
        #if DEBUG
        .sheet(isPresented: $screenshotTestSheet) { TestRecordingView() }
        #endif
        .sheet(isPresented:Binding(get:{ companionSetup.presenter == .library },set:{ if !$0 { companionSetup.close() } })) { CompanionSetupView() }
        .onAppear {
            search.update(store.meetings)
            sessionPlayback.onFailure = { NSApp.presentError($0) }
            store.start()
            if navigation.detail == nil { openSelection() }
        }
        .onDisappear {
            dockedToggles.cancel()
            rename.cancel()
            dateTime.cancel()
            sessionPlayback.stop()
            navigation.back()
            search.close()
        }
        .onChange(of: recorder.isSaving) { _,saving in
            if saving, let folder = recorder.directory { navigation.captureBeganSaving(at:folder) }
        }
        .onChange(of: search.visible) { _, visible in
            if !visible, navigation.detail == nil { openSelection() }
        }
        .onReceive(NotificationCenter.default.publisher(for: MeetingNavigation.returnToLibrarySelection)) { _ in
            openSelection(userInitiated: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: .zirmetoToggleSidebar)) { _ in
            #if DEBUG
            if RecordingFixture.enabled { fixtureSidebarCommands += 1 }
            #endif
            toggleSidebar()
        }
        .onChange(of: store.selectedKeys) { _, _ in
            sessionPlayback.stop()
            openSelection()
        }
        .onChange(of: store.revision) { _, _ in
            search.update(store.meetings)
            if !store.offline { RecordingPageModel.reconcile(store.meetings) }
            sessionPlayback.reconcile(store.selected, offline: store.offline)
            navigation.update(store.meetings, offline: store.offline)
            if navigation.detail == nil { openSelection() }
            if recordCoordinator.openRecordingWhenReady, RecordingOverview.active,
               let current = store.meetings.first(where: { $0.libraryKey == RecordingOverview.directory?.lastPathComponent }) {
                recordCoordinator.openRecordingWhenReady = false; navigation.open(current)
            }
            #if DEBUG
            if store.context.screenshot, LibraryLaunchContext.argument("-ZirmetoScreenshot") == "recording", navigation.detail == nil,
               let meeting = store.meetings.first(where: { $0.state.lifecycle == .recording }) { navigation.open(meeting, frozen:true) }
            #endif
            #if DEBUG
            if store.context.screenshot, LibraryLaunchContext.argument("-ZirmetoScreenshot") == "search", !searchFixturePrepared {
                searchFixturePrepared = true
                search.query = "budget"; search.speaker = "Marta"; search.open()
            }
            if store.context.screenshot, LibraryLaunchContext.argument("-ZirmetoScreenshot") == "record-first", !recordCoordinator.showingFirst {
                recordCoordinator.showingFirst = true
            }
            if store.context.screenshot, LibraryLaunchContext.argument("-ZirmetoScreenshot") == "test-recording-testing", !screenshotTestSheet {
                TestRecordingController.shared.freezeForScreenshot(phase: .recording, elapsedMs: 3_000, heard: [.me], levels: [.me: 0.42, .others: 0])
                screenshotTestSheet = true
            }
            if store.context.screenshot, LibraryLaunchContext.argument("-ZirmetoScreenshot") == "test-recording-result", !screenshotTestSheet {
                TestRecordingController.shared.freezeForScreenshot(phase: .result, elapsedMs: 8_000, heard: [.me], levels: [:])
                screenshotTestSheet = true
            }
            if store.context.screenshot, LibraryLaunchContext.argument("-ZirmetoScreenshot") == "test-recording-refused", !screenshotTestSheet {
                TestRecordingController.shared.freezeRefusedForScreenshot()
                screenshotTestSheet = true
            }
            if store.context.screenshot, ["meeting","export","voices-question"].contains(LibraryLaunchContext.argument("-ZirmetoScreenshot") ?? ""), navigation.detail == nil,
               let meeting = store.visibleMeetings.first(where: { $0.title == (LibraryLaunchContext.argument("-ZirmetoScreenshot") == "export" ? "Budget review" : "Client call, Rossi & Partners") }) {
                store.selectedKey = meeting.libraryKey
                navigation.open(meeting,frozen:true)
                if LibraryLaunchContext.argument("-ZirmetoScreenshot") == "export" {
                    Task { @MainActor in
                        try? await Task.sleep(for:.milliseconds(300)); exporter.show(meeting)
                    }
                }
            }
            #endif
        }
        .onOpenURL { LegacyOpening.openDocument($0) }
        .overlay {
            let activeSidebarDropWidth: CGFloat? = {
                if showsFirstRun { return nil }
                if isFloatingSidebarVisible { return floatingSidebarExtentWidth(for: floatingOverlayWidth) }
                if columnVisibility == .detailOnly { return nil }
                return sidebarWidth
            }()
            LibraryWindowDropDestination(
                state: $dropState,
                sidebarDropWidth: activeSidebarDropWidth,
                showsVisualStates: !navigation.loading,
                onDropFiles: { LegacyOpening.openDocuments($0) }
            )
            .accessibilityHidden(true)
        }
        .preferredColorScheme(LibraryLaunchContext.screenshotDark ? .dark : (store.context.screenshot ? .light : nil))
    }
    @ViewBuilder private var trashFailure: some View {
        if let meeting = trash.failure, (navigation.detail?.meeting.libraryKey ?? store.selectedKey) == meeting.libraryKey {
            HStack(spacing:12) {
                Text(UXText.text(trash.unsupported ? "meeting.trashUnsupported" : "meeting.trashFailed"))
                Spacer()
                if trash.unsupported {
                    Button(UXText.text("meeting.showInFiles")) { NSWorkspace.shared.activateFileViewerSelecting([meeting.folder]) }
                        .buttonStyle(PageSecondaryButtonStyle())
                } else {
                    Button(UXText.text("common.tryAgain")) { trash.move(meeting,undoManager:undoManager) }
                        .buttonStyle(PageSecondaryButtonStyle())
                        .disabled(!trash.canTrash(meeting))
                }
            }.padding(12).foregroundStyle(ZirmetoTheme.warnInk).background(ZirmetoTheme.warnTint, ignoresSafeAreaEdges: [])
                .accessibilityIdentifier("trash-failure")
        }
    }
    // Attention takes precedence while failures remain. Only reveal an imported
    // selection once its row is present in the watcher snapshot.
    private var importScrollTarget: String? {
        guard store.preferences.filter == .all else { return nil }
        if let failed = importer.transientItems.first(where: {
            if case .failed = $0.state { return true }; return false
        }) { return "import-" + failed.id }
        if let key = store.importedSelection, store.selectedKey == key,
           store.visibleMeetings.contains(where: { $0.libraryKey == key }) { return key }
        return nil
    }
    private var split: some View {
        NavigationSplitView(columnVisibility: Binding(
            get: { columnVisibility },
            set: { value, transaction in
                guard dockedToggles.acceptsNativeVisibility(value != .detailOnly) else { return }
                $columnVisibility.transaction(transaction).wrappedValue = value
            }
        )) {
            sidebarColumn(isFloating: false)
                .zirmetoSidebarBackground()
                .accessibilityHidden(isNarrowWindow || columnVisibility == .detailOnly)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { sidebarWidth = $0 }
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named("library-split")).maxX } action: { maxX in
                    if maxX <= 1 {
                        handOverLegacyToolbarIfNeeded()
                    }
                }
                .onAppear {
                    modernSidebarMounted = true
                }
                .onDisappear {
                    if columnVisibility == .detailOnly {
                        modernSidebarMounted = false
                    }
                    if sidebarWidth <= 1 {
                        handOverLegacyToolbarIfNeeded()
                    }
                }
                .modifier(ModernSidebarToggleSuppressionModifier())
                .toolbar {
                    sidebarToolbar
                }
                .frame(minWidth: 390, idealWidth: 390, maxWidth: 420)
                .navigationSplitViewColumnWidth(min: 390, ideal: 390, max: 420)
        } detail: {
            let detailNoticeBackground = (navigation.savedDetail != nil || recordingSelected)
                ? ZirmetoTheme.meetingPageBackground
                : ZirmetoTheme.paneGround
            let showsDetailDropOverlay = !isSidebarVisible && dropState != .idle
            ZStack {
                VStack(spacing: 0) {
                    detailColumn
                        .safeAreaInset(edge: .top, spacing: 0) {
                            VStack(alignment: .leading, spacing: 0) {
                                if !recordingSelected && navigation.savedDetail?.meeting.state.transcript != .running {
                                    ParakeetRecommendationView(afterFirst: true, horizontalPadding: 44, background: detailNoticeBackground)
                                }
                                ParakeetDefaultNotice(horizontalPadding: 44, background: detailNoticeBackground)
                            }
                        }
                #if DEBUG
                if RecordingFinalizationFixture.shared.waiting {
                    HStack {
                        Spacer()
                        Button("Finish fixture recording") { RecordingFinalizationFixture.shared.release() }
                            .accessibilityIdentifier("recording-fixture-finish")
                    }
                    .padding(8)
                }
                #endif
            }
                .opacity(showsDetailDropOverlay && dropState.dimsListContent ? 0.30 : 1.0)
                if showsDetailDropOverlay {
                    LibraryDropListOverlay(state: dropState, inset: 8)
                }
            }
            .accessibilityHidden(isFloatingSidebarVisible)
            .frame(minWidth: 520)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { detailWidth in
                if detailWidth >= toolbarWidth - 1 {
                    handOverLegacyToolbarIfNeeded()
                }
            }
            .toolbar {
                detailToolbar
            }
        }
        .modifier(ModernSidebarToggleSuppressionModifier())
        .coordinateSpace(name: "library-split")
        .modifier(ConditionalNativeSidebarSearch(
            enabled: Self.usesNativeSidebarSearch,
            query: $search.query,
            isPresented: $sidebarSearchPresented,
            prompt: UXText.text("search.field.placeholder")
        ))
    }

    private func handleSidebarSearchFocusRequest() {
        var presentation = LibrarySidebarSearchPresentation(
            floatingSidebarOpen: floatingSidebarOpen,
            userHidSidebar: userHidSidebar,
            showsSplitSidebar: columnVisibility != .detailOnly,
            sidebarSearchPresented: sidebarSearchPresented
        )
        let target = presentation.requestFocus(isNarrowWindow: isNarrowWindow)
        if presentation.floatingSidebarOpen != floatingSidebarOpen {
            setFloatingSidebarOpen(presentation.floatingSidebarOpen)
        }
        userHidSidebar = presentation.userHidSidebar
        if presentation.showsSplitSidebar && !isNarrowWindow {
            setDockedSidebarVisibility(.all, animate: true)
        }
        sidebarSearchPresented = presentation.sidebarSearchPresented
        if target == .nativeSearchField {
            DispatchQueue.main.async {
                SidebarSearchFocus.focusLibrarySearchField()
            }
        }
    }

    private func handOverLegacyToolbarIfNeeded() {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) { return }
        #endif
        if columnVisibility == .detailOnly && toolbarInSidebar {
            toolbarInSidebar = false
        }
    }

    private func handleWindowWidthChange(_ width: CGFloat, animate: Bool) {
        let wasNarrow = toolbarWidth < Self.narrowSidebarThreshold
        toolbarWidth = width
        let nowNarrow = width < Self.narrowSidebarThreshold
        if wasNarrow != nowNarrow { dockedToggles.cancel() }
        if nowNarrow {
            if columnVisibility != .detailOnly {
                autoCollapsedSidebar = true
                setDockedSidebarVisibility(.detailOnly, animate: animate)
            } else {
                handOverLegacyToolbarIfNeeded()
            }
        } else if wasNarrow {
            if floatingSidebarOpen || floatingSidebarMounted {
                floatingSidebarCloseToken &+= 1
                floatingSidebarOpen = false
                floatingSidebarVisualVisible = false
                floatingSidebarMounted = false
                #if DEBUG
                transitionProbe?.floatingAnimating = false
                #endif
                userHidSidebar = false
                autoCollapsedSidebar = false
                setDockedSidebarVisibility(.all, animate: animate)
            } else if !userHidSidebar && autoCollapsedSidebar {
                autoCollapsedSidebar = false
                setDockedSidebarVisibility(.all, animate: animate)
            }
        }
        LibrarySidebarState.shared.isVisible = isSidebarVisible
    }

    private func setDockedSidebarVisibility(_ visibility: NavigationSplitViewVisibility, animate: Bool,
                                             toggle: DockedSidebarToggles.Transition? = nil) {
        if toggle == nil { dockedToggles.cancel() }
        #if DEBUG
        let animToken: Int
        if transitionProbe != nil {
            dockedSidebarAnimToken &+= 1
            animToken = dockedSidebarAnimToken
        } else {
            animToken = 0
        }
        #endif
        if visibility == .detailOnly {
            if animate {
                collapsedWithoutAnimation = false
                #if DEBUG
                transitionProbe?.dockedAnimating = true
                #endif
                if let window = windowRef.window {
                    MeetingTitlebarOverlayController.controller(for: window).noteTransition()
                }
                withAnimation(Self.sidebarSlideAnimation, completionCriteria: .removed) {
                    columnVisibility = .detailOnly
                } completion: {
                    handOverLegacyToolbarIfNeeded()
                    #if DEBUG
                    if dockedSidebarAnimToken == animToken {
                        transitionProbe?.dockedAnimating = false
                    }
                    #endif
                    finishDockedToggle(toggle, source: .swiftUI)
                }
            } else {
                collapsedWithoutAnimation = true
                #if DEBUG
                transitionProbe?.dockedAnimating = false
                #endif
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    columnVisibility = .detailOnly
                    handOverLegacyToolbarIfNeeded()
                }
            }
        } else {
            let needsPlainReveal: Bool = {
                #if compiler(>=6.2)
                if #available(macOS 26.0, *) {
                    return collapsedWithoutAnimation
                }
                #endif
                return false
            }()
            collapsedWithoutAnimation = false
            if animate && !needsPlainReveal {
                toolbarInSidebar = true
                #if DEBUG
                transitionProbe?.dockedAnimating = true
                #endif
                if let window = windowRef.window {
                    MeetingTitlebarOverlayController.controller(for: window).noteTransition()
                }
                withAnimation(Self.sidebarSlideAnimation, completionCriteria: .removed) {
                    columnVisibility = visibility
                } completion: {
                    #if DEBUG
                    if dockedSidebarAnimToken == animToken {
                        transitionProbe?.dockedAnimating = false
                    }
                    #endif
                    finishDockedToggle(toggle, source: .swiftUI)
                }
            } else {
                toolbarInSidebar = true
                #if DEBUG
                transitionProbe?.dockedAnimating = false
                #endif
                if needsPlainReveal {
                    // On macOS 26+, SwiftUI's `withAnimation` after an unanimated collapse
                    // leaves the sidebar wrapper at width 0 (`x = -390`). Yield past the
                    // current resize layout cycle and reveal cleanly without `withAnimation`.
                    Task { @MainActor in
                        await Task.yield()
                        guard !isNarrowWindow else { return }
                        if let toggle, dockedToggles.current != toggle { return }
                        columnVisibility = visibility
                        finishDockedToggle(toggle, source: .swiftUI)
                    }
                } else {
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        columnVisibility = visibility
                    }
                }
            }
        }
    }

    private func syncTitlebarOverlayNow() {
        if let window = windowRef.window {
            updateTitlebarOverlay(in: window, state: titlebarOverlayState)
        }
    }

    private func setFloatingSidebarOpen(_ open: Bool) {
        floatingSidebarCloseToken &+= 1
        let token = floatingSidebarCloseToken
        if open {
            guard isNarrowWindow else { return }
            floatingSidebarOpen = true
            #if DEBUG
            transitionProbe?.floatingAnimating = true
            #endif
            if !floatingSidebarMounted {
                floatingSidebarVisualVisible = false
                floatingSidebarMounted = true
                syncTitlebarOverlayNow()
            } else {
                syncTitlebarOverlayNow()
            }
            Task { @MainActor in
                await Task.yield()
                guard floatingSidebarCloseToken == token, floatingSidebarOpen else { return }
                #if DEBUG
                if let transitionProbe {
                    withAnimation(Self.sidebarSlideAnimation) {
                        floatingSidebarVisualVisible = true
                    } completion: {
                        if floatingSidebarCloseToken == token {
                            transitionProbe.floatingAnimating = false
                        }
                    }
                } else {
                    withAnimation(Self.sidebarSlideAnimation) {
                        floatingSidebarVisualVisible = true
                    }
                }
                #else
                withAnimation(Self.sidebarSlideAnimation) {
                    floatingSidebarVisualVisible = true
                }
                #endif
            }
        } else {
            floatingSidebarOpen = false
            guard floatingSidebarMounted else {
                #if DEBUG
                transitionProbe?.floatingAnimating = false
                #endif
                syncTitlebarOverlayNow()
                return
            }
            #if DEBUG
            transitionProbe?.floatingAnimating = true
            #endif
            syncTitlebarOverlayNow()
            Task { @MainActor in
                await Task.yield()
                guard floatingSidebarCloseToken == token, !floatingSidebarOpen, floatingSidebarMounted else { return }
                let wasVisible = floatingSidebarVisualVisible
                if wasVisible {
                    withAnimation(Self.sidebarSlideAnimation) {
                        floatingSidebarVisualVisible = false
                    }
                    try? await Task.sleep(for: .milliseconds(500))
                    guard floatingSidebarCloseToken == token, !floatingSidebarOpen else { return }
                }
                floatingSidebarMounted = false
                #if DEBUG
                transitionProbe?.floatingAnimating = false
                #endif
            }
        }
    }

    private func toggleSidebar() {
        guard !showsFirstRun else { return }
        if let window = windowRef.window {
            MeetingTitlebarOverlayController.controller(for: window).noteTransition()
        }
        if isNarrowWindow {
            setFloatingSidebarOpen(!floatingSidebarOpen)
        } else if let toggle = dockedToggles.toggle(isVisible: columnVisibility != .detailOnly) {
            runDockedToggle(toggle)
        }
    }

    private func runDockedToggle(_ toggle: DockedSidebarToggles.Transition) {
        setDockedSidebarVisibility(toggle.show ? .all : .detailOnly, animate: true, toggle: toggle)
        guard let window = windowRef.window else {
            finishDockedToggle(toggle, source: .splitView)
            return
        }
        MeetingTitlebarOverlayController.controller(for: window).whenSidebarSettled(show: toggle.show) {
            finishDockedToggle(toggle, source: .splitView)
        }
    }

    private func finishDockedToggle(_ toggle: DockedSidebarToggles.Transition?,
                                    source: DockedSidebarToggles.Completion) {
        guard let toggle, !isNarrowWindow,
              let next = dockedToggles.finished(toggle, source: source) else { return }
        runDockedToggle(next)
    }

    private func floatingSidebarExtentWidth(for panelWidth: CGFloat) -> CGFloat {
        if Self.isMacOS26Only {
            let inset = Self.macOS26FloatingCardInset
            return inset + max(260, panelWidth - inset)
        }
        return panelWidth
    }

    @ViewBuilder
    private var floatingSidebarPanel: some View {
        let overlayWidth = floatingOverlayWidth
        if Self.isMacOS26Only {
            let inset = Self.macOS26FloatingCardInset
            let cornerRadius = Self.macOS26FloatingCardCornerRadius
            floatingSidebarPanelBody(
                width: max(260, overlayWidth - inset),
                topContentPadding: max(0, Self.standardTitlebarHeight - inset),
                cornerRadius: cornerRadius,
                usesCardShadow: true
            )
            .padding(EdgeInsets(top: inset, leading: inset, bottom: inset, trailing: 0))
        } else {
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                floatingSidebarPanelBody(
                    width: overlayWidth,
                    topContentPadding: Self.standardTitlebarHeight,
                    cornerRadius: 0,
                    usesCardShadow: false
                )
            } else {
                legacyFloatingSidebarPanel(width: overlayWidth)
            }
            #else
            legacyFloatingSidebarPanel(width: overlayWidth)
            #endif
        }
    }

    private func legacyFloatingSidebarPanel(width: CGFloat) -> some View {
        LegacyFloatingSidebarPanelView(
            width: width,
            topContentPadding: Self.standardTitlebarHeight,
            isPresented: floatingSidebarVisualVisible,
            isInteractive: floatingSidebarOpen,
            fadeDuration: Self.sidebarFadeDuration,
            onVisualVisibilityCommit: { visible in
                if let window = windowRef.window {
                    MeetingTitlebarOverlayController.controller(for: window)
                        .setFloatingPanelVisualVisible(visible)
                }
            }
        ) {
            sidebarColumn(isFloating: true)
                .onExitCommand {
                    setFloatingSidebarOpen(false)
                }
        }
        .frame(width: width + 36, alignment: .leading)
        .frame(maxHeight: .infinity)
    }

    private func floatingSidebarPanelBody(
        width: CGFloat,
        topContentPadding: CGFloat,
        cornerRadius: CGFloat,
        usesCardShadow: Bool
    ) -> some View {
        VStack(spacing: 0) {
            sidebarColumn(isFloating: true)
                .padding(.top, topContentPadding)
        }
        .frame(width: width)
        .frame(maxHeight: .infinity)
        .opacity(floatingSidebarVisualVisible ? 1 : 0)
        .animation(Self.sidebarSlideAnimation, value: floatingSidebarVisualVisible)
        .modifier(FloatingSidebarGlassModifier(
            cornerRadius: cornerRadius,
            isPresented: floatingSidebarVisualVisible,
            fadeDuration: Self.sidebarFadeDuration,
            onVisualVisibilityCommit: { visible in
                if let window = windowRef.window {
                    MeetingTitlebarOverlayController.controller(for: window)
                        .setFloatingPanelVisualVisible(visible)
                }
            }
        ))
        .background(alignment: .trailing) {
            Group {
                if usesCardShadow {
                    FloatingSidebarCardShadow(cornerRadius: cornerRadius)
                } else {
                    FloatingSidebarRightShadow()
                }
            }
            .opacity(floatingSidebarVisualVisible ? 1 : 0)
            .animation(Self.sidebarSlideAnimation, value: floatingSidebarVisualVisible)
        }
        .onExitCommand {
            setFloatingSidebarOpen(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(floatingSidebarOpen ? "floating-sidebar" : "")
    }

    private var showsLiveToolbarPill: Bool {
        RecordingOverview.active || RecordingOverview.saving
            || store.meetings.contains(where: { $0.state.lifecycle == .recording })
    }

    private var standardToolbarPillHeight: CGFloat { 28 }

    /// On macOS 15, SwiftUI's NSToolbarItemViewer copies a direct child Button's
    /// accessibilityIdentifier onto both the viewer and inner NSButton (2 hittable matches).
    /// Wrapping in HStack(spacing: 0) on macOS 15 avoids the duplicate AX node while keeping
    /// pure standalone ToolbarItem Buttons on macOS 26+.
    @ViewBuilder
    private func toolbarButtonContainer<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        if #available(macOS 26.0, *) {
            content()
        } else {
            HStack(spacing: 0) {
                content()
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("")
        }
    }

    #if compiler(>=6.2)
    @available(macOS 26.0, *)
    private var sidebarToggleToolbarButton: some View {
        Button {
            toggleSidebar()
        } label: {
            Image(systemName: "sidebar.left")
                .imageScale(.large)
        }
        .buttonStyle(ToolbarGlassCircleButtonStyle(
            showsGlassCircle: showsToolbarGlassCircles,
            fadeAnimation: toolbarGlassCircleFadeAnimation
        ))
        .help("\(sidebarToggleLabel) (⌃⌘S)")
        .accessibilityLabel(sidebarToggleLabel)
        .accessibilityIdentifier("toolbar-sidebar-toggle")
    }
    #endif

    @ViewBuilder
    private var sidebarImportButton: some View {
        let enabled = !LibraryMoveCoordinator.shared.busy && LibraryLocationModel.shared.available
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            Button {
                LegacyOpening.chooseDocuments()
            } label: {
                ImportTrayIcon(size: 21, strokeWidth: 1.4)
            }
            .buttonStyle(ToolbarGlassCircleButtonStyle(
                showsGlassCircle: showsToolbarGlassCircles,
                fadeAnimation: toolbarGlassCircleFadeAnimation
            ))
            .disabled(!enabled)
            .help(UXText.text("import.action"))
            .accessibilityLabel(UXText.text("import.action"))
            .accessibilityIdentifier("toolbar-import")
        } else {
            toolbarButtonContainer {
                Button {
                    LegacyOpening.chooseDocuments()
                } label: {
                    ImportTrayIcon(size: 15, strokeWidth: 1.8)
                        .opacity(legacyToolbarInactiveOpacity)
                }
                .disabled(!enabled)
                .help(UXText.text("import.action"))
                .accessibilityLabel(UXText.text("import.action"))
                .accessibilityIdentifier("toolbar-import")
            }
        }
        #else
        toolbarButtonContainer {
            Button {
                LegacyOpening.chooseDocuments()
            } label: {
                ImportTrayIcon(size: 15, strokeWidth: 1.8)
                    .opacity(legacyToolbarInactiveOpacity)
            }
            .disabled(!enabled)
            .help(UXText.text("import.action"))
            .accessibilityLabel(UXText.text("import.action"))
            .accessibilityIdentifier("toolbar-import")
        }
        #endif
    }

    @ViewBuilder
    private var sidebarRecordToolbarButton: some View {
        let enabled = RecordingOverview.canStart
        let title = UXText.text("common.record")
        let action = {
            sessionPlayback.stop()
            RecordCoordinator.shared.request(parent: store.context.root)
        }

        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            Button(action: action) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(.foreground)
                        .frame(width: 7, height: 7)
                    Text(title)
                        .fontWeight(.semibold)
                }
            }
            .buttonStyle(ToolbarRecordGlassPillButtonStyle())
            .disabled(!enabled)
            .help(title)
            .accessibilityLabel(title)
            .accessibilityIdentifier("toolbar-record")
        } else {
            legacyMacRecordToolbarButton(enabled: enabled, title: title, action: action)
        }
        #else
        legacyMacRecordToolbarButton(enabled: enabled, title: title, action: action)
        #endif
    }

    private func legacyMacRecordToolbarButton(enabled: Bool, title: String, action: @escaping () -> Void) -> some View {
        toolbarButtonContainer {
            Button(action: action) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(.foreground)
                        .frame(width: 7, height: 7)
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                }
                .foregroundStyle(enabled ? ZirmetoTheme.onRecord : ZirmetoTheme.ink3)
            }
            .buttonStyle(LegacyRecordPillButtonStyle(height: standardToolbarPillHeight))
            .opacity(legacyToolbarInactiveOpacity)
            .disabled(!enabled)
            .help(title)
            .accessibilityLabel(title)
            .accessibilityIdentifier("toolbar-record")
        }
    }

    private var legacyCombinedToolbarGroup: some View {
        HStack(spacing: 4) {
            sidebarImportButton
            HStack(spacing: 0) {
                if showsLiveToolbarPill {
                    liveRecordingToolbarControl(height: standardToolbarPillHeight)
                } else {
                    sidebarRecordToolbarButton
                }
            }
            .background(alignment: .trailing) {
                ToolbarOverlayEdgeAnchor(role: .leadingEnd, window: windowRef.window)
                    .frame(width: 1, height: 1)
            }
        }
        .padding(.trailing, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("")
    }

    #if compiler(>=6.2)
    @available(macOS 26.0, *)
    private var modernTrailingToolbarControl: some View {
        HStack(spacing: 0) {
            if showsLiveToolbarPill {
                liveRecordingToolbarControl(height: standardToolbarPillHeight)
            } else {
                sidebarRecordToolbarButton
            }
        }
        .background(alignment: .trailing) {
            ToolbarOverlayEdgeAnchor(role: .leadingEnd, window: windowRef.window)
                .frame(width: 1, height: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("")
    }

    // Keep all three controls in one HStack(spacing: 8) matching ToolbarSpacer(.fixed)'s 8 pt
    // item gap (6-7 pt visually between glass rims) so closed circles never touch on macOS 27.2+.
    @available(macOS 26.0, *)
    private var modernLeadingToolbarGroup: some View {
        HStack(spacing: 8) {
            sidebarToggleToolbarButton
            sidebarImportButton
            modernTrailingToolbarControl
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("")
    }
    #endif

    /// Option E (Alex, 3–5 Dec; D-1199 items 15–16, 20–22, Item 21; D115 §1):
    /// On macOS 15, keep the system sidebar button and place Import + Record/live pill right after it.
    /// On macOS 26+, hide the system sidebar toggle and keep Sidebar toggle (36 pt, native icon,
    /// Mail-style glass circle only when closed), Import (36 pt, glass circle only when closed),
    /// and Record (28 pt pill) / live pill (28 pt tall) in that order next to the window buttons.
    @ToolbarContentBuilder
    private var sidebarToolbar: some ToolbarContent {
        if showsToolbarInSidebar {
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                ToolbarItem(placement: .primaryAction) {
                    modernLeadingToolbarGroup
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarSpacer(.flexible, placement: .primaryAction)
            } else {
                ToolbarItem(placement: .primaryAction) {
                    legacyCombinedToolbarGroup
                }
                ToolbarItem(placement: .primaryAction) {
                    Spacer()
                }
            }
            #else
            ToolbarItem(placement: .primaryAction) {
                legacyCombinedToolbarGroup
            }
            ToolbarItem(placement: .primaryAction) {
                Spacer()
            }
            #endif
        }
    }

    /// While the sidebar is closed or floating (`columnVisibility == .detailOnly`) after any close
    /// slide completes, Sidebar toggle (on macOS 26+), Import, and Record/live pill stay leading
    /// right next to the window buttons.
    @ToolbarContentBuilder
    private var leadingLibraryToolbar: some ToolbarContent {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            ToolbarItem(placement: .navigation) {
                modernLeadingToolbarGroup
            }
            .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .navigation) {
                legacyCombinedToolbarGroup
            }
        }
        #else
        ToolbarItem(placement: .navigation) {
            legacyCombinedToolbarGroup
        }
        #endif
    }

    private func liveRecordingToolbarControl(height: CGFloat) -> some View {
        let compact = height <= 24
        let innerHeight = max(18, height - 6)
        return Group {
            if RecordingOverview.active {
                LiveRecordingPill(
                    started: RecordingOverview.startedAt ?? Date(),
                    microphone: RecordingOverview.levels["microphone", default: 0],
                    output: RecordingOverview.levels["output", default: 0],
                    height: height
                )
            } else if RecordingOverview.saving {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(UXText.text("states.badge.saving"))
                        .font(.system(size: compact ? 12 : 13, weight: .semibold))
                        .foregroundStyle(ZirmetoTheme.ink2)
                }
                .padding(.horizontal, compact ? 10 : 14)
                .frame(height: height)
                .background(ZirmetoTheme.neutralPillFill, in: Capsule())
                .compositingGroup()
                .opacity(appearsActive ? 1.0 : 0.45)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("toolbar-saving")
            } else if let live = store.meetings.first(where: { $0.state.lifecycle == .recording }) {
                HStack(spacing: 6) {
                    Circle().fill(ZirmetoTheme.recordInk).frame(width: compact ? 7 : 8, height: compact ? 7 : 8)
                    Text(LibraryFormat.liveBadge(live.state.liveMs ?? 0))
                        .font(.system(size: compact ? 12 : 13, weight: .semibold))
                        .monospacedDigit().foregroundStyle(ZirmetoTheme.recordInk)
                    Text(UXText.text("common.stop"))
                        .font(.system(size: compact ? 11 : 12, weight: .semibold))
                        .foregroundStyle(ZirmetoTheme.onRecord)
                        .padding(.horizontal, compact ? 8 : 12)
                        .frame(height: innerHeight)
                        .background(ZirmetoTheme.record, in: Capsule())
                }
                .fixedSize()
                .padding(.leading, compact ? 8 : 12)
                .padding(.trailing, 3)
                .frame(height: height)
                .background(ZirmetoTheme.recordTint, in: Capsule())
                .compositingGroup()
                .opacity(appearsActive ? 1.0 : 0.45)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("toolbar-live-pill")
            }
        }
        .transaction { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
    }

    private var displayedSearchPreviewMeeting: LibraryMeeting? {
        guard search.visible, let hit = search.selected else { return nil }
        return search.meeting(hit)
    }

    private var detailToolbarTarget: LibraryDetailToolbarTarget {
        LibraryDetailToolbarTarget.resolve(
            searchVisible: search.visible,
            searchPreviewMeeting: displayedSearchPreviewMeeting,
            savedDetailMeeting: navigation.savedDetail?.meeting,
            recordingSelected: recordingSelected,
            selectedMeeting: store.selected
        )
    }

    @ViewBuilder
    private func detailMeetingActionButtons(for meeting: LibraryMeeting, allowTrash: Bool, exportDisabled: Bool) -> some View {
        let starred = store.isStarred(meeting)
        let starBtn = Button {
            store.toggleStar(meeting)
        } label: {
            Image(systemName: starred ? "star.fill" : "star")
                .opacity(legacyToolbarInactiveOpacity)
                .background(alignment: .leading) {
                    ToolbarOverlayEdgeAnchor(role: .trailingStart, window: windowRef.window)
                        .frame(width: 1, height: 1)
                }
        }
        .help(UXText.text(starred ? "meeting.unstar" : "meeting.star"))
        .accessibilityLabel(UXText.text(starred ? "meeting.unstar" : "meeting.star"))
        .accessibilityIdentifier("meeting-star")

        let exportBtn = Button {
            exporter.show(meeting)
        } label: {
            Image(systemName: "square.and.arrow.up")
                .opacity(legacyToolbarInactiveOpacity)
        }
        .disabled(exportDisabled || !MeetingExportCoordinator.canExport(meeting))
        .help(UXText.text("common.exportEllipsis"))
        .accessibilityLabel(UXText.text("common.exportEllipsis"))
        .accessibilityIdentifier("meeting-export")

        let trashBtn = Button {
            store.selectedKey = meeting.libraryKey
            trash.move(meeting, undoManager: undoManager ?? NSApp.keyWindow?.undoManager)
        } label: {
            Image(systemName: "trash")
                .opacity(legacyToolbarInactiveOpacity)
        }
        .disabled(!trash.canTrash(meeting))
        .help(UXText.text("common.moveToTrash"))
        .accessibilityLabel(UXText.text("common.moveToTrash"))
        .accessibilityIdentifier("meeting-trash")

        starBtn
        exportBtn
        if allowTrash { trashBtn }
    }

    private func updateTitlebarOverlay(in window: NSWindow, state: MeetingTitlebarOverlayState) {
        let controller = MeetingTitlebarOverlayController.controller(for: window)
        #if DEBUG
        if let transitionProbe {
            controller.onTitleMaskStateChange = { next in
                Task { @MainActor in
                    if transitionProbe.titleMask != next {
                        transitionProbe.titleMask = next
                    }
                }
            }
        }
        #endif
        controller.update(
            state: state,
            onCommit: { newTitle in
                if let meeting = navigation.detail?.meeting {
                    if meeting.state.lifecycle != .saved {
                        let editor = RecordingPageModel.editor(for: meeting)
                        guard newTitle != editor.displayTitle else { return }
                        editor.title = newTitle
                        editor.changeTitle()
                        editor.flush()
                    } else {
                        rename.renameInline(meeting, to: newTitle)
                    }
                }
            },
            onDismissFloatingSidebar: {
                setFloatingSidebarOpen(false)
            }
        )
    }

    private var titlebarOverlayState: MeetingTitlebarOverlayState {
        let colorScheme: ColorScheme? = LibraryLaunchContext.screenshotDark
            ? .dark
            : (store.context.screenshot ? .light : nil)
        let target = detailToolbarTarget
        guard target.showsCompactHeader,
              let detail = navigation.detail,
              detail.compactHeaderProgress > 0.001 else {
            return MeetingTitlebarOverlayState(
                mounted: false,
                splitActive: showsSplit,
                colorScheme: colorScheme
            )
        }
        let isLive = detail.meeting.state.lifecycle != .saved
        let title = isLive
            ? RecordingPageModel.editor(for: detail.meeting).displayTitle
            : (detail.meeting.title ?? UXText.text("library.untitled"))
        let subtitle = store.format.previewSubtitle(
            detail.meeting.meetingTime,
            durationMs: isLive ? nil : detail.meeting.durationMs,
            received: detail.meeting.state.origin == .received,
            transcribedOnAnotherDevice: detail.meeting.transcribedOnAnotherDevice
        )
        let canRename = isLive
            ? (!detail.meeting.metadataReadOnly && !RecordingPageModel.editor(for: detail.meeting).frozen)
            : rename.canRename(detail.meeting)
        let isFloatingMounted = isNarrowWindow && floatingSidebarMounted
        let isMacOS26Card = Self.isMacOS26Only
        return MeetingTitlebarOverlayState(
            mounted: true,
            splitActive: showsSplit,
            meetingKey: detail.meeting.libraryKey,
            title: title,
            subtitle: subtitle,
            canRename: canRename,
            progress: detail.compactHeaderProgress,
            modalOpen: rename.presentation == .speakers,
            colorScheme: colorScheme,
            floatingPanelOpen: isFloatingSidebarVisible,
            floatingPanelMounted: isFloatingMounted,
            floatingPanelWidth: isFloatingMounted ? floatingOverlayWidth : 0,
            floatingCardInset: isMacOS26Card ? Self.macOS26FloatingCardInset : 0,
            floatingCardCornerRadius: isMacOS26Card ? Self.macOS26FloatingCardCornerRadius : 0,
            usesMacOS26UnderGlassStyle: isMacOS26Card
        )
    }

    @ToolbarContentBuilder
    private var detailToolbar: some ToolbarContent {
        let target = detailToolbarTarget
        if !showsToolbarInSidebar {
            leadingLibraryToolbar
        }
        detailToolbarSpacer
        detailFindToolbarItem(for: target)
        detailActionToolbarItem(for: target)
    }

    @ToolbarContentBuilder
    private var detailToolbarSpacer: some ToolbarContent {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            ToolbarSpacer(.flexible, placement: .primaryAction)
        } else {
            ToolbarItem(placement: .automatic) { Spacer() }
        }
        #else
        ToolbarItem(placement: .automatic) { Spacer() }
        #endif
    }

    private func detailFindButton(for detail: MeetingDetailModel) -> some View {
        Button {
            if detail.find.visible { detail.find.close() }
            else { detail.focusFind() }
        } label: {
            Image(systemName: "magnifyingglass")
                .opacity(legacyToolbarInactiveOpacity)
                .background(alignment: .leading) {
                    ToolbarOverlayEdgeAnchor(role: .trailingStart, window: windowRef.window)
                        .frame(width: 1, height: 1)
                }
        }
        .help("\(UXText.text("meeting.find.placeholder")) (⌘F)")
        .accessibilityLabel(UXText.text("meeting.find.placeholder"))
        .accessibilityIdentifier("meeting-find-button")
    }

    @ToolbarContentBuilder
    private func detailFindToolbarItem(for target: LibraryDetailToolbarTarget) -> some ToolbarContent {
        if target.showsFindAction, let detail = navigation.detail {
            ToolbarItem(placement: .primaryAction) {
                detailFindButton(for: detail)
            }
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                ToolbarSpacer(.fixed, placement: .primaryAction)
            }
            #endif
        }
    }

    private func recordingMoreActionsButton(for meeting: LibraryMeeting, height: CGFloat = 34, active: Bool = true) -> some View {
        let starTitle = UXText.text(store.isStarred(meeting) ? "meeting.unstar" : "meeting.star")
        let detailsTitle = UXText.text("details.menu")
        return LibraryToolbarAction(
            title: "",
            label: UXText.text("meeting.moreActions"),
            identifier: "recording-more-actions",
            style: .more,
            height: height,
            active: active,
            menu: {
                let entries: [LibraryToolbarAction.MenuEntry] = [
                    LibraryToolbarAction.MenuEntry(title: starTitle, identifier: "recording-star") {
                        store.toggleStar(meeting)
                    },
                    LibraryToolbarAction.MenuEntry(title: detailsTitle, identifier: "recording-details") {
                        recordingDetails.show(meeting)
                    }
                ]
                return LibraryToolbarAction.menu(entries)
            }
        ) {}
    }

    private func detailMeetingActionConfig(for target: LibraryDetailToolbarTarget) -> (meeting: LibraryMeeting, allowTrash: Bool, exportDisabled: Bool)? {
        switch target {
        case .savedDetail(let meeting):
            return (meeting, true, false)
        case .searchPreview(let meeting):
            return (meeting, false, search.searching)
        case .recording, .none:
            return nil
        }
    }

    private func recordingActionMeeting(for target: LibraryDetailToolbarTarget) -> LibraryMeeting? {
        if case .recording(let meeting) = target { return meeting }
        return nil
    }

    @ToolbarContentBuilder
    private func detailActionToolbarItem(for target: LibraryDetailToolbarTarget) -> some ToolbarContent {
        if let config = detailMeetingActionConfig(for: target) {
            ToolbarItemGroup(placement: .primaryAction) {
                detailMeetingActionButtons(
                    for: config.meeting,
                    allowTrash: config.allowTrash,
                    exportDisabled: config.exportDisabled
                )
            }
        }
        if let meeting = recordingActionMeeting(for: target) {
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                ToolbarItem(placement: .primaryAction) {
                    recordingMoreActionsButton(for: meeting, height: 28, active: appearsActive)
                        .frame(width: 28, height: 28)
                        .contentShape(Circle())
                        .glassEffect(appearsActive ? .regular.interactive() : .regular, in: Circle())
                }
                .sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .primaryAction) {
                    recordingMoreActionsButton(for: meeting)
                }
            }
            #else
            ToolbarItem(placement: .primaryAction) {
                recordingMoreActionsButton(for: meeting)
            }
            #endif
        }
    }

    @ViewBuilder
    private func sidebarTopHeader(isFloating: Bool) -> some View {
        let activeFloating = isNarrowWindow && floatingSidebarOpen
        VStack(spacing: 0) {
            if showsEmbeddedSidebarSearch {
                LibrarySearchField(
                    text: $search.query,
                    large: false,
                    focusRequest: isFloating == activeFloating ? search.focusRequest : 0,
                    onChange: {
                        if !search.query.isEmpty {
                            if !search.visible { search.open() }
                            else { search.refresh() }
                        } else if search.visible && !search.hasActiveFilters && !search.openedWithEmptyQuery {
                            search.close()
                        } else if search.visible {
                            search.refresh()
                        }
                    },
                    onCancel: {
                        let hadQueryOrSearch = !search.query.isEmpty || search.visible
                        search.close()
                        if isFloating && !hadQueryOrSearch {
                            setFloatingSidebarOpen(false)
                        }
                    }
                )
                .frame(height: 28)
                .padding(.horizontal, 10)
                .padding(.top, 6)
                .padding(.bottom, 6)
            }
            if !search.visible {
                HStack {
                    LibraryFilterSegmentedControl(selection: $store.preferences.filter)
                        .fixedSize()
                        .onChange(of: store.preferences.filter) { _, _ in
                            store.selectedKeys.formIntersection(Set(store.visibleMeetings.map(\.libraryKey)))
                        }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.top, 2)
                .padding(.bottom, 6)
            }
        }
    }

    private func sidebarColumn(isFloating: Bool) -> some View {
        ZStack {
            Group {
                if search.visible {
                    LibrarySearchSidebarContent(
                        format: store.format,
                        showEmbeddedField: false,
                        onPickResult: {
                            var presentation = LibrarySidebarSearchPresentation(
                                floatingSidebarOpen: floatingSidebarOpen,
                                userHidSidebar: userHidSidebar,
                                showsSplitSidebar: columnVisibility != .detailOnly,
                                sidebarSearchPresented: sidebarSearchPresented
                            )
                            presentation.didPickSearchResult()
                            if presentation.floatingSidebarOpen != floatingSidebarOpen {
                                setFloatingSidebarOpen(presentation.floatingSidebarOpen)
                            }
                        }
                    )
                } else {
                    libraryListSidebarColumn()
                }
            }
            .modifier(SidebarTopControlsModifier {
                sidebarTopHeader(isFloating: isFloating)
            })
            .opacity(dropState.dimsListContent ? 0.30 : 1.0)

            LibraryDropListOverlay(state: dropState, inset: 4)
        }
    }

    private func dayHeaderRow(title: String, identifier: String, isFirst: Bool) -> some View {
        // Item 30: first date stays ~20 pt below All/Starred; subsequent dates 24 pt above, 9 pt below.
        Text(title)
            .font(.system(size: 11.5, weight: .bold))
            .foregroundStyle(ZirmetoTheme.ink2)
            .textCase(nil)
            .accessibilityIdentifier(identifier)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 10)
            .padding(.trailing, 10)
            .padding(.top, isFirst ? 10 : 18)
            .padding(.bottom, 5.5)
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4))
            .selectionDisabled(true)
    }

    private func libraryListSidebarColumn() -> some View {
        let todayTitle = UXText.text("format.today")
        let firstGroupIsToday = store.groups.first?.title == todayTitle
        let hasLeadingImportSection = store.preferences.filter == .all && !importer.transientItems.isEmpty && !firstGroupIsToday
        let showsStarredEmpty = store.preferences.filter == .starred && store.visibleMeetings.isEmpty
        return ScrollViewReader { proxy in
            ZStack {
                List(selection: Binding(get: { store.selectedKeys }, set: {
                    let changed = $0 != store.selectedKeys
                    store.selectedKeys = $0
                    if changed, let window = NSApp.keyWindow,
                       LibraryKeyboardMenu.hasListFocus(in: window) {
                        openSelection(userInitiated: true)
                    }
                })) {
                    if hasLeadingImportSection {
                        dayHeaderRow(title: todayTitle, identifier: "library-day-header-importing", isFirst: true)
                        ForEach(importer.transientItems) { item in
                            transientImportRow(item)
                        }
                    }
                    ForEach(Array(store.groups.enumerated()), id: \.element.id) { groupIndex, group in
                        dayHeaderRow(
                            title: group.title,
                            identifier: "library-day-header-" + (group.meetings.first?.libraryKey ?? "empty"),
                            isFirst: groupIndex == 0 && !hasLeadingImportSection
                        )
                        if store.preferences.filter == .all && groupIndex == 0 && firstGroupIsToday {
                            ForEach(importer.transientItems) { item in
                                transientImportRow(item)
                            }
                        }
                        ForEach(group.meetings, id: \.libraryKey) { meeting in
                            row(meeting)
                                .accessibilityIdentifier("meeting-" + meeting.libraryKey)
                                .tag(meeting.libraryKey).id(meeting.libraryKey)
                                .background {
                                    LibraryRowOpenAnchor(
                                        rowKey: meeting.libraryKey,
                                        open: {
                                            guard !LibraryMoveCoordinator.shared.busy else { return }
                                            readTranscript(meeting)
                                        },
                                        isEnabled: rename.presentation != .speakers,
                                        menuAccessibilityLabel: UXText.text("meeting.moreActions"),
                                        menuAccessibilityIdentifier: "meeting-menu-" + meeting.libraryKey,
                                        buildContextMenu: {
                                            LibraryKeyboardMenu.buildContextMenu(
                                                for: meeting,
                                                trash: trash,
                                                undo: undoManager,
                                                forKeyboard: false
                                            )
                                        },
                                        onContextMenuOpenChanged: { open in
                                            if open {
                                                contextMenuMeetingKey = meeting.libraryKey
                                            } else if contextMenuMeetingKey == meeting.libraryKey {
                                                contextMenuMeetingKey = nil
                                            }
                                        }
                                    )
                                    .accessibilityIdentifier("meeting-menu-" + meeting.libraryKey)
                                    if store.primarySelectedKey == meeting.libraryKey { LibraryMenuAnchor() }
                                }
                                .accessibilityAction(named: UXText.text("meeting.moreActions")) {
                                    LibraryRowOpenAnchor.performShowMenu(forKey: meeting.libraryKey)
                                }
                                .simultaneousGesture(TapGesture().onEnded {
                                    if NSEvent.modifierFlags.intersection([.command, .shift]).isEmpty {
                                        store.selectedKey = meeting.libraryKey
                                        openSelection(userInitiated: true)
                                        if floatingSidebarOpen {
                                            setFloatingSidebarOpen(false)
                                        }
                                        LibraryKeyboardMenu.focusList()
                                        DispatchQueue.main.async { LibraryKeyboardMenu.focusList() }
                                    }
                                })
                                .listRowSeparator(.hidden)
                                .listRowBackground(Color.clear)
                                .listRowInsets(EdgeInsets(top: 3.5, leading: 4, bottom: 3.5, trailing: 4))
                        }
                    }
                    if !store.meetings.isEmpty, store.meetings.allSatisfy({ $0.state.origin == .received }) {
                        Text(UXText.text("received.libraryHint")).font(.system(size: 11.5)).foregroundStyle(ZirmetoTheme.ink2)
                            .padding(.horizontal, 10)
                            .listRowBackground(Color.clear).listRowSeparator(.hidden)
                            .selectionDisabled(true)
                    }
                }
                .listStyle(.plain)
                .contentMargins(.horizontal, 0, for: .scrollContent)
                .scrollContentBackground(.hidden)
                .modifier(SidebarBottomScrollEdgeModifier())
                .accessibilityLabel(UXText.text("library.listPane.a11y"))
                .modifier(SidebarDropFooterModifier {
                    LibraryDropHintFooter(entered: dropState.showsWindowOutline)
                })

                // Item 29: centred Starred empty state (28 pt star outline in ink-3, 15 pt semibold text).
                if showsStarredEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "star")
                            .font(.system(size: 28, weight: .regular))
                            .foregroundStyle(ZirmetoTheme.ink3)
                            .accessibilityHidden(true)
                        Text(UXText.mac("library.starred.empty"))
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(ZirmetoTheme.ink)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("library-starred-empty")
                }
            }
            .onChange(of: importScrollTarget, initial: true) { _, target in
                if let target {
                    proxy.scrollTo(target, anchor: .center)
                    store.consumeImportedSelection(target)
                }
            }
        }
    }

    @ViewBuilder
    private var detailColumn: some View {
        if search.visible, let hit = search.selected, let meeting = search.meeting(hit) {
            LibrarySearchPreviewPane(hit: hit, meeting: meeting, format: store.format)
        } else if let detail = navigation.detail {
            // D130 (D-1694): single unified MeetingView across Recording, Saving, Transcribing, and Completed.
            MeetingView(model: detail, format: store.format).id(detail.meeting.libraryKey)
        } else if navigation.loading {
            VStack(spacing: 0) {
                if CaptureCollection.shared.hasFailure {
                    CaptureFailureBanner()
                        .padding(.horizontal, 44)
                        .padding(.top, 12)
                }
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ZirmetoTheme.paneGround)
        } else if store.selectedKeys.count > 1 {
            VStack(spacing: 0) {
                if CaptureCollection.shared.hasFailure {
                    CaptureFailureBanner()
                        .padding(.horizontal, 44)
                        .padding(.top, 12)
                }
                Spacer()
                Button(UXText.text("export.zip.selected")) { bulkExporter.exportSelected() }
                    .inkProminentButton()
                    .controlSize(.large)
                    .disabled(!bulkExporter.canExportSelected)
                    .accessibilityIdentifier("preview-export-selected-zip")
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ZirmetoTheme.paneGround)
        } else {
            LibraryEmptySelectionView(
                isSidebarVisible: isSidebarVisible,
                hasFailure: CaptureCollection.shared.hasFailure,
                animation: Self.sidebarSlideAnimation,
                onShowMeetings: { toggleSidebar() }
            )
        }
    }
    private func transientImportRow(_ item: LibraryImportCoordinator.TransientItem) -> some View {
        LibraryTransientImportRowView(
            item: item,
            format: store.format,
            isAnimatingBadges: !store.context.screenshot && scenePhase == .active,
            onDismiss: { importer.dismissTransientItem(item.id) }
        )
    }
    private var toolbarControl: some View {
        HStack(spacing: 4) {
            LibraryImportHeaderButton(
                enabled: !LibraryMoveCoordinator.shared.busy && LibraryLocationModel.shared.available
            ) {
                LegacyOpening.chooseDocuments()
            }
            if RecordingOverview.active, let started = RecordingOverview.startedAt {
                LiveRecordingPill(started: started, microphone: RecordingOverview.levels["microphone", default: 0], output: RecordingOverview.levels["output", default: 0])
            } else if RecordingOverview.saving {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(UXText.text("states.badge.saving")).fontWeight(.semibold).foregroundStyle(ZirmetoTheme.ink2)
                }
                .padding(.horizontal, 14)
                .frame(height: 34)
                .background(ZirmetoTheme.neutralPillFill, in: Capsule())
                .accessibilityElement(children:.contain)
                .accessibilityIdentifier("toolbar-saving")
            } else if let live = store.meetings.first(where: { $0.state.lifecycle == .recording }) {
                // Read-only header placeholder until UX5 owns transport/levels.
                HStack(spacing: 8) {
                    Circle().fill(ZirmetoTheme.recordInk).frame(width: 8, height: 8)
                    Text(LibraryFormat.liveBadge(live.state.liveMs ?? 0)).fontWeight(.semibold).monospacedDigit().foregroundStyle(ZirmetoTheme.recordInk)
                    VStack(spacing: 3) {
                        Capsule().fill(ZirmetoTheme.recordInk.opacity(0.6)).frame(width: 24, height: 4)
                        Capsule().fill(ZirmetoTheme.recordInk.opacity(0.3)).frame(width: 24, height: 4)
                    }.accessibilityHidden(true)
                    Text(UXText.text("common.stop")).font(.system(size: 12, weight: .semibold)).foregroundStyle(ZirmetoTheme.onRecord)
                        .padding(.horizontal, 12).frame(height: 26).background(ZirmetoTheme.record, in: Capsule())
                }.fixedSize().padding(.leading, 13).padding(.trailing, 4).frame(height: 34).background(ZirmetoTheme.recordTint, in: Capsule())
            } else if !showsFirstRun || search.visible {
                let title = UXText.text("common.record")
                LibraryToolbarAction(title: title, label: title, identifier: "toolbar-record", style: .record, enabled: RecordingOverview.canStart) {
                    sessionPlayback.stop(); RecordCoordinator.shared.request(parent: store.context.root)
                }.frame(minWidth: 90).fixedSize(horizontal: true, vertical: false)
            }
        }.accessibilityElement(children: .contain)
    }
    private func row(_ meeting: LibraryMeeting) -> some View {
        LibraryMeetingRowView(
            meeting: meeting,
            isSelected: store.selectedKeys.contains(meeting.libraryKey),
            isContextMenuTarget: false,
            isStarred: store.isStarred(meeting),
            format: store.format,
            isAnimatingBadges: !store.context.screenshot && scenePhase == .active
        )
    }
    private func openSelection(userInitiated: Bool = false) {
        guard !search.visible, store.loaded, !LibraryMoveCoordinator.shared.busy, !trash.busy else { return }
        if navigation.detail?.fileURL != nil && !userInitiated { return }
        if let meeting = store.selected {
            #if DEBUG
            if store.context.screenshot, navigation.detail == nil,
               ["meeting", "export", "recording"].contains(LibraryLaunchContext.argument("-ZirmetoScreenshot") ?? "") { return }
            #endif
            if navigation.detail?.meeting.libraryKey != meeting.libraryKey {
                sessionPlayback.stop()
                navigation.open(meeting, frozen: store.context.screenshot, activate: false)
            }
        } else if store.selectedKeys.count > 1 || store.selectedKeys.isEmpty { navigation.back() }
    }

    private func removeModernSystemSidebarToggleIfNeeded(in window: NSWindow) {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            guard let toolbar = window.toolbar else { return }
            for index in toolbar.items.indices.reversed() {
                if toolbar.items[index].itemIdentifier == .toggleSidebar {
                    toolbar.removeItem(at: index)
                }
            }
        }
        #endif
    }

    private func readTranscript(_ meeting: LibraryMeeting) {
        sessionPlayback.stop(); navigation.open(meeting)
    }
}

private struct ModernSidebarToggleSuppressionModifier: ViewModifier {
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            content.toolbar(removing: .sidebarToggle)
        } else {
            content
        }
        #else
        content
        #endif
    }
}

#if compiler(>=6.2)
private enum ToolbarGlassPalette {
    static func foreground(isEnabled: Bool, appearsActive: Bool) -> Color {
        if !isEnabled { return ZirmetoTheme.ink3 }
        if !appearsActive { return ZirmetoTheme.ink.opacity(0.42) }
        return ZirmetoTheme.ink
    }

    static func interactionFill(isEnabled: Bool, appearsActive: Bool, isPressed: Bool, isHovered: Bool) -> Color {
        guard isEnabled && appearsActive else { return .clear }
        if isPressed { return ZirmetoTheme.ink.opacity(0.10) }
        if isHovered { return ZirmetoTheme.ink.opacity(0.05) }
        return .clear
    }
}

@available(macOS 26.0, *)
private struct ToolbarGlassCircleButtonStyle: ButtonStyle {
    var showsGlassCircle: Bool = true
    var fadeAnimation: Animation? = nil
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.appearsActive) private var appearsActive
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        let closedOverlayFill = showsGlassCircle
            ? ToolbarGlassPalette.interactionFill(
                isEnabled: isEnabled,
                appearsActive: appearsActive,
                isPressed: configuration.isPressed,
                isHovered: isHovered
            )
            : .clear
        let openHoverAlpha: Double = (!showsGlassCircle && isEnabled && appearsActive)
            ? (configuration.isPressed ? 0.14 : (isHovered ? 0.08 : 0))
            : 0

        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(ZirmetoTheme.ink.opacity(openHoverAlpha))
                .frame(width: 33, height: 23)
                .allowsHitTesting(false)

            Circle()
                .fill(.clear)
                .frame(width: 36, height: 36)
                .glassEffect(
                    isEnabled && appearsActive ? .regular.interactive() : .regular,
                    in: Circle()
                )
                .overlay {
                    Circle().fill(closedOverlayFill).allowsHitTesting(false)
                }
                .opacity(showsGlassCircle ? 1 : 0)
                .animation(fadeAnimation, value: showsGlassCircle)
                .allowsHitTesting(false)

            configuration.label
                .foregroundStyle(ToolbarGlassPalette.foreground(isEnabled: isEnabled, appearsActive: appearsActive))
        }
        .frame(width: 36, height: 36)
        .contentShape(Circle())
        .animation(.easeInOut(duration: 0.1), value: isHovered)
        .onHover { isHovered = $0 }
    }
}

@available(macOS 26.0, *)
private struct ToolbarRecordGlassPillButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.appearsActive) private var appearsActive
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        let activeEnabled = isEnabled && appearsActive
        let foreground: Color = if !isEnabled {
            ZirmetoTheme.ink3
        } else if !appearsActive {
            ZirmetoTheme.ink.opacity(0.42)
        } else {
            ZirmetoTheme.onRecord
        }
        let fill: Color = if configuration.isPressed {
            ZirmetoTheme.recordPressed
        } else if isHovered {
            ZirmetoTheme.recordHover
        } else {
            ZirmetoTheme.record
        }
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(foreground)
            .fixedSize()
            .padding(.horizontal, 13)
            .frame(minWidth: 86)
            .frame(height: 28)
            .background {
                if activeEnabled {
                    Capsule().fill(fill)
                }
            }
            .contentShape(Capsule())
            .glassEffect(
                activeEnabled ? .regular.tint(ZirmetoTheme.record).interactive() : .regular,
                in: Capsule()
            )
            .animation(.easeInOut(duration: 0.1), value: isHovered)
            .onHover { isHovered = $0 }
    }
}
#endif

/// Passive local key monitor so pressing Esc closes the floating sidebar even if
/// no control inside the overlay currently holds first responder.
private struct FloatingSidebarEscapeMonitor: NSViewRepresentable {
    let isActive: Bool
    let onEscape: () -> Void

    final class PassiveMonitorView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    final class Coordinator {
        var isActive = false
        var onEscape: (() -> Void)?
        var monitor: Any?

        func install() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.isActive, event.keyCode == 53,
                      event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty else {
                    return event
                }
                self.onEscape?()
                return nil
            }
        }

        func removeMonitor() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        deinit {
            removeMonitor()
        }
    }

    func makeCoordinator() -> Coordinator {
        let c = Coordinator()
        c.install()
        return c
    }

    func makeNSView(context: Context) -> NSView {
        context.coordinator.isActive = isActive
        context.coordinator.onEscape = onEscape
        return PassiveMonitorView(frame: .zero)
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.isActive = isActive
        context.coordinator.onEscape = onEscape
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.removeMonitor()
    }
}

private struct LegacyRecordPillButtonStyle: ButtonStyle {
    let height: CGFloat
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        let fill: Color = if !isEnabled {
            ZirmetoTheme.neutralPillFill
        } else if configuration.isPressed {
            ZirmetoTheme.recordPressed
        } else if isHovered {
            ZirmetoTheme.recordHover
        } else {
            ZirmetoTheme.record
        }
        configuration.label
            .fixedSize()
            .padding(.horizontal, 12)
            .frame(height: height)
            .background(fill, in: Capsule())
            .contentShape(Capsule())
            .animation(.easeInOut(duration: 0.1), value: isHovered)
            .onHover { isHovered = $0 }
    }
}

#if DEBUG
@MainActor @Observable
private final class SidebarTransitionProbeState {
    var dockedAnimating = false
    var floatingAnimating = false
    var titleMask = "hidden"
}

private struct SidebarTransitionProbeOverlay: View {
    let probe: SidebarTransitionProbeState
    let mode: String
    let docked: String
    let floating: String
    let mounted: String

    var body: some View {
        let animating = (probe.dockedAnimating || probe.floatingAnimating) ? "1" : "0"
        Text("mode=\(mode);docked=\(docked);floating=\(floating);mounted=\(mounted);animating=\(animating);titleMask=\(probe.titleMask)")
            .font(.system(size: 1))
            .opacity(0.001)
            .frame(width: 1, height: 1)
            .allowsHitTesting(false)
            .accessibilityIdentifier("sidebar-transition-state")
    }
}
#endif
