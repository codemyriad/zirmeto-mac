// SPDX-License-Identifier: GPL-3.0-or-later
import ZirmetoKit
import SwiftUI

/// One document window: sidebar, content column with the player bar, and the inspector.
struct DocumentView: View {
    @State private var session: SessionModel
    @FocusState private var searchFocused: Bool
    private let autoPlay: Bool

    init(document: ZirmetoDocument, fileURL: URL?, autoPlay: Bool = false) {
        self.autoPlay = autoPlay
        _session = State(initialValue: SessionModel(document: document, url: fileURL))
    }

    init(session: SessionModel) {
        autoPlay = false
        _session = State(initialValue: session)
    }

    var body: some View {
        NavigationSplitView {
            SidebarView(session: session)
                .navigationSplitViewColumnWidth(min: 180, ideal: 220, max: 320)
        } detail: {
            ContentColumn(session: session)
        }
        .inspector(isPresented: $session.showInspector) {
            InspectorView(session: session)
                .inspectorColumnWidth(min: 240, ideal: 260, max: 360)
        }
        .navigationTitle(session.title)
        .navigationSubtitle(session.subtitle)
        .toolbar {
            ToolbarItem(placement: .principal) {
                if session.hasSummary {
                    Picker("View", selection: $session.tab) {
                        Text(UXText.text("library.preview.transcriptHeading")).tag(SessionModel.Tab.transcript)
                        Text(UXText.text("mac.legacy.summary")).tag(SessionModel.Tab.summary)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    session.showInspector.toggle()
                } label: {
                    Label(UXText.text("mac.legacy.toggleInfo"), systemImage: "info.circle")
                }
                .help(UXText.text("mac.legacy.toggleInfo"))
            }
        }
        .searchable(text: $session.searchText, placement: .toolbar, prompt: Text(UXText.text("search.title")))
        .searchFocused($searchFocused)
        .onChange(of: session.focusSearchRequest) { searchFocused = true }
        .focusedSceneValue(\.session, session)
        .background(WindowAccessor { window in
            ScrollEdgeChrome.suppressTitlebarHairline(window)
            session.window = window
        })
        .onAppear { if autoPlay { session.player?.play() } }
        .onDisappear { session.close() }
        .frame(minWidth: 760, minHeight: 480)
    }
}

/// The middle column: the transcript or the summary, with the player bar pinned below.
struct ContentColumn: View {
    @Bindable var session: SessionModel

    var body: some View {
        Group {
            if session.tab == .summary, let md = session.manifest?.summaryMarkdown {
                SummaryView(markdown: md, session: session)
            } else if session.preparingTranscript {
                ProgressView().frame(maxWidth:.infinity,maxHeight:.infinity)
            } else if session.timeline != nil {
                VStack(spacing: 0) {
                    if session.hasQuery {
                        SearchStatusBar(session: session)
                    }
                    TranscriptView(session: session)
                        .overlay(alignment: .bottomTrailing) {
                            if session.follow && session.followPaused {
                                Button {
                                    session.jumpToCurrent()
                                } label: {
                                    Label(UXText.text("mac.legacy.jumpToCurrent"), systemImage: "arrow.down.to.line")
                                }
                                .buttonStyle(.bordered).tint(ZirmetoTheme.ink)
                                .controlSize(.small)
                                .padding(16)
                                .transition(.opacity)
                            }
                        }
                }
            } else {
                NoTranscriptView(session: session)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let player = session.player {
                PlayerBar(session: session, player: player)
            }
        }
    }
}

struct SearchStatusBar: View {
    @Bindable var session: SessionModel

    var body: some View {
        HStack(spacing: 8) {
            Text(matchText)
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer()
            Button(UXText.text("mac.legacy.previousMatch"), systemImage: "chevron.up") { session.findPrevious() }
                .labelStyle(.iconOnly)
                .disabled(session.matchCount == 0)
            Button(UXText.text("mac.legacy.nextMatch"), systemImage: "chevron.down") { session.findNext() }
                .labelStyle(.iconOnly)
                .disabled(session.matchCount == 0)
            Button(UXText.text("common.done")) { session.searchText = "" }
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(.horizontal, 20)
        .padding(.vertical, 6)
    }

    private var matchText: String {
        let q = session.searchText.trimmingCharacters(in: .whitespaces)
        // D55.1: numbers follow the region (D50.3), words the UI language.
        switch session.matchCount {
        case 0: return UXText.text("mac.legacy.match.none",["query":q])
        case 1: return UXText.text("mac.legacy.match.one",["query":q])
        default: return UXText.text("mac.legacy.match.position",["query":q,
            "index":session.matchIndex.formatted(.number.locale(UXText.locale)),"count":session.matchCount.formatted(.number.locale(UXText.locale))])
        }
    }
}

struct NoTranscriptView: View {
    let session: SessionModel

    var body: some View {
        // The published mac.legacy message is the headline (D50 follow-up); no English duplicate.
        ContentUnavailableView {
            Label(session.transcriptProblem ?? UXText.text("mac.legacy.transcriptUnreadable"), systemImage: icon)
        }
    }

    private var icon: String {
        switch session.file?.state {
        case .plainAudio?: return "waveform"
        case nil, .invalidZirmetoMetadata?: return "exclamationmark.triangle"
        default: return "doc.questionmark"
        }
    }
}

/// Hands the hosting window to the model, so window-level events can find it.
struct WindowAccessor: NSViewRepresentable {
    var onWindow: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let v = WindowAttachmentView()
        v.onWindow = onWindow
        v.deliverWindow()
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let view = nsView as? WindowAttachmentView else { return }
        view.onWindow = onWindow
        view.deliverWindow()
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: ()) {
        (nsView as? WindowAttachmentView)?.onWindow = { _ in }
    }
}

/// SwiftUI may attach the view after both initial representable callbacks.
/// Observe that event, and deliver the latest callback outside view updates.
private final class WindowAttachmentView: NSView {
    var onWindow: (NSWindow?) -> Void = { _ in }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        deliverWindow()
    }

    func deliverWindow() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.onWindow(self.window)
        }
    }
}
