import CryptoKit
import Foundation
import Security

extension CryptomatorVaultProvider {

    /// scrypt cost of a new vault's masterkey file: Cryptomator's own.
    public static let defaultScryptCost = 32768

    /// Creates a new, empty vault in a new folder `vaultPath` on the account
    /// and returns it unlocked.
    ///
    /// The vault is laid out as Cryptomator 1.6 and later lay one out —
    /// format 8, `SIV_GCM`, names shortened past 220 characters, the
    /// masterkey file protected by scrypt — so Cryptomator opens it on any
    /// device. The folder must not exist yet: a vault is never written over
    /// something else. If a step fails, what was written is removed again.
    /// Not every service can hold a vault: see `canHoldVaults`.
    public static func create(
        inner: any CloudProvider,
        vaultPath: String,
        passphrase: String,
        scryptCost: Int = defaultScryptCost
    ) async throws -> CryptomatorVaultProvider {
        let root = normalized(vaultPath)
        guard root != "/" else { throw CloudProviderError.commandFailed(L10n.text("A vault needs a folder of its own.")) }
        guard inner.providerType.canHoldVaults else {
            throw CryptomatorVaultError.serviceCannotHoldVaults(inner.providerType.displayName)
        }

        let masterkey = CryptomatorMasterkey(encryptionKey: try randomBytes(32), macKey: try randomBytes(32))
        let salt = try randomBytes(8)
        let masterkeyFile = try await Task.detached(priority: .userInitiated) {
            try CryptomatorMasterkeyFile.make(masterkey: masterkey, passphrase: passphrase, salt: salt, scryptCost: scryptCost)
        }.value
        let token = CryptomatorVaultConfig.makeToken(masterkey: masterkey, jti: UUID().uuidString.lowercased())
        let config = try CryptomatorVaultConfig.verify(try CryptomatorVaultConfig.decode(token), masterkey: masterkey)
        let provider = CryptomatorVaultProvider(
            inner: inner, vaultPath: root, config: config,
            cryptor: CryptomatorCryptor(masterkey: masterkey, cipherCombo: config.cipherCombo)
        )

        // Creating the folder is the check that nothing is there yet.
        try await inner.createDirectory(at: root)
        do {
            try await provider.writeNewVault(masterkeyFile: masterkeyFile, token: token)
        } catch {
            try? await inner.deleteItem(at: root)
            throw error
        }
        return provider
    }

    private func writeNewVault(masterkeyFile: Data, token: String) async throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileFluss-Cryptomator", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let masterkeyURL = scratch.appendingPathComponent("masterkey.cryptomator")
        try masterkeyFile.write(to: masterkeyURL)
        try await inner.uploadFile(from: masterkeyURL, to: Self.join(vaultPath, config.masterkeyFileName))

        let configURL = scratch.appendingPathComponent(CryptomatorVaultConfig.fileName)
        try Data(token.utf8).write(to: configURL)
        try await inner.uploadFile(from: configURL, to: Self.join(vaultPath, CryptomatorVaultConfig.fileName))

        // The root folder: id "", its d/ folder, and its (empty) id backup.
        let rootContent = Self.join(vaultPath, try cryptor.directoryPath(forDirId: ""))
        let dPath = Self.join(vaultPath, "d")
        try await inner.createDirectory(at: dPath)
        try await inner.createDirectory(at: Self.parent(of: rootContent))
        try await inner.createDirectory(at: rootContent)
        let emptyURL = scratch.appendingPathComponent("empty")
        let backupURL = scratch.appendingPathComponent("dirid.c9r")
        try Data().write(to: emptyURL)
        try cryptor.encryptFile(from: emptyURL, to: backupURL)
        try await inner.uploadFile(from: backupURL, to: Self.join(rootContent, "dirid.c9r"))
    }

    private static func randomBytes(_ count: Int) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        guard status == errSecSuccess else { throw CryptomatorPrimitives.Failure.cipherFailed(status) }
        return bytes
    }
}

extension CryptomatorMasterkeyFile {
    /// A masterkey file as Cryptomator writes it: both keys wrapped with a
    /// scrypt-derived key, `version` 999 (the format lives in the vault
    /// configuration since format 8) and its MAC.
    static func make(masterkey: CryptomatorMasterkey, passphrase: String, salt: [UInt8], scryptCost: Int) throws -> Data {
        let password = Array(passphrase.precomposedStringWithCanonicalMapping.utf8)
        let kek = try CryptomatorScrypt.derive(password: password, salt: salt, n: scryptCost, r: 8, p: 1, length: 32)
        let version = 999
        let versionBytes = withUnsafeBytes(of: UInt32(version).bigEndian) { Array($0) }
        let file = CryptomatorMasterkeyFile(
            version: version,
            scryptSalt: Data(salt).base64EncodedString(),
            scryptCostParam: scryptCost,
            scryptBlockSize: 8,
            primaryMasterKey: Data(try CryptomatorPrimitives.aesKeyWrap(kek: kek, key: masterkey.encryptionKey)).base64EncodedString(),
            hmacMasterKey: Data(try CryptomatorPrimitives.aesKeyWrap(kek: kek, key: masterkey.macKey)).base64EncodedString(),
            versionMac: Data(CryptomatorPrimitives.hmacSHA256(key: masterkey.macKey, data: versionBytes)).base64EncodedString()
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted]
        return try encoder.encode(file)
    }
}

extension CryptomatorVaultConfig {
    /// A new vault's configuration: format 8, `SIV_GCM`, shortening past
    /// 220 characters, its key in `masterkey.cryptomator`, signed HS256 with
    /// both keys.
    static func makeToken(masterkey: CryptomatorMasterkey, jti: String) -> String {
        let header = #"{"kid":"masterkeyfile:masterkey.cryptomator","typ":"JWT","alg":"HS256"}"#
        let payload = #"{"jti":"\#(jti)","format":8,"cipherCombo":"SIV_GCM","shorteningThreshold":220}"#
        let signingInput = CryptomatorPrimitives.base64URL(Array(header.utf8), padded: false)
            + "." + CryptomatorPrimitives.base64URL(Array(payload.utf8), padded: false)
        let signature = HMAC<SHA256>.authenticationCode(for: Data(signingInput.utf8), using: SymmetricKey(data: masterkey.rawKey))
        return signingInput + "." + CryptomatorPrimitives.base64URL(Array(signature), padded: false)
    }
}
