// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Collections.Concurrent;
using System.Security.Cryptography;
using System.Text;
using FileFluss.Core.Diagnostics;
using FileFluss.Core.Models;
using FileFluss.Core.Providers;

namespace FileFluss.Core.Cryptomator;

/// <summary>
/// A Cryptomator vault (format 8) on an account, as the files it holds: paths are cleartext
/// and start at the vault's root, "/". Reading decrypts, writing encrypts; new folders,
/// renames, moves and deletions keep the vault's structure as Cryptomator writes it, so the
/// vault opens in Cryptomator on any device. The macOS <c>CryptomatorVaultProvider</c>.
/// </summary>
public sealed class CryptomatorVaultProvider : FileProvider
{
    public const int DefaultScryptCost = 32768;

    private const string Category = "Cryptomator";

    /// <summary>Folder ids learned so far, by cleartext path. A folder's id never changes while it exists.</summary>
    private readonly ConcurrentDictionary<string, string> _dirIds = new(StringComparer.Ordinal) { ["/"] = string.Empty };

    /// <summary>Folders below <c>d/</c> known to exist, so each is created at most once.</summary>
    private readonly ConcurrentDictionary<string, bool> _knownFolders = new(StringComparer.Ordinal);

    private readonly Place _place;

    internal CryptomatorVaultProvider(FileProvider inner, string vaultPath, CryptomatorVaultConfig config, CryptomatorCryptor cryptor)
        : this(inner, vaultPath, config, cryptor, new Place())
    {
    }

    private CryptomatorVaultProvider(FileProvider inner, string vaultPath, CryptomatorVaultConfig config, CryptomatorCryptor cryptor, Place place)
    {
        _place = place;
        Inner = inner;
        VaultPath = Normalized(vaultPath);
        Config = config;
        Cryptor = cryptor;
    }

    /// <summary>The account's provider the vault is stored on.</summary>
    public FileProvider Inner { get; }

    /// <summary>The vault's folder on the account: where <c>vault.cryptomator</c> is.</summary>
    public string VaultPath { get; }

    internal CryptomatorVaultConfig Config { get; }

    internal CryptomatorCryptor Cryptor { get; }

    /// <summary>The same unlocked vault, reached through another provider for its account: after it signed in again.</summary>
    internal CryptomatorVaultProvider Rebased(FileProvider inner) => new(inner, VaultPath, Config, Cryptor, _place);

    // MARK: - When the folder goes somewhere else

    /// <summary>Whether the vault is still in <see cref="VaultPath"/>. Shared by all objects for the vault in this place, however old the sign-in they use.</summary>
    private sealed class Place
    {
        public volatile bool IsLeft;
        public volatile CryptomatorVaultProvider? Successor;
    }

    /// <summary>
    /// The vault's folder was renamed or moved: the same unlocked vault in its new place. This
    /// object writes nothing any more. A transfer may still be using it, and some services
    /// would create the old folder again and leave the files in there. On another account the
    /// new place is none that a path of this one could lead to.
    /// </summary>
    internal CryptomatorVaultProvider Relocated(string vaultPath, FileProvider inner, bool onSameAccount)
    {
        var moved = new CryptomatorVaultProvider(inner, vaultPath, Config, Cryptor);
        _place.Successor = onSameAccount ? moved : null;
        _place.IsLeft = true;
        return moved;
    }

    /// <summary>The vault's folder was deleted: nothing is written into it any more.</summary>
    internal void Close() => _place.IsLeft = true;

    /// <summary>The vault in the place it went to from here.</summary>
    internal CryptomatorVaultProvider? Successor => _place.Successor;

    internal bool IsInPlace => !_place.IsLeft;

    private void CheckInPlace()
    {
        if (!IsInPlace)
        {
            throw CryptomatorVaultException.VaultGone();
        }
    }

    // MARK: - Unlocking

    /// <summary>Whether a folder listing looks like a vault's root: <c>vault.cryptomator</c> beside a <c>d</c> folder.</summary>
    public static bool LooksLikeVault(IEnumerable<CloudFileItem> items)
    {
        var list = items as IReadOnlyCollection<CloudFileItem> ?? items.ToList();
        return list.Any(i => !i.IsDirectory && i.Name == CryptomatorVaultConfig.FileName)
            && list.Any(i => i.IsDirectory && i.Name == "d");
    }

