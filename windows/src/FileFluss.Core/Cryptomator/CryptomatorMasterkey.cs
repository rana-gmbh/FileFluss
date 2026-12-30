// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Buffers.Binary;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using FileFluss.Core.Models;

namespace FileFluss.Core.Cryptomator;

/// <summary>The two 256-bit keys a vault is encrypted with.</summary>
public sealed class CryptomatorMasterkey(byte[] encryptionKey, byte[] macKey)
{
    internal byte[] EncryptionKey { get; } = encryptionKey;

    internal byte[] MacKey { get; } = macKey;

    /// <summary>Both keys together, which is what signs the vault configuration.</summary>
    internal byte[] RawKey => [.. EncryptionKey, .. MacKey];
}

public enum CryptomatorVaultErrorKind
{
    WrongPassphrase,
    NotAVault,
    UnsupportedFormat,
    UnsupportedCipherCombo,
    UnsupportedKeyLoader,
    DamagedConfiguration,
    DamagedMasterkeyFile,
    DamagedFile,
    VaultGone,
    ServiceCannotHoldVaults,
}

/// <summary>Why a vault couldn't be opened, in words for the person opening it — the macOS <c>CryptomatorVaultError</c>.</summary>
public sealed class CryptomatorVaultException : Exception
{
    private CryptomatorVaultException(CryptomatorVaultErrorKind kind, string message)
        : base(message)
    {
        Kind = kind;
    }

    public CryptomatorVaultErrorKind Kind { get; }

    public static CryptomatorVaultException WrongPassphrase()
        => new(CryptomatorVaultErrorKind.WrongPassphrase, Localization.L("The vault password is wrong."));

    public static CryptomatorVaultException NotAVault()
        => new(CryptomatorVaultErrorKind.NotAVault, Localization.L("This folder is not a Cryptomator vault."));

    public static CryptomatorVaultException UnsupportedFormat(int format)
        => new(CryptomatorVaultErrorKind.UnsupportedFormat, Localization.L("This vault uses Cryptomator vault format {0}. FileFluss can open format 8 vaults, made by Cryptomator 1.6 or later.", format));

    public static CryptomatorVaultException UnsupportedCipherCombo(string combo)
        => new(CryptomatorVaultErrorKind.UnsupportedCipherCombo, Localization.L("This vault uses an encryption mode FileFluss doesn't know ({0}).", combo));

    public static CryptomatorVaultException UnsupportedKeyLoader()
        => new(CryptomatorVaultErrorKind.UnsupportedKeyLoader, Localization.L("This vault's key is kept by Cryptomator Hub. FileFluss can only open vaults that are unlocked with a password."));

    public static CryptomatorVaultException DamagedConfiguration()
        => new(CryptomatorVaultErrorKind.DamagedConfiguration, Localization.L("The vault's configuration file (vault.cryptomator) is damaged or doesn't match its masterkey."));

    public static CryptomatorVaultException DamagedMasterkeyFile()
        => new(CryptomatorVaultErrorKind.DamagedMasterkeyFile, Localization.L("The vault's masterkey file (masterkey.cryptomator) is damaged."));

    public static CryptomatorVaultException DamagedFile(string name)
        => new(CryptomatorVaultErrorKind.DamagedFile, Localization.L("“{0}” in the vault is damaged or was changed outside Cryptomator.", name));

    public static CryptomatorVaultException VaultGone()
        => new(CryptomatorVaultErrorKind.VaultGone, Localization.L("The vault was renamed, moved or deleted while something was being written into it."));

    public static CryptomatorVaultException ServiceCannotHoldVaults(CloudProviderType service)
        => new(CryptomatorVaultErrorKind.ServiceCannotHoldVaults, Localization.L("{0} doesn't accept the folder names a Cryptomator vault needs, so no vault can be created there.", service.DisplayName()));
}

