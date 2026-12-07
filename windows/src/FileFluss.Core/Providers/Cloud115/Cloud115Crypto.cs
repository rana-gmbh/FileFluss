// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Globalization;
using System.Numerics;
using System.Security.Cryptography;
using System.Text;

namespace FileFluss.Core.Providers.Cloud115;

/// <summary>
/// The encodings 115's own apps use where its web API isn't plain JSON — port of the macOS
/// <c>Cloud115Crypto</c>.
///
/// <para>Only an account signed in with a QR code and no AppID (the "cookie" sign-in) needs
/// them: its download links come wrapped in M115, and its upload starts with a request wrapped
/// in EC115. The Open Platform sign-in uses documented JSON throughout.</para>
///
/// <para>Neither is secrecy: both ride inside HTTPS to 115, and their keys are fixed in every
/// 115 client. They are the format 115 expects.</para>
/// </summary>
internal static class Cloud115Crypto
{
    // MARK: - M115 (download links)

    /// <summary>1024-bit RSA modulus of 115's client key, used with the public exponent both ways.</summary>
    private static readonly BigInteger RsaModulus = new(
        Convert.FromHexString(
            "8686980c0f5a24c4b9d43020cd2c22703ff3f450756529058b1cf88f09b86021" +
            "36477198a6e2683149659bd122c33592fdb5ad47944ad1ea4d36c6b172aad633" +
            "8c3bb6ac6227502d010993ac967d1aef00f0c8e038de2e4d3bc2ec368af2e9f1" +
            "0a6f1eda4f7262f136420c07c331b871bf139f74f3010e3c4fe57df3afb71683"),
        isUnsigned: true,
        isBigEndian: true);

    private const int RsaBlockSize = 128;

    private static readonly byte[] XorKeySeed =
    [
        0xf0, 0xe5, 0x69, 0xae, 0xbf, 0xdc, 0xbf, 0x8a, 0x1a, 0x45, 0xe8, 0xbe, 0x7d, 0xa6, 0x73, 0xb8,
        0xde, 0x8f, 0xe7, 0xc4, 0x45, 0xda, 0x86, 0xc4, 0x9b, 0x64, 0x8b, 0x14, 0x6a, 0xb4, 0xf1, 0xaa,
        0x38, 0x01, 0x35, 0x9e, 0x26, 0x69, 0x2c, 0x86, 0x00, 0x6b, 0x4f, 0xa5, 0x36, 0x34, 0x62, 0xa6,
        0x2a, 0x96, 0x68, 0x18, 0xf2, 0x4a, 0xfd, 0xbd, 0x6b, 0x97, 0x8f, 0x4d, 0x8f, 0x89, 0x13, 0xb7,
        0x6c, 0x8e, 0x93, 0xed, 0x0e, 0x0d, 0x48, 0x3e, 0xd7, 0x2f, 0x88, 0xd8, 0xfe, 0xfe, 0x7e, 0x86,
        0x50, 0x95, 0x4f, 0xd1, 0xeb, 0x83, 0x26, 0x34, 0xdb, 0x66, 0x7b, 0x9c, 0x7e, 0x9d, 0x7a, 0x81,
        0x32, 0xea, 0xb6, 0x33, 0xde, 0x3a, 0xa9, 0x59, 0x34, 0x66, 0x3b, 0xaa, 0xba, 0x81, 0x60, 0x48,
        0xb9, 0xd5, 0x81, 0x9c, 0xf8, 0x6c, 0x84, 0x77, 0xff, 0x54, 0x78, 0x26, 0x5f, 0xbe, 0xe8, 0x1e,
        0x36, 0x9f, 0x34, 0x80, 0x5c, 0x45, 0x2c, 0x9b, 0x76, 0xd5, 0x1b, 0x8f, 0xcc, 0xc3, 0xb8, 0xf5,
    ];

    private static readonly byte[] XorClientKey = [0x78, 0x06, 0xad, 0x4c, 0x33, 0x86, 0x5d, 0x18, 0x4c, 0x01, 0x3f, 0x46];

    public static byte[] M115Key() => RandomNumberGenerator.GetBytes(16);

