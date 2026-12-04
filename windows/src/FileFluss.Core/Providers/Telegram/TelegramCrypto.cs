// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.Numerics;
using System.Security.Cryptography;
using System.Text;

namespace FileFluss.Core.Providers.Telegram;

/// <summary>
/// The cryptography of Telegram's MTProto 2.0 — port of the macOS <c>TelegramCrypto</c>: AES-256
/// in IGE mode, the RSA_PAD encryption of the key exchange, the per-message key derivation and
/// the SRP proof of the cloud password (two-step verification).
/// </summary>
internal static class TelegramCrypto
{
    // MARK: - Hashes and randomness

    public static byte[] Sha1(params byte[][] parts) => SHA1.HashData(Concat(parts));

    public static byte[] Sha256(params byte[][] parts) => SHA256.HashData(Concat(parts));

    public static byte[] RandomBytes(int count) => RandomNumberGenerator.GetBytes(count);

    public static long RandomInt64() => BinaryPrimitives.ReadInt64LittleEndian(RandomBytes(8));

    public static byte[] Xor(ReadOnlySpan<byte> a, ReadOnlySpan<byte> b)
    {
        var result = new byte[Math.Min(a.Length, b.Length)];
        for (var i = 0; i < result.Length; i++)
        {
            result[i] = (byte)(a[i] ^ b[i]);
        }

        return result;
    }

    public static byte[] Concat(params byte[][] parts)
    {
        var result = new byte[parts.Sum(p => p.Length)];
        var offset = 0;
        foreach (var part in parts)
        {
            part.CopyTo(result, offset);
            offset += part.Length;
        }

        return result;
    }

    public static byte[] Slice(byte[] data, int start, int end) => data[start..end];

    // MARK: - AES-256-IGE

    /// <summary>IGE as MTProto uses it: the 32-byte IV is the "previous ciphertext" block followed by the "previous plaintext" block.</summary>
    public static byte[] IgeEncrypt(byte[] plaintext, byte[] key, byte[] iv) => Ige(plaintext, key, iv, encrypt: true);

    public static byte[] IgeDecrypt(byte[] ciphertext, byte[] key, byte[] iv) => Ige(ciphertext, key, iv, encrypt: false);

    private static byte[] Ige(byte[] input, byte[] key, byte[] iv, bool encrypt)
    {
        if (input.Length % 16 != 0 || iv.Length != 32 || key.Length is not (32 or 16))
        {
            throw new TelegramException(TelegramErrorKind.Malformed);
        }

        using var aes = Aes.Create();
        aes.Mode = CipherMode.ECB;
        aes.Padding = PaddingMode.None;
        aes.Key = key;
        using var transform = encrypt ? aes.CreateEncryptor() : aes.CreateDecryptor();

        var output = new byte[input.Length];

        // encrypt: c = E(p ^ cPrev) ^ pPrev; decrypt: p = D(c ^ pPrev) ^ cPrev
        var prevX = encrypt ? iv[..16] : iv[16..32];
        var prevY = encrypt ? iv[16..32] : iv[..16];
        var block = new byte[16];
        var processed = new byte[16];
        for (var offset = 0; offset < input.Length; offset += 16)
        {
            for (var i = 0; i < 16; i++)
            {
                block[i] = (byte)(input[offset + i] ^ prevX[i]);
            }

            transform.TransformBlock(block, 0, 16, processed, 0);
            for (var i = 0; i < 16; i++)
            {
                var o = (byte)(processed[i] ^ prevY[i]);
                output[offset + i] = o;
                prevX[i] = o;
                prevY[i] = input[offset + i];
            }
        }

        return output;
    }

    // MARK: - Big numbers

    public static BigInteger FromBigEndian(ReadOnlySpan<byte> bytes) => new(bytes, isUnsigned: true, isBigEndian: true);

    /// <summary>Big-endian bytes, left-padded with zeros to <paramref name="length"/> (or minimal when 0).</summary>
    public static byte[] ToBigEndian(BigInteger value, int length = 0)
    {
        var bytes = value.IsZero ? [] : value.ToByteArray(isUnsigned: true, isBigEndian: true);
        if (length == 0 || bytes.Length == length)
        {
            return bytes.Length == 0 ? [0] : bytes;
        }

        if (bytes.Length > length)
        {
            return bytes[^length..];
        }

        var padded = new byte[length];
        bytes.CopyTo(padded, length - bytes.Length);
        return padded;
    }

    // MARK: - Server keys

