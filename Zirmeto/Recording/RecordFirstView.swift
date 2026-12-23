// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import QuartzCore
import SwiftUI
import Observation
import ZirmetoLibrary
import ZirmetoRecording

@MainActor enum RecordingPreferences {
    static var defaults: UserDefaults {
        #if DEBUG
        if let defaults = SettingsFixture.defaults { return defaults }
        if RecordingFixture.enabled, let id = LibraryLaunchContext.argument("-ZirmetoCaptureID") {
            return UserDefaults(suiteName: "io.codemyriad.zirmeto.capture-fixture." + id)!
        }
        if ProcessInfo.processInfo.environment["ZIRMETO_HOSTED_SCREENSHOTS"] == "1",
           let id = LibraryLaunchContext.argument("-ZirmetoDefaultsID") ?? LibraryLaunchContext.argument("-ZirmetoRenderID") {
            return UserDefaults(suiteName: "io.codemyriad.zirmeto.defaults-fixture." + id)!
        }
        #endif
        return .standard
    }
    static var skipFirst: Bool { defaults.bool(forKey: "ZirmetoSkipRecordFirst") }
}

@MainActor @Observable final class RecordCoordinator {
    static let shared = RecordCoordinator()
    var showingFirst = false
    var openRecordingWhenReady = false
    private var parent = LibraryLaunchContext.current.root
    func request(parent: URL, showRecording: Bool = true) {
        let recorder = RecordingController.shared
        if RecordingOverview.active || RecordingOverview.starting { RecordingOverview.stop(); return }
        guard RecordingOverview.canStart else { return }
        self.parent = parent
        openRecordingWhenReady = showRecording
        recorder.prepareDiskInfo(parent: parent)
        if RecordingPreferences.skipFirst { begin() }
        else { showingFirst = true }
    }
    func requestFromAnywhere() {
        if RecordingOverview.active || RecordingOverview.starting { _ = stopFromShortcut(notify:!NSApp.isActive); return }
        guard RecordingOverview.canStart else { return }
        let introduction = !RecordingPreferences.skipFirst
        if introduction { MeetingNavigation.shared.openLibrary?(); NSApp.activate(ignoringOtherApps: true) }
        request(parent: LibraryLocationModel.shared.roots[0], showRecording: introduction)
    }
    @discardableResult func stopFromShortcut(notify: Bool) -> Task<Void,Never> {
        let native = RecordingController.shared
        let folder = native.isRecording ? native.directory : nil, title = RecordingOverview.displayTitle(native.title)
        let owned = Array(CaptureCollection.shared.captures.values)
        RecordingOverview.stop()
        return Task {
            await RecordingPageModel.flushAll()
            await RecordingOverview.stopAndWait()
            guard notify else { return }
            if let folder, native.lastCompletedDirectory == folder, native.problem == nil {
                CaptureNotifications.shared.saved(folder:folder,title:title)
            }
            for value in owned where value.owner.snapshot.phase == .saved {
                let snapshot = value.owner.snapshot
                // D69.2: writer-only loss saves like a normal recording.
                guard snapshot.manifest.state == "completed" || snapshot.manifest.writerOnly, snapshot.manifest.tracks.contains(where:{ $0.frames > 0 }) else { continue }
                CaptureNotifications.shared.saved(folder:snapshot.directory,title:value.displayTitle)
            }
        }
    }
    func openCurrent() {
        guard let folder = RecordingOverview.directory else { return }
        if let meeting = LibraryStore.shared.meetings.first(where: { $0.libraryKey == folder.lastPathComponent }) {
            MeetingNavigation.shared.open(meeting); NSApp.activate(ignoringOtherApps: true)
        } else {
            openRecordingWhenReady = true; LibraryStore.shared.refresh(affected:folder)
            MeetingNavigation.shared.openLibrary?(); NSApp.activate(ignoringOtherApps:true)
        }
    }
    func confirm() { showingFirst = false; DispatchQueue.main.async { self.begin() } }
    private func begin() {
        let parent = LibraryLocationModel.shared.roots[0]
        Task {
            #if DEBUG
            if RecordingFixture.consumeSimulatedCaptureStartFailure() {
                CaptureCollection.shared.simulateStartFailureForTesting()
                return
            }
            if RecordingFixture.enabled && !CaptureFixture.enabled {
                await RecordingController.shared.start(parent: parent)
                if RecordingFixture.consumeSimulatedPartialCaptureFailure() {
                    CaptureCollection.shared.simulatePartialMeetingFailureForTesting()
                }
                return
            }
            #endif
            // Notifications are optional. In particular, the first notification
            // consent callback must never gate the user's recording request.
            do {
                try await CaptureCollection.shared.record()
            } catch { /* Catalog failure banner owns presentation. */ }
        }
    }
}

