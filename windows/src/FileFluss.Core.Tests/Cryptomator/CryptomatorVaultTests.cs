// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Text;
using FileFluss.Core.Cryptomator;
using FileFluss.Core.Models;
using FileFluss.Core.Mount;
using FileFluss.Core.Providers;
using FileFluss.Core.Security;
using FileFluss.Core.Services;
using FileFluss.Core.Settings;
using FileFluss.Core.Tests.Support;
using FileFluss.Core.Transfers;
using static FileFluss.Core.Tests.Cryptomator.CryptomatorTestSupport;

namespace FileFluss.Core.Tests.Cryptomator;

public sealed class CryptomatorVaultProviderTests
{
    [Fact]
    public async Task AnUnlockedVaultListsSizesAndDownloadsItsFilesDecrypted()
    {
        var cloud = new MemoryCloudProvider();
        var vault = new TestVault(cloud, "/Backups/Vault", "correct horse");
        var report = Encoding.UTF8.GetBytes("Quarterly figures");
        var big = Pattern(100_000, 253);
        var longName = string.Concat(Enumerable.Repeat("Langer Dateiname ", 10)) + "Ende.txt";
        var longFolder = string.Concat(Enumerable.Repeat("Ordner mit langem Namen ", 8));
        vault.AddFolder("/Rechnungen");
        vault.AddFolder("/Rechnungen/2026");
        vault.AddFile("/Bericht.txt", report);
        vault.AddFile("/Rechnungen/2026/März.pdf", big);
        vault.AddFile("/Rechnungen/Leer.txt", []);
        vault.AddFile("/" + longName, report);
        vault.AddFolder("/" + longFolder);
        // What a sync client might leave in a vault folder.
        cloud.AddFile("/Backups/Vault/" + vault.Cryptor.DirectoryPath(string.Empty) + "/desktop.ini", "x");

        var provider = await CryptomatorVaultProvider.UnlockAsync(cloud, "/Backups/Vault/", "correct horse");

        var root = await provider.ListDirectoryAsync("/");
        Assert.Equal(new[] { "Bericht.txt", longName, longFolder, "Rechnungen" }.Order(), root.Select(i => i.Name).Order());
        Assert.Equal(report.Length, root.Single(i => i.Name == "Bericht.txt").Size);
        Assert.True(root.Single(i => i.Name == "Rechnungen").IsDirectory);
        Assert.Equal(report.Length, root.Single(i => i.Name == longName).Size);
        Assert.True(root.Single(i => i.Name == longFolder).IsDirectory);

        var year = await provider.ListDirectoryAsync("/Rechnungen/2026");
        Assert.Equal(["/Rechnungen/2026/März.pdf"], year.Select(i => i.Path));
        Assert.Equal(big.Length, year[0].Size);

        using var folder = new TempFolder();
        var target = folder.File();
        // A decomposed "ä", as a Mac file name may arrive, finds the same file.
        await provider.DownloadFileAsync("/Rechnungen/2026/Ma\u0308rz.pdf", target);
        Assert.Equal(big, File.ReadAllBytes(target));

        var longTarget = folder.File();
        await provider.DownloadFileAsync("/" + longName, longTarget);
        Assert.Equal(report, File.ReadAllBytes(longTarget));

        var emptyTarget = folder.File();
        await provider.DownloadFileAsync("/Rechnungen/Leer.txt", emptyTarget);
        Assert.Empty(File.ReadAllBytes(emptyTarget));

        Assert.Equal(big.Length, (await provider.GetFileMetadataAsync("/Rechnungen/2026/März.pdf")).Size);
        Assert.Equal((report.Length * 2) + big.Length, await provider.FolderSizeAsync("/"));
    }

    [Fact]
    public async Task AWrongPasswordAMissingVaultAndATamperedFileSaySo()
    {
        var cloud = new MemoryCloudProvider();
        var vault = new TestVault(cloud, "/Vault", "geheim");
        vault.AddFile("/a.txt", Repeat(7, 5000));

        Assert.Equal(CryptomatorVaultErrorKind.WrongPassphrase, (await Assert.ThrowsAsync<CryptomatorVaultException>(() => CryptomatorVaultProvider.UnlockAsync(cloud, "/Vault", "Geheim"))).Kind);
        Assert.Equal(CryptomatorVaultErrorKind.NotAVault, (await Assert.ThrowsAsync<CryptomatorVaultException>(() => CryptomatorVaultProvider.UnlockAsync(cloud, "/Elsewhere", "geheim"))).Kind);

        var provider = await CryptomatorVaultProvider.UnlockAsync(cloud, "/Vault", "geheim");
        var node = await provider.CiphertextNodeAsync("/a.txt", CancellationToken.None);
        var bytes = cloud.ReadBytes(node.Path).ToArray();
        bytes[200] ^= 0x01;
        cloud.AddBytes(node.Path, bytes);
        using var folder = new TempFolder();
        var target = folder.File("a.txt");
        var damaged = await Assert.ThrowsAsync<CryptomatorVaultException>(() => provider.DownloadFileAsync("/a.txt", target));
        Assert.Equal(CryptomatorVaultErrorKind.DamagedFile, damaged.Kind);
        // Nothing half-decrypted is left behind.
        Assert.False(File.Exists(target));

        await Assert.ThrowsAsync<CloudProviderException>(() => provider.ListDirectoryAsync("/missing"));
    }

    [Fact]
    public void AVaultRootIsRecognisedFromItsListing()
    {
        static CloudFileItem Item(string name, bool folder) => new(name, name, "/" + name, folder, 0, CloudFileItem.UnknownDate);
        Assert.True(CryptomatorVaultProvider.LooksLikeVault([Item("vault.cryptomator", false), Item("masterkey.cryptomator", false), Item("d", true)]));
        Assert.False(CryptomatorVaultProvider.LooksLikeVault([Item("vault.cryptomator", false)]));
        Assert.False(CryptomatorVaultProvider.LooksLikeVault([Item("d", true), Item("notes.txt", false)]));
    }
}

/// <summary>The Mac's fixture: a vault Cryptomator 1.20 made, with Finder's dot files in it.</summary>
public sealed class CryptomatorFixtureTests
{
    /// <summary>A throwaway password, made up for this test vault only.</summary>
    private const string Passphrase = "anonym2000";

    private static readonly string LongFile = string.Join(" ", Enumerable.Repeat("Ein sehr langer Dateiname", 7)) + ".txt";

    private static readonly string LongFolder = string.Join(" ", Enumerable.Repeat("Ein Ordner mit einem sehr langen Namen", 4));

