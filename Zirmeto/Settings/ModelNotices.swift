// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ZirmetoModels

/// Keep the native localized About panel, with readable project credits and
/// links to the complete locally bundled licences and attribution notices.
@MainActor enum ModelNotices {
    static func configureMenu() {
        guard let item = NSApp.mainMenu?.items.first?.submenu?.items.first(where:{ $0.action == #selector(NSApplication.orderFrontStandardAboutPanel(_:)) }) else { return }
        item.target = Action.shared; item.action = #selector(Action.show(_:))
    }
    static var files: [URL] {
        let paths = [("Zstandard-LICENSE","txt","Licenses"),
                     ("Silero-LICENSE",nil,"Whistle"),
                     ("ONNXRuntime-LICENSE",nil,"Whistle"),("ONNXRuntime-ThirdPartyNotices","txt","Whistle"),
                     ("Sherpa-LICENSE",nil,"Parakeet"),("ONNXRuntime-LICENSE",nil,"Parakeet"),
                     ("ONNXRuntime-ThirdPartyNotices","txt","Parakeet"),
                     ("Transcribe-LICENSE",nil,"Cohere"),("Transcribe-ThirdPartyNotices","md","Cohere")]
        return paths.compactMap { Bundle.main.url(forResource:$0.0,withExtension:$0.1,subdirectory:$0.2) }

    }
    static var credits: NSAttributedString { credits(appData:SpeechModelController.appData) }
    nonisolated static func credits(appData: URL) -> NSAttributedString {
        let text = NSMutableAttributedString()
        // Project and licence names are proper names. Never expose packaging
        // paths as credits in the standard About panel.
        let projects: [(String,String,String?,String?)] = [
            (UXText.text("app.name") + " · GPL-3.0-or-later","COPYING",nil,nil),
            ("transcribe.cpp · MIT","Transcribe-LICENSE",nil,"Cohere"),
            ("Silero VAD · MIT","Silero-LICENSE",nil,"Whistle"),
            ("ONNX Runtime · MIT","ONNXRuntime-ThirdPartyNotices","txt","Whistle"),
            ("sherpa-onnx · Apache-2.0","Sherpa-LICENSE",nil,"Parakeet"),
            ("Zstandard · BSD-3-Clause","Zstandard-LICENSE","txt","Licenses"),
            ("Sparkle · MIT","Sparkle-LICENSE","txt","Licenses")
        ]
        for (name,resource,extensionName,folder) in projects {
            guard let file = Bundle.main.url(forResource:resource,withExtension:extensionName,subdirectory:folder) else { continue }
            text.append(NSAttributedString(string:name,attributes:[.link:file,.font:NSFont.systemFont(ofSize:12)]))
            text.append(NSAttributedString(string:"\n"))
        }
        // Each installed revision carries dist's full NOTICE. The download
        // link is conditional; bundled Whistle is not a downloaded model.
        let notices = ModelStorage.notices(in:appData)
        if let notice = notices.max(by:{
            ((try? $0.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate) ?? .distantPast) <
            ((try? $1.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }) {
            text.append(NSAttributedString(string:UXText.text("about.modelNotices"),attributes:[.link:notice,.font:NSFont.systemFont(ofSize:12)]))
            text.append(NSAttributedString(string:"\n"))
        }
        return text
    }
    @MainActor private final class Action: NSObject {
        static let shared = Action()
        @objc func show(_ sender: Any?) {
            AboutPanel.show()
        }
    }
    #if DEBUG
    static var menuConfigured: Bool {
        NSApp.mainMenu?.items.first?.submenu?.items.contains { $0.action == #selector(Action.show(_:)) } == true
    }
    #endif
}
