import Foundation

// Arithmetic Telegram's MTProto needs and Foundation doesn't have: 2048-bit
// modular exponentiation (the Diffie-Hellman key exchange, RSA and the SRP
// check of the cloud password) and factorising the 64-bit `pq` the server
// hands out at the start of a key exchange.

/// An unsigned big integer, 32-bit limbs, least significant first. Only what
/// MTProto uses; moduli are always odd, so exponentiation runs in Montgomery
/// form and never needs a long division.
struct TelegramBigUInt: Equatable, Comparable, Sendable {
    /// No trailing (most significant) zero limbs; zero is `[]`.
    private(set) var limbs: [UInt32]

    init(limbs: [UInt32]) {
        var l = limbs
        while let last = l.last, last == 0 { l.removeLast() }
        self.limbs = l
    }

    init(_ value: UInt64) {
        self.init(limbs: [UInt32(truncatingIfNeeded: value), UInt32(truncatingIfNeeded: value >> 32)])
    }

    /// From big-endian bytes, as MTProto writes numbers on the wire.
    init<C: Collection>(bigEndian bytes: C) where C.Element == UInt8 {
        let b = Array(bytes)
        var result = [UInt32](repeating: 0, count: (b.count + 3) / 4)
        for (i, byte) in b.reversed().enumerated() {
            result[i / 4] |= UInt32(byte) << (8 * UInt32(i % 4))
        }
        self.init(limbs: result)
    }

    static let zero = TelegramBigUInt(limbs: [])
    static let one = TelegramBigUInt(limbs: [1])

    var isZero: Bool { limbs.isEmpty }

    var bitWidth: Int {
        guard let top = limbs.last else { return 0 }
        return (limbs.count - 1) * 32 + (32 - top.leadingZeroBitCount)
    }

    func bit(_ index: Int) -> Bool {
        let word = index / 32
        guard word < limbs.count else { return false }
        return (limbs[word] >> UInt32(index % 32)) & 1 == 1
    }

    /// Big-endian bytes, left-padded with zeros to `length` when given.
    func bigEndianBytes(length: Int? = nil) -> Data {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(limbs.count * 4)
        for limb in limbs.reversed() {
            bytes.append(UInt8(truncatingIfNeeded: limb >> 24))
            bytes.append(UInt8(truncatingIfNeeded: limb >> 16))
            bytes.append(UInt8(truncatingIfNeeded: limb >> 8))
            bytes.append(UInt8(truncatingIfNeeded: limb))
        }
        while let first = bytes.first, first == 0 { bytes.removeFirst() }
        if let length, bytes.count < length {
            bytes.insert(contentsOf: [UInt8](repeating: 0, count: length - bytes.count), at: 0)
        }
        return Data(bytes)
    }

    static func < (lhs: TelegramBigUInt, rhs: TelegramBigUInt) -> Bool {
        compare(lhs.limbs, rhs.limbs) < 0
    }

    static func + (lhs: TelegramBigUInt, rhs: TelegramBigUInt) -> TelegramBigUInt {
        let count = max(lhs.limbs.count, rhs.limbs.count)
        var result = [UInt32](repeating: 0, count: count + 1)
        var carry: UInt64 = 0
        for i in 0..<count {
            let a = i < lhs.limbs.count ? UInt64(lhs.limbs[i]) : 0
            let b = i < rhs.limbs.count ? UInt64(rhs.limbs[i]) : 0
            let sum = a + b + carry
            result[i] = UInt32(truncatingIfNeeded: sum)
            carry = sum >> 32
        }
        result[count] = UInt32(carry)
        return TelegramBigUInt(limbs: result)
    }

    /// `lhs - rhs`; the caller guarantees `lhs >= rhs`.
    static func - (lhs: TelegramBigUInt, rhs: TelegramBigUInt) -> TelegramBigUInt {
        var result = lhs.limbs
        subtract(&result, rhs.limbs)
        return TelegramBigUInt(limbs: result)
    }

    static func * (lhs: TelegramBigUInt, rhs: TelegramBigUInt) -> TelegramBigUInt {
        if lhs.isZero || rhs.isZero { return .zero }
        var result = [UInt32](repeating: 0, count: lhs.limbs.count + rhs.limbs.count)
        for i in 0..<lhs.limbs.count {
            var carry: UInt64 = 0
            let a = UInt64(lhs.limbs[i])
            for j in 0..<rhs.limbs.count {
                let x = UInt64(result[i + j]) + a * UInt64(rhs.limbs[j]) + carry
                result[i + j] = UInt32(truncatingIfNeeded: x)
                carry = x >> 32
            }
            result[i + rhs.limbs.count] = UInt32(carry)
        }
        return TelegramBigUInt(limbs: result)
    }

