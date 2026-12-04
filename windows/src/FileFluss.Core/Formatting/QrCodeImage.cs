// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Buffers.Binary;
using System.IO.Compression;
using System.Text;

namespace FileFluss.Core.Formatting;

/// <summary>
/// A QR code as a PNG — what macOS gets from CoreImage's <c>CIQRCodeGenerator</c>, for a
/// sign-in that hands FileFluss the code's text rather than a picture of it (115).
///
/// <para>Byte mode, error correction level M, versions 1–10 (up to 213 bytes): enough for a
/// sign-in link, and small enough to stay readable. Follows ISO/IEC 18004.</para>
/// </summary>
public static class QrCodeImage
{
    /// <summary>Total error-correction codewords per block at level M, by version.</summary>
    private static readonly int[] EccPerBlock = [0, 10, 16, 26, 18, 24, 16, 18, 22, 22, 26];

    /// <summary>Number of error-correction blocks at level M, by version.</summary>
    private static readonly int[] BlockCount = [0, 1, 1, 1, 2, 2, 4, 4, 4, 5, 5];

    private const int MaxVersion = 10;

    /// <summary>The code for <paramref name="text"/> as an 8-bit grey PNG, each module <paramref name="scale"/> pixels, with the standard 4-module quiet zone.</summary>
    public static byte[] Png(string text, int scale = 10)
    {
        var modules = Encode(Encoding.UTF8.GetBytes(text));
        return RenderPng(modules, scale, border: 4);
    }

    /// <summary>The module matrix, <c>[y, x]</c>, true for dark.</summary>
    internal static bool[,] Encode(byte[] data)
    {
        var version = 1;
        while (true)
        {
            var countBits = version <= 9 ? 8 : 16;
            if (4 + countBits + data.Length * 8 <= DataCodewords(version) * 8)
            {
                break;
            }

            if (++version > MaxVersion)
            {
                throw new ArgumentException("Too long for a QR code.", nameof(data));
            }
        }

        var codewords = AddErrorCorrection(DataBytes(data, version), version);
        var size = version * 4 + 17;
        var matrix = new Matrix(size);
        matrix.DrawFunctionPatterns(version);
        matrix.DrawCodewords(codewords);

        // The mask with the lowest penalty, as the standard asks.
        var best = 0;
        var bestPenalty = int.MaxValue;
        for (var mask = 0; mask < 8; mask++)
        {
            matrix.ApplyMask(mask);
            matrix.DrawFormatBits(mask);
            var penalty = matrix.Penalty();
            if (penalty < bestPenalty)
            {
                best = mask;
                bestPenalty = penalty;
            }

            matrix.ApplyMask(mask); // XOR again undoes it.
        }

        matrix.ApplyMask(best);
        matrix.DrawFormatBits(best);
        return matrix.Modules;
    }

    // MARK: - Data

    private static int RawDataModules(int version)
    {
        var result = (16 * version + 128) * version + 64;
        if (version >= 2)
        {
            var align = version / 7 + 2;
            result -= (25 * align - 10) * align - 55;
            if (version >= 7)
            {
                result -= 36;
            }
        }

        return result;
    }

    private static int DataCodewords(int version)
        => RawDataModules(version) / 8 - EccPerBlock[version] * BlockCount[version];

    private static byte[] DataBytes(byte[] data, int version)
    {
        var bits = new List<bool>();

        void Append(int value, int length)
        {
            for (var bit = length - 1; bit >= 0; bit--)
            {
                bits.Add(((value >> bit) & 1) != 0);
            }
        }

        Append(0b0100, 4); // Byte mode.
        Append(data.Length, version <= 9 ? 8 : 16);
        foreach (var value in data)
        {
            Append(value, 8);
        }

        var capacity = DataCodewords(version) * 8;
        Append(0, Math.Min(4, capacity - bits.Count));
        Append(0, (8 - bits.Count % 8) % 8);
        for (var pad = 0xEC; bits.Count < capacity; pad ^= 0xEC ^ 0x11)
        {
            Append(pad, 8);
        }

        var bytes = new byte[bits.Count / 8];
        for (var index = 0; index < bits.Count; index++)
        {
            if (bits[index])
            {
                bytes[index >> 3] |= (byte)(0x80 >> (index & 7));
            }
        }

        return bytes;
    }

