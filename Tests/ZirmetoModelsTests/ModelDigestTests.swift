// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Foundation
import Testing
@testable import ZirmetoModels

struct ModelDigestTests {
    private func fixture(_ bytes: Data) throws -> URL {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try bytes.write(to: path, options: .withoutOverwriting)
        return path
    }

    @Test(arguments: [0, 1, (1 << 20) - 1, 1 << 20, (2 << 20) + 37])
    func hashesEveryByte(_ count: Int) throws {
        var bytes = Data(repeating: 0x5a, count: count)
        if !bytes.isEmpty { bytes[count - 1] = 0xff }
        let url = try fixture(bytes)
        defer { try? FileManager.default.removeItem(at: url) }
        let expected = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        #expect(try ModelFiles.digest(url) == expected)
    }

    @Test func rejectsShortAndOverlongFilesIncludingAnExtraBytePastABlock() throws {
        let size = 1 << 20
        let url = try fixture(Data(repeating: 0, count: size + 1))
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        #expect(throws: ModelDownloadError.tooLarge) {
            try ModelDigest.sha256(file, size: UInt64(size))
        }
        try file.seek(toOffset: 0)
        #expect(throws: ModelDownloadError.truncated) {
            try ModelDigest.sha256(file, size: UInt64(size + 2))
        }
    }

    @Test func checksCancellationBeforeReading() async throws {
        let url = try fixture(Data([1]))
        defer { try? FileManager.default.removeItem(at: url) }
        let task = Task {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            withUnsafeCurrentTask { $0?.cancel() }
            #expect(throws: CancellationError.self) {
                try ModelDigest.sha256(file, size: 1)
            }
            #expect(try file.offset() == 0)
        }
        try await task.value
    }
}