    /// <summary>Opens the vault in <paramref name="vaultPath"/> with its password. A wrong one throws <see cref="CryptomatorVaultErrorKind.WrongPassphrase"/>.</summary>
    public static async Task<CryptomatorVaultProvider> UnlockAsync(FileProvider inner, string vaultPath, string passphrase, CancellationToken cancellationToken = default)
    {
        var root = Normalized(vaultPath);
        using var scratch = new ScratchFolder();
        var configFile = scratch.File(CryptomatorVaultConfig.FileName);
        try
        {
            await inner.DownloadFileAsync(Join(root, CryptomatorVaultConfig.FileName), configFile, null, cancellationToken).ConfigureAwait(false);
        }
        catch (Exception e) when (e is not OperationCanceledException)
        {
            throw CryptomatorVaultException.NotAVault();
        }

        var unverified = CryptomatorVaultConfig.Decode(await File.ReadAllTextAsync(configFile, cancellationToken).ConfigureAwait(false));
        var masterkeyName = CryptomatorVaultConfig.MasterkeyFileNameOf(unverified);
        var masterkeyFile = scratch.File("masterkey");
        try
        {
            await inner.DownloadFileAsync(Join(root, masterkeyName), masterkeyFile, null, cancellationToken).ConfigureAwait(false);
        }
        catch (Exception e) when (e is not OperationCanceledException)
        {
            throw CryptomatorVaultException.DamagedMasterkeyFile();
        }

        var parsed = CryptomatorMasterkeyFile.Parse(await File.ReadAllBytesAsync(masterkeyFile, cancellationToken).ConfigureAwait(false));
        // scrypt takes a moment and 32 MiB: off the caller's thread.
        var masterkey = await Task.Run(() => parsed.Unlock(passphrase), cancellationToken).ConfigureAwait(false);
        var config = CryptomatorVaultConfig.Verify(unverified, masterkey);
        return new CryptomatorVaultProvider(inner, root, config, new CryptomatorCryptor(masterkey, config.CipherCombo));
    }

    /// <summary>
    /// Creates a new, empty vault in a new folder <paramref name="vaultPath"/> and returns it
    /// unlocked, laid out as Cryptomator 1.6 and later lay one out — format 8, SIV_GCM, names
    /// shortened past 220 characters, the masterkey file protected by scrypt. Nothing may be
    /// there yet: a vault is never written over something else. A failure removes what was written.
    /// </summary>
    public static async Task<CryptomatorVaultProvider> CreateAsync(FileProvider inner, string vaultPath, string passphrase, int scryptCost = DefaultScryptCost, CancellationToken cancellationToken = default)
    {
        var root = Normalized(vaultPath);
        if (root == "/")
        {
            throw CloudProviderException.CommandFailed(Localization.L("A vault needs a folder of its own."));
        }

        if (inner is CloudProvider { ProviderType: var service } && !service.CanHoldVaults())
        {
            throw CryptomatorVaultException.ServiceCannotHoldVaults(service);
        }

        var name = inner.GetName(root);
        var siblings = await inner.ListDirectoryAsync(Parent(root), cancellationToken).ConfigureAwait(false);
        if (siblings.Any(s => inner.NameComparer.Equals(s.Name, name)))
        {
            throw CloudProviderException.CommandFailed(Localization.L("An item named “{0}” already exists.", name));
        }

        var masterkey = new CryptomatorMasterkey(RandomNumberGenerator.GetBytes(32), RandomNumberGenerator.GetBytes(32));
        var salt = RandomNumberGenerator.GetBytes(8);
        var masterkeyFile = await Task.Run(() => CryptomatorMasterkeyFile.Make(masterkey, passphrase, salt, scryptCost), cancellationToken).ConfigureAwait(false);
        var token = CryptomatorVaultConfig.MakeToken(masterkey, Guid.NewGuid().ToString().ToLowerInvariant());
        var config = CryptomatorVaultConfig.Verify(CryptomatorVaultConfig.Decode(token), masterkey);
        var vault = new CryptomatorVaultProvider(inner, root, config, new CryptomatorCryptor(masterkey, config.CipherCombo));

        await inner.CreateDirectoryAsync(root, cancellationToken).ConfigureAwait(false);
        try
        {
            await vault.WriteNewVaultAsync(masterkeyFile, token, cancellationToken).ConfigureAwait(false);
        }
        catch
        {
            try
            {
                await inner.DeleteItemAsync(root, CancellationToken.None).ConfigureAwait(false);
            }
            catch (Exception e) when (e is CloudProviderException or IOException or HttpRequestException)
            {
                SupportLogger.Shared.Log("Removing a half-made vault failed: " + e.Message, Category, LogLevel.Error);
            }

            throw;
        }

        return vault;
    }

