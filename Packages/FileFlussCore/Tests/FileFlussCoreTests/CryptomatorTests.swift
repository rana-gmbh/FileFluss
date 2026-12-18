import CryptoKit
import Foundation
import Testing
@testable import FileFlussCore

/// Known answers come from Cryptomator's own test suites (cryptolib-swift,
/// which checks itself against the Java cryptolib) and from the RFCs, so
/// these tests pin FileFluss to what Cryptomator writes, not to itself.
@Suite("Cryptomator primitives")
struct CryptomatorPrimitiveTests {

    @Test("CMAC matches RFC 4493")
    func cmac() throws {
        let key = hex("2b7e151628aed2a6abf7158809cf4f3c")
        let message = hex("6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e5130c81c46a35ce411e5fbc1191a0a52eff69f2445df4f9b17ad2b417be66c3710")
        #expect(try CryptomatorPrimitives.cmac(key: key, message: []) == hex("bb1d6929e95937287fa37d129b756746"))
        #expect(try CryptomatorPrimitives.cmac(key: key, message: Array(message[0..<16])) == hex("070a16b46b4d4144f79bdd9dd04a287c"))
        #expect(try CryptomatorPrimitives.cmac(key: key, message: Array(message[0..<40])) == hex("dfa66747de9ae63030ca32611497c827"))
        #expect(try CryptomatorPrimitives.cmac(key: key, message: message) == hex("51f0bebf7e3b9d92fc49741779363cfe"))
    }

    @Test("AES-SIV matches RFC 5297, one associated datum")
    func sivDeterministic() throws {
        let ctrKey = hex("f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff")
        let macKey = hex("fffefdfcfbfaf9f8f7f6f5f4f3f2f1f0")
        let ad = hex("101112131415161718191a1b1c1d1e1f2021222324252627")
        let plaintext = hex("112233445566778899aabbccddee")
        let expected = hex("85632d07c6e8f37f950acd320a2ecc9340c02b9690c4dc04daef7f6afe5c")
        let ciphertext = try CryptomatorPrimitives.sivEncrypt(ctrKey: ctrKey, macKey: macKey, plaintext: plaintext, associatedData: [ad])
        #expect(ciphertext == expected)
        #expect(try CryptomatorPrimitives.sivDecrypt(ctrKey: ctrKey, macKey: macKey, ciphertext: ciphertext, associatedData: [ad]) == plaintext)

        var tampered = ciphertext
        tampered[20] ^= 1
        #expect(throws: CryptomatorPrimitives.Failure.unauthentic) {
            try CryptomatorPrimitives.sivDecrypt(ctrKey: ctrKey, macKey: macKey, ciphertext: tampered, associatedData: [ad])
        }
    }

    @Test("AES-SIV matches RFC 5297, several associated data")
    func sivNonceBased() throws {
        let ctrKey = hex("404142434445464748494a4b4c4d4e4f")
        let macKey = hex("7f7e7d7c7b7a79787776757473727170")
        let ad1 = hex("00112233445566778899aabbccddeeffdeaddadadeaddadaffeeddccbbaa99887766554433221100")
        let ad2 = hex("102030405060708090a0")
        let nonce = hex("09f911029d74e35bd84156c5635688c0")
        let plaintext = Array("this is some plaintext to encrypt using SIV-AES".utf8)
        let expected = hex("7bdb6e3b432667eb06f4d14bff2fbd0fcb900f2fddbe404326601965c889bf17dba77ceb094fa663b7a3f748ba8af829ea64ad544a272e9c485b62a3fd5c0d")
        #expect(try CryptomatorPrimitives.sivEncrypt(ctrKey: ctrKey, macKey: macKey, plaintext: plaintext, associatedData: [ad1, ad2, nonce]) == expected)
    }

    @Test("scrypt matches RFC 7914")
    func scrypt() throws {
        #expect(try CryptomatorScrypt.derive(password: [], salt: [], n: 16, r: 1, p: 1, length: 64) == hex(
            "77d6576238657b203b19ca42c18a0497f16b4844e3074ae8dfdffa3fede21442fcd0069ded0948f8326a753a0fc81f17e8d3e0fb2e0d3628cf35e20c38d18906"
        ))
        #expect(try CryptomatorScrypt.derive(password: Array("password".utf8), salt: Array("NaCl".utf8), n: 1024, r: 8, p: 16, length: 64) == hex(
            "fdbabe1c9d3472007856e7190d01e9fe7c6ad7cbc8237830e77376634b3731622eaf30d92e22a3886ff109279d9830dac727afb94a83ee6d8360cbdfa2cc0640"
        ))
        #expect(throws: CryptomatorScrypt.Failure.invalidParameters) {
            try CryptomatorScrypt.derive(password: [], salt: [], n: 15, r: 1, p: 1, length: 32)
        }
    }

    @Test("AES key wrap round trip, and a wrong key fails")
    func keyWrap() throws {
        let kek = [UInt8](repeating: 0x55, count: 32)
        let key = [UInt8](repeating: 0x77, count: 32)
        let wrapped = try CryptomatorPrimitives.aesKeyWrap(kek: kek, key: key)
        #expect(wrapped.count == 40)
        #expect(try CryptomatorPrimitives.aesKeyUnwrap(kek: kek, wrapped: wrapped) == key)
        #expect(throws: CryptomatorPrimitives.Failure.unauthentic) {
            try CryptomatorPrimitives.aesKeyUnwrap(kek: [UInt8](repeating: 0x56, count: 32), wrapped: wrapped)
        }
    }

    @Test("base32 and base64url")
    func encodings() {
        #expect(CryptomatorPrimitives.base32(Array("foobar".utf8)) == "MZXW6YTBOI")
        #expect(CryptomatorPrimitives.decodeBase64URL("GP71XB0uM6ZWwDYeBdhucSXBPpIiDAQz2w") == CryptomatorPrimitives.decodeBase64URL("GP71XB0uM6ZWwDYeBdhucSXBPpIiDAQz2w=="))
        #expect(CryptomatorPrimitives.decodeBase64URL("GP7+XB0uM6ZWwDYeBdhucSXBPpIiDAQz2w==") == nil)
    }
}

