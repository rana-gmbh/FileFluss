import CommonCrypto
import CryptoKit
import Foundation

/// The building blocks of the Cryptomator vault format, written from its
/// published specification (docs.cryptomator.org, "Security Architecture")
/// and checked against the test vectors of Cryptomator's own libraries.
///
/// FileFluss doesn't link Cryptomator's libraries: they are AGPL, and this
/// package also goes into the iOS app. Everything here is either CryptoKit /
/// CommonCrypto or a short, standard construction on top of AES (CMAC, SIV,
/// CTR) and scrypt.
enum CryptomatorPrimitives {

    enum Failure: Error, Equatable {
        case invalidKeyLength
        case cipherFailed(Int32)
        case unauthentic
        case invalidParameter(String)
    }

    // MARK: - AES block

    /// Single-block AES encryption (ECB), the primitive CMAC and CTR are made of.
    /// One cryptor per key, reused for every block.
    final class AESBlock {
        private var ref: CCCryptorRef?

        init(key: [UInt8]) throws {
            guard [16, 24, 32].contains(key.count) else { throw Failure.invalidKeyLength }
            var ref: CCCryptorRef?
            let status = key.withUnsafeBytes { keyBytes in
                CCCryptorCreateWithMode(
                    CCOperation(kCCEncrypt), CCMode(kCCModeECB), CCAlgorithm(kCCAlgorithmAES),
                    CCPadding(ccNoPadding), nil, keyBytes.baseAddress, key.count,
                    nil, 0, 0, 0, &ref
                )
            }
            guard status == kCCSuccess, let ref else { throw Failure.cipherFailed(status) }
            self.ref = ref
        }

        deinit {
            if let ref { CCCryptorRelease(ref) }
        }

        /// Encrypts `count` bytes (a multiple of 16) in place.
        func encrypt(_ buffer: UnsafeMutableRawBufferPointer) throws {
            guard !buffer.isEmpty else { return }
            var moved = 0
            let status = CCCryptorUpdate(ref, buffer.baseAddress, buffer.count, buffer.baseAddress, buffer.count, &moved)
            guard status == kCCSuccess, moved == buffer.count else { throw Failure.cipherFailed(status) }
        }

        func encrypt(block: [UInt8]) throws -> [UInt8] {
            var out = block
            try out.withUnsafeMutableBytes { try encrypt($0) }
            return out
        }
    }

    // MARK: - AES-CTR

    /// AES-CTR with a 16-byte initial counter block that counts up as one
    /// 128-bit big-endian number, as Java's `AES/CTR/NoPadding` does.
    static func aesCtr(key: [UInt8], iv: [UInt8], data: [UInt8]) throws -> [UInt8] {
        guard iv.count == 16 else { throw Failure.invalidParameter("CTR needs a 16-byte counter block") }
        guard !data.isEmpty else { return [] }
        let aes = try AESBlock(key: key)
        let blocks = (data.count + 15) / 16
        var keystream = [UInt8](repeating: 0, count: blocks * 16)
        var counter = iv
        for block in 0..<blocks {
            keystream.replaceSubrange(block * 16..<(block + 1) * 16, with: counter)
            increment(&counter)
        }
        try keystream.withUnsafeMutableBytes { try aes.encrypt($0) }
        var out = data
        for i in 0..<out.count { out[i] ^= keystream[i] }
        return out
    }

    private static func increment(_ counter: inout [UInt8]) {
        var i = counter.count - 1
        while i >= 0 {
            counter[i] &+= 1
            if counter[i] != 0 { return }
            i -= 1
        }
    }

    // MARK: - CMAC (RFC 4493)

    static func cmac(key: [UInt8], message: [UInt8]) throws -> [UInt8] {
        try cmac(aes: AESBlock(key: key), message: message)
    }

