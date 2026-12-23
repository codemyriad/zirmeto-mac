// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ZirmetoModels
import Darwin

// Build/test utility; never bundled in Zirmeto.app. Uses the same pinned D4
// installer as the Download button, with no latest-model selection.
var arguments = Array(CommandLine.arguments.dropFirst())
var pin: ModelPin = .parakeetUltra
if arguments.last == "--voices" {
    pin = .savedVoices; arguments.removeLast()
} else if arguments.last == "--cohere-nano" {
    pin = .cohereNano; arguments.removeLast()
} else if arguments.last == "--semantic-search" {
    pin = .semanticSearch; arguments.removeLast()
}
guard arguments.count == 2, arguments[0] == "--output" else {
    fputs("Usage: zirmeto-model-fetch --output APP_DATA_DIRECTORY [--voices|--cohere-nano|--semantic-search]\n",stderr); exit(64)
}
do {
    let output = URL(fileURLWithPath:arguments[1],isDirectory:true)
    try FileManager.default.createDirectory(at:output,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
    // D54 covers shipped apps; this build tool names itself.
    let downloader = ModelDownloader(appData:output,userAgent:"zirmeto-model-fetch/1 (build tool)")
    let installed = try await downloader.install(pin)
    print(installed.path)
} catch {
    fputs("Pinned model fetch failed: \(error)\n",stderr); exit(1)
}
