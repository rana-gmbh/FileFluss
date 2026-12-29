// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using FileFluss.Core.Models;
using FileFluss.Core.Providers;
using FileFluss.Core.Security;
using FileFluss.Core.Services;

namespace FileFluss.Core.Cryptomator;

/// <summary>
/// An account seen through its unlocked Cryptomator vaults — the macOS
/// <c>CryptomatorOverlayProvider</c>. Every path keeps its meaning: a path inside an unlocked
/// vault's folder reaches the vault's cleartext, so <c>/Backups/Vault/Taxes/2026.pdf</c> is
/// the decrypted file and listing <c>/Backups/Vault</c> lists the vault's root. Everything
/// else goes to the account unchanged, so panels, transfers and the network drive need no
/// notion of vaults: what they write into a vault's folder is encrypted on the way.
///
/// <para>The vault folder itself is an ordinary folder of the account: renaming, moving or
/// deleting it acts on the folder, ciphertext and all. The hub is told, so that the vault
/// stays open and known where it is now. For that alone an account is also seen this way
/// while its vaults are locked.</para>
/// </summary>
public sealed class CryptomatorOverlayProvider : CloudProvider
{
    private readonly IReadOnlyDictionary<string, CryptomatorVaultProvider> _vaults;

    /// <summary>Who is told that a folder was renamed, moved or deleted, and the account it is on.</summary>
    private readonly (ProviderHub Hub, Guid AccountId)? _report;

    internal CryptomatorOverlayProvider(CloudProvider inner, IReadOnlyDictionary<string, CryptomatorVaultProvider> vaults, (ProviderHub Hub, Guid AccountId)? report = null)
        : base(inner.AccountId, new MemoryCredentialStore())
    {
        Inner = inner;
        _vaults = vaults;
        _report = report;
    }

    /// <summary>
    /// The vaults where they are now. This object can be older than that: a transfer or the
    /// network drive goes on using the one it was given. What it writes into a vault that was
    /// renamed since is still encrypted, and nothing goes to the place the vault has left.
    /// </summary>
    private IReadOnlyDictionary<string, CryptomatorVaultProvider> Places
    {
        get
        {
            if (_vaults.Values.All(v => v.Successor is null))
            {
                return _vaults;
            }

            var places = new Dictionary<string, CryptomatorVaultProvider>(_vaults, StringComparer.Ordinal);
            foreach (var vault in _vaults.Values)
            {
                for (var moved = vault.Successor; moved is not null; moved = moved.Successor)
                {
                    // Another vault may have come to a place this one has left.
                    if (moved.IsInPlace || !places.TryGetValue(moved.VaultPath, out var there) || !there.IsInPlace)
                    {
                        places[moved.VaultPath] = moved;
                    }
                }
            }

            return places;
        }
    }

    /// <summary>
    /// The account for a transfer that moves or copies <paramref name="folders"/> as a whole.
    /// Vaults that are such a folder, or lie in one, show their encrypted files even while
    /// they are unlocked: a vault that is moved or copied stays one. Read through, it would
    /// arrive as an ordinary folder with everything in it decrypted, and a move would then
    /// delete the only encrypted copy. A folder inside an unlocked vault is not affected:
    /// taking files out of a vault decrypts them.
    /// </summary>
    internal static CloudProvider KeepingVaultsEncrypted(CloudProvider account, params IReadOnlyCollection<string> folders)
    {
        if (account is not CryptomatorOverlayProvider overlay)
        {
            return account;
        }

        var places = overlay.Places;
        var open = places
            .Where(place => !folders.Any(f => CryptomatorVaultProvider.IsInFolder(place.Key, CryptomatorVaultProvider.Normalized(f))))
            .ToDictionary(place => place.Key, place => place.Value, StringComparer.Ordinal);
        return open.Count == places.Count ? account : new CryptomatorOverlayProvider(overlay.Inner, open, overlay._report);
    }

    /// <summary>The account's own provider.</summary>
    public CloudProvider Inner { get; }

    /// <summary>Where a path leads: a vault and the path inside it, or the account.</summary>
    internal readonly record struct Target(CryptomatorVaultProvider? Vault, string Root, string Path)
    {
        public FileProvider Provider(CloudProvider account) => Vault is null ? account : Vault;
    }

