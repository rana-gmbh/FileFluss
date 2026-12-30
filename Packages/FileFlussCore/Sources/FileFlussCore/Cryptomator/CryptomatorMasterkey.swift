import CryptoKit
import Foundation

/// The two 256-bit keys a vault is encrypted with.
public struct CryptomatorMasterkey: Sendable, Equatable {
    let encryptionKey: [UInt8]
    let macKey: [UInt8]

    init(encryptionKey: [UInt8], macKey: [UInt8]) {
        self.encryptionKey = encryptionKey
        self.macKey = macKey
    }

    /// Both keys together, which is what signs the vault configuration.
    var rawKey: [UInt8] { encryptionKey + macKey }
}

/// Why a vault couldn't be opened, in words for the person opening it.
public enum CryptomatorVaultError: LocalizedError, Equatable {
    case wrongPassphrase
    case notAVault
    case unsupportedFormat(Int)
    case unsupportedCipherCombo(String)
    case unsupportedKeyLoader(String)
    case damagedConfiguration
    case damagedMasterkeyFile
    case damagedFile(String)
    case vaultGone
    case serviceCannotHoldVaults(String)

    public var errorDescription: String? {
        switch self {
        case .wrongPassphrase:
            return L10n.text("The vault password is wrong.")
        case .notAVault:
            return L10n.text("This folder is not a Cryptomator vault.")
        case .unsupportedFormat(let format):
            return L10n.format("This vault uses Cryptomator vault format %d. FileFluss can open format 8 vaults, made by Cryptomator 1.6 or later.", format)
        case .unsupportedCipherCombo(let combo):
            return L10n.format("This vault uses an encryption mode FileFluss doesn't know (%@).", combo)
        case .unsupportedKeyLoader:
            return L10n.text("This vault's key is kept by Cryptomator Hub. FileFluss can only open vaults that are unlocked with a password.")
        case .damagedConfiguration:
            return L10n.text("The vault's configuration file (vault.cryptomator) is damaged or doesn't match its masterkey.")
        case .damagedMasterkeyFile:
            return L10n.text("The vault's masterkey file (masterkey.cryptomator) is damaged.")
        case .damagedFile(let name):
            return L10n.format("“%@” in the vault is damaged or was changed outside Cryptomator.", name)
        case .vaultGone:
            return L10n.text("The vault was renamed, moved or deleted while something was being written into it.")
        case .serviceCannotHoldVaults(let service):
            return L10n.format("%@ doesn't accept the folder names a Cryptomator vault needs, so no vault can be created there.", service)
        }
    }
}

/// `masterkey.cryptomator`: both keys, wrapped with a key derived from the
/// passphrase by scrypt.
struct CryptomatorMasterkeyFile: Codable, Sendable {
    let version: Int
    let scryptSalt: String
    let scryptCostParam: Int
    let scryptBlockSize: Int
    let primaryMasterKey: String
    let hmacMasterKey: String
    let versionMac: String

    static func parse(_ data: Data) throws -> CryptomatorMasterkeyFile {
        do {
            return try JSONDecoder().decode(CryptomatorMasterkeyFile.self, from: data)
        } catch {
            throw CryptomatorVaultError.damagedMasterkeyFile
        }
    }

    /// Unlocks the keys. The passphrase is tried as Unicode NFC first,
    /// which is how Cryptomator's own apps hand it over, then exactly as
    /// typed.
    func unlock(passphrase: String, pepper: [UInt8] = []) throws -> CryptomatorMasterkey {
        let nfc = passphrase.precomposedStringWithCanonicalMapping
        do {
            return try unlock(passphraseBytes: Array(nfc.utf8), pepper: pepper)
        } catch CryptomatorVaultError.wrongPassphrase where nfc != passphrase {
            return try unlock(passphraseBytes: Array(passphrase.utf8), pepper: pepper)
        }
    }

    private func unlock(passphraseBytes: [UInt8], pepper: [UInt8]) throws -> CryptomatorMasterkey {
        guard let salt = CryptomatorPrimitives.decodeBase64(scryptSalt),
              let wrappedEncryption = CryptomatorPrimitives.decodeBase64(primaryMasterKey),
              let wrappedMac = CryptomatorPrimitives.decodeBase64(hmacMasterKey),
              let storedVersionMac = CryptomatorPrimitives.decodeBase64(versionMac) else {
            throw CryptomatorVaultError.damagedMasterkeyFile
        }
        let kek: [UInt8]
        do {
            kek = try CryptomatorScrypt.derive(
                password: passphraseBytes, salt: salt + pepper,
                n: scryptCostParam, r: scryptBlockSize, p: 1, length: 32
            )
        } catch {
            throw CryptomatorVaultError.damagedMasterkeyFile
        }
        let encryptionKey: [UInt8]
        let macKey: [UInt8]
        do {
            encryptionKey = try CryptomatorPrimitives.aesKeyUnwrap(kek: kek, wrapped: wrappedEncryption)
            macKey = try CryptomatorPrimitives.aesKeyUnwrap(kek: kek, wrapped: wrappedMac)
        } catch CryptomatorPrimitives.Failure.unauthentic {
            throw CryptomatorVaultError.wrongPassphrase
        } catch {
            throw CryptomatorVaultError.damagedMasterkeyFile
        }
        guard encryptionKey.count == 32, macKey.count == 32 else { throw CryptomatorVaultError.damagedMasterkeyFile }

        let versionBytes = withUnsafeBytes(of: UInt32(truncatingIfNeeded: version).bigEndian) { Array($0) }
        let expectedMac = CryptomatorPrimitives.hmacSHA256(key: macKey, data: versionBytes)
        guard CryptomatorPrimitives.constantTimeEquals(expectedMac, storedVersionMac) else {
            throw CryptomatorVaultError.damagedMasterkeyFile
        }
        return CryptomatorMasterkey(encryptionKey: encryptionKey, macKey: macKey)
    }
}

