import CommonCrypto
import CryptoKit
import Foundation
import Security

/// The cryptography of Telegram's MTProto 2.0: AES-256 in IGE mode, the
/// RSA_PAD encryption of the key exchange, the per-message key derivation and
/// the SRP proof of the cloud password (two-step verification).
enum TelegramCrypto {

    // MARK: - Hashes and randomness

    static func sha1(_ data: Data) -> Data { Data(Insecure.SHA1.hash(data: data)) }
    static func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    static func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        if SecRandomCopyBytes(kSecRandomDefault, count, &bytes) != errSecSuccess {
            var rng = SystemRandomNumberGenerator()
            for i in 0..<count { bytes[i] = UInt8.random(in: 0...255, using: &rng) }
        }
        return Data(bytes)
    }

    static func randomInt64() -> Int64 { Int64.random(in: Int64.min...Int64.max) }

    static func xor(_ a: Data, _ b: Data) -> Data {
        Data(zip(a, b).map { $0 ^ $1 })
    }

    // MARK: - AES-256-IGE

    /// IGE as MTProto uses it: the 32-byte IV is the "previous ciphertext"
    /// block followed by the "previous plaintext" block.
    static func igeEncrypt(_ plaintext: Data, key: Data, iv: Data) throws -> Data {
        try ige(plaintext, key: key, iv: iv, encrypt: true)
    }

    static func igeDecrypt(_ ciphertext: Data, key: Data, iv: Data) throws -> Data {
        try ige(ciphertext, key: key, iv: iv, encrypt: false)
    }

    private static func ige(_ input: Data, key: Data, iv: Data, encrypt: Bool) throws -> Data {
        guard input.count % 16 == 0, iv.count == 32, key.count == 32 || key.count == 16 else {
            throw CloudProviderError.invalidResponse
        }
        var cryptor: CCCryptorRef?
        let status = key.withUnsafeBytes { k in
            CCCryptorCreate(CCOperation(encrypt ? kCCEncrypt : kCCDecrypt), CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionECBMode), k.baseAddress, key.count, nil, &cryptor)
        }
        guard status == kCCSuccess, let cryptor else { throw CloudProviderError.invalidResponse }
        defer { CCCryptorRelease(cryptor) }

        let src = [UInt8](input)
        var out = [UInt8](repeating: 0, count: src.count)
        let ivBytes = [UInt8](iv)
        // encrypt: c = E(p ^ cPrev) ^ pPrev; decrypt: p = D(c ^ pPrev) ^ cPrev
        var prevX = [UInt8](encrypt ? ivBytes[0..<16] : ivBytes[16..<32])
        var prevY = [UInt8](encrypt ? ivBytes[16..<32] : ivBytes[0..<16])
        var block = [UInt8](repeating: 0, count: 16)
        var processed = [UInt8](repeating: 0, count: 16)
        var moved = 0
        var offset = 0
        while offset < src.count {
            for i in 0..<16 { block[i] = src[offset + i] ^ prevX[i] }
            _ = CCCryptorUpdate(cryptor, block, 16, &processed, 16, &moved)
            for i in 0..<16 {
                let o = processed[i] ^ prevY[i]
                out[offset + i] = o
                prevX[i] = o
                prevY[i] = src[offset + i]
            }
            offset += 16
        }
        return Data(out)
    }

    // MARK: - Server keys

    struct RSAKey: Sendable {
        let modulus: TelegramBigUInt
        let exponent: TelegramBigUInt
        let modulusData: Data
        let exponentData: Data

        init(modulusHex: String, exponent: UInt64 = 65537) {
            modulusData = Data(hex: modulusHex)
            modulus = TelegramBigUInt(bigEndian: modulusData)
            self.exponent = TelegramBigUInt(exponent)
            exponentData = self.exponent.bigEndianBytes()
        }

        /// The low 64 bits of SHA1(n, e as TL strings), as the server lists them.
        var fingerprint: Int64 {
            var w = TLWriter()
            w.bytes(modulusData)
            w.bytes(exponentData)
            let hash = [UInt8](TelegramCrypto.sha1(w.data))
            var value: UInt64 = 0
            for i in (12..<20).reversed() { value = (value << 8) | UInt64(hash[i]) }
            return Int64(bitPattern: value)
        }
    }

    /// Telegram's published server keys (production, test servers).
    static let productionKey = RSAKey(modulusHex:
        "E8BB3305C0B52C6CF2AFDF7637313489E63E05268E5BADB601AF417786472E5F93B85438968E20E6729A301C0AFC121BF7151F834436F7FDA680847A66BF64ACCEC78EE21C0B316F0EDAFE2F41908DA7BD1F4A5107638EEB67040ACE472A14F90D9F7C2B7DEF99688BA3073ADB5750BB02964902A359FE745D8170E36876D4FD8A5D41B2A76CBFF9A13267EB9580B2D06D10357448D20D9DA2191CB5D8C93982961CDFDEDA629E37F1FB09A0722027696032FE61ED663DB7A37F6F263D370F69DB53A0DC0A1748BDAAFF6209D5645485E6E001D1953255757E4B8E42813347B11DA6AB500FD0ACE7E6DFA3736199CCAF9397ED0745A427DCFA6CD67BCB1ACFF3")
    static let testKey = RSAKey(modulusHex:
        "C8C11D635691FAC091DD9489AEDCED2932AA8A0BCEFEF05FA800892D9B52ED03200865C9E97211CB2EE6C7AE96D3FB0E15AEFFD66019B44A08A240CFDD2868A85E1F54D6FA5DEAA041F6941DDF302690D61DC476385C2FA655142353CB4E4B59F6E5B6584DB76FE8B1370263246C010C93D011014113EBDF987D093F9D37C2BE48352D69A1683F8F6E6C2167983C761E3AB169FDE5DAAA12123FA1BEAB621E4DA5935E9C198F82F35EAE583A99386D8110EA6BD1ABB0F568759F62694419EA5F69847C43462ABEF858B4CB5EDC84E7B9226CD7BD7E183AA974A712C079DDE85B9DC063B8A5C08E8F859C0EE5DCD824C7807F20153361A7F63CFD2A433A1BE7F5")

    /// RSA_PAD: how the client encrypts `p_q_inner_data` for the server.
    static func rsaPadEncrypt(_ data: Data, key: RSAKey) throws -> Data {
        guard data.count <= 144 else { throw CloudProviderError.invalidResponse }
        let dataWithPadding = data + randomBytes(192 - data.count)
        let reversed = Data(dataWithPadding.reversed())
        for _ in 0..<64 {
            let tempKey = randomBytes(32)
            let dataWithHash = reversed + sha256(tempKey + dataWithPadding)
            let aesEncrypted = try igeEncrypt(dataWithHash, key: tempKey, iv: Data(count: 32))
            let tempKeyXor = xor(tempKey, sha256(aesEncrypted))
            let keyAesEncrypted = tempKeyXor + aesEncrypted
            let number = TelegramBigUInt(bigEndian: keyAesEncrypted)
            if number < key.modulus {
                return TelegramBigUInt.modPow(number, key.exponent, key.modulus).bigEndianBytes(length: 256)
            }
        }
        throw CloudProviderError.invalidResponse
    }

    // MARK: - Diffie-Hellman parameters

    /// The 2048-bit safe prime Telegram's servers have always used. Any other
    /// prime is accepted only after it has been checked to be a safe prime.
    static let knownPrime = TelegramBigUInt(bigEndian: Data(hex:
        "C71CAEB9C6B1C9048E6C522F70F13F73980D40238E3E21C14934D037563D930F48198A0AA7C14058229493D22530F4DBFA336F6E0AC925139543AED44CCE7C3720FD51F69458705AC68CD4FE6B6B13ABDC9746512969328454F18FAF8C595F642477FE96BB2A941D5BCD1D4AC8CC49880708FA9B378E3C4F3A9060BEE67CF9A4A4A695811051907E162753B56B0F6B410DBA74D8A84B2A14B3144E0EF1284754FD17ED950D5965B4B9DD46582DB1178D169C6BC465B0D6FF9CA3928FEF5B9AE4E418FC15E83EBEA0F87FA9FF5EED70050DED2849F47BF959D956850CE929851F0D8115F635B105EE2E4E15D04B2454BF6F4FADF034B10403119CD8E3B92FCC5B"))

    private static let checkedPrimes = OSAllocatedUnfairLockBox<Set<Data>>([])

    /// Checks a DH group the way Telegram's documentation asks: p a 2048-bit
    /// safe prime and g a generator of the subgroup of order (p-1)/2.
    static func checkDHParameters(prime: TelegramBigUInt, g: Int32) throws {
        guard prime.bitWidth == 2048 else { throw TelegramError.insecureParameters }
        let modOK: Bool
        switch g {
        case 2: modOK = prime.remainder(dividingBy: 8) == 7
        case 3: modOK = prime.remainder(dividingBy: 3) == 2
        case 4: modOK = true
        case 5: let r = prime.remainder(dividingBy: 5); modOK = r == 1 || r == 4
        case 6: let r = prime.remainder(dividingBy: 24); modOK = r == 19 || r == 23
        case 7: let r = prime.remainder(dividingBy: 7); modOK = r == 3 || r == 5 || r == 6
        default: modOK = false
        }
        guard modOK else { throw TelegramError.insecureParameters }
        if prime == knownPrime { return }
        let key = prime.bigEndianBytes()
        if checkedPrimes.withLock({ $0.contains(key) }) { return }
        guard isProbablePrime(prime), isProbablePrime((prime - .one).shiftedRight(1)) else {
            throw TelegramError.insecureParameters
        }
        checkedPrimes.withLock { _ = $0.insert(key) }
    }

    /// 1 < value < p - 1 and 2^1984 < value < p - 2^1984, as required for g_a and g_b.
    static func checkDHValue(_ value: TelegramBigUInt, prime: TelegramBigUInt) throws {
        let bound = TelegramBigUInt.one.shifted(left: 2048 - 64)
        guard TelegramBigUInt.one < value, value < prime - .one,
              bound < value, value < prime - bound else {
            throw TelegramError.insecureParameters
        }
    }

    static func isProbablePrime(_ n: TelegramBigUInt, rounds: Int = 12) -> Bool {
        guard n.bitWidth > 8, n.bit(0) else { return false }
        let nMinusOne = n - .one
        var d = nMinusOne
        var r = 0
        while !d.bit(0) { d = d.shiftedRight(1); r += 1 }
        let montgomery = TelegramMontgomery(modulus: n)
        for _ in 0..<rounds {
            let a = TelegramBigUInt(bigEndian: randomBytes(n.bitWidth / 8 - 1)) + TelegramBigUInt(2)
            var x = montgomery.pow(a, d)
            if x == .one || x == nMinusOne { continue }
            var composite = true
            for _ in 0..<max(r - 1, 0) {
                x = montgomery.pow(x, TelegramBigUInt(2))
                if x == nMinusOne { composite = false; break }
            }
            if composite { return false }
        }
        return true
    }

    // MARK: - MTProto 2.0 message keys

    /// AES key and IV for a message; `x` is 0 for client → server, 8 back.
    static func messageKeys(authKey: Data, msgKey: Data, x: Int) -> (key: Data, iv: Data) {
        let a = sha256(msgKey + authKey.subdata(in: x..<(x + 36)))
        let b = sha256(authKey.subdata(in: (40 + x)..<(76 + x)) + msgKey)
        let key = a.subdata(in: 0..<8) + b.subdata(in: 8..<24) + a.subdata(in: 24..<32)
        let iv = b.subdata(in: 0..<8) + a.subdata(in: 8..<24) + b.subdata(in: 24..<32)
        return (key, iv)
    }

    static func messageKey(authKey: Data, plaintext: Data, x: Int) -> Data {
        sha256(authKey.subdata(in: (88 + x)..<(120 + x)) + plaintext).subdata(in: 8..<24)
    }

    // MARK: - SRP (cloud password)

    struct SRPAnswer: Sendable {
        let a: Data
        let m1: Data
    }

    /// The proof for `auth.checkPassword`, from `account.password`'s
    /// `passwordKdfAlgoSHA256SHA256PBKDF2HMACSHA512iter100000SHA256ModPow`.
    static func srpAnswer(password: String, salt1: Data, salt2: Data, g: Int32, p pData: Data, srpB: Data,
                          fixedA: Data? = nil) throws -> SRPAnswer {
        let p = TelegramBigUInt(bigEndian: pData)
        try checkDHParameters(prime: p, g: g)
        let gBig = TelegramBigUInt(UInt64(g))
        let gBytes = gBig.bigEndianBytes(length: 256)
        let pBytes = p.bigEndianBytes(length: 256)
        let bBig = TelegramBigUInt(bigEndian: srpB)
        guard !bBig.isZero, bBig < p else { throw TelegramError.insecureParameters }
        let bBytes = bBig.bigEndianBytes(length: 256)

        func sh(_ data: Data, _ salt: Data) -> Data { sha256(salt + data + salt) }
        let ph1 = sh(sh(Data(password.utf8), salt1), salt2)
        let ph2 = sh(pbkdf2SHA512(ph1, salt: salt1, iterations: 100_000), salt2)
        let x = TelegramBigUInt(bigEndian: ph2)
        let montgomery = TelegramMontgomery(modulus: p)
        let v = montgomery.pow(gBig, x)
        let k = TelegramBigUInt(bigEndian: sha256(pBytes + gBytes))
        let kv = montgomery.reduce(k * v)

        for _ in 0..<8 {
            let a = TelegramBigUInt(bigEndian: fixedA ?? randomBytes(256))
            let gA = montgomery.pow(gBig, a)
            guard !gA.isZero else { continue }
            let aBytes = gA.bigEndianBytes(length: 256)
            let u = TelegramBigUInt(bigEndian: sha256(aBytes + bBytes))
            guard !u.isZero else { continue }
            let t = bBig < kv ? (bBig + p) - kv : bBig - kv
            let sA = montgomery.pow(t, a + u * x)
            let kA = sha256(sA.bigEndianBytes(length: 256))
            let m1 = sha256(xor(sha256(pBytes), sha256(gBytes)) + sha256(salt1) + sha256(salt2) + aBytes + bBytes + kA)
            return SRPAnswer(a: aBytes, m1: m1)
        }
        throw TelegramError.insecureParameters
    }

    static func pbkdf2SHA512(_ password: Data, salt: Data, iterations: Int) -> Data {
        var out = [UInt8](repeating: 0, count: 64)
        password.withUnsafeBytes { pw in
            salt.withUnsafeBytes { s in
                _ = CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                         pw.baseAddress?.assumingMemoryBound(to: CChar.self), password.count,
                                         s.baseAddress?.assumingMemoryBound(to: UInt8.self), salt.count,
                                         CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA512), UInt32(iterations),
                                         &out, out.count)
            }
        }
        return Data(out)
    }
}

