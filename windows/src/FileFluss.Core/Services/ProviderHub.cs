// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Collections.Concurrent;
using FileFluss.Core.Cryptomator;
using FileFluss.Core.Providers;

namespace FileFluss.Core.Services;

/// <summary>
/// The live provider for each connected account — macOS <c>SyncEngine.shared</c>. Panels,
/// transfers, search and indexing all resolve providers here, so re-authenticating an
/// account (a new provider instance for the same id) takes effect everywhere at once.
///
/// <para>It also holds the account's unlocked Cryptomator vaults. While one is unlocked,
/// <see cref="Get"/> returns the account seen through it (<see cref="CryptomatorOverlayProvider"/>),
/// so its folder shows cleartext to everything that lists or writes there. With vaults that
/// are known but locked it shows the account as it is, and the hub learns when their folders
/// are renamed, moved or deleted.</para>
/// </summary>
public sealed class ProviderHub
{
    private readonly ConcurrentDictionary<Guid, CloudProvider> _providers = new();
    private readonly Lock _vaultLock = new();
    private readonly Dictionary<Guid, Dictionary<string, CryptomatorVaultProvider>> _vaults = [];
    private readonly ConcurrentDictionary<Guid, CryptomatorOverlayProvider> _overlays = new();

    /// <summary>Vaults locked since, as long as a transfer or a network drive that was there before still uses them.</summary>
    private readonly Dictionary<Guid, List<WeakReference<CryptomatorVaultProvider>>> _lockedVaults = [];

    /// <summary>Accounts with vaults that somebody keeps a list of (<see cref="WatchVaultFolders"/>).</summary>
    private readonly HashSet<Guid> _watched = [];

    public event EventHandler<Guid>? ProviderChanged;

    /// <summary>A folder of a watched account was renamed or moved: the account and path it was at, and those it is at now.</summary>
    internal event Action<Guid, string, Guid, string>? VaultFolderMoved;

    /// <summary>A folder of a watched account was deleted.</summary>
    internal event Action<Guid, string>? VaultFolderDeleted;

    public void Register(Guid accountId, CloudProvider provider)
    {
        if (_providers.TryGetValue(accountId, out var previous) && !ReferenceEquals(previous, provider))
        {
            previous.Dispose();
        }

        _providers[accountId] = provider;
        lock (_vaultLock)
        {
            // An account signed in again keeps its vaults open, through the new provider.
            if (_vaults.TryGetValue(accountId, out var open))
            {
                var places = NewPlaces();
                foreach (var (root, vault) in OuterFirst(open))
                {
                    places[root] = vault.Rebased(Surroundings(root, provider, places));
                }

                _vaults[accountId] = places;
            }

            RebuildOverlay(accountId);
        }

        ProviderChanged?.Invoke(this, accountId);
    }

    public void Remove(Guid accountId)
    {
        lock (_vaultLock)
        {
            _vaults.Remove(accountId);
            _overlays.TryRemove(accountId, out _);
        }

        if (_providers.TryRemove(accountId, out var provider))
        {
            provider.Dispose();
            ProviderChanged?.Invoke(this, accountId);
        }
    }

    /// <summary>The account's provider; while vaults of it are unlocked, the account seen through them.</summary>
    public CloudProvider? Get(Guid accountId)
        => _overlays.TryGetValue(accountId, out var overlay) ? overlay : _providers.GetValueOrDefault(accountId);

    /// <summary>The provider for a location: the local disk, or the account's provider (null when not connected, and for offline drives, which the app serves from the index).</summary>
    public FileProvider? For(Models.PanelLocation location)
        => location.IsCloud ? Get(location.AccountId!.Value) : location.IsLocal ? LocalFileProvider.Shared : null;

    // MARK: - Cryptomator vaults

    /// <summary>Unlocks the vault in <paramref name="vaultPath"/>: from now on its folder shows its cleartext, and what is written into it is encrypted.</summary>
    public async Task UnlockVaultAsync(Guid accountId, string vaultPath, string passphrase, CancellationToken cancellationToken = default)
    {
        var provider = Get(accountId) ?? throw CloudProviderException.NotAuthenticated();
        var vault = await CryptomatorVaultProvider.UnlockAsync(provider, vaultPath, passphrase, cancellationToken).ConfigureAwait(false);
        Mount(accountId, vault);
    }

