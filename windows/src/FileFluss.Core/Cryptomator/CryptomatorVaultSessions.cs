// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Text;
using FileFluss.Core.Diagnostics;
using FileFluss.Core.Models;
using FileFluss.Core.Providers;
using FileFluss.Core.Security;
using FileFluss.Core.Services;
using FileFluss.Core.Settings;

namespace FileFluss.Core.Cryptomator;

/// <summary>
/// The vaults FileFluss knows — the macOS <c>CryptomatorVaultSessions</c>: which were opened
/// before (kept across launches, listed in the sidebar), which are unlocked now, and the
/// passwords the person chose to keep (in the credential store, protected for this Windows
/// user, never in the settings). The keys of an unlocked vault live in the provider hub.
///
/// <para>Its methods continue on the caller's thread, so the list changes on the UI thread;
/// <see cref="Changed"/> may also come from another thread, when the hub's providers change.</para>
/// </summary>
public sealed class CryptomatorVaultSessions
{
    private const string Category = "Cryptomator";

    /// <summary>Above this many subfolders a folder isn't searched for a vault inside it.</summary>
    public const int SubfolderLimit = 50;

    private readonly ProviderHub _hub;
    private readonly SettingsStore _settings;
    private readonly ICredentialStore _credentials;

    public CryptomatorVaultSessions(ProviderHub hub, SettingsStore settings, ICredentialStore credentials)
    {
        _hub = hub;
        _settings = settings;
        _credentials = credentials;
        // Locking, unlocking, and an account going away all change what the hub holds.
        hub.ProviderChanged += (_, _) => Changed?.Invoke(this, EventArgs.Empty);
    }

    /// <summary>Raised when a vault was added, removed, unlocked or locked, or its password kept or forgotten.</summary>
    public event EventHandler? Changed;

    public IReadOnlyList<KnownVault> Known => _settings.Settings.CryptomatorVaults;

    // MARK: - Looking up

    public KnownVault? Find(Guid accountId, string path)
    {
        path = CryptomatorVaultProvider.Normalized(path);
        return Known.FirstOrDefault(v => v.AccountId == accountId && v.Path == path);
    }

    public bool IsUnlocked(KnownVault vault) => _hub.IsVaultUnlocked(vault.AccountId, vault.Path);

    public bool HasStoredPassword(KnownVault vault) => Known.FirstOrDefault(v => v.Id == vault.Id)?.PasswordStored ?? false;

    /// <summary>
    /// How to draw an account's folder: as the vault FileFluss knows it to be, as a locked one
    /// when a listing <paramref name="recognized"/> it, or — null — as an ordinary folder.
    /// </summary>
    public VaultFolderState? FolderState(Guid accountId, string path, bool recognized)
        => Find(accountId, path) is { } vault && IsUnlocked(vault) ? VaultFolderState.Unlocked
            : recognized || Find(accountId, path) is not null ? VaultFolderState.Locked
            : null;

    // MARK: - Unlocking and locking

    /// <summary>Unlocks the vault in <paramref name="path"/> and remembers it, and its password when asked to.</summary>
    public async Task<KnownVault> UnlockAsync(Guid accountId, string path, string passphrase, bool rememberPassword, CancellationToken cancellationToken = default)
    {
        path = CryptomatorVaultProvider.Normalized(path);
        // On the thread pool (a provider's first steps may block), then back on the caller's
        // thread: the list of known vaults changes there.
        await Task.Run(() => _hub.UnlockVaultAsync(accountId, path, passphrase, cancellationToken), cancellationToken);
        return Opened(accountId, path, passphrase, rememberPassword);
    }

    /// <summary>Creates a vault named <paramref name="name"/> in <paramref name="parentPath"/>, unlocked.</summary>
    public async Task<KnownVault> CreateAsync(Guid accountId, string parentPath, string name, string passphrase, bool rememberPassword, CancellationToken cancellationToken = default)
    {
        var path = CryptomatorVaultProvider.Join(CryptomatorVaultProvider.Normalized(parentPath), name);
        await Task.Run(() => _hub.CreateVaultAsync(accountId, path, passphrase, cancellationToken), cancellationToken);
        SupportLogger.Shared.Log("Cryptomator vault created on an account", Category);
        return Opened(accountId, path, passphrase, rememberPassword);
    }

    /// <summary>Unlocks a known vault with its kept password. False when there is none or it no longer fits.</summary>
    public async Task<bool> UnlockWithStoredPasswordAsync(Guid accountId, string path, CancellationToken cancellationToken = default)
    {
        if (Find(accountId, path) is not { } vault)
        {
            return false;
        }

        if (IsUnlocked(vault))
        {
            return true;
        }

        if (!vault.PasswordStored)
        {
            return false;
        }

        if (_credentials.Load(vault.CredentialKey) is not { } data)
        {
            SetPasswordStored(vault, false);
            return false;
        }

        try
        {
            var passphrase = Encoding.UTF8.GetString(data);
            await Task.Run(() => _hub.UnlockVaultAsync(accountId, vault.Path, passphrase, cancellationToken), cancellationToken);
            return true;
        }
        catch (CryptomatorVaultException e) when (e.Kind == CryptomatorVaultErrorKind.WrongPassphrase)
        {
            // Changed in Cryptomator since: ask again.
            ForgetPassword(vault);
            return false;
        }
        catch (Exception e) when (e is CryptomatorVaultException or CloudProviderException or IOException or HttpRequestException)
        {
            SupportLogger.Shared.Log("Unlocking a Cryptomator vault failed: " + e.Message, Category, LogLevel.Notice);
            return false;
        }
    }

