// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ZirmetoLibrary
import ZirmetoSummary
import SwiftUI

/// Native SwiftUI Summary card embedded in `MeetingView` with Summarize, Regenerate,
/// Copy Summary, Cancel, progress state, and unavailable/download prompts.
struct MeetingSummarySection: View {
    @Bindable var model: MeetingDetailModel
    @State private var controller = MeetingSummaryController.shared
    @State private var modelController = LocalLLMModelController.shared
    @State private var expanded = true
    @State private var copied = false

    private var meeting: LibraryMeeting { model.meeting }
    private var phase: MeetingSummaryPhase { controller.phase(for: meeting) }
    private var canGenerate: Bool {
        !model.isFrozen
            && model.fileURL == nil
            && meeting.canGenerateSummary
            && modelController.hasApprovedSummaryPinForSelectedTier
    }

    private var shouldDisplay: Bool {
        if model.isFrozen || !canGenerate {
            return meeting.summaryMarkdown != nil
        }
        return meeting.state.lifecycle == .saved && (meeting.state.transcript == .done || meeting.summaryMarkdown != nil)
    }

    var body: some View {
        if shouldDisplay {
            VStack(alignment: .leading, spacing: 0) {
                headerRow
                if expanded {
                    Rectangle().fill(ZirmetoTheme.lineSoft).frame(height: 1)
                    bodyContent
                        .padding(14)
                }
            }
            .background(ZirmetoTheme.surface, in: RoundedRectangle(cornerRadius: 10))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(ZirmetoTheme.lineSoft, lineWidth: 1))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("meeting-summary-section")
            .task {
                if !modelController.ready {
                    await modelController.refresh()
                }
            }
        }
    }

    private var headerRow: some View {
        HStack(spacing: 8) {
            Button {
                expanded.toggle()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(ZirmetoTheme.ink2)
                        .accessibilityHidden(true)
                    Text(UXText.mac("summary.heading"))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(ZirmetoTheme.ink)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(ZirmetoTheme.ink3)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("meeting-summary-toggle")

            Spacer(minLength: 8)
            headerControls
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var headerControls: some View {
        switch phase {
        case .generatingInstantTitle, .summarizing, .refiningTitle:
            Button(UXText.text("common.cancel")) {
                controller.cancel(meetingID: meeting.id, restoreExisting: meeting)
            }
            .buttonStyle(.borderless)
            .font(.system(size: 12))
            .accessibilityIdentifier("meeting-summary-cancel")

        case .ready(let summary):
            HStack(spacing: 10) {
                Button(copied ? UXText.mac("summary.copied") : UXText.mac("summary.copy")) {
                    copySummary(summary.markdown)
                }
                .buttonStyle(.borderless)
                .font(.system(size: 12))
                .foregroundStyle(ZirmetoTheme.ink2)
                .accessibilityIdentifier("meeting-summary-copy")

                if canGenerate && modelController.activeInstalledModel != nil {
                    Button(UXText.mac("summary.regenerate")) {
                        controller.summarize(meeting: meeting, regenerate: true)
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 12))
                    .foregroundStyle(ZirmetoTheme.accentInk)
                    .accessibilityIdentifier("meeting-summary-regenerate")
                }
            }

        default:
            if canGenerate && modelController.activeInstalledModel != nil {
                Button(UXText.mac("summary.summarize")) {
                    controller.summarize(meeting: meeting, regenerate: meeting.summaryRecord != nil || meeting.summaryMarkdown != nil)
                }
                .buttonStyle(.borderless)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(ZirmetoTheme.accentInk)
                .accessibilityIdentifier("meeting-summary-summarize")
            }
        }
    }

    @ViewBuilder
    private var bodyContent: some View {
        switch phase {
        case .generatingInstantTitle:
            progressRow(UXText.mac("summary.status.instantTitle"))
        case .summarizing:
            progressRow(UXText.mac("summary.status.summarizing"))
        case .refiningTitle:
            progressRow(UXText.mac("summary.status.refiningTitle"))
        case .ready(let summary):
            VStack(alignment: .leading, spacing: 10) {
                SummaryView(markdown: summary.markdown, meeting: model).content
                if !summary.modelId.isEmpty && summary.modelId != "portable" {
                    Text("\(summary.modelId) · \(summary.promptVersion)")
                        .font(.system(size: 11))
                        .foregroundStyle(ZirmetoTheme.ink3)
                        .accessibilityIdentifier("meeting-summary-meta")
                }
            }
        case .pausedByResources:
            Text(UXText.mac("summary.paused"))
                .font(.system(size: 12))
                .foregroundStyle(ZirmetoTheme.warnInk)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("meeting-summary-paused")
        case .modelUnavailable:
            if canGenerate {
                unavailablePrompt
            }
        case .failed(let reason):
            VStack(alignment: .leading, spacing: 8) {
                Text(reason)
                    .font(.system(size: 12))
                    .foregroundStyle(ZirmetoTheme.warnInk)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("meeting-summary-error")
                if canGenerate {
                    Button(UXText.text("common.tryAgain")) {
                        controller.summarize(meeting: meeting, regenerate: true)
                    }
                    .buttonStyle(PageSecondaryButtonStyle())
                    .accessibilityIdentifier("meeting-summary-retry")
                }
            }
        case .idle, .cancelled:
            if !canGenerate {
                EmptyView()
            } else if modelController.activeInstalledModel == nil {
                unavailablePrompt
            } else {
                HStack(alignment: .center, spacing: 12) {
                    Text(UXText.mac("summary.emptyPrompt"))
                        .font(.system(size: 12.5))
                        .foregroundStyle(ZirmetoTheme.secondaryInk)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button(UXText.mac("summary.summarize")) {
                        controller.summarize(meeting: meeting, regenerate: meeting.summaryRecord != nil || meeting.summaryMarkdown != nil)
                    }
                    .buttonStyle(PageSecondaryButtonStyle())
                    .disabled(meeting.transcriptItems.isEmpty)
                    .accessibilityIdentifier("meeting-summary-start")
                }
            }
        }
    }

    private func progressRow(_ status: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(status)
                .font(.system(size: 12.5))
                .foregroundStyle(ZirmetoTheme.secondaryInk)
            Spacer()
        }
        .accessibilityIdentifier("meeting-summary-progress")
    }

    private var unavailablePrompt: some View {
        HStack(alignment: .center, spacing: 12) {
            Text(UXText.mac("summary.unavailable.prompt"))
                .font(.system(size: 12.5))
                .foregroundStyle(ZirmetoTheme.secondaryInk)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("meeting-summary-unavailable")
            Button(UXText.mac("summary.unavailable.openSettings")) {
                SettingsNavigation.shared.tab = .transcription
                SettingsNavigation.shared.open?()
            }
            .buttonStyle(PageSecondaryButtonStyle())
            .accessibilityIdentifier("meeting-summary-open-settings")
        }
    }

    private func copySummary(_ markdown: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(markdown, forType: .string)
        copied = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }
}
