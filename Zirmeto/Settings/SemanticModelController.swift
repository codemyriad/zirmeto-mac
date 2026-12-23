// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Observation
import ZirmetoModels
import ZirmetoSearch

/// Owns the optional retrieval model independently of the speech-model choice.
/// Reading inventory is offline; only Download opens the network-enabled XPC service.
@MainActor @Observable final class SemanticModelController {
    static let shared = SemanticModelController()
    nonisolated static var appData: URL {
        #if DEBUG
        if let id = SettingsFixture.id {
            return SettingsFixture.temporaryDirectory.appendingPathComponent("ZirmetoSemanticModels-" + id.uuidString)
        }
        #endif
        return ModelStorage.appData
    }
    private(set) var installed = false
    private(set) var ready = false
    private(set) var busy = false
    private(set) var progress: Double?
    private(set) var messageKey: String?
    private(set) var downloadBytes: Int64 = 0
    private(set) var installedBytes: Int64 = 0
    private var confirmation = ModelRemovalConfirmation()
    var confirmingRemoval: Bool {
        get { confirmation.pending }
        set { if !newValue { confirmation.cancel() } }
    }
    var canRemove: Bool { installed && !busy }
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var operation: Task<Void,Never>?
    @ObservationIgnored private var inventory: Task<(Bool, Int64, Int64),Never>?
    @ObservationIgnored private let inspect: @Sendable () -> (Bool, Int64, Int64)
    @ObservationIgnored private let install: @Sendable (@escaping @Sendable (Double) -> Void) async throws -> Void
    @ObservationIgnored private let remove: @Sendable () async throws -> Void
    @ObservationIgnored private let changed: @MainActor (Bool) async -> Void

    init(
        inspect: @escaping @Sendable () -> (Bool, Int64, Int64) = {
            guard let url = Bundle.main.url(forResource:"voice-model-manifest",withExtension:"json",subdirectory:"UX"),
                  let data = try? Data(contentsOf:url),
                  let plan = try? ModelManifest.plan(data,pin:.semanticSearch) else { return (false,0,0) }
            return (EmbeddingGemmaPin.installedDirectory(in:SemanticModelController.appData,manifest:data) != nil,
                    Int64(plan.compressedBytes),Int64(plan.rawBytes))
        },
        install: @escaping @Sendable (@escaping @Sendable (Double) -> Void) async throws -> Void = { progress in
            _ = try await ModelDownloadClient(progress:progress).install(appData:SemanticModelController.appData,target:.semanticSearch)
        },
        remove: @escaping @Sendable () async throws -> Void = {
            try await ModelDownloader(appData:SemanticModelController.appData,userAgent:ModelUserAgent.app()).remove(.semanticSearch)
        },
        changed: @escaping @MainActor (Bool) async -> Void = { installed in
            await LibrarySearchModel.shared.modelAvailabilityChanged(installed:installed)
        }
    ) {
        self.inspect = inspect; self.install = install; self.remove = remove; self.changed = changed
    }
    func refresh() async {
        guard !ready, !busy else { return }
        if inventory == nil {
            let inspect = inspect
            inventory = Task.detached(priority:.utility) { inspect() }
        }
        let token = generation, status = await inventory!.value
        guard generation == token, !busy else { return }
        installed = status.0; downloadBytes = status.1; installedBytes = status.2
        ready = true; inventory = nil
    }
    func download() {
        guard ready, downloadBytes > 0, !installed, !busy else { return }
        confirmation.cancel(); generation = UUID()
        let token = generation, install = install
        busy = true; progress = 0; messageKey = nil
        operation = Task {
            defer { busy = false; progress = nil; operation = nil }
            do {
                try await install { [weak self] value in
                    Task { @MainActor in
                        guard let self, self.generation == token, self.busy, self.progress != nil else { return }
                        self.progress = min(1,max(0,value))
                    }
                }
                // A successfully committed install wins a cancellation racing the final reply.
                installed = true
                await changed(true)
            } catch is CancellationError { }
            catch let error as URLError where error.code == .cancelled { }
            catch { messageKey = Self.downloadErrorKey(error) }
        }
    }
    func cancelDownload() { if progress != nil { operation?.cancel() } }
    func requestRemoval() { _ = confirmation.request(removable:installed,idle:!busy,generation:generation) }
    func cancelRemoval() { confirmation.cancel() }
    func confirmRemoval() {
        guard confirmation.confirm(removable:installed,idle:!busy,generation:generation) else { return }
        generation = UUID(); busy = true; messageKey = nil
        let remove = remove
        operation = Task {
            defer { busy = false; operation = nil }
            // Drain the old index and release ORT before touching its external weights.
            await changed(false)
            do {
                try await remove()
                installed = false
            } catch {
                // Removal can fail after retiring the directory. Re-read verified inventory
                // rather than enabling a runtime whose files may no longer be present.
                let inspect = inspect
                installed = await Task.detached(priority:.utility) { inspect().0 }.value
                messageKey = "models.semanticSearch.removeFailed"
                if installed { await changed(true) }
            }
        }
    }
    static func downloadErrorKey(_ error: Error) -> String {
        if case ModelDownloadError.diskSpace = error { return "models.semanticSearch.downloadNoSpace" }
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain, ns.code == Int(ENOSPC) { return "models.semanticSearch.downloadNoSpace" }
        if ns.domain == NSCocoaErrorDomain, ns.code == NSFileWriteOutOfSpaceError { return "models.semanticSearch.downloadNoSpace" }
        if let error = error as? URLError {
            switch error.code {
            case .timedOut: return "models.semanticSearch.downloadTimedOut"
            case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                return "models.semanticSearch.downloadOffline"
            default: break
            }
        }
        return "models.semanticSearch.downloadFailed"
    }
    #if DEBUG
    func waitForOperation() async { await operation?.value }
    #endif
}