    /// <summary>Creates a new vault on the account, unlocked.</summary>
    public async Task CreateVaultAsync(Guid accountId, string vaultPath, string passphrase, CancellationToken cancellationToken = default)
    {
        var provider = Get(accountId) ?? throw CloudProviderException.NotAuthenticated();
        var vault = await CryptomatorVaultProvider.CreateAsync(provider, vaultPath, passphrase, cancellationToken: cancellationToken).ConfigureAwait(false);
        Mount(accountId, vault);
    }

    /// <summary>Locks a vault: its keys are dropped and its folder shows ciphertext again.</summary>
    public void LockVault(Guid accountId, string vaultPath)
    {
        lock (_vaultLock)
        {
            if (!_vaults.TryGetValue(accountId, out var open) || !open.Remove(CryptomatorVaultProvider.Normalized(vaultPath), out var vault))
            {
                return;
            }

            var locked = _lockedVaults.TryGetValue(accountId, out var known) ? known : _lockedVaults[accountId] = [];
            locked.RemoveAll(v => !v.TryGetTarget(out _));
            locked.Add(new WeakReference<CryptomatorVaultProvider>(vault));
            RebuildOverlay(accountId);
        }

        ProviderChanged?.Invoke(this, accountId);
    }

    public bool IsVaultUnlocked(Guid accountId, string vaultPath)
    {
        lock (_vaultLock)
        {
            return _vaults.TryGetValue(accountId, out var open) && open.ContainsKey(CryptomatorVaultProvider.Normalized(vaultPath));
        }
    }

    /// <summary>The folder of the unlocked vault <paramref name="path"/> lies in (the vault folder itself included), or null.</summary>
    public string? UnlockedVaultContaining(Guid accountId, string path)
    {
        if (!_overlays.TryGetValue(accountId, out var overlay))
        {
            return null;
        }

        var target = overlay.TargetOf(path, includingRoot: true);
        return target.Vault is null ? null : target.Root;
    }

    // MARK: - Vault folders that go somewhere else

    /// <summary>Somebody keeps a list of vaults on the account: from now on the hub reports what happens to their folders.</summary>
    internal void WatchVaultFolders(Guid accountId)
    {
        lock (_vaultLock)
        {
            if (!_watched.Add(accountId) || _overlays.ContainsKey(accountId) || !_providers.ContainsKey(accountId))
            {
                return;
            }

            RebuildOverlay(accountId);
        }

        ProviderChanged?.Invoke(this, accountId);
    }

    /// <summary>The account for a network drive, which keeps the provider it is given: also reports what happens to vaults that become known later.</summary>
    public CloudProvider? DriveProvider(Guid accountId)
        => _overlays.TryGetValue(accountId, out var overlay) ? overlay
            : _providers.TryGetValue(accountId, out var provider) ? new CryptomatorOverlayProvider(provider, NewPlaces(), (this, accountId))
            : null;

    /// <summary>
    /// <paramref name="from"/> was renamed or moved to <paramref name="to"/>, on the same
    /// account or another one. The account's provider says so, or a transfer that downloaded
    /// and uploaded the folder and deletes the original next. An unlocked vault in there stays
    /// unlocked in its new place.
    /// </summary>
    internal void VaultFolderWasMoved(Guid accountId, string from, Guid toAccount, string to)
    {
        from = CryptomatorVaultProvider.Normalized(from);
        to = CryptomatorVaultProvider.Normalized(to);
        var onSameAccount = accountId == toAccount;
        if (onSameAccount && from == to)
        {
            return;
        }

        var changed = false;
        lock (_vaultLock)
        {
            CloseLockedVaults(accountId, from);
            if (_vaults.TryGetValue(accountId, out var open) && _providers.TryGetValue(toAccount, out var provider))
            {
                var here = new Dictionary<string, CryptomatorVaultProvider>(open, StringComparer.Ordinal);
                var there = onSameAccount ? here
                    : new Dictionary<string, CryptomatorVaultProvider>(_vaults.GetValueOrDefault(toAccount) ?? NewPlaces(), StringComparer.Ordinal);
                foreach (var (root, vault) in OuterFirst(open))
                {
                    if (CryptomatorVaultProvider.MovedPath(root, from, to) is { } place)
                    {
                        here.Remove(root);
                        there[place] = vault.Relocated(place, Surroundings(place, provider, there), onSameAccount);
                        changed = true;
                    }
                }

                if (changed)
                {
                    _vaults[accountId] = here;
                    _vaults[toAccount] = there;
                    RebuildOverlay(accountId);
                    RebuildOverlay(toAccount);
                }
            }
        }

        VaultFolderMoved?.Invoke(accountId, from, toAccount, to);
        if (changed)
        {
            ProviderChanged?.Invoke(this, accountId);
            if (!onSameAccount)
            {
                ProviderChanged?.Invoke(this, toAccount);
            }
        }
    }

