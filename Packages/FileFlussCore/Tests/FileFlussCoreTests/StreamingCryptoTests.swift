import Foundation
import Testing
@testable import FileFlussCore

/// Mega, Filen and Internxt encrypt on the device, so their uploads must
/// produce exactly the bytes and checksums the services have always been
/// sent. These tests pin the whole-file results recorded before the
/// uploads were made to stream.
@Suite("Encrypted uploads: pinned ciphertext")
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
