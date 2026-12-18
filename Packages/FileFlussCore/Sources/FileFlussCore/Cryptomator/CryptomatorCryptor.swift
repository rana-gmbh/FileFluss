import CryptoKit
import Foundation
import Security

/// Encrypts and decrypts the names and contents of a format 8 vault.
///
/// Names: AES-SIV with the parent folder's id as associated data, then
/// base64url. Folder ids: AES-SIV, SHA-1, base32. Contents: a header holding
/// a random per-file key, then 32 KiB chunks — AES-GCM for `SIV_GCM`
/// vaults, AES-CTR plus HMAC-SHA256 for the older `SIV_CTRMAC`.
struct CryptomatorCryptor: Sendable {
    typealias RandomSource = @Sendable (Int) throws -> [UInt8]

    let masterkey: CryptomatorMasterkey
    let cipherCombo: CryptomatorVaultConfig.CipherCombo
    private let random: RandomSource

    static let cleartextChunkSize = 32 * 1024

    init(masterkey: CryptomatorMasterkey, cipherCombo: CryptomatorVaultConfig.CipherCombo, random: RandomSource? = nil) {
        self.masterkey = masterkey
        self.cipherCombo = cipherCombo
        self.random = random ?? { count in
            var bytes = [UInt8](repeating: 0, count: count)
            let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
            guard status == errSecSuccess else { throw CryptomatorPrimitives.Failure.cipherFailed(status) }
            return bytes
        }
    }

    // MARK: - Sizes

    private var headerNonceSize: Int { cipherCombo == .sivGcm ? 12 : 16 }
    private var chunkNonceSize: Int { cipherCombo == .sivGcm ? 12 : 16 }
    private var chunkTagSize: Int { cipherCombo == .sivGcm ? 16 : 32 }

    /// 68 bytes for GCM, 88 for CTR+MAC.
    var headerSize: Int { headerNonceSize + 40 + chunkTagSize }
    var chunkOverhead: Int { chunkNonceSize + chunkTagSize }
    var ciphertextChunkSize: Int { Self.cleartextChunkSize + chunkOverhead }

    /// The cleartext size of a file from its ciphertext size, or nil when
    /// no file of this format can have that size.
    func cleartextSize(ciphertextSize: Int64) -> Int64? {
        let payload = ciphertextSize - Int64(headerSize)
        guard payload >= 0 else { return nil }
        let fullChunks = payload / Int64(ciphertextChunkSize)
        let remainder = payload % Int64(ciphertextChunkSize)
        if remainder == 0 { return fullChunks * Int64(Self.cleartextChunkSize) }
        guard remainder > Int64(chunkOverhead) else { return nil }
        return fullChunks * Int64(Self.cleartextChunkSize) + remainder - Int64(chunkOverhead)
    }

    func ciphertextSize(cleartextSize: Int64) -> Int64 {
        let fullChunks = cleartextSize / Int64(Self.cleartextChunkSize)
        let remainder = cleartextSize % Int64(Self.cleartextChunkSize)
        let chunks = fullChunks + (remainder > 0 ? 1 : 0)
        return Int64(headerSize) + cleartextSize + chunks * Int64(chunkOverhead)
    }

    // MARK: - Folder ids and names

    /// Where a folder's contents live: `d/<2 chars>/<30 chars>`. The root
    /// folder's id is the empty string.
    func directoryPath(forDirId dirId: String) throws -> String {
        let hash = try hashDirId(Array(dirId.utf8))
        return "d/\(hash.prefix(2))/\(hash.dropFirst(2))"
    }

    func hashDirId(_ dirId: [UInt8]) throws -> String {
        let encrypted = try CryptomatorPrimitives.sivEncrypt(
            ctrKey: masterkey.encryptionKey, macKey: masterkey.macKey,
            plaintext: dirId, associatedData: []
        )
        return CryptomatorPrimitives.base32(CryptomatorPrimitives.sha1(encrypted))
    }

    /// The encrypted name, without the `.c9r` extension.
    func encryptName(_ name: String, parentDirId: String) throws -> String {
        let cleartext = Array(name.precomposedStringWithCanonicalMapping.utf8)
        let encrypted = try CryptomatorPrimitives.sivEncrypt(
            ctrKey: masterkey.encryptionKey, macKey: masterkey.macKey,
            plaintext: cleartext, associatedData: [Array(parentDirId.utf8)]
        )
        return CryptomatorPrimitives.base64URL(encrypted)
    }

