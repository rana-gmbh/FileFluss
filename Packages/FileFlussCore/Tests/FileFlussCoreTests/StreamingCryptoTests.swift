import Foundation
import Testing
import CryptoKit
@testable import FileFlussCore

/// Mega, Filen and Internxt encrypt on the device, so their uploads must
/// produce exactly the bytes and checksums the services have always been
/// sent. These tests pin the whole-file results recorded before the
/// uploads were made to stream.
@Suite("Encrypted uploads: pinned ciphertext", .serialized)
struct StreamingCryptoTests {
    typealias Ref = StreamingCryptoReference
    typealias Golden = StreamingCryptoGolden

    @Test("Mega: whole-file AES-CTR and meta-MAC match the recorded values", arguments: Ref.megaSizes)
    func megaWholeFile(size: Int) throws {
        let data = Ref.bytes(count: size, seed: UInt64(size))
        let golden = try #require(Golden.mega[size])
        let cipher = try MegaAPIClient.aesCTR(data: data, key: Ref.megaKey, iv: Ref.megaNonce)
        #expect(Ref.sha256Hex(cipher) == golden.cipherSHA256)
        #expect(try MegaFileMAC.metaMAC(of: data, key: Ref.megaKey, nonce: Ref.megaNonce) == golden.metaMAC)
    }

    @Test("Filen: whole-file chunks match the recorded values", arguments: Ref.filenSizes)
    func filenWholeFile(size: Int) throws {
        let data = Ref.bytes(count: size, seed: UInt64(size) &+ 1)
        let golden = try #require(Golden.filen[size])
        let chunks = try Ref.filenWholeFile(data)
        #expect(chunks.count == golden.chunks)
        #expect(Ref.sha256Hex(Data(chunks.map(\.hash).joined(separator: ",").utf8)) == golden.hashesSHA256)
    }

    @Test("Internxt: whole-file AES-CTR and shard hash match the recorded values", arguments: Ref.internxtSizes)
    func internxtWholeFile(size: Int) throws {
        let data = Ref.bytes(count: size, seed: UInt64(size) &+ 2)
        let golden = try #require(Golden.internxt[size])
        let cipher = try #require(InternxtCrypto.aesCTR(data, key: Ref.internxtKey, iv: Ref.internxtIV))
        #expect(Ref.sha256Hex(cipher) == golden.cipherSHA256)
        #expect(InternxtCrypto.shardHashHex(cipher) == golden.shardHash)
    }
}

/// The streaming code against the pinned values and the whole-file
/// reference, with pieces cut at awkward places.
@Suite("Encrypted uploads: streaming matches whole-file", .serialized)
struct StreamingCryptoMatchTests {
    typealias Ref = StreamingCryptoReference
    typealias Golden = StreamingCryptoGolden

    /// Piece lengths that land on and off block and chunk boundaries.
    static let awkwardPieces = [1, 15, 16, 17, 4095, 65_536, 131_071, 131_073, 1_048_576, 7]

    static func pieces(of data: Data) -> [Data] {
        var out: [Data] = []
        var offset = 0
        var i = 0
        while offset < data.count {
            let length = min(awkwardPieces[i % awkwardPieces.count], data.count - offset)
            out.append(data.subdata(in: offset..<(offset + length)))
            offset += length
            i += 1
        }
        return out
    }

    @Test("AES-CTR keeps its keystream across pieces of any length")
    func ctrAcrossPieces() throws {
        let data = Ref.bytes(count: 3_000_017, seed: 99)
        let stream128 = try AESCTRStream(key: [UInt8](repeating: 7, count: 16), counter: MegaAPIClient.counterBlock(Ref.megaNonce))
        var pieces128 = Data()
        for piece in Self.pieces(of: data) { pieces128.append(try stream128.process(piece)) }
        let key128: [UInt32] = [0x0707_0707, 0x0707_0707, 0x0707_0707, 0x0707_0707]
        #expect(pieces128 == (try MegaAPIClient.aesCTR(data: data, key: key128, iv: Ref.megaNonce)))

        let stream256 = try AESCTRStream(key: [UInt8](Ref.internxtKey), counter: [UInt8](Ref.internxtIV))
        var pieces256 = Data()
        for piece in Self.pieces(of: data) { pieces256.append(try stream256.process(piece)) }
        #expect(pieces256 == InternxtCrypto.aesCTR(data, key: Ref.internxtKey, iv: Ref.internxtIV))
    }