@Suite("Cryptomator vault format")
struct CryptomatorFormatTests {

    /// cryptolib-swift's test masterkey: 32 × 0x55 and 32 × 0x77.
    static let testKey = CryptomatorMasterkey(
        encryptionKey: [UInt8](repeating: 0x55, count: 32),
        macKey: [UInt8](repeating: 0x77, count: 32)
    )

    /// Randomness that's always 0xF0, as in cryptolib-swift's fixtures.
    static func cryptor(_ combo: CryptomatorVaultConfig.CipherCombo) -> CryptomatorCryptor {
        CryptomatorCryptor(masterkey: testKey, cipherCombo: combo, random: { [UInt8](repeating: 0xF0, count: $0) })
    }

    @Test("A masterkey file unlocks with Cryptomator's test passphrase")
    func unlockMasterkeyFile() throws {
        let json = """
        {
            "version": 7,
            "scryptSalt": "AAAAAAAAAAA=",
            "scryptCostParam": 2,
            "scryptBlockSize": 8,
            "primaryMasterKey": "mM+qoQ+o0qvPTiDAZYt+flaC3WbpNAx1sTXaUzxwpy0M9Ctj6Tih/Q==",
            "hmacMasterKey": "mM+qoQ+o0qvPTiDAZYt+flaC3WbpNAx1sTXaUzxwpy0M9Ctj6Tih/Q==",
            "versionMac": "cn2sAK6l9p1/w9deJVUuW3h7br056mpv5srvALiYw+g="
        }
        """
        let file = try CryptomatorMasterkeyFile.parse(Data(json.utf8))
        let key = try file.unlock(passphrase: "asd")
        #expect(key.encryptionKey == [UInt8](repeating: 0, count: 32))
        #expect(key.macKey == [UInt8](repeating: 0, count: 32))
        #expect(throws: CryptomatorVaultError.wrongPassphrase) { try file.unlock(passphrase: "asdf") }
    }

    @Test("Folder ids hash as Cryptomator's do")
    func dirIdHash() throws {
        for combo in [CryptomatorVaultConfig.CipherCombo.sivGcm, .sivCtrMac] {
            let cryptor = Self.cryptor(combo)
            #expect(try cryptor.hashDirId([]) == "VLWEHT553J5DR7OZLRJAYDIWFCXZABOD")
            #expect(try cryptor.hashDirId(Array("918acfbd-a467-3f77-93f1-f4a44f9cfe9c".utf8)) == "7C3USOO3VU7IVQRKFMRFV3QE4VEZJECV")
            #expect(try cryptor.directoryPath(forDirId: "") == "d/VL/WEHT553J5DR7OZLRJAYDIWFCXZABOD")
        }
    }

