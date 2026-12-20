// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Buffers.Binary;
using System.Security.Cryptography;
using System.Text;

namespace FileFluss.Core.Cryptomator;

/// <summary>
/// Encrypts and decrypts what a format 8 vault holds — folder ids, names, file headers and
/// 32 KiB content chunks — with either cipher combination. The macOS <c>CryptomatorCryptor</c>.
/// </summary>
internal sealed class CryptomatorCryptor
{
    public const int CleartextChunkSize = 32 * 1024;

    private readonly Func<int, byte[]> _random;

    public CryptomatorCryptor(CryptomatorMasterkey masterkey, CryptomatorCipherCombo cipherCombo, Func<int, byte[]>? random = null)
    {
        Masterkey = masterkey;
        CipherCombo = cipherCombo;
        _random = random ?? RandomNumberGenerator.GetBytes;
    }

    public CryptomatorMasterkey Masterkey { get; }

    public CryptomatorCipherCombo CipherCombo { get; }

    private bool Gcm => CipherCombo == CryptomatorCipherCombo.SivGcm;

    private int HeaderNonceSize => Gcm ? 12 : 16;

    private int ChunkNonceSize => Gcm ? 12 : 16;

    private int ChunkTagSize => Gcm ? 16 : 32;

    public int HeaderSize => HeaderNonceSize + 40 + ChunkTagSize;

    public int ChunkOverhead => ChunkNonceSize + ChunkTagSize;

    public int CiphertextChunkSize => CleartextChunkSize + ChunkOverhead;

    // MARK: - Sizes

    /// <summary>The cleartext size of a file of <paramref name="ciphertextSize"/> bytes; null when no file can have that size.</summary>
    public long? CleartextSize(long ciphertextSize)
    {
        var payload = ciphertextSize - HeaderSize;
        if (payload < 0)
        {
            return null;
        }

        var fullChunks = payload / CiphertextChunkSize;
        var remainder = payload % CiphertextChunkSize;
        if (remainder == 0)
        {
            return fullChunks * CleartextChunkSize;
        }

        return remainder > ChunkOverhead ? (fullChunks * CleartextChunkSize) + remainder - ChunkOverhead : null;
    }

    public long CiphertextSize(long cleartextSize)
    {
        var chunks = (cleartextSize / CleartextChunkSize) + (cleartextSize % CleartextChunkSize > 0 ? 1 : 0);
        return HeaderSize + cleartextSize + (chunks * ChunkOverhead);
    }

    // MARK: - Folder ids and names

    /// <summary>Where a folder's content lives: <c>d/XX/YYYY…</c>.</summary>
    public string DirectoryPath(string dirId)
    {
        var hash = HashDirId(Encoding.UTF8.GetBytes(dirId));
        return $"d/{hash[..2]}/{hash[2..]}";
    }

    public string HashDirId(byte[] dirId)
    {
        var encrypted = CryptomatorPrimitives.SivEncrypt(Masterkey.EncryptionKey, Masterkey.MacKey, dirId, []);
        return CryptomatorPrimitives.Base32(SHA1.HashData(encrypted));
    }

    public string EncryptName(string name, string parentDirId)
    {
        var cleartext = Encoding.UTF8.GetBytes(name.Normalize(NormalizationForm.FormC));
        var encrypted = CryptomatorPrimitives.SivEncrypt(Masterkey.EncryptionKey, Masterkey.MacKey, cleartext, [Encoding.UTF8.GetBytes(parentDirId)]);
        return CryptomatorPrimitives.Base64Url(encrypted);
    }

    public string DecryptName(string encryptedName, string parentDirId)
    {
        var ciphertext = CryptomatorPrimitives.DecodeBase64Url(encryptedName) ?? throw new CryptomatorCryptoException("not base64url");
        var cleartext = CryptomatorPrimitives.SivDecrypt(Masterkey.EncryptionKey, Masterkey.MacKey, ciphertext, [Encoding.UTF8.GetBytes(parentDirId)]);
        try
        {
            return new UTF8Encoding(false, throwOnInvalidBytes: true).GetString(cleartext);
        }
        catch (DecoderFallbackException)
        {
            throw new CryptomatorCryptoException("name is not UTF-8");
        }
    }