struct RecordFirstView: View {
    @AppStorage("ZirmetoSkipRecordFirst",store:RecordingPreferences.defaults) private var skip = false
    @State private var test = TestRecordingController.shared
    @State private var microphoneAllowed = false
    @State private var systemPreviouslyCaptured = false
    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            Text(UXText.text("recordFirst.title")).font(.system(size: 20, weight: .bold)).accessibilityAddTraits(.isHeader)
            if let line = RecordingController.shared.diskLine { Text(line).foregroundStyle(ZirmetoTheme.warningNotice) }
            Text(UXText.text("recordFirst.lawPlain")).lineSpacing(5).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 16) {
                Text(UXText.text("recordFirst.willRecord")).font(.system(size: 11.5, weight: .bold)).foregroundStyle(ZirmetoTheme.secondaryInk)
                source(icon: "mic.fill", title: "common.yourMicrophone", description: "recordFirst.mic.plain", caption: microphoneAllowed ? "recordFirst.allowed" : "recordFirst.mic.caption.plain")
                Divider()
                if CaptureCollection.shared.hasCalls {
                    source(icon:"macwindow",title:"common.theOthers",description:"whatIsRecorded.othersHeard.browserMixed.description",caption:nil)
                } else {
                    source(icon:"display",title:"recordFirst.sound.title",description:"recordFirst.sound.plain",caption:systemPreviouslyCaptured ? "recordFirst.allowed" : "recordFirst.sound.caption.plain")
                }
                Divider()
                HStack(alignment: .center, spacing: 12) {
                    source(icon: "waveform", title: "recordFirst.testRow.title", description: "recordFirst.testRow.body", caption: nil)
                    testButton
                }
            }
            ViewThatFits(in:.horizontal) {
                HStack(spacing:10) {
                    dontShowAgainToggle
                    Spacer(minLength:0)
                    notNowButton
                    startButton
                }
                VStack(alignment:.leading,spacing:12) {
                    dontShowAgainToggle
                    HStack(spacing:10) { Spacer(minLength:0); notNowButton; startButton }
                }
            }.padding(.top,8)
        }.font(.system(size: 13)).padding(28).frame(width: 520)
            .accessibilityElement(children: .contain).accessibilityLabel(UXText.text("recordFirst.title"))
            .sheet(isPresented:$test.presented) { TestRecordingView() }
            .onAppear(perform:refreshPermission)
            .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) { _ in refreshPermission() }
    }
    private var dontShowAgainToggle: some View {
        Toggle(UXText.text("recordFirst.dontShowAgain"), isOn: $skip)
            .toggleStyle(.checkbox)
            .font(.system(size: 11.5))
            .foregroundStyle(ZirmetoTheme.secondaryInk)
            .fixedSize()
    }
    private var testButton: some View {
        Button(UXText.text("settings.recording.test.button")) { test.presented = true }
            .disabled(!test.canStart).fixedSize().accessibilityIdentifier("record-first-test")
    }
    private var notNowButton: some View {
        Button(UXText.text("common.notNow")) { RecordCoordinator.shared.showingFirst = false }
            .buttonStyle(.plain).padding(.horizontal,18).frame(height:36)
            .background(ZirmetoTheme.chipFill,in:RoundedRectangle(cornerRadius:6))
            .fixedSize().keyboardShortcut(.cancelAction)
    }
    private var startButton: some View {
        Button { RecordCoordinator.shared.confirm() } label: {
            HStack(spacing:8) {
                Circle().fill(ZirmetoTheme.onRecord).frame(width:9,height:9)
                Text(UXText.text("recordFirst.start")).fontWeight(.semibold)
            }.padding(.horizontal,18).frame(height:36)
                .foregroundStyle(ZirmetoTheme.onRecord).background(ZirmetoTheme.record,in:RoundedRectangle(cornerRadius:6))
        }.buttonStyle(.plain).fixedSize().keyboardShortcut(.defaultAction).accessibilityIdentifier("record-first-start")
    }
    private func refreshPermission() {
        systemPreviouslyCaptured = SystemAudioCaptureKnowledge.shared.previouslyCaptured
        #if DEBUG
        if RecordingFixture.enabled, LibraryLaunchContext.argument("-ZirmetoConsentAllowed") == "YES" { microphoneAllowed = true; return }
        #endif
        microphoneAllowed = CaptureSettings.microphoneAllowed
    }
    private func source(icon: String, title: String, description: String, caption: String?) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon).frame(width: 36, height: 36).background(ZirmetoTheme.sheetWell, in: Circle()).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(UXText.text(title)).fontWeight(.semibold)
                Text(UXText.text(description)).foregroundStyle(ZirmetoTheme.secondaryInk).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
                if let caption { Text(UXText.text(caption)).font(.system(size: 11.5)).foregroundStyle(ZirmetoTheme.secondaryInk).lineSpacing(4).fixedSize(horizontal:false,vertical:true) }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct LiveRecordingPill: View {
    let started: Date
    let microphone: Float
    let output: Float
    var height: CGFloat = 32
    var frozenMs: Int64? = nil
    @State private var elapsedMs: Int64?
    @State private var previewSpectrogram: RecordingSpectrogram?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appearsActive) private var appearsActive
    private var displayedMs: Int64 { frozenMs ?? elapsedMs ?? RecordingOverview.elapsedMs }
    var body: some View {
        RecordingPillControls(time:LibraryFormat.liveBadge(displayedMs),
            label:UXText.text("recording.pill.open.a11y",["time":LibraryFormat.liveBig(displayedMs)]),
            microphone:microphone,output:output,silent:frozenMs != nil || RecordingOverview.microphoneSilent,
            controller:frozenMs == nil ? RecordingOverview.spectrogram : previewSpectrogram,
            noSleep:RecordingRuntime.shared.power.held,dark:colorScheme == .dark,active:appearsActive,height:height,
            open:{ if frozenMs == nil { RecordCoordinator.shared.openCurrent() } },
            stop:{ if frozenMs == nil { RecordingOverview.stop() } })
            .fixedSize().frame(height:height)
            .transaction { transaction in
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
            .task {
                if let frozenMs {
                    #if DEBUG
                    previewSpectrogram = RecordingSpectrogram.frozenPreview(atMs:frozenMs)
                    #endif
                    return
                }
                while !Task.isCancelled {
                    elapsedMs = RecordingOverview.elapsedMs
                    do { try await Task.sleep(for:.seconds(1)) } catch { return }
                }
            }
    }
}

