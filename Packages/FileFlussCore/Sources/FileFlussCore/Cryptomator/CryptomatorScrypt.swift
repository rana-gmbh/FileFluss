import CryptoKit
import Foundation

/// scrypt (RFC 7914), which derives the key that unlocks a vault's masterkey
/// file from its passphrase. Neither CryptoKit nor CommonCrypto has it.
///
/// A vault's usual parameters (N = 32768, r = 8) take 32 MiB and a fraction
/// of a second in an optimized build, so it is never run on the main actor.
enum CryptomatorScrypt {

    enum Failure: Error, Equatable {
        case invalidParameters
    }

    static func derive(password: [UInt8], salt: [UInt8], n: Int, r: Int, p: Int, length: Int) throws -> [UInt8] {
        guard n > 1, n & (n - 1) == 0, r > 0, p > 0, length > 0,
              r * p < 1 << 30, n < Int(UInt32.max) else {
            throw Failure.invalidParameters
        }
        let blockBytes = 128 * r
        var b = pbkdf2SHA256OneRound(password: password, salt: salt, length: p * blockBytes)
        let wordsPerBlock = blockBytes / 4

        let x = UnsafeMutablePointer<UInt32>.allocate(capacity: wordsPerBlock)
        let y = UnsafeMutablePointer<UInt32>.allocate(capacity: wordsPerBlock)
        let v = UnsafeMutablePointer<UInt32>.allocate(capacity: wordsPerBlock * n)
        defer {
            v.update(repeating: 0, count: wordsPerBlock * n)
            x.update(repeating: 0, count: wordsPerBlock)
            y.update(repeating: 0, count: wordsPerBlock)
            v.deallocate(); x.deallocate(); y.deallocate()
        }

        for chunk in 0..<p {
            let offset = chunk * blockBytes
            for w in 0..<wordsPerBlock {
                let i = offset + w * 4
                x[w] = UInt32(b[i]) | UInt32(b[i + 1]) << 8 | UInt32(b[i + 2]) << 16 | UInt32(b[i + 3]) << 24
            }
            roMix(x: x, y: y, v: v, n: n, r: r)
            for w in 0..<wordsPerBlock {
                let i = offset + w * 4
                let word = x[w]
                b[i] = UInt8(truncatingIfNeeded: word)
                b[i + 1] = UInt8(truncatingIfNeeded: word >> 8)
                b[i + 2] = UInt8(truncatingIfNeeded: word >> 16)
                b[i + 3] = UInt8(truncatingIfNeeded: word >> 24)
            }
        }
        return pbkdf2SHA256OneRound(password: password, salt: b, length: length)
    }

    /// PBKDF2-HMAC-SHA256 with a single iteration, which is all scrypt uses.
    static func pbkdf2SHA256OneRound(password: [UInt8], salt: [UInt8], length: Int) -> [UInt8] {
        let key = SymmetricKey(data: password)
        var out = [UInt8]()
        out.reserveCapacity(length + 32)
        var index: UInt32 = 1
        while out.count < length {
            var message = salt
            message += [UInt8(index >> 24), UInt8((index >> 16) & 0xFF), UInt8((index >> 8) & 0xFF), UInt8(index & 0xFF)]
            out += Array(HMAC<SHA256>.authenticationCode(for: message, using: key))
            index += 1
        }
        return Array(out.prefix(length))
    }

    private static func roMix(x: UnsafeMutablePointer<UInt32>, y: UnsafeMutablePointer<UInt32>, v: UnsafeMutablePointer<UInt32>, n: Int, r: Int) {
        let words = 32 * r
        for i in 0..<n {
            (v + i * words).update(from: x, count: words)
            blockMix(x, y, r: r)
        }
        for _ in 0..<n {
            let j = Int(x[(2 * r - 1) * 16]) & (n - 1)
            let vj = v + j * words
            for k in 0..<words { x[k] ^= vj[k] }
            blockMix(x, y, r: r)
        }
    }

