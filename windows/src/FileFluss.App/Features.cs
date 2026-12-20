// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.IO;
using System.Windows;
using FileFluss.App.Services;
using FileFluss.App.ViewModels;
using FileFluss.App.Views.Dialogs;
using FileFluss.Core.Diagnostics;
using FileFluss.Core.Models;
using static FileFluss.Core.Localization;

namespace FileFluss.App;

/// <summary>
/// Wires the feature windows (search, compare, sync, storage analysis, help, about, updates,
/// welcome) into the main window at startup, keeping MainWindow free of their details.
/// </summary>
internal static class Features
{
    public static void Register()
    {
        WindowsRegistry.About = owner => Views.AboutWindow.Show(owner);
        WindowsRegistry.Help = owner => Views.HelpWindow.Show(owner);
        WindowsRegistry.Search = (owner, vm) => Views.Search.SearchWindow.Show(owner, vm);
        WindowsRegistry.Compare = (owner, vm) => Views.Compare.CompareWindow.Show(owner, vm);
        WindowsRegistry.Sync = (owner, vm) => Views.Sync.SyncWindow.Show(owner, vm);
        WindowsRegistry.StorageAnalysis = (owner, vm, location) => Views.Storage.StorageAnalysisWindow.Show(owner, vm, location);
        WindowsRegistry.Duplicates = (owner, vm) => Views.Duplicates.DuplicatesWindow.Show(owner, vm);
    }

    public static void AfterStartup(MainWindow window, MainViewModel vm, AppServices services)
    {
        // A folder passed on the command line (or forwarded by a second launch) opens in the active panel.
        // Queued, not waited for: the pipe listener must never block on (or die with) the UI.
        SingleInstance.Forwarded += args =>
        {
            if (!window.Dispatcher.HasShutdownStarted)
            {
                window.Dispatcher.BeginInvoke(() => OpenArgument(vm, args));
            }
        };
        Run("command line", () => OpenArgument(vm, Environment.GetCommandLineArgs().Skip(1).ToArray()));
        Run("index", () => WireIndex(window, vm, services));

        // Drives left mapped by a FileFluss that crashed point at a server that is gone.
        MountService.CleanupOrphansAsync().Forget("orphaned drive cleanup");

        // Updates: Help → Check for Updates…, and a quiet daily check (macOS Sparkle).
        Run("updates", () =>
        {
            var updates = new UpdateService(services);
            window.UpdateRequested += (_, owner) => updates.CheckAsync(true, owner ?? window).Forget("update check");
            updates.CheckAsync(false, window).Forget("automatic update check");
        });

        // First launch, or "Show Welcome Screen Again" in Settings.
        Views.Settings.SettingsWindow.WelcomeRequested += (_, _) => Views.WelcomeWindow.Show(window, services);
        Run("welcome", () => Views.WelcomeWindow.ShowIfNeeded(window, services));
    }

    /// <summary>One feature failing to wire must not keep the others from it.</summary>
    private static void Run(string feature, Action wire)
    {
        try
        {
            wire();
        }
        catch (Exception e)
        {
            CrashLog.Write($"startup: {feature}", e);
        }
    }

    /// <summary>The search index learns from browsing, follows account changes and runs "Index Current Source".</summary>
    private static void WireIndex(MainWindow window, MainViewModel vm, AppServices services)
    {
        var search = services.Search;
        foreach (var panel in new[] { vm.Left, vm.Right })
        {
            panel.ItemsListed += (_, items) =>
            {
                // Not inside an unlocked vault: its names are for this session, not the index.
                if (panel.IsCloud && !panel.IsOffline && !panel.IsInUnlockedVault && panel.Location.AccountId is { } id)
                {
                    search.LearnListing(id, panel.CurrentPath, items);
                }
            };
        }

        // On the thread pool: dropping an index waits for the index's write lock, which a
        // running indexing job holds, and even a read is a database round trip — neither
        // belongs on the UI thread that raised these events.
        services.Accounts.AccountRemoved += (_, id) => _ = Task.Run(() => search.Safe(() => search.Index.DropIndexedCloudSource(id)));
        services.Accounts.AccountChanged += (_, id) =>
        {
            // A renamed account keeps its index under the new name (Index Status, offline results).
            if (services.Accounts.Find(id) is not { } account)
            {
                return;
            }

            var name = account.DisplayName;
            _ = Task.Run(() =>
            {
                if (search.CloudSource(id) is { } source && source.DisplayName != name)
                {
                    search.Safe(() => search.Index.RenameIndexedSource(source.SourceId, name));
                }
            });
        };

        vm.IndexRequested += (_, location) => IndexLocation(window, services, location.ArchiveContainer ?? location);
        search.Indexing.IndexingFinished += (_, e) =>
        {
            if (e.Job.ErrorMessage is { } error && !e.Job.IsCancelled)
            {
                SupportLogger.Shared.Log($"Indexing {e.Job.DisplayName} failed: {error}", "Indexing", LogLevel.Error);
            }
        };
    }

    /// <summary>macOS <c>indexActiveSource</c>: the drive the panel is on, or the connected account it shows.</summary>
    private static void IndexLocation(Window owner, AppServices services, PanelLocation location)
    {
        var search = services.Search;
        SupportLogger.Shared.Log($"Index requested for {location.Kind} {location.Path}", "Indexing");
        if (location.IsCloud && services.Accounts.Find(location.AccountId!.Value) is { } account)
        {
            if (account.IsConnected && !account.IsOfflineMode && services.Hub.Get(account.Id) is not null)
            {
                search.Indexing.IndexCloudAccount(account);
            }
            else
            {
                MessageDialog.Info(owner, L("Index Current Source"), L("Cloud account not connected"));
            }

            return;
        }

        if (location.IsLocal && search.DriveContaining(location.Path) is { RootPath: { } root } drive)
        {
            search.Indexing.IndexDrive(drive, root);
            return;
        }

        MessageDialog.Info(owner, L("Index Current Source"),
            L("Drives other than the Windows drive and cloud accounts can be indexed for offline search. Open one in the active panel and try again."));
    }

    private static void OpenArgument(MainViewModel vm, string[] args) => _ = OpenArgumentAsync(vm, args);

    private static async Task OpenArgumentAsync(MainViewModel vm, string[] args)
    {
        var path = args.FirstOrDefault(a => !a.StartsWith("--", StringComparison.Ordinal));
        if (path is null)
        {
            return;
        }

        try
        {
            path = Path.GetFullPath(path.Trim('"'));
        }
        catch (Exception e) when (e is ArgumentException or NotSupportedException or PathTooLongException or System.Security.SecurityException)
        {
            // Not a path (a forwarded argument is only ever data to look up, never run).
            SupportLogger.Shared.Log($"Ignoring the command-line argument \"{path}\": {e.Message}", "App", LogLevel.Notice);
            return;
        }

        try
        {
            // Asked off the UI thread: an offline "\\server\share" takes the SMB timeout to answer.
            var target = path;
            var kind = await Task.Run(() => TypedPath.Probe(target));
            if (kind == TypedPathKind.Folder)
            {
                await vm.ActivePanel.NavigateAsync(PanelLocation.Local(path));
            }
            else if (kind == TypedPathKind.File)
            {
                await vm.ActivePanel.NavigateAsync(PanelLocation.Local(Path.GetDirectoryName(path)!), Path.GetFileName(path));
            }
        }
        catch (Exception e)
        {
            SupportLogger.Shared.Log($"Couldn't open the command-line path \"{path}\": {e.Message}", "App", LogLevel.Notice);
        }
    }
}
