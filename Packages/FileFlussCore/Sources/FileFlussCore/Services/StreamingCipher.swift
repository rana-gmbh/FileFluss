import Foundation
import CommonCrypto
import os

/// AES-CTR applied a piece at a time. The keystream carries on from one
/// piece to the next whatever their lengths, so the output is the same as
/// encrypting the whole input in one go — without holding it. Encryption
/// and decryption are the same operation.
///
/// Used by one task at a time; not `Sendable`.
final class AESCTRStream {
    private let cryptor: CCCryptorRef

    /// `key` is 16 bytes (AES-128) or 32 (AES-256); `counter` is the
    /// 16-byte initial counter block, incremented big-endian.
    init(key: [UInt8], counter: [UInt8]) throws {
        guard [16, 24, 32].contains(key.count), counter.count == 16 else { throw CloudProviderError.invalidResponse }
        var made: CCCryptorRef?
        let status = CCCryptorCreateWithMode(
            CCOperation(kCCEncrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES),
            CCPadding(ccNoPadding), counter, key, key.count,
            nil, 0, 0, CCModeOptions(kCCModeOptionCTR_BE), &made
        )
        guard status == kCCSuccess, let made else { throw CloudProviderError.invalidResponse }
        cryptor = made
    }

    deinit { CCCryptorRelease(cryptor) }

    func process(_ input: Data) throws -> Data {
        guard !input.isEmpty else { return Data() }
        var output = Data(count: input.count)
        var moved = 0
        let status = output.withUnsafeMutableBytes { out in
            input.withUnsafeBytes { inp in
                CCCryptorUpdate(cryptor, inp.baseAddress, input.count, out.baseAddress, input.count, &moved)
            }
        }
        guard status == kCCSuccess, moved == input.count else { throw CloudProviderError.invalidResponse }
        return output
    }
}

/// Reads a file a piece at a time and writes each piece, transformed, to
/// another: encryption before an upload, decryption after a download. Only
/// one piece is in memory at once, whatever the file's size.
enum FilePieces {
    /// One MiB: a whole number of AES blocks and of MEGA's MAC chunks.
    static let pieceSize = 1 << 20

    /// Runs blocking file work on a thread of its own rather than one of
    /// the few the async runtime shares: encrypting a big file takes
    /// seconds, and holding a shared thread that long stalls other tasks.
    /// Cancelling the calling task sets `cancel`, which the work checks
    /// between pieces.
    static func runBlocking<T: Sendable>(_ work: @escaping @Sendable (_ cancel: CancellationFlag) throws -> T) async throws -> T {
        let flag = CancellationFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result { try work(flag) })
                }
            }
        } onCancel: {
            flag.cancel()
        }
    }

    /// Transforms `source` into `destination` (created, or emptied first)
    /// and returns how many bytes were read. Stops once `cancel` is set;
    /// `destination` is removed on any failure.
    @discardableResult
    static func transform(
        from source: URL,
        to destination: URL,
        pieceSize: Int = pieceSize,
        cancel: CancellationFlag? = nil,
        _ transform: (Data) throws -> Data
    ) throws -> Int64 {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            let output = try FileHandle(forWritingTo: destination)
            defer { try? output.close() }
            var total: Int64 = 0
            while true {
                try cancel?.check()
                try Task.checkCancellation()
                let piece = try autoreleasepool { () throws -> Data? in
                    guard let read = try input.read(upToCount: pieceSize), !read.isEmpty else { return nil }
                    try output.write(contentsOf: transform(read))
                    return read
                }
                guard let piece else { break }
                total += Int64(piece.count)
            }
            return total
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    /// Reads `source` a piece at a time and hands each piece to `body`.
    /// Returns how many bytes were read.
    @discardableResult
    static func read(_ source: URL, pieceSize: Int = pieceSize, cancel: CancellationFlag? = nil,
                     _ body: (Data) throws -> Void) throws -> Int64 {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        var total: Int64 = 0
        while true {
            try cancel?.check()
            try Task.checkCancellation()
            let count = try autoreleasepool { () throws -> Int in
                guard let read = try input.read(upToCount: pieceSize), !read.isEmpty else { return 0 }
                try body(read)
                return read.count
            }
            guard count > 0 else { break }
            total += Int64(count)
        }
        return total
    }

    /// A fresh path in the staging folder for an upload's encrypted copy.
    static func uploadStagingFile() -> URL {
        StagingLocation.base().appendingPathComponent("enc-\(UUID().uuidString)")
    }
}

/// Set when the task that started some blocking work is cancelled.
final class CancellationFlag: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: false)

    func cancel() { state.withLock { $0 = true } }

    var isCancelled: Bool { state.withLock { $0 } }

    func check() throws {
        if isCancelled { throw CancellationError() }
    }
}