    func shiftedRight(_ bits: Int) -> TelegramBigUInt {
        let words = bits / 32, shift = UInt32(bits % 32)
        guard words < limbs.count else { return .zero }
        var result = [UInt32](repeating: 0, count: limbs.count - words)
        for i in 0..<result.count {
            let low = limbs[i + words] >> shift
            let high: UInt32 = (shift > 0 && i + words + 1 < limbs.count) ? limbs[i + words + 1] << (32 - shift) : 0
            result[i] = low | high
        }
        return TelegramBigUInt(limbs: result)
    }

    /// The remainder of a division by a small number.
    func remainder(dividingBy divisor: UInt32) -> UInt32 {
        var rem: UInt64 = 0
        for limb in limbs.reversed() {
            rem = ((rem << 32) | UInt64(limb)) % UInt64(divisor)
        }
        return UInt32(rem)
    }

    /// `self mod modulus` for an odd modulus and `self < modulus²`.
    func reduced(modulo modulus: TelegramBigUInt) -> TelegramBigUInt {
        if self < modulus { return self }
        return TelegramMontgomery(modulus: modulus).reduce(self)
    }

    /// `base^exponent mod modulus`; the modulus must be odd.
    static func modPow(_ base: TelegramBigUInt, _ exponent: TelegramBigUInt, _ modulus: TelegramBigUInt) -> TelegramBigUInt {
        TelegramMontgomery(modulus: modulus).pow(base, exponent)
    }

    // MARK: - Limb helpers

    static func compare(_ a: [UInt32], _ b: [UInt32]) -> Int {
        var ac = a.count, bc = b.count
        while ac > 0, a[ac - 1] == 0 { ac -= 1 }
        while bc > 0, b[bc - 1] == 0 { bc -= 1 }
        if ac != bc { return ac < bc ? -1 : 1 }
        var i = ac - 1
        while i >= 0 {
            if a[i] != b[i] { return a[i] < b[i] ? -1 : 1 }
            i -= 1
        }
        return 0
    }

    /// `a -= b` in place; requires `a >= b`.
    static func subtract(_ a: inout [UInt32], _ b: [UInt32]) {
        var borrow: Int64 = 0
        for i in 0..<a.count {
            var diff = Int64(a[i]) - (i < b.count ? Int64(b[i]) : 0) - borrow
            if diff < 0 { diff += 1 << 32; borrow = 1 } else { borrow = 0 }
            a[i] = UInt32(diff)
        }
    }
}

/// Montgomery arithmetic modulo an odd number.
struct TelegramMontgomery {
    let n: [UInt32]
    let s: Int
    private let nPrime: UInt32
    /// R² mod n, R = 2^(32·s).
    private let r2: [UInt32]

    init(modulus: TelegramBigUInt) {
        precondition(!modulus.isZero && modulus.limbs[0] & 1 == 1, "Montgomery needs an odd modulus")
        n = modulus.limbs
        s = n.count
        var inverse: UInt32 = 1
        for _ in 0..<5 { inverse = inverse &* (2 &- n[0] &* inverse) }
        nPrime = 0 &- inverse
        // R² mod n by doubling 1 (64·s) times, subtracting n when it overflows.
        var x = [UInt32](repeating: 0, count: s + 1)
        x[0] = 1
        for _ in 0..<(64 * s) {
            var carry: UInt32 = 0
            for i in 0..<x.count {
                let next = x[i] >> 31
                x[i] = (x[i] << 1) | carry
                carry = next
            }
            if TelegramBigUInt.compare(x, n) >= 0 { TelegramBigUInt.subtract(&x, n) }
        }
        r2 = Array(x.prefix(s))
    }

    private func padded(_ limbs: [UInt32], to count: Int) -> [UInt32] {
        limbs.count >= count ? limbs : limbs + [UInt32](repeating: 0, count: count - limbs.count)
    }