/// `vault.cryptomator`: a JWT, signed with the masterkey, saying how the
/// vault is laid out and where its key comes from.
struct CryptomatorVaultConfig: Sendable, Equatable {
    enum CipherCombo: String, Sendable {
        case sivGcm = "SIV_GCM"
        case sivCtrMac = "SIV_CTRMAC"
    }

    let format: Int
    let shorteningThreshold: Int
    let cipherCombo: CipherCombo
    /// The masterkey file's name, relative to the vault, from the key id
    /// `masterkeyfile:<name>`.
    let masterkeyFileName: String

    /// The parts of the token, before its signature is checked: which key
    /// to load depends on them.
    struct Unverified {
        let headerAndPayload: [UInt8]
        let signature: [UInt8]
        let algorithm: String
        let keyId: String
        let payload: [String: Any]
    }

    static let fileName = "vault.cryptomator"

    static func decode(_ token: String) throws -> Unverified {
        let parts = token.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let headerData = CryptomatorPrimitives.decodeBase64URL(String(parts[0])),
              let payloadData = CryptomatorPrimitives.decodeBase64URL(String(parts[1])),
              let signature = CryptomatorPrimitives.decodeBase64URL(String(parts[2])),
              let header = try? JSONSerialization.jsonObject(with: Data(headerData)) as? [String: Any],
              let payload = try? JSONSerialization.jsonObject(with: Data(payloadData)) as? [String: Any],
              let algorithm = header["alg"] as? String else {
            throw CryptomatorVaultError.damagedConfiguration
        }
        return Unverified(
            headerAndPayload: Array("\(parts[0]).\(parts[1])".utf8),
            signature: signature,
            algorithm: algorithm,
            keyId: header["kid"] as? String ?? "",
            payload: payload
        )
    }

    /// The masterkey file a token names, or why it can't be opened with a passphrase.
    static func masterkeyFileName(of unverified: Unverified) throws -> String {
        let prefix = "masterkeyfile:"
        guard unverified.keyId.hasPrefix(prefix) else {
            throw CryptomatorVaultError.unsupportedKeyLoader(unverified.keyId)
        }
        let name = String(unverified.keyId.dropFirst(prefix.count))
        // A plain file name beside vault.cryptomator; nothing that climbs out.
        guard !name.isEmpty, !name.contains("/"), !name.contains("\\"), name != ".", name != ".." else {
            throw CryptomatorVaultError.damagedConfiguration
        }
        return name
    }

    static func verify(_ unverified: Unverified, masterkey: CryptomatorMasterkey) throws -> CryptomatorVaultConfig {
        let key = SymmetricKey(data: masterkey.rawKey)
        let valid: Bool
        switch unverified.algorithm {
        case "HS256": valid = HMAC<SHA256>.isValidAuthenticationCode(unverified.signature, authenticating: unverified.headerAndPayload, using: key)
        case "HS384": valid = HMAC<SHA384>.isValidAuthenticationCode(unverified.signature, authenticating: unverified.headerAndPayload, using: key)
        case "HS512": valid = HMAC<SHA512>.isValidAuthenticationCode(unverified.signature, authenticating: unverified.headerAndPayload, using: key)
        default: valid = false
        }
        guard valid else { throw CryptomatorVaultError.damagedConfiguration }

        let payload = unverified.payload
        guard let format = payload["format"] as? Int else { throw CryptomatorVaultError.damagedConfiguration }
        guard format == 8 else { throw CryptomatorVaultError.unsupportedFormat(format) }
        let comboName = payload["cipherCombo"] as? String ?? ""
        guard let combo = CipherCombo(rawValue: comboName) else {
            throw CryptomatorVaultError.unsupportedCipherCombo(comboName)
        }
        let threshold = payload["shorteningThreshold"] as? Int ?? 220
        guard threshold >= 36 else { throw CryptomatorVaultError.damagedConfiguration }
        return CryptomatorVaultConfig(
            format: format,
            shorteningThreshold: threshold,
            cipherCombo: combo,
            masterkeyFileName: try masterkeyFileName(of: unverified)
        )
    }
}
