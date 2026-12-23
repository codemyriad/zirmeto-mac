// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ZirmetoLibrary
import Foundation

/// An aggregate for global controls; each Recording page still addresses only
/// its own owner. The older controller is retained for existing private fixtures.
@MainActor enum RecordingOverview {
    static var active: Bool { RecordingController.shared.isRecording || CaptureCollection.shared.isRecording }
    static var starting: Bool { RecordingController.shared.isStarting || CaptureCollection.shared.starting }
    static var saving: Bool { RecordingController.shared.isSaving || CaptureCollection.shared.isSaving }
    static var recordCommandTitle: String { UXText.text(active ? "common.stop" : saving ? "states.badge.saving" : "common.record") }
    static var microphoneSilent: Bool {
        if let first = CaptureCollection.shared.first, !RecordingController.shared.isRecording || first.elapsedMs > RecordingController.shared.elapsedMs { return first.microphoneSilent }
        return RecordingController.shared.microphoneSilent
    }
    static var canStart: Bool { !active && !starting && !saving && !LibraryMoveCoordinator.shared.busy && RecordingController.shared.canStart }
    static var elapsedMs: Int64 {
        max(RecordingController.shared.isRecording ? RecordingController.shared.elapsedMs : 0,CaptureCollection.shared.first?.elapsedMs ?? 0)
    }
    static var startedAt: Date? {
        let native = RecordingController.shared.isRecording ? RecordingController.shared.startedAt : nil
        let browser = CaptureCollection.shared.first.map { Date().addingTimeInterval(-Double($0.elapsedMs)/1000) }
        return [native,browser].compactMap { $0 }.min()
    }
    static var directory: URL? {
        let native = RecordingController.shared
        if native.isRecording, native.elapsedMs >= (CaptureCollection.shared.first?.elapsedMs ?? 0) { return native.directory }
        return CaptureCollection.shared.first?.presentation.directory ?? native.directory
    }
    static func displayTitle(_ title: String) -> String {
        title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? UXText.text("library.untitled") : title
    }
    static var title: String {
        if let browser = CaptureCollection.shared.first, !RecordingController.shared.isRecording || browser.elapsedMs > RecordingController.shared.elapsedMs { return browser.displayTitle }
        return displayTitle(RecordingController.shared.title)
    }
    static var levels: [String:Float] {
        if let first = CaptureCollection.shared.first, !RecordingController.shared.isRecording || first.elapsedMs > RecordingController.shared.elapsedMs {
            return ["microphone":first.levels[.me,default:0],"output":first.levels[.others,default:0]]
        }
        return RecordingController.shared.levels
    }
    static var spectrogram: RecordingSpectrogram? {
        if let first = CaptureCollection.shared.first, !RecordingController.shared.isRecording || first.elapsedMs > RecordingController.shared.elapsedMs { return first.spectrogram }
        return RecordingController.shared.spectrogram
    }
    static var diskLine: String? {
        if CaptureCollection.shared.diskStopped { return UXText.text("errors.diskStopped.line") }
        if !CaptureCollection.shared.captures.isEmpty {
            return CaptureCollection.shared.captures.values.compactMap(\.diskMinutes).min().map { UXText.text("errors.diskLow.line",["n":String($0)]) }
        }
        return RecordingController.shared.diskLine
    }
    // The Library already has the persistent Stop banner above its content.
    static var libraryDiskLine: String? { CaptureCollection.shared.diskStopped ? nil : diskLine }
    static func stop() { RecordingController.shared.stop(); CaptureCollection.shared.stopAll() }
    static func markMoment() {
        guard active, let folder = directory else { return }
        let atMs = max(0, elapsedMs)
        Task {
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try MeetingMoments.mark(atMs: atMs, in: folder)
                }.value
                if result.added {
                    LibraryStore.shared.refresh(affected: folder)
                    let position = LibraryFormat.compactPosition(atMs, durationMs: nil, locale: UXText.locale)
                    let message = UXText.text("moments.markedAt.a11y", ["position": position])
                    NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
                        .announcement: message,
                        .priority: NSAccessibilityPriorityLevel.high.rawValue,
                    ])
                }
            } catch {
                NSApp.presentError(error)
            }
        }
    }
    static func stopAndWait() async {
        stop(); await RecordingController.shared.finishTask?.value
        await CaptureCollection.shared.stopAndWait()
    }
}