    private async Task WriteNewVaultAsync(byte[] masterkeyFile, string token, CancellationToken cancellationToken)
    {
        using var scratch = new ScratchFolder();
        var masterkeyLocal = scratch.File("masterkey.cryptomator");
        await File.WriteAllBytesAsync(masterkeyLocal, masterkeyFile, cancellationToken).ConfigureAwait(false);
        await Inner.UploadFileAsync(masterkeyLocal, Join(VaultPath, Config.MasterkeyFileName), null, cancellationToken).ConfigureAwait(false);

        var configLocal = scratch.File(CryptomatorVaultConfig.FileName);
        await File.WriteAllTextAsync(configLocal, token, cancellationToken).ConfigureAwait(false);
        await Inner.UploadFileAsync(configLocal, Join(VaultPath, CryptomatorVaultConfig.FileName), null, cancellationToken).ConfigureAwait(false);

        // The root folder: id "", its d/ folder, and its (empty) id backup.
        var rootContent = Join(VaultPath, Cryptor.DirectoryPath(string.Empty));
        await Inner.CreateDirectoryAsync(Join(VaultPath, "d"), cancellationToken).ConfigureAwait(false);
        await Inner.CreateDirectoryAsync(Parent(rootContent), cancellationToken).ConfigureAwait(false);
        await Inner.CreateDirectoryAsync(rootContent, cancellationToken).ConfigureAwait(false);
        await UploadSmallFileAsync([], Join(rootContent, "dirid.c9r"), encrypted: true, cancellationToken).ConfigureAwait(false);
    }

    // MARK: - FileProvider

    public override bool IsCaseSensitive => true;

    public override async Task<IReadOnlyList<CloudFileItem>> ListDirectoryAsync(string path, CancellationToken cancellationToken = default)
    {
        var folder = Normalized(path);
        var dirId = await DirIdAsync(folder, cancellationToken).ConfigureAwait(false);
        var contentPath = Join(VaultPath, Cryptor.DirectoryPath(dirId));
        var entries = await Inner.ListDirectoryAsync(contentPath, cancellationToken).ConfigureAwait(false);
        var items = new List<CloudFileItem>(entries.Count);
        foreach (var entry in entries)
        {
            if (await CleartextItemAsync(entry, folder, dirId, cancellationToken).ConfigureAwait(false) is { } item)
            {
                items.Add(item);
            }
        }

        return items;
    }

    public override async Task DownloadFileAsync(string remotePath, string localPath, ByteProgress? onBytes = null, CancellationToken cancellationToken = default)
    {
        var path = Normalized(remotePath);
        if (path == "/")
        {
            throw CloudProviderException.NotFound(path);
        }

        var node = await CiphertextNodeAsync(path, cancellationToken).ConfigureAwait(false);
        using var scratch = new ScratchFolder();
        var ciphertext = scratch.File("contents.c9r");
        await Inner.DownloadFileAsync(node.IsShortened ? Join(node.Path, "contents.c9r") : node.Path, ciphertext, onBytes, cancellationToken).ConfigureAwait(false);

        // Decrypted beside the target and moved into place: no partial file is ever left there.
        var staged = scratch.File("cleartext");
        try
        {
            await Task.Run(() => Cryptor.DecryptFile(ciphertext, staged, null, cancellationToken), cancellationToken).ConfigureAwait(false);
        }
        catch (CryptomatorCryptoException)
        {
            throw CryptomatorVaultException.DamagedFile(GetName(path));
        }

        File.Move(staged, localPath, overwrite: true);
    }