    /// `encryptedName` without its `.c9r` extension.
    func decryptName(_ encryptedName: String, parentDirId: String) throws -> String {
        guard let ciphertext = CryptomatorPrimitives.decodeBase64URL(encryptedName) else {
            throw CryptomatorPrimitives.Failure.invalidParameter("not base64url")
        }
        let cleartext = try CryptomatorPrimitives.sivDecrypt(
            ctrKey: masterkey.encryptionKey, macKey: masterkey.macKey,
            ciphertext: ciphertext, associatedData: [Array(parentDirId.utf8)]
        )
        guard let name = String(bytes: cleartext, encoding: .utf8) else {
            throw CryptomatorPrimitives.Failure.invalidParameter("name is not UTF-8")
        }
        return name
    }

    /// A `.c9s` folder's name for a name too long to keep: base64url of the
    /// SHA-1 of the full encrypted name, `.c9r` included.
    static func shortenedName(forLongName longName: String) -> String {
        CryptomatorPrimitives.base64URL(CryptomatorPrimitives.sha1(Array(longName.utf8))) + ".c9s"
    }

    // MARK: - File header

    struct FileHeader: Sendable, Equatable {
        let nonce: [UInt8]
        let contentKey: [UInt8]
    }

    func createHeader() throws -> FileHeader {
        FileHeader(nonce: try random(headerNonceSize), contentKey: try random(32))
    }

    func encryptHeader(_ header: FileHeader) throws -> [UInt8] {
        let payload = [UInt8](repeating: 0xFF, count: 8) + header.contentKey
        switch cipherCombo {
        case .sivGcm:
            let sealed = try AES.GCM.seal(payload, using: SymmetricKey(data: masterkey.encryptionKey), nonce: AES.GCM.Nonce(data: header.nonce))
            return header.nonce + Array(sealed.ciphertext) + Array(sealed.tag)
        case .sivCtrMac:
            let ciphertext = try CryptomatorPrimitives.aesCtr(key: masterkey.encryptionKey, iv: header.nonce, data: payload)
            let mac = CryptomatorPrimitives.hmacSHA256(key: masterkey.macKey, data: header.nonce + ciphertext)
            return header.nonce + ciphertext + mac
        }
    }