    @Test("Names encrypt as Cryptomator's do, and only decrypt in their own folder")
    func names() throws {
        let cryptor = Self.cryptor(.sivGcm)
        #expect(try cryptor.encryptName("hello.txt", parentDirId: "foo") == "GP71XB0uM6ZWwDYeBdhucSXBPpIiDAQz2w==")
        #expect(try cryptor.decryptName("GP71XB0uM6ZWwDYeBdhucSXBPpIiDAQz2w", parentDirId: "foo") == "hello.txt")
        #expect(throws: CryptomatorPrimitives.Failure.unauthentic) {
            try cryptor.decryptName("GP71XB0uM6ZWwDYeBdhucSXBPpIiDAQz2w==", parentDirId: "bar")
        }
        // Names are encrypted in NFC, whatever form they arrive in.
        #expect(try cryptor.encryptName("Ma\u{0308}rz", parentDirId: "") == cryptor.encryptName("M\u{00E4}rz", parentDirId: ""))
    }

    @Test("A GCM file header encrypts and decrypts as Cryptomator's does")
    func gcmHeader() throws {
        let cryptor = Self.cryptor(.sivGcm)
        let expected = [UInt8](repeating: 0xF0, count: 12) + hex(
            "1c8719f03122868fdb9d9703a08608d5885896c2e6604bb9ea6431d4a05d476fe41f3231f2c0611f" + "6d42988243f21f43f644fd6df7a93f0b"
        )
        let header = try cryptor.createHeader()
        #expect(try cryptor.encryptHeader(header) == expected)
        let decrypted = try cryptor.decryptHeader(expected)
        #expect(decrypted.nonce == [UInt8](repeating: 0xF0, count: 12))
        #expect(decrypted.contentKey == [UInt8](repeating: 0xF0, count: 32))
    }

    @Test("A GCM chunk decrypts as Cryptomator's does")
    func gcmChunk() throws {
        let cryptor = Self.cryptor(.sivGcm)
        let header = CryptomatorCryptor.FileHeader(nonce: [UInt8](repeating: 0x55, count: 12), contentKey: [UInt8](repeating: 0x77, count: 32))
        let chunk = [UInt8](repeating: 0x55, count: 12) + hex("52c5ee8d7fb44ef28aec55") + hex("3cc70265e5352cb5a09a43ae0f5ca15d")
        #expect(try cryptor.decryptChunk(chunk, number: 0, header: header) == Array("hello world".utf8))
        // The chunk number is authenticated: chunk 0 can't pass as chunk 1.
        #expect(throws: CryptomatorPrimitives.Failure.unauthentic) {
            try cryptor.decryptChunk(chunk, number: 1, header: header)
        }
    }

    @Test("70,000 bytes encrypt byte for byte as in Cryptomator's fixture", arguments: [
        (CryptomatorVaultConfig.CipherCombo.sivGcm, 70152, "69c5e2f68080d9ecde94c0eb75869808635a0057126d1e46d73521d04a54ee92"),
        (CryptomatorVaultConfig.CipherCombo.sivCtrMac, 70232, "0c22b73f0e99ef06c12db5d56784977921bb69dc477f32b7aea7fc17f3590dbe"),
    ])
    func contentFixture(combo: CryptomatorVaultConfig.CipherCombo, size: Int, sha256: String) throws {
        let cryptor = Self.cryptor(combo)
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = Data((0..<70000).map { UInt8($0 % 251) })
        let source = folder.appendingPathComponent("clear")
        let encrypted = folder.appendingPathComponent("cipher")
        let roundTrip = folder.appendingPathComponent("back")
        try original.write(to: source)

        try cryptor.encryptFile(from: source, to: encrypted)
        let ciphertext = try Data(contentsOf: encrypted)
        #expect(ciphertext.count == size)
        #expect(SHA256.hash(data: ciphertext).map { String(format: "%02x", $0) }.joined() == sha256)
        #expect(cryptor.cleartextSize(ciphertextSize: Int64(size)) == 70000)
        #expect(cryptor.ciphertextSize(cleartextSize: 70000) == Int64(size))

        try cryptor.decryptFile(from: encrypted, to: roundTrip)
        #expect(try Data(contentsOf: roundTrip) == original)
    }

    @Test("Sizes: empty files, whole chunks, impossible sizes")
    func sizes() {
        let cryptor = Self.cryptor(.sivGcm)
        #expect(cryptor.cleartextSize(ciphertextSize: 68) == 0)
        #expect(cryptor.cleartextSize(ciphertextSize: 67) == nil)
        #expect(cryptor.cleartextSize(ciphertextSize: 68 + 28) == nil)
        #expect(cryptor.cleartextSize(ciphertextSize: 68 + 32768 + 28) == 32768)
        for size: Int64 in [0, 1, 32767, 32768, 32769, 1_000_000] {
            #expect(cryptor.cleartextSize(ciphertextSize: cryptor.ciphertextSize(cleartextSize: size)) == size)
        }
    }

    @Test("The vault configuration is checked against the masterkey")
    func vaultConfig() throws {
        let token = TestVault.configToken(key: Self.testKey)
        let unverified = try CryptomatorVaultConfig.decode(token)
        let config = try CryptomatorVaultConfig.verify(unverified, masterkey: Self.testKey)
        #expect(config == CryptomatorVaultConfig(format: 8, shorteningThreshold: 220, cipherCombo: .sivGcm, masterkeyFileName: "masterkey.cryptomator"))

        let otherKey = CryptomatorMasterkey(encryptionKey: [UInt8](repeating: 1, count: 32), macKey: [UInt8](repeating: 2, count: 32))
        #expect(throws: CryptomatorVaultError.damagedConfiguration) { try CryptomatorVaultConfig.verify(unverified, masterkey: otherKey) }

        let format7 = try CryptomatorVaultConfig.decode(TestVault.configToken(key: Self.testKey, format: 7))
        #expect(throws: CryptomatorVaultError.unsupportedFormat(7)) { try CryptomatorVaultConfig.verify(format7, masterkey: Self.testKey) }

        let hub = try CryptomatorVaultConfig.decode(TestVault.configToken(key: Self.testKey, keyId: "hub+https://hub.example/vaults/1"))
        #expect(throws: CryptomatorVaultError.unsupportedKeyLoader("hub+https://hub.example/vaults/1")) {
            try CryptomatorVaultConfig.masterkeyFileName(of: hub)
        }
        let escaping = try CryptomatorVaultConfig.decode(TestVault.configToken(key: Self.testKey, keyId: "masterkeyfile:../x"))
        #expect(throws: CryptomatorVaultError.damagedConfiguration) { try CryptomatorVaultConfig.masterkeyFileName(of: escaping) }
    }
}

