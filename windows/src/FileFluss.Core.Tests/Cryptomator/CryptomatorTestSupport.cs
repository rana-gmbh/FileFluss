// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Runtime.CompilerServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using FileFluss.Core.Cryptomator;
using FileFluss.Core.Tests.Support;

namespace FileFluss.Core.Tests.Cryptomator;

internal static class CryptomatorTestSupport
{
    public static byte[] Hex(string hex) => Convert.FromHexString(hex);

    public static byte[] Repeat(byte value, int count) => Enumerable.Repeat(value, count).ToArray();

    public static byte[] Pattern(int count, int modulo) => Enumerable.Range(0, count).Select(i => (byte)(i % modulo)).ToArray();

    /// <summary>A folder of its own in the temp folder, removed with everything in it.</summary>
    public sealed class TempFolder : IDisposable
    {
        public TempFolder() => Directory.CreateDirectory(Path);

        public string Path { get; } = System.IO.Path.Combine(System.IO.Path.GetTempPath(), "CryptomatorTests-" + Guid.NewGuid().ToString("N"));

        public string File(string? name = null) => System.IO.Path.Combine(Path, name ?? Guid.NewGuid().ToString("N"));

        public string Write(byte[] bytes)
        {
            var file = File();
            System.IO.File.WriteAllBytes(file, bytes);
            return file;
        }

        public void Dispose()
        {
            try
            {
                Directory.Delete(Path, recursive: true);
            }
            catch (IOException)
            {
            }
        }
    }

    /// <summary>The Mac's test fixture: a vault Cryptomator 1.20 made, loaded into memory.</summary>
    public static MemoryCloudProvider FixtureVault([CallerFilePath] string here = "")
    {
        var repository = Path.GetFullPath(Path.Combine(Path.GetDirectoryName(here)!, "..", "..", "..", ".."));
        var root = Path.Combine(repository, "Packages", "FileFlussCore", "Tests", "FileFlussCoreTests", "Fixtures", "Cryptomator-120");
        var cloud = new MemoryCloudProvider();
        foreach (var entry in Directory.EnumerateFileSystemEntries(root, "*", SearchOption.AllDirectories))
        {
            var path = "/" + Path.GetRelativePath(root, entry).Replace('\\', '/');
            if (Directory.Exists(entry))
            {
                cloud.AddFolder(path);
            }
            else
            {
                cloud.AddBytes(path, File.ReadAllBytes(entry));
            }
        }

        return cloud;
    }
}

/// <summary>Builds a format 8 vault as Cryptomator lays one out, from the primitives the vector tests pin.</summary>
internal sealed class TestVault
{
    public static readonly CryptomatorMasterkey Masterkey = new(
        Enumerable.Range(0, 32).Select(i => (byte)i).ToArray(),
        Enumerable.Range(0, 32).Select(i => (byte)(200 - i)).ToArray());

    private readonly Dictionary<string, string> _dirIds = new(StringComparer.Ordinal) { ["/"] = string.Empty };

    public TestVault(MemoryCloudProvider cloud, string root, string passphrase)
    {
        Cloud = cloud;
        Root = root;
        Cryptor = new CryptomatorCryptor(Masterkey, CryptomatorCipherCombo.SivGcm);

        // A small scrypt cost: these tests are about the format.
        var salt = CryptomatorTestSupport.Repeat(9, 8);
        var kek = CryptomatorScrypt.Derive(Encoding.UTF8.GetBytes(passphrase), salt, 1024, 8, 1, 32);
        var masterkeyFile = new Dictionary<string, object>
        {
            ["version"] = 999,
            ["scryptSalt"] = Convert.ToBase64String(salt),
            ["scryptCostParam"] = 1024,
            ["scryptBlockSize"] = 8,
            ["primaryMasterKey"] = Convert.ToBase64String(CryptomatorPrimitives.AesKeyWrap(kek, Masterkey.EncryptionKey)),
            ["hmacMasterKey"] = Convert.ToBase64String(CryptomatorPrimitives.AesKeyWrap(kek, Masterkey.MacKey)),
            ["versionMac"] = Convert.ToBase64String(HMACSHA256.HashData(Masterkey.MacKey, new byte[] { 0, 0, 0x03, 0xE7 })),
        };
        cloud.AddBytes(root + "/masterkey.cryptomator", JsonSerializer.SerializeToUtf8Bytes(masterkeyFile));
        cloud.AddFile(root + "/vault.cryptomator", ConfigToken(Masterkey));
        cloud.AddFolder(root + "/" + Cryptor.DirectoryPath(string.Empty));
    }

    public MemoryCloudProvider Cloud { get; }

    public string Root { get; }

    public CryptomatorCryptor Cryptor { get; }

    public static string ConfigToken(CryptomatorMasterkey key, int format = 8, string keyId = "masterkeyfile:masterkey.cryptomator")
    {
        var header = "{\"kid\":\"" + keyId + "\",\"typ\":\"JWT\",\"alg\":\"HS256\"}";
        var payload = "{\"jti\":\"ce7a6f4f-1d3c-4b2e-9d0c-1b2a3c4d5e6f\",\"format\":" + format + ",\"cipherCombo\":\"SIV_GCM\",\"shorteningThreshold\":220}";
        var signingInput = CryptomatorPrimitives.Base64Url(Encoding.UTF8.GetBytes(header), padded: false) + "." + CryptomatorPrimitives.Base64Url(Encoding.UTF8.GetBytes(payload), padded: false);
        var signature = HMACSHA256.HashData(key.RawKey, Encoding.UTF8.GetBytes(signingInput));
        return signingInput + "." + CryptomatorPrimitives.Base64Url(signature, padded: false);
    }

    private (string Node, bool Shortened, string LongName) NodeFor(string path)
    {
        var slash = path.LastIndexOf('/');
        var parent = slash <= 0 ? "/" : path[..slash];
        var parentDirId = _dirIds[parent];
        var folder = Root + "/" + Cryptor.DirectoryPath(parentDirId);
        var longName = Cryptor.EncryptName(path[(slash + 1)..], parentDirId) + ".c9r";
        return longName.Length > 220
            ? (folder + "/" + CryptomatorCryptor.ShortenedName(longName), true, longName)
            : (folder + "/" + longName, false, longName);
    }

    public void AddFolder(string path)
    {
        var dirId = Guid.NewGuid().ToString().ToLowerInvariant();
        var target = NodeFor(path);
        Cloud.AddFile(target.Node + "/dir.c9r", dirId);
        if (target.Shortened)
        {
            Cloud.AddFile(target.Node + "/name.c9s", target.LongName);
        }

        Cloud.AddBytes(Root + "/" + Cryptor.DirectoryPath(dirId) + "/dirid.c9r", new byte[96]);
        _dirIds[path] = dirId;
    }

    public void AddFile(string path, byte[] data)
    {
        using var folder = new CryptomatorTestSupport.TempFolder();
        var clear = folder.Write(data);
        var cipher = folder.File();
        Cryptor.EncryptFile(clear, cipher);
        var encrypted = File.ReadAllBytes(cipher);
        var target = NodeFor(path);
        if (target.Shortened)
        {
            Cloud.AddBytes(target.Node + "/contents.c9r", encrypted);
            Cloud.AddFile(target.Node + "/name.c9s", target.LongName);
        }
        else
        {
            Cloud.AddBytes(target.Node, encrypted);
        }
    }
}
