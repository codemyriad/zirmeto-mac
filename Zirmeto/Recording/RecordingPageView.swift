// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import ZirmetoSpectrogram
import ZirmetoLibrary
import ZirmetoTranscription

struct RecordingPageView: View {
    @State private var changingCapture = false
    @State private var sourceProblem = false
    @State private var explainingFallback = false
    let meeting: LibraryMeeting
    let format: LibraryFormat
    @State private var model: RecordingPageModel
    @State private var recorder = RecordingController.shared
    @State private var captures = CaptureCollection.shared
    @State private var liveTranscript = LiveTranscriptFeed.shared
    @State private var editingTitle = false
    init(meeting: LibraryMeeting, format: LibraryFormat) {
        self.meeting = meeting; self.format = format
        _model = State(initialValue: RecordingPageModel.editor(for: meeting))
    }
    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:22) {
                VStack(alignment:.leading,spacing:6) {
                    InlineEditableTitle(
                        title: model.displayTitle,
                        fontSize: 24,
                        weight: .bold,
                        singleLine: false,
                        canRename: !meeting.metadataReadOnly && !model.frozen,
                        identifier: "recording-title",
                        editorIdentifier: "recording-title-editor",
                        editing: $editingTitle,
                        onCommit: { value in
                            guard value != model.displayTitle else { return }
                            model.title = value
                            model.changeTitle()
                            model.flush()
                        }
                    )
                    Text(format.previewSubtitle(meeting.meetingTime,durationMs:nil))
                        .font(.system(size:13)).foregroundStyle(ZirmetoTheme.ink2)
                        .accessibilityIdentifier("recording-date")
                }
                TimelineView(.periodic(from:.now,by:1)) { _ in
                    HStack(spacing:16) {
                        Circle().fill(ZirmetoTheme.recordInk).frame(width:8,height:8)
                            .padding(4).background(ZirmetoTheme.recordTint,in:Circle()).accessibilityHidden(true)
                        Text(LibraryFormat.liveBig(model.elapsedMs))
                            .font(.system(size:RecordingPaneMetrics.timerSize,weight:.semibold)).monospacedDigit()
                            .accessibilityIdentifier("recording-big-timer")
                        Button { model.stop() } label: {
                            HStack(spacing:6) {
                                RoundedRectangle(cornerRadius:1.5).fill(ZirmetoTheme.onRecord).frame(width:8,height:8)
                                    .accessibilityHidden(true)
                                Text(UXText.text((model.saving || meeting.state.lifecycle == .saving) ? "states.badge.saving" : "common.stop"))
                                    .font(.system(size:12,weight:.semibold))
                            }.padding(.horizontal,14).frame(height:RecordingPaneMetrics.stopHeight)
                                .foregroundStyle(ZirmetoTheme.onRecord).background(ZirmetoTheme.record,in:Capsule())
                        }.buttonStyle(.plain).disabled(model.saving || meeting.state.lifecycle == .saving || (!model.canStop && !model.frozen))
                            .allowsHitTesting(!model.frozen).accessibilityIdentifier("recording-page-stop")
                        Button { model.markMoment() } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "bookmark")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .accessibilityHidden(true)
                                Text(UXText.text("moments.markDuringRecording"))
                                    .font(.system(size: 12, weight: .semibold))
                                if model.markedMomentCount > 0 {
                                    Text(String(model.markedMomentCount))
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
                }
                if captures.hasFailure {
                    CaptureFailureBanner()
                }
                if let line = model.owned?.diskMinutes.map({ UXText.text("errors.diskLow.line",["n":String($0)]) }) ?? (model.native ? recorder.diskLine : nil) { Text(line).foregroundStyle(ZirmetoTheme.warningNotice).fixedSize(horizontal:false,vertical:true) }
                if let owned = model.owned, owned.presentation.failedSides.contains(.me) { CapturePermissionNotice(side:.me,refusal:owned.presentation.refusedSides[.me]) }
                if sourceProblem {
                    Text(UXText.text("recording.sourceProblem")).foregroundStyle(ZirmetoTheme.warningNotice).fixedSize(horizontal:false,vertical:true)
                        .accessibilityIdentifier("recording-source-problem")
                }
                VStack(spacing:0) {
                    RecordingSourceRow(model:model,microphone:true)
                    Rectangle().fill(ZirmetoTheme.lineSoft).frame(height:1)
                    RecordingSourceRow(model:model,microphone:false)
                    Rectangle().fill(ZirmetoTheme.lineSoft).frame(height:1)
                    Button { changingCapture = true } label: {
                        HStack(spacing:8) {
                            Image(systemName:"mic").accessibilityHidden(true)
                            Text(UXText.text("recording.changeWhatIsRecorded"))
                            Spacer()
                            Image(systemName:"chevron.right").accessibilityHidden(true)
                        }.padding(.horizontal,16).frame(maxWidth:.infinity,minHeight:40,alignment:.leading).contentShape(Rectangle())
                    }.buttonStyle(.plain).font(.system(size:13)).foregroundStyle(ZirmetoTheme.ink)
                        .disabled(model.owned == nil && !model.frozen).accessibilityIdentifier("recording-change-sources")
                }.background(ZirmetoTheme.surface,in:RoundedRectangle(cornerRadius:10))
                    .clipShape(RoundedRectangle(cornerRadius:10)).overlay { RoundedRectangle(cornerRadius:10).stroke(ZirmetoTheme.cardStroke) }
                if let owned = model.owned, owned.presentation.others && !owned.presentation.browserAlive,
                   owned.presentation.failedSides.contains(.others) || owned.presentation.fallbackReason != nil {
                    HStack(alignment:.top,spacing:8) {
                        // D58.1: the permission line and its settings action only for a denial.
                        let failed = owned.presentation.failedSides.contains(.others), denied = failed && owned.presentation.othersDenied
                        Text(UXText.text(!failed ? "errors.othersFallback.line" : denied ? "errors.othersPermission.line" : "errors.deviceUnavailable.others")).fixedSize(horizontal:false,vertical:true)
                        if denied {
                            Button(UXText.text("errors.othersPermission.action")) { CaptureSettings.open(.others) }
                                .buttonStyle(PageSecondaryButtonStyle())
                                .controlSize(.small)
                        } else if !failed {
                            Button(UXText.text("errors.othersFallback.action")) { explainingFallback = true }
                                .buttonStyle(PageSecondaryButtonStyle())
                                .controlSize(.small)
                        }
                    }.font(.system(size:11.5)).foregroundStyle(ZirmetoTheme.ink2).accessibilityIdentifier("recording-source-notice")
                }
                let liveSegments = liveTranscript.segments(for: meeting.folder)
                if !liveSegments.isEmpty {
                    LiveTranscriptSectionView(
                        segments: liveSegments,
                        speakers: liveTranscript.speakers(for: meeting.folder),
                        durationMs: nil
                    )
                }

            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 44)
            .padding(.top, 12)
            .padding(.bottom, 40)
        }.zirmetoTopScrollEdge()
            .background(ZirmetoTheme.meetingPageBackground)
            .accessibilityElement(children:.contain).accessibilityIdentifier("recording-page")
            .sheet(isPresented:$changingCapture) { WhatIsRecordedView(model:model) }
            .sheet(isPresented:$explainingFallback) {
                VStack(alignment:.leading,spacing:18) {
                    Text(UXText.text("errors.othersFallback.why.title")).font(.system(size:20,weight:.bold))
                    Text(UXText.text("errors.othersFallback.why.body")).foregroundStyle(ZirmetoTheme.ink2).fixedSize(horizontal:false,vertical:true)
                    HStack { Spacer(); Button(UXText.text("common.close")) { explainingFallback = false }.inkProminentButton().keyboardShortcut(.defaultAction) }
                }.font(.system(size:13)).padding(26).frame(width:480).onExitCommand { explainingFallback = false }
            }
            .onAppear {
                model.update(meeting,isEditing:editingTitle)
                #if DEBUG
                if RecordingPageFixture.liveTranscriptEnabled {
                    let youSpeaker = LiveSpeakerInfo(id: "me", name: UXText.text("live.speaker.you"), provenance: .track, colourIndex: 0)
                    let remoteSpeaker = LiveSpeakerInfo(id: "track-remote-1", name: "Alex", provenance: .track, colourIndex: 1)
                    LiveTranscriptFeed.shared.seedForScreenshot(folder: meeting.folder, segments: [
                        LiveTranscriptSegment(key: "seg-1", trackId: "mic", startMs: 4_000, endMs: 9_200, text: "Let's walk through the Q4 rollout timeline before we lock the release branch.", speaker: youSpeaker),
                        LiveTranscriptSegment(key: "seg-2", trackId: "remote-1", startMs: 11_500, endMs: 17_800, text: "Sounds good. Audio capture and export checks are green, and the remaining item is live preview.", speaker: remoteSpeaker),
                        LiveTranscriptSegment(key: "seg-3", trackId: "mic", startMs: 19_400, endMs: 25_100, text: "Great — once we confirm thermal headroom under load, we can cut the candidate build today.", speaker: youSpeaker)
                    ])
                }
                #endif
            }
            // D52: the live source line comes from session.json only (GNOME live_problem).
            .task(id:"\(meeting.libraryKey)#\(LibraryStore.shared.revision)") {
                let folder = meeting.folder
                let problem = await Task.detached {
                    RecordingDetailsReport.liveSourceProblem(session:RecordingDetailsReport.Inputs.load(folder:folder,lifecycle:.recording,title:"",transcriptDone:false).session)
                }.value
                if !Task.isCancelled { sourceProblem = problem }
            }
            .onChange(of:editingTitle) { _,focused in if !focused { model.flush(); model.update(meeting) } }
            .onChange(of:meeting.title) { _,_ in model.update(meeting,isEditing:editingTitle) }
            .onChange(of:meeting.state.lifecycle) { _,_ in model.update(meeting,isEditing:editingTitle) }
            .onChange(of:meeting.state.liveMs) { _,_ in model.update(meeting,isEditing:editingTitle) }
            .onChange(of:meeting.audioTracks) { _,_ in model.update(meeting,isEditing:editingTitle) }
            .onDisappear { model.flush() }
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
        return HStack(spacing:14) {
            VStack(alignment:.leading,spacing:2) {
                Text(UXText.text(microphone ? "common.yourMicrophone" : "common.theOthers")).fontWeight(.semibold).foregroundStyle(silent ? amber : ZirmetoTheme.primaryInk)
                if !enabled { Text(UXText.text("whatIsRecorded.othersHeard.none.title")).font(.system(size:11.5)).foregroundStyle(ZirmetoTheme.ink2) }
                else if silent {
                    Text(UXText.text("errors.micSilentRow.line")).font(.system(size:11.5,weight:.semibold)).foregroundStyle(amber).fixedSize(horizontal:false,vertical:true)
                } else if !microphone {
                    HStack(spacing:4) {
                        if browser { Image(systemName:"checkmark").accessibilityHidden(true) }
                        Text(UXText.text(browser ? (model.voiceCount > 0 ? "recording.others.browserVoices" : "common.listeningInsideBrowser") : "recordFirst.sound.title",["n":String(model.voiceCount)]))
                    }.font(.system(size:11.5)).foregroundStyle(ZirmetoTheme.ink2)
                }
            }.frame(maxWidth:.infinity,alignment:.leading)
            RecordingSpectrogramStrip(controller:model.spectrogram,lane:microphone ? .me : .others,silent:model.microphoneSilent)
                .frame(width:96,height:32)
                .accessibilityRepresentation {
                    ProgressView(value:Double(max(0,min(1,microphone ? model.microphone : model.output))))
                        .accessibilityLabel(UXText.text(microphone ? "common.yourMicrophone" : "common.theOthers"))
                }.accessibilityIdentifier(microphone ? "recording-microphone-meter" : "recording-others-meter")
            if silent {
                Button(UXText.text("errors.micSilentRow.action")) {
                    if !model.frozen { NSWorkspace.shared.open(URL(string:"x-apple.systempreferences:com.apple.Sound-Settings.extension?input")!) }
                }.buttonStyle(.plain).font(.system(size:11.5,weight:.bold)).foregroundStyle(amber).frame(width:58,height:30)
                    .background(ZirmetoTheme.controlFill,in:RoundedRectangle(cornerRadius:6))
                    .overlay { RoundedRectangle(cornerRadius:6).stroke(ZirmetoTheme.cardStroke,lineWidth:1) }.accessibilityIdentifier("recording-check-microphone")
                    .allowsHitTesting(!model.frozen)
            }
        }.padding(.horizontal,16).padding(.vertical,12).frame(minHeight:62)
            .background(silent ? ZirmetoTheme.warnTint : Color.clear)
            .accessibilityElement(children:.contain)
    }
}

struct RecordingLevelMeter: View {
    let level: Float
    var silent = false
    let label: String
    var body: some View {
        GeometryReader { geometry in
            Capsule().fill(silent ? ZirmetoTheme.warnInk.opacity(0.2) : ZirmetoTheme.secondaryColor.opacity(0.18))
                .overlay(alignment:.leading) { Capsule().fill(silent ? ZirmetoTheme.warningNotice : ZirmetoTheme.primaryInk).frame(width:geometry.size.width * Double(max(0,min(1,level)))) }
        }.accessibilityRepresentation { ProgressView(value:Double(max(0,min(1,level)))).accessibilityLabel(label) }
    }
}

// L-47 drawn Mac values; keep the compact controls adjustable in one place.
private enum RecordingPaneMetrics {
    static let timerSize: CGFloat = 30
    static let stopHeight: CGFloat = 30
}
