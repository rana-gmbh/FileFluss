import Foundation
import CryptoKit
@testable import FileFlussCore

/// Deterministic test data and the whole-file encryption the encrypted
/// providers did before they streamed, kept here as the reference the
/// streaming code has to match byte for byte.
enum StreamingCryptoReference {
    /// Pseudo-random bytes (SplitMix64), the same for the same seed.
    static func bytes(count: Int, seed: UInt64) -> Data {
        var state = seed &+ 0x9E37_79B9_7F4A_7C15
        var out = Data(count: count)
        out.withUnsafeMutableBytes { raw in
            let buffer = raw.bindMemory(to: UInt8.self)
            var i = 0
            while i < count {
                state = state &+ 0x9E37_79B9_7F4A_7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
                z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
                z ^= z >> 31
                for shift in stride(from: 0, to: 64, by: 8) where i < count {
                    buffer[i] = UInt8(truncatingIfNeeded: z >> UInt64(shift))
                    i += 1
                }
            }
        }
        return out
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Writes `data` to a fresh temporary file.
    static func file(_ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("stream-ref-\(UUID().uuidString)")
        try data.write(to: url)
        return url
    }

    // MARK: Mega

    static let megaKey: [UInt32] = [0x0123_4567, 0x89AB_CDEF, 0xFEDC_BA98, 0x7654_3210]
    static let megaNonce: [UInt32] = [0xDEAD_BEEF, 0x0BAD_F00D]

    /// MEGA's MAC chunks end at 128 KiB, 384 KiB, 768 KiB, … 4608 KiB, then
    /// every MiB: the sizes on either side of those steps.
    static let megaSizes: [Int] = {
        var sizes = [0, 1, 15, 16, 17]
        var end = 0
        for index in 0..<10 {
            end += MegaFileMAC.chunkSize(index)
            sizes += [end - 1, end, end + 1]
        }
        sizes += [3 * 1024 * 1024 + 5, 7_340_033]
        return sizes
    }()

    // MARK: Filen

    static let filenKeyAscii = "abcdefghijklmnopqrstuvwxyzABCDEF"
    static let filenChunk = 1024 * 1024

    /// The nonce chunk `index` gets in these tests (random in production).
    static func filenNonce(_ index: Int) -> [UInt8] {
        (0..<12).map { UInt8(truncatingIfNeeded: index &* 31 &+ $0 &* 7) }
    }

    /// The old Filen upload loop, verbatim but for the pinned nonce: slice
    /// the whole file into 1 MiB pieces, seal each, hash the sealed bytes.
    static func filenWholeFile(_ plaintext: Data) throws -> [(body: Data, hash: String)] {
        let key = SymmetricKey(data: Data(filenKeyAscii.utf8))
        let chunkCount = (plaintext.count + filenChunk - 1) / filenChunk
        var out: [(Data, String)] = []
        for idx in 0..<chunkCount {
            let start = idx * filenChunk
            let end = min(start + filenChunk, plaintext.count)
            let plainChunk = plaintext.subdata(in: start..<end)
            let encrypted = try FilenCrypto.encryptFileChunk(plainChunk, aesKey: key, nonce: filenNonce(idx))
            let chunkSha512 = Data(SHA512.hash(data: encrypted)).map { String(format: "%02x", $0) }.joined()
            out.append((encrypted, chunkSha512))
        }
        return out
    }

    static let filenSizes: [Int] = [0, 1, filenChunk - 1, filenChunk, filenChunk + 1, 3 * filenChunk + 12_345]

    // MARK: Internxt

    static let internxtKey = Data((0..<32).map { UInt8(truncatingIfNeeded: $0 &* 9 &+ 1) })
    static let internxtIV = Data((0..<16).map { UInt8(200 &- $0) })
    static let internxtSizes: [Int] = [0, 1, 15, 16, 17, 1024 * 1024 - 1, 1024 * 1024, 1024 * 1024 + 1, 5 * 1024 * 1024 + 333]
}
