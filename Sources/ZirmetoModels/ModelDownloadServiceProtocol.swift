// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public extension ModelPin {
    static let semanticSearch = Self(id:"embeddinggemma-2-text-int8",sourceSHA256:"89cef0454bc6e723f9f7fc53df0e2c881ba672fd00d8678c02d677f0b1ebee2c")
    static let savedVoices = Self(id:"campplus-voxceleb-16k",sourceSHA256:"357a834f702b80161e5b981182c038e18553c1f2ca752ed6cec2052365d4129b")
    static let nemotronDiarization = Self(id:"nemotron-3-diarization-int8",sourceSHA256:"47c221ea9b4d4e7f6c108bd098e769bc706cdc986c29f6133c93cae335fe6779")
    static let parakeetUltra = Self(id:"parakeet-ultra-0.6b-int8-v2",sourceSHA256:"50c15b94ea9cb1c2f8dbcdcbc0f15b450169154deeb206923cb5388f60892366")
    /// Only for retiring the previously shipped installation after v2 verifies.
    static let parakeetUltraLegacy = Self(id:"parakeet-ultra-0.6b-int8",sourceSHA256:"18cb623004dd6c15999b93cb70b14d8a1f6e8f3a2a97ff733f104bfc3494f6a9")
    static let cohereNano = Self(id:"cohere-transcribe-2-nano-q4km-v1",sourceSHA256:"96685bb54510d43e6cd7c729d02931a232466721cc4de3cec5d5d4f3438bcf81")
}
/// Private bundled XPC service. It receives only a scoped model-data directory;
/// no meeting/audio/transcript data or arbitrary network URL crosses this API.
@objc public protocol ZirmetoModelDownloadService {
    func install(destinationBookmark: Data, expectedDirectory: String, reply: @escaping @Sendable (String?,NSError?) -> Void)
    func installVoices(destinationBookmark: Data, expectedDirectory: String, reply: @escaping @Sendable (String?,NSError?) -> Void)
    func installDiarization(destinationBookmark: Data, expectedDirectory: String, reply: @escaping @Sendable (String?,NSError?) -> Void)
    func installCohereNano(destinationBookmark: Data, expectedDirectory: String, reply: @escaping @Sendable (String?,NSError?) -> Void)
    func installSemanticSearch(destinationBookmark: Data, expectedDirectory: String, reply: @escaping @Sendable (String?,NSError?) -> Void)
    func cancel()
    #if DEBUG
    func probeEnvironment(port: UInt16, destinationBookmark: Data, expectedDirectory: String, reply: @escaping @Sendable (Bool,Bool,NSError?) -> Void)
    #endif
}
@objc public protocol ZirmetoModelDownloadProgress {
    func progress(received: UInt64, total: UInt64, installed: Bool)
}