    private static Dictionary<string, byte[]> Files => new()
    {
        ["/Bericht.txt"] = Encoding.UTF8.GetBytes("Quarterly figures\n"),
        ["/März Übersicht.txt"] = Encoding.UTF8.GetBytes("Umlaute: äöüß\n"),
        ["/Leer.txt"] = [],
        ["/Daten.bin"] = Pattern(100_000, 251),
        ["/Rechnungen/2026/Rechnung 1.txt"] = Encoding.UTF8.GetBytes("Rechnung 1\n"),
        ["/" + LongFile] = Encoding.UTF8.GetBytes("lang\n"),
        ["/" + LongFolder + "/innen.txt"] = Encoding.UTF8.GetBytes("innen\n"),
    };

    [Fact]
    public async Task FileFlussReadsEveryFileCryptomator120Wrote()
    {
        var provider = await CryptomatorVaultProvider.UnlockAsync(FixtureVault(), "/", Passphrase);
        Assert.Equal(new CryptomatorVaultConfig(8, 220, CryptomatorCipherCombo.SivGcm, "masterkey.cryptomator"), provider.Config);

        var root = await provider.ListDirectoryAsync("/");
        var names = root.Select(i => i.Name.Normalize(NormalizationForm.FormC)).ToHashSet();
        string[] expected = ["WELCOME.rtf", "Bericht.txt", "März Übersicht.txt", "Leer.txt", "Daten.bin", "Rechnungen", LongFile, LongFolder];
        Assert.Subset(names, expected.ToHashSet());
        Assert.All(names.Except(expected), name => Assert.StartsWith(".", name));

        using var folder = new TempFolder();
        foreach (var (path, content) in Files)
        {
            var target = folder.File();
            await provider.DownloadFileAsync(path, target);
            Assert.Equal(content, File.ReadAllBytes(target));
            Assert.Equal(content.Length, (await provider.GetFileMetadataAsync(path)).Size);
        }
    }

    [Fact]
    public async Task DirIdBackupsHoldEachFoldersOwnId()
    {
        var cloud = FixtureVault();
        var provider = await CryptomatorVaultProvider.UnlockAsync(cloud, "/", Passphrase);
        using var folder = new TempFolder();
        foreach (var path in new[] { "/", "/Rechnungen", "/Rechnungen/2026", "/" + LongFolder })
        {
            var dirId = await provider.DirIdAsync(path, CancellationToken.None);
            var backup = folder.Write(cloud.ReadBytes("/" + provider.Cryptor.DirectoryPath(dirId) + "/dirid.c9r"));
            var clear = folder.File();
            provider.Cryptor.DecryptFile(backup, clear);
            Assert.Equal(Encoding.UTF8.GetBytes(dirId), File.ReadAllBytes(clear));
            Assert.True(path == "/" ? dirId.Length == 0 : Guid.TryParse(dirId, out _) && dirId == dirId.ToLowerInvariant(), path);
        }
    }

    [Fact]
    public async Task FileFlussWritesIntoAVaultCryptomatorMade()
    {
        var cloud = FixtureVault();
        cloud.SupportsServerSide = false;
        await CryptomatorWriteScenario.RunAsync(cloud, "/", Passphrase);

        var provider = await CryptomatorVaultProvider.UnlockAsync(cloud, "/", Passphrase);
        using var folder = new TempFolder();
        foreach (var (path, content) in Files)
        {
            var target = folder.File();
            await provider.DownloadFileAsync(path, target);
            Assert.Equal(content, File.ReadAllBytes(target));
        }
    }

    [Fact]
    public async Task AWrongPasswordIsRefused()
    {
        var wrong = await Assert.ThrowsAsync<CryptomatorVaultException>(() => CryptomatorVaultProvider.UnlockAsync(FixtureVault(), "/", Passphrase + "x"));
        Assert.Equal(CryptomatorVaultErrorKind.WrongPassphrase, wrong.Kind);
    }
}

/// <summary>Writes, renames, moves and deletes in a vault, then checks it all from a fresh unlock — the Mac's <c>CryptomatorWriteScenario</c>.</summary>
internal static class CryptomatorWriteScenario
{
    public static readonly string LongFile = string.Concat(Enumerable.Repeat("Ein langer Name für eine Datei ", 6)) + "Ende.txt";

    public static readonly string LongFolder = string.Concat(Enumerable.Repeat("Ein langer Name für einen Ordner ", 5)) + "Ende";

    public static async Task RunAsync(FileProvider inner, string vaultPath, string passphrase)
    {
        using var folder = new TempFolder();
        Task<CryptomatorVaultProvider> Unlock() => CryptomatorVaultProvider.UnlockAsync(inner, vaultPath, passphrase);
        async Task<byte[]> Contents(CryptomatorVaultProvider provider, string path)
        {
            var file = folder.File();
            await provider.DownloadFileAsync(path, file);
            return File.ReadAllBytes(file);
        }

        async Task<IReadOnlyList<string>> Names(CryptomatorVaultProvider provider, string path)
            => (await provider.ListDirectoryAsync(path)).Select(i => i.Name).Where(n => !n.StartsWith('.')).Order(StringComparer.Ordinal).ToList();

        var a = Encoding.UTF8.GetBytes("Inhalt A");
        var big = Pattern(70_000, 249);
        var longContent = Encoding.UTF8.GetBytes("lang");

        // Write.
        var writer = await Unlock();
        await writer.CreateDirectoryAsync("/Neu");
        await writer.CreateDirectoryAsync("/Neu/Unterordner");
        await writer.CreateDirectoryAsync("/" + LongFolder);
        await writer.CreateDirectoryAsync("/Neu"); // quietly, as it exists
        await writer.UploadFileAsync(folder.Write(a), "/Neu/a.txt");
        await writer.UploadFileAsync(folder.Write([]), "/Neu/leer.txt");
        long progress = 0;
        await writer.UploadFileAsync(folder.Write(big), "/Neu/Unterordner/groß.bin", delta => Interlocked.Add(ref progress, delta));
        Assert.InRange(progress, 1, big.Length);
        await writer.UploadFileAsync(folder.Write(longContent), "/" + LongFolder + "/" + LongFile);

        // Read back, from scratch.
        var reader = await Unlock();
        Assert.Equal(["Unterordner", "a.txt", "leer.txt"], await Names(reader, "/Neu"));
        Assert.Equal(a, await Contents(reader, "/Neu/a.txt"));
        Assert.Empty(await Contents(reader, "/Neu/leer.txt"));
        Assert.Equal(big, await Contents(reader, "/Neu/Unterordner/groß.bin"));
        Assert.Equal(big.Length, (await reader.GetFileMetadataAsync("/Neu/Unterordner/groß.bin")).Size);
        Assert.Equal(longContent, await Contents(reader, "/" + LongFolder + "/" + LongFile));

        // The structure Cryptomator expects: a long name is a .c9s folder, and every new folder backs up its id.
        Assert.True((await reader.CiphertextNodeAsync("/" + LongFolder, CancellationToken.None)).IsShortened);
        var neuId = await reader.DirIdAsync("/Neu", CancellationToken.None);
        Assert.True(Guid.TryParse(neuId, out _) && neuId == neuId.ToLowerInvariant());
        var backup = folder.File();
        await inner.DownloadFileAsync(CryptomatorVaultProvider.Join(CryptomatorVaultProvider.Normalized(vaultPath), reader.Cryptor.DirectoryPath(neuId) + "/dirid.c9r"), backup);
        var decrypted = folder.File();
        reader.Cryptor.DecryptFile(backup, decrypted);
        Assert.Equal(Encoding.UTF8.GetBytes(neuId), File.ReadAllBytes(decrypted));

        // Rename and move: short to long, long to short, across folders.
        await reader.RenameItemAsync("/Neu/a.txt", "b.txt");
        await reader.RenameItemAsync("/Neu/b.txt", LongFile);
        await reader.MoveItemAsync("/Neu/" + LongFile, "/" + LongFolder + "/kurz.txt");
        await reader.RenameItemAsync("/Neu/Unterordner", "Umbenannt");
        await reader.MoveItemAsync("/Neu/Umbenannt", "/" + LongFolder + "/Umbenannt");
        // The moved folder is still found through the provider that moved it.
        Assert.Equal(big, await Contents(reader, "/" + LongFolder + "/Umbenannt/groß.bin"));
        await Assert.ThrowsAsync<CloudProviderException>(() => reader.MoveItemAsync("/" + LongFolder, "/" + LongFolder + "/Umbenannt/innen"));

        reader = await Unlock();
        Assert.Equal(["leer.txt"], await Names(reader, "/Neu"));
        Assert.Equal(new[] { LongFile, "Umbenannt", "kurz.txt" }.Order(StringComparer.Ordinal), await Names(reader, "/" + LongFolder));
        Assert.Equal(a, await Contents(reader, "/" + LongFolder + "/kurz.txt"));
        Assert.Equal(big, await Contents(reader, "/" + LongFolder + "/Umbenannt/groß.bin"));

        // Delete a folder with a folder in it: its d/ folders go too.
        var umbenanntId = await reader.DirIdAsync("/" + LongFolder + "/Umbenannt", CancellationToken.None);
        var longFolderId = await reader.DirIdAsync("/" + LongFolder, CancellationToken.None);
        await reader.DeleteItemAsync("/" + LongFolder);
        await reader.DeleteItemAsync("/Neu/leer.txt");
        foreach (var id in new[] { umbenanntId, longFolderId })
        {
            var path = CryptomatorVaultProvider.Join(CryptomatorVaultProvider.Normalized(vaultPath), reader.Cryptor.DirectoryPath(id));
            await Assert.ThrowsAnyAsync<Exception>(() => inner.ListDirectoryAsync(path));
        }

        reader = await Unlock();
        Assert.Empty(await Names(reader, "/Neu"));
        Assert.DoesNotContain(LongFolder, await Names(reader, "/"));
        await reader.DeleteItemAsync("/Neu");
        Assert.DoesNotContain("Neu", await Names(reader, "/"));
    }
}