    public override async Task<CloudFileItem> GetFileMetadataAsync(string path, CancellationToken cancellationToken = default)
    {
        path = Normalized(path);
        if (path == "/")
        {
            return new CloudFileItem("/", GetName(VaultPath), "/", true, 0, CloudFileItem.UnknownDate);
        }

        var name = GetName(path).Normalize(NormalizationForm.FormC);
        var listing = await ListDirectoryAsync(Parent(path), cancellationToken).ConfigureAwait(false);
        return listing.FirstOrDefault(i => i.Name.Normalize(NormalizationForm.FormC) == name)
            ?? throw CloudProviderException.NotFound(path);
    }

    public override Task<long?> AvailableSpaceAsync(string path, CancellationToken cancellationToken = default)
        => Inner.AvailableSpaceAsync(VaultPath, cancellationToken);

    /// <summary>The account's upload limit, as cleartext: what fits once encrypted.</summary>
    public long? MaxUploadFileSize
    {
        get
        {
            if ((Inner as CloudProvider)?.MaxUploadFileSize is not { } limit)
            {
                return null;
            }

            var payload = limit - Cryptor.HeaderSize;
            if (payload <= 0)
            {
                return 0;
            }

            var chunk = (long)Cryptor.CiphertextChunkSize;
            return (payload / chunk * CryptomatorCryptor.CleartextChunkSize) + Math.Max(0, (payload % chunk) - Cryptor.ChunkOverhead);
        }
    }

    // MARK: - Writing

    public override async Task UploadFileAsync(string localPath, string remotePath, ByteProgress? onBytes = null, CancellationToken cancellationToken = default)
    {
        var path = Normalized(remotePath);
        if (path == "/")
        {
            throw CloudProviderException.NotFound(path);
        }

        CheckInPlace();
        var node = await CiphertextNodeAsync(path, cancellationToken).ConfigureAwait(false);
        using var scratch = new ScratchFolder();
        var encrypted = scratch.File("contents.c9r");
        await Task.Run(() => Cryptor.EncryptFile(localPath, encrypted, null, cancellationToken), cancellationToken).ConfigureAwait(false);

        string target;
        if (node.IsShortened)
        {
            await EnsureFolderAsync(node.Path, cancellationToken).ConfigureAwait(false);
            await UploadSmallFileAsync(Encoding.UTF8.GetBytes(node.FullName), Join(node.Path, "name.c9s"), encrypted: false, cancellationToken).ConfigureAwait(false);
            target = Join(node.Path, "contents.c9r");
        }
        else
        {
            target = node.Path;
        }

        var cleartextSize = new FileInfo(localPath).Length;
        var progress = onBytes is null ? null : new ScaledProgress(onBytes, Cryptor.CiphertextSize(cleartextSize), cleartextSize);
        CheckInPlace();
        await Inner.UploadFileAsync(encrypted, target, progress is null ? null : progress.Report, cancellationToken).ConfigureAwait(false);
        // Gone meanwhile: the file may not be in the vault, so it didn't arrive.
        CheckInPlace();
    }