    /// <summary>The name a too-long encrypted name is kept under: base64url(SHA-1) + ".c9s".</summary>
    public static string ShortenedName(string longName)
        => CryptomatorPrimitives.Base64Url(SHA1.HashData(Encoding.UTF8.GetBytes(longName))) + ".c9s";

    // MARK: - File header

    internal sealed record FileHeader(byte[] Nonce, byte[] ContentKey);

    public FileHeader CreateHeader() => new(_random(HeaderNonceSize), _random(32));

    public byte[] EncryptHeader(FileHeader header)
    {
        byte[] payload = [.. Enumerable.Repeat((byte)0xFF, 8), .. header.ContentKey];
        if (Gcm)
        {
            var ciphertext = new byte[payload.Length];
            var tag = new byte[16];
            using var gcm = new AesGcm(Masterkey.EncryptionKey, 16);
            gcm.Encrypt(header.Nonce, payload, ciphertext, tag);
            return [.. header.Nonce, .. ciphertext, .. tag];
        }

        var encrypted = CryptomatorPrimitives.AesCtr(Masterkey.EncryptionKey, header.Nonce, payload);
        var mac = Hmac(header.Nonce, encrypted);
        return [.. header.Nonce, .. encrypted, .. mac];
    }

    public FileHeader DecryptHeader(ReadOnlySpan<byte> bytes)
    {
        if (bytes.Length != HeaderSize)
        {
            throw new CryptomatorCryptoException("header too short");
        }

        var nonce = bytes[..HeaderNonceSize].ToArray();
        var ciphertext = bytes.Slice(HeaderNonceSize, 40);
        var tag = bytes[(HeaderNonceSize + 40)..];
        byte[] payload;
        if (Gcm)
        {
            payload = new byte[40];
            try
            {
                using var gcm = new AesGcm(Masterkey.EncryptionKey, 16);
                gcm.Decrypt(nonce, ciphertext, tag, payload);
            }
            catch (AuthenticationTagMismatchException)
            {
                throw CryptomatorCryptoException.Failed();
            }
        }
        else
        {
            var expected = Hmac(nonce, ciphertext.ToArray());
            if (!CryptographicOperations.FixedTimeEquals(expected, tag))
            {
                throw CryptomatorCryptoException.Failed();
            }

            payload = CryptomatorPrimitives.AesCtr(Masterkey.EncryptionKey, nonce, ciphertext);
        }

        return new FileHeader(nonce, payload[8..]);
    }

    /// <summary>HMAC-SHA256 with the MAC key over the parts, one after the other.</summary>
    private byte[] Hmac(params byte[][] parts)
    {
        using var hmac = IncrementalHash.CreateHMAC(HashAlgorithmName.SHA256, Masterkey.MacKey);
        foreach (var part in parts)
        {
            hmac.AppendData(part);
        }

        return hmac.GetHashAndReset();
    }

    // MARK: - Chunks

    private static byte[] ChunkNumberBytes(long number)
    {
        var bytes = new byte[8];
        BinaryPrimitives.WriteInt64BigEndian(bytes, number);
        return bytes;
    }

    public byte[] EncryptChunk(ReadOnlySpan<byte> cleartext, long number, FileHeader header)
    {
        var nonce = _random(ChunkNonceSize);
        if (Gcm)
        {
            var ciphertext = new byte[cleartext.Length];
            var tag = new byte[16];
            using var gcm = new AesGcm(header.ContentKey, 16);
            gcm.Encrypt(nonce, cleartext, ciphertext, tag, [.. ChunkNumberBytes(number), .. header.Nonce]);
            return [.. nonce, .. ciphertext, .. tag];
        }

        var encrypted = CryptomatorPrimitives.AesCtr(header.ContentKey, nonce, cleartext);
        var mac = Hmac(header.Nonce, ChunkNumberBytes(number), nonce, encrypted);
        return [.. nonce, .. encrypted, .. mac];
    }