    /// <summary><paramref name="includingRoot"/>: whether the vault folder itself counts as inside the vault — it does when listing it, not when acting on it.</summary>
    internal Target TargetOf(string path, bool includingRoot)
    {
        path = CryptomatorVaultProvider.Normalized(path);
        (string Root, CryptomatorVaultProvider Vault)? best = null;
        foreach (var (root, vault) in Places)
        {
            var inside = path.StartsWith(root == "/" ? "/" : root + "/", StringComparison.Ordinal) || (includingRoot && path == root);
            if (inside && (best is null || root.Length > best.Value.Root.Length))
            {
                best = (root, vault);
            }
        }

        if (best is not { } found)
        {
            return new Target(null, string.Empty, path);
        }

        var rest = path == found.Root ? string.Empty : path[(found.Root == "/" ? 0 : found.Root.Length)..];
        return new Target(found.Vault, found.Root, rest.Length == 0 ? "/" : rest);
    }

    /// <summary>Whether <paramref name="path"/> is inside an unlocked vault (the vault folder itself is not).</summary>
    public bool IsInsideVault(string path) => TargetOf(path, includingRoot: false).Vault is not null;

    /// <summary>A vault's item, renamed into the account's path space.</summary>
    internal static CloudFileItem Outer(CloudFileItem item, string root)
    {
        var inside = item.Path.TrimStart('/');
        var path = inside.Length == 0 ? root : CryptomatorVaultProvider.Join(root, inside);
        return item with { Id = path, Path = path };
    }

    private static CloudProviderException NotShareable()
        => CloudProviderException.CommandFailed(Localization.L("Files inside a Cryptomator vault can't be shared."));

    // MARK: - The account

    public override CloudProviderType ProviderType => Inner.ProviderType;

    protected override string CredentialKeyPrefix => "cryptomator-overlay";

    public override bool IsAuthenticated => Inner.IsAuthenticated;

    public override ConnectSpec ConnectSpec => Inner.ConnectSpec;

    public override Task<ConnectResult> ConnectAsync(ConnectValues values, IConnectPrompt prompt, CancellationToken cancellationToken = default)
        => Inner.ConnectAsync(values, prompt, cancellationToken);

    public override IReadOnlyDictionary<string, string> GetEditableConnectValues() => Inner.GetEditableConnectValues();

    public override IReadOnlyDictionary<string, string> GetSavedSecretValues() => Inner.GetSavedSecretValues();

    public override IReadOnlyList<string> ReusableConnectValueKeys => Inner.ReusableConnectValueKeys;

    public override Task DisconnectAsync() => Inner.DisconnectAsync();

    public override Task<string?> RefreshAccountLabelAsync(CancellationToken cancellationToken = default) => Inner.RefreshAccountLabelAsync(cancellationToken);

    public override long? MaxUploadFileSize => Inner.MaxUploadFileSize;

    public override Task<CloudStorageQuota?> StorageQuotaAsync(CancellationToken cancellationToken = default) => Inner.StorageQuotaAsync(cancellationToken);

    public override Task<long?> AvailableSpaceAsync(string path, CancellationToken cancellationToken = default) => Inner.AvailableSpaceAsync(path, cancellationToken);

    public override bool IsLocal => Inner.IsLocal;

    public override string RootPath => Inner.RootPath;

    public override bool IsCaseSensitive => Inner.IsCaseSensitive;

    public override bool CanVerifyArrivals => Inner.CanVerifyArrivals;

    public override Services.NativeTagSupport NativeTagSupport => Inner.NativeTagSupport;

    public override ShareLinkCapabilities ShareLinkCapabilities => Inner.ShareLinkCapabilities;

    // MARK: - Reading

    public override async Task<IReadOnlyList<CloudFileItem>> ListDirectoryAsync(string path, CancellationToken cancellationToken = default)
    {
        var target = TargetOf(path, includingRoot: true);
        if (target.Vault is null)
        {
            return await Inner.ListDirectoryAsync(path, cancellationToken).ConfigureAwait(false);
        }

        var items = await target.Vault.ListDirectoryAsync(target.Path, cancellationToken).ConfigureAwait(false);
        return items.Select(i => Outer(i, target.Root)).ToList();
    }

    public override Task DownloadFileAsync(string remotePath, string localPath, ByteProgress? onBytes = null, CancellationToken cancellationToken = default)
    {
        var target = TargetOf(remotePath, includingRoot: false);
        return target.Vault is null
            ? Inner.DownloadFileAsync(remotePath, localPath, onBytes, cancellationToken)
            : target.Vault.DownloadFileAsync(target.Path, localPath, onBytes, cancellationToken);
    }

    public override async Task<CloudFileItem> GetFileMetadataAsync(string path, CancellationToken cancellationToken = default)
    {
        var target = TargetOf(path, includingRoot: false);
        return target.Vault is null
            ? await Inner.GetFileMetadataAsync(path, cancellationToken).ConfigureAwait(false)
            : Outer(await target.Vault.GetFileMetadataAsync(target.Path, cancellationToken).ConfigureAwait(false), target.Root);
    }

