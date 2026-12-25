// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import ZirmetoLibrary

/// Local voice enrollment is offered only for a prepared, separated source.
struct SpeakerEditorView:View {
    @State private var edit=MeetingRenameCoordinator.shared
    @State private var nameFocused=false
    private var detail:MeetingDetailModel? {MeetingNavigation.shared.detail}
    var body:some View {
        VStack(alignment:.leading,spacing:18) {
            if let meeting=edit.meeting,let speaker=edit.selectedSpeaker {
                if meeting.speakers.count > 1 {
                    speakerRow(meeting, selected: speaker.id)
                }
                header(speaker)
                if let quote=edit.speakerQuote {excerpt(quote)}
                nameEntry
                backgroundVoice
                if !SavedVoicesController.shared.voices.isEmpty {
                    savedVoices
                }
                if !edit.isBackgroundVoice { rememberVoice }
                if edit.speakerChangeFailed {failure}
                footer(meeting,speaker)
            }
        }.font(.system(size:13)).foregroundStyle(ZirmetoTheme.ink)
            .padding(24).frame(width:470)
            .background(ZirmetoTheme.raised,in:RoundedRectangle(cornerRadius:12))
            .overlay(RoundedRectangle(cornerRadius:12).strokeBorder(ZirmetoTheme.sheetEdge,lineWidth:1))
            .shadow(color:ZirmetoTheme.shadow,radius:24,y:12)
            .accessibilityElement(children:.contain).accessibilityLabel(UXText.text("speakers.dialog.a11y"))
            .accessibilityAddTraits(.isModal).accessibilityIdentifier("speaker-editor")
            .onAppear {SpeakerEditorChrome.setVoiceIDs(edit.voiceCandidates.map(\.id));SpeakerEditorChrome.focusName()}
            .onChange(of:edit.voiceCandidates.map(\.id)) { _,ids in SpeakerEditorChrome.setVoiceIDs(ids) }
            .onChange(of:edit.name) { _,new in
                if let id=edit.savedVoiceID,
                   SavedVoicesController.shared.voices.first(where:{$0.id == id})?.name != new { edit.savedVoiceID=nil }
            }
            .onDisappear {SpeakerEditorChrome.dismiss();detail?.speakerSample.cancel()}
    }
    /// D112 (L-86): every speaker across the top, in the order of the names row.
    /// Background voices show a hollow dot and grey name.
    private func speakerRow(_ meeting: LibraryMeeting, selected: String) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(meeting.speakers, id: \.id) { speaker in
                    let isSelected = speaker.id == selected
                    let isBackground = edit.draftIsBackground(for: speaker.id)
                    let label = edit.draftDisplayName(for: speaker)
                    Button { edit.selectSpeaker(speaker.id) } label: {
                        HStack(spacing: 6) {
                            if isBackground {
                                Circle()
                                    .stroke(ZirmetoTheme.ink3, lineWidth: 1.5)
                                    .frame(width: 8, height: 8)
                                    .accessibilityHidden(true)
                            } else {
                                Circle()
                                    .fill(ZirmetoTheme.speakerInk(speaker))
                                    .frame(width: 8, height: 8)
                                    .accessibilityHidden(true)
                            }
                            Text(label)
                                .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                                .foregroundStyle(isBackground ? ZirmetoTheme.ink3 : ZirmetoTheme.ink)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 7)
                                .fill(isSelected ? ZirmetoTheme.neutralPillFill : .clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7)
                                .stroke(isSelected ? ZirmetoTheme.lineSoft : .clear, lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(edit.working)
                    .accessibilityIdentifier("speaker-tab-" + speaker.id)
                    .accessibilityLabel(label)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(.bottom, 10)
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(ZirmetoTheme.lineSoft).frame(height: 0.5)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("speaker-editor-row")
    }
    private func header(_ speaker:MeetingSpeaker)->some View {
        HStack(spacing:12) {
            VStack(alignment:.leading,spacing:4) {
                Text(speaker.displayName).font(.system(size:18,weight:.semibold))
                    .foregroundStyle(ZirmetoTheme.ink).lineLimit(2)
                    .accessibilityAddTraits(.isHeader)
                if edit.speakerPreparing {ProgressView().controlSize(.small)}
                else {
                    let talkDuration = edit.speakerTalkTime < 1000
                        ? UXText.mac("speakers.underSecond")
                        : LibraryFormat.talkTime(edit.speakerTalkTime,locale:UXText.locale,language:UXText.language)
                    Text(UXText.text("speakers.talkTime",["talkTime":talkDuration]))
                        .foregroundStyle(ZirmetoTheme.ink2)
                }
            }
            Spacer()
            sampleButton
        }
    }
    private var sampleButton:some View {
        SpeakerActionButton(control:.sample,
                            title:UXText.text(detail?.speakerSample.active == true ? "common.stop" : "speakers.playSample"),
                            enabled:!edit.working && detail?.canPlay == true && edit.speakerSampleRange != nil,
                            symbol:detail?.speakerSample.active == true ? "stop.fill" : "play.fill") {
            guard let detail else {return}
            if detail.speakerSample.active {detail.speakerSample.cancel()}
            else if let range=edit.speakerSampleRange {detail.playSpeakerSample(range)}
        }.frame(width:30,height:30)
            .background(ZirmetoTheme.neutralPillFill,in:Circle())
    }
    private func excerpt(_ quote:String)->some View {
        HStack(spacing:12) {
            RoundedRectangle(cornerRadius:2).fill(ZirmetoTokens.line).frame(width:3)
            Text(UXText.text("common.quote",["quote":quote])).foregroundStyle(ZirmetoTheme.ink2).lineLimit(3)
                .frame(maxWidth:.infinity,alignment:.leading)
        }.fixedSize(horizontal:false,vertical:true).accessibilityIdentifier("speaker-quote")
    }
    private var nameEntry:some View {
        VStack(alignment:.leading,spacing:7) {
            Text(UXText.text("speakers.nameLabel")).fontWeight(.semibold)
                .foregroundStyle(edit.isBackgroundVoice ? ZirmetoTheme.ink3 : ZirmetoTheme.ink)
            SpeakerNameField(text:edit.isBackgroundVoice ? .constant("") : $edit.name,
                             placeholder:edit.isBackgroundVoice ? UXText.text("speakers.backgroundVoice.namePlaceholder") : "",
                             enabled:!edit.working && !edit.isBackgroundVoice,
                             focusChanged:{nameFocused=$0},submit:{if edit.canApply {edit.apply()}})
                .frame(maxWidth:.infinity).padding(10)
                .background(ZirmetoTheme.field,in:RoundedRectangle(cornerRadius:6))
                .overlay(RoundedRectangle(cornerRadius:6).stroke(nameFocused && !edit.isBackgroundVoice ? ZirmetoTheme.ink : ZirmetoTheme.cardStroke,lineWidth:1))
                .opacity(edit.isBackgroundVoice ? 0.65 : 1)
        }
    }
    private var backgroundVoice:some View {
        HStack(alignment:.top,spacing:12) {
            VStack(alignment:.leading,spacing:5) {
                Text(UXText.text("speakers.backgroundVoice"))
                Text(UXText.text("speakers.backgroundVoice.description"))
                    .accessibilityIdentifier("speaker-background-description")
                    .font(.system(size:12)).foregroundStyle(ZirmetoTheme.ink2)
                    .fixedSize(horizontal:false,vertical:true)
            }
            Spacer(minLength:0)
            SpeakerBackgroundSwitch(isOn:$edit.isBackgroundVoice)
                .fixedSize()
                .inkSwitch(isOn: edit.isBackgroundVoice)
                .disabled(edit.working)
                .frame(width:38,height:22)
                .accessibilityIdentifier("speaker-background-voice")
        }.padding(14).background(ZirmetoTheme.field,in:RoundedRectangle(cornerRadius:10))
            .overlay(RoundedRectangle(cornerRadius:10).stroke(ZirmetoTheme.cardStroke,lineWidth:1))
    }
    private var savedVoices:some View {
        VStack(alignment:.leading,spacing:8) {
            Text(UXText.text("common.savedVoices")).fontWeight(.semibold)
            ScrollView {
                VStack(alignment:.leading,spacing:8) {
                    ForEach(edit.voiceCandidates) { candidate in
                        HStack {
                            SpeakerActionButton(control:.voice(candidate.id),title:candidate.voice.name,enabled:!edit.working && !edit.isBackgroundVoice) {
                                edit.name=candidate.voice.name;edit.savedVoiceID=candidate.id
                            }
                            Spacer()
                            if candidate.id == edit.voiceCandidates.first?.id, (candidate.score ?? 0) >= 0.5 {
                                Text(UXText.text("speakers.savedVoices.likely")).font(.system(size:11))
                                    .padding(.horizontal,6).background(ZirmetoTheme.neutralPillFill,in:RoundedRectangle(cornerRadius:5))
                            }
                        }
                    }
                }.frame(maxWidth:.infinity,alignment:.leading)
            }.frame(maxHeight:100)
            Text(UXText.text("speakers.savedVoices.closestFirst")).font(.system(size:11)).foregroundStyle(ZirmetoTheme.ink2)
            if !edit.isBackgroundVoice,
               let duplicate=VoiceSelection.matchingName(edit.name,voices:SavedVoicesController.shared.voices).first,
               edit.savedVoiceID == nil {
                Text(UXText.text("speakers.duplicate.notice",["name":duplicate.name]))
                HStack {
                    SpeakerActionButton(control:.samePerson,title:UXText.text("speakers.duplicate.samePerson"),enabled:!edit.working) { edit.savedVoiceID=duplicate.id }
                    SpeakerActionButton(control:.someoneElse,title:UXText.text("speakers.duplicate.someoneElse"),enabled:!edit.working) { edit.savedVoiceID=nil }
                }
            }
        }.padding(12).background(ZirmetoTheme.field,in:RoundedRectangle(cornerRadius:10))
            .overlay(RoundedRectangle(cornerRadius:10).stroke(ZirmetoTheme.cardStroke,lineWidth:1))
            .opacity(edit.isBackgroundVoice ? 0.45 : 1)
            .disabled(edit.isBackgroundVoice)
    }
    private var rememberVoice:some View {
        let canUseRemember = edit.canChangeRememberVoice
        return VStack(alignment:.leading,spacing:8) {
            HStack(alignment:.top,spacing:12) {
                VStack(alignment:.leading,spacing:5) {
                    Text(UXText.text("speakers.rememberVoice.title"))
                        .foregroundStyle(canUseRemember ? ZirmetoTheme.ink : ZirmetoTheme.ink3)
                    Text(UXText.text(edit.voiceEnrollment == nil ? "speakers.rememberVoice.notPrepared":"savedVoices.privacy.mac"))
                        .accessibilityIdentifier("speaker-remember-explanation")
                        .font(.system(size:12)).foregroundStyle(ZirmetoTheme.ink2)
                        .fixedSize(horizontal:false,vertical:true)
                    if canUseRemember {
                        Text(UXText.mac("speakers.rememberVoice.thisRecordingOnly"))
                            .accessibilityIdentifier("speaker-remember-this-recording-only")
                            .font(.system(size:11.5)).foregroundStyle(ZirmetoTheme.ink3)
                            .fixedSize(horizontal:false,vertical:true)
                    }
                }
                Spacer(minLength:0)
                SpeakerRememberSwitch(
                    isOn: Binding(get: { canUseRemember ? edit.rememberVoice : false }, set: { if canUseRemember { edit.rememberVoice = $0 } })
                )
                    .fixedSize()
                    .inkSwitch(isOn: canUseRemember && edit.rememberVoice)
                    .frame(width:38,height:22)
                    .disabled(!canUseRemember)
                    .accessibilityIdentifier("speaker-remember-voice")
            }
        }.padding(14).background(ZirmetoTheme.field,in:RoundedRectangle(cornerRadius:10))
                .overlay(RoundedRectangle(cornerRadius:10).stroke(ZirmetoTheme.cardStroke,lineWidth:1))
    }
    private var failure:some View {
        HStack(spacing:10) {
            Text(UXText.text("speakers.changeFailed")).foregroundStyle(ZirmetoTheme.error)
                .fixedSize(horizontal:false,vertical:true).accessibilityIdentifier("speaker-change-error")
            SpeakerActionButton(control:.retry,title:UXText.text("common.tryAgain"),enabled:edit.canRetrySpeakerEdit) {edit.retrySpeakerEdit()}.fixedSize()
        }.padding(12).background(ZirmetoTheme.errorTint,in:RoundedRectangle(cornerRadius:7))
    }
    private func footer(_ meeting:LibraryMeeting,_ speaker:MeetingSpeaker)->some View {
        HStack {
            SpeakerMergeMenu(speakers:meeting.speakers.filter {$0.id != speaker.id},
                             enabled:!edit.working && !edit.isBackgroundVoice && edit.canMergeSpeakers(meeting) && meeting.speakers.count>1,
                             merge:{edit.mergeSpeaker(into:$0)})
                .fixedSize()
            Spacer(minLength:0)
            if edit.working {ProgressView().controlSize(.small)}
            SpeakerActionButton(control:.cancel,title:UXText.text("common.cancel"),enabled:!edit.working,key:"\u{1b}") {edit.cancel()}.fixedSize()
            SpeakerActionButton(control:.save,title:UXText.text("speakers.saveName"),enabled:edit.canApply,key:"\r") {edit.apply()}.fixedSize()
        }
    }

}
/// D112 (L-86): post-Save summary toast with Undo, reusing the inverse toast card style.
struct SpeakerEditToastView: View {
    @State private var edit = MeetingRenameCoordinator.shared
    var body: some View {
        if let toast = edit.speakerEditToast, edit.presentation == nil {
            HStack(spacing: 12) {
                Text(toast.message)
                    .lineLimit(2)
                    .accessibilityIdentifier("speaker-edit-toast-message")
                Button(UXText.text("common.undo")) { edit.undoLastSpeakerEdit() }
                    .disabled(edit.working || !edit.canEditSpeakers(toast.meeting))
                    .accessibilityIdentifier("speaker-edit-toast-undo")
                Button { edit.dismissToast() } label: { Image(systemName: "xmark") }
                    .accessibilityLabel(UXText.text("common.close"))
                    .accessibilityIdentifier("speaker-edit-toast-close")
            }
            .font(.system(size: 13))
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .foregroundStyle(ZirmetoTheme.toastUsesInverse ? ZirmetoTheme.onInverse : ZirmetoTheme.ink)
            .buttonStyle(ToastButtonStyle(warning: false))
            .background {
                if ZirmetoTheme.toastUsesInverse {
                    RoundedRectangle(cornerRadius: 8).fill(ZirmetoTheme.inverse)
                        .shadow(color: ZirmetoTheme.shadow, radius: 6, y: 2)
                } else {
                    RoundedRectangle(cornerRadius: 8).fill(.regularMaterial)
                }
            }
            .tint(ZirmetoTheme.toastUsesInverse ? ZirmetoTheme.inverseAccent : nil)
            .padding()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("speaker-edit-toast")
        }
    }
}
struct SpeakerEditFailureNotice:View {
    @State private var edit=MeetingRenameCoordinator.shared
    var body:some View {
        if (edit.speakerChangeFailed || edit.voiceChangeFailed) && edit.presentation==nil {
            HStack {
                Text(UXText.text(edit.voiceChangeFailed ? "savedVoices.changeFailed":"speakers.changeFailed"))
                if edit.canRetrySpeakerEdit { Button(UXText.text("common.tryAgain")) {edit.retrySpeakerEdit()}.disabled(!edit.canEditSpeakers(edit.meeting)) }
                Button {edit.dismissSpeakerFailure()} label: {Image(systemName:"xmark")}.accessibilityLabel(UXText.text("common.close"))
            }.font(.system(size:13)).padding(14)
                .foregroundStyle(ZirmetoTheme.toastUsesInverse ? ZirmetoTheme.onInverse : ZirmetoTheme.ink)
                .buttonStyle(ToastButtonStyle(warning: false))
                .background {
                    if ZirmetoTheme.toastUsesInverse {
                        RoundedRectangle(cornerRadius:8).fill(ZirmetoTheme.inverse)
                            .shadow(color:ZirmetoTheme.shadow,radius:6,y:2)
                    } else {
                        RoundedRectangle(cornerRadius:8).fill(.regularMaterial)
                    }
                }
                .tint(ZirmetoTheme.toastUsesInverse ? ZirmetoTheme.inverseAccent : nil)
                .padding()
        }
    }
}

/// SwiftUI's content overlay stops below the native titlebar. Cover that remaining
/// strip in the existing frame view as well, so toolbar and traffic-light clicks
/// cannot pass behind the dialog. Removed as soon as the presentation ends.
@MainActor enum SpeakerEditorChrome {
    private final class ControlReference {
        weak var value:NSControl?
        init(_ value:NSControl) {self.value=value}
    }
    private static var controls:[SpeakerEditorControl:ControlReference]=[:]
    private static var initialFocusPending=false
    private static var voiceIDs:[String]=[]
    static func setVoiceIDs(_ ids:[String]) { voiceIDs=ids }
    static func register(_ control:NSControl,as key:SpeakerEditorControl) {
        controls[key]=ControlReference(control)
        completeInitialFocus()
    }
    static func focusName() {initialFocusPending=true;completeInitialFocus()}
    private static func completeInitialFocus() {
        guard initialFocusPending,let field=controls[.name]?.value,field.isEnabled,
              let window=field.window else {return}
        if window.makeFirstResponder(field) {initialFocusPending=false}
    }
    private static func isFocused(_ control:NSControl,in window:NSWindow)->Bool {
        guard let responder=window.firstResponder else {return false}
        // Editing an NSTextField makes its shared field editor first responder.
        // Resolve that owner before choosing the next native dialog control.
        return responder === control || responder === control.currentEditor()
    }
    static func advanceFocus(reverse:Bool,in window:NSWindow) {
        let order:[SpeakerEditorControl] = [.sample,.name,.background]+voiceIDs.map { .voice($0) }+[.samePerson,.someoneElse,.remember,.merge,.retry,.cancel,.save]
        let available=order.compactMap {controls[$0]?.value}.filter {
            $0.window === window && $0.isEnabled && $0.canBecomeKeyView
        }
        guard !available.isEmpty else {return}
        let index=available.firstIndex {isFocused($0,in:window)} ?? (reverse ? 0 : -1)
        for distance in 1...available.count {
            let next=available[(index+(reverse ? -distance : distance)+available.count)%available.count]
            if window.makeFirstResponder(next) {next.scrollToVisible(next.bounds);return}
        }
    }
    private static let undoGate=SpeakerUndoGate()
    private static let identifier=NSUserInterfaceItemIdentifier("speaker-titlebar-scrim")
    static func dismiss() {controls=[:];voiceIDs=[];initialFocusPending=false;undoGate.reset()}
    #if DEBUG
    static func nativeSelfTest()->[String:Bool] {
        let savedControls=controls,savedPending=initialFocusPending,savedVoiceIDs=voiceIDs
        controls=[:];voiceIDs=[];initialFocusPending=false
        let window=NSWindow(contentRect:NSRect(x:0,y:0,width:760,height:480),styleMask:[.titled],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false
        defer {window.close();controls=savedControls;voiceIDs=savedVoiceIDs;initialFocusPending=savedPending}
        var changes=0
        let history=window.undoManager!
        history.beginUndoGrouping()
        history.registerUndo(withTarget:window) {_ in changes += 1}
        history.endUndoGrouping()
        let gate=SpeakerUndoGate()
        gate.update(window,visible:true)
        gate.undo(nil);gate.redo(nil)
        let blocked=changes == 0 && history.canUndo
        gate.update(window,visible:false)
        history.undo()
        let popup=SpeakerMergeMenu.Popup(frame:NSRect(x:0,y:0,width:120,height:24),pullsDown:true)
        popup.addItem(withTitle:UXText.text("speakers.mergeInto"))
        window.contentView!.addSubview(popup)
        let nativeFocus=window.makeFirstResponder(popup) && window.firstResponder === popup && popup.canBecomeKeyView
        let name=SpeakerNameField.Field(frame:NSRect(x:0,y:40,width:200,height:20))
        name.stringValue="Marta"
        let save=SpeakerActionButton.Button(frame:NSRect(x:220,y:40,width:100,height:24))
        let outside=SpeakerActionButton.Button(frame:NSRect(x:340,y:40,width:100,height:24))
        window.contentView!.addSubview(name);window.contentView!.addSubview(save);window.contentView!.addSubview(outside)
        register(name,as:.name);register(popup,as:.merge);register(save,as:.save)
        name.nextKeyView=outside
        window.makeFirstResponder(name)
        var cycle=isFocused(name,in:window)
        advanceFocus(reverse:false,in:window);cycle=cycle && isFocused(popup,in:window)
        advanceFocus(reverse:false,in:window);cycle=cycle && isFocused(save,in:window)
        advanceFocus(reverse:false,in:window);cycle=cycle && isFocused(name,in:window)
        advanceFocus(reverse:true,in:window);cycle=cycle && isFocused(save,in:window)
        window.makeFirstResponder(name);save.isEnabled=false
        advanceFocus(reverse:true,in:window)
        let skipped=isFocused(popup,in:window)
        window.makeFirstResponder(nil);popup.isEnabled=false
        let savedVoice=SpeakerActionButton.Button(frame:NSRect(x:0,y:80,width:150,height:24))
        let remember=SpeakerRememberSwitch.Switch(frame:NSRect(x:160,y:80,width:40,height:22))
        window.contentView!.addSubview(savedVoice);window.contentView!.addSubview(remember)
        register(savedVoice,as:.voice("fixture"));register(remember,as:.remember);setVoiceIDs(["fixture"])
        name.isEnabled=true
        window.makeFirstResponder(name)
        advanceFocus(reverse:false,in:window)
        let voiceFocus=isFocused(savedVoice,in:window)
        advanceFocus(reverse:false,in:window)
        let rememberFocus=isFocused(remember,in:window)
        advanceFocus(reverse:true,in:window)
        let voiceReturn=isFocused(savedVoice,in:window)
        return ["speakerEnrollmentNativeFocusCycle":voiceFocus && rememberFocus && voiceReturn,
                "speakerModalBlocksLibraryUndo":blocked && changes == 1,
                "speakerMergeHasNativeKeyboardFocus":nativeFocus && !popup.acceptsFirstResponder && !popup.canBecomeKeyView,
                "speakerNativeFocusCycle":cycle,"speakerNativeFocusSkipsDisabled":skipped]
    }
    #endif
    static func update(_ window:NSWindow,visible:Bool) {
        undoGate.update(window,visible:visible)
        guard let frame=window.contentView?.superview else {return}
        let existing=frame.subviews.first {$0.identifier == identifier}
        guard visible else {existing?.removeFromSuperview();return}
        let shade=existing ?? SpeakerTitlebarShade()
        shade.identifier=identifier;shade.wantsLayer=true
        shade.setAccessibilityElement(false)
        let bottom=window.contentLayoutRect.maxY
        shade.frame=NSRect(x:0,y:bottom,width:frame.bounds.width,height:max(0,frame.bounds.maxY-bottom))
        shade.autoresizingMask=[.width,.minYMargin]
        if existing == nil || frame.subviews.last !== shade {frame.addSubview(shade,positioned:.above,relativeTo:nil)}
    }
}

/// Resolve dynamic theme colours whenever the native titlebar changes appearance.
private final class SpeakerTitlebarShade:NSView {
    override func viewDidMoveToWindow() {super.viewDidMoveToWindow();refresh()}
    override func viewDidChangeEffectiveAppearance() {super.viewDidChangeEffectiveAppearance();refresh()}
    override func layout() {
        super.layout()
        guard let window, let superview else { return }
        let bottom=window.contentLayoutRect.maxY
        let expected=NSRect(x:0,y:bottom,width:superview.bounds.width,height:max(0,superview.bounds.maxY-bottom))
        if frame != expected { frame=expected }
    }
    private func refresh() {
        let appearance=window?.contentView?.effectiveAppearance ?? effectiveAppearance
        appearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor=NSColor(ZirmetoTheme.scrim).cgColor
        }
    }
}

/// Keep native Edit menu commands from falling through to Library undo history.
/// Menu validation runs on demand, so text editing keeps its own undo/redo.
@MainActor private final class SpeakerUndoGate:NSObject,NSMenuItemValidation {
    private struct Entry {
        let item:NSMenuItem
        weak var target:AnyObject?
    }
    private var entries:[Entry]=[]
    private weak var window:NSWindow?
    func reset() {
        for entry in entries {entry.item.target=entry.target}
        entries=[];window=nil
    }
    func update(_ window:NSWindow,visible:Bool) {
        guard visible else {reset();return}
        self.window=window
        func install(_ menu:NSMenu) {
            for item in menu.items {
                if let submenu=item.submenu {install(submenu)}
                if ["undo:","redo:"].contains(item.action.map(NSStringFromSelector) ?? ""), item.target !== self {
                    entries.append(Entry(item:item,target:item.target as AnyObject?))
                    item.target=self
                }
            }
        }
        if let menu=NSApp.mainMenu {install(menu)}
    }
    private var editingUndo:UndoManager? {
        guard let window,let editor=window.firstResponder as? NSTextView,editor.isFieldEditor,
              let manager=editor.undoManager,manager !== window.undoManager else {return nil}
        return manager
    }
    func validateMenuItem(_ menuItem:NSMenuItem) -> Bool {
        if menuItem.action == #selector(undo(_:)) {return editingUndo?.canUndo == true}
        return editingUndo?.canRedo == true
    }
    @objc func undo(_ sender:Any?) {editingUndo?.undo()}
    @objc func redo(_ sender:Any?) {editingUndo?.redo()}
}

/// SwiftUI Menu does not acquire an AppKit first responder when focused on Mac.
/// Use the native popup so Tab followed by Space opens the actual merge menu.
private struct SpeakerMergeMenu:NSViewRepresentable {
    let speakers:[MeetingSpeaker]
    let enabled:Bool
    let merge:(String)->Void
    func makeNSView(context:Context)->Popup {
        let button=Popup(frame:.zero,pullsDown:true)
        button.font = .systemFont(ofSize:13)
        button.addItem(withTitle:UXText.text("speakers.mergeInto"))
        button.setAccessibilityIdentifier("speaker-merge-menu")
        SpeakerEditorChrome.register(button,as:.merge)
        return button
    }
    func updateNSView(_ button:Popup,context:Context) {
        button.merge=merge
        SpeakerEditorChrome.register(button,as:.merge)
        let entries=speakers.map {Popup.Entry(id:$0.id,title:$0.displayName)}
        if button.entries != entries || button.numberOfItems == 0 {
            button.entries=entries;button.removeAllItems()
            button.addItem(withTitle:UXText.text("speakers.mergeInto"))
            for entry in entries {
                let item=NSMenuItem(title:entry.title,action:#selector(Popup.choose(_:)),keyEquivalent:"")
                item.representedObject=entry.id;item.target=button
                item.setAccessibilityIdentifier("speaker-merge-into-"+entry.id)
                button.menu?.addItem(item)
            }
            button.sizeToFit()
            button.invalidateIntrinsicContentSize()
        }
        button.isEnabled=enabled && context.environment.isEnabled
    }
    final class Popup:NSPopUpButton {
        struct Entry:Equatable {let id:String;let title:String}
        var entries:[Entry]=[]
        var merge:((String)->Void)?
        override var acceptsFirstResponder:Bool {isEnabled}
        override var canBecomeKeyView:Bool {isEnabled && !isHiddenOrHasHiddenAncestor}
        override func keyDown(with event:NSEvent) {
            if [36,49,76].contains(event.keyCode),event.modifierFlags.intersection([.command,.option,.control,.shift]).isEmpty {
                performClick(nil)
            } else {super.keyDown(with:event)}
        }
        @objc func choose(_ sender:NSMenuItem) {
            if isEnabled,let id=sender.representedObject as? String {merge?(id)}
        }
    }
}


/// Every dialog control participates in this one native responder cycle.
enum SpeakerEditorControl:Hashable {
    case sample,name,background,samePerson,someoneElse,remember,merge,retry,cancel,save
    case voice(String)
    var identifier:String {
        switch self {
        case .sample:return "speaker-play-sample"
        case .name:return "speaker-name-field"
        case .background:return "speaker-background-voice"
        case .voice(let id):return "speaker-saved-voice-"+id
        case .samePerson:return "speaker-same-person"
        case .someoneElse:return "speaker-someone-else"
        case .remember:return "speaker-remember-voice"
        case .merge:return "speaker-merge-menu"
        case .retry:return "speaker-retry"
        case .cancel:return "speaker-cancel"
        case .save:return "speaker-save-name"
        }
    }
}

private struct SpeakerActionButton:NSViewRepresentable {
    let control:SpeakerEditorControl
    let title:String
    let enabled:Bool
    var symbol:String?=nil
    var key:String=""
    let action:()->Void
    func makeNSView(context:Context)->Button {
        let button=Button(frame:.zero)
        button.setButtonType(.momentaryPushIn)
        button.bezelStyle = .rounded
        button.font = .systemFont(ofSize:13)
        button.target=button;button.action=#selector(Button.press(_:))
        button.setAccessibilityIdentifier(control.identifier)
        SpeakerEditorChrome.register(button,as:control)
        return button
    }
    func updateNSView(_ button:Button,context:Context) {
        button.title=title;button.setAccessibilityLabel(title)
        button.invoke=action;button.isEnabled=enabled && context.environment.isEnabled
        if control == .save {
            button.bezelColor = button.isEnabled ? ZirmetoTheme.nsInk : nil
            let tint = button.isEnabled ? ZirmetoTokens.ns.onAccent : ZirmetoTheme.nsInk3
            button.attributedTitle = NSAttributedString(string: title, attributes: [
                .font: NSFont.systemFont(ofSize: 13), .foregroundColor: tint
            ])
        }
        button.keyEquivalent=key;button.keyEquivalentModifierMask=[]
        button.isBordered=symbol == nil
        button.image=symbol.flatMap {NSImage(systemSymbolName:$0,accessibilityDescription:nil)}
        button.imagePosition=symbol == nil ? .noImage : .imageOnly
        SpeakerEditorChrome.register(button,as:control)
    }
    final class Button:NSButton {
        var invoke:(()->Void)?
        override var acceptsFirstResponder:Bool {isEnabled}
        override var canBecomeKeyView:Bool {isEnabled && !isHiddenOrHasHiddenAncestor}
        @objc func press(_ sender:Any?) {if isEnabled {invoke?()}}
        override func keyDown(with event:NSEvent) {
            if [36,49,76].contains(event.keyCode),event.modifierFlags.intersection([.command,.option,.control,.shift]).isEmpty {
                performClick(nil)
            } else {super.keyDown(with:event)}
        }
    }
}

private struct SpeakerNameField:NSViewRepresentable {
    @Binding var text:String
    var placeholder:String = ""
    let enabled:Bool
    let focusChanged:(Bool)->Void
    let submit:()->Void
    func makeCoordinator()->Coordinator {Coordinator(text:$text,focusChanged:focusChanged,submit:submit)}
    func makeNSView(context:Context)->Field {
        let field=Field(frame:.zero)
        field.stringValue=text;field.placeholderString=placeholder.isEmpty ? nil : placeholder
        field.font = .systemFont(ofSize:13)
        field.isBordered=false;field.isBezeled=false;field.drawsBackground=false
        field.focusRingType = .none;field.usesSingleLineMode=true
        field.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        field.setAccessibilityIdentifier(SpeakerEditorControl.name.identifier)
        field.setAccessibilityLabel(UXText.text("speakers.nameLabel"))
        field.delegate=context.coordinator
        SpeakerEditorChrome.register(field,as:.name)
        return field
    }
    func updateNSView(_ field:Field,context:Context) {
        context.coordinator.text=$text
        context.coordinator.focusChanged=focusChanged;context.coordinator.submit=submit
        if field.stringValue != text {field.stringValue=text}
        field.placeholderString=placeholder.isEmpty ? nil : placeholder
        field.isEnabled=enabled && context.environment.isEnabled
        field.textColor=ZirmetoTheme.nsInk
        SpeakerEditorChrome.register(field,as:.name)
    }
    final class Field:NSTextField {
        private let editingUndo=UndoManager()
        override var undoManager:UndoManager? {editingUndo}
        override var acceptsFirstResponder:Bool {isEnabled && isEditable}
        override var canBecomeKeyView:Bool {isEnabled && isEditable && !isHiddenOrHasHiddenAncestor}
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            SpeakerEditorChrome.register(self,as:.name)
        }
    }
    final class Coordinator:NSObject,NSTextFieldDelegate {
        var text:Binding<String>
        var focusChanged:(Bool)->Void
        var submit:()->Void
        init(text:Binding<String>,focusChanged:@escaping(Bool)->Void,submit:@escaping()->Void) {
            self.text=text;self.focusChanged=focusChanged;self.submit=submit;super.init()
        }
        func controlTextDidChange(_ notification:Notification) {
            if let field=notification.object as? NSTextField {text.wrappedValue=field.stringValue}
        }
        func controlTextDidBeginEditing(_ notification:Notification) {focusChanged(true)}
        func controlTextDidEndEditing(_ notification:Notification) {
            controlTextDidChange(notification);focusChanged(false)
        }
        func control(_ control:NSControl,textView:NSTextView,doCommandBy command:Selector)->Bool {
            guard command == NSSelectorFromString("insertNewline:") else {return false}
            submit();return true
        }
    }
}

private struct SpeakerRememberSwitch:NSViewRepresentable {
    @Binding var isOn:Bool
    func makeNSView(context:Context)->Switch {
        let view=Switch(frame:.zero)
        view.target=view;view.action=#selector(Switch.change(_:));view.controlSize = .small
        view.setAccessibilityIdentifier(SpeakerEditorControl.remember.identifier)
        view.setAccessibilityLabel(UXText.text("speakers.rememberVoice.title"))
        SpeakerEditorChrome.register(view,as:.remember)
        return view
    }
    func updateNSView(_ view:Switch,context:Context) {
        view.state=isOn ? .on:.off;view.isEnabled=context.environment.isEnabled
        view.changed={isOn=$0};SpeakerEditorChrome.register(view,as:.remember)
    }
    final class Switch:NSSwitch {
        var changed:((Bool)->Void)?
        override var acceptsFirstResponder:Bool {isEnabled}
        override var canBecomeKeyView:Bool {isEnabled && !isHiddenOrHasHiddenAncestor}
        @objc func change(_ sender:Any?) {if isEnabled {changed?(state == .on)}}
    }
}

private struct SpeakerBackgroundSwitch:NSViewRepresentable {
    @Binding var isOn:Bool
    func makeNSView(context:Context)->SpeakerRememberSwitch.Switch {
        let view=SpeakerRememberSwitch.Switch(frame:.zero)
        view.target=view;view.action=#selector(SpeakerRememberSwitch.Switch.change(_:));view.controlSize = .small
        view.setAccessibilityIdentifier(SpeakerEditorControl.background.identifier)
        view.setAccessibilityLabel(UXText.text("speakers.backgroundVoice"))
        SpeakerEditorChrome.register(view,as:.background)
        return view
    }
    func updateNSView(_ view:SpeakerRememberSwitch.Switch,context:Context) {
        view.state=isOn ? .on:.off;view.isEnabled=context.environment.isEnabled
        view.changed={isOn=$0};SpeakerEditorChrome.register(view,as:.background)
    }
}