    /// BlockMix: result back into `b`, `scratch` as working space.
    private static func blockMix(_ b: UnsafeMutablePointer<UInt32>, _ scratch: UnsafeMutablePointer<UInt32>, r: Int) {
        var t = (UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0),
                 UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0))
        withUnsafeMutableBytes(of: &t) { raw in
            let xBlock = raw.baseAddress!.assumingMemoryBound(to: UInt32.self)
            xBlock.update(from: b + (2 * r - 1) * 16, count: 16)
            for i in 0..<(2 * r) {
                let bi = b + i * 16
                for k in 0..<16 { xBlock[k] ^= bi[k] }
                salsa20_8(xBlock)
                // Even blocks to the first half, odd ones to the second.
                let target = (i % 2 == 0) ? (i / 2) : (r + i / 2)
                (scratch + target * 16).update(from: xBlock, count: 16)
            }
        }
        b.update(from: scratch, count: 32 * r)
    }

    private static func salsa20_8(_ b: UnsafeMutablePointer<UInt32>) {
        var x0 = b[0], x1 = b[1], x2 = b[2], x3 = b[3], x4 = b[4], x5 = b[5], x6 = b[6], x7 = b[7]
        var x8 = b[8], x9 = b[9], x10 = b[10], x11 = b[11], x12 = b[12], x13 = b[13], x14 = b[14], x15 = b[15]
        @inline(__always) func rotl(_ a: UInt32, _ n: UInt32) -> UInt32 { (a << n) | (a >> (32 - n)) }
        for _ in 0..<4 {
            x4 ^= rotl(x0 &+ x12, 7); x8 ^= rotl(x4 &+ x0, 9)
            x12 ^= rotl(x8 &+ x4, 13); x0 ^= rotl(x12 &+ x8, 18)
            x9 ^= rotl(x5 &+ x1, 7); x13 ^= rotl(x9 &+ x5, 9)
            x1 ^= rotl(x13 &+ x9, 13); x5 ^= rotl(x1 &+ x13, 18)
            x14 ^= rotl(x10 &+ x6, 7); x2 ^= rotl(x14 &+ x10, 9)
            x6 ^= rotl(x2 &+ x14, 13); x10 ^= rotl(x6 &+ x2, 18)
            x3 ^= rotl(x15 &+ x11, 7); x7 ^= rotl(x3 &+ x15, 9)
            x11 ^= rotl(x7 &+ x3, 13); x15 ^= rotl(x11 &+ x7, 18)
            x1 ^= rotl(x0 &+ x3, 7); x2 ^= rotl(x1 &+ x0, 9)
            x3 ^= rotl(x2 &+ x1, 13); x0 ^= rotl(x3 &+ x2, 18)
            x6 ^= rotl(x5 &+ x4, 7); x7 ^= rotl(x6 &+ x5, 9)
            x4 ^= rotl(x7 &+ x6, 13); x5 ^= rotl(x4 &+ x7, 18)
            x11 ^= rotl(x10 &+ x9, 7); x8 ^= rotl(x11 &+ x10, 9)
            x9 ^= rotl(x8 &+ x11, 13); x10 ^= rotl(x9 &+ x8, 18)
            x12 ^= rotl(x15 &+ x14, 7); x13 ^= rotl(x12 &+ x15, 9)
            x14 ^= rotl(x13 &+ x12, 13); x15 ^= rotl(x14 &+ x13, 18)
        }
        b[0] &+= x0; b[1] &+= x1; b[2] &+= x2; b[3] &+= x3
        b[4] &+= x4; b[5] &+= x5; b[6] &+= x6; b[7] &+= x7
        b[8] &+= x8; b[9] &+= x9; b[10] &+= x10; b[11] &+= x11
        b[12] &+= x12; b[13] &+= x13; b[14] &+= x14; b[15] &+= x15
    }
}