    public override Task<long> FolderSizeAsync(string path, CancellationToken cancellationToken = default)
    {
        var target = TargetOf(path, includingRoot: false);
        return target.Vault is null ? Inner.FolderSizeAsync(path, cancellationToken) : target.Vault.FolderSizeAsync(target.Path, cancellationToken);
    }

    public override Task<IReadOnlyList<CloudFileItem>?> SearchFilesAsync(string query, string? path, CancellationToken cancellationToken = default)
    {
        // Inside a vault the service only knows the encrypted names.
        if (path is not null && TargetOf(path, includingRoot: true).Vault is not null)
        {
            return Task.FromResult<IReadOnlyList<CloudFileItem>?>(null);
        }

        return Inner.SearchFilesAsync(query, path, cancellationToken);
    }

    public override Task<byte[]?> ThumbnailAsync(CloudFileItem item, int maxPixelSize, CancellationToken cancellationToken = default)
        => TargetOf(item.Path, includingRoot: false).Vault is null
            ? Inner.ThumbnailAsync(item, maxPixelSize, cancellationToken)
            : Task.FromResult<byte[]?>(null);

    public override ValueTask<string?> ExportExtensionAsync(CloudFileItem item, CancellationToken cancellationToken = default)
        => TargetOf(item.Path, includingRoot: false).Vault is null
            ? Inner.ExportExtensionAsync(item, cancellationToken)
            : ValueTask.FromResult<string?>(null);

    public override Task<IReadOnlyDictionary<string, IReadOnlyList<FileTag>>> NativeTagsAsync(string folderPath, CancellationToken cancellationToken = default)
        => TargetOf(folderPath, includingRoot: true).Vault is null
            ? Inner.NativeTagsAsync(folderPath, cancellationToken)
            : Task.FromResult<IReadOnlyDictionary<string, IReadOnlyList<FileTag>>>(new Dictionary<string, IReadOnlyList<FileTag>>());

    // MARK: - Writing

    public override Task UploadFileAsync(string localPath, string remotePath, ByteProgress? onBytes = null, CancellationToken cancellationToken = default)
    {
        var target = TargetOf(remotePath, includingRoot: false);
        return target.Vault is null
            ? Inner.UploadFileAsync(localPath, remotePath, onBytes, cancellationToken)
            : target.Vault.UploadFileAsync(localPath, target.Path, onBytes, cancellationToken);
    }

    public override async Task DeleteItemAsync(string path, CancellationToken cancellationToken = default)
    {
        await RemoveAsync(path, cancellationToken).ConfigureAwait(false);
        _report?.Hub.VaultFolderWasDeleted(_report.Value.AccountId, path);
    }

    private void ReportMove(string path, string newPath) => _report?.Hub.VaultFolderWasMoved(_report.Value.AccountId, path, _report.Value.AccountId, newPath);

    /// <summary>
    /// A folder was copied, by downloading and uploading it, to a place on this or another
    /// account, and the original is about to be deleted: how a transfer moves it when the
    /// service can't.
    /// </summary>
    internal void FolderWasCopiedToMove(string path, CloudProvider destination, string newPath)
        => _report?.Hub.VaultFolderWasMoved(_report.Value.AccountId, path, (destination as CryptomatorOverlayProvider)?._report?.AccountId ?? destination.AccountId, newPath);

    private Task RemoveAsync(string path, CancellationToken cancellationToken)
    {
        var target = TargetOf(path, includingRoot: false);
        return target.Vault is null ? Inner.DeleteItemAsync(path, cancellationToken) : target.Vault.DeleteItemAsync(target.Path, cancellationToken);
    }

    public override Task CreateDirectoryAsync(string path, CancellationToken cancellationToken = default)
    {
        var target = TargetOf(path, includingRoot: false);
        return target.Vault is null ? Inner.CreateDirectoryAsync(path, cancellationToken) : target.Vault.CreateDirectoryAsync(target.Path, cancellationToken);
    }

    public override async Task RenameItemAsync(string path, string newName, CancellationToken cancellationToken = default)
    {
        var target = TargetOf(path, includingRoot: false);
        await (target.Vault is null
            ? Inner.RenameItemAsync(path, newName, cancellationToken)
            : target.Vault.RenameItemAsync(target.Path, newName, cancellationToken)).ConfigureAwait(false);
        ReportMove(path, CryptomatorVaultProvider.Join(CryptomatorVaultProvider.Parent(path), newName));
    }

    public override Task SetModificationDateAsync(string path, DateTimeOffset date, CancellationToken cancellationToken = default)
    {
        var target = TargetOf(path, includingRoot: false);
        return target.Vault is null ? Inner.SetModificationDateAsync(path, date, cancellationToken) : target.Vault.SetModificationDateAsync(target.Path, date, cancellationToken);
    }

