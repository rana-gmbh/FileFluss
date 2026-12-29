// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Text;
using FileFluss.Core.Cryptomator;
using FileFluss.Core.Models;
using FileFluss.Core.Providers;
using FileFluss.Core.Services;
using FileFluss.Core.Tests.Support;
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