    /// <summary>Splits the data into blocks, adds each block's Reed-Solomon codewords and interleaves them.</summary>
    private static byte[] AddErrorCorrection(byte[] data, int version)
    {
        var blocks = BlockCount[version];
        var eccLength = EccPerBlock[version];
        var raw = RawDataModules(version) / 8;
        var shortBlocks = blocks - raw % blocks;
        var shortLength = raw / blocks;
        var divisor = ReedSolomonDivisor(eccLength);

        var all = new List<byte[]>();
        var offset = 0;
        for (var index = 0; index < blocks; index++)
        {
            var dataLength = shortLength - eccLength + (index < shortBlocks ? 0 : 1);
            var chunk = data.AsSpan(offset, dataLength).ToArray();
            offset += dataLength;
            var ecc = ReedSolomonRemainder(chunk, divisor);
            var block = new List<byte>(chunk);
            if (index < shortBlocks)
            {
                block.Add(0); // Placeholder, so every block has the same length; skipped below.
            }

            block.AddRange(ecc);
            all.Add(block.ToArray());
        }

        var result = new List<byte>(raw);
        for (var position = 0; position < all[0].Length; position++)
        {
            for (var block = 0; block < all.Count; block++)
            {
                if (position != shortLength - eccLength || block >= shortBlocks)
                {
                    result.Add(all[block][position]);
                }
            }
        }

        return result.ToArray();
    }

    private static byte[] ReedSolomonDivisor(int degree)
    {
        var result = new byte[degree];
        result[degree - 1] = 1;
        byte root = 1;
        for (var step = 0; step < degree; step++)
        {
            for (var index = 0; index < degree; index++)
            {
                result[index] = Multiply(result[index], root);
                if (index + 1 < degree)
                {
                    result[index] ^= result[index + 1];
                }
            }

            root = Multiply(root, 0x02);
        }

        return result;
    }

    private static byte[] ReedSolomonRemainder(byte[] data, byte[] divisor)
    {
        var result = new byte[divisor.Length];
        foreach (var value in data)
        {
            var factor = (byte)(value ^ result[0]);
            Array.Copy(result, 1, result, 0, result.Length - 1);
            result[^1] = 0;
            for (var index = 0; index < result.Length; index++)
            {
                result[index] ^= Multiply(divisor[index], factor);
            }
        }

        return result;
    }

    /// <summary>Multiplication in GF(2⁸) modulo x⁸ + x⁴ + x³ + x² + 1.</summary>
    private static byte Multiply(byte x, byte y)
    {
        var z = 0;
        for (var bit = 7; bit >= 0; bit--)
        {
            z = (z << 1) ^ ((z >> 7) * 0x11D);
            z ^= ((y >> bit) & 1) * x;
        }

        return (byte)z;
    }

    // MARK: - Matrix

    private sealed class Matrix(int size)
    {
        public bool[,] Modules { get; } = new bool[size, size];

        private readonly bool[,] _isFunction = new bool[size, size];

        private void SetFunction(int x, int y, bool dark)
        {
            Modules[y, x] = dark;
            _isFunction[y, x] = true;
        }

        public void DrawFunctionPatterns(int version)
        {
            for (var index = 0; index < size; index++)
            {
                SetFunction(6, index, index % 2 == 0);
                SetFunction(index, 6, index % 2 == 0);
            }

            DrawFinder(3, 3);
            DrawFinder(size - 4, 3);
            DrawFinder(3, size - 4);

            var positions = AlignmentPositions(version);
            for (var i = 0; i < positions.Length; i++)
            {
                for (var j = 0; j < positions.Length; j++)
                {
                    var corner = (i == 0 && j == 0) || (i == 0 && j == positions.Length - 1) || (i == positions.Length - 1 && j == 0);
                    if (!corner)
                    {
                        DrawAlignment(positions[i], positions[j]);
                    }
                }
            }

            DrawFormatBits(0); // Reserves the area; redrawn with the chosen mask.
            DrawVersion(version);
        }