public sealed class CryptomatorWriteTests
{
    [Fact]
    public async Task FilesFoldersLongNamesRenamesMovesAndDeletesOnAServiceWithoutAMoveCall()
    {
        var cloud = new MemoryCloudProvider { SupportsServerSide = false };
        _ = new TestVault(cloud, "/Tresor", "schreiben");
        await CryptomatorWriteScenario.RunAsync(cloud, "/Tresor", "schreiben");
    }

    [Fact]
    public async Task TheSameOnAServiceThatMovesServerSide()
    {
        var cloud = new MemoryCloudProvider();
        _ = new TestVault(cloud, "/Tresor", "schreiben");
        await CryptomatorWriteScenario.RunAsync(cloud, "/Tresor", "schreiben");
    }
}

public sealed class CryptomatorCreationTests
{
    [Fact]
    public async Task ANewVaultOpensHoldsWhatIsWrittenAndNeverReplacesAFolder()
    {
        var cloud = new MemoryCloudProvider();
        cloud.AddFolder("/Backups");
        var created = await CryptomatorVaultProvider.CreateAsync(cloud, "/Backups/Tresor", "neu und geheim", scryptCost: 1024);
        Assert.Empty(await created.ListDirectoryAsync("/"));
        Assert.True(CryptomatorVaultProvider.LooksLikeVault(await cloud.ListDirectoryAsync("/Backups/Tresor")));

        // The files Cryptomator reads, in its own shapes.
        var masterkey = CryptomatorMasterkeyFile.Parse(cloud.ReadBytes("/Backups/Tresor/masterkey.cryptomator"));
        Assert.Equal((999, 8, 1024), (masterkey.Version, masterkey.ScryptBlockSize, masterkey.ScryptCostParam));
        var unverified = CryptomatorVaultConfig.Decode(cloud.Read("/Backups/Tresor/vault.cryptomator"));
        Assert.Equal(("HS256", "masterkeyfile:masterkey.cryptomator"), (unverified.Algorithm, unverified.KeyId));
        Assert.False(string.IsNullOrEmpty((string?)unverified.Payload["jti"]));

        await CryptomatorWriteScenario.RunAsync(cloud, "/Backups/Tresor", "neu und geheim");

        await Assert.ThrowsAnyAsync<Exception>(() => CryptomatorVaultProvider.CreateAsync(cloud, "/Backups/Tresor", "anders", scryptCost: 1024));
        // The vault that was there is untouched.
        await CryptomatorVaultProvider.UnlockAsync(cloud, "/Backups/Tresor", "neu und geheim");
    }

    [Fact]
    public async Task AVaultIsNotMadeAtTheAccountsRoot()
        => await Assert.ThrowsAsync<CloudProviderException>(() => CryptomatorVaultProvider.CreateAsync(new MemoryCloudProvider(), "/", "x", scryptCost: 1024));

    /// <summary>IDrive takes no full stop in a folder's name, and every subfolder of a vault has one.</summary>
    [Fact]
    public async Task NoVaultIsCreatedOnIDriveAndNothingIsLeftThere()
    {
        var cloud = new MemoryCloudProvider(CloudProviderType.IDrive);
        cloud.AddFolder("/Backups");
        var refused = await Assert.ThrowsAsync<CryptomatorVaultException>(() => CryptomatorVaultProvider.CreateAsync(cloud, "/Backups/Vault", "correct horse", scryptCost: 1024));
        Assert.Equal(CryptomatorVaultErrorKind.ServiceCannotHoldVaults, refused.Kind);
        Assert.StartsWith("IDrive ", refused.Message, StringComparison.Ordinal);
        Assert.Empty(await cloud.ListDirectoryAsync("/Backups"));
        Assert.Equal([CloudProviderType.IDrive], Enum.GetValues<CloudProviderType>().Where(t => !t.CanHoldVaults()));

        // The dialog asks before it offers to create one.
        using var folder = new TempFolder();
        var hub = new ProviderHub();
        var sessions = new CryptomatorVaultSessions(hub, new FileFluss.Core.Settings.SettingsStore(folder.File("settings.json")), new FileFluss.Core.Security.MemoryCredentialStore());
        var (idrive, other) = (Guid.NewGuid(), Guid.NewGuid());
        hub.Register(idrive, cloud);
        hub.Register(other, new MemoryCloudProvider());
        Assert.Equal(refused.Message, sessions.CreationRefusal(idrive)?.Message);
        Assert.Null(sessions.CreationRefusal(other));
        Assert.Null(sessions.CreationRefusal(Guid.NewGuid()));
    }
}