extension TelegramBigUInt {
    func shifted(left bits: Int) -> TelegramBigUInt {
        let words = bits / 32, shift = UInt32(bits % 32)
        var result = [UInt32](repeating: 0, count: limbs.count + words + 1)
        for (i, limb) in limbs.enumerated() {
            result[i + words] |= limb << shift
            if shift > 0 { result[i + words + 1] |= limb >> (32 - shift) }
        }
        return TelegramBigUInt(limbs: result)
    }
}

/// A tiny lock wrapper usable on macOS 14 (OSAllocatedUnfairLock needs a
/// Sendable state on older SDKs; NSLock keeps this simple).
final class OSAllocatedUnfairLockBox<State>: @unchecked Sendable {
    private let lock = NSLock()
    private var state: State
    init(_ state: State) { self.state = state }
    func withLock<R>(_ body: (inout State) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&state)
    }
}

extension Data {
    /// Bytes from a hex string; characters that aren't hex digits are skipped.
    init(hex: String) {
        var bytes: [UInt8] = []
        var high: UInt8?
        for c in hex.unicodeScalars {
            guard let v = UInt8(String(c), radix: 16) else { continue }
            if let h = high { bytes.append(h << 4 | v); high = nil } else { high = v }
        }
        self = Data(bytes)
    }

    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}