        private int[] AlignmentPositions(int version)
        {
            if (version == 1)
            {
                return [];
            }

            var count = version / 7 + 2;
            var step = (version * 8 + count * 3 + 5) / (count * 4 - 4) * 2;
            var result = new int[count];
            result[0] = 6;
            for (int index = count - 1, position = size - 7; index >= 1; index--, position -= step)
            {
                result[index] = position;
            }

            return result;
        }

        private void DrawFinder(int x, int y)
        {
            for (var dy = -4; dy <= 4; dy++)
            {
                for (var dx = -4; dx <= 4; dx++)
                {
                    var distance = Math.Max(Math.Abs(dx), Math.Abs(dy));
                    int xx = x + dx, yy = y + dy;
                    if (xx >= 0 && xx < size && yy >= 0 && yy < size)
                    {
                        SetFunction(xx, yy, distance != 2 && distance != 4);
                    }
                }
            }
        }

        private void DrawAlignment(int x, int y)
        {
            for (var dy = -2; dy <= 2; dy++)
            {
                for (var dx = -2; dx <= 2; dx++)
                {
                    SetFunction(x + dx, y + dy, Math.Max(Math.Abs(dx), Math.Abs(dy)) != 1);
                }
            }
        }

        /// <summary>Level M (format bits 00) and the mask, BCH-protected, in both copies; plus the dark module.</summary>
        public void DrawFormatBits(int mask)
        {
            var data = mask; // Level M is 0b00.
            var remainder = data;
            for (var step = 0; step < 10; step++)
            {
                remainder = (remainder << 1) ^ ((remainder >> 9) * 0x537);
            }

            var bits = ((data << 10) | remainder) ^ 0x5412;
            bool Bit(int index) => ((bits >> index) & 1) != 0;

            for (var index = 0; index <= 5; index++)
            {
                SetFunction(8, index, Bit(index));
            }

            SetFunction(8, 7, Bit(6));
            SetFunction(8, 8, Bit(7));
            SetFunction(7, 8, Bit(8));
            for (var index = 9; index < 15; index++)
            {
                SetFunction(14 - index, 8, Bit(index));
            }

            for (var index = 0; index < 8; index++)
            {
                SetFunction(size - 1 - index, 8, Bit(index));
            }

            for (var index = 8; index < 15; index++)
            {
                SetFunction(8, size - 15 + index, Bit(index));
            }

            SetFunction(8, size - 8, true);
        }

        private void DrawVersion(int version)
        {
            if (version < 7)
            {
                return;
            }

            var remainder = version;
            for (var step = 0; step < 12; step++)
            {
                remainder = (remainder << 1) ^ ((remainder >> 11) * 0x1F25);
            }

            var bits = (version << 12) | remainder;
            for (var index = 0; index < 18; index++)
            {
                var dark = ((bits >> index) & 1) != 0;
                int a = size - 11 + index % 3, b = index / 3;
                SetFunction(a, b, dark);
                SetFunction(b, a, dark);
            }
        }

        /// <summary>Fills the data area in the standard zigzag, two columns at a time from the right.</summary>
        public void DrawCodewords(byte[] codewords)
        {
            var bit = 0;
            for (var right = size - 1; right >= 1; right -= 2)
            {
                if (right == 6)
                {
                    right = 5;
                }

                for (var vertical = 0; vertical < size; vertical++)
                {
                    for (var column = 0; column < 2; column++)
                    {
                        var x = right - column;
                        var upward = ((right + 1) & 2) == 0;
                        var y = upward ? size - 1 - vertical : vertical;
                        if (!_isFunction[y, x] && bit < codewords.Length * 8)
                        {
                            Modules[y, x] = ((codewords[bit >> 3] >> (7 - (bit & 7))) & 1) != 0;
                            bit++;
                        }
                    }
                }
            }
        }

        public void ApplyMask(int mask)
        {
            for (var y = 0; y < size; y++)
            {
                for (var x = 0; x < size; x++)
                {
                    var invert = mask switch
                    {
                        0 => (x + y) % 2 == 0,
                        1 => y % 2 == 0,
                        2 => x % 3 == 0,
                        3 => (x + y) % 3 == 0,
                        4 => (x / 3 + y / 2) % 2 == 0,
                        5 => x * y % 2 + x * y % 3 == 0,
                        6 => (x * y % 2 + x * y % 3) % 2 == 0,
                        _ => ((x + y) % 2 + x * y % 3) % 2 == 0,
                    };
                    if (invert && !_isFunction[y, x])
                    {
                        Modules[y, x] = !Modules[y, x];
                    }
                }
            }
        }