/// <summary><c>masterkey.cryptomator</c>: both keys, wrapped with a key derived from the password by scrypt.</summary>
internal sealed record CryptomatorMasterkeyFile(
    [property: JsonPropertyName("version")] int Version,
    [property: JsonPropertyName("scryptSalt")] string ScryptSalt,
    [property: JsonPropertyName("scryptCostParam")] int ScryptCostParam,
    [property: JsonPropertyName("scryptBlockSize")] int ScryptBlockSize,
    [property: JsonPropertyName("primaryMasterKey")] string PrimaryMasterKey,
    [property: JsonPropertyName("hmacMasterKey")] string HmacMasterKey,
    [property: JsonPropertyName("versionMac")] string VersionMac)
{
    public static CryptomatorMasterkeyFile Parse(byte[] data)
    {
        try
        {
            return JsonSerializer.Deserialize<CryptomatorMasterkeyFile>(data) ?? throw CryptomatorVaultException.DamagedMasterkeyFile();
        }
        catch (JsonException)
        {
            throw CryptomatorVaultException.DamagedMasterkeyFile();
        }
    }

    /// <summary>
    /// Unlocks the keys. The password is tried as Unicode NFC first, which is how
    /// Cryptomator's own apps hand it over, then exactly as typed.
    /// </summary>
    public CryptomatorMasterkey Unlock(string passphrase, byte[]? pepper = null)
    {
        var nfc = passphrase.Normalize(NormalizationForm.FormC);
        try
        {
            return Unlock(Encoding.UTF8.GetBytes(nfc), pepper ?? []);
        }
        catch (CryptomatorVaultException e) when (e.Kind == CryptomatorVaultErrorKind.WrongPassphrase && nfc != passphrase)
        {
            return Unlock(Encoding.UTF8.GetBytes(passphrase), pepper ?? []);
        }
    }

    private CryptomatorMasterkey Unlock(byte[] password, byte[] pepper)
    {
        var salt = CryptomatorPrimitives.DecodeBase64(ScryptSalt);
        var wrappedEncryption = CryptomatorPrimitives.DecodeBase64(PrimaryMasterKey);
        var wrappedMac = CryptomatorPrimitives.DecodeBase64(HmacMasterKey);
        var storedVersionMac = CryptomatorPrimitives.DecodeBase64(VersionMac);
        if (salt is null || wrappedEncryption is null || wrappedMac is null || storedVersionMac is null)
        {
            throw CryptomatorVaultException.DamagedMasterkeyFile();
        }

        byte[] kek;
        try
        {
            kek = CryptomatorScrypt.Derive(password, [.. salt, .. pepper], ScryptCostParam, ScryptBlockSize, 1, 32);
        }
        catch (CryptomatorCryptoException)
        {
            throw CryptomatorVaultException.DamagedMasterkeyFile();
        }

        byte[] encryptionKey;
        byte[] macKey;
        try
        {
            encryptionKey = CryptomatorPrimitives.AesKeyUnwrap(kek, wrappedEncryption);
            macKey = CryptomatorPrimitives.AesKeyUnwrap(kek, wrappedMac);
        }
        catch (CryptomatorCryptoException e)
        {
            throw e.Unauthentic ? CryptomatorVaultException.WrongPassphrase() : CryptomatorVaultException.DamagedMasterkeyFile();
        }

        if (encryptionKey.Length != 32 || macKey.Length != 32)
        {
            throw CryptomatorVaultException.DamagedMasterkeyFile();
        }

        var expectedMac = HMACSHA256.HashData(macKey, VersionBytes(Version));
        if (!CryptographicOperations.FixedTimeEquals(expectedMac, storedVersionMac))
        {
            throw CryptomatorVaultException.DamagedMasterkeyFile();
        }

        return new CryptomatorMasterkey(encryptionKey, macKey);
    }

    /// <summary>A masterkey file as Cryptomator writes it: version 999 (the format lives in the vault configuration since format 8) and its MAC.</summary>
    public static byte[] Make(CryptomatorMasterkey masterkey, string passphrase, byte[] salt, int scryptCost)
    {
        var password = Encoding.UTF8.GetBytes(passphrase.Normalize(NormalizationForm.FormC));
        var kek = CryptomatorScrypt.Derive(password, salt, scryptCost, 8, 1, 32);
        const int version = 999;
        var file = new CryptomatorMasterkeyFile(
            version,
            Convert.ToBase64String(salt),
            scryptCost,
            8,
            Convert.ToBase64String(CryptomatorPrimitives.AesKeyWrap(kek, masterkey.EncryptionKey)),
            Convert.ToBase64String(CryptomatorPrimitives.AesKeyWrap(kek, masterkey.MacKey)),
            Convert.ToBase64String(HMACSHA256.HashData(masterkey.MacKey, VersionBytes(version))));
        return JsonSerializer.SerializeToUtf8Bytes(file, new JsonSerializerOptions { WriteIndented = true });
    }

    private static byte[] VersionBytes(int version)
    {
        var bytes = new byte[4];
        BinaryPrimitives.WriteUInt32BigEndian(bytes, unchecked((uint)version));
        return bytes;
    }
}

public enum CryptomatorCipherCombo
{
    SivGcm,
    SivCtrMac,
}

/// <summary><c>vault.cryptomator</c>: a JWT, signed with the masterkey, saying how the vault is laid out and where its key comes from.</summary>
internal sealed record CryptomatorVaultConfig(int Format, int ShorteningThreshold, CryptomatorCipherCombo CipherCombo, string MasterkeyFileName)
{
    public const string FileName = "vault.cryptomator";

    /// <summary>The parts of the token before its signature is checked: which key to load depends on them.</summary>
    internal sealed record Unverified(byte[] HeaderAndPayload, byte[] Signature, string Algorithm, string KeyId, JsonObject Payload);