    public sealed class RsaKey
    {
        public RsaKey(string modulusHex, long exponent = 65537)
        {
            ModulusData = Convert.FromHexString(modulusHex);
            Modulus = FromBigEndian(ModulusData);
            Exponent = exponent;
            ExponentData = ToBigEndian(exponent);
            var w = new TLWriter();
            w.Bytes(ModulusData);
            w.Bytes(ExponentData);
            Fingerprint = BinaryPrimitives.ReadInt64LittleEndian(Sha1(w.ToArray()).AsSpan(12, 8));
        }

        public BigInteger Modulus { get; }

        public BigInteger Exponent { get; }

        public byte[] ModulusData { get; }

        public byte[] ExponentData { get; }

        /// <summary>The low 64 bits of SHA1(n, e as TL strings), as the server lists them.</summary>
        public long Fingerprint { get; }
    }

    /// <summary>Telegram's published server keys (production, test servers).</summary>
    public static readonly RsaKey ProductionKey = new(
        "E8BB3305C0B52C6CF2AFDF7637313489E63E05268E5BADB601AF417786472E5F93B85438968E20E6729A301C0AFC121BF7151F834436F7FDA680847A66BF64ACCEC78EE21C0B316F0EDAFE2F41908DA7BD1F4A5107638EEB67040ACE472A14F90D9F7C2B7DEF99688BA3073ADB5750BB02964902A359FE745D8170E36876D4FD8A5D41B2A76CBFF9A13267EB9580B2D06D10357448D20D9DA2191CB5D8C93982961CDFDEDA629E37F1FB09A0722027696032FE61ED663DB7A37F6F263D370F69DB53A0DC0A1748BDAAFF6209D5645485E6E001D1953255757E4B8E42813347B11DA6AB500FD0ACE7E6DFA3736199CCAF9397ED0745A427DCFA6CD67BCB1ACFF3");

    public static readonly RsaKey TestKey = new(
        "C8C11D635691FAC091DD9489AEDCED2932AA8A0BCEFEF05FA800892D9B52ED03200865C9E97211CB2EE6C7AE96D3FB0E15AEFFD66019B44A08A240CFDD2868A85E1F54D6FA5DEAA041F6941DDF302690D61DC476385C2FA655142353CB4E4B59F6E5B6584DB76FE8B1370263246C010C93D011014113EBDF987D093F9D37C2BE48352D69A1683F8F6E6C2167983C761E3AB169FDE5DAAA12123FA1BEAB621E4DA5935E9C198F82F35EAE583A99386D8110EA6BD1ABB0F568759F62694419EA5F69847C43462ABEF858B4CB5EDC84E7B9226CD7BD7E183AA974A712C079DDE85B9DC063B8A5C08E8F859C0EE5DCD824C7807F20153361A7F63CFD2A433A1BE7F5");

    /// <summary>RSA_PAD: how the client encrypts <c>p_q_inner_data</c> for the server.</summary>
    public static byte[] RsaPadEncrypt(byte[] data, RsaKey key)
    {
        if (data.Length > 144)
        {
            throw new TelegramException(TelegramErrorKind.Malformed);
        }

        var dataWithPadding = Concat(data, RandomBytes(192 - data.Length));
        var reversed = dataWithPadding.Reverse().ToArray();
        for (var attempt = 0; attempt < 64; attempt++)
        {
            var tempKey = RandomBytes(32);
            var dataWithHash = Concat(reversed, Sha256(tempKey, dataWithPadding));
            var aesEncrypted = IgeEncrypt(dataWithHash, tempKey, new byte[32]);
            var tempKeyXor = Xor(tempKey, Sha256(aesEncrypted));
            var number = FromBigEndian(Concat(tempKeyXor, aesEncrypted));
            if (number < key.Modulus)
            {
                return ToBigEndian(BigInteger.ModPow(number, key.Exponent, key.Modulus), 256);
            }
        }

        throw new TelegramException(TelegramErrorKind.Malformed);
    }

    // MARK: - Diffie-Hellman parameters

