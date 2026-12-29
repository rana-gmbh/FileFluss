// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Text.Json.Serialization;

namespace FileFluss.Core.Models;

/// <summary>How the folder of a Cryptomator vault is drawn in a list.</summary>
public enum VaultFolderState
{
    Locked,
    Unlocked,
}

/// <summary>A Cryptomator vault opened before on an account — the macOS <c>CryptomatorVaultSessions.KnownVault</c>.</summary>
public sealed record KnownVault
{
    [JsonPropertyName("id")]
    public Guid Id { get; init; } = Guid.NewGuid();

    [JsonPropertyName("accountId")]
    public Guid AccountId { get; init; }

    /// <summary>The vault's folder on the account.</summary>
    [JsonPropertyName("path")]
    public string Path { get; init; } = "/";

    /// <summary>Whether its password is kept (so a check needs no read of the credential store).</summary>
    [JsonPropertyName("passwordStored")]
    public bool PasswordStored { get; init; }

    /// <summary>When its folder was deleted in FileFluss. Opened again, because the service still had it, it is a vault like the others.</summary>
    [JsonPropertyName("deletedOn")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public DateTimeOffset? DeletedOn { get; init; }

    [JsonIgnore]
    public string Name
    {
        get
        {
            var slash = Path.LastIndexOf('/');
            var name = Path[(slash + 1)..];
            return name.Length == 0 ? Path : name;
        }
    }

    [JsonIgnore]
    public string CredentialKey => "cryptomator-vault-" + Id.ToString().ToUpperInvariant();
}