    func decryptHeader(_ bytes: [UInt8]) throws -> FileHeader {
        guard bytes.count == headerSize else { throw CryptomatorPrimitives.Failure.invalidParameter("header too short") }
        let nonce = Array(bytes[0..<headerNonceSize])
        let payload: [UInt8]
        switch cipherCombo {
        case .sivGcm:
            let ciphertext = bytes[headerNonceSize..<(headerNonceSize + 40)]
            let tag = bytes[(headerNonceSize + 40)...]
            do {
                let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce), ciphertext: ciphertext, tag: tag)
                payload = Array(try AES.GCM.open(box, using: SymmetricKey(data: masterkey.encryptionKey)))
            } catch {
                throw CryptomatorPrimitives.Failure.unauthentic
            }
        case .sivCtrMac:
            let ciphertext = Array(bytes[headerNonceSize..<(headerNonceSize + 40)])
            let mac = Array(bytes[(headerNonceSize + 40)...])
            let expected = CryptomatorPrimitives.hmacSHA256(key: masterkey.macKey, data: nonce + ciphertext)
            guard CryptomatorPrimitives.constantTimeEquals(expected, mac) else { throw CryptomatorPrimitives.Failure.unauthentic }
            payload = try CryptomatorPrimitives.aesCtr(key: masterkey.encryptionKey, iv: nonce, data: ciphertext)
        }
        return FileHeader(nonce: nonce, contentKey: Array(payload[8...]))
    }

    // MARK: - Chunks

    private static func chunkNumberBytes(_ number: UInt64) -> [UInt8] {
        withUnsafeBytes(of: number.bigEndian) { Array($0) }
    }

    func encryptChunk(_ cleartext: [UInt8], number: UInt64, header: FileHeader) throws -> [UInt8] {
        let nonce = try random(chunkNonceSize)
        switch cipherCombo {
        case .sivGcm:
            let aad = Self.chunkNumberBytes(number) + header.nonce
            let sealed = try AES.GCM.seal(cleartext, using: SymmetricKey(data: header.contentKey), nonce: AES.GCM.Nonce(data: nonce), authenticating: aad)
            return nonce + Array(sealed.ciphertext) + Array(sealed.tag)
        case .sivCtrMac:
            let ciphertext = try CryptomatorPrimitives.aesCtr(key: header.contentKey, iv: nonce, data: cleartext)
            let mac = CryptomatorPrimitives.hmacSHA256(
                key: masterkey.macKey,
                data: header.nonce + Self.chunkNumberBytes(number) + nonce + ciphertext
            )
            return nonce + ciphertext + mac
        }
    }

    func decryptChunk(_ bytes: [UInt8], number: UInt64, header: FileHeader) throws -> [UInt8] {
        guard bytes.count >= chunkOverhead else { throw CryptomatorPrimitives.Failure.invalidParameter("chunk too short") }
        let nonce = Array(bytes[0..<chunkNonceSize])
        let ciphertextEnd = bytes.count - chunkTagSize
        switch cipherCombo {
        case .sivGcm:
            let aad = Self.chunkNumberBytes(number) + header.nonce
            do {
                let box = try AES.GCM.SealedBox(
                    nonce: AES.GCM.Nonce(data: nonce),
                    ciphertext: bytes[chunkNonceSize..<ciphertextEnd],
                    tag: bytes[ciphertextEnd...]
                )
                return Array(try AES.GCM.open(box, using: SymmetricKey(data: header.contentKey), authenticating: aad))
            } catch {
                throw CryptomatorPrimitives.Failure.unauthentic
            }
        case .sivCtrMac:
            let ciphertext = Array(bytes[chunkNonceSize..<ciphertextEnd])
            let expected = CryptomatorPrimitives.hmacSHA256(
                key: masterkey.macKey,
                data: header.nonce + Self.chunkNumberBytes(number) + nonce + ciphertext
            )
            guard CryptomatorPrimitives.constantTimeEquals(expected, Array(bytes[ciphertextEnd...])) else {
                throw CryptomatorPrimitives.Failure.unauthentic
            }
            return try CryptomatorPrimitives.aesCtr(key: header.contentKey, iv: nonce, data: ciphertext)
        }
    }

    // MARK: - Whole files

    /// Decrypts a file, a chunk at a time, so a large one never sits in memory.
    /// Every chunk is authenticated with its number, so chunks can't be
    /// swapped or altered. (As in Cryptomator itself, format 8 can't tell a
    /// file cut off exactly at a chunk boundary from a shorter file.)
    func decryptFile(from source: URL, to destination: URL, onChunk: ((Int64) -> Void)? = nil) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let output = try FileHandle(forWritingTo: destination)
        var finished = false
        defer {
            try? output.close()
            if !finished { try? FileManager.default.removeItem(at: destination) }
        }

        let headerBytes = try input.read(upToCount: headerSize).map(Array.init) ?? []
        let header = try decryptHeader(headerBytes)
        var number: UInt64 = 0
        while true {
            guard let data = try input.read(upToCount: ciphertextChunkSize), !data.isEmpty else { break }
            let cleartext = try decryptChunk(Array(data), number: number, header: header)
            try output.write(contentsOf: cleartext)
            onChunk?(Int64(data.count))
            number += 1
        }
        finished = true
    }

    func encryptFile(from source: URL, to destination: URL, onChunk: ((Int64) -> Void)? = nil) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let output = try FileHandle(forWritingTo: destination)
        var finished = false
        defer {
            try? output.close()
            if !finished { try? FileManager.default.removeItem(at: destination) }
        }

        let header = try createHeader()
        try output.write(contentsOf: try encryptHeader(header))
        var number: UInt64 = 0
        while true {
            guard let data = try input.read(upToCount: Self.cleartextChunkSize), !data.isEmpty else { break }
            try output.write(contentsOf: try encryptChunk(Array(data), number: number, header: header))
            onChunk?(Int64(data.count))
            number += 1
        }
        finished = true
    }
}