public sealed class CryptomatorOverlayTests
{
    [Fact]
    public async Task AVaultsFolderShowsCleartextAndEdgesAreCrossedByCopying()
    {
        var cloud = new MemoryCloudProvider();
        cloud.AddFolder("/Backups");
        var vault = await CryptomatorVaultProvider.CreateAsync(cloud, "/Backups/Tresor", "geheim123", scryptCost: 1024);
        var account = new CryptomatorOverlayProvider(cloud, new Dictionary<string, CryptomatorVaultProvider> { [vault.VaultPath] = vault });
        using var scratch = new TempFolder();
        var note = scratch.Write(Encoding.UTF8.GetBytes("Hallo"));

        // Writing into the vault folder encrypts; the account folder above is untouched.
        await account.CreateDirectoryAsync("/Backups/Tresor/Steuern");
        await account.UploadFileAsync(note, "/Backups/Tresor/Steuern/note.txt");
        Assert.Equal(["/Backups/Tresor/Steuern/note.txt"], (await account.ListDirectoryAsync("/Backups/Tresor/Steuern")).Select(i => i.Path));
        Assert.Equal(["Steuern"], (await account.ListDirectoryAsync("/Backups/Tresor")).Select(i => i.Name));
        Assert.Equal(["Tresor"], (await cloud.ListDirectoryAsync("/Backups")).Select(i => i.Name));
        Assert.True((await account.GetFileMetadataAsync("/Backups/Tresor")).IsDirectory);

        // Out of the vault: decrypted. Into it: encrypted. Within: a move in the vault.
        await account.CopyItemAsync("/Backups/Tresor/Steuern", "/Backups/Klartext");
        Assert.Equal("Hallo", cloud.Read("/Backups/Klartext/note.txt"));
        await cloud.UploadFileAsync(note, "/Backups/offen.txt");
        await account.MoveItemAsync("/Backups/offen.txt", "/Backups/Tresor/offen.txt");
        Assert.Equal(["Klartext", "Tresor"], (await cloud.ListDirectoryAsync("/Backups")).Select(i => i.Name).Order());
        await account.MoveItemAsync("/Backups/Tresor/offen.txt", "/Backups/Tresor/Steuern/offen.txt");
        Assert.Equal(["note.txt", "offen.txt"], (await account.ListDirectoryAsync("/Backups/Tresor/Steuern")).Select(i => i.Name).Order());
        await Assert.ThrowsAsync<CloudProviderException>(() => account.CreateShareLinkAsync("/Backups/Tresor/Steuern/note.txt", new ShareLinkOptions()));

        // A fresh unlock reads what went in through the account.
        var again = await CryptomatorVaultProvider.UnlockAsync(cloud, "/Backups/Tresor", "geheim123");
        var reread = scratch.File();
        await again.DownloadFileAsync("/Steuern/offen.txt", reread);
        Assert.Equal("Hallo", File.ReadAllText(reread));
    }

    [Fact]
    public async Task TheHubShowsAVaultOnlyWhileItIsUnlocked()
    {
        var hub = new ProviderHub();
        var cloud = new MemoryCloudProvider();
        cloud.AddFolder("/Backups");
        var id = Guid.NewGuid();
        var changes = 0;
        hub.ProviderChanged += (_, _) => changes++;
        hub.Register(id, cloud);
        await CryptomatorVaultProvider.CreateAsync(cloud, "/Backups/Tresor", "geheim123", scryptCost: 1024);
        Assert.Contains(await hub.Get(id)!.ListDirectoryAsync("/Backups/Tresor"), i => i.Name == "vault.cryptomator");

        var wrong = await Assert.ThrowsAsync<CryptomatorVaultException>(() => hub.UnlockVaultAsync(id, "/Backups/Tresor", "falsch"));
        Assert.Equal(CryptomatorVaultErrorKind.WrongPassphrase, wrong.Kind);
        await hub.UnlockVaultAsync(id, "/Backups/Tresor/", "geheim123");
        Assert.IsType<CryptomatorOverlayProvider>(hub.Get(id));
        Assert.Empty(await hub.Get(id)!.ListDirectoryAsync("/Backups/Tresor"));
        Assert.Equal("/Backups/Tresor", hub.UnlockedVaultContaining(id, "/Backups/Tresor/a/b"));
        Assert.Null(hub.UnlockedVaultContaining(id, "/Backups/Tresorraum"));

        // Signing in again keeps the vault open.
        hub.Register(id, cloud);
        Assert.True(hub.IsVaultUnlocked(id, "/Backups/Tresor"));
        Assert.Empty(await hub.Get(id)!.ListDirectoryAsync("/Backups/Tresor"));

        hub.LockVault(id, "/Backups/Tresor");
        Assert.Same(cloud, hub.Get(id));
        Assert.Contains(await hub.Get(id)!.ListDirectoryAsync("/Backups/Tresor"), i => i.Name == "vault.cryptomator");
        Assert.Equal(4, changes);
    }
}