    public void Lock(KnownVault vault) => _hub.LockVault(vault.AccountId, vault.Path);

    /// <summary>Locks the vault, forgets its password and takes it off the list. The vault itself stays on the account.</summary>
    public void Forget(KnownVault vault)
    {
        Lock(vault);
        if (vault.PasswordStored)
        {
            _credentials.Delete(vault.CredentialKey);
        }

        _settings.Settings.CryptomatorVaults = Known.Where(v => v.Id != vault.Id).ToList();
        Changed?.Invoke(this, EventArgs.Empty);
    }

    public void ForgetPassword(KnownVault vault)
    {
        _credentials.Delete(vault.CredentialKey);
        SetPasswordStored(vault, false);
    }

    /// <summary>For an account that is removed: its vaults, and their passwords, go with it.</summary>
    public void ForgetVaults(Guid accountId)
    {
        var gone = Known.Where(v => v.AccountId == accountId).ToList();
        if (gone.Count == 0)
        {
            return;
        }

        foreach (var vault in gone)
        {
            if (vault.PasswordStored)
            {
                _credentials.Delete(vault.CredentialKey);
            }
        }

        _settings.Settings.CryptomatorVaults = Known.Where(v => v.AccountId != accountId).ToList();
        Changed?.Invoke(this, EventArgs.Empty);
    }

    private KnownVault Opened(Guid accountId, string path, string passphrase, bool rememberPassword)
    {
        var vault = Find(accountId, path);
        if (vault is null)
        {
            vault = new KnownVault { AccountId = accountId, Path = path };
            _settings.Settings.CryptomatorVaults = [.. Known, vault];
        }

        if (rememberPassword)
        {
            try
            {
                _credentials.Save(vault.CredentialKey, Encoding.UTF8.GetBytes(passphrase));
                vault = SetPasswordStored(vault, true, notify: false);
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException or System.Security.Cryptography.CryptographicException)
            {
                SupportLogger.Shared.Log("Keeping a vault password failed: " + e.Message, Category, LogLevel.Notice);
            }
        }

        Changed?.Invoke(this, EventArgs.Empty);
        return vault;
    }

    private KnownVault SetPasswordStored(KnownVault vault, bool stored, bool notify = true)
    {
        var updated = vault with { PasswordStored = stored };
        if (Known.FirstOrDefault(v => v.Id == vault.Id) is { } current && current.PasswordStored != stored)
        {
            _settings.Settings.CryptomatorVaults = Known.Select(v => v.Id == vault.Id ? updated : v).ToList();
            if (notify)
            {
                Changed?.Invoke(this, EventArgs.Empty);
            }
        }

        return updated;
    }


    // MARK: - Finding vaults

    /// <summary>
    /// The vaults in a folder: the folder itself when it is one, otherwise those among its
    /// subfolders (one level down, and only in a folder of up to <see cref="SubfolderLimit"/> subfolders).
    /// </summary>
    public async Task<IReadOnlyList<string>> VaultsInAsync(Guid accountId, string folderPath, CancellationToken cancellationToken = default)
    {
        folderPath = CryptomatorVaultProvider.Normalized(folderPath);
        // An unlocked vault lists its cleartext, so it is known by its path.
        if (_hub.UnlockedVaultContaining(accountId, folderPath) == folderPath)
        {
            return [folderPath];
        }

        var provider = _hub.Get(accountId) ?? throw CloudProviderException.NotAuthenticated();
        var items = await provider.ListDirectoryAsync(folderPath, cancellationToken).ConfigureAwait(false);
        if (CryptomatorVaultProvider.LooksLikeVault(items))
        {
            return [folderPath];
        }

        var folders = items.Where(i => i.IsDirectory && i.Role == CloudItemRole.Normal).ToList();
        if (folders.Count > SubfolderLimit)
        {
            return [];
        }

        var found = new List<string>();
        // A few at a time: each is a request to the service.
        foreach (var batch in folders.Chunk(8))
        {
            var results = await Task.WhenAll(batch.Select(async folder =>
            {
                var path = CryptomatorVaultProvider.Normalized(folder.Path);
                if (_hub.IsVaultUnlocked(accountId, path))
                {
                    return path;
                }

                try
                {
                    var listing = await provider.ListDirectoryAsync(path, cancellationToken).ConfigureAwait(false);
                    return CryptomatorVaultProvider.LooksLikeVault(listing) ? path : null;
                }
                catch (Exception e) when (e is CloudProviderException or IOException or HttpRequestException)
                {
                    return null;
                }
            })).ConfigureAwait(false);
            found.AddRange(results.OfType<string>());
        }

        return found.Order(StringComparer.CurrentCultureIgnoreCase).ToList();
    }
}