    public static Unverified Decode(string token)
    {
        var parts = token.Trim().Split('.');
        if (parts.Length != 3)
        {
            throw CryptomatorVaultException.DamagedConfiguration();
        }

        var headerData = CryptomatorPrimitives.DecodeBase64Url(parts[0]);
        var payloadData = CryptomatorPrimitives.DecodeBase64Url(parts[1]);
        var signature = CryptomatorPrimitives.DecodeBase64Url(parts[2]);
        if (headerData is null || payloadData is null || signature is null)
        {
            throw CryptomatorVaultException.DamagedConfiguration();
        }

        try
        {
            var header = JsonNode.Parse(headerData) as JsonObject;
            var payload = JsonNode.Parse(payloadData) as JsonObject;
            var algorithm = header?["alg"]?.GetValue<string>();
            if (header is null || payload is null || algorithm is null)
            {
                throw CryptomatorVaultException.DamagedConfiguration();
            }

            var keyId = header["kid"] is JsonValue kid && kid.TryGetValue<string>(out var id) ? id : string.Empty;
            return new Unverified(Encoding.UTF8.GetBytes($"{parts[0]}.{parts[1]}"), signature, algorithm, keyId, payload);
        }
        catch (Exception e) when (e is JsonException or InvalidOperationException or FormatException)
        {
            throw CryptomatorVaultException.DamagedConfiguration();
        }
    }

    /// <summary>The masterkey file a token names, or why it can't be opened with a password.</summary>
    public static string MasterkeyFileNameOf(Unverified unverified)
    {
        const string prefix = "masterkeyfile:";
        if (!unverified.KeyId.StartsWith(prefix, StringComparison.Ordinal))
        {
            throw CryptomatorVaultException.UnsupportedKeyLoader();
        }

        var name = unverified.KeyId[prefix.Length..];
        // A plain file name beside vault.cryptomator; nothing that climbs out.
        if (name.Length == 0 || name.Contains('/') || name.Contains('\\') || name is "." or "..")
        {
            throw CryptomatorVaultException.DamagedConfiguration();
        }

        return name;
    }

    public static CryptomatorVaultConfig Verify(Unverified unverified, CryptomatorMasterkey masterkey)
    {
        var key = masterkey.RawKey;
        byte[]? expected = unverified.Algorithm switch
        {
            "HS256" => HMACSHA256.HashData(key, unverified.HeaderAndPayload),
            "HS384" => HMACSHA384.HashData(key, unverified.HeaderAndPayload),
            "HS512" => HMACSHA512.HashData(key, unverified.HeaderAndPayload),
            _ => null,
        };
        if (expected is null || !CryptographicOperations.FixedTimeEquals(expected, unverified.Signature))
        {
            throw CryptomatorVaultException.DamagedConfiguration();
        }

        var payload = unverified.Payload;
        var format = IntValue(payload["format"]) ?? throw CryptomatorVaultException.DamagedConfiguration();
        if (format != 8)
        {
            throw CryptomatorVaultException.UnsupportedFormat(format);
        }

        var comboName = payload["cipherCombo"] is JsonValue c && c.TryGetValue<string>(out var name) ? name : string.Empty;
        var combo = comboName switch
        {
            "SIV_GCM" => CryptomatorCipherCombo.SivGcm,
            "SIV_CTRMAC" => CryptomatorCipherCombo.SivCtrMac,
            _ => throw CryptomatorVaultException.UnsupportedCipherCombo(comboName),
        };
        var threshold = IntValue(payload["shorteningThreshold"]) ?? 220;
        if (threshold < 36)
        {
            throw CryptomatorVaultException.DamagedConfiguration();
        }

        return new CryptomatorVaultConfig(format, threshold, combo, MasterkeyFileNameOf(unverified));
    }

    /// <summary>A new vault's configuration: format 8, SIV_GCM, names shortened past 220 characters, signed HS256 with both keys.</summary>
    public static string MakeToken(CryptomatorMasterkey masterkey, string jti)
    {
        const string header = """{"kid":"masterkeyfile:masterkey.cryptomator","typ":"JWT","alg":"HS256"}""";
        var payload = $$"""{"jti":"{{jti}}","format":8,"cipherCombo":"SIV_GCM","shorteningThreshold":220}""";
        var signingInput = CryptomatorPrimitives.Base64Url(Encoding.UTF8.GetBytes(header), padded: false)
            + "." + CryptomatorPrimitives.Base64Url(Encoding.UTF8.GetBytes(payload), padded: false);
        var signature = HMACSHA256.HashData(masterkey.RawKey, Encoding.UTF8.GetBytes(signingInput));
        return signingInput + "." + CryptomatorPrimitives.Base64Url(signature, padded: false);
    }

    private static int? IntValue(JsonNode? node)
        => node is JsonValue value && value.TryGetValue<int>(out var number) ? number : null;
}