public sealed class CryptomatorVaultSessionTests
{
    [Fact]
    public async Task KnownVaultsTheirPasswordsAndFindingThem()
    {
        using var folder = new TempFolder();
        var settings = new FileFluss.Core.Settings.SettingsStore(folder.File("settings.json"));
        var credentials = new FileFluss.Core.Security.MemoryCredentialStore();
        var hub = new ProviderHub();
        var sessions = new CryptomatorVaultSessions(hub, settings, credentials);
        var cloud = new MemoryCloudProvider();
        var id = Guid.NewGuid();
        hub.Register(id, cloud);
        cloud.AddFolder("/Backups/Fotos");

        // Created: listed, unlocked, its password kept as asked.
        var vault = await sessions.CreateAsync(id, "/Backups", "Tresor", "geheim123", rememberPassword: true);
        Assert.Equal("/Backups/Tresor", vault.Path);
        Assert.Equal("Tresor", vault.Name);
        Assert.True(sessions.IsUnlocked(vault));
        Assert.True(sessions.HasStoredPassword(vault));
        Assert.Equal("geheim123", Encoding.UTF8.GetString(credentials.Load(vault.CredentialKey)!));
        Assert.Single(settings.Settings.CryptomatorVaults);

        // Its folder is drawn as an open vault, then as a locked one; a folder recognised in a
        // listing but never opened here is a locked one too.
        Assert.Equal(FileFluss.Core.Models.VaultFolderState.Unlocked, sessions.FolderState(id, "/Backups/Tresor", recognized: false));
        sessions.Lock(vault);
        Assert.Equal(FileFluss.Core.Models.VaultFolderState.Locked, sessions.FolderState(id, "/Backups/Tresor", recognized: false));
        Assert.Equal(FileFluss.Core.Models.VaultFolderState.Locked, sessions.FolderState(id, "/Backups/Fotos", recognized: true));
        Assert.Null(sessions.FolderState(id, "/Backups/Fotos", recognized: false));
        Assert.Null(sessions.FolderState(Guid.NewGuid(), "/Backups/Tresor", recognized: false));
        Assert.True(await sessions.UnlockWithStoredPasswordAsync(id, "/Backups/Tresor"));

        // Found in its parent folder, and as the folder itself.
        Assert.Equal(["/Backups/Tresor"], await sessions.VaultsInAsync(id, "/Backups"));
        Assert.Equal(["/Backups/Tresor"], await sessions.VaultsInAsync(id, "/Backups/Tresor"));
        sessions.Lock(vault);
        Assert.False(sessions.IsUnlocked(vault));
        Assert.Equal(["/Backups/Tresor"], await sessions.VaultsInAsync(id, "/Backups"));
        Assert.Empty(await sessions.VaultsInAsync(id, "/Backups/Fotos"));

        // The kept password opens it again; a password changed elsewhere is forgotten.
        Assert.True(await sessions.UnlockWithStoredPasswordAsync(id, "/Backups/Tresor/"));
        sessions.Lock(vault);
        credentials.Save(vault.CredentialKey, Encoding.UTF8.GetBytes("veraltet"));
        Assert.False(await sessions.UnlockWithStoredPasswordAsync(id, "/Backups/Tresor"));
        Assert.False(sessions.HasStoredPassword(vault));
        Assert.Null(credentials.Load(vault.CredentialKey));

        // Unlocking by hand without keeping the password adds no second entry.
        await sessions.UnlockAsync(id, "/Backups/Tresor", "geheim123", rememberPassword: false);
        Assert.Single(sessions.Known);
        Assert.False(sessions.HasStoredPassword(sessions.Known[0]));

        // An account that goes takes its vaults along.
        sessions.ForgetVaults(id);
        Assert.Empty(sessions.Known);
    }
}

/// <summary>The vaults FileFluss knows follow their folder when it is renamed, moved or deleted, whoever does it (macOS <c>VaultRenameTests</c>).</summary>
public sealed class CryptomatorVaultFolderTests : IDisposable
{
    private readonly TempFolder _folder = new();
    private readonly ProviderHub _hub = new();
    private readonly MemoryCloudProvider _cloud = new();
    private readonly Guid _account = Guid.NewGuid();
    private readonly MemoryCredentialStore _credentials = new();
    private readonly SettingsStore _settings;
    private readonly CryptomatorVaultSessions _sessions;
    private readonly TagStore _tags;

    public CryptomatorVaultFolderTests()
    {
        _settings = new SettingsStore(_folder.File("settings.json"));
        _sessions = new CryptomatorVaultSessions(_hub, _settings, _credentials);
        _tags = new TagStore(_folder.File("tags"));
        _cloud.AddFolder("/Docs");
        _cloud.AddFolder("/Archive");
        _hub.Register(_account, _cloud);
    }

    public void Dispose() => _folder.Dispose();

    /// <summary>A vault that is quick to open, known and open.</summary>
    private async Task<KnownVault> AddVaultAsync(string path = "/Docs/Vault", bool rememberPassword = true)
    {
        await CryptomatorVaultProvider.CreateAsync(Account, path, "correct horse", scryptCost: 1024);
        return await _sessions.UnlockAsync(_account, path, "correct horse", rememberPassword);
    }

    private CloudProvider Account => _hub.Get(_account)!;

    private KnownVault Known(KnownVault vault) => _sessions.Known.Single(v => v.Id == vault.Id);

    private async Task UploadAsync(string text, string path, CloudProvider provider)
    {
        var file = _folder.File("up.txt");
        await File.WriteAllTextAsync(file, text);
        await provider.UploadFileAsync(file, path);
    }

    private async Task<string> ReadAsync(string path, CloudProvider provider)
    {
        var file = _folder.File("down.txt");
        await provider.DownloadFileAsync(path, file);
        return await File.ReadAllTextAsync(file);
    }

    // MARK: - Locked vaults

    [Fact]
    public async Task ALockedVaultKeepsItsEntryItsPasswordAndItsIconWhenItsFolderIsRenamed()
    {
        var vault = await AddVaultAsync();
        _sessions.Lock(vault);
        await Account.RenameItemAsync("/Docs/Vault", "Private");

        Assert.Equal(vault with { Path = "/Docs/Private" }, Assert.Single(_sessions.Known));
        Assert.Equal(VaultFolderState.Locked, _sessions.FolderState(_account, "/Docs/Private", recognized: false));
        Assert.Null(_sessions.FolderState(_account, "/Docs/Vault", recognized: false));
        Assert.True(await _sessions.UnlockWithStoredPasswordAsync(_account, "/Docs/Private"));
        Assert.Equal(VaultFolderState.Unlocked, _sessions.FolderState(_account, "/Docs/Private", recognized: false));

        // Saved too, not only in memory.
        _settings.Flush();
        Assert.Equal("/Docs/Private", Assert.Single(new SettingsStore(_folder.File("settings.json")).Settings.CryptomatorVaults).Path);
    }

    [Fact]
    public async Task AVaultFollowsWhenAFolderAroundItIsRenamedOrMoved()
    {
        var vault = await AddVaultAsync();
        _sessions.Lock(vault);
        await Account.RenameItemAsync("/Docs", "Papers");
        Assert.Equal("/Papers/Vault", Known(vault).Path);
        await Account.MoveItemAsync("/Papers", "/Archive/Papers");
        Assert.Equal("/Archive/Papers/Vault", Known(vault).Path);

        // A folder whose name only begins the same is another one.
        await Account.CreateDirectoryAsync("/Arch");
        await Account.RenameItemAsync("/Arch", "Attic");
        Assert.Equal("/Archive/Papers/Vault", Known(vault).Path);
    }

    [Fact]
    public async Task VaultsKnownFromAnEarlierLaunchFollowToo()
    {
        var vault = await AddVaultAsync();
        var hub = new ProviderHub();
        var sessions = new CryptomatorVaultSessions(hub, _settings, _credentials);
        hub.Register(_account, _cloud);
        await hub.Get(_account)!.RenameItemAsync("/Docs", "Papers");
        Assert.Equal("/Papers/Vault", Assert.Single(sessions.Known).Path);
        Assert.Equal(vault.Id, sessions.Known[0].Id);
        Assert.Same(hub.Get(_account), hub.Get(_account));
    }

    // MARK: - Open vaults