    /// <summary>A folder of the account was deleted: vaults in it are closed.</summary>
    internal void VaultFolderWasDeleted(Guid accountId, string path)
    {
        path = CryptomatorVaultProvider.Normalized(path);
        var changed = false;
        lock (_vaultLock)
        {
            CloseLockedVaults(accountId, path);
            if (_vaults.TryGetValue(accountId, out var open))
            {
                foreach (var root in open.Keys.Where(r => CryptomatorVaultProvider.IsInFolder(r, path)).ToList())
                {
                    open[root].Close();
                    open.Remove(root);
                    changed = true;
                }

                if (changed)
                {
                    RebuildOverlay(accountId);
                }
            }
        }

        VaultFolderDeleted?.Invoke(accountId, path);
        if (changed)
        {
            ProviderChanged?.Invoke(this, accountId);
        }
    }

    /// <summary>
    /// The folder is no longer there: nothing more is written into it, also not by those who
    /// use a vault in it that is locked by now. Called under the vault lock.
    /// </summary>
    private void CloseLockedVaults(Guid accountId, string folder)
    {
        if (!_lockedVaults.TryGetValue(accountId, out var locked))
        {
            return;
        }

        foreach (var reference in locked)
        {
            if (reference.TryGetTarget(out var vault) && CryptomatorVaultProvider.IsInFolder(vault.VaultPath, folder))
            {
                vault.Close();
            }
        }

        locked.RemoveAll(v => !v.TryGetTarget(out var vault) || !vault.IsInPlace);
    }

    private static Dictionary<string, CryptomatorVaultProvider> NewPlaces() => new(StringComparer.Ordinal);

    /// <summary>A vault can lie in another one, and reaches its files through that.</summary>
    private static List<KeyValuePair<string, CryptomatorVaultProvider>> OuterFirst(Dictionary<string, CryptomatorVaultProvider> vaults)
        => vaults.OrderBy(v => v.Key.Length).ToList();

    /// <summary>The account as a vault in <paramref name="path"/> sees it: through the vaults around it.</summary>
    private static CloudProvider Surroundings(string path, CloudProvider provider, Dictionary<string, CryptomatorVaultProvider> vaults)
    {
        var around = vaults.Where(v => v.Key != path && CryptomatorVaultProvider.IsInFolder(path, v.Key)).ToDictionary(v => v.Key, v => v.Value, StringComparer.Ordinal);
        return around.Count == 0 ? provider : new CryptomatorOverlayProvider(provider, around);
    }

    private void Mount(Guid accountId, CryptomatorVaultProvider vault)
    {
        lock (_vaultLock)
        {
            if (!_vaults.TryGetValue(accountId, out var open))
            {
                _vaults[accountId] = open = NewPlaces();
            }

            open[vault.VaultPath] = vault;
            RebuildOverlay(accountId);
        }

        ProviderChanged?.Invoke(this, accountId);
    }

    /// <summary>Called under the vault lock.</summary>
    private void RebuildOverlay(Guid accountId)
    {
        var open = _vaults.GetValueOrDefault(accountId) ?? NewPlaces();
        if ((open.Count > 0 || _watched.Contains(accountId)) && _providers.TryGetValue(accountId, out var provider))
        {
            _overlays[accountId] = new CryptomatorOverlayProvider(provider, new Dictionary<string, CryptomatorVaultProvider>(open, StringComparer.Ordinal), (this, accountId));
        }
        else
        {
            _overlays.TryRemove(accountId, out _);
        }
    }
}
