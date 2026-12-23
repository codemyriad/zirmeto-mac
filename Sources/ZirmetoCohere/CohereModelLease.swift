// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin
import ZirmetoTranscription

/// Private hard link keeps an accepted job's exact GGUF file available after Remove.
/// The signed worker checks the lease and pinned file size before loading it.
public final class CohereModelLease: @unchecked Sendable {
    private let scratch: SpeechScratch
    public var directory: URL { scratch.directory }

    public init(model: URL, temporaryRoot: URL = FileManager.default.temporaryDirectory) throws {
        var source = stat()
        guard lstat(model.path, &source) == 0, source.st_mode & S_IFMT == S_IFDIR,
              source.st_uid == getuid() else { throw CohereFailure.invalidModel }
        scratch = try SpeechScratch(root: temporaryRoot)
        for (name, pin) in CoherePin.files {
            let input = model.appendingPathComponent(name)
            let output = directory.appendingPathComponent(name)
            var before = stat()
            var after = stat()
            guard lstat(input.path, &before) == 0,
                  before.st_mode & S_IFMT == S_IFREG,
                  before.st_uid == getuid(),
                  before.st_size >= 0,
                  UInt64(before.st_size) == pin.bytes else {
                throw CohereFailure.invalidModel
            }
            guard link(input.path, output.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guard lstat(output.path, &after) == 0,
                  after.st_dev == before.st_dev,
                  after.st_ino == before.st_ino,
                  after.st_size == before.st_size,
                  after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
                  after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec else {
                throw CohereFailure.invalidModel
            }
        }
    }
}