    [Fact]
    public async Task AnOpenVaultStaysOpenAndWhatIsWrittenIntoItStaysEncrypted()
    {
        // The network drive keeps the provider it got when it was mapped, here before any vault was known.
        var early = _hub.DriveProvider(_account)!;
        var vault = await AddVaultAsync();
        var before = Account;
        await UploadAsync("one", "/Docs/Vault/one.txt", before);

        await early.RenameItemAsync("/Docs/Vault", "Private");
        Assert.Equal("/Docs/Private", Known(vault).Path);
        Assert.True(_sessions.IsUnlocked(Known(vault)));

        foreach (var provider in new[] { Account, before })
        {
            Assert.Equal("one", await ReadAsync("/Docs/Private/one.txt", provider));
            await UploadAsync("two", "/Docs/Private/two.txt", provider);
            Assert.False(_cloud.Exists("/Docs/Private/two.txt"));
            Assert.Equal(["one.txt", "two.txt"], (await provider.ListDirectoryAsync("/Docs/Private")).Select(i => i.Name).Order());
        }

        // Nothing goes to the place the vault has left, encrypted or not.
        var refused = await Assert.ThrowsAsync<CryptomatorVaultException>(() => UploadAsync("three", "/Docs/Vault/three.txt", before));
        Assert.Equal(CryptomatorVaultErrorKind.VaultGone, refused.Kind);
        Assert.DoesNotContain(_cloud.AllPaths, p => p.StartsWith("/Docs/Vault", StringComparison.Ordinal));
    }

    [Fact]
    public async Task AVaultLockedAndThenRenamedIsLeftAloneByADriveThatStillHadItOpen()
    {
        var vault = await AddVaultAsync();
        var drive = _hub.DriveProvider(_account)!;
        _sessions.Lock(vault);
        await Account.RenameItemAsync("/Docs/Vault", "Private");
        var refused = await Assert.ThrowsAsync<CryptomatorVaultException>(() => UploadAsync("late", "/Docs/Vault/late.txt", drive));
        Assert.Equal(CryptomatorVaultErrorKind.VaultGone, refused.Kind);
        Assert.DoesNotContain(_cloud.AllPaths, p => p.StartsWith("/Docs/Vault", StringComparison.Ordinal));
    }

    [Fact]
    public async Task RenamedAndRenamedBackAnOpenVaultWorksForWhoHasUsedItAllAlong()
    {
        var vault = await AddVaultAsync();
        var drive = _hub.DriveProvider(_account)!;
        await drive.RenameItemAsync("/Docs/Vault", "Private");
        await drive.RenameItemAsync("/Docs/Private", "Vault");
        Assert.Equal("/Docs/Vault", Known(vault).Path);
        await UploadAsync("one", "/Docs/Vault/one.txt", drive);
        Assert.False(_cloud.Exists("/Docs/Vault/one.txt"));
        Assert.Equal("one", await ReadAsync("/Docs/Vault/one.txt", Account));
    }

    [Fact]
    public async Task AVaultInAnOpenVaultFollowsBothItsOwnFolderAndTheOuterOne()
    {
        var outer = await AddVaultAsync();
        var inner = await AddVaultAsync("/Docs/Vault/Inner");
        await UploadAsync("deep", "/Docs/Vault/Inner/deep.txt", Account);
        _hub.Register(_account, _cloud);
        Assert.Equal("deep", await ReadAsync("/Docs/Vault/Inner/deep.txt", Account));

        await Account.RenameItemAsync("/Docs/Vault/Inner", "Core");
        await Account.RenameItemAsync("/Docs", "Papers");
        Assert.Equal("/Papers/Vault", Known(outer).Path);
        Assert.Equal("/Papers/Vault/Core", Known(inner).Path);
        Assert.Equal("deep", await ReadAsync("/Papers/Vault/Core/deep.txt", Account));
    }

    // MARK: - Moved and copied by a transfer

    /// <summary>A name whose encrypted form is as long as Cryptomator makes them.</summary>
    private static readonly string LongName = new string('n', 130) + ".txt";

    private static readonly IReadOnlyList<FileTag> Tax = [new FileTag("Tax", TagColor.Red)];

    private readonly List<string> _arrivedVaults = [];

    private async Task<TransferProgress> RunAsync(CloudProvider source, string path, CloudProvider destination, string into, bool isMove, ConflictChoice onConflict = ConflictChoice.Stop)
    {
        var item = (await source.ListDirectoryAsync(CryptomatorVaultProvider.Parent(path))).Single(i => i.Path == path);
        var progress = new TransferProgress(isMove ? TransferOperation.Moving : TransferOperation.Copying, 1, PanelSide.Left)
        {
            IsCloudToCloud = !ReferenceEquals(source, destination),
        };
        var request = new TransferRequest(source, [item], destination, into, isMove)
        {
            Tags = _tags,
            VaultsArrived = _arrivedVaults.AddRange,
            ResolveConflict = (_, _) => Task.FromResult(new ConflictResolution(onConflict, true)),
        };
        await TransferEngine.RunAsync(request, progress);
        return progress;
    }

    private async Task MoveAsync(CloudProvider source, string path, CloudProvider destination, string into)
        => Assert.False((await RunAsync(source, path, destination, into, isMove: true)).HasErrors);

    private async Task CopyAsync(CloudProvider source, string path, CloudProvider destination, string into)
        => Assert.False((await RunAsync(source, path, destination, into, isMove: false)).HasErrors);

    /// <summary>A second account, with a folder "/Backup".</summary>
    private MemoryCloudProvider AddOtherAccount()
    {
        var other = new MemoryCloudProvider();
        other.AddFolder("/Backup");
        _hub.Register(other.AccountId, other);
        return other;
    }

    /// <summary>An open vault in "/Docs" with a few files.</summary>
    private async Task<KnownVault> AddFilledVaultAsync()
    {
        var vault = await AddVaultAsync();
        await UploadAsync("secret", "/Docs/Vault/a.txt", Account);
        await UploadAsync("long", "/Docs/Vault/" + LongName, Account);
        await Account.CreateDirectoryAsync("/Docs/Vault/Sub");
        await UploadAsync("deep", "/Docs/Vault/Sub/b.txt", Account);
        return vault;
    }

    private static void AssertNothingDecrypted(MemoryCloudProvider cloud)
        => Assert.DoesNotContain(cloud.AllPaths, p => p.EndsWith(".txt", StringComparison.Ordinal));