    public byte[] DecryptChunk(ReadOnlySpan<byte> bytes, long number, FileHeader header)
    {
        if (bytes.Length < ChunkOverhead)
        {
            throw new CryptomatorCryptoException("chunk too short");
        }

        var nonce = bytes[..ChunkNonceSize];
        var ciphertextEnd = bytes.Length - ChunkTagSize;
        var ciphertext = bytes[ChunkNonceSize..ciphertextEnd];
        var tag = bytes[ciphertextEnd..];
        if (Gcm)
        {
            var cleartext = new byte[ciphertext.Length];
            try
            {
                using var gcm = new AesGcm(header.ContentKey, 16);
                gcm.Decrypt(nonce, ciphertext, tag, cleartext, [.. ChunkNumberBytes(number), .. header.Nonce]);
            }
            catch (AuthenticationTagMismatchException)
            {
                throw CryptomatorCryptoException.Failed();
            }

            return cleartext;
        }

        var expected = Hmac(header.Nonce, ChunkNumberBytes(number), nonce.ToArray(), ciphertext.ToArray());
        if (!CryptographicOperations.FixedTimeEquals(expected, tag))
        {
            throw CryptomatorCryptoException.Failed();
        }

        return CryptomatorPrimitives.AesCtr(header.ContentKey, nonce.ToArray(), ciphertext);
    }

    // MARK: - Whole files

    /// <summary>Decrypts a vault file; <paramref name="onChunk"/> gets the ciphertext bytes of each chunk. Leaves nothing behind on failure.</summary>
    public void DecryptFile(string source, string destination, Action<long>? onChunk = null, CancellationToken cancellationToken = default)
    {
        var finished = false;
        try
        {
            using var input = File.OpenRead(source);
            using var output = File.Create(destination);
            var headerBytes = new byte[HeaderSize];
            var read = input.ReadAtLeast(headerBytes, HeaderSize, throwOnEndOfStream: false);
            var header = DecryptHeader(headerBytes.AsSpan(0, read));
            var buffer = new byte[CiphertextChunkSize];
            for (long number = 0; ; number++)
            {
                cancellationToken.ThrowIfCancellationRequested();
                var count = input.ReadAtLeast(buffer, buffer.Length, throwOnEndOfStream: false);
                if (count == 0)
                {
                    break;
                }

                output.Write(DecryptChunk(buffer.AsSpan(0, count), number, header));
                onChunk?.Invoke(count);
            }

            finished = true;
        }
        finally
        {
            if (!finished)
            {
                TryDelete(destination);
            }
        }
    }

    /// <summary>Encrypts a file for the vault; <paramref name="onChunk"/> gets the cleartext bytes of each chunk. Leaves nothing behind on failure.</summary>
    public void EncryptFile(string source, string destination, Action<long>? onChunk = null, CancellationToken cancellationToken = default)
    {
        var finished = false;
        try
        {
            using var input = File.OpenRead(source);
            using var output = File.Create(destination);
            var header = CreateHeader();
            output.Write(EncryptHeader(header));
            var buffer = new byte[CleartextChunkSize];
            for (long number = 0; ; number++)
            {
                cancellationToken.ThrowIfCancellationRequested();
                var count = input.ReadAtLeast(buffer, buffer.Length, throwOnEndOfStream: false);
                if (count == 0)
                {
                    break;
                }

                output.Write(EncryptChunk(buffer.AsSpan(0, count), number, header));
                onChunk?.Invoke(count);
            }

            finished = true;
        }
        finally
        {
            if (!finished)
            {
                TryDelete(destination);
            }
        }
    }

    private static void TryDelete(string path)
    {
        try
        {
            File.Delete(path);
        }
        catch (IOException)
        {
        }
        catch (UnauthorizedAccessException)
        {
        }
    }
}