    /// a·b·R⁻¹ mod n for a, b < n (CIOS). Raw pointers keep this fast even
    /// in debug builds, where checked array access would cost seconds per
    /// exponentiation.
    func multiply(_ a: [UInt32], _ b: [UInt32]) -> [UInt32] {
        let s = self.s
        let nPrime = self.nPrime
        var t = [UInt32](repeating: 0, count: s + 2)
        t.withUnsafeMutableBufferPointer { tb in
            a.withUnsafeBufferPointer { ab in
                b.withUnsafeBufferPointer { bb in
                    n.withUnsafeBufferPointer { nb in
                        let t = tb.baseAddress!, a = ab.baseAddress!, b = bb.baseAddress!, n = nb.baseAddress!
                        for i in 0..<s {
                            var c: UInt64 = 0
                            let bi = UInt64(b[i])
                            var j = 0
                            while j < s {
                                let x = UInt64(t[j]) &+ UInt64(a[j]) &* bi &+ c
                                t[j] = UInt32(truncatingIfNeeded: x)
                                c = x &>> 32
                                j &+= 1
                            }
                            var x = UInt64(t[s]) &+ c
                            t[s] = UInt32(truncatingIfNeeded: x)
                            t[s + 1] = UInt32(truncatingIfNeeded: x &>> 32)
                            let m = UInt64(t[0] &* nPrime)
                            x = UInt64(t[0]) &+ m &* UInt64(n[0])
                            c = x &>> 32
                            j = 1
                            while j < s {
                                x = UInt64(t[j]) &+ m &* UInt64(n[j]) &+ c
                                t[j &- 1] = UInt32(truncatingIfNeeded: x)
                                c = x &>> 32
                                j &+= 1
                            }
                            x = UInt64(t[s]) &+ c
                            t[s &- 1] = UInt32(truncatingIfNeeded: x)
                            t[s] = t[s + 1] &+ UInt32(truncatingIfNeeded: x &>> 32)
                        }
                    }
                }
            }
        }
        t.removeLast()
        if TelegramBigUInt.compare(t, n) >= 0 { TelegramBigUInt.subtract(&t, n) }
        t.removeLast()
        return t
    }

    /// t·R⁻¹ mod n for t < n·R.
    private func redc(_ value: [UInt32]) -> [UInt32] {
        var t = padded(value, to: 2 * s + 2)
        for i in 0..<s {
            let m = UInt64(t[i] &* nPrime)
            var c: UInt64 = 0
            for j in 0..<s {
                let x = UInt64(t[i + j]) &+ m &* UInt64(n[j]) &+ c
                t[i + j] = UInt32(truncatingIfNeeded: x)
                c = x >> 32
            }
            var k = i + s
            while c != 0 && k < t.count {
                let x = UInt64(t[k]) &+ c
                t[k] = UInt32(truncatingIfNeeded: x)
                c = x >> 32
                k += 1
            }
        }
        var result = Array(t[s...])
        if TelegramBigUInt.compare(result, n) >= 0 { TelegramBigUInt.subtract(&result, n) }
        return padded(Array(result.prefix(s)), to: s)
    }

    /// x mod n for x < n².
    func reduce(_ x: TelegramBigUInt) -> TelegramBigUInt {
        // redc gives x·R⁻¹; multiplying by R² in Montgomery form restores x.
        TelegramBigUInt(limbs: multiply(redc(x.limbs), r2))
    }

    func pow(_ base: TelegramBigUInt, _ exponent: TelegramBigUInt) -> TelegramBigUInt {
        let b = padded(reduce(base).limbs, to: s)
        let baseMont = multiply(b, r2)
        var result = multiply(padded([1], to: s), r2)
        let bits = exponent.bitWidth
        var i = bits - 1
        while i >= 0 {
            result = multiply(result, result)
            if exponent.bit(i) { result = multiply(result, baseMont) }
            i -= 1
        }
        return TelegramBigUInt(limbs: multiply(result, padded([1], to: s)))
    }
}

enum TelegramFactor {
    /// Splits the server's `pq` into its two primes, smaller first (Pollard-Brent).
    static func factorize(_ pq: UInt64) -> (p: UInt64, q: UInt64)? {
        guard pq > 3 else { return nil }
        if pq % 2 == 0 { return (2, pq / 2) }
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<32 {
            let c = UInt64.random(in: 1..<pq, using: &rng)
            var y = UInt64.random(in: 1..<pq, using: &rng)
            let m: UInt64 = 128
            var g: UInt64 = 1, r: UInt64 = 1, q: UInt64 = 1
            var x: UInt64 = 0, ys: UInt64 = 0
            repeat {
                x = y
                for _ in 0..<r { y = (mulmod(y, y, pq) &+ c) % pq }
                var k: UInt64 = 0
                while k < r && g == 1 {
                    ys = y
                    for _ in 0..<min(m, r - k) {
                        y = (mulmod(y, y, pq) &+ c) % pq
                        q = mulmod(q, x > y ? x - y : y - x, pq)
                    }
                    g = gcd(q, pq)
                    k += m
                }
                r *= 2
            } while g == 1 && r < (1 << 24)
            if g == pq {
                repeat {
                    ys = (mulmod(ys, ys, pq) &+ c) % pq
                    g = gcd(x > ys ? x - ys : ys - x, pq)
                } while g == 1
            }
            if g != 1 && g != pq {
                let other = pq / g
                return (min(g, other), max(g, other))
            }
        }
        return nil
    }

    static func mulmod(_ a: UInt64, _ b: UInt64, _ m: UInt64) -> UInt64 {
        let full = a.multipliedFullWidth(by: b)
        return m.dividingFullWidth((full.high, full.low)).remainder
    }

    static func gcd(_ a: UInt64, _ b: UInt64) -> UInt64 {
        var a = a, b = b
        while b != 0 { (a, b) = (b, a % b) }
        return a
    }
}
