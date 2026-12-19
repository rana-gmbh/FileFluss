// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using FileFluss.Core.Cryptomator;
using FileFluss.Core.Models;
using FileFluss.Core.Providers;
using FileFluss.Core.Services;
using FileFluss.Core.Sync;
using FileFluss.Core.Tests.Support;
using Xunit;

namespace FileFluss.Core.Tests.Cryptomator;

/// <summary>
/// Syncing into a Cryptomator vault goes through the account's vault overlay (macOS
/// <c>CryptomatorSyncTests</c>); a vault that isn't unlocked is never synced as ciphertext.
/// </summary>
public sealed class CryptomatorSyncTests
{
    private static async Task<SyncPlan> PlanAsync(SyncEndpoint source, SyncEndpoint destination)
        => SyncPlanner.Plan(
            await SyncPlanner.EnumerateAsync(source),
            await SyncPlanner.EnumerateAsync(destination),
            SyncMode.Mirror,
            PlanDirection.LeftToRight,
            source.IsCloud,
            destination.IsCloud,
            ignoreCase: true);

    private static async Task<(ProviderHub Hub, MemoryCloudProvider Cloud, Guid Id)> AccountWithVaultAsync()
    {
        var hub = new ProviderHub();
        var cloud = new MemoryCloudProvider();
        var id = Guid.NewGuid();
        hub.Register(id, cloud);
        await CryptomatorVaultProvider.CreateAsync(cloud, "/Vault", "correct horse", scryptCost: 1024);
        return (hub, cloud, id);
    }

    [Fact]
    public async Task ASyncIntoAnUnlockedVaultLandsEncryptedAndASecondPlanFindsNothingToAdd()
    {
        var (hub, cloud, id) = await AccountWithVaultAsync();
        await hub.UnlockVaultAsync(id, "/Vault", "correct horse");
        var source = new MemoryCloudProvider();
        source.AddFolder("/Photos");
        source.AddFile("/Photos/a.txt", "alpha");
        source.AddFolder("/Photos/Sub");
        source.AddFile("/Photos/Sub/b.txt", "beta");
        var from = new SyncEndpoint(source, "/Photos");
        var to = new SyncEndpoint(hub.Get(id)!, "/Vault");

        var first = await PlanAsync(from, to);
        Assert.Equal(2, first.FilesToAdd);
        Assert.Equal(1, first.FoldersToAdd);
        var progress = SyncExecutor.CreateProgress(first, from, to, PanelSide.Right);
        await SyncExecutor.ExecuteAsync(first, from, to, progress);

        // The account holds only ciphertext: no cleartext name reached it.
        Assert.Contains("/Vault/vault.cryptomator", cloud.AllPaths);
        Assert.DoesNotContain(cloud.AllPaths, p => p.Contains("a.txt", StringComparison.Ordinal) || p.Contains("b.txt", StringComparison.Ordinal) || p.Contains("Sub", StringComparison.Ordinal));

        // Through the vault the files read back as they were.
        var root = await hub.Get(id)!.ListDirectoryAsync("/Vault");
        Assert.Equal(["Sub", "a.txt"], root.Select(i => i.Name).Order(StringComparer.Ordinal));

        var second = await PlanAsync(from, to);
        Assert.Equal(0, second.FilesToAdd);
        Assert.Equal(0, second.FoldersToAdd);
        Assert.Equal(0, second.FilesToDelete);
        Assert.Equal(0, second.FoldersToDelete);
    }

    [Fact]
    public async Task ALockedVaultRefusesToBeScannedSoMirrorCantTouchItsCiphertext()
    {
        var (hub, _, id) = await AccountWithVaultAsync();
        var locked = new SyncEndpoint(hub.Get(id)!, "/Vault");

        var refused = await Assert.ThrowsAsync<CloudProviderException>(() => SyncPlanner.EnumerateAsync(locked));
        Assert.Equal(SyncPlanner.VaultLockedText("Vault"), refused.Message);

        // The folder around it is an ordinary folder and still scans.
        var around = await SyncPlanner.EnumerateAsync(new SyncEndpoint(hub.Get(id)!, "/"));
        Assert.Contains(around, e => e.RelativePath == "Vault");
    }
}