    static func cmac(aes: AESBlock, message: [UInt8]) throws -> [UInt8] {
        let l = try aes.encrypt(block: [UInt8](repeating: 0, count: 16))
        let k1 = dbl(l)
        let k2 = dbl(k1)
        let blockCount = max(1, (message.count + 15) / 16)
        let lastComplete = !message.isEmpty && message.count % 16 == 0
        var x = [UInt8](repeating: 0, count: 16)
        for block in 0..<(blockCount - 1) {
            for i in 0..<16 { x[i] ^= message[block * 16 + i] }
            x = try aes.encrypt(block: x)
        }
        var last = [UInt8](repeating: 0, count: 16)
        let tail = message[((blockCount - 1) * 16)...]
        if lastComplete {
            for (i, byte) in tail.enumerated() { last[i] = byte ^ k1[i] }
        } else {
            var padded = Array(tail)
            padded.append(0x80)
            padded += [UInt8](repeating: 0, count: 16 - padded.count)
            for i in 0..<16 { last[i] = padded[i] ^ k2[i] }
        }
        for i in 0..<16 { x[i] ^= last[i] }
        return try aes.encrypt(block: x)
    }

    /// Doubling in GF(2^128), as CMAC and S2V use it.
    static func dbl(_ block: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 16)
        var carry: UInt8 = 0
        for i in stride(from: 15, through: 0, by: -1) {
            out[i] = (block[i] << 1) | carry
            carry = block[i] >> 7
        }
        if carry != 0 { out[15] ^= 0x87 }
        return out
    }

    // MARK: - AES-SIV (RFC 5297)

    /// SIV encryption: the 16-byte synthetic IV followed by the ciphertext.
    /// Cryptomator uses the encryption masterkey for CTR and the MAC
    /// masterkey for S2V.
    static func sivEncrypt(ctrKey: [UInt8], macKey: [UInt8], plaintext: [UInt8], associatedData: [[UInt8]]) throws -> [UInt8] {
        let iv = try s2v(macKey: macKey, associatedData: associatedData, plaintext: plaintext)
        let ciphertext = try aesCtr(key: ctrKey, iv: ctrIV(iv), data: plaintext)
        return iv + ciphertext
    }

    static func sivDecrypt(ctrKey: [UInt8], macKey: [UInt8], ciphertext: [UInt8], associatedData: [[UInt8]]) throws -> [UInt8] {
        guard ciphertext.count >= 16 else { throw Failure.invalidParameter("ciphertext must be at least 16 bytes") }
        let iv = Array(ciphertext[0..<16])
        let plaintext = try aesCtr(key: ctrKey, iv: ctrIV(iv), data: Array(ciphertext[16...]))
        let expected = try s2v(macKey: macKey, associatedData: associatedData, plaintext: plaintext)
        guard constantTimeEquals(expected, iv) else { throw Failure.unauthentic }
        return plaintext
    }

    private static func ctrIV(_ iv: [UInt8]) -> [UInt8] {
        var q = iv
        q[8] &= 0x7F
        q[12] &= 0x7F
        return q
    }

    private static func s2v(macKey: [UInt8], associatedData: [[UInt8]], plaintext: [UInt8]) throws -> [UInt8] {
        let aes = try AESBlock(key: macKey)
        var d = try cmac(aes: aes, message: [UInt8](repeating: 0, count: 16))
        for ad in associatedData {
            let mac = try cmac(aes: aes, message: ad)
            d = dbl(d)
            for i in 0..<16 { d[i] ^= mac[i] }
        }
        var t: [UInt8]
        if plaintext.count >= 16 {
            t = plaintext
            let offset = plaintext.count - 16
            for i in 0..<16 { t[offset + i] ^= d[i] }
        } else {
            var padded = plaintext
            padded.append(0x80)
            padded += [UInt8](repeating: 0, count: 16 - padded.count)
            t = dbl(d)
            for i in 0..<16 { t[i] ^= padded[i] }
        }
        return try cmac(aes: aes, message: t)
    }

    // MARK: - AES key wrap (RFC 3394)

    static func aesKeyUnwrap(kek: [UInt8], wrapped: [UInt8]) throws -> [UInt8] {
        guard [16, 24, 32].contains(kek.count) else { throw Failure.invalidKeyLength }
        guard wrapped.count >= 24, wrapped.count % 8 == 0 else {
            throw Failure.invalidParameter("wrapped key has an invalid length")
        }
        var out = [UInt8](repeating: 0, count: CCSymmetricUnwrappedSize(CCWrappingAlgorithm(kCCWRAPAES), wrapped.count))
        var outLength = out.count
        let status = CCSymmetricKeyUnwrap(
            CCWrappingAlgorithm(kCCWRAPAES), CCrfc3394_iv, CCrfc3394_ivLen,
            kek, kek.count, wrapped, wrapped.count, &out, &outLength
        )
        // A wrong passphrase gives a wrong KEK, and that fails the
        // unwrap's integrity check.
        guard status == kCCSuccess else { throw Failure.unauthentic }
        return Array(out.prefix(outLength))
    }

    static func aesKeyWrap(kek: [UInt8], key: [UInt8]) throws -> [UInt8] {
        guard [16, 24, 32].contains(kek.count) else { throw Failure.invalidKeyLength }
        var out = [UInt8](repeating: 0, count: CCSymmetricWrappedSize(CCWrappingAlgorithm(kCCWRAPAES), key.count))
        var outLength = out.count
        let status = CCSymmetricKeyWrap(
            CCWrappingAlgorithm(kCCWRAPAES), CCrfc3394_iv, CCrfc3394_ivLen,
            kek, kek.count, key, key.count, &out, &outLength
        )
        guard status == kCCSuccess else { throw Failure.cipherFailed(status) }
        return Array(out.prefix(outLength))
    }

    // MARK: - HMAC, SHA-1

    static func hmacSHA256(key: [UInt8], data: [UInt8]) -> [UInt8] {
        Array(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }

    static func sha1(_ data: [UInt8]) -> [UInt8] {
        Array(Insecure.SHA1.hash(data: data))
    }

    static func constantTimeEquals(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count { diff |= a[i] ^ b[i] }
        return diff == 0
    }

    // MARK: - Encodings

    private static let base32Alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".utf8)

    /// RFC 4648 base32 without padding — what Cryptomator's directory
    /// hashes use (a SHA-1 is 20 bytes, exactly 32 characters).
    static func base32(_ data: [UInt8]) -> String {
        var out = [UInt8]()
        var buffer: UInt32 = 0
        var bits = 0
        for byte in data {
            buffer = (buffer << 8) | UInt32(byte)
            bits += 8
            while bits >= 5 {
                out.append(base32Alphabet[Int((buffer >> UInt32(bits - 5)) & 0x1F)])
                bits -= 5
            }
        }
        if bits > 0 {
            out.append(base32Alphabet[Int((buffer << UInt32(5 - bits)) & 0x1F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func base64URL(_ data: [UInt8], padded: Bool = true) -> String {
        var s = Data(data).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
        if !padded { while s.hasSuffix("=") { s.removeLast() } }
        return s
    }

    /// Decodes base64url, padded or not. Characters of standard base64
    /// (`+`, `/`) are refused: a name holding them wasn't made by Cryptomator.
    static func decodeBase64URL(_ string: String) -> [UInt8]? {
        guard string.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "=") }) else {
            return nil
        }
        var s = string.replacingOccurrences(of: "=", with: "")
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        if s.count % 4 == 1 { return nil }
        while s.count % 4 != 0 { s.append("=") }
        return Data(base64Encoded: s).map(Array.init)
    }

    /// Standard base64, padded or not, as the masterkey file holds it.
    static func decodeBase64(_ string: String) -> [UInt8]? {
        var s = string.replacingOccurrences(of: "=", with: "")
        while s.count % 4 != 0 { s.append("=") }
        return Data(base64Encoded: s).map(Array.init)
    }
}
