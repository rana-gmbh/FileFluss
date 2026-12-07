import Foundation
import CryptoKit
import CommonCrypto
import Security

/// The encodings 115's own apps use where its web API isn't plain JSON.
///
/// Only an account signed in with a QR code and no AppID (the "cookie"
/// sign-in) needs them: its download links come wrapped in `M115`, and its
/// upload starts with a request wrapped in `EC115`. The Open Platform
/// sign-in uses documented JSON throughout.
///
/// Neither is secrecy: both ride inside HTTPS to 115, and their keys are
/// fixed in every 115 client. They are the format 115 expects.
enum Cloud115Crypto {

    // MARK: - M115 (download links)

    /// 1024-bit RSA modulus of 115's client key. The client encrypts with it,
    /// and what 115 sends back is "decrypted" with the same public exponent.
    private static let rsaModulus: [UInt8] = hexBytes(
        "8686980c0f5a24c4b9d43020cd2c22703ff3f450756529058b1cf88f09b86021"
            + "36477198a6e2683149659bd122c33592fdb5ad47944ad1ea4d36c6b172aad633"
            + "8c3bb6ac6227502d010993ac967d1aef00f0c8e038de2e4d3bc2ec368af2e9f1"
            + "0a6f1eda4f7262f136420c07c331b871bf139f74f3010e3c4fe57df3afb71683"
    )
    private static let rsaBlockSize = 128

    private static let xorKeySeed: [UInt8] = [
        0xf0, 0xe5, 0x69, 0xae, 0xbf, 0xdc, 0xbf, 0x8a, 0x1a, 0x45, 0xe8, 0xbe, 0x7d, 0xa6, 0x73, 0xb8,
        0xde, 0x8f, 0xe7, 0xc4, 0x45, 0xda, 0x86, 0xc4, 0x9b, 0x64, 0x8b, 0x14, 0x6a, 0xb4, 0xf1, 0xaa,
        0x38, 0x01, 0x35, 0x9e, 0x26, 0x69, 0x2c, 0x86, 0x00, 0x6b, 0x4f, 0xa5, 0x36, 0x34, 0x62, 0xa6,
        0x2a, 0x96, 0x68, 0x18, 0xf2, 0x4a, 0xfd, 0xbd, 0x6b, 0x97, 0x8f, 0x4d, 0x8f, 0x89, 0x13, 0xb7,
        0x6c, 0x8e, 0x93, 0xed, 0x0e, 0x0d, 0x48, 0x3e, 0xd7, 0x2f, 0x88, 0xd8, 0xfe, 0xfe, 0x7e, 0x86,
        0x50, 0x95, 0x4f, 0xd1, 0xeb, 0x83, 0x26, 0x34, 0xdb, 0x66, 0x7b, 0x9c, 0x7e, 0x9d, 0x7a, 0x81,
        0x32, 0xea, 0xb6, 0x33, 0xde, 0x3a, 0xa9, 0x59, 0x34, 0x66, 0x3b, 0xaa, 0xba, 0x81, 0x60, 0x48,
        0xb9, 0xd5, 0x81, 0x9c, 0xf8, 0x6c, 0x84, 0x77, 0xff, 0x54, 0x78, 0x26, 0x5f, 0xbe, 0xe8, 0x1e,
        0x36, 0x9f, 0x34, 0x80, 0x5c, 0x45, 0x2c, 0x9b, 0x76, 0xd5, 0x1b, 0x8f, 0xcc, 0xc3, 0xb8, 0xf5,
    ]
    private static let xorClientKey: [UInt8] = [0x78, 0x06, 0xad, 0x4c, 0x33, 0x86, 0x5d, 0x18, 0x4c, 0x01, 0x3f, 0x46]