    /// <summary>The 2048-bit safe prime Telegram's servers have always used. Any other prime is accepted only after it has been checked to be a safe prime.</summary>
    public static readonly BigInteger KnownPrime = FromBigEndian(Convert.FromHexString(
        "C71CAEB9C6B1C9048E6C522F70F13F73980D40238E3E21C14934D037563D930F48198A0AA7C14058229493D22530F4DBFA336F6E0AC925139543AED44CCE7C3720FD51F69458705AC68CD4FE6B6B13ABDC9746512969328454F18FAF8C595F642477FE96BB2A941D5BCD1D4AC8CC49880708FA9B378E3C4F3A9060BEE67CF9A4A4A695811051907E162753B56B0F6B410DBA74D8A84B2A14B3144E0EF1284754FD17ED950D5965B4B9DD46582DB1178D169C6BC465B0D6FF9CA3928FEF5B9AE4E418FC15E83EBEA0F87FA9FF5EED70050DED2849F47BF959D956850CE929851F0D8115F635B105EE2E4E15D04B2454BF6F4FADF034B10403119CD8E3B92FCC5B"));

    private static readonly ConcurrentDictionary<BigInteger, bool> CheckedPrimes = new();

    /// <summary>Checks a DH group the way Telegram's documentation asks: p a 2048-bit safe prime and g a generator of the subgroup of order (p-1)/2.</summary>
    public static void CheckDhParameters(BigInteger prime, int g)
    {
        if (prime.GetBitLength() != 2048)
        {
            throw new TelegramException(TelegramErrorKind.InsecureParameters);
        }

        var modOk = g switch
        {
            2 => prime % 8 == 7,
            3 => prime % 3 == 2,
            4 => true,
            5 => prime % 5 is var r5 && (r5 == 1 || r5 == 4),
            6 => prime % 24 is var r6 && (r6 == 19 || r6 == 23),
            7 => prime % 7 is var r7 && (r7 == 3 || r7 == 5 || r7 == 6),
            _ => false,
        };
        if (!modOk)
        {
            throw new TelegramException(TelegramErrorKind.InsecureParameters);
        }

        if (prime == KnownPrime || CheckedPrimes.ContainsKey(prime))
        {
            return;
        }

        if (!IsProbablePrime(prime) || !IsProbablePrime((prime - 1) >> 1))
        {
            throw new TelegramException(TelegramErrorKind.InsecureParameters);
        }

        CheckedPrimes[prime] = true;
    }

    /// <summary>1 &lt; value &lt; p - 1 and 2^1984 &lt; value &lt; p - 2^1984, as required for g_a and g_b.</summary>
    public static void CheckDhValue(BigInteger value, BigInteger prime)
    {
        var bound = BigInteger.One << (2048 - 64);
        if (!(value > 1 && value < prime - 1 && value > bound && value < prime - bound))
        {
            throw new TelegramException(TelegramErrorKind.InsecureParameters);
        }
    }

    public static bool IsProbablePrime(BigInteger n, int rounds = 12)
    {
        if (n.GetBitLength() <= 8 || n.IsEven)
        {
            return false;
        }

        var nMinusOne = n - 1;
        var d = nMinusOne;
        var r = 0;
        while (d.IsEven)
        {
            d >>= 1;
            r++;
        }

        var byteLength = (int)(n.GetBitLength() / 8) - 1;
        for (var round = 0; round < rounds; round++)
        {
            var a = FromBigEndian(RandomBytes(byteLength)) + 2;
            var x = BigInteger.ModPow(a, d, n);
            if (x.IsOne || x == nMinusOne)
            {
                continue;
            }

            var composite = true;
            for (var i = 0; i < r - 1; i++)
            {
                x = BigInteger.ModPow(x, 2, n);
                if (x == nMinusOne)
                {
                    composite = false;
                    break;
                }
            }

            if (composite)
            {
                return false;
            }
        }

        return true;
    }

    // MARK: - Factorization of pq

    /// <summary>Splits the server's <c>pq</c> into its two primes, smaller first (Pollard-Brent).</summary>
    public static (ulong P, ulong Q)? Factorize(ulong pq)
    {
        if (pq <= 3)
        {
            return null;
        }

        if (pq % 2 == 0)
        {
            return (2, pq / 2);
        }

        for (var attempt = 0; attempt < 32; attempt++)
        {
            var c = (ulong)Random.Shared.NextInt64(1, long.MaxValue) % (pq - 1) + 1;
            var y = (ulong)Random.Shared.NextInt64(1, long.MaxValue) % (pq - 1) + 1;
            const ulong m = 128;
            ulong g = 1, r = 1, q = 1, x = 0, ys = 0;
            do
            {
                x = y;
                for (ulong i = 0; i < r; i++)
                {
                    y = (MulMod(y, y, pq) + c) % pq;
                }

                ulong k = 0;
                while (k < r && g == 1)
                {
                    ys = y;
                    var steps = Math.Min(m, r - k);
                    for (ulong i = 0; i < steps; i++)
                    {
                        y = (MulMod(y, y, pq) + c) % pq;
                        q = MulMod(q, x > y ? x - y : y - x, pq);
                    }

                    g = Gcd(q, pq);
                    k += m;
                }

                r *= 2;
            }
            while (g == 1 && r < (1UL << 24));

            if (g == pq)
            {
                do
                {
                    ys = (MulMod(ys, ys, pq) + c) % pq;
                    g = Gcd(x > ys ? x - ys : ys - x, pq);
                }
                while (g == 1);
            }

            if (g != 1 && g != pq)
            {
                var other = pq / g;
                return (Math.Min(g, other), Math.Max(g, other));
            }
        }

        return null;
    }

