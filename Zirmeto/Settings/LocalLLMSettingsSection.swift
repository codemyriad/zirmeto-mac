// SPDX-License-Identifier: GPL-3.0-or-later
import ZirmetoLibrary
import ZirmetoSummary
import SwiftUI

struct LocalLLMSettingsSection: View {
    @State private var controller = LocalLLMModelController.shared

    private var sortedTiers: [LocalLLMTier] {
        (controller.catalog?.tiers ?? []).sorted { $0.rank < $1.rank }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(UXText.mac("summary.settings.heading")).fontWeight(.semibold)
                Text(UXText.mac("summary.settings.subtitle"))
                    .font(.system(size: 12))
                    .foregroundStyle(ZirmetoTheme.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 10)

            VStack(alignment: .leading, spacing: 0) {
                tierPickerRow
                Divider().padding(.horizontal, 10)
                activeTierRow
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ZirmetoTheme.surface, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(ZirmetoTheme.lineSoft, lineWidth: 1))
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings-local-llm-section")
        .task {
            await controller.refresh()
        }
    }

    private var tierPickerRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 10) {
                Text(UXText.mac("summary.settings.tierLabel"))
                Spacer()
                Picker(
                    UXText.mac("summary.settings.tierLabel"),
                    selection: Binding<String>(
                        get: { controller.overrideTierID ?? "auto" },
                        set: { controller.overrideTierID = ($0 == "auto") ? nil : $0 }
                    )
                ) {
                    Text(UXText.mac("summary.settings.tierAuto")).tag("auto")
                    ForEach(sortedTiers, id: \.id) { tier in
                        Text(tier.label).tag(tier.id)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 320)
                .disabled(controller.busy)
                .accessibilityIdentifier("settings-local-llm-tier-picker")
            }

            if controller.selection?.memoryWarning == true {
                Text(UXText.mac("summary.settings.memoryWarning"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(ZirmetoTheme.warnInk)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings-local-llm-memory-warning")
            }
        }
        .padding(10)
        .frame(minHeight: 40, alignment: .leading)
    }

    private var activeTierRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    if let selection = controller.selection {
                        Text(selection.recommendedModel ?? selection.label)
                            .fontWeight(.semibold)
                        Text(selection.label)
                            .font(.system(size: 11.5))
                            .foregroundStyle(ZirmetoTheme.ink2)
                            .fixedSize(horizontal: false, vertical: true)

                        if let progress = controller.progress {
                            ProgressView(value: progress)
                                .accessibilityIdentifier("settings-local-llm-progress")
                            Text(UXText.text("models.status.downloading", ["percent": String(Int(progress * 100))]))
                                .font(.system(size: 11))
                                .foregroundStyle(ZirmetoTheme.ink2)
                        } else if let installed = controller.activeInstalledModel ?? controller.installedModelForActiveTier {
                            Text("\(UXText.mac("summary.settings.installed")) · \(LibraryFormat.size(bytes: Int64(installed.bytes)))")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(ZirmetoTheme.success)
                                .accessibilityIdentifier("settings-local-llm-installed")
                        } else {
                            Text(UXText.mac("summary.settings.notInstalled"))
                                .font(.system(size: 11.5))
                                .foregroundStyle(ZirmetoTheme.ink2)
                                .accessibilityIdentifier("settings-local-llm-not-installed")
                        }
                    } else {
                        Text(UXText.mac("summary.settings.notInstalled"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(ZirmetoTheme.ink2)
                    }
                }
                Spacer(minLength: 4)
                if controller.busy {
                    Button(UXText.text("common.cancel")) {
                        controller.cancelOperation()
                    }
                    .accessibilityIdentifier("settings-local-llm-cancel")
                } else if let tierID = controller.activeTierID, controller.installedModelForActiveTier != nil {
                    Button(UXText.text("models.remove")) {
                        controller.removeInstalled(tierID: tierID)
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 12))
                    .foregroundStyle(ZirmetoTheme.ink2)
                    .accessibilityIdentifier("settings-local-llm-remove")
                } else if controller.hasApprovedSummaryPinForSelectedTier {
                    Button(UXText.mac("summary.settings.importGGUF")) {
                        controller.chooseLocalGGUF()
                    }
                    .accessibilityIdentifier("settings-local-llm-import")
                }
            }

            if let error = controller.errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(ZirmetoTheme.warnInk)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings-local-llm-error")
            }
        }
        .padding(10)
        .frame(minHeight: 40, alignment: .leading)
    }
}