/// A native accessibility group keeps the toolbar's first-action description
/// from replacing the labels of its other controls (including Stop).
private struct RecordingPillControls: NSViewRepresentable {
    let time: String, label: String
    let microphone: Float, output: Float
    let silent: Bool
    let controller: RecordingSpectrogram?
    let noSleep: Bool, dark: Bool, active: Bool
    let height: CGFloat
    let open: () -> Void, stop: () -> Void
    func makeNSView(context: Context) -> RecordingPillControlView {
        let initialSize = RecordingPillControlView.preferredSize(time: time, height: height)
        let view = RecordingPillControlView(frame: NSRect(origin: .zero, size: initialSize))
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0
        NSAnimationContext.current.allowsImplicitAnimation = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.update(self)
        view.layoutSubtreeIfNeeded()
        CATransaction.commit()
        NSAnimationContext.endGrouping()
        return view
    }
    func updateNSView(_ view: RecordingPillControlView, context: Context) {
        view.update(self)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: RecordingPillControlView, context: Context) -> CGSize? {
        RecordingPillControlView.preferredSize(time: time, height: height)
    }
}
private final class PillNoActionLayer: CALayer {
    private static let noAction: CAAction = NSNull()
    override func action(forKey event: String) -> CAAction? { Self.noAction }
}
private final class RecordingPillControlView: NSView {
    static func preferredSize(time: String, height: CGFloat) -> CGSize {
        let compact = height <= 24
        let dotSize: CGFloat = compact ? 7 : 8
        let font = NSFont.monospacedDigitSystemFont(ofSize: compact ? 12 : 13, weight: .semibold)
        let stopTitle = UXText.text("common.stop")
        let stopFont = NSFont.systemFont(ofSize: compact ? 11 : 12, weight: .semibold)
        let openW = ceil((time as NSString).size(withAttributes: [.font: font]).width) + dotSize + 10
        let stopW = ceil((stopTitle as NSString).size(withAttributes: [.font: stopFont]).width) + (compact ? 16 : 20)
        return CGSize(width: openW + stopW + 50 + 12 + 11, height: height)
    }
    private let openButton = RecordingPillAction(), stopButton = RecordingPillAction()
    private let me = RecordingPillMeter(), others = RecordingPillMeter()
    private let spectrogram = RecordingSpectrogramView(style:.pill)
    private var openWidth: NSLayoutConstraint!, stopWidth: NSLayoutConstraint!
    private var openHeight: NSLayoutConstraint!, stopHeight: NSLayoutConstraint!
    private var trailingConstraint: NSLayoutConstraint!
    private var pillHeight: CGFloat = 32
    private var onOpen: (() -> Void)?, onStop: (() -> Void)?
    override func makeBackingLayer() -> CALayer { PillNoActionLayer() }
    override init(frame: NSRect) {
        super.init(frame:frame)
        wantsLayer = true; layer?.cornerRadius = 16
        setContentHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .vertical)
        setAccessibilityElement(true); setAccessibilityRole(.group)
        setAccessibilityIdentifier("toolbar-live-pill")
        for button in [openButton,stopButton] {
            button.isBordered = false; button.setButtonType(.momentaryPushIn)
            button.target = self; button.font = .systemFont(ofSize:13,weight:.semibold)
        }
        openHeight = openButton.heightAnchor.constraint(equalToConstant:26); openHeight.isActive = true
        stopHeight = stopButton.heightAnchor.constraint(equalToConstant:26); stopHeight.isActive = true
        openButton.action = #selector(openRecording); stopButton.action = #selector(stopRecording)
        openButton.setAccessibilityIdentifier("recording-open-current")
        stopButton.setAccessibilityIdentifier("recording-stop")
        openButton.toolTip = UXText.text("hidden.openCassini")
        openWidth = openButton.widthAnchor.constraint(equalToConstant:84); openWidth.isActive = true
        stopWidth = stopButton.widthAnchor.constraint(equalToConstant:44); stopWidth.isActive = true
        stopButton.wantsLayer = true; stopButton.layer?.cornerRadius = 13
        let noAction: CAAction = NSNull()
        stopButton.layer?.actions = ["position": noAction, "bounds": noAction, "cornerRadius": noAction, "backgroundColor": noAction]
        let meters = NSView()
        meters.widthAnchor.constraint(equalToConstant:50).isActive = true
        meters.heightAnchor.constraint(equalToConstant:20).isActive = true
        spectrogram.frame = .init(x:0,y:0,width:50,height:20); meters.addSubview(spectrogram)
        me.frame = .init(x:0,y:11,width:50,height:9); others.frame = .init(x:0,y:0,width:50,height:9)
        for meter in [me,others] { meters.addSubview(meter) }
        me.setAccessibilityLabel(UXText.text("common.yourMicrophone"))
        others.setAccessibilityLabel(UXText.text("common.theOthers"))
        let row = NSStackView(views:[openButton,meters,stopButton]); row.spacing = 6; row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false; addSubview(row)
        trailingConstraint = row.trailingAnchor.constraint(equalTo:trailingAnchor,constant:-3)
        NSLayoutConstraint.activate([row.leadingAnchor.constraint(equalTo:leadingAnchor,constant:8),trailingConstraint,row.centerYAnchor.constraint(equalTo:centerYAnchor)])
        setAccessibilityChildren([openButton,me,others,stopButton])
    }
    required init?(coder: NSCoder) { nil }
    override var intrinsicContentSize: NSSize { NSSize(width:openWidth.constant + stopWidth.constant + 50 + 12 + 11,height:pillHeight) }
    override func layout() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        super.layout()
        CATransaction.commit()
    }
    func update(_ value: RecordingPillControls) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        onOpen = value.open; onStop = value.stop
        let previousHeight = pillHeight
        pillHeight = value.height
        let compact = pillHeight <= 24
        let innerHeight = max(18, pillHeight - 6)
        layer?.cornerRadius = pillHeight / 2
        openHeight.constant = innerHeight
        stopHeight.constant = innerHeight
        stopButton.layer?.cornerRadius = innerHeight / 2
        trailingConstraint.constant = -3
        let ink = ZirmetoTheme.nsLivePillInk(dark: value.dark)
        let stopFill = ZirmetoTheme.nsLivePillStopFill(dark: value.dark)
        let font = NSFont.monospacedDigitSystemFont(ofSize:compact ? 12 : 13,weight:.semibold)
        openButton.attributedTitle = NSAttributedString(string:value.time,attributes:[.font:font,.foregroundColor:ink])
        let dotSize: CGFloat = compact ? 7 : 8
        openButton.image = NSImage(size:NSSize(width:dotSize + 6,height:dotSize + 2),flipped:false) { _ in
            ink.setFill(); NSBezierPath(ovalIn:NSRect(x:0,y:1,width:dotSize,height:dotSize)).fill(); return true
        }
        openButton.imagePosition = .imageLeft; openButton.imageHugsTitle = true
        openButton.spokenLabel = value.label
        let stopTitle = UXText.text("common.stop"), stopFont = NSFont.systemFont(ofSize:compact ? 11 : 12,weight:.semibold)
        stopButton.attributedTitle = NSAttributedString(string:stopTitle,attributes:[.font:stopFont,.foregroundColor:ZirmetoTheme.nsOnRecord])
        stopButton.spokenLabel = UXText.text("recording.pill.stop.a11y")
        stopButton.layer?.backgroundColor = stopFill.cgColor
        layer?.backgroundColor = ZirmetoTheme.nsLivePillWash(dark: value.dark).cgColor
        alphaValue = value.active ? 1.0 : 0.45
        let newOpenWidth = ceil((value.time as NSString).size(withAttributes:[.font:font]).width) + dotSize + 10
        let newStopWidth = ceil((stopTitle as NSString).size(withAttributes:[.font:stopFont]).width) + (compact ? 16 : 20)
        let sizeChanged = openWidth.constant != newOpenWidth || stopWidth.constant != newStopWidth || previousHeight != value.height
        openWidth.constant = newOpenWidth
        stopWidth.constant = newStopWidth
        toolTip = value.noSleep ? UXText.text("recording.pill.noSleep") : nil
        spectrogram.configure(value.controller,dark:value.dark,silent:value.silent)
        me.update(value.microphone,color:ink,silent:value.silent)
        others.update(value.output,color:ink,silent:false)
        if sizeChanged {
            invalidateIntrinsicContentSize()
        }
    }
    @objc private func openRecording() { onOpen?() }
    @objc private func stopRecording() { onStop?() }
}
private final class RecordingPillAction: NSButton {
    var spokenLabel = ""
    override func accessibilityLabel() -> String? { spokenLabel }
}
private final class RecordingPillMeter: NSView {
    private let fill = CALayer()
    override init(frame: NSRect) {
        super.init(frame:frame); wantsLayer = true; layer?.cornerRadius = 2
        fill.cornerRadius = 2; layer?.addSublayer(fill)
        setAccessibilityElement(true); setAccessibilityRole(.progressIndicator)
    }
    required init?(coder: NSCoder) { nil }
    private var value: CGFloat = 0
    func update(_ level: Float, color: NSColor, silent: Bool) {
        value = CGFloat(max(0,min(1,level)))
        layer?.backgroundColor = NSColor.clear.cgColor
        fill.isHidden = true
        setAccessibilityValue(NSNumber(value:Double(value)))
        needsLayout = true
    }
    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        fill.frame = NSRect(x:0,y:0,width:bounds.width * value,height:bounds.height)
        CATransaction.commit()
    }
}
