// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Writable copies for hosted UI tests, never the sealed app resources or a
/// user's Library. Production and ordinary screenshot launches cannot enable it.
enum MeetingRenameFixture {
    static var enabled: Bool {
        #if DEBUG
        id != nil
        #else
        false
        #endif
    }
    #if DEBUG
    static var id: UUID? {
        let env = ProcessInfo.processInfo.environment
        guard env["ZIRMETO_HOSTED_SCREENSHOTS"] == "1", CommandLine.arguments.contains("--fixture-library-rename"),
              let value = LibraryLaunchContext.argument("-ZirmetoRenameID") else { return nil }
        return UUID(uuidString:value)
    }
    static let root: URL? = {
        guard let id else { return nil }
        let name = LibraryLaunchContext.argument("-ZirmetoFixture").map { URL(fileURLWithPath:$0).lastPathComponent } ?? "main"
        guard ["main","received-only"].contains(name) else { return nil }
        let source = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/Fixtures/Library/" + name + "/root")
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent("ZirmetoRenameFixture-" + id.uuidString,isDirectory:true)
        let root = parent.appendingPathComponent("root",isDirectory:true)
        do {
            try FileManager.default.createDirectory(at:parent,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            if !FileManager.default.fileExists(atPath:root.path) { try FileManager.default.copyItem(at:source,to:root) }
            if CommandLine.arguments.contains("--fixture-library-no-words") {
                // This meeting in the sealed main vector is complete. Only this
                // private writable copy becomes an untranscribed recording.
                let meeting = root.appendingPathComponent("Recording-a0000000-0000-4000-8000-000000000008")
                let metadata = meeting.appendingPathComponent("meeting.json")
                guard var value = try JSONSerialization.jsonObject(with:Data(contentsOf:metadata)) as? [String:Any] else { return nil }
                value["transcript"] = ["status":"none"]
                value["etaMinutes"] = NSNull(); value["error"] = NSNull()
                try JSONSerialization.data(withJSONObject:value,options:[.sortedKeys]).write(to:metadata,options:.atomic)
                let sidecar = meeting.appendingPathComponent("transcript.json")
                if FileManager.default.fileExists(atPath:sidecar.path) { try FileManager.default.removeItem(at:sidecar) }
            }
            if CommandLine.arguments.contains("--fixture-library-many-sources") {
                // A large call for Recording details: more source rows than the sheet can show at once.
                let metadata = root.appendingPathComponent("Recording-a0000000-0000-4000-8000-000000000001/meeting.json")
                guard var value = try JSONSerialization.jsonObject(with:Data(contentsOf:metadata)) as? [String:Any] else { return nil }
                let sources: [[String:Any]] = (1...40).map {
                    ["sourceTrackId":"guest-\($0)","kind":"remote","label":"Guest \($0)","captureOutcome":"captured","audioMs":60000 * $0,"trackIds":[String]()]
                }
                value["recordingDetails"] = ["captureRecord":["version":1,"sources":sources],"end":["reason":"callEnded","atMs":2_400_000]]
                try JSONSerialization.data(withJSONObject:value,options:[.sortedKeys]).write(to:metadata,options:.atomic)
            }
            return root
        } catch { return nil }
    }()
    #endif
}