    static func m115Key() -> [UInt8] {
        var key = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, key.count, &key)
        return key
    }

    /// Wraps a request payload: the key, then the payload scrambled with it,
    /// all RSA-encrypted in PKCS#1 v1.5-style blocks, base64.
    static func m115Encode(_ input: [UInt8], key: [UInt8]) throws -> String {
        var body = input
        xorTransform(&body, key: xorDeriveKey(key, size: 4))
        body.reverse()
        xorTransform(&body, key: xorClientKey)
        let plain = key + body

        var output = [UInt8]()
        var offset = 0
        let sliceSize = rsaBlockSize - 11
        while offset < plain.count {
            let slice = Array(plain[offset..<min(offset + sliceSize, plain.count)])
            let padSize = rsaBlockSize - slice.count - 3
            var padding = [UInt8](repeating: 0, count: padSize)
            _ = SecRandomCopyBytes(kSecRandomDefault, padSize, &padding)
            var block = [UInt8](repeating: 0, count: rsaBlockSize)
            block[1] = 2
            for (index, byte) in padding.enumerated() { block[2 + index] = byte % 0xff + 1 }
            block.replaceSubrange((padSize + 3)..., with: slice)
            output += try rsaPublic(block)
            offset += sliceSize
        }
        return Data(output).base64EncodedString()
    }

    /// Unwraps 115's answer: RSA with the public exponent, then the
    /// scrambling undone with 115's key from the first 16 bytes and ours.
    static func m115Decode(_ input: String, key: [UInt8]) throws -> [UInt8] {
        guard let raw = Data(base64Encoded: input) else { throw CloudProviderError.invalidResponse }
        let bytes = [UInt8](raw)
        guard !bytes.isEmpty, bytes.count % rsaBlockSize == 0 else { throw CloudProviderError.invalidResponse }
        var plain = [UInt8]()
        for start in stride(from: 0, to: bytes.count, by: rsaBlockSize) {
            let block = try rsaPublic(Array(bytes[start..<start + rsaBlockSize]))
            // Skip the padding: everything up to the first zero after the
            // block's leading byte.
            guard let separator = block.indices.dropFirst().first(where: { block[$0] == 0 }) else {
                throw CloudProviderError.invalidResponse
            }
            plain += block[(separator + 1)...]
        }
        guard plain.count > 16 else { throw CloudProviderError.invalidResponse }
        var output = Array(plain[16...])
        xorTransform(&output, key: xorDeriveKey(Array(plain[0..<16]), size: 12))
        output.reverse()
        xorTransform(&output, key: xorDeriveKey(key, size: 4))
        return output
    }

    static func xorDeriveKey(_ seed: [UInt8], size: Int) -> [UInt8] {
        (0..<size).map { index in
            (seed[index] &+ xorKeySeed[size * index]) ^ xorKeySeed[size * (size - index - 1)]
        }
    }

    /// The first `count % 4` bytes take the key from its start, and then
    /// the rest from its start again.
    static func xorTransform(_ data: inout [UInt8], key: [UInt8]) {
        let remainder = data.count % 4
        for index in 0..<remainder { data[index] ^= key[index % key.count] }
        for index in remainder..<data.count { data[index] ^= key[(index - remainder) % key.count] }
    }

    /// Built per use: a `SecKey` isn't Sendable, so it can't be a shared static.
    private static func rsaKey() -> SecKey? {
        var modulus = rsaModulus
        if let first = modulus.first, first & 0x80 != 0 { modulus.insert(0, at: 0) }
        let modulusField = derInteger(modulus)
        let exponentField = derInteger([0x01, 0x00, 0x01])
        let der = derSequence(modulusField + exponentField)
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits: 1024,
        ]
        return SecKeyCreateWithData(Data(der) as CFData, attributes as CFDictionary, nil)
    }

    /// `block ^ 65537 mod n`, one full block in and out.
    static func rsaPublic(_ block: [UInt8]) throws -> [UInt8] {
        guard let key = rsaKey() else { throw CloudProviderError.invalidResponse }
        var error: Unmanaged<CFError>?
        guard let result = SecKeyCreateEncryptedData(key, .rsaEncryptionRaw, Data(block) as CFData, &error) as Data? else {
            throw CloudProviderError.invalidResponse
        }
        var bytes = [UInt8](result)
        if bytes.count < rsaBlockSize { bytes.insert(contentsOf: [UInt8](repeating: 0, count: rsaBlockSize - bytes.count), at: 0) }
        return bytes
    }

    private static func derLength(_ length: Int) -> [UInt8] {
        if length < 0x80 { return [UInt8(length)] }
        if length <= 0xff { return [0x81, UInt8(length)] }
        return [0x82, UInt8(length >> 8), UInt8(length & 0xff)]
    }

    private static func derInteger(_ value: [UInt8]) -> [UInt8] { [0x02] + derLength(value.count) + value }
    private static func derSequence(_ content: [UInt8]) -> [UInt8] { [0x30] + derLength(content.count) + content }

    // MARK: - EC115 (upload start)

    /// 115 has its clients agree on an AES key with its upload server by ECDH
    /// on P-224. Neither CryptoKit nor Security offers P-224, so FileFluss
    /// uses one client key pair, generated once: this is its public key in
    /// 115's encoding (length, compressed point), and below is the secret it
    /// shares with 115's fixed server key. The server can't tell a fixed
    /// pair from a fresh one, and the request travels inside HTTPS anyway.
    static let ecPublicKey: [UInt8] = hexBytes("1d0254efa1cf01f62667388a2acb9c95bf58119843505fabeac75fa5d205")
    private static let ecAESKey: [UInt8] = hexBytes("07f433b661a20b5d5d3164dad9e27140")
    private static let ecAESIV: [UInt8] = hexBytes("d9e27140faf34196f193048443fb8887")
    private static let ecCRCSalt = Array("^j>WD3Kr?J2gLFjD4W2y@".utf8)

    /// The `k_ec` query value: our public key and the time, masked with two
    /// random bytes, and a salted CRC over it all.
    static func ecToken(timestamp: Int64) -> String {
        var random = [UInt8](repeating: 0, count: 2)
        _ = SecRandomCopyBytes(kSecRandomDefault, 2, &random)
        let r1 = random[0], r2 = random[1]
        let time = UInt32(truncatingIfNeeded: timestamp)
        let timeBytes: [UInt8] = [UInt8(time >> 24), UInt8((time >> 16) & 0xff), UInt8((time >> 8) & 0xff), UInt8(time & 0xff)]

        var token = [UInt8]()
        for index in 0..<15 { token.append(ecPublicKey[index] ^ r1) }
        token += [r1, 0x73 ^ r1, r1, r1, r1]
        for index in 0..<4 { token.append(r1 ^ timeBytes[3 - index]) }
        for index in 15..<ecPublicKey.count { token.append(ecPublicKey[index] ^ r2) }
        token += [r2, 0x01 ^ r2, r2, r2, r2]
        let crc = crc32(ecCRCSalt + token)
        token += [UInt8(crc & 0xff), UInt8((crc >> 8) & 0xff), UInt8((crc >> 16) & 0xff), UInt8(crc >> 24)]
        return Data(token).base64EncodedString()
    }

    static func ecEncrypt(_ plain: [UInt8]) throws -> [UInt8] {
        try aes(plain, operation: CCOperation(kCCEncrypt), options: CCOptions(kCCOptionPKCS7Padding))
    }

    /// 115's answer: AES, then a two-byte little-endian length and an LZ4
    /// block of that length.
    static func ecDecrypt(_ cipher: [UInt8]) throws -> [UInt8] {
        let usable = Array(cipher.prefix(cipher.count - cipher.count % kCCBlockSizeAES128))
        let block = try aes(usable, operation: CCOperation(kCCDecrypt), options: 0)
        guard block.count >= 2 else { throw CloudProviderError.invalidResponse }
        let length = Int(block[0]) | Int(block[1]) << 8
        guard length + 2 <= block.count else { throw CloudProviderError.invalidResponse }
        return try lz4DecompressBlock(Array(block[2..<(2 + length)]), maxOutput: 0x10000)
    }

    private static func aes(_ input: [UInt8], operation: CCOperation, options: CCOptions) throws -> [UInt8] {
        var output = [UInt8](repeating: 0, count: input.count + kCCBlockSizeAES128)
        var written = 0
        let status = CCCrypt(
            operation, CCAlgorithm(kCCAlgorithmAES), options,
            ecAESKey, ecAESKey.count, ecAESIV,
            input, input.count,
            &output, output.count, &written
        )
        guard status == kCCSuccess else { throw CloudProviderError.invalidResponse }
        return Array(output.prefix(written))
    }

    /// Decodes one raw LZ4 block (no frame header).
    static func lz4DecompressBlock(_ source: [UInt8], maxOutput: Int) throws -> [UInt8] {
        var output = [UInt8]()
        var index = 0
        func readLength(_ base: Int) throws -> Int {
            var length = base
            guard base == 15 else { return length }
            while true {
                guard index < source.count else { throw CloudProviderError.invalidResponse }
                let byte = source[index]
                index += 1
                length += Int(byte)
                if byte != 255 { return length }
            }
        }
        while index < source.count {
            let token = source[index]
            index += 1
            let literals = try readLength(Int(token >> 4))
            guard index + literals <= source.count, output.count + literals <= maxOutput else {
                throw CloudProviderError.invalidResponse
            }
            output += source[index..<(index + literals)]
            index += literals
            // The last sequence is literals only.
            if index >= source.count { break }
            guard index + 2 <= source.count else { throw CloudProviderError.invalidResponse }
            let offset = Int(source[index]) | Int(source[index + 1]) << 8
            index += 2
            let match = try readLength(Int(token & 0x0f)) + 4
            guard offset > 0, offset <= output.count, output.count + match <= maxOutput else {
                throw CloudProviderError.invalidResponse
            }
            let start = output.count - offset
            for step in 0..<match { output.append(output[start + step]) }
        }
        return output
    }

    private static let crcTable: [UInt32] = (0..<256).map { value -> UInt32 in
        var crc = UInt32(value)
        for _ in 0..<8 { crc = crc & 1 != 0 ? 0xEDB8_8320 ^ (crc >> 1) : crc >> 1 }
        return crc
    }

    static func crc32(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xffff_ffff
        for byte in bytes { crc = crcTable[Int((crc ^ UInt32(byte)) & 0xff)] ^ (crc >> 8) }
        return crc ^ 0xffff_ffff
    }

    // MARK: - Upload signatures (cookie sign-in)

    /// The version of 115's own app that uploads claim to be, as 115's
    /// current clients send it. With an older one, or a request laid out
    /// otherwise than theirs, 115 answers "token invalid".
    static let uploadAppVersion = "36.2.28"
    private static let uploadMD5Salt = "Qclm8MGWUv59TnrR0XPg"

    static func uploadSignature(userID: String, userKey: String, fileID: String, target: String) -> String {
        let inner = sha1Hex(Array((userID + fileID + target + "0").utf8))
        return sha1Hex(Array((userKey + inner + "000000").utf8)).uppercased()
    }

    static func uploadToken(
        userID: String, fileID: String, fileSize: String, signKey: String, signValue: String, timestamp: String,
        appVersion: String
    ) -> String {
        let userHash = md5Hex(Array(userID.utf8))
        let raw = uploadMD5Salt + fileID + fileSize + signKey + signValue + userID + timestamp + userHash + appVersion
        return md5Hex(Array(raw.utf8))
    }

    // MARK: - Aliyun OSS (both sign-ins upload there)

    /// OSS's V1 header signature. `ossHeaders` are the `x-oss-*` headers the
    /// request carries; `resource` is `/bucket/object` plus any
    /// sub-resource (`?uploads`, `?partNumber=…&uploadId=…`).
    static func ossAuthorization(
        method: String,
        contentType: String,
        date: String,
        ossHeaders: [String: String],
        resource: String,
        accessKeyID: String,
        accessKeySecret: String
    ) -> String {
        let canonicalHeaders = ossHeaders
            .map { ($0.key.lowercased(), $0.value) }
            .sorted { $0.0 < $1.0 }
            .map { "\($0.0):\($0.1)\n" }
            .joined()
        let stringToSign = "\(method)\n\n\(contentType)\n\(date)\n\(canonicalHeaders)\(resource)"
        let signature = HMAC<Insecure.SHA1>.authenticationCode(
            for: Data(stringToSign.utf8),
            using: SymmetricKey(data: Data(accessKeySecret.utf8))
        )
        return "OSS \(accessKeyID):\(Data(signature).base64EncodedString())"
    }

    static func httpDate(_ date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.string(from: date)
    }

    // MARK: - Hashes

    static func sha1Hex(_ bytes: [UInt8]) -> String {
        Insecure.SHA1.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    static func md5Hex(_ bytes: [UInt8]) -> String {
        Insecure.MD5.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    static func hexBytes(_ hex: String) -> [UInt8] {
        var bytes = [UInt8]()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16) ?? 0)
            index = next
        }
        return bytes
    }
}