    private static ulong MulMod(ulong a, ulong b, ulong m) => (ulong)((UInt128)a * b % m);

    private static ulong Gcd(ulong a, ulong b)
    {
        while (b != 0)
        {
            (a, b) = (b, a % b);
        }

        return a;
    }

    // MARK: - MTProto 2.0 message keys

    /// <summary>AES key and IV for a message; <paramref name="x"/> is 0 for client → server, 8 back.</summary>
    public static (byte[] Key, byte[] Iv) MessageKeys(byte[] authKey, byte[] msgKey, int x)
    {
        var a = Sha256(msgKey, authKey[x..(x + 36)]);
        var b = Sha256(authKey[(40 + x)..(76 + x)], msgKey);
        var key = Concat(a[..8], b[8..24], a[24..32]);
        var iv = Concat(b[..8], a[8..24], b[24..32]);
        return (key, iv);
    }

    public static byte[] MessageKey(byte[] authKey, byte[] plaintext, int x)
        => Sha256(authKey[(88 + x)..(120 + x)], plaintext)[8..24];

    // MARK: - SRP (cloud password)

    public sealed record SrpAnswer(byte[] A, byte[] M1);

    /// <summary>
    /// The proof for <c>auth.checkPassword</c>, from <c>account.password</c>'s
    /// <c>passwordKdfAlgoSHA256SHA256PBKDF2HMACSHA512iter100000SHA256ModPow</c>.
    /// </summary>
    public static SrpAnswer ComputeSrpAnswer(string password, byte[] salt1, byte[] salt2, int g, byte[] pData, byte[] srpB, byte[]? fixedA = null)
    {
        var p = FromBigEndian(pData);
        CheckDhParameters(p, g);
        var gBig = new BigInteger(g);
        var gBytes = ToBigEndian(gBig, 256);
        var pBytes = ToBigEndian(p, 256);
        var bBig = FromBigEndian(srpB);
        if (bBig.IsZero || bBig >= p)
        {
            throw new TelegramException(TelegramErrorKind.InsecureParameters);
        }

        var bBytes = ToBigEndian(bBig, 256);

        static byte[] Sh(byte[] data, byte[] salt) => Sha256(salt, data, salt);
        var ph1 = Sh(Sh(Encoding.UTF8.GetBytes(password), salt1), salt2);
        var ph2 = Sh(Rfc2898DeriveBytes.Pbkdf2(ph1, salt1, 100_000, HashAlgorithmName.SHA512, 64), salt2);
        var x = FromBigEndian(ph2);
        var v = BigInteger.ModPow(gBig, x, p);
        var k = FromBigEndian(Sha256(pBytes, gBytes));
        var kv = k * v % p;

        for (var attempt = 0; attempt < 8; attempt++)
        {
            var a = FromBigEndian(fixedA ?? RandomBytes(256));
            var gA = BigInteger.ModPow(gBig, a, p);
            if (gA.IsZero)
            {
                continue;
            }

            var aBytes = ToBigEndian(gA, 256);
            var u = FromBigEndian(Sha256(aBytes, bBytes));
            if (u.IsZero)
            {
                continue;
            }

            var t = bBig < kv ? bBig + p - kv : bBig - kv;
            var sA = BigInteger.ModPow(t, a + u * x, p);
            var kA = Sha256(ToBigEndian(sA, 256));
            var m1 = Sha256(Xor(Sha256(pBytes), Sha256(gBytes)), Sha256(salt1), Sha256(salt2), aBytes, bBytes, kA);
            return new SrpAnswer(aBytes, m1);
        }

        throw new TelegramException(TelegramErrorKind.InsecureParameters);
    }
}