    @Test("Mega: the staged upload is the recorded ciphertext, with the recorded meta-MAC", arguments: Ref.megaSizes)
    func megaStagedUpload(size: Int) async throws {
        let data = Ref.bytes(count: size, seed: UInt64(size))
        let source = try Ref.file(data)
        defer { try? FileManager.default.removeItem(at: source) }
        let staged = try await MegaAPIClient.stageEncryptedUpload(source, expectedSize: size, key: Ref.megaKey, nonce: Ref.megaNonce)
        defer { try? FileManager.default.removeItem(at: staged.file) }
        let cipher = try Data(contentsOf: staged.file)
        #expect(Ref.sha256Hex(cipher) == Golden.mega[size]?.cipherSHA256)
        #expect(cipher == (try MegaAPIClient.aesCTR(data: data, key: Ref.megaKey, iv: Ref.megaNonce)))
        #expect(staged.metaMAC == Golden.mega[size]?.metaMAC)
    }

    @Test("Mega: the streamed MAC is the recorded meta-MAC, however the pieces fall", arguments: Ref.megaSizes)
    func megaStreamedMAC(size: Int) throws {
        let data = Ref.bytes(count: size, seed: UInt64(size))
        let golden = try #require(Golden.mega[size])
        let awkward = try MegaMACStream(key: Ref.megaKey, nonce: Ref.megaNonce)
        for piece in Self.pieces(of: data) { try awkward.update(piece) }
        #expect(try awkward.finish() == golden.metaMAC)
        let whole = try MegaMACStream(key: Ref.megaKey, nonce: Ref.megaNonce)
        try whole.update(data)
        #expect(try whole.finish() == golden.metaMAC)
    }

