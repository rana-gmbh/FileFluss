// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Security.Cryptography;
using System.Text;

namespace FileFluss.Core.Cryptomator;

/// <summary>A primitive refused its input, or a check of authenticity failed.</summary>
public sealed class CryptomatorCryptoException(string message, bool unauthentic = false) : Exception(message)
{
    /// <summary>True when data or a key failed its integrity check (a wrong password, a changed file).</summary>
    public bool Unauthentic { get; } = unauthentic;

    internal static CryptomatorCryptoException Failed() => new("authentication failed", unauthentic: true);
}

/// <summary>
/// The building blocks of Cryptomator's vault format 8 that .NET has no class for — AES-SIV
/// (RFC 5297), CMAC (RFC 4493), AES key wrap (RFC 3394) — and the encodings the vault uses.
/// The macOS <c>CryptomatorPrimitives</c>, checked against the same RFC test vectors.
/// </summary>
internal static class CryptomatorPrimitives
{
    // MARK: - AES block

    /// <summary>One AES key, encrypting 16-byte blocks in place (ECB, no padding).</summary>
    internal sealed class AesBlock : IDisposable
    {
        private readonly Aes _aes;

        public AesBlock(byte[] key)
        {
            if (key.Length is not (16 or 24 or 32))
            {
                throw new CryptomatorCryptoException("invalid AES key length");
            }

            _aes = Aes.Create();
            _aes.Key = key;
        }

        public byte[] Encrypt(byte[] blocks) => blocks.Length == 0 ? [] : _aes.EncryptEcb(blocks, PaddingMode.None);

        public void Dispose() => _aes.Dispose();
    }

    // MARK: - AES-CTR

    /// <summary>AES-CTR with a 128-bit big-endian counter starting at <paramref name="iv"/>.</summary>
    public static byte[] AesCtr(byte[] key, byte[] iv, ReadOnlySpan<byte> data)
    {
        if (iv.Length != 16)
        {
            throw new CryptomatorCryptoException("CTR needs a 16-byte counter block");
        }

        if (data.IsEmpty)
        {
            return [];
        }

        using var aes = new AesBlock(key);
        var blocks = (data.Length + 15) / 16;
        var counters = new byte[blocks * 16];
        var counter = iv.ToArray();
        for (var block = 0; block < blocks; block++)
        {
            counter.CopyTo(counters, block * 16);
            Increment(counter);
        }

        var keystream = aes.Encrypt(counters);
        var output = data.ToArray();
        for (var i = 0; i < output.Length; i++)
        {
            output[i] ^= keystream[i];
        }

        return output;
    }

    private static void Increment(byte[] counter)
    {
        for (var i = counter.Length - 1; i >= 0; i--)
        {
            if (++counter[i] != 0)
            {
                return;
            }
        }
    }

    // MARK: - CMAC (RFC 4493)

    public static byte[] Cmac(byte[] key, ReadOnlySpan<byte> message)
    {
        using var aes = new AesBlock(key);
        return Cmac(aes, message);
    }

    internal static byte[] Cmac(AesBlock aes, ReadOnlySpan<byte> message)
    {
        var l = aes.Encrypt(new byte[16]);
        var k1 = Dbl(l);
        var k2 = Dbl(k1);
        var blockCount = Math.Max(1, (message.Length + 15) / 16);
        var lastComplete = message.Length > 0 && message.Length % 16 == 0;
        var x = new byte[16];
        for (var block = 0; block < blockCount - 1; block++)
        {
            for (var i = 0; i < 16; i++)
            {
                x[i] ^= message[(block * 16) + i];
            }

            x = aes.Encrypt(x);
        }

        var last = new byte[16];
        var tail = message[((blockCount - 1) * 16)..];
        if (lastComplete)
        {
            for (var i = 0; i < 16; i++)
            {
                last[i] = (byte)(tail[i] ^ k1[i]);
            }
        }
        else
        {
            var padded = new byte[16];
            tail.CopyTo(padded);
            padded[tail.Length] = 0x80;
            for (var i = 0; i < 16; i++)
            {
                last[i] = (byte)(padded[i] ^ k2[i]);
            }
        }

        for (var i = 0; i < 16; i++)
        {
            x[i] ^= last[i];
        }

        return aes.Encrypt(x);
    }