    [Theory]
    [InlineData(true, true)]
    [InlineData(true, false)]
    [InlineData(false, true)]
    [InlineData(false, false)]
    public async Task ATransferOnOneAccountTakesAVaultAlongLockedOrOpen(bool serverSide, bool isLocked)
    {
        _cloud.SupportsServerSide = serverSide;
        var vault = await AddFilledVaultAsync();
        var drive = _hub.DriveProvider(_account)!;
        if (isLocked)
        {
            _sessions.Lock(vault);
        }

        await MoveAsync(Account, "/Docs/Vault", Account, "/Archive");
        Assert.True(_cloud.Exists("/Archive/Vault/vault.cryptomator"));
        Assert.False(_cloud.Exists("/Docs/Vault"));
        AssertNothingDecrypted(_cloud);
        Assert.Equal(vault with { Path = "/Archive/Vault" }, Assert.Single(_sessions.Known));
        Assert.Equal(!isLocked, _sessions.IsUnlocked(Known(vault)));
        if (isLocked)
        {
            Assert.True(await _sessions.UnlockWithStoredPasswordAsync(_account, "/Archive/Vault"));
        }
        else
        {
            // Who had it open all along finds it in its new place.
            await UploadAsync("two", "/Archive/Vault/two.txt", drive);
            AssertNothingDecrypted(_cloud);
        }

        Assert.Equal("secret", await ReadAsync("/Archive/Vault/a.txt", Account));
        Assert.Equal("deep", await ReadAsync("/Archive/Vault/Sub/b.txt", Account));
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task AVaultMovedToAnotherAccountStaysAVaultLockedOrOpen(bool isLocked)
    {
        var other = AddOtherAccount();
        var vault = await AddFilledVaultAsync();
        var before = Account;
        _tags.SetTags(TagScope.For(before)!, "/Docs/Vault/a.txt", Tax);
        if (isLocked)
        {
            _sessions.Lock(vault);
        }

        await MoveAsync(Account, "/Docs/Vault", _hub.Get(other.AccountId)!, "/Backup");
        Assert.False(_cloud.Exists("/Docs/Vault"));
        Assert.True(other.Exists("/Backup/Vault/vault.cryptomator"));
        AssertNothingDecrypted(other);
        Assert.Equal(["/Backup/Vault"], _arrivedVaults);

        // The entry goes with it, and an open vault stays open.
        Assert.Equal(vault with { AccountId = other.AccountId, Path = "/Backup/Vault" }, Assert.Single(_sessions.Known));
        Assert.Equal(!isLocked, _sessions.IsUnlocked(Known(vault)));
        Assert.True(await _sessions.UnlockWithStoredPasswordAsync(other.AccountId, "/Backup/Vault"));
        var there = _hub.Get(other.AccountId)!;
        Assert.Equal("secret", await ReadAsync("/Backup/Vault/a.txt", there));
        Assert.Equal("long", await ReadAsync("/Backup/Vault/" + LongName, there));
        Assert.Equal("deep", await ReadAsync("/Backup/Vault/Sub/b.txt", there));
        Assert.Equal(Tax, _tags.Tags(TagScope.For(there)!, "/Backup/Vault/a.txt"));

        // What is written into it is encrypted there; the old place takes nothing.
        await UploadAsync("new", "/Backup/Vault/new.txt", there);
        AssertNothingDecrypted(other);
        if (!isLocked)
        {
            var refused = await Assert.ThrowsAsync<CryptomatorVaultException>(() => UploadAsync("late", "/Docs/Vault/late.txt", before));
            Assert.Equal(CryptomatorVaultErrorKind.VaultGone, refused.Kind);
        }

        Assert.DoesNotContain(_cloud.AllPaths, p => p.StartsWith("/Docs/Vault", StringComparison.Ordinal));
        await there.RenameItemAsync("/Backup/Vault", "Safe");
        Assert.Equal("/Backup/Safe", Known(vault).Path);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task ACopyOfAnOpenVaultIsAVaultOfItsOwnWithTheSamePassword(bool toAnotherAccount)
    {
        _cloud.SupportsServerSide = false;
        var other = AddOtherAccount();
        var (cloud, id) = toAnotherAccount ? (other, other.AccountId) : (_cloud, _account);
        var into = toAnotherAccount ? "/Backup" : "/Archive";
        var vault = await AddFilledVaultAsync();

        await CopyAsync(Account, "/Docs/Vault", _hub.Get(id)!, into);
        AssertNothingDecrypted(cloud);
        Assert.Equal([into + "/Vault"], _arrivedVaults);
        Assert.Equal(vault, Assert.Single(_sessions.Known));
        Assert.True(_sessions.IsUnlocked(vault));
        Assert.Equal("secret", await ReadAsync("/Docs/Vault/a.txt", Account));

        await _sessions.UnlockAsync(id, into + "/Vault", "correct horse", rememberPassword: false);
        Assert.Equal("deep", await ReadAsync(into + "/Vault/Sub/b.txt", _hub.Get(id)!));
        Assert.Equal("long", await ReadAsync(into + "/Vault/" + LongName, _hub.Get(id)!));
    }

    [Fact]
    public async Task AFolderThatHoldsAnOpenVaultTakesItAlongEncrypted()
    {
        var other = AddOtherAccount();
        _cloud.AddFile("/Docs/plain.txt", "plain");
        var vault = await AddFilledVaultAsync();
        await MoveAsync(Account, "/Docs", _hub.Get(other.AccountId)!, "/Backup");
        Assert.Equal("plain", other.Read("/Backup/Docs/plain.txt"));
        Assert.Equal(["/Backup/Docs/plain.txt"], other.AllPaths.Where(p => p.EndsWith(".txt", StringComparison.Ordinal)));
        Assert.False(_cloud.Exists("/Docs"));
        Assert.Equal("/Backup/Docs/Vault", Known(vault).Path);
        Assert.Equal("secret", await ReadAsync("/Backup/Docs/Vault/a.txt", _hub.Get(other.AccountId)!));
    }

    [Fact]
    public async Task AVaultGoesEvenWhenAnotherFolderBesideItCannotBeRead()
    {
        var other = AddOtherAccount();
        _cloud.AddFile("/Docs/Closed/x.md", "x");
        _cloud.UnlistableFolders.Add("/Docs/Closed");
        var vault = await AddFilledVaultAsync();
        await RunAsync(Account, "/Docs", _hub.Get(other.AccountId)!, "/Backup", isMove: true);
        Assert.True(_cloud.Exists("/Docs/Closed/x.md"));
        Assert.False(_cloud.Exists("/Docs/Vault"));
        AssertNothingDecrypted(other);
        Assert.Equal(vault with { AccountId = other.AccountId, Path = "/Backup/Docs/Vault" }, Assert.Single(_sessions.Known));
        Assert.Equal("secret", await ReadAsync("/Backup/Docs/Vault/a.txt", _hub.Get(other.AccountId)!));
    }

    [Fact]
    public async Task WhatIsTakenOutOfAnOpenVaultArrivesDecrypted()
    {
        var other = AddOtherAccount();
        var vault = await AddFilledVaultAsync();
        await MoveAsync(Account, "/Docs/Vault/Sub", _hub.Get(other.AccountId)!, "/Backup");
        Assert.Equal("deep", other.Read("/Backup/Sub/b.txt"));
        Assert.Empty(_arrivedVaults);
        Assert.True(_sessions.IsUnlocked(vault));
        Assert.Equal("secret", await ReadAsync("/Docs/Vault/a.txt", Account));
    }

    [Theory]
    [InlineData("MOVE")]
    [InlineData("COPY")]
    public async Task TheNetworkDriveTakesAnOpenVaultAlongEncryptedWhereTheServiceCannot(string method)
    {
        _cloud.SupportsServerSide = false;
        var vault = await AddFilledVaultAsync();
        await using var server = new WebDavServer(_hub.DriveProvider(_account)!, new WebDavServerOptions
        {
            DisplayName = "Drive",
            TempDirectory = _folder.File("drive"),
        });
        await server.StartAsync();
        using var http = new HttpClient();
        string At(string path) => $"http://127.0.0.1:{server.Port}/{server.Secret}{path}";
        using var request = new HttpRequestMessage(new HttpMethod(method), At("/Docs/Vault"));
        request.Headers.TryAddWithoutValidation("Destination", At("/Archive/Vault"));
        using var response = await http.SendAsync(request);
        Assert.Equal(System.Net.HttpStatusCode.Created, response.StatusCode);

        AssertNothingDecrypted(_cloud);
        Assert.True(_cloud.Exists("/Archive/Vault/vault.cryptomator"));
        var isMove = method == "MOVE";
        Assert.Equal(!isMove, _cloud.Exists("/Docs/Vault"));
        Assert.Equal(isMove ? "/Archive/Vault" : "/Docs/Vault", Assert.Single(_sessions.Known).Path);
        Assert.True(_sessions.IsUnlocked(Known(vault)));
        if (!isMove)
        {
            await _sessions.UnlockAsync(_account, "/Archive/Vault", "correct horse", rememberPassword: false);
        }

        Assert.Equal("deep", await ReadAsync("/Archive/Vault/Sub/b.txt", Account));
    }

    [Fact]
    public async Task AVaultDoesNotMergeIntoAnotherOneOnlyIntoACopyOfItself()
    {
        var other = AddOtherAccount();
        var vault = await AddFilledVaultAsync();
        var there = _hub.Get(other.AccountId)!;
        await CopyAsync(Account, "/Docs/Vault", there, "/Backup");
        await UploadAsync("newer", "/Docs/Vault/c.txt", Account);
        Assert.False((await RunAsync(Account, "/Docs/Vault", there, "/Backup", isMove: false, ConflictChoice.Replace)).HasErrors);
        await _sessions.UnlockAsync(other.AccountId, "/Backup/Vault", "correct horse", rememberPassword: false);
        Assert.Equal("newer", await ReadAsync("/Backup/Vault/c.txt", _hub.Get(other.AccountId)!));
        Assert.Equal("deep", await ReadAsync("/Backup/Vault/Sub/b.txt", _hub.Get(other.AccountId)!));

        // Another vault of the same name: its key must not be replaced.
        other.AddFolder("/Else");
        await CryptomatorVaultProvider.CreateAsync(other, "/Else/Vault", "battery staple", scryptCost: 1024);
        var untouched = other.AllPaths;
        var key = other.ReadBytes("/Else/Vault/vault.cryptomator");
        var refused = await RunAsync(Account, "/Docs/Vault", _hub.Get(other.AccountId)!, "/Else", isMove: true, ConflictChoice.Replace);
        Assert.True(refused.HasErrors);
        Assert.Equal(untouched, other.AllPaths);
        Assert.Equal(key, other.ReadBytes("/Else/Vault/vault.cryptomator"));
        Assert.Equal("secret", await ReadAsync("/Docs/Vault/a.txt", Account));
        Assert.True(_sessions.IsUnlocked(vault));
    }

    [Fact]
    public async Task AReplaceThatFailsLeavesTheVaultKnownWhereItWas()
    {
        var vault = await AddVaultAsync();
        _sessions.Lock(vault);
        // As a transfer replaces an item: set aside under another name, and put back when the new one doesn't come.
        await Account.RenameItemAsync("/Docs/Vault", ".replaced-Vault");
        Assert.Equal("/Docs/.replaced-Vault", Known(vault).Path);
        await Account.RenameItemAsync("/Docs/.replaced-Vault", "Vault");
        Assert.Equal(vault, Known(vault));
    }

    // MARK: - Deleted vaults

    [Fact]
    public async Task ADeletedVaultGoesOffTheListAndIsBackOnceItIsOpenedAgain()
    {
        var vault = await AddVaultAsync();
        _sessions.Lock(vault);
        // "Trash" stands in for the service's own.
        await _cloud.CopyItemAsync("/Docs/Vault", "/Trash");
        await Account.DeleteItemAsync("/Docs");
        Assert.Empty(_sessions.Listed);
        Assert.Null(_sessions.FolderState(_account, "/Docs/Vault", recognized: false));

        await _cloud.MoveItemAsync("/Trash", "/Docs/Vault");
        Assert.Equal(VaultFolderState.Locked, _sessions.FolderState(_account, "/Docs/Vault", recognized: true));
        Assert.True(await _sessions.UnlockWithStoredPasswordAsync(_account, "/Docs/Vault"));
        Assert.Equal(vault, Assert.Single(_sessions.Listed));
    }

    private sealed class LaterClock(TimeSpan later) : TimeProvider
    {
        public override DateTimeOffset GetUtcNow() => DateTimeOffset.UtcNow + later;
    }

    [Fact]
    public async Task AnOpenVaultThatIsDeletedIsClosedAndForgottenForGoodAfterThreeMonths()
    {
        var vault = await AddVaultAsync();
        var drive = _hub.DriveProvider(_account)!;
        await Account.DeleteItemAsync("/Docs/Vault");
        Assert.False(_hub.IsVaultUnlocked(_account, "/Docs/Vault"));
        await Assert.ThrowsAsync<CryptomatorVaultException>(() => UploadAsync("late", "/Docs/Vault/late.txt", drive));
        Assert.DoesNotContain(_cloud.AllPaths, p => p.StartsWith("/Docs/Vault", StringComparison.Ordinal));

        Assert.Single(new CryptomatorVaultSessions(new ProviderHub(), _settings, _credentials, new LaterClock(TimeSpan.FromDays(89))).Known);
        Assert.NotNull(_credentials.Load(vault.CredentialKey));
        Assert.Empty(new CryptomatorVaultSessions(new ProviderHub(), _settings, _credentials, new LaterClock(TimeSpan.FromDays(91))).Known);
        Assert.Null(_credentials.Load(vault.CredentialKey));
    }

    [Fact]
    public async Task ANewVaultInThePlaceOfADeletedOneHasNothingOfIt()
    {
        var vault = await AddVaultAsync();
        await Account.DeleteItemAsync("/Docs/Vault");
        var next = await _sessions.CreateAsync(_account, "/Docs", "Vault", "battery staple", rememberPassword: false);
        Assert.NotEqual(vault.Id, next.Id);
        Assert.Equal(next, Assert.Single(_sessions.Known));
        Assert.Null(_credentials.Load(vault.CredentialKey));
    }
}
