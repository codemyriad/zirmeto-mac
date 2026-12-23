// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin
import ZirmetoTranscription

/// Private hard links keep an accepted job's exact files available after Remove.
/// The signed worker checks the weight sizes and the token table digest. Kernel
/// scratch leases protect live jobs and allow cleanup after a killed parent.
public final class ParakeetModelLease: @unchecked Sendable {
    private let scratch: SpeechScratch
    public var directory: URL { scratch.directory }
    public init(model: URL, temporaryRoot: URL = FileManager.default.temporaryDirectory) throws {
        var source = stat()
        guard lstat(model.path, &source) == 0, source.st_mode & S_IFMT == S_IFDIR,
              source.st_uid == getuid() else { throw ParakeetFailure.invalidModel }
        scratch = try SpeechScratch(root:temporaryRoot)
        for (name,pin) in ParakeetPin.files {
            let input = model.appendingPathComponent(name), output = directory.appendingPathComponent(name)
            var before = stat(), after = stat()
            guard lstat(input.path,&before) == 0, before.st_mode & S_IFMT == S_IFREG,
                  before.st_uid == getuid(), before.st_size >= 0, UInt64(before.st_size) == pin.bytes else { throw ParakeetFailure.invalidModel }
            guard link(input.path,output.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO) }
            guard lstat(output.path,&after) == 0,
                  after.st_dev == before.st_dev, after.st_ino == before.st_ino,
                  after.st_size == before.st_size, after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
                  after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec else { throw ParakeetFailure.invalidModel }
        }
    }
}

/// Private hard-link lease keeping the verified Nemotron-3-Diarization model file available
/// to a running worker even if the user removes the model in Settings mid-recording.
public final class NemotronDiarizationModelLease: @unchecked Sendable {
    private let scratch: SpeechScratch
    public var directory: URL { scratch.directory }
    public init(
        model: URL,
        temporaryRoot: URL = FileManager.default.temporaryDirectory,
        fileName: String = NemotronDiarizationPin.fileName,
        expectedBytes: UInt64 = NemotronDiarizationPin.fileBytes
    ) throws {
        scratch = try SpeechScratch(root: temporaryRoot)
        let input = model.appendingPathComponent(fileName)
        let output = directory.appendingPathComponent(fileName)
        var before = stat(), after = stat()
        guard lstat(input.path, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              before.st_uid == getuid(), before.st_size >= 0, UInt64(before.st_size) == expectedBytes else {
            throw ParakeetFailure.invalidModel
        }
        guard link(input.path, output.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard lstat(output.path, &after) == 0,
              after.st_dev == before.st_dev, after.st_ino == before.st_ino,
              after.st_size == before.st_size, after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec else {
            throw ParakeetFailure.invalidModel
        }
    }
}

/// Private hard-link lease keeping the verified CAM++ speaker embedding model available
/// to a running worker even if the user removes the model in Settings mid-recording.
public final class SavedVoiceModelLease: @unchecked Sendable {
    private let scratch: SpeechScratch
    public var directory: URL { scratch.directory }
    public init(
        model: URL,
        temporaryRoot: URL = FileManager.default.temporaryDirectory,
        fileName: String = SavedVoiceModelPin.fileName,
        expectedBytes: UInt64 = SavedVoiceModelPin.fileBytes
    ) throws {
        scratch = try SpeechScratch(root: temporaryRoot)
        let input = model.appendingPathComponent(fileName)
        let output = directory.appendingPathComponent(fileName)
        var before = stat(), after = stat()
        guard lstat(input.path, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              before.st_uid == getuid(), before.st_size >= 0, UInt64(before.st_size) == expectedBytes else {
            throw ParakeetFailure.invalidModel
        }
        guard link(input.path, output.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard lstat(output.path, &after) == 0,
              after.st_dev == before.st_dev, after.st_ino == before.st_ino,
              after.st_size == before.st_size, after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec else {
            throw ParakeetFailure.invalidModel
        }
    }
}
