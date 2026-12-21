// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Darwin
import Foundation

package enum ModelDigest {
    /// Hash the entire model using one buffer, including the final short read.
    /// Callers own the freshly opened, validated descriptor and must close it.
    package static func sha256(_ file: FileHandle, size: UInt64) throws -> String {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 20, alignment: 16)
        defer { buffer.deallocate() }
        var hash = SHA256()
        var remaining = size
        while true {
            try Task.checkCancellation()
            let count = Darwin.read(file.fileDescriptor, buffer.baseAddress, buffer.count)
            if count < 0 {
                let code = errno
                if code == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            // Read to EOF even when the expected byte count has been reached.
            if count == 0 { break }
            guard UInt64(count) <= remaining else { throw ModelDownloadError.tooLarge }
            remaining -= UInt64(count)
            hash.update(bufferPointer: UnsafeRawBufferPointer(start: buffer.baseAddress, count: count))
        }
        guard remaining == 0 else { throw ModelDownloadError.truncated }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
