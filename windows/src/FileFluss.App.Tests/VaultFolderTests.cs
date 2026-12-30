// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Diagnostics;
using System.IO;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using FileFluss.App.Services;
using FileFluss.App.Tests.Support;
using FileFluss.App.ViewModels;
using FileFluss.App.Views;
using FileFluss.Core.Models;
using FileFluss.Core.Tests.Support;
using static FileFluss.Core.Localization;

namespace FileFluss.App.Tests;

/// <summary>
/// A Cryptomator vault in a cloud panel: recognised among the folders, drawn with a lock, and
/// shown encrypted only for as long as the panel stays in it (macOS <c>VaultFolderTests</c>).
/// </summary>
public sealed class VaultFolderTests
{
    private readonly AppServices _services = new(Directory.CreateTempSubdirectory("FileFluss-vault-").FullName);
    private readonly Guid _account = Guid.NewGuid();
    private readonly MemoryCloudProvider _cloud = new();

    /// <summary>The account holds an ordinary folder and a vault that was made elsewhere, as far as FileFluss knows.</summary>
    private async Task AddLockedVaultAsync()
    {
        _cloud.AddFile("/Plain/a.txt", "a");
        _services.Hub.Register(_account, _cloud);
        await _services.Hub.CreateVaultAsync(_account, "/Vault", "correct horse");
        _services.Hub.LockVault(_account, "/Vault");
    }

    private PanelLocation At(string path) => PanelLocation.Cloud(_account, path);

    private static async Task<bool> Eventually(Func<bool> condition)
    {
        var watch = Stopwatch.StartNew();
        while (!condition() && watch.Elapsed < TimeSpan.FromSeconds(5))
        {
            await Task.Delay(20);
        }

        return condition();
    }

    [Fact]
    public async Task TheEncryptedFilesAreShownForOneVisit()
    {
        await AddLockedVaultAsync();
        var panel = new PanelViewModel(PanelSide.Left, _services);
        await panel.NavigateAsync(At("/Vault"));
        Assert.True(panel.IsVaultLocked);

        // Still the same visit: a refresh, and the folders inside.
        panel.ShowVaultEncrypted();
        await panel.RefreshAsync();
        Assert.False(panel.IsVaultLocked);
        await panel.NavigateAsync(At("/Vault/d"));
        await panel.NavigateAsync(At("/Vault"));
        Assert.False(panel.IsVaultLocked);

        await panel.NavigateAsync(At("/"));
        await panel.NavigateAsync(At("/Vault"));
        Assert.True(panel.IsVaultLocked);

        // Leaving it for a folder on this PC counts as well.
        panel.ShowVaultEncrypted();
        await panel.NavigateAsync(PanelLocation.Local(Directory.CreateTempSubdirectory("FileFluss-vault-local-").FullName));
        await panel.NavigateAsync(At("/Vault"));
        Assert.True(panel.IsVaultLocked);
    }

    [Fact]
    public async Task AVaultSeenOnceIsRecognisedInItsParentFolder()
    {
        await AddLockedVaultAsync();
        var panel = new PanelViewModel(PanelSide.Left, _services);
        await panel.NavigateAsync(At("/Vault"));
        await panel.NavigateAsync(At("/"));

        var vault = panel.AllRows.Single(r => r.Name == "Vault");
        Assert.True(await Eventually(() => vault.Vault == VaultFolderState.Locked));
        Assert.Equal(L("Cryptomator vault"), vault.KindText);
        Assert.Null(panel.AllRows.Single(r => r.Name == "Plain").Vault);
    }

    [Fact]
    public async Task AKnownVaultShowsWhetherItIsOpen()
    {
        await AddLockedVaultAsync();
        var known = await _services.Vaults.UnlockAsync(_account, "/Vault", "correct horse", rememberPassword: false);
        var panel = new PanelViewModel(PanelSide.Left, _services);
        await panel.NavigateAsync(At("/"));
        var vault = panel.AllRows.Single(r => r.Name == "Vault");
        Assert.True(await Eventually(() => vault.Vault == VaultFolderState.Unlocked));

        _services.Vaults.Lock(known);
        panel.RefreshVaultFolders();
        Assert.Equal(VaultFolderState.Locked, vault.Vault);
    }

    [Fact]
    public async Task ARenamedVaultKeepsItsLock()
    {
        await AddLockedVaultAsync();
        var known = await _services.Vaults.UnlockAsync(_account, "/Vault", "correct horse", rememberPassword: false);
        _services.Vaults.Lock(known);
        var panel = new PanelViewModel(PanelSide.Left, _services);
        await panel.NavigateAsync(At("/"));
        await _services.Hub.Get(_account)!.RenameItemAsync("/Vault", "Private");
        await panel.RefreshAsync();
        Assert.Equal(VaultFolderState.Locked, panel.AllRows.Single(r => r.Name == "Private").Vault);
        Assert.Null(panel.AllRows.Single(r => r.Name == "Plain").Vault);
    }

    [Fact]
    public async Task ARenamedVaultThatWasOnlySeenKeepsItsLock()
    {
        await AddLockedVaultAsync();
        var panel = new PanelViewModel(PanelSide.Left, _services);
        await panel.NavigateAsync(At("/Vault"));
        await _cloud.RenameItemAsync("/Vault", "Private");
        panel.VaultsFollowRename(_account, "/Vault", "/Private");
        await panel.NavigateAsync(At("/"));
        var vault = panel.AllRows.Single(r => r.Name == "Private");
        Assert.True(await Eventually(() => vault.Vault == VaultFolderState.Locked));
    }

    [Fact]
    public void TheIconCarriesALockAndAnotherOneWhileOpen() => Bench.OnSta(() =>
    {
        var folder = IconCache.Folder();
        Assert.NotNull(folder);
        var plain = Pixels(folder);
        var locked = Pixels(VaultFolderIcon.Apply(folder, VaultFolderState.Locked));
        var unlocked = Pixels(VaultFolderIcon.Apply(folder, VaultFolderState.Unlocked));
        Assert.NotEqual(plain, locked);
        Assert.NotEqual(plain, unlocked);
        Assert.NotEqual(locked, unlocked);
        Assert.Same(VaultFolderIcon.Apply(folder, VaultFolderState.Locked), VaultFolderIcon.Apply(folder, VaultFolderState.Locked));
    });

    /// <summary>The icon as it is drawn in a list, 32 pixels wide.</summary>
    private static byte[] Pixels(ImageSource icon)
    {
        var visual = new DrawingVisual();
        using (var context = visual.RenderOpen())
        {
            context.DrawImage(icon, new System.Windows.Rect(0, 0, 32, 32));
        }

        var bitmap = new RenderTargetBitmap(32, 32, 96, 96, PixelFormats.Pbgra32);
        bitmap.Render(visual);
        var pixels = new byte[32 * 32 * 4];
        bitmap.CopyPixels(pixels, 32 * 4, 0);
        return pixels;
    }
}