    public override async Task CreateDirectoryAsync(string path, CancellationToken cancellationToken = default)
    {
        path = Normalized(path);
        if (path == "/")
        {
            return;
        }

        CheckInPlace();
        // Quietly, as the contract asks, when the folder is there already.
        try
        {
            await DirIdAsync(path, cancellationToken).ConfigureAwait(false);
            return;
        }
        catch (CloudProviderException e) when (e.Kind == CloudErrorKind.NotFound)
        {
        }

        var node = await CiphertextNodeAsync(path, cancellationToken).ConfigureAwait(false);
        var dirId = Guid.NewGuid().ToString().ToLowerInvariant();
        var contentPath = Join(VaultPath, Cryptor.DirectoryPath(dirId));
        await EnsureFolderAsync(Parent(contentPath), cancellationToken).ConfigureAwait(false);
        await Inner.CreateDirectoryAsync(contentPath, cancellationToken).ConfigureAwait(false);
        await UploadSmallFileAsync(Encoding.UTF8.GetBytes(dirId), Join(contentPath, "dirid.c9r"), encrypted: true, cancellationToken).ConfigureAwait(false);
        _knownFolders[contentPath] = true;

        await Inner.CreateDirectoryAsync(node.Path, cancellationToken).ConfigureAwait(false);
        if (node.IsShortened)
        {
            await UploadSmallFileAsync(Encoding.UTF8.GetBytes(node.FullName), Join(node.Path, "name.c9s"), encrypted: false, cancellationToken).ConfigureAwait(false);
        }

        await UploadSmallFileAsync(Encoding.UTF8.GetBytes(dirId), Join(node.Path, "dir.c9r"), encrypted: false, cancellationToken).ConfigureAwait(false);
        _dirIds[path] = dirId;
    }

    public override async Task DeleteItemAsync(string path, CancellationToken cancellationToken = default)
    {
        path = Normalized(path);
        if (path == "/")
        {
            throw CloudProviderException.CommandFailed(Localization.L("The vault itself can't be deleted from inside it."));
        }

        CheckInPlace();
        var item = await GetFileMetadataAsync(path, cancellationToken).ConfigureAwait(false);
        var node = await CiphertextNodeAsync(path, cancellationToken).ConfigureAwait(false);
        if (item.IsDirectory)
        {
            var dirId = await DirIdAsync(path, cancellationToken).ConfigureAwait(false);
            await DeleteContentFoldersAsync(path, dirId, cancellationToken).ConfigureAwait(false);
        }

        await Inner.DeleteItemAsync(node.Path, cancellationToken).ConfigureAwait(false);
        ForgetDirIds(path);
    }

    public override Task RenameItemAsync(string path, string newName, CancellationToken cancellationToken = default)
    {
        path = Normalized(path);
        return RelocateAsync(path, Join(Parent(path), newName), cancellationToken);
    }

    public override Task MoveItemAsync(string path, string newPath, CancellationToken cancellationToken = default)
    {
        var from = Normalized(path);
        var to = Normalized(newPath);
        if (to == from || to.StartsWith(from + "/", StringComparison.Ordinal))
        {
            throw CloudProviderException.CommandFailed(Localization.L("A folder can't be moved into itself."));
        }

        return RelocateAsync(from, to, cancellationToken);
    }

    public override async Task SetModificationDateAsync(string path, DateTimeOffset date, CancellationToken cancellationToken = default)
    {
        var node = await CiphertextNodeAsync(Normalized(path), cancellationToken).ConfigureAwait(false);
        await Inner.SetModificationDateAsync(node.IsShortened ? Join(node.Path, "contents.c9r") : node.Path, date, cancellationToken).ConfigureAwait(false);
    }

