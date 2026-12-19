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
/// so its folder shows cleartext to everything that lists or writes there.</para>
/// </summary>
public sealed class ProviderHub
{
    private readonly ConcurrentDictionary<Guid, CloudProvider> _providers = new();
    private readonly Lock _vaultLock = new();
    private readonly Dictionary<Guid, Dictionary<string, CryptomatorVaultProvider>> _vaults = [];
    private readonly ConcurrentDictionary<Guid, CryptomatorOverlayProvider> _overlays = new();

    public event EventHandler<Guid>? ProviderChanged;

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
                foreach (var root in open.Keys.ToList())
                {
                    open[root] = open[root].Rebased(provider);
                }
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
            if (!_vaults.TryGetValue(accountId, out var open) || !open.Remove(CryptomatorVaultProvider.Normalized(vaultPath)))
            {
                return;
            }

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

    private void Mount(Guid accountId, CryptomatorVaultProvider vault)
    {
        lock (_vaultLock)
        {
            if (!_vaults.TryGetValue(accountId, out var open))
            {
                _vaults[accountId] = open = new Dictionary<string, CryptomatorVaultProvider>(StringComparer.Ordinal);
            }

            open[vault.VaultPath] = vault;
            RebuildOverlay(accountId);
        }

        ProviderChanged?.Invoke(this, accountId);
    }

    /// <summary>Called under the vault lock.</summary>
    private void RebuildOverlay(Guid accountId)
    {
        if (_vaults.TryGetValue(accountId, out var open) && open.Count > 0 && _providers.TryGetValue(accountId, out var provider))
        {
            _overlays[accountId] = new CryptomatorOverlayProvider(provider, new Dictionary<string, CryptomatorVaultProvider>(open, StringComparer.Ordinal));
        }
        else
        {
            _overlays.TryRemove(accountId, out _);
        }
    }
}
