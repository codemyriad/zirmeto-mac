import AppKit
import ZirmetoKit
import ZirmetoLibrary
import Quartz

/// D50: the preview follows the Mac UI language through the shared catalog.
enum PreviewCopy {
    static func text(_ id: String, _ values: [String: String] = [:]) -> String {
        LibraryLocalization.shared.text(id, values, language: .system, locale: .autoupdatingCurrent)
    }
}

/// Quick Look preview: the title, the speakers and the first lines of the transcript.
final class PreviewViewController: NSViewController, QLPreviewingController {
    private let textView = NSTextView()
    private let scrollView = NSScrollView()

    override func loadView() {
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .textBackgroundColor
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 20, height: 18)
        textView.textContainer?.widthTracksTextView = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        scrollView.documentView = textView
        scrollView.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
        view = scrollView
    }

    func preparePreviewOfFile(at url: URL, completionHandler handler: @escaping (Error?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { PreviewText.build(try ZirmetoReader.read(contentsOf: url),fileName:url.lastPathComponent) }
            DispatchQueue.main.async {
                switch result {
                case .success(let text):
                    self.textView.textStorage?.setAttributedString(text)
                    handler(nil)
                case .failure(let error):
                    handler(error)
                }
            }
        }
    }
}

enum PreviewText {
    static let maxTurns = 12

    static func build(_ file: ZirmetoFile, fileName: String) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let title = file.manifest?.meeting.title ?? file.tags?["TITLE"] ?? fileName
        out.append(NSAttributedString(string: title + "\n", attributes: [
            .font: NSFont.systemFont(ofSize: 20, weight: .bold), .foregroundColor: NSColor.labelColor,
        ]))

        var meta: [String] = []
        if let m = file.manifest {
            meta.append(PreviewCopy.text("mac.quicklook.speakerCount", ["n": String(m.speakers.count)]))
            meta.append(formatClock(m.meeting.durationMs))
            meta.append(contentsOf:LibraryFormat(locale:.autoupdatingCurrent,language:.system).quickLookRecordingDate(file))
        } else {
            meta.append(PreviewCopy.text("mac.legacy.noTranscript"))
        }
        let p = NSMutableParagraphStyle()
        p.paragraphSpacing = 14
        out.append(NSAttributedString(string: meta.filter { !$0.isEmpty }.joined(separator: " · ") + "\n", attributes: [
            .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: p,
        ]))

        guard let m = file.manifest, let t = file.defaultTranscript?.load.transcript else { return out }
        if !m.speakers.isEmpty {
            out.append(NSAttributedString(string: m.speakers.map(\.label).joined(separator: ", ") + "\n", attributes: [
                .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: p,
            ]))
        }
        let timeline = Timeline(t.items,endsBoundedByAudio:m.wordEndsBoundedByAudio)
        let body = NSMutableParagraphStyle()
        body.paragraphSpacing = 10
        body.lineHeightMultiple = 1.2
        for turn in timeline.turns.prefix(maxTurns) {
            // D53.3: an unnamed speaker is written in the UI language.
            let label = m.speaker(turn.speaker)?.label ?? PreviewCopy.text("common.speaker.unnamed", ["n": String(m.speakers.count + 1)])
            out.append(NSAttributedString(string: turn.continuation ? "" : "\(label)  ", attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.labelColor, .paragraphStyle: body,
            ]))
            let others = turn.over.map { m.speaker($0)?.label ?? $0 }
            let over = others.isEmpty ? "" : " " + PreviewCopy.text("meeting.turn.over",["names":LibraryFormat(locale:.autoupdatingCurrent,language:.system).list(others)])
            out.append(NSAttributedString(string: formatClock(turn.startMs) + over + "\n", attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: body,
            ]))
            let names = Dictionary(uniqueKeysWithValues:m.speakers.map { ($0.id,$0.label) })
            let words = timeline.text(turn,names:names,aside:{ PreviewCopy.text("meeting.turn.aside",["name":$0,"text":$1]) })
            out.append(NSAttributedString(string: words + "\n", attributes: [
                .font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor, .paragraphStyle: body,
            ]))
        }
        if timeline.turns.count > maxTurns {
            out.append(NSAttributedString(string: PreviewCopy.text("mac.quicklook.openForMore"), attributes: [
                .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.tertiaryLabelColor,
            ]))
        }
        return out
    }
}
