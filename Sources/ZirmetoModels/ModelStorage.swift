// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin

public enum ModelStorage {
    /// D-1662 / D-1666: Apply backup exclusion to existing model and staging directories
    /// during offline inventory initialization (no directory creation or network activity).
    public static func applyBackupExclusionToExistingStorage(in appData: URL) {
        let models = appData.appendingPathComponent("models", isDirectory: true)
        if ModelFiles.existingDirectory(models) {
            ModelFiles.excludeFromBackup(models)
            if let ids = try? FileManager.default.contentsOfDirectory(atPath: models.path), ids.count <= 1024 {
                for id in ids where ModelPin.identifier(id) {
                    let modelDir = models.appendingPathComponent(id, isDirectory: true)
                    guard ModelFiles.existingDirectory(modelDir),
                          let revisions = try? FileManager.default.contentsOfDirectory(atPath: modelDir.path),
                          revisions.count <= 1024 else { continue }
                    for revision in revisions where ModelPin.hash(revision) {
                        let revDir = modelDir.appendingPathComponent(revision, isDirectory: true)
                        if ModelFiles.existingDirectory(revDir) {
                            ModelFiles.excludeFromBackup(revDir)
                        }
                    }
                }
            }
        }
        let staging = appData.appendingPathComponent("model-downloads", isDirectory: true)
        if ModelFiles.existingDirectory(staging) {
            ModelFiles.excludeFromBackup(staging)
        }
    }

    /// A signed worker can also be run from the command line. Only a hard link
    /// to the installed revision can use the size check. After a concurrent
    /// Remove, the worker can still verify the surviving job file by digest.
    package static func isInstalledLink(_ file: URL, to pin: ModelPin, in appData: URL) -> Bool {
        guard pin == .cohereNano || pin == .parakeetUltra else { return false }
        let models = appData.appendingPathComponent("models")
        let parent = models.appendingPathComponent(pin.id)
        let revision = parent.appendingPathComponent(pin.sourceSHA256)
        guard [appData, models, parent, revision].allSatisfy(ModelFiles.existingDirectory) else { return false }
        let published = revision.appendingPathComponent(file.lastPathComponent)
        var source = stat()
        var job = stat()
        return lstat(published.path, &source) == 0 && source.st_mode & S_IFMT == S_IFREG &&
            source.st_uid == getuid() && source.st_nlink > 1 && lstat(file.path, &job) == 0 &&
            source.st_dev == job.st_dev && source.st_ino == job.st_ino
    }
    /// Offline inventory. Installed speech models use the matching receipt,
    /// path and pinned byte counts. Installation still checks every digest.
    public static func isInstalled(_ plan: ModelPlan, in appData: URL, verifyHashes: Bool = true) -> Bool {
        let models = appData.appendingPathComponent("models"), revisions = models.appendingPathComponent(plan.pin.id)
        let folder = revisions.appendingPathComponent(plan.pin.sourceSHA256)
        guard ModelFiles.existingDirectory(models),ModelFiles.existingDirectory(revisions),ModelFiles.existingDirectory(folder) else { return false }
        ModelFiles.excludeFromBackup(models)
        ModelFiles.excludeFromBackup(folder)
        do { try ModelDownloader.validateInstalled(folder,plan:plan,verifyHashes:verifyHashes); return true }
        catch { return false }
    }
    /// Foundation resolves Application Support inside the app's container for
    /// sandbox builds. Models are app data, never part of the meeting Library.
    public static var appData: URL {
        FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("Zirmeto",isDirectory:true)
    }
    /// Read-only inventory for About. No directory creation or network activity.
    public static func notices(in appData: URL) -> [URL] {
        let models = appData.appendingPathComponent("models",isDirectory:true)
        guard FileManager.default.fileExists(atPath:models.path), ModelFiles.existingDirectory(models),
              let ids = try? FileManager.default.contentsOfDirectory(atPath:models.path), ids.count <= 1024 else { return [] }
        var output: [URL] = []
        for id in ids.sorted() where ModelPin.identifier(id) {
            let model = models.appendingPathComponent(id,isDirectory:true)
            guard ModelFiles.existingDirectory(model), let revisions = try? FileManager.default.contentsOfDirectory(atPath:model.path), revisions.count <= 1024 else { continue }
            for revision in revisions.sorted() where ModelPin.hash(revision) {
                let folder = model.appendingPathComponent(revision,isDirectory:true), notice = folder.appendingPathComponent("NOTICE.txt")
                guard ModelFiles.existingDirectory(folder), let size = try? ModelFiles.size(notice), size > 0, size <= 2 << 20 else { continue }
                output.append(notice)
            }
        }
        return output
    }
}