    private async Task RelocateAsync(string from, string to, CancellationToken cancellationToken)
    {
        if (from == "/" || to == "/")
        {
            throw CloudProviderException.NotFound(from);
        }

        CheckInPlace();
        var item = await GetFileMetadataAsync(from, cancellationToken).ConfigureAwait(false);
        var oldNode = await CiphertextNodeAsync(from, cancellationToken).ConfigureAwait(false);
        var newNode = await CiphertextNodeAsync(to, cancellationToken).ConfigureAwait(false);
        if (oldNode == newNode)
        {
            return;
        }

        var done = false;
        if (!oldNode.IsShortened && !newNode.IsShortened)
        {
            if (Parent(oldNode.Path) == Parent(newNode.Path))
            {
                await Inner.RenameItemAsync(oldNode.Path, GetName(newNode.Path), cancellationToken).ConfigureAwait(false);
                done = true;
            }
            else
            {
                try
                {
                    await Inner.MoveItemAsync(oldNode.Path, newNode.Path, cancellationToken).ConfigureAwait(false);
                    done = true;
                }
                catch (CloudProviderException e) when (e.Kind == CloudErrorKind.NotImplemented)
                {
                }
            }
        }

        if (!done)
        {
            // A node whose name changes length past the threshold changes shape, and a
            // service without server-side moves can't move it: written anew, then the old one goes.
            if (item.IsDirectory)
            {
                var dirId = await DirIdAsync(from, cancellationToken).ConfigureAwait(false);
                await Inner.CreateDirectoryAsync(newNode.Path, cancellationToken).ConfigureAwait(false);
                if (newNode.IsShortened)
                {
                    await UploadSmallFileAsync(Encoding.UTF8.GetBytes(newNode.FullName), Join(newNode.Path, "name.c9s"), encrypted: false, cancellationToken).ConfigureAwait(false);
                }

                await UploadSmallFileAsync(Encoding.UTF8.GetBytes(dirId), Join(newNode.Path, "dir.c9r"), encrypted: false, cancellationToken).ConfigureAwait(false);
            }
            else
            {
                await CopyCiphertextAsync(oldNode, newNode, cancellationToken).ConfigureAwait(false);
            }

            await Inner.DeleteItemAsync(oldNode.Path, cancellationToken).ConfigureAwait(false);
        }

        if (item.IsDirectory)
        {
            foreach (var (key, value) in _dirIds.ToArray())
            {
                if (key == from || key.StartsWith(from + "/", StringComparison.Ordinal))
                {
                    _dirIds.TryRemove(key, out _);
                    _dirIds[to + key[from.Length..]] = value;
                }
            }
        }
    }

    private async Task CopyCiphertextAsync(CiphertextNode oldNode, CiphertextNode newNode, CancellationToken cancellationToken)
    {
        using var scratch = new ScratchFolder();
        var local = scratch.File("contents.c9r");
        await Inner.DownloadFileAsync(oldNode.IsShortened ? Join(oldNode.Path, "contents.c9r") : oldNode.Path, local, null, cancellationToken).ConfigureAwait(false);
        if (newNode.IsShortened)
        {
            await Inner.CreateDirectoryAsync(newNode.Path, cancellationToken).ConfigureAwait(false);
            await UploadSmallFileAsync(Encoding.UTF8.GetBytes(newNode.FullName), Join(newNode.Path, "name.c9s"), encrypted: false, cancellationToken).ConfigureAwait(false);
            await Inner.UploadFileAsync(local, Join(newNode.Path, "contents.c9r"), null, cancellationToken).ConfigureAwait(false);
        }
        else
        {
            await Inner.UploadFileAsync(local, newNode.Path, null, cancellationToken).ConfigureAwait(false);
        }
    }

    /// <summary>A folder's content folders, its subfolders' first: the ciphertext of everything inside it.</summary>
    private async Task DeleteContentFoldersAsync(string path, string dirId, CancellationToken cancellationToken)
    {
        foreach (var child in await ListDirectoryAsync(path, cancellationToken).ConfigureAwait(false))
        {
            if (child.IsDirectory)
            {
                cancellationToken.ThrowIfCancellationRequested();
                var childId = await DirIdAsync(child.Path, cancellationToken).ConfigureAwait(false);
                await DeleteContentFoldersAsync(child.Path, childId, cancellationToken).ConfigureAwait(false);
            }
        }

        var contentPath = Join(VaultPath, Cryptor.DirectoryPath(dirId));
        await Inner.DeleteItemAsync(contentPath, cancellationToken).ConfigureAwait(false);
        _knownFolders.TryRemove(contentPath, out _);
    }

    private void ForgetDirIds(string path)
    {
        foreach (var key in _dirIds.Keys)
        {
            if (key == path || key.StartsWith(path + "/", StringComparison.Ordinal))
            {
                _dirIds.TryRemove(key, out _);
            }
        }
    }

    private async Task EnsureFolderAsync(string path, CancellationToken cancellationToken)
    {
        if (_knownFolders.ContainsKey(path))
        {
            return;
        }

        CheckInPlace();
        await Inner.CreateDirectoryAsync(path, cancellationToken).ConfigureAwait(false);
        _knownFolders[path] = true;
    }