    @Test("Mega: a streamed download decrypts, checks the MAC and refuses a tampered file",
          arguments: [1, 17, 4_718_593, 7_340_033])
    func megaStreamedDownload(size: Int) async throws {
        let data = Ref.bytes(count: size, seed: UInt64(size))
        let golden = try #require(Golden.mega[size])
        let key = Ref.megaKey, nonce = Ref.megaNonce, mac = golden.metaMAC
        // The node key as MEGA stores it: [k0^n0, k1^n1, k2^m0, k3^m1, n0, n1, m0, m1].
        let fullKey = [key[0] ^ nonce[0], key[1] ^ nonce[1], key[2] ^ mac[0], key[3] ^ mac[1],
                       nonce[0], nonce[1], mac[0], mac[1]]
        let cipher = try MegaAPIClient.aesCTR(data: data, key: key, iv: nonce)
        let encrypted = try Ref.file(cipher)
        let plain = FileManager.default.temporaryDirectory.appendingPathComponent("mega-plain-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: encrypted)
            try? FileManager.default.removeItem(at: plain)
        }
        try await MegaAPIClient.decryptDownload(from: encrypted, to: plain, fullKey: fullKey)
        #expect(try Data(contentsOf: plain) == data)
        #expect(try MegaAPIClient.decryptFile(cipher, fullKey: fullKey) == data)

        var tampered = cipher
        tampered[size / 2] ^= 0x01
        try tampered.write(to: encrypted)
        await #expect(throws: CloudProviderError.self) {
            try await MegaAPIClient.decryptDownload(from: encrypted, to: plain, fullKey: fullKey)
        }
        #expect(!FileManager.default.fileExists(atPath: plain.path))
    }

    @Test("Mega: a file uploaded without a MAC still downloads")
    func megaZeroMACDownload() async throws {
        let data = Ref.bytes(count: 300_000, seed: 5)
        let key = Ref.megaKey, nonce = Ref.megaNonce
        let fullKey = [key[0] ^ nonce[0], key[1] ^ nonce[1], key[2], key[3], nonce[0], nonce[1], 0, 0]
        let encrypted = try Ref.file(try MegaAPIClient.aesCTR(data: data, key: key, iv: nonce))
        let plain = FileManager.default.temporaryDirectory.appendingPathComponent("mega-plain-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: encrypted)
            try? FileManager.default.removeItem(at: plain)
        }
        try await MegaAPIClient.decryptDownload(from: encrypted, to: plain, fullKey: fullKey)
        #expect(try Data(contentsOf: plain) == data)
    }

    @Test("Filen: chunks read from the file are the recorded ones", arguments: Ref.filenSizes)
    func filenChunksFromFile(size: Int) throws {
        let data = Ref.bytes(count: size, seed: UInt64(size) &+ 1)
        let golden = try #require(Golden.filen[size])
        let source = try Ref.file(data)
        defer { try? FileManager.default.removeItem(at: source) }
        let reader = try FileChunkReader(url: source)
        let key = SymmetricKey(data: Data(Ref.filenKeyAscii.utf8))
        let count = FilenAPIClient.chunkCount(fileSize: size)
        #expect(count == golden.chunks)
        let streamed = try (0..<count).map {
            try FilenAPIClient.sealedChunk($0, of: reader, fileSize: size, key: key, nonce: Ref.filenNonce($0))
        }
        let reference = try Ref.filenWholeFile(data)
        #expect(streamed.map(\.body) == reference.map(\.body))
        #expect(streamed.map(\.hash) == reference.map(\.hash))
        #expect(streamed.map(\.plainCount).reduce(0, +) == size)
        #expect(Ref.sha256Hex(Data(streamed.map(\.hash).joined(separator: ",").utf8)) == golden.hashesSHA256)
    }

    @Test("Internxt: the staged upload and its shard hash are the recorded ones", arguments: Ref.internxtSizes)
    func internxtStagedUpload(size: Int) async throws {
        let data = Ref.bytes(count: size, seed: UInt64(size) &+ 2)
        let golden = try #require(Golden.internxt[size])
        let source = try Ref.file(data)
        defer { try? FileManager.default.removeItem(at: source) }
        let staged = try await InternxtAPIClient.stageEncryptedUpload(source, expectedSize: size, key: Ref.internxtKey, iv: Ref.internxtIV)
        defer { try? FileManager.default.removeItem(at: staged.url) }
        let cipher = try Data(contentsOf: staged.url)
        #expect(Ref.sha256Hex(cipher) == golden.cipherSHA256)
        #expect(staged.shardHash == golden.shardHash)
        #expect(staged.shardHash == InternxtCrypto.shardHashHex(cipher))
    }

    @Test("Cancelling the upload stops the encryption and leaves no staging file")
    func cancelledStaging() async throws {
        let size = 3 * 1024 * 1024
        let source = try Ref.file(Ref.bytes(count: size, seed: 2))
        defer { try? FileManager.default.removeItem(at: source) }
        let megaStaging = FilePieces.uploadStagingFile()
        let mega = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await MegaAPIClient.stageEncryptedUpload(source, expectedSize: size, key: Ref.megaKey, nonce: Ref.megaNonce,
                                                                stagingFile: megaStaging)
        }
        await #expect(throws: CancellationError.self) { try await mega.value }
        #expect(!FileManager.default.fileExists(atPath: megaStaging.path))

        let internxtStaging = FilePieces.uploadStagingFile()
        let internxt = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await InternxtAPIClient.stageEncryptedUpload(source, expectedSize: size, key: Ref.internxtKey, iv: Ref.internxtIV,
                                                                    stagingFile: internxtStaging)
        }
        await #expect(throws: CancellationError.self) { try await internxt.value }
        #expect(!FileManager.default.fileExists(atPath: internxtStaging.path))
    }

    @Test("A file that isn't the size the upload slot was asked for is refused")
    func sizeChangedMidUpload() async throws {
        let source = try Ref.file(Ref.bytes(count: 100, seed: 1))
        defer { try? FileManager.default.removeItem(at: source) }
        await #expect(throws: CloudProviderError.self) {
            _ = try await MegaAPIClient.stageEncryptedUpload(source, expectedSize: 101, key: Ref.megaKey, nonce: Ref.megaNonce)
        }
        await #expect(throws: CloudProviderError.self) {
            _ = try await InternxtAPIClient.stageEncryptedUpload(source, expectedSize: 99, key: Ref.internxtKey, iv: Ref.internxtIV)
        }
    }
}