    /// <summary>
    /// Wraps a request payload: the key, then the payload scrambled with it, all RSA-encrypted
    /// in PKCS#1 v1.5-style blocks, base64.
    /// </summary>
    public static string M115Encode(byte[] input, byte[] key)
    {
        var body = input.ToArray();
        XorTransform(body, XorDeriveKey(key, 4));
        Array.Reverse(body);
        XorTransform(body, XorClientKey);
        var plain = key.Concat(body).ToArray();

        var output = new List<byte>();
        const int sliceSize = RsaBlockSize - 11;
        for (var offset = 0; offset < plain.Length; offset += sliceSize)
        {
            var slice = plain.AsSpan(offset, Math.Min(sliceSize, plain.Length - offset));
            var padSize = RsaBlockSize - slice.Length - 3;
            var padding = RandomNumberGenerator.GetBytes(padSize);
            var block = new byte[RsaBlockSize];
            block[1] = 2;
            for (var index = 0; index < padSize; index++)
            {
                block[2 + index] = (byte)(padding[index] % 0xff + 1);
            }

            slice.CopyTo(block.AsSpan(padSize + 3));
            output.AddRange(RsaPublic(block));
        }

        return Convert.ToBase64String(output.ToArray());
    }

    /// <summary>
    /// Unwraps 115's answer: RSA with the public exponent, then the scrambling undone with
    /// 115's key from the first 16 bytes and ours.
    /// </summary>
    public static byte[] M115Decode(string input, byte[] key)
    {
        byte[] bytes;
        try
        {
            bytes = Convert.FromBase64String(input);
        }
        catch (FormatException)
        {
            throw CloudProviderException.InvalidResponse();
        }

        if (bytes.Length == 0 || bytes.Length % RsaBlockSize != 0)
        {
            throw CloudProviderException.InvalidResponse();
        }

        var plain = new List<byte>();
        for (var start = 0; start < bytes.Length; start += RsaBlockSize)
        {
            var block = RsaPublic(bytes.AsSpan(start, RsaBlockSize).ToArray());

            // Skip the padding: everything up to the first zero after the block's leading byte.
            var separator = Array.IndexOf(block, (byte)0, 1);
            if (separator < 0)
            {
                throw CloudProviderException.InvalidResponse();
            }

            plain.AddRange(block.AsSpan(separator + 1).ToArray());
        }

        if (plain.Count <= 16)
        {
            throw CloudProviderException.InvalidResponse();
        }

        var output = plain.Skip(16).ToArray();
        XorTransform(output, XorDeriveKey(plain.Take(16).ToArray(), 12));
        Array.Reverse(output);
        XorTransform(output, XorDeriveKey(key, 4));
        return output;
    }

    public static byte[] XorDeriveKey(byte[] seed, int size)
    {
        var key = new byte[size];
        for (var index = 0; index < size; index++)
        {
            key[index] = (byte)((byte)(seed[index] + XorKeySeed[size * index]) ^ XorKeySeed[size * (size - index - 1)]);
        }

        return key;
    }

    /// <summary>The first <c>count % 4</c> bytes take the key from its start, and then the rest from its start again.</summary>
    public static void XorTransform(byte[] data, byte[] key)
    {
        var remainder = data.Length % 4;
        for (var index = 0; index < remainder; index++)
        {
            data[index] ^= key[index % key.Length];
        }

        for (var index = remainder; index < data.Length; index++)
        {
            data[index] ^= key[(index - remainder) % key.Length];
        }
    }

    /// <summary><c>block ^ 65537 mod n</c>, one full block in and out.</summary>
    public static byte[] RsaPublic(byte[] block)
    {
        var value = new BigInteger(block, isUnsigned: true, isBigEndian: true);
        var result = BigInteger.ModPow(value, 65537, RsaModulus).ToByteArray(isUnsigned: true, isBigEndian: true);
        if (result.Length >= RsaBlockSize)
        {
            return result;
        }

        var padded = new byte[RsaBlockSize];
        result.CopyTo(padded, RsaBlockSize - result.Length);
        return padded;
    }

    // MARK: - EC115 (upload start)