@Suite("Cryptomator vault provider")
struct CryptomatorVaultProviderTests {

    @Test("An unlocked vault lists, sizes and downloads its files decrypted")
    func readsVault() async throws {
        let cloud = MemoryCloud()
        let vault = try TestVault(cloud: cloud, root: "/Backups/Vault", passphrase: "correct horse")
        let report = Data("Quarterly figures".utf8)
        let big = Data((0..<100_000).map { UInt8($0 % 253) })
        let longName = String(repeating: "Langer Dateiname ", count: 10) + "Ende.txt"
        try vault.addFolder("/Rechnungen")
        try vault.addFolder("/Rechnungen/2026")
        try vault.addFile("/Bericht.txt", report)
        try vault.addFile("/Rechnungen/2026/März.pdf", big)
        try vault.addFile("/Rechnungen/Leer.txt", Data())
        try vault.addFile("/\(longName)", report)
        try vault.addFolder("/\(String(repeating: "Ordner mit langem Namen ", count: 8))")
        // What a sync client might leave in a vault folder.
        cloud.put("/Backups/Vault/\(try vault.cryptor.directoryPath(forDirId: ""))/desktop.ini", Data("x".utf8))

        let provider = try await CryptomatorVaultProvider.unlock(inner: cloud, vaultPath: "/Backups/Vault/", passphrase: "correct horse")

        let root = try await provider.listDirectory(at: "/")
        #expect(Set(root.map(\.name)) == ["Rechnungen", "Bericht.txt", longName, String(repeating: "Ordner mit langem Namen ", count: 8)])
        #expect(root.first { $0.name == "Bericht.txt" }?.size == Int64(report.count))
        #expect(root.first { $0.name == "Rechnungen" }?.isDirectory == true)
        #expect(root.first { $0.name == longName }?.size == Int64(report.count))
        #expect(root.first { $0.name.hasPrefix("Ordner") }?.isDirectory == true)

        let year = try await provider.listDirectory(at: "/Rechnungen/2026")
        #expect(year.map(\.path) == ["/Rechnungen/2026/März.pdf"])
        #expect(year.first?.size == Int64(big.count))

        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appendingPathComponent("März.pdf")
        // A decomposed "ä", as a Mac file name may arrive, finds the same file.
        try await provider.downloadFile(remotePath: "/Rechnungen/2026/Ma\u{0308}rz.pdf", to: target)
        #expect(try Data(contentsOf: target) == big)

        let longTarget = folder.appendingPathComponent("long")
        try await provider.downloadFile(remotePath: "/\(longName)", to: longTarget)
        #expect(try Data(contentsOf: longTarget) == report)

        let emptyTarget = folder.appendingPathComponent("empty")
        try await provider.downloadFile(remotePath: "/Rechnungen/Leer.txt", to: emptyTarget)
        #expect(try Data(contentsOf: emptyTarget).isEmpty)

        #expect(try await provider.getFileMetadata(at: "/Rechnungen/2026/März.pdf").size == Int64(big.count))
        #expect(try await provider.folderSize(at: "/") == Int64(report.count * 2 + big.count))
    }