    private async Task UploadSmallFileAsync(byte[] bytes, string remotePath, bool encrypted, CancellationToken cancellationToken)
    {
        using var scratch = new ScratchFolder();
        var clear = scratch.File("clear");
        await File.WriteAllBytesAsync(clear, bytes, cancellationToken).ConfigureAwait(false);
        var upload = clear;
        if (encrypted)
        {
            upload = scratch.File("encrypted");
            Cryptor.EncryptFile(clear, upload);
        }

        CheckInPlace();
        await Inner.UploadFileAsync(upload, remotePath, null, cancellationToken).ConfigureAwait(false);
    }

    // MARK: - Mapping cleartext to ciphertext

    internal sealed record CiphertextNode(string Path, bool IsShortened, string FullName);

    internal async Task<CiphertextNode> CiphertextNodeAsync(string path, CancellationToken cancellationToken)
    {
        var parentDirId = await DirIdAsync(Parent(path), cancellationToken).ConfigureAwait(false);
        return CiphertextNodeFor(GetName(path), parentDirId);
    }

    private CiphertextNode CiphertextNodeFor(string name, string parentDirId)
    {
        var folder = Join(VaultPath, Cryptor.DirectoryPath(parentDirId));
        var fullName = Cryptor.EncryptName(name, parentDirId) + ".c9r";
        return fullName.Length > Config.ShorteningThreshold
            ? new CiphertextNode(Join(folder, CryptomatorCryptor.ShortenedName(fullName)), true, fullName)
            : new CiphertextNode(Join(folder, fullName), false, fullName);
    }

    internal async Task<string> DirIdAsync(string path, CancellationToken cancellationToken)
    {
        path = Normalized(path);
        if (_dirIds.TryGetValue(path, out var known))
        {
            return known;
        }

        var parentDirId = await DirIdAsync(Parent(path), cancellationToken).ConfigureAwait(false);
        var node = CiphertextNodeFor(GetName(path), parentDirId);
        var bytes = await ReadSmallFileAsync(Join(node.Path, "dir.c9r"), () => CloudProviderException.NotFound(path), cancellationToken).ConfigureAwait(false);
        string dirId;
        try
        {
            dirId = new UTF8Encoding(false, true).GetString(bytes);
        }
        catch (DecoderFallbackException)
        {
            throw CryptomatorVaultException.DamagedFile(GetName(path));
        }

        if (dirId.Length == 0 || bytes.Length > 64)
        {
            throw CryptomatorVaultException.DamagedFile(GetName(path));
        }

        _dirIds[path] = dirId;
        return dirId;
    }

    private async Task<CloudFileItem?> CleartextItemAsync(CloudFileItem entry, string folder, string dirId, CancellationToken cancellationToken)
    {
        var name = entry.Name;
        if (name == "dirid.c9r")
        {
            return null;
        }

        string encryptedName;
        var isDirectory = entry.IsDirectory;
        var ciphertextSize = entry.Size;
        if (name.EndsWith(".c9r", StringComparison.Ordinal))
        {
            encryptedName = name[..^4];
        }
        else if (name.EndsWith(".c9s", StringComparison.Ordinal) && entry.IsDirectory)
        {
            if (await ResolveShortenedAsync(entry, cancellationToken).ConfigureAwait(false) is not { } shortened)
            {
                return null;
            }

            (encryptedName, isDirectory, ciphertextSize) = shortened;
        }
        else
        {
            return null;
        }

        string cleartextName;
        try
        {
            cleartextName = Cryptor.DecryptName(encryptedName, dirId);
        }
        catch (CryptomatorCryptoException)
        {
            // A file Cryptomator didn't write, or from another folder: not part of the vault.
            SupportLogger.Shared.Log("Skipping a vault entry whose name doesn't decrypt in its folder", Category, LogLevel.Notice);
            return null;
        }

        var path = Join(folder, cleartextName);
        var size = isDirectory ? 0 : Math.Max(0, Cryptor.CleartextSize(ciphertextSize) ?? 0);
        return new CloudFileItem(path, cleartextName, path, isDirectory, size, entry.ModificationDate);
    }

