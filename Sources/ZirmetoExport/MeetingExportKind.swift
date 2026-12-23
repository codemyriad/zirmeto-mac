// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ZirmetoLibrary

public enum MeetingExportKind: String, Sendable, CaseIterable {
    case zirmeto, markdown, plainText, srt, vtt, originalAudio

    public var catalogName: String { self == .zirmeto ? "cassiniFile" : rawValue }
    public func suffix(for meeting: LibraryMeeting) -> String {
        switch self {
        case .zirmeto: "opus"
        case .markdown: "md"
        case .plainText: "txt"
        case .srt: "srt"
        case .vtt: "vtt"
        case .originalAudio: meeting.audioFiles.first?.pathExtension ?? "opus"
        }
    }
    public static func primary(for meeting: LibraryMeeting) -> [Self] {
        let audio: Self = meeting.state.origin == .received && !meeting.hasZirmetoFile && meeting.state.transcript != .done && meeting.userStartedAt == nil ? .originalAudio : .zirmeto
        return meeting.state.transcript == .done ? [audio, .markdown] : [audio]
    }
    public static func more(for meeting: LibraryMeeting) -> [Self] {
        meeting.state.transcript == .done ? [.plainText, .srt, .vtt] : []
    }
}