    @Test("A wrong password, a missing vault and a tampered file say so")
    func failures() async throws {
        let cloud = MemoryCloud()
        let vault = try TestVault(cloud: cloud, root: "/Vault", passphrase: "geheim")
        try vault.addFile("/a.txt", Data(repeating: 7, count: 5000))

        await #expect(throws: CryptomatorVaultError.wrongPassphrase) {
            _ = try await CryptomatorVaultProvider.unlock(inner: cloud, vaultPath: "/Vault", passphrase: "Geheim")
        }
        await #expect(throws: CryptomatorVaultError.notAVault) {
            _ = try await CryptomatorVaultProvider.unlock(inner: cloud, vaultPath: "/Elsewhere", passphrase: "geheim")
        }

        let provider = try await CryptomatorVaultProvider.unlock(inner: cloud, vaultPath: "/Vault", passphrase: "geheim")
        let node = try await provider.ciphertextNode(for: "/a.txt")
        var bytes = try #require(cloud.data(at: node.path))
        bytes[200] ^= 0x01
        cloud.put(node.path, bytes)
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appendingPathComponent("a.txt")
        await #expect(throws: CryptomatorVaultError.damagedFile("a.txt")) {
            try await provider.downloadFile(remotePath: "/a.txt", to: target)
        }
        // Nothing half-decrypted is left behind.
        #expect(!FileManager.default.fileExists(atPath: target.path))

        await #expect(throws: CloudProviderError.self) {
            _ = try await provider.listDirectory(at: "/missing")
        }
    }

    @Test("A vault root is recognised from its listing")
    func looksLikeVault() {
        func item(_ name: String, folder: Bool) -> CloudFileItem {
            CloudFileItem(id: name, name: name, path: "/" + name, isDirectory: folder, size: 0, modificationDate: .distantPast, checksum: nil)
        }
        #expect(CryptomatorVaultProvider.looksLikeVault([item("vault.cryptomator", folder: false), item("masterkey.cryptomator", folder: false), item("d", folder: true)]))
        #expect(!CryptomatorVaultProvider.looksLikeVault([item("vault.cryptomator", folder: false)]))
        #expect(!CryptomatorVaultProvider.looksLikeVault([item("d", folder: true), item("notes.txt", folder: false)]))
    }
}

// MARK: - Helpers

private func hex(_ string: String) -> [UInt8] {
    var bytes = [UInt8]()
    var index = string.startIndex
    while index < string.endIndex {
        let next = string.index(index, offsetBy: 2)
        bytes.append(UInt8(string[index..<next], radix: 16)!)
        index = next
    }
    return bytes
}

func temporaryFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("CryptomatorTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Builds a format 8 vault the way Cryptomator lays one out, in a `MemoryCloud`.
/// The primitives it uses are the ones the tests above pin to Cryptomator's.
struct TestVault {
    let cloud: MemoryCloud
    let root: String
    let cryptor: CryptomatorCryptor
    private let dirIds = TestVaultBox<[String: String]>(["/": ""])

    static let masterkey = CryptomatorMasterkey(
        encryptionKey: (0..<32).map { UInt8($0) },
        macKey: (0..<32).map { UInt8(200 - $0) }
    )

    init(cloud: MemoryCloud, root: String, passphrase: String) throws {
        self.cloud = cloud
        self.root = root
        self.cryptor = CryptomatorCryptor(masterkey: Self.masterkey, cipherCombo: .sivGcm)

        // Small scrypt cost: the tests are about the format, not the cost.
        let salt = [UInt8](repeating: 9, count: 8)
        let kek = try CryptomatorScrypt.derive(password: Array(passphrase.utf8), salt: salt, n: 1024, r: 8, p: 1, length: 32)
        let versionMac = CryptomatorPrimitives.hmacSHA256(key: Self.masterkey.macKey, data: [0, 0, 0x03, 0xE7])
        let masterkeyFile: [String: Any] = [
            "version": 999,
            "scryptSalt": Data(salt).base64EncodedString(),
            "scryptCostParam": 1024,
            "scryptBlockSize": 8,
            "primaryMasterKey": Data(try CryptomatorPrimitives.aesKeyWrap(kek: kek, key: Self.masterkey.encryptionKey)).base64EncodedString(),
            "hmacMasterKey": Data(try CryptomatorPrimitives.aesKeyWrap(kek: kek, key: Self.masterkey.macKey)).base64EncodedString(),
            "versionMac": Data(versionMac).base64EncodedString(),
        ]
        cloud.put("\(root)/masterkey.cryptomator", try JSONSerialization.data(withJSONObject: masterkeyFile))
        cloud.put("\(root)/vault.cryptomator", Data(Self.configToken(key: Self.masterkey).utf8))
        cloud.makeFolder("\(root)/\(try cryptor.directoryPath(forDirId: ""))")
    }

    static func configToken(key: CryptomatorMasterkey, format: Int = 8, keyId: String = "masterkeyfile:masterkey.cryptomator") -> String {
        let header = #"{"kid":"\#(keyId)","typ":"JWT","alg":"HS256"}"#
        let payload = #"{"jti":"ce7a6f4f-1d3c-4b2e-9d0c-1b2a3c4d5e6f","format":\#(format),"cipherCombo":"SIV_GCM","shorteningThreshold":220}"#
        let signingInput = CryptomatorPrimitives.base64URL(Array(header.utf8), padded: false) + "." + CryptomatorPrimitives.base64URL(Array(payload.utf8), padded: false)
        let signature = HMAC<SHA256>.authenticationCode(for: Data(signingInput.utf8), using: SymmetricKey(data: key.rawKey))
        return signingInput + "." + CryptomatorPrimitives.base64URL(Array(signature), padded: false)
    }

    private func node(for path: String) throws -> (node: String, shortened: Bool, longName: String) {
        let parent = (path as NSString).deletingLastPathComponent
        let parentDirId = try #require(dirIds.value[parent.isEmpty ? "/" : parent])
        let folder = "\(root)/\(try cryptor.directoryPath(forDirId: parentDirId))"
        let longName = try cryptor.encryptName((path as NSString).lastPathComponent, parentDirId: parentDirId) + ".c9r"
        if longName.count > 220 {
            return ("\(folder)/\(CryptomatorCryptor.shortenedName(forLongName: longName))", true, longName)
        }
        return ("\(folder)/\(longName)", false, longName)
    }

    func addFolder(_ path: String) throws {
        let dirId = UUID().uuidString.lowercased()
        let target = try node(for: path)
        cloud.put("\(target.node)/dir.c9r", Data(dirId.utf8))
        if target.shortened { cloud.put("\(target.node)/name.c9s", Data(target.longName.utf8)) }
        let content = "\(root)/\(try cryptor.directoryPath(forDirId: dirId))"
        cloud.put("\(content)/dirid.c9r", Data(repeating: 0, count: 96))
        dirIds.value[path] = dirId
    }

    func addFile(_ path: String, _ data: Data) throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try data.write(to: folder.appendingPathComponent("clear"))
        try cryptor.encryptFile(from: folder.appendingPathComponent("clear"), to: folder.appendingPathComponent("cipher"))
        let encrypted = try Data(contentsOf: folder.appendingPathComponent("cipher"))
        let target = try node(for: path)
        if target.shortened {
            cloud.put("\(target.node)/contents.c9r", encrypted)
            cloud.put("\(target.node)/name.c9s", Data(target.longName.utf8))
        } else {
            cloud.put(target.node, encrypted)
        }
    }
}

final class TestVaultBox<Value>: @unchecked Sendable {
    var value: Value
    init(_ value: Value) { self.value = value }
}