    private async Task<(string EncryptedName, bool IsDirectory, long CiphertextSize)?> ResolveShortenedAsync(CloudFileItem entry, CancellationToken cancellationToken)
    {
        var children = await Inner.ListDirectoryAsync(entry.Path, cancellationToken).ConfigureAwait(false);
        bool isDirectory;
        long size = 0;
        if (children.FirstOrDefault(c => c.Name == "contents.c9r" && !c.IsDirectory) is { } contents)
        {
            isDirectory = false;
            size = contents.Size;
        }
        else if (children.Any(c => c.Name == "dir.c9r"))
        {
            isDirectory = true;
        }
        else
        {
            return null;
        }

        var bytes = await ReadSmallFileAsync(Join(entry.Path, "name.c9s"), () => CryptomatorVaultException.DamagedFile(entry.Name), cancellationToken).ConfigureAwait(false);
        var longName = Encoding.UTF8.GetString(bytes).Trim();
        if (!longName.EndsWith(".c9r", StringComparison.Ordinal) || CryptomatorCryptor.ShortenedName(longName) != entry.Name)
        {
            return null;
        }

        return (longName[..^4], isDirectory, size);
    }

    private async Task<byte[]> ReadSmallFileAsync(string remotePath, Func<Exception> missing, CancellationToken cancellationToken)
    {
        using var scratch = new ScratchFolder();
        var local = scratch.File("small");
        try
        {
            await Inner.DownloadFileAsync(remotePath, local, null, cancellationToken).ConfigureAwait(false);
        }
        catch (CloudProviderException e) when (e.Kind == CloudErrorKind.NotFound)
        {
            throw missing();
        }

        return await File.ReadAllBytesAsync(local, cancellationToken).ConfigureAwait(false);
    }

    // MARK: - Paths

    internal static string Normalized(string path)
    {
        var p = string.IsNullOrEmpty(path) ? "/" : path;
        if (!p.StartsWith('/'))
        {
            p = "/" + p;
        }

        while (p.Length > 1 && p.EndsWith('/'))
        {
            p = p[..^1];
        }

        return p;
    }

    /// <summary>Whether a path is <paramref name="folder"/> or something in it.</summary>
    internal static bool IsInFolder(string path, string folder)
        => path == folder || path.StartsWith(folder == "/" ? "/" : folder + "/", StringComparison.Ordinal);

    /// <summary>Where <paramref name="path"/> is after its folder <paramref name="from"/>, or it itself, went to <paramref name="to"/>. Null when it isn't in there.</summary>
    internal static string? MovedPath(string path, string from, string to)
    {
        if (!IsInFolder(path, from))
        {
            return null;
        }

        var rest = path[(from == "/" ? 0 : from.Length)..];
        return rest.Length == 0 ? to : (to == "/" ? string.Empty : to) + rest;
    }

    internal static string Join(string folder, string name)
        => folder == "/" ? "/" + name : folder + "/" + name;

    internal static string Parent(string path)
    {
        var normalized = Normalized(path);
        var slash = normalized.LastIndexOf('/');
        return slash <= 0 ? "/" : normalized[..slash];
    }

    /// <summary>A private temporary folder, removed with everything in it.</summary>
    internal sealed class ScratchFolder : IDisposable
    {
        private readonly string _path = Path.Combine(Path.GetTempPath(), "FileFluss-Cryptomator", Guid.NewGuid().ToString("N"));

        public ScratchFolder() => Directory.CreateDirectory(_path);

        public string File(string name) => Path.Combine(_path, name);

        public void Dispose()
        {
            try
            {
                Directory.Delete(_path, recursive: true);
            }
            catch (IOException)
            {
            }
            catch (UnauthorizedAccessException)
            {
            }
        }
    }

    /// <summary>Turns progress over the ciphertext into progress over the cleartext the caller handed in.</summary>
    private sealed class ScaledProgress(ByteProgress forward, long from, long to)
    {
        private readonly Lock _lock = new();
        private readonly long _from = Math.Max(1, from);
        private long _sent;
        private long _reported;

        public void Report(long delta)
        {
            long step;
            lock (_lock)
            {
                _sent += delta;
                var target = Math.Min(to, _sent * to / _from);
                step = target - _reported;
                _reported = target;
            }

            if (step > 0)
            {
                forward(step);
            }
        }
    }
}
