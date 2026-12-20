// SPDX-License-Identifier: GPL-3.0-or-later
#if DEBUG
import AppKit
import CryptoKit
import ZirmetoWhistle
import Darwin

/// Opt-in packaging proof (D-1662 / D-1666): verifies that retired Whistle
/// artifacts and Cohere weights are absent from Zirmeto.app while shared
/// Silero VAD and Cohere/Parakeet worker runtimes remain bundled and readable.
@MainActor enum WhistleSelfTest {
    static func run() async {
        let environment = ProcessInfo.processInfo.environment
        let hosted = environment["GITHUB_ACTIONS"] == "true" && environment["RUNNER_ENVIRONMENT"] == "github-hosted"
        let local = environment["ZIRMETO_LOCAL_WORKFLOW_TESTS"] == "1"
        guard hosted || local, environment["ZIRMETO_HOSTED_WHISTLE"] == "1" else { exit(78) }
        do {
            let bundle = Bundle.main.bundleURL
            let fm = FileManager.default
            let forbidden = [
                "Contents/Resources/Whistle/whistle.cact",
                "Contents/Frameworks/libneedle3.dylib",
                "Contents/MacOS/zirmeto-whistle-worker"
            ]
            for rel in forbidden {
                guard !fm.fileExists(atPath: bundle.appendingPathComponent(rel).path) else {
                    throw WhistleFailure.runtime("retired Whistle artifact still bundled: " + rel)
                }
            }
            if let enumerator = fm.enumerator(at: bundle, includingPropertiesForKeys: nil) {
                for case let url as URL in enumerator where url.pathExtension.lowercased() == "gguf" {
                    throw WhistleFailure.runtime("speech weights must not be bundled: " + url.lastPathComponent)
                }
            }
            let required = [
                "Contents/Resources/Whistle/silero_vad.onnx",
                "Contents/Resources/Whistle/bundle-sha256.json",
                "Contents/Frameworks/libonnxruntime.1.23.2.dylib",
                "Contents/Resources/Cohere/model-manifest.json",
                "Contents/MacOS/zirmeto-cohere-worker",
                "Contents/MacOS/zirmeto-parakeet-worker"
            ]
            for rel in required {
                guard fm.isReadableFile(atPath: bundle.appendingPathComponent(rel).path) else {
                    throw WhistleFailure.runtime("missing required bundled runtime asset: " + rel)
                }
            }
            let manifestURL = bundle.appendingPathComponent("Contents/Resources/Whistle/bundle-sha256.json")
            let manifest = try JSONDecoder().decode(
                [String: String].self,
                from: WhistleIO.readRegular(manifestURL, maximum: 65_536)
            )
            let vadModelURL = bundle.appendingPathComponent("Contents/Resources/Whistle/silero_vad.onnx")
            let vadLibraryURL = bundle.appendingPathComponent("Contents/Frameworks/libonnxruntime.1.23.2.dylib")
            let sha256: (Data) -> String = { data in
                SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            }
            let vadModelSHA = sha256(try WhistleIO.readRegular(vadModelURL, maximum: 3_000_000))
            let vadLibrarySHA = sha256(try WhistleIO.readRegular(vadLibraryURL, maximum: 128 << 20))
            let pinnedSileroSHA = "f6f4407b41e05e277e7f5cfd9b9ae957b1dfe763c6076a934734c0b448e09b31"
            guard vadModelSHA == pinnedSileroSHA,
                  manifest["silero_vad.onnx"] == pinnedSileroSHA,
                  manifest["libonnxruntime.1.23.2.dylib"] == vadLibrarySHA else {
                throw WhistleFailure.runtime("bundled VAD asset checksum mismatch against bundle-sha256.json")
            }
            let report: [String: Any] = [
                "whistleRetired": true,
                "noBundledCohereWeights": true,
                "bundledVADAssetsVerified": true,
                "cohereAndParakeetWorkersPresent": true
            ]
            try WhistleIO.write(JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) + Data([10]), to: STDOUT_FILENO)
            exit(0)
        } catch {
            try? WhistleIO.write(Data(("Packaging self-test failed: \(error)\n").utf8), to: STDERR_FILENO)
            exit(1)
        }
    }
}
#endif