/// A cloud account in memory: files by path, folders implied by them.
final class MemoryCloud: CloudProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: Data] = [:]
    private var folders: Set<String> = ["/"]

    var providerType: CloudProviderType { .webDAV }

    func put(_ path: String, _ data: Data) {
        lock.withLock {
            files[path] = data
            addParents(of: path)
        }
    }

    func makeFolder(_ path: String) {
        lock.withLock {
            folders.insert(path)
            addParents(of: path)
        }
    }

    func data(at path: String) -> Data? { lock.withLock { files[path] } }

    private func addParents(of path: String) {
        var parent = (path as NSString).deletingLastPathComponent
        while !parent.isEmpty, parent != "/" {
            folders.insert(parent)
            parent = (parent as NSString).deletingLastPathComponent
        }
    }

    func authenticate() async throws {}
    func disconnect() async throws {}
    var isAuthenticated: Bool { get async { true } }

    func listDirectory(at path: String) async throws -> [CloudFileItem] {
        try lock.withLock {
            guard folders.contains(path) else { throw CloudProviderError.notFound(path) }
            let prefix = path == "/" ? "/" : path + "/"
            func isChild(_ candidate: String) -> Bool {
                candidate.hasPrefix(prefix) && candidate != path && !candidate.dropFirst(prefix.count).contains("/")
            }
            let fileItems = files.filter { isChild($0.key) }.map {
                CloudFileItem(id: $0.key, name: ($0.key as NSString).lastPathComponent, path: $0.key, isDirectory: false,
                              size: Int64($0.value.count), modificationDate: .distantPast, checksum: nil)
            }
            let folderItems = folders.filter(isChild).map {
                CloudFileItem(id: $0, name: ($0 as NSString).lastPathComponent, path: $0, isDirectory: true,
                              size: 0, modificationDate: .distantPast, checksum: nil)
            }
            return fileItems + folderItems
        }
    }

    func downloadFile(remotePath: String, to localURL: URL) async throws {
        guard let data = data(at: remotePath) else { throw CloudProviderError.notFound(remotePath) }
        try data.write(to: localURL)
    }

    func uploadFile(from localURL: URL, to remotePath: String) async throws {
        let data = try Data(contentsOf: localURL)
        try lock.withLock {
            guard folders.contains((remotePath as NSString).deletingLastPathComponent) else { throw CloudProviderError.notFound(remotePath) }
            files[remotePath] = data
        }
    }

    /// Like many services, creating a folder that exists is an error, and
    /// so is creating one whose parent doesn't.
    func createDirectory(at path: String) async throws {
        try lock.withLock {
            guard !folders.contains(path) else { throw CloudProviderError.commandFailed("exists") }
            guard folders.contains((path as NSString).deletingLastPathComponent) else { throw CloudProviderError.notFound(path) }
            folders.insert(path)
        }
    }

    func deleteItem(at path: String) async throws {
        try lock.withLock {
            if files.removeValue(forKey: path) != nil { return }
            guard folders.contains(path) else { throw CloudProviderError.notFound(path) }
            folders = folders.filter { $0 != path && !$0.hasPrefix(path + "/") }
            files = files.filter { !$0.key.hasPrefix(path + "/") }
        }
    }

    func renameItem(at path: String, to newName: String) async throws {
        let target = ((path as NSString).deletingLastPathComponent as NSString).appendingPathComponent(newName)
        try lock.withLock {
            if let data = files.removeValue(forKey: path) { files[target] = data; return }
            guard folders.contains(path) else { throw CloudProviderError.notFound(path) }
            folders = Set(folders.map { $0 == path || $0.hasPrefix(path + "/") ? target + $0.dropFirst(path.count) : $0 })
            files = Dictionary(uniqueKeysWithValues: files.map { ($0.key.hasPrefix(path + "/") ? target + $0.key.dropFirst(path.count) : $0.key, $0.value) })
        }
    }

    // moveItem stays unimplemented, as on services without a move call:
    // the vault then moves items its own way.

    func getFileMetadata(at path: String) async throws -> CloudFileItem {
        let parent = (path as NSString).deletingLastPathComponent
        guard let item = try await listDirectory(at: parent.isEmpty ? "/" : parent).first(where: { $0.path == path }) else {
            throw CloudProviderError.notFound(path)
        }
        return item
    }
    func folderSize(at path: String) async throws -> Int64 { 0 }
}