    public override Task SetNativeTagsAsync(string path, IReadOnlyList<FileTag> tags, CancellationToken cancellationToken = default)
        => TargetOf(path, includingRoot: false).Vault is null
            ? Inner.SetNativeTagsAsync(path, tags, cancellationToken)
            : throw CloudProviderException.NotImplemented();

    public override async Task MoveItemAsync(string path, string newPath, CancellationToken cancellationToken = default)
    {
        var source = TargetOf(path, includingRoot: false);
        var destination = TargetOf(newPath, includingRoot: false);
        if (source.Vault is null && destination.Vault is null)
        {
            await Inner.MoveItemAsync(path, newPath, cancellationToken).ConfigureAwait(false);
        }
        else if (source.Vault is not null && source.Root == destination.Root && destination.Vault is not null)
        {
            await source.Vault.MoveItemAsync(source.Path, destination.Path, cancellationToken).ConfigureAwait(false);
        }
        else
        {
            // Into, out of or between vaults the bytes change: copied across, then removed where it was.
            await CopyAcrossAsync(source, destination, cancellationToken).ConfigureAwait(false);
            await RemoveAsync(path, cancellationToken).ConfigureAwait(false);
        }

        ReportMove(path, newPath);
    }

    public override Task CopyItemAsync(string path, string newPath, CancellationToken cancellationToken = default)
    {
        var source = TargetOf(path, includingRoot: false);
        var destination = TargetOf(newPath, includingRoot: false);
        return source.Vault is null && destination.Vault is null
            ? Inner.CopyItemAsync(path, newPath, cancellationToken)
            : CopyAcrossAsync(source, destination, cancellationToken);
    }

    // MARK: - Share links

    public override Task<CloudShareLink> CreateShareLinkAsync(string path, ShareLinkOptions options, CancellationToken cancellationToken = default)
        => TargetOf(path, includingRoot: false).Vault is null ? Inner.CreateShareLinkAsync(path, options, cancellationToken) : throw NotShareable();

    public override Task<CloudShareLink?> ExistingShareLinkAsync(string path, CancellationToken cancellationToken = default)
        => TargetOf(path, includingRoot: false).Vault is null ? Inner.ExistingShareLinkAsync(path, cancellationToken) : Task.FromResult<CloudShareLink?>(null);

    public override Task<CloudShareLink> UpdateShareLinkAsync(string path, ShareLinkOptions options, CancellationToken cancellationToken = default)
        => TargetOf(path, includingRoot: false).Vault is null ? Inner.UpdateShareLinkAsync(path, options, cancellationToken) : throw NotShareable();

    public override Task RemoveShareLinkAsync(string path, CancellationToken cancellationToken = default)
        => TargetOf(path, includingRoot: false).Vault is null ? Inner.RemoveShareLinkAsync(path, cancellationToken) : throw NotShareable();

    // MARK: - Copying across a vault's edge

    /// <summary>Copies an item, folders with everything in them, by downloading and uploading it: the only way into or out of a vault.</summary>
    private async Task CopyAcrossAsync(Target source, Target destination, CancellationToken cancellationToken)
    {
        var from = source.Provider(Inner);
        var to = destination.Provider(Inner);
        using var scratch = new CryptomatorVaultProvider.ScratchFolder();
        var item = await from.GetFileMetadataAsync(source.Path, cancellationToken).ConfigureAwait(false);
        await CopyTreeAsync(item, source.Path, from, destination.Path, to, scratch, cancellationToken).ConfigureAwait(false);
    }

    private static async Task CopyTreeAsync(CloudFileItem item, string path, FileProvider source, string destinationPath, FileProvider destination, CryptomatorVaultProvider.ScratchFolder scratch, CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (item.IsDirectory)
        {
            await destination.CreateDirectoryAsync(destinationPath, cancellationToken).ConfigureAwait(false);
            foreach (var child in await source.ListDirectoryAsync(path, cancellationToken).ConfigureAwait(false))
            {
                await CopyTreeAsync(child, child.Path, source, destination.CombinePath(destinationPath, child.Name), destination, scratch, cancellationToken).ConfigureAwait(false);
            }
        }
        else
        {
            var local = scratch.File(Guid.NewGuid().ToString("N"));
            try
            {
                await source.DownloadFileAsync(path, local, null, cancellationToken).ConfigureAwait(false);
                await destination.UploadFileAsync(local, destinationPath, null, cancellationToken).ConfigureAwait(false);
            }
            finally
            {
                File.Delete(local);
            }
        }
    }
}
