// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import ZirmetoLibrary

struct SemanticModelRow: View {
    @State private var model = SemanticModelController.shared
    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            HStack(alignment:.top,spacing:10) {
                VStack(alignment:.leading,spacing:2) {
                    Text(UXText.text("models.semanticSearch.name")).fontWeight(.semibold)
                    Text(UXText.text("models.semanticSearch.description.short"))
                        .font(.system(size:11.5)).foregroundStyle(ZirmetoTheme.ink2)
                        .fixedSize(horizontal:false,vertical:true)
                    if let progress = model.progress {
                        ProgressView(value:progress).transferProgressBar()
                            .accessibilityLabel(UXText.text("models.downloading.a11y",["model":UXText.text("models.semanticSearch.name")]))
                        Text(UXText.text("models.status.downloading",["percent":String(Int(progress * 100))]))
                            .font(.system(size:11)).foregroundStyle(ZirmetoTheme.ink2)
                    } else if model.installed {
                        Text(UXText.text("models.statusWithSize",["status":UXText.text("models.status.on"),"size":LibraryFormat.size(bytes:model.installedBytes)]))
                            .font(.system(size:11,weight:.semibold)).foregroundStyle(ZirmetoTheme.success)
                    } else if model.downloadBytes > 0 {
                        Text(UXText.text("format.size.download",["size":LibraryFormat.size(bytes:model.downloadBytes)]))
                            .font(.system(size:11)).foregroundStyle(ZirmetoTheme.ink2)
                    }
                }
                Spacer(minLength:4)
                if model.progress != nil {
                    Button(UXText.text("common.cancel")) { model.cancelDownload() }
                        .accessibilityIdentifier("settings-cancel-semantic")
                } else if model.installed {
                    Button(UXText.text("models.remove")) { model.requestRemoval() }
                        .buttonStyle(.borderless).font(.system(size:12)).foregroundStyle(ZirmetoTheme.ink2)
                        .disabled(!model.canRemove).accessibilityIdentifier("settings-remove-semantic")
                } else {
                    Button(UXText.text(model.messageKey == nil ? "models.download" : "common.retry")) { model.download() }
                        .disabled(!model.ready || model.busy || model.downloadBytes == 0)
                        .accessibilityIdentifier("settings-download-semantic")
                }
            }
            if let key = model.messageKey {
                Text(UXText.text(key)).font(.caption).foregroundStyle(ZirmetoTheme.warnInk)
                    .accessibilityIdentifier("settings-semantic-message")
            }
        }
        .accessibilityElement(children:.contain).accessibilityIdentifier("settings-semantic-row")
        .task { await model.refresh() }
        .alert(UXText.text("confirm.removeModel.title",["model":UXText.text("models.semanticSearch.name")]),
               isPresented:$model.confirmingRemoval) {
            Button(UXText.text("confirm.removeModel.primary"),role:.destructive) { model.confirmRemoval() }
            Button(UXText.text("common.cancel"),role:.cancel) { model.cancelRemoval() }.keyboardShortcut(.defaultAction)
        } message: {
            Text(UXText.text("confirm.removeModel.body",["size":LibraryFormat.size(bytes:model.installedBytes)]))
        }
    }
}
