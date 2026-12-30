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
/// <para>A vault stays known when its folder, or one around it, is renamed or moved in
/// FileFluss. One that is deleted goes off the list, but not at once for good: most services
/// keep deleted folders in a trash of their own, and a restored vault should open as before.</para>
///
/// <para>Its methods continue on the caller's thread. What happens to the vaults' folders is
/// reported on whatever thread it happened on, so <see cref="Changed"/> can come from any.</para>
/// </summary>
public sealed class CryptomatorVaultSessions
{
    private const string Category = "Cryptomator";

    /// <summary>Above this many subfolders a folder isn't searched for a vault inside it.</summary>
    public const int SubfolderLimit = 50;

    /// <summary>How long a deleted vault and its password can come back.</summary>
    public static readonly TimeSpan DeletedVaultsAreKeptFor = TimeSpan.FromDays(90);

    /// <summary>Held while the list is replaced by a changed one.</summary>
    private readonly Lock _listLock = new();
    private readonly ProviderHub _hub;
    private readonly SettingsStore _settings;
    private readonly ICredentialStore _credentials;

    public CryptomatorVaultSessions(ProviderHub hub, SettingsStore settings, ICredentialStore credentials, TimeProvider? clock = null)
    {
        _clock = clock ?? TimeProvider.System;
        _hub = hub;
        _settings = settings;
        _credentials = credentials;
        // Locking, unlocking, and an account going away all change what the hub holds.
        hub.ProviderChanged += (_, _) => Changed?.Invoke(this, EventArgs.Empty);
        hub.VaultFolderMoved += Follow;
        hub.VaultFolderDeleted += OnFolderDeleted;

        var now = _clock.GetUtcNow();
        if (Known.Where(v => v.DeletedOn is { } deleted && now - deleted > DeletedVaultsAreKeptFor).ToList() is { Count: > 0 } expired)
        {
            Drop(expired);
        }

        WatchFolders();
    }

    private readonly TimeProvider _clock;

    /// <summary>Raised when a vault was added, removed, unlocked or locked, or its password kept or forgotten.</summary>
    public event EventHandler? Changed;

    public IReadOnlyList<KnownVault> Known => _settings.Settings.CryptomatorVaults;

    /// <summary>The vaults to show in the sidebar: all but the deleted ones.</summary>
    public IEnumerable<KnownVault> Listed => Known.Where(v => v.DeletedOn is null);

    // MARK: - Looking up

    public KnownVault? Find(Guid accountId, string path)
    {
        path = CryptomatorVaultProvider.Normalized(path);
        return Known.FirstOrDefault(v => v.AccountId == accountId && v.Path == path);
    }

    public bool IsUnlocked(KnownVault vault) => _hub.IsVaultUnlocked(vault.AccountId, vault.Path);

    /// <summary>Why no vault can be created on this account; null when one can. A vault that is there all the same can still be used.</summary>
    public CryptomatorVaultException? CreationRefusal(Guid accountId)
        => _hub.Get(accountId) is CloudProvider { ProviderType: var service } && !service.CanHoldVaults()
            ? CryptomatorVaultException.ServiceCannotHoldVaults(service)
            : null;

    public bool HasStoredPassword(KnownVault vault) => Known.FirstOrDefault(v => v.Id == vault.Id)?.PasswordStored ?? false;

    /// <summary>
    /// How to draw an account's folder: as the vault FileFluss knows it to be, as a locked one
    /// when a listing <paramref name="recognized"/> it, or — null — as an ordinary folder.
    /// </summary>
    public VaultFolderState? FolderState(Guid accountId, string path, bool recognized)
        => Find(accountId, path) is { DeletedOn: null } vault
            ? IsUnlocked(vault) ? VaultFolderState.Unlocked : VaultFolderState.Locked
            : recognized ? VaultFolderState.Locked : null;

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
        // A deleted vault that was here is another one, with another password.
        if (Find(accountId, path) is { } previous)
        {
            Drop([previous]);
        }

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
            if (vault.DeletedOn is not null)
            {
                Replace(vault.Id, v => v with { DeletedOn = null });
                Changed?.Invoke(this, EventArgs.Empty);
            }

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
        Drop([vault]);
        Changed?.Invoke(this, EventArgs.Empty);
    }

    /// <summary>Takes vaults off the list for good, and their passwords out of the credential store.</summary>
    private void Drop(IReadOnlyCollection<KnownVault> vaults)
    {
        foreach (var vault in vaults.Where(v => v.PasswordStored))
        {
            _credentials.Delete(vault.CredentialKey);
        }

        var ids = vaults.Select(v => v.Id).ToHashSet();
        Edit(known => known.Where(v => !ids.Contains(v.Id)));
    }

    private void Edit(Func<IReadOnlyList<KnownVault>, IEnumerable<KnownVault>> change)
    {
        lock (_listLock)
        {
            _settings.Settings.CryptomatorVaults = change(Known).ToList();
        }
    }

    private void Replace(Guid id, Func<KnownVault, KnownVault> change) => Edit(known => known.Select(v => v.Id == id ? change(v) : v));

    // MARK: - Following the folders

    private void Follow(Guid accountId, string from, Guid toAccount, string to)
    {
        var arrived = Known
            .Where(v => v.AccountId == accountId && v.DeletedOn is null && CryptomatorVaultProvider.IsInFolder(v.Path, from))
            .ToDictionary(v => v.Id, v => CryptomatorVaultProvider.MovedPath(v.Path, from, to)!);
        if (arrived.Count == 0)
        {
            return;
        }

        Edit(known => known.Select(v => arrived.TryGetValue(v.Id, out var path) ? v with { AccountId = toAccount, Path = path } : v));
        // Whatever was known in a place that a vault has come to is gone.
        if (Known.Where(v => v.AccountId == toAccount && !arrived.ContainsKey(v.Id) && arrived.ContainsValue(v.Path)).ToList() is { Count: > 0 } replaced)
        {
            Drop(replaced);
        }

        SupportLogger.Shared.Log($"{arrived.Count} Cryptomator vault(s) followed a renamed or moved folder", Category);
        WatchFolders();
        Changed?.Invoke(this, EventArgs.Empty);
    }

    private void OnFolderDeleted(Guid accountId, string path)
    {
        bool IsGone(KnownVault vault) => vault.AccountId == accountId && vault.DeletedOn is null && CryptomatorVaultProvider.IsInFolder(vault.Path, path);
        if (!Known.Any(IsGone))
        {
            return;
        }

        var now = _clock.GetUtcNow();
        Edit(known => known.Select(v => IsGone(v) ? v with { DeletedOn = now } : v));
        Changed?.Invoke(this, EventArgs.Empty);
    }

    /// <summary>Has the hub report what happens to the folders of the accounts with vaults on the list.</summary>
    private void WatchFolders()
    {
        foreach (var accountId in Listed.Select(v => v.AccountId).Distinct().ToList())
        {
            _hub.WatchVaultFolders(accountId);
        }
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

        Drop(gone);
        Changed?.Invoke(this, EventArgs.Empty);
    }

    private KnownVault Opened(Guid accountId, string path, string passphrase, bool rememberPassword)
    {
        var vault = Find(accountId, path);
        if (vault is null)
        {
            vault = new KnownVault { AccountId = accountId, Path = path };
            var added = vault;
            Edit(known => [.. known, added]);
        }
        else if (vault.DeletedOn is not null)
        {
            vault = vault with { DeletedOn = null };
            Replace(vault.Id, v => v with { DeletedOn = null });
        }

        WatchFolders();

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
            Replace(vault.Id, v => v with { PasswordStored = stored });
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