    /// <summary>Doubling in GF(2^128), as CMAC and S2V use it.</summary>
    public static byte[] Dbl(byte[] block)
    {
        var output = new byte[16];
        byte carry = 0;
        for (var i = 15; i >= 0; i--)
        {
            output[i] = (byte)((block[i] << 1) | carry);
            carry = (byte)(block[i] >> 7);
        }

        if (carry != 0)
        {
            output[15] ^= 0x87;
        }

        return output;
    }

    // MARK: - AES-SIV (RFC 5297)

    /// <summary>The synthetic IV followed by the ciphertext. Cryptomator's key order: CTR key, then MAC key.</summary>
    public static byte[] SivEncrypt(byte[] ctrKey, byte[] macKey, ReadOnlySpan<byte> plaintext, IReadOnlyList<byte[]> associatedData)
    {
        var iv = S2V(macKey, associatedData, plaintext);
        var ciphertext = AesCtr(ctrKey, CtrIv(iv), plaintext);
        return [.. iv, .. ciphertext];
    }

    public static byte[] SivDecrypt(byte[] ctrKey, byte[] macKey, ReadOnlySpan<byte> ciphertext, IReadOnlyList<byte[]> associatedData)
    {
        if (ciphertext.Length < 16)
        {
            throw new CryptomatorCryptoException("ciphertext must be at least 16 bytes");
        }

        var iv = ciphertext[..16].ToArray();
        var plaintext = AesCtr(ctrKey, CtrIv(iv), ciphertext[16..]);
        var expected = S2V(macKey, associatedData, plaintext);
        if (!CryptographicOperations.FixedTimeEquals(expected, iv))
        {
            throw CryptomatorCryptoException.Failed();
        }

        return plaintext;
    }

    private static byte[] CtrIv(byte[] iv)
    {
        var q = iv.ToArray();
        q[8] &= 0x7F;
        q[12] &= 0x7F;
        return q;
    }

    private static byte[] S2V(byte[] macKey, IReadOnlyList<byte[]> associatedData, ReadOnlySpan<byte> plaintext)
    {
        using var aes = new AesBlock(macKey);
        var d = Cmac(aes, new byte[16]);
        foreach (var ad in associatedData)
        {
            var mac = Cmac(aes, ad);
            d = Dbl(d);
            for (var i = 0; i < 16; i++)
            {
                d[i] ^= mac[i];
            }
        }

        byte[] t;
        if (plaintext.Length >= 16)
        {
            t = plaintext.ToArray();
            var offset = t.Length - 16;
            for (var i = 0; i < 16; i++)
            {
                t[offset + i] ^= d[i];
            }
        }
        else
        {
            var padded = new byte[16];
            plaintext.CopyTo(padded);
            padded[plaintext.Length] = 0x80;
            t = Dbl(d);
            for (var i = 0; i < 16; i++)
            {
                t[i] ^= padded[i];
            }
        }

        return Cmac(aes, t);
    }

    // MARK: - AES key wrap (RFC 3394)

    private static readonly byte[] KeyWrapIv = [0xA6, 0xA6, 0xA6, 0xA6, 0xA6, 0xA6, 0xA6, 0xA6];

    public static byte[] AesKeyWrap(byte[] kek, byte[] key)
    {
        if (key.Length < 16 || key.Length % 8 != 0)
        {
            throw new CryptomatorCryptoException("key to wrap has an invalid length");
        }

        using var aes = new AesBlock(kek);
        var n = key.Length / 8;
        var a = KeyWrapIv.ToArray();
        var r = key.ToArray();
        var block = new byte[16];
        for (var j = 0; j <= 5; j++)
        {
            for (var i = 1; i <= n; i++)
            {
                a.CopyTo(block, 0);
                Array.Copy(r, (i - 1) * 8, block, 8, 8);
                var b = aes.Encrypt(block);
                var t = (ulong)((n * j) + i);
                for (var k = 0; k < 8; k++)
                {
                    a[k] = (byte)(b[k] ^ (byte)(t >> (8 * (7 - k))));
                }

                Array.Copy(b, 8, r, (i - 1) * 8, 8);
            }
        }

        return [.. a, .. r];
    }