    /// <summary>
    /// 115 has its clients agree on an AES key with its upload server by ECDH on P-224. As on
    /// macOS, FileFluss uses one client key pair, generated once: this is its public key in
    /// 115's encoding (length, compressed point), and below is the secret it shares with 115's
    /// fixed server key.
    /// </summary>
    internal static readonly byte[] EcPublicKey = Convert.FromHexString("1d0254efa1cf01f62667388a2acb9c95bf58119843505fabeac75fa5d205");

    private static readonly byte[] EcAesKey = Convert.FromHexString("07f433b661a20b5d5d3164dad9e27140");
    private static readonly byte[] EcAesIv = Convert.FromHexString("d9e27140faf34196f193048443fb8887");
    private static readonly byte[] EcCrcSalt = Encoding.UTF8.GetBytes("^j>WD3Kr?J2gLFjD4W2y@");

    /// <summary>The <c>k_ec</c> query value: our public key and the time, masked with two random bytes, and a salted CRC over it all.</summary>
    public static string EcToken(long timestamp)
    {
        var random = RandomNumberGenerator.GetBytes(2);
        byte r1 = random[0], r2 = random[1];
        var time = unchecked((uint)timestamp);
        byte[] timeBytes = [(byte)(time >> 24), (byte)(time >> 16), (byte)(time >> 8), (byte)time];

        var token = new List<byte>(48);
        for (var index = 0; index < 15; index++)
        {
            token.Add((byte)(EcPublicKey[index] ^ r1));
        }

        token.AddRange([r1, (byte)(0x73 ^ r1), r1, r1, r1]);
        for (var index = 0; index < 4; index++)
        {
            token.Add((byte)(r1 ^ timeBytes[3 - index]));
        }

        for (var index = 15; index < EcPublicKey.Length; index++)
        {
            token.Add((byte)(EcPublicKey[index] ^ r2));
        }

        token.AddRange([r2, (byte)(0x01 ^ r2), r2, r2, r2]);
        var crc = Crc32([.. EcCrcSalt, .. token]);
        token.AddRange([(byte)crc, (byte)(crc >> 8), (byte)(crc >> 16), (byte)(crc >> 24)]);
        return Convert.ToBase64String(token.ToArray());
    }

    public static byte[] EcEncrypt(byte[] plain)
    {
        using var aes = Aes.Create();
        aes.Key = EcAesKey;
        return aes.EncryptCbc(plain, EcAesIv, PaddingMode.PKCS7);
    }

    /// <summary>115's answer: AES, then a two-byte little-endian length and an LZ4 block of that length.</summary>
    public static byte[] EcDecrypt(byte[] cipher)
    {
        var usable = cipher.AsSpan(0, cipher.Length - cipher.Length % 16).ToArray();
        byte[] block;
        try
        {
            using var aes = Aes.Create();
            aes.Key = EcAesKey;
            block = aes.DecryptCbc(usable, EcAesIv, PaddingMode.None);
        }
        catch (CryptographicException)
        {
            throw CloudProviderException.InvalidResponse();
        }

        if (block.Length < 2)
        {
            throw CloudProviderException.InvalidResponse();
        }

        var length = block[0] | (block[1] << 8);
        if (length + 2 > block.Length)
        {
            throw CloudProviderException.InvalidResponse();
        }

        return Lz4DecompressBlock(block.AsSpan(2, length).ToArray(), 0x10000);
    }

    /// <summary>Decodes one raw LZ4 block (no frame header).</summary>
    public static byte[] Lz4DecompressBlock(byte[] source, int maxOutput)
    {
        var output = new List<byte>();
        var index = 0;

        int ReadLength(int length)
        {
            if (length != 15)
            {
                return length;
            }

            while (true)
            {
                if (index >= source.Length)
                {
                    throw CloudProviderException.InvalidResponse();
                }

                var next = source[index++];
                length += next;
                if (next != 255)
                {
                    return length;
                }
            }
        }

        while (index < source.Length)
        {
            var token = source[index++];
            var literals = ReadLength(token >> 4);
            if (index + literals > source.Length || output.Count + literals > maxOutput)
            {
                throw CloudProviderException.InvalidResponse();
            }

            output.AddRange(source.AsSpan(index, literals).ToArray());
            index += literals;

            // The last sequence is literals only.
            if (index >= source.Length)
            {
                break;
            }

            if (index + 2 > source.Length)
            {
                throw CloudProviderException.InvalidResponse();
            }

            var offset = source[index] | (source[index + 1] << 8);
            index += 2;
            var match = ReadLength(token & 0x0f) + 4;
            if (offset <= 0 || offset > output.Count || output.Count + match > maxOutput)
            {
                throw CloudProviderException.InvalidResponse();
            }

            var start = output.Count - offset;
            for (var step = 0; step < match; step++)
            {
                output.Add(output[start + step]);
            }
        }

        return output.ToArray();
    }