        /// <summary>The standard's four penalty rules: long runs, 2×2 blocks, finder look-alikes, and dark/light balance.</summary>
        public int Penalty()
        {
            var penalty = 0;
            for (var pass = 0; pass < 2; pass++)
            {
                for (var line = 0; line < size; line++)
                {
                    var run = 1;
                    for (var index = 1; index < size; index++)
                    {
                        if (At(pass, line, index) == At(pass, line, index - 1))
                        {
                            run++;
                            if (index == size - 1 && run >= 5)
                            {
                                penalty += run - 2;
                            }
                        }
                        else
                        {
                            if (run >= 5)
                            {
                                penalty += run - 2;
                            }

                            run = 1;
                        }
                    }

                    // 1:1:3:1:1 with four light modules on either side.
                    for (var index = 0; index + 11 <= size; index++)
                    {
                        if (Matches(pass, line, index, "10111010000") || Matches(pass, line, index, "00001011101"))
                        {
                            penalty += 40;
                        }
                    }
                }
            }

            var dark = 0;
            for (var y = 0; y < size; y++)
            {
                for (var x = 0; x < size; x++)
                {
                    if (Modules[y, x])
                    {
                        dark++;
                    }

                    if (x < size - 1 && y < size - 1 &&
                        Modules[y, x] == Modules[y, x + 1] && Modules[y, x] == Modules[y + 1, x] && Modules[y, x] == Modules[y + 1, x + 1])
                    {
                        penalty += 3;
                    }
                }
            }

            var total = size * size;
            var k = (Math.Abs(dark * 20 - total * 10) + total - 1) / total - 1;
            return penalty + Math.Max(0, k) * 10;
        }

        private bool At(int pass, int line, int index) => pass == 0 ? Modules[line, index] : Modules[index, line];

        private bool Matches(int pass, int line, int start, string pattern)
        {
            for (var index = 0; index < pattern.Length; index++)
            {
                if (At(pass, line, start + index) != (pattern[index] == '1'))
                {
                    return false;
                }
            }

            return true;
        }
    }

    // MARK: - PNG

    private static byte[] RenderPng(bool[,] modules, int scale, int border)
    {
        var count = modules.GetLength(0);
        var side = (count + border * 2) * scale;

        using var raw = new MemoryStream();
        using (var zlib = new ZLibStream(raw, CompressionLevel.Optimal, leaveOpen: true))
        {
            var row = new byte[side + 1]; // Filter byte 0, then one grey byte per pixel.
            for (var y = 0; y < side; y++)
            {
                var moduleY = y / scale - border;
                for (var x = 0; x < side; x++)
                {
                    var moduleX = x / scale - border;
                    var dark = moduleY >= 0 && moduleY < count && moduleX >= 0 && moduleX < count && modules[moduleY, moduleX];
                    row[x + 1] = dark ? (byte)0 : (byte)255;
                }

                zlib.Write(row);
            }
        }

        using var png = new MemoryStream();
        png.Write([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);
        var header = new byte[13];
        BinaryPrimitives.WriteInt32BigEndian(header.AsSpan(0), side);
        BinaryPrimitives.WriteInt32BigEndian(header.AsSpan(4), side);
        header[8] = 8; // Bit depth.
        header[9] = 0; // Greyscale.
        WriteChunk(png, "IHDR", header);
        WriteChunk(png, "IDAT", raw.ToArray());
        WriteChunk(png, "IEND", []);
        return png.ToArray();
    }

    private static void WriteChunk(Stream stream, string type, byte[] data)
    {
        Span<byte> number = stackalloc byte[4];
        BinaryPrimitives.WriteInt32BigEndian(number, data.Length);
        stream.Write(number);
        var typeAndData = Encoding.ASCII.GetBytes(type).Concat(data).ToArray();
        stream.Write(typeAndData);
        BinaryPrimitives.WriteUInt32BigEndian(number, Providers.Cloud115.Cloud115Crypto.Crc32(typeAndData));
        stream.Write(number);
    }
}
