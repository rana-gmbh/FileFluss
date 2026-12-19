// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Buffers.Binary;
using System.Numerics;
using System.Security.Cryptography;

namespace FileFluss.Core.Cryptomator;

/// <summary>
/// scrypt (RFC 7914), which derives the key that protects a vault's masterkey from its
/// password. .NET has no scrypt; this is the macOS <c>CryptomatorScrypt</c>, checked against
/// the RFC's test vectors. Cryptomator uses N = 32768, r = 8, p = 1: 32 MiB of memory.
/// </summary>
internal static class CryptomatorScrypt
{
    public static byte[] Derive(byte[] password, byte[] salt, int n, int r, int p, int length)
    {
        if (n <= 1 || (n & (n - 1)) != 0 || r <= 0 || p <= 0 || length <= 0 || (long)r * p >= 1 << 30)
        {
            throw new CryptomatorCryptoException("invalid scrypt parameters");
        }

        var blockBytes = 128 * r;
        var b = Rfc2898DeriveBytes.Pbkdf2(password, salt, 1, HashAlgorithmName.SHA256, p * blockBytes);
        var words = blockBytes / 4;
        var x = new uint[words];
        var y = new uint[words];
        var v = new uint[(long)words * n];
        try
        {
            for (var chunk = 0; chunk < p; chunk++)
            {
                var offset = chunk * blockBytes;
                for (var w = 0; w < words; w++)
                {
                    x[w] = BinaryPrimitives.ReadUInt32LittleEndian(b.AsSpan(offset + (w * 4)));
                }

                RoMix(x, y, v, n, r);
                for (var w = 0; w < words; w++)
                {
                    BinaryPrimitives.WriteUInt32LittleEndian(b.AsSpan(offset + (w * 4)), x[w]);
                }
            }

            return Rfc2898DeriveBytes.Pbkdf2(password, b, 1, HashAlgorithmName.SHA256, length);
        }
        finally
        {
            Array.Clear(v);
            Array.Clear(x);
            Array.Clear(y);
            Array.Clear(b);
        }
    }

    private static void RoMix(uint[] x, uint[] y, uint[] v, int n, int r)
    {
        var words = 32 * r;
        for (var i = 0; i < n; i++)
        {
            Array.Copy(x, 0, v, (long)i * words, words);
            BlockMix(x, y, r);
        }

        for (var i = 0; i < n; i++)
        {
            var j = (int)(x[(2 * r - 1) * 16] & (uint)(n - 1));
            var vj = (long)j * words;
            for (var k = 0; k < words; k++)
            {
                x[k] ^= v[vj + k];
            }

            BlockMix(x, y, r);
        }
    }

    private static void BlockMix(uint[] b, uint[] scratch, int r)
    {
        Span<uint> xBlock = stackalloc uint[16];
        b.AsSpan((2 * r - 1) * 16, 16).CopyTo(xBlock);
        for (var i = 0; i < 2 * r; i++)
        {
            for (var k = 0; k < 16; k++)
            {
                xBlock[k] ^= b[(i * 16) + k];
            }

            Salsa20_8(xBlock);
            // Even blocks to the first half, odd ones to the second.
            var target = i % 2 == 0 ? i / 2 : r + (i / 2);
            xBlock.CopyTo(scratch.AsSpan(target * 16, 16));
        }

        Array.Copy(scratch, b, 32 * r);
    }

    private static void Salsa20_8(Span<uint> b)
    {
        uint x0 = b[0], x1 = b[1], x2 = b[2], x3 = b[3], x4 = b[4], x5 = b[5], x6 = b[6], x7 = b[7];
        uint x8 = b[8], x9 = b[9], x10 = b[10], x11 = b[11], x12 = b[12], x13 = b[13], x14 = b[14], x15 = b[15];
        for (var round = 0; round < 4; round++)
        {
            x4 ^= BitOperations.RotateLeft(x0 + x12, 7); x8 ^= BitOperations.RotateLeft(x4 + x0, 9);
            x12 ^= BitOperations.RotateLeft(x8 + x4, 13); x0 ^= BitOperations.RotateLeft(x12 + x8, 18);
            x9 ^= BitOperations.RotateLeft(x5 + x1, 7); x13 ^= BitOperations.RotateLeft(x9 + x5, 9);
            x1 ^= BitOperations.RotateLeft(x13 + x9, 13); x5 ^= BitOperations.RotateLeft(x1 + x13, 18);
            x14 ^= BitOperations.RotateLeft(x10 + x6, 7); x2 ^= BitOperations.RotateLeft(x14 + x10, 9);
            x6 ^= BitOperations.RotateLeft(x2 + x14, 13); x10 ^= BitOperations.RotateLeft(x6 + x2, 18);
            x3 ^= BitOperations.RotateLeft(x15 + x11, 7); x7 ^= BitOperations.RotateLeft(x3 + x15, 9);
            x11 ^= BitOperations.RotateLeft(x7 + x3, 13); x15 ^= BitOperations.RotateLeft(x11 + x7, 18);
            x1 ^= BitOperations.RotateLeft(x0 + x3, 7); x2 ^= BitOperations.RotateLeft(x1 + x0, 9);
            x3 ^= BitOperations.RotateLeft(x2 + x1, 13); x0 ^= BitOperations.RotateLeft(x3 + x2, 18);
            x6 ^= BitOperations.RotateLeft(x5 + x4, 7); x7 ^= BitOperations.RotateLeft(x6 + x5, 9);
            x4 ^= BitOperations.RotateLeft(x7 + x6, 13); x5 ^= BitOperations.RotateLeft(x4 + x7, 18);
            x11 ^= BitOperations.RotateLeft(x10 + x9, 7); x8 ^= BitOperations.RotateLeft(x11 + x10, 9);
            x9 ^= BitOperations.RotateLeft(x8 + x11, 13); x10 ^= BitOperations.RotateLeft(x9 + x8, 18);
            x12 ^= BitOperations.RotateLeft(x15 + x14, 7); x13 ^= BitOperations.RotateLeft(x12 + x15, 9);
            x14 ^= BitOperations.RotateLeft(x13 + x12, 13); x15 ^= BitOperations.RotateLeft(x14 + x13, 18);
        }

        b[0] += x0; b[1] += x1; b[2] += x2; b[3] += x3;
        b[4] += x4; b[5] += x5; b[6] += x6; b[7] += x7;
        b[8] += x8; b[9] += x9; b[10] += x10; b[11] += x11;
        b[12] += x12; b[13] += x13; b[14] += x14; b[15] += x15;
    }
}