    private static readonly uint[] CrcTable = Enumerable.Range(0, 256).Select(value =>
    {
        var crc = (uint)value;
        for (var bit = 0; bit < 8; bit++)
        {
            crc = (crc & 1) != 0 ? 0xEDB88320 ^ (crc >> 1) : crc >> 1;
        }

        return crc;
    }).ToArray();

    /// <summary>The IEEE CRC-32.</summary>
    public static uint Crc32(ReadOnlySpan<byte> bytes)
    {
        var crc = 0xFFFFFFFFu;
        foreach (var value in bytes)
        {
            crc = CrcTable[(crc ^ value) & 0xff] ^ (crc >> 8);
        }

        return crc ^ 0xFFFFFFFFu;
    }

    // MARK: - Upload signatures (cookie sign-in)

    /// <summary>
    /// The version of 115's own app that uploads claim to be, as 115's current
    /// clients send it. With an older one, or a request laid out otherwise than
    /// theirs, 115 answers "token invalid".
    /// </summary>
    public const string UploadAppVersion = "36.2.28";
    private const string UploadMd5Salt = "Qclm8MGWUv59TnrR0XPg";

    public static string UploadSignature(string userId, string userKey, string fileId, string target)
    {
        var inner = Sha1Hex(Encoding.UTF8.GetBytes(userId + fileId + target + "0"));
        return Sha1Hex(Encoding.UTF8.GetBytes(userKey + inner + "000000")).ToUpperInvariant();
    }

    public static string UploadToken(string userId, string fileId, string fileSize, string signKey, string signValue, string timestamp, string appVersion)
    {
        var userHash = Md5Hex(Encoding.UTF8.GetBytes(userId));
        var raw = UploadMd5Salt + fileId + fileSize + signKey + signValue + userId + timestamp + userHash + appVersion;
        return Md5Hex(Encoding.UTF8.GetBytes(raw));
    }

    // MARK: - Aliyun OSS (both sign-ins upload there)

    /// <summary>
    /// OSS's V1 header signature. <paramref name="ossHeaders"/> are the <c>x-oss-*</c> headers
    /// the request carries; <paramref name="resource"/> is <c>/bucket/object</c> plus any
    /// sub-resource (<c>?uploads</c>, <c>?partNumber=…&amp;uploadId=…</c>).
    /// </summary>
    public static string OssAuthorization(
        string method,
        string contentType,
        string date,
        IReadOnlyDictionary<string, string> ossHeaders,
        string resource,
        string accessKeyId,
        string accessKeySecret)
    {
        var canonicalHeaders = string.Concat(ossHeaders
            .Select(pair => (Key: pair.Key.ToLowerInvariant(), pair.Value))
            .OrderBy(pair => pair.Key, StringComparer.Ordinal)
            .Select(pair => $"{pair.Key}:{pair.Value}\n"));
        var stringToSign = $"{method}\n\n{contentType}\n{date}\n{canonicalHeaders}{resource}";
        var signature = HMACSHA1.HashData(Encoding.UTF8.GetBytes(accessKeySecret), Encoding.UTF8.GetBytes(stringToSign));
        return $"OSS {accessKeyId}:{Convert.ToBase64String(signature)}";
    }

    public static string HttpDate(DateTimeOffset? date = null)
        => (date ?? DateTimeOffset.UtcNow).ToUniversalTime().ToString("r", CultureInfo.InvariantCulture);

    // MARK: - Hashes

// SHA-1 and MD5 are what 115's protocol specifies, not a security choice.
    public static string Sha1Hex(byte[] bytes) => Convert.ToHexStringLower(SHA1.HashData(bytes));

    public static string Md5Hex(byte[] bytes) => Convert.ToHexStringLower(MD5.HashData(bytes));
}