    /// <summary>Unwraps a key; a wrong key-encryption key (a wrong password) fails the integrity check as unauthentic.</summary>
    public static byte[] AesKeyUnwrap(byte[] kek, byte[] wrapped)
    {
        if (kek.Length is not (16 or 24 or 32))
        {
            throw new CryptomatorCryptoException("invalid AES key length");
        }

        if (wrapped.Length < 24 || wrapped.Length % 8 != 0)
        {
            throw new CryptomatorCryptoException("wrapped key has an invalid length");
        }

        using var aes = Aes.Create();
        aes.Key = kek;
        var n = (wrapped.Length / 8) - 1;
        var a = wrapped[..8];
        var r = wrapped[8..];
        var block = new byte[16];
        for (var j = 5; j >= 0; j--)
        {
            for (var i = n; i >= 1; i--)
            {
                var t = (ulong)((n * j) + i);
                for (var k = 0; k < 8; k++)
                {
                    block[k] = (byte)(a[k] ^ (byte)(t >> (8 * (7 - k))));
                }

                Array.Copy(r, (i - 1) * 8, block, 8, 8);
                var b = aes.DecryptEcb(block, PaddingMode.None);
                Array.Copy(b, 0, a, 0, 8);
                Array.Copy(b, 8, r, (i - 1) * 8, 8);
            }
        }

        if (!CryptographicOperations.FixedTimeEquals(a, KeyWrapIv))
        {
            throw CryptomatorCryptoException.Failed();
        }

        return r;
    }

    // MARK: - Encodings

    private const string Base32Alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";

    /// <summary>RFC 4648 base32, upper case, without padding (Cryptomator's directory ids are 160 bits: no padding arises).</summary>
    public static string Base32(ReadOnlySpan<byte> data)
    {
        var output = new StringBuilder();
        uint buffer = 0;
        var bits = 0;
        foreach (var b in data)
        {
            buffer = (buffer << 8) | b;
            bits += 8;
            while (bits >= 5)
            {
                output.Append(Base32Alphabet[(int)((buffer >> (bits - 5)) & 0x1F)]);
                bits -= 5;
            }
        }

        if (bits > 0)
        {
            output.Append(Base32Alphabet[(int)((buffer << (5 - bits)) & 0x1F)]);
        }

        return output.ToString();
    }

    public static string Base64Url(ReadOnlySpan<byte> data, bool padded = true)
    {
        var s = Convert.ToBase64String(data).Replace('+', '-').Replace('/', '_');
        return padded ? s : s.TrimEnd('=');
    }

    /// <summary>Decodes base64url, padded or not; null for anything else (standard base64's '+' and '/' included).</summary>
    public static byte[]? DecodeBase64Url(string text)
    {
        foreach (var c in text)
        {
            if (!(char.IsAsciiLetterOrDigit(c) || c is '-' or '_' or '='))
            {
                return null;
            }
        }

        var s = text.Replace("=", string.Empty, StringComparison.Ordinal).Replace('-', '+').Replace('_', '/');
        if (s.Length % 4 == 1)
        {
            return null;
        }

        s = s.PadRight(s.Length + ((4 - (s.Length % 4)) % 4), '=');
        try
        {
            return Convert.FromBase64String(s);
        }
        catch (FormatException)
        {
            return null;
        }
    }

    public static byte[]? DecodeBase64(string text)
    {
        var s = text.Replace("=", string.Empty, StringComparison.Ordinal);
        s = s.PadRight(s.Length + ((4 - (s.Length % 4)) % 4), '=');
        try
        {
            return Convert.FromBase64String(s);
        }
        catch (FormatException)
        {
            return null;
        }
    }
}
