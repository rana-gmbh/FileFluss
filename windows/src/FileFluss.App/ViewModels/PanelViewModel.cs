// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.IO;
using System.Windows;
using System.Windows.Threading;
using FileFluss.App.Mvvm;
using FileFluss.App.Services;
using FileFluss.Core.Diagnostics;
using FileFluss.Core.Formatting;
using FileFluss.Core.Models;
using FileFluss.Core.Providers;
using FileFluss.Core.Storage;
using FileFluss.Native;
using static FileFluss.Core.Localization;

namespace FileFluss.App.ViewModels;

/// <summary>
/// How full a panel's account or drive is, for the end of its status bar.
/// </summary>
/// <param name="Summary">"Dropbox: 12.3 GB of 2 TB used (1%)" or "120 GB free of 500 GB".</param>
/// <param name="Text">"12.3 GB of 2 TB", or for a drive the same as the summary.</param>
/// <param name="Fraction">From 0 to 1; null for an account without a limit.</param>
/// <param name="AccountName">The account's name; null for a drive.</param>
public sealed record PanelUsage(string Summary, string Text, double? Fraction, string? AccountName)
{
    /// <summary>"Dropbox: 12.3 GB of 2 TB" — the Command layout has no sidebar that would say which account it is.</summary>
    public string NamedText => AccountName is null ? Text : $"{AccountName}: {Text}";

    public bool HasMeter => Fraction is not null;

    public bool IsNearlyFull => Fraction > 0.95;
}

/// <summary>One crumb of the path bar.</summary>
public sealed record BreadcrumbSegment(string Title, PanelLocation Location, bool IsLast)
{
    /// <summary>What screen readers announce for the crumb.</summary>
    public override string ToString() => Title;
}

/// <summary>
/// One file panel — the merged macOS <c>FileManagerViewModel</c> (local) and
/// <c>CloudFileManagerViewModel</c> (cloud): on Windows both sides of a panel are a
/// <see cref="FileProvider"/>, so navigation, history, sorting, filtering and the status line
/// exist once. Same account in both panels? Each panel keeps its own location and history.
/// </summary>
public sealed class PanelViewModel : Observable
{
    private readonly AppServices _services;
    private readonly List<PanelLocation> _history = [];
    private readonly DispatcherTimer _watchDebounce;
    /// <summary>Lists this long are sorted on the thread pool; shorter ones at once, so small folders never flicker.</summary>
    private const int SortOffThreadThreshold = 2_000;

    /// <summary>While a folder keeps changing (a big copy into it), it is still re-listed at least this often.</summary>
    private const long MaxWatchDelayMs = 2_000;

    private int _historyIndex = -1;
    private List<FileRowViewModel> _allRows = [];

    // _allRows in ascending order of _sortedField, folders first; the direction, the hidden-files
    // switch and the quick filter are applied on top without sorting again.
    private List<FileRowViewModel> _sortedRows = [];
    private SortField? _sortedField;
    private int _sortedFolderCount;
    private int _viewGeneration;
    private int _listingFiles;
    private int _listingFolders;
    private long _listingBytes;
    private int _watchSignalled;
    private long _watchBurstStart;
    private int _watchGeneration;
    private IReadOnlyList<FileRowViewModel> _rows = [];
    private IReadOnlyList<FileRowViewModel> _selection = [];
    private PanelLocation _location = PanelLocation.Local(string.Empty);
    private FileProvider? _provider;
    private FileProvider? _loadedProvider;
    private int _restoringSignIn;
    private Type? _lastProviderType;
    private bool _isLoading;
    private string? _error;
    private bool _needsReauthentication;
    private bool _signInMayHelp;
    private SortField _sortField = SortField.Name;
    private bool _sortAscending = true;
    private string _filterText = string.Empty;
    private bool _isFilterVisible;
    private bool _showHiddenFiles;
    private FileListViewMode _viewMode;
    private PanelUsage? _usage;
    private long? _selectionSize;
    private bool _isCalculatingSelectionSize;
    private CancellationTokenSource? _selectionSizeCancellation;
    private string? _walkKey;
    private long? _walkResult;
    private PanelLocation? _listedLocation;
    private int _loadGeneration;
    private FileSystemWatcher? _watcher;
    private CancellationTokenSource? _loadCancellation;

    public PanelViewModel(PanelSide side, AppServices services)
    {
        Side = side;
        _services = services;
        _showHiddenFiles = services.Settings.ShowHiddenFiles;
        _viewMode = services.Settings.ViewMode(side);
        _watchDebounce = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(400) };
        _watchDebounce.Tick += async (_, _) =>
        {
            _watchDebounce.Stop();
            await RefreshAsync(quiet: true);
        };
        services.Accounts.AccountChanged += async (_, id) =>
        {
            if (_location.AccountId == id)
            {
                // Going offline or online swaps the live provider for the index view and back.
                var provider = _services.ProviderFor(_location);
                if (provider?.GetType() != _provider?.GetType())
                {
                    _provider = provider;
                    OnOfflineStateChanged();

                    // A panel reading the saved sign-in again lists with it itself.
                    if (_restoringSignIn == 0)
                    {
                        await LoadAsync([], quiet: false);
                    }
                }
                else if (provider is CloudProvider && !ReferenceEquals(provider, _loadedProvider) && _restoringSignIn == 0)
                {
                    // Signed in again — from this panel's banner, the other panel's, the
                    // sidebar or Settings: every panel showing the account lists with the new
                    // sign-in (macOS reloadCloudPanels), not only the one that asked for it.
                    _provider = provider;
                    await LoadAsync([], quiet: false);
                }

                OnPropertyChanged(nameof(Account));
                OnPropertyChanged(nameof(Breadcrumbs));
                OnPropertyChanged(nameof(Title));
                OnReconnectStateChanged();
            }
        };
        services.Accounts.ReconnectStateChanged += (_, id) =>
        {
            if (_location.AccountId == id)
            {
                OnReconnectStateChanged();
            }
        };

        // The path bar and title show a drive's remembered name and never wait for the volume;
        // when a fresher one has been read in the background, show it.
        LocalFileProvider.DriveLabelChanged += (_, root) => Application.Current?.Dispatcher.BeginInvoke(() => OnDriveLabelChanged(root), DispatcherPriority.Background);
    }

    internal void OnDriveLabelChanged(string root)
    {
        if (IsLocal && CurrentPath.StartsWith(root, StringComparison.OrdinalIgnoreCase))
        {
            OnPropertyChanged(nameof(Title));
            OnPropertyChanged(nameof(Breadcrumbs));
        }
    }

    public PanelSide Side { get; }

    // MARK: - Where the panel is

    public PanelLocation Location => _location;

    public FileProvider? Provider => _provider;

    public bool IsCloud => _location.IsCloud;

    public bool IsLocal => _location.IsLocal;

    /// <summary>Inside an archive (browsed like a folder, read-only).</summary>
    public bool IsArchive => _location.IsArchive;

    /// <summary>The open archive, while the panel is inside one.</summary>
    public Core.Archives.ArchiveProvider? Archive => _provider as Core.Archives.ArchiveProvider;

    /// <summary>Showing an offline account or an unplugged drive from the search index.</summary>
    public bool IsOffline => _provider is Core.Search.OfflineIndexProvider;

    // MARK: - Cryptomator vaults

    private string? _lockedVaultPath;
    private string? _unlockedVaultPath;
    private string? _vaultError;
    private bool _isUnlockingVault;

    /// <summary>Vaults the person chose to see as they are stored ("Show Encrypted Files"), by account and path.</summary>
    private readonly HashSet<(Guid, string)> _vaultsShownEncrypted = [];

    /// <summary>The folder on screen is a locked Cryptomator vault: the panel asks for its password (macOS VaultLockView).</summary>
    public string? LockedVaultPath
    {
        get => _lockedVaultPath;
        private set
        {
            if (Set(ref _lockedVaultPath, value))
            {
                OnPropertyChanged(nameof(IsVaultLocked));
                OnPropertyChanged(nameof(ListingText));
                OnPropertyChanged(nameof(StatusText));
                OnPropertyChanged(nameof(LockedVaultTitle));
                VaultError = null;
            }
        }
    }

    public bool IsVaultLocked => _lockedVaultPath is not null;

    public string LockedVaultTitle => _lockedVaultPath is { } path ? L("\"{0}\" is a Cryptomator vault.", Core.IO.CloudPath.Name(path)) : string.Empty;

    /// <summary>The unlocked vault the folder on screen is in (the vault folder itself included).</summary>
    public string? UnlockedVaultPath
    {
        get => _unlockedVaultPath;
        private set
        {
            if (Set(ref _unlockedVaultPath, value))
            {
                OnPropertyChanged(nameof(IsInUnlockedVault));
                OnPropertyChanged(nameof(UnlockedVaultBanner));
            }
        }
    }

    public bool IsInUnlockedVault => _unlockedVaultPath is not null;

    public string UnlockedVaultBanner => _unlockedVaultPath is { } path ? L("Cryptomator vault \"{0}\": encrypted in the cloud", Core.IO.CloudPath.Name(path)) : string.Empty;

    public string? VaultError { get => _vaultError; private set => Set(ref _vaultError, value); }

    public bool IsUnlockingVault { get => _isUnlockingVault; private set => Set(ref _isUnlockingVault, value); }

    public bool RememberVaultPassword => _services.Settings.CryptomatorRememberPassword;

    /// <summary>Reloads every panel on an account after a vault there was unlocked or locked (set by the main view model).</summary>
    public Func<Guid, string?, Task>? ReloadAccountPanels { get; set; }

    private Task ReloadAccountAsync(Guid accountId, string? lockedVault = null) => ReloadAccountPanels?.Invoke(accountId, lockedVault) ?? RefreshAsync(quiet: true);

    /// <summary>Whether a listing's folder is a vault to lock away, or inside an unlocked one — set with each listing.</summary>
    private void UpdateVaultState(PanelLocation location, FileProvider provider, IReadOnlyList<CloudFileItem> items)
    {
        if (!location.IsCloud || location.AccountId is not { } accountId || provider is Core.Search.OfflineIndexProvider)
        {
            LockedVaultPath = null;
            UnlockedVaultPath = null;
            return;
        }

        var path = Core.Cryptomator.CryptomatorVaultProvider.Normalized(location.Path);
        UnlockedVaultPath = _services.Hub.UnlockedVaultContaining(accountId, path);
        var isLockedVault = UnlockedVaultPath is null && Core.Cryptomator.CryptomatorVaultProvider.LooksLikeVault(items);
        LockedVaultPath = isLockedVault && !_vaultsShownEncrypted.Contains((accountId, path)) ? path : null;
        if (isLockedVault)
        {
            _vaultsSeen.Add((accountId, path));
        }
        else
        {
            _vaultsSeen.Remove((accountId, path));
        }
    }

    /// <summary>The panel goes to <paramref name="location"/>: vaults it leaves ask for their password when opened again.</summary>
    private void ForgetVaultsLeftBehind(PanelLocation location)
    {
        var path = location.IsCloud ? Core.Cryptomator.CryptomatorVaultProvider.Normalized(location.Path) : null;
        _vaultsShownEncrypted.RemoveWhere(shown => path is null || shown.Item1 != location.AccountId
            || !(path == shown.Item2 || path.StartsWith(shown.Item2 + "/", StringComparison.Ordinal)));
    }

    /// <summary>The folders on screen the index knows to be vaults, and those this panel came across itself (the index may still be writing).</summary>
    private IReadOnlySet<string> _indexedVaults = new HashSet<string>();
    private readonly HashSet<(Guid, string)> _vaultsSeen = [];

    /// <summary>
    /// Finds the vaults among the folders on screen, so that they are drawn as such. Those
    /// FileFluss knows show at once, the others when the index has answered; no request is made.
    /// </summary>
    private async Task RecognizeVaultsAsync(IReadOnlyList<FileRowViewModel> rows, int generation)
    {
        if (VaultAccount is { } account && CloudFolders(rows) is { Count: > 0 } folders)
        {
            MarkVaults(rows);
            var paths = folders.Select(r => r.Path).ToList();
            var search = _services.Search;
            var indexed = await Task.Run(() => search.IsAvailable ? search.Safe(() => search.Index.CryptomatorVaults(account, paths)) : null);
            if (generation != _loadGeneration)
            {
                return;
            }

            _indexedVaults = indexed ?? new HashSet<string>();
        }

        MarkVaults(rows);
    }

    /// <summary>A folder was renamed: the vaults this panel came across in it are recognised in their new place.</summary>
    public void VaultsFollowRename(Guid accountId, string from, string to)
    {
        foreach (var seen in _vaultsSeen.Where(v => v.Item1 == accountId).ToList())
        {
            if (Core.Cryptomator.CryptomatorVaultProvider.MovedPath(seen.Item2, from, to) is { } place)
            {
                _vaultsSeen.Remove(seen);
                _vaultsSeen.Add((accountId, place));
            }
        }
    }

    /// <summary>A vault was unlocked, locked, created or taken off the list: its folder shows it.</summary>
    public void RefreshVaultFolders() => MarkVaults(_allRows);

    /// <summary>The account whose folders may be vaults: not offline, where none can be unlocked, nor inside a vault.</summary>
    private Guid? VaultAccount => IsCloud && !IsOffline && !IsInUnlockedVault ? _location.AccountId : null;

    private static List<FileRowViewModel> CloudFolders(IReadOnlyList<FileRowViewModel> rows)
        => rows.Where(r => r.IsDirectory && r.Item.Role == CloudItemRole.Normal).ToList();

    private void MarkVaults(IReadOnlyList<FileRowViewModel> rows)
    {
        var account = VaultAccount;
        foreach (var row in CloudFolders(rows))
        {
            row.Vault = account is { } id
                ? _services.Vaults.FolderState(id, row.Path, _indexedVaults.Contains(row.Path) || _vaultsSeen.Contains((id, row.Path)))
                : null;
        }
    }

    /// <summary>A locked vault on screen whose password is kept opens by itself.</summary>
    private async Task TryStoredVaultPasswordAsync(Guid accountId, string path, int generation)
    {
        if (_services.Vaults.Find(accountId, path) is not { PasswordStored: true })
        {
            return;
        }

        IsUnlockingVault = true;
        try
        {
            if (await _services.Vaults.UnlockWithStoredPasswordAsync(accountId, path) && generation == _loadGeneration)
            {
                await ReloadAccountAsync(accountId);
            }
        }
        finally
        {
            IsUnlockingVault = false;
        }
    }

    public async Task UnlockVaultAsync(string passphrase, bool rememberPassword)
    {
        if (_lockedVaultPath is not { } path || _location.AccountId is not { } accountId || passphrase.Length == 0)
        {
            return;
        }

        VaultError = null;
        IsUnlockingVault = true;
        try
        {
            _services.Settings.CryptomatorRememberPassword = rememberPassword;
            await _services.Vaults.UnlockAsync(accountId, path, passphrase, rememberPassword);
            await ReloadAccountAsync(accountId);
        }
        catch (Exception e) when (e is not OperationCanceledException)
        {
            VaultError = e.Message;
        }
        finally
        {
            IsUnlockingVault = false;
        }
    }

    /// <summary>"Show Encrypted Files": the vault's folder as it is stored, until the panel leaves it.</summary>
    public void ShowVaultEncrypted()
    {
        if (_lockedVaultPath is { } path && _location.AccountId is { } accountId)
        {
            _vaultsShownEncrypted.Add((accountId, path));
            LockedVaultPath = null;
        }
    }

    public async Task LockVaultAsync()
    {
        if (_unlockedVaultPath is { } path && _location.AccountId is { } accountId && _services.Vaults.Find(accountId, path) is { } vault)
        {
            _services.Vaults.Lock(vault);
            await ReloadAccountAsync(accountId, vault.Path);
        }
    }

    /// <summary>
    /// The offline view's banner: "Offline view — Dropbox · Read only · Indexed 3 days ago".
    /// Read from the search index off the UI thread (<see cref="RefreshOfflineDetails"/>) — a
    /// database query, waiting behind any indexing that holds the index — and remembered.
    /// </summary>
    public string OfflineBanner => _provider is Core.Search.OfflineIndexProvider ? _offlineBanner : string.Empty;

    private string _offlineBanner = string.Empty;

    /// <summary>The unplugged drive's name once read (<see cref="RefreshOfflineDetails"/>); null until then.</summary>
    private string? _offlineDriveName;

    /// <summary>Bumped per refresh, so a slow read for a place the panel has left never lands.</summary>
    private int _offlineDetailsGeneration;

    private Core.Search.OfflineIndexProvider? _offlineDetailsProvider;
    private string? _offlineDetailsDrive;

    /// <summary>
    /// Reads the offline banner and an unplugged drive's name on the thread pool and announces
    /// them when they arrive. The drive registry's lock is shared with the writes that record
    /// mounted drives, and the banner is a database read: neither may stall the UI thread.
    /// </summary>
    private void RefreshOfflineDetails()
    {
        var generation = ++_offlineDetailsGeneration;
        var offline = _provider as Core.Search.OfflineIndexProvider;
        var driveId = _location.IsOfflineDrive ? _location.DriveId : null;

        // Another source: forget the last one's details rather than show them meanwhile. A
        // subfolder of the same source keeps them, so its name doesn't flicker.
        if (!ReferenceEquals(offline, _offlineDetailsProvider) || driveId != _offlineDetailsDrive)
        {
            (_offlineDetailsProvider, _offlineDetailsDrive) = (offline, driveId);
            _offlineBanner = string.Empty;
            _offlineDriveName = null;
        }

        if (offline is null && driveId is null)
        {
            return;
        }

        var search = _services.Search;
        _ = Task.Run(() =>
        {
            var banner = offline is not null && search.Safe(offline.GetInfo) is { } info
                ? $"{info.Title}  ·  {Core.Search.OfflineSourceInfo.ReadOnlyBadge}  ·  {info.LastIndexedText}"
                : string.Empty;
            var driveName = driveId is not null && search.Drives.Find(driveId) is { } drive ? drive.DisplayName : null;
            return (banner, driveName);
        }).ContinueWith(
            task =>
            {
                if (generation != _offlineDetailsGeneration || task.Status != TaskStatus.RanToCompletion)
                {
                    return;
                }

                (_offlineBanner, _offlineDriveName) = task.Result;
                OnPropertyChanged(nameof(OfflineBanner));
                OnPropertyChanged(nameof(Title));
                OnPropertyChanged(nameof(Breadcrumbs));
            },
            CancellationToken.None,
            TaskContinuationOptions.None,
            SynchronizationContext.Current is null ? TaskScheduler.Default : TaskScheduler.FromCurrentSynchronizationContext());
    }

    /// <summary>What an empty list says: an offline source with nothing indexed explains how to fix that.</summary>
    public string EmptyText => IsOffline && _provider!.IsRoot(CurrentPath)
        ? Core.Search.OfflineSourceInfo.EmptyTitle + Environment.NewLine + Core.Search.OfflineSourceInfo.EmptyMessage
        : L("Empty Folder");

    /// <summary>An unplugged drive's name, as the drive registry remembers it.</summary>
    private string OfflineDriveName => _offlineDriveName ?? L("Offline Source");

    private void OnOfflineStateChanged()
    {
        RefreshOfflineDetails();
        OnPropertyChanged(nameof(Provider));
        OnPropertyChanged(nameof(IsOffline));
        OnPropertyChanged(nameof(OfflineBanner));
        OnPropertyChanged(nameof(EmptyText));
        OnPropertyChanged(nameof(IsReadOnly));
        OnPropertyChanged(nameof(CanCreateFolders));
    }

    public CloudAccount? Account => _location.AccountId is { } id ? _services.Accounts.Find(id) : null;

    public string CurrentPath => _location.Path;

    /// <summary>Read-only: a camera, a source that is offline, the inside of an archive.</summary>
    public bool IsReadOnly => IsOffline || _location.IsOfflineDrive || _location.IsArchive || (Account is { } account && (account.ProviderType.IsReadOnly() || account.IsEffectivelyOffline));

    public bool CanCreateFolders => IsLocal ? CurrentPath.Length > 0 : Account?.ProviderType.CanCreateFolders() == true && !IsReadOnly;

    /// <summary>The current folder's name, for window titles and prompts.</summary>
    public string Title => _provider is null ? string.Empty
        : IsCloud && _provider.IsRoot(CurrentPath) ? Account?.DisplayName ?? string.Empty
        : _location.IsOfflineDrive && _provider.IsRoot(CurrentPath) ? OfflineDriveName
        : _location.IsArchive && _provider.IsRoot(CurrentPath) ? _location.ArchiveName

        // A drive root's name comes from the volume, which an unreachable network drive
        // takes up to a minute to answer: the UI only ever shows the remembered one.
        : _provider is LocalFileProvider ? LocalFileProvider.DisplayName(CurrentPath)
        : _provider.GetName(CurrentPath);

    public IReadOnlyList<BreadcrumbSegment> Breadcrumbs => BuildBreadcrumbs();

    // MARK: - Contents

    public IReadOnlyList<FileRowViewModel> Rows
    {
        get => _rows;
        private set
        {
            _rows = value;

            // Counted once per list, not on every read of the status line (each selection change reads it).
            int files = 0, folders = 0;
            long bytes = 0;
            foreach (var row in value)
            {
                if (row.IsDirectory)
                {
                    folders++;
                }
                else
                {
                    files++;
                    bytes += row.Item.Size;
                }
            }

            (_listingFiles, _listingFolders, _listingBytes) = (files, folders, bytes);
            OnPropertyChanged();
            OnPropertyChanged(nameof(ListingText));
            OnPropertyChanged(nameof(StatusText));
            OnPropertyChanged(nameof(IsEmpty));
        }
    }

    public IReadOnlyList<FileRowViewModel> AllRows => _allRows;

    /// <summary>The window's layout gives folders another colour. Only the rows on screen listen and look up their icon again.</summary>
    public void OnFolderColorChanged()
    {
        foreach (var row in _allRows)
        {
            row.OnFolderColorChanged();
        }
    }

    public bool IsEmpty => !_isLoading && _error is null && _rows.Count == 0;

    /// <summary>Set by the view whenever the list's selection changes.</summary>
    public IReadOnlyList<FileRowViewModel> Selection
    {
        get => _selection;
        set
        {
            _selection = value;
            OnPropertyChanged();
            RecalculateSelectionSize();
        }
    }

    public IReadOnlyList<CloudFileItem> SelectedItems => _selection.Select(r => r.Item).ToList();

    public bool IsLoading
    {
        get => _isLoading;
        private set
        {
            if (Set(ref _isLoading, value))
            {
                OnPropertyChanged(nameof(IsEmpty));
                OnPropertyChanged(nameof(ListingText));
                OnPropertyChanged(nameof(StatusText));
            }
        }
    }

    public string? Error
    {
        get => _error;
        private set
        {
            if (Set(ref _error, value))
            {
                OnPropertyChanged(nameof(IsEmpty));
            }
        }
    }

    /// <summary>
    /// The account's credentials stopped working, or none could be read — the panel shows
    /// Sign-In Required with the way back for this kind of account.
    /// </summary>
    public bool NeedsReauthentication
    {
        get => _needsReauthentication;
        private set
        {
            if (Set(ref _needsReauthentication, value))
            {
                OnReconnectStateChanged();
            }
        }
    }

    /// <summary>
    /// The listing failed with an error that may come from an expired sign-in, although the
    /// service didn't say so (macOS <c>signInMayHelp</c>).
    /// </summary>
    private bool SignInMayHelp
    {
        get => _signInMayHelp;
        set
        {
            if (Set(ref _signInMayHelp, value))
            {
                OnReconnectStateChanged();
            }
        }
    }

    /// <summary>Such an error, for an account whose sign-in FileFluss can ask for here.</summary>
    private bool OffersSignIn => SignInMayHelp && !NeedsReauthentication
        && Account?.ProviderType.ReconnectMethod() is ReconnectMethod.Browser or ReconnectMethod.Credentials;

    // MARK: - Reconnecting (macOS cloudErrorBanner / reconnectControls)

    /// <summary>The banner's main button: the provider's page, the account's form, iCloud for Windows or Settings.</summary>
    public string ReconnectButtonText => Account?.ProviderType.ReconnectMethod() switch
    {
        ReconnectMethod.Browser => L("Sign In Again"),
        ReconnectMethod.SystemSettings => L("Open iCloud Settings…"),
        ReconnectMethod.AddAgain => L("Open Settings…"),

        // "Reconnect" alone wouldn't say what it has to do with an error that doesn't mention the sign-in.
        _ when OffersSignIn => L("Sign In Again"),
        _ => L("Reconnect…"),
    };

    /// <summary>
    /// What the main button does, in a line under it while it is offered. Empty for iCloud,
    /// whose message already says it.
    /// </summary>
    public string ReconnectCaption
    {
        get
        {
            if (!(ShowsReconnectButtons || ShowsSignInOffer) || Account is not { } account)
            {
                return string.Empty;
            }

            var name = account.ProviderType.DisplayName();
            if (ShowsSignInOffer)
            {
                return L("If your sign-in to {0} has expired, sign in again here. Nothing else about the account changes.", name);
            }

            return account.ProviderType.ReconnectMethod() switch
            {
                ReconnectMethod.Browser => L("Your browser opens so you can sign in to {0} again.", name),
                ReconnectMethod.Credentials => L("Enter your {0} sign-in details again. Nothing else about the account changes.", name),
                ReconnectMethod.AddAgain => L("{0} can't be signed in again from here. Remove the account in Settings and add it again.", name),
                _ => string.Empty,
            };
        }
    }

    /// <summary>A browser sign-in for this account is being waited on — started here, in the other panel or from the sidebar.</summary>
    public bool IsWaitingForBrowserSignIn => (NeedsReauthentication || OffersSignIn) && _location.AccountId is { } id && _services.Accounts.BrowserReconnectAccountId == id;

    /// <summary>The main button and Try Again beside it, unless a browser sign-in is being waited on.</summary>
    public bool ShowsReconnectButtons => NeedsReauthentication && !IsWaitingForBrowserSignIn;

    /// <summary>Try Again, and the sign-in beside it: it is only one possible cause of the error.</summary>
    public bool ShowsSignInOffer => OffersSignIn && !IsWaitingForBrowserSignIn;

    /// <summary>Why the last browser sign-in failed, shown in red under the buttons until the next attempt. Empty when none did.</summary>
    public string ReconnectFailure => (NeedsReauthentication || OffersSignIn) && _location.AccountId is { } id ? _services.Accounts.ReconnectFailure(id) ?? string.Empty : string.Empty;

    /// <summary>A listing error offers Retry; one that is or may be a sign-in problem has Try Again beside the way back instead.</summary>
    public bool ShowsRetry => !NeedsReauthentication && !OffersSignIn;

    private void OnReconnectStateChanged()
    {
        OnPropertyChanged(nameof(ReconnectButtonText));
        OnPropertyChanged(nameof(ReconnectCaption));
        OnPropertyChanged(nameof(IsWaitingForBrowserSignIn));
        OnPropertyChanged(nameof(ShowsReconnectButtons));
        OnPropertyChanged(nameof(ShowsSignInOffer));
        OnPropertyChanged(nameof(ReconnectFailure));
        OnPropertyChanged(nameof(ShowsRetry));
    }

    // MARK: - View options

    public SortField SortField
    {
        get => _sortField;
        set
        {
            if (Set(ref _sortField, value))
            {
                ApplyView();
            }
        }
    }

    public bool SortAscending
    {
        get => _sortAscending;
        set
        {
            if (Set(ref _sortAscending, value))
            {
                ApplyView();
            }
        }
    }

    /// <summary>Clicking the sorted column again reverses it, as in Explorer.</summary>
    public void SortBy(SortField field)
    {
        if (_sortField == field)
        {
            SortAscending = !SortAscending;
        }
        else
        {
            _sortField = field;
            _sortAscending = field is not (SortField.Date or SortField.DateCreated or SortField.Size);
            OnPropertyChanged(nameof(SortField));
            OnPropertyChanged(nameof(SortAscending));
            ApplyView();
        }
    }

    public string FilterText
    {
        get => _filterText;
        set
        {
            if (Set(ref _filterText, value))
            {
                ApplyView();
            }
        }
    }

    public bool IsFilterVisible
    {
        get => _isFilterVisible;
        set
        {
            if (Set(ref _isFilterVisible, value) && !value)
            {
                FilterText = string.Empty;
            }
        }
    }

    public bool ShowHiddenFiles
    {
        get => _showHiddenFiles;
        set
        {
            if (Set(ref _showHiddenFiles, value))
            {
                ApplyView();
            }
        }
    }

    /// <summary>
    /// List or gallery (macOS <c>FileViewMode</c>). Each panel keeps its own choice across
    /// launches, so a photo folder can be a gallery on one side while the other stays a list.
    /// </summary>
    public FileListViewMode ViewMode
    {
        get => _viewMode;
        set
        {
            if (Set(ref _viewMode, value))
            {
                _services.Settings.SetViewMode(Side, value);
                OnPropertyChanged(nameof(IsGallery));
            }
        }
    }

    public bool IsGallery => _viewMode == FileListViewMode.Gallery;

    // MARK: - Status bar

    /// <summary>
    /// The whole status line, as on macOS: "3 files, 2 folders — 1.2 MB · Selected: 2 items,
    /// 800 KB · 120 GB free of 500 GB" (a cloud panel ends with the account's quota).
    /// </summary>
    public string StatusText => StatusBarText.Join(ListingText, SelectionText, QuotaText);

    /// <summary>
    /// "3 files, 2 folders — 1.2 MB" for what the list shows — "Loading..." while a folder is
    /// still being listed and nothing is shown yet, rather than a fleeting "0 files, 0 folders".
    /// </summary>
    public string ListingText => IsVaultLocked ? L("Vault locked")
        : _isLoading && _listingFiles == 0 && _listingFolders == 0
            ? L("Loading...")
            : StatusBarText.Listing(_listingFiles, _listingFolders, _listingBytes);

    /// <summary>"Selected: 2 items, 800 KB", "… calculating…" while folder sizes are summed, or empty.</summary>
    public string SelectionText => StatusBarText.Selection(_selection.Count, _selectionSize, _isCalculatingSelectionSize);

    /// <summary>"Dropbox: 12.3 GB of 2 TB used (1%)" for cloud accounts; "120 GB free of 500 GB" for local volumes.</summary>
    public string QuotaText => _usage?.Summary ?? string.Empty;

    /// <summary>How full the account or drive is; null while unknown, and where nobody can tell.</summary>
    public PanelUsage? Usage
    {
        get => _usage;
        private set
        {
            if (Set(ref _usage, value))
            {
                OnPropertyChanged(nameof(QuotaText));
                OnPropertyChanged(nameof(StatusText));
            }
        }
    }

    /// <summary>
    /// Sums the selection for the status bar (macOS <c>recalculateSelectionSize</c>): file
    /// sizes at once, folders walked in the background. A different selection cancels the
    /// walk; folders whose size is already known ("Calculate Folder Size") aren't walked.
    /// The same folders selected again — a live refresh re-selects the rows it rebuilt — keep
    /// the walk under way or its result instead of starting over.
    /// </summary>
    private void RecalculateSelectionSize()
    {
        long known = 0;
        var folders = new List<string>();
        foreach (var row in _selection)
        {
            if (!row.IsDirectory || row.IsDrive)
            {
                known += row.Item.Size;
            }
            else if (row.FolderSize is { } size)
            {
                known += size;
            }
            else if (row.Item.Role != CloudItemRole.VirtualContainer)
            {
                // Virtual containers ("Shared with me", camera roots) would walk whole drives.
                folders.Add(row.Path);
            }
        }

        var provider = _provider;
        var key = folders.Count == 0 || provider is null
            ? null
            : $"{_location.Kind}|{_location.AccountId}|{_location.DriveId}|" + string.Join('\n', folders.Order(StringComparer.Ordinal));
        if (key != _walkKey)
        {
            _selectionSizeCancellation?.Cancel();
            _selectionSizeCancellation = null;
            _walkKey = key;
            _walkResult = null;
            if (key is not null)
            {
                WalkSelectedFolders(provider!, folders, key);
            }
        }

        _isCalculatingSelectionSize = key is not null && _walkResult is null;
        _selectionSize = _selection.Count == 0 ? null : known + (_walkResult ?? 0);
        OnSelectionSizeChanged();
    }

    private async void WalkSelectedFolders(FileProvider provider, List<string> folders, string key)
    {
        var cancellation = new CancellationTokenSource();
        _selectionSizeCancellation = cancellation;
        var ct = cancellation.Token;
        try
        {
            // Holding Shift+Down over folders shouldn't start a walk per step.
            await Task.Delay(200, ct);
            var total = await Task.Run(async () =>
            {
                long running = 0;
                foreach (var folder in folders)
                {
                    ct.ThrowIfCancellationRequested();
                    try
                    {
                        running += await provider.FolderSizeAsync(folder, ct).ConfigureAwait(false);
                    }
                    catch (Exception e) when (e is not OperationCanceledException)
                    {
                        // Skip folders that fail, as macOS does.
                    }
                }

                return running;
            }, ct);

            if (!ct.IsCancellationRequested && _walkKey == key)
            {
                _walkResult = total;
                RecalculateSelectionSize();
            }
        }
        catch (OperationCanceledException)
        {
        }
        catch (Exception e)
        {
            SupportLogger.Shared.Log($"Selection size failed: {e.Message}", "Panel", LogLevel.Error);
            if (_walkKey == key)
            {
                _walkResult = 0;
                RecalculateSelectionSize();
            }
        }
    }

    private void OnSelectionSizeChanged()
    {
        OnPropertyChanged(nameof(SelectionText));
        OnPropertyChanged(nameof(StatusText));
    }

    // MARK: - History

    public bool CanGoBack => _historyIndex > 0;

    public bool CanGoForward => _historyIndex >= 0 && _historyIndex < _history.Count - 1;

    public bool CanGoUp => _provider is not null && (!_provider.IsRoot(CurrentPath) || _location.IsArchive);

    // MARK: - Navigation

    /// <summary>Raised after a load so the view can restore focus/selection (names to select).</summary>
    public event EventHandler<IReadOnlyCollection<string>>? Loaded;

    /// <summary>The last load listed the folder that was already on screen (a refresh), so the view keeps its scroll position.</summary>
    public bool IsRefreshLoad { get; private set; }

    /// <summary>Raised when the location changes (sidebar highlight, window title).</summary>
    public event EventHandler? LocationChanged;

    public Task NavigateAsync(PanelLocation location, string? selectName = null)
        => NavigateCoreAsync(location, addToHistory: true, selectName is null ? [] : [selectName]);

    private async Task NavigateCoreAsync(PanelLocation location, bool addToHistory, IReadOnlyCollection<string> select)
    {
        var provider = _services.ProviderFor(location);
        var changed = location != _location;
        _location = location;
        _provider = provider;
        if (changed)
        {
            ForgetVaultsLeftBehind(location);
            _indexedVaults = new HashSet<string>();

            // An archive no panel shows any more lets go of what it unpacked.
            _services.Archives.Show(this, location);
            if (addToHistory)
            {
                if (_historyIndex < _history.Count - 1)
                {
                    _history.RemoveRange(_historyIndex + 1, _history.Count - _historyIndex - 1);
                }

                _history.Add(location);
                _historyIndex = _history.Count - 1;
            }

            // Flip to the destination immediately: path bar, rows and selection reset
            // before the (possibly slow) listing, so the panel never shows one folder's
            // contents under another folder's path. Loading from here on (the listing below
            // always runs), so the emptied list reads "Loading...", not "0 files, 0 folders".
            IsLoading = true;
            ClearRows();
            Selection = [];
            FilterText = string.Empty;
            NeedsReauthentication = false;
            SignInMayHelp = false;
            Watch();
            RefreshOfflineDetails();
            OnPropertyChanged(nameof(Location));
            OnPropertyChanged(nameof(Provider));
            OnPropertyChanged(nameof(Account));
            OnPropertyChanged(nameof(IsCloud));
            OnPropertyChanged(nameof(IsLocal));
            OnPropertyChanged(nameof(IsReadOnly));
            OnPropertyChanged(nameof(CanCreateFolders));
            OnPropertyChanged(nameof(Title));
            OnPropertyChanged(nameof(Breadcrumbs));
            OnPropertyChanged(nameof(CanGoBack));
            OnPropertyChanged(nameof(CanGoForward));
            OnPropertyChanged(nameof(CanGoUp));
            LocationChanged?.Invoke(this, EventArgs.Empty);
        }
        else if (provider?.GetType() != _lastProviderType)
        {
            OnOfflineStateChanged();
        }

        _lastProviderType = provider?.GetType();
        OnPropertyChanged(nameof(IsOffline));
        OnPropertyChanged(nameof(OfflineBanner));
        OnPropertyChanged(nameof(EmptyText));

        _ = UpdateQuotaAsync();
        await LoadAsync(select, quiet: false);
    }

    /// <summary>
    /// Lists the folder on screen again. The selection kept is the one when the new listing
    /// arrives, not when it was asked for: on a slow share the user may have moved on meanwhile.
    /// </summary>
    public async Task RefreshAsync(bool quiet = false)
        => await LoadAsync(null, quiet);

    public Task GoUpAsync()
    {
        if (_location.IsArchive && (_provider is null || _provider.IsRoot(CurrentPath)))
        {
            // Out of the archive's root: back to its folder, with the archive selected.
            return NavigateCoreAsync(_location.ArchiveContainer!, addToHistory: true, [_location.ArchiveName]);
        }

        if (_provider is null || _provider.IsRoot(CurrentPath))
        {
            return Task.CompletedTask;
        }

        var parent = _provider.GetParentPath(CurrentPath);
        var location = _location with { Path = parent };

        // Coming back up selects the folder we came from, like Explorer.
        return NavigateCoreAsync(location, addToHistory: true, [RowNameOf(CurrentPath)]);
    }

    /// <summary>
    /// The name a folder's row has in its parent's listing, which is what selection matches
    /// on. A drive's row in This PC carries its label; the remembered one is used, so going up
    /// from or back past "Z:\" never waits for the volume (an unreachable network drive: up to
    /// a minute). This PC's listing remembers the same labels as it reads them.
    /// </summary>
    private string RowNameOf(string path)
        => _provider is LocalFileProvider ? LocalFileProvider.DisplayName(path) : _provider!.GetName(path);

    public Task GoBackAsync()
    {
        if (!CanGoBack)
        {
            return Task.CompletedTask;
        }

        var from = _location;
        _historyIndex--;
        return NavigateCoreAsync(_history[_historyIndex], addToHistory: false, SelectionHint(from));
    }

    public Task GoForwardAsync()
    {
        if (!CanGoForward)
        {
            return Task.CompletedTask;
        }

        _historyIndex++;
        return NavigateCoreAsync(_history[_historyIndex], addToHistory: false, []);
    }

    /// <summary>Going back into a parent selects the child folder we came out of.</summary>
    private IReadOnlyCollection<string> SelectionHint(PanelLocation from)
    {
        if (_provider is null || from.AccountId != _history[_historyIndex].AccountId)
        {
            return [];
        }

        var parent = _provider.GetParentPath(from.Path);
        if (parent != _history[_historyIndex].Path)
        {
            return [];
        }

        return [RowNameOf(from.Path)];
    }

    public Task JumpToRootAsync()
    {
        if (!IsLocal)
        {
            return NavigateAsync(_location with { Path = IsCloud ? Account?.EffectiveRootPath ?? "/" : "/" });
        }

        var root = Path.GetPathRoot(CurrentPath);
        return NavigateAsync(PanelLocation.Local(string.IsNullOrEmpty(root) ? string.Empty : root));
    }

    // MARK: - Loading

    /// <param name="select">Names to select once listed; null keeps whatever is selected when the listing arrives.</param>
    private async Task LoadAsync(IReadOnlyCollection<string>? select, bool quiet)
    {
        var generation = ++_loadGeneration;
        _loadCancellation?.Cancel();
        _loadCancellation = new CancellationTokenSource();
        var ct = _loadCancellation.Token;
        var location = _location;
        var provider = _provider;
        _loadedProvider = provider;

        if (provider is null)
        {
            if (!IsCloud || location.AccountId is not { } accountId || Account is not { IsOfflineMode: false } account)
            {
                // Local panels always have a provider; this is an account removed meanwhile.
                NeedsReauthentication = false;
                SignInMayHelp = false;
                Error = IsCloud ? L("Cloud account not connected") : null;
                ClearRows();
                IsLoading = false;
                return;
            }

            // The saved sign-in may only have been unreadable at launch: read it again before
            // giving up (macOS restoreSavedSignIn), so such an account comes back by itself.
            if (!quiet)
            {
                IsLoading = true;
            }

            bool restored;
            _restoringSignIn++;
            try
            {
                restored = await _services.Accounts.RestoreSavedSignInAsync(accountId);
            }
            finally
            {
                _restoringSignIn--;
            }

            if (generation != _loadGeneration)
            {
                return;
            }

            provider = restored ? _services.ProviderFor(location) : null;
            if (provider is null)
            {
                // Nothing saved that works. "Not connected" with only Retry left people stuck:
                // trying again can't conjure up credentials. As a sign-in problem the panel
                // offers the way back for this kind of account instead.
                ClearRows();
                NeedsReauthentication = true;
                Error = account.ProviderType == CloudProviderType.ICloud
                    ? L("iCloud Drive isn't available. Check that this Mac is signed in to iCloud with iCloud Drive turned on.")
                    : L("FileFluss couldn't use the saved sign-in for this account. Reconnect it to see your files again.");
                _services.Accounts.MarkNeedsReauthentication(accountId);
                IsLoading = false;
                return;
            }

            _provider = _loadedProvider = provider;
            OnPropertyChanged(nameof(Provider));
        }

        if (!quiet)
        {
            IsLoading = true;
        }

        try
        {
            // Started on the thread pool: a provider's synchronous first steps (reading its
            // credentials, a token refresh, an SSH handshake) must not run on the UI thread.
            var items = await Task.Run(() => provider.ListDirectoryAsync(location.Path, ct), ct);
            if (generation != _loadGeneration)
            {
                return;
            }

            // Rows are made and sorted on the thread pool: a 30,000-item folder costs the UI
            // thread only the swap. Unchanged items keep their row (icon, thumbnail, folder size).
            var hide = _services.Settings.HideFileExtensions;
            var local = provider.IsLocal;

            // Only a real account has previews to fetch: local folders get the shell's own
            // thumbnails, and archives and the offline index have nothing to fetch from.
            var previewSource = provider as Core.Providers.CloudProvider;
            var previous = _allRows;
            var field = _sortField;
            var culture = System.Globalization.CultureInfo.CurrentCulture;
            var (rows, sorted, folderCount) = await Task.Run(() =>
            {
                var built = BuildRows(items, previous, local, hide, previewSource);
                var (ordered, folders) = SortRows(built, field, culture);
                return (built, ordered, folders);
            }, ct);
            if (generation != _loadGeneration)
            {
                return;
            }

            // Read before the rows are swapped: the list clears its selection when they are.
            select ??= _selection.Select(r => r.Name).ToList();
            _viewGeneration++;
            _allRows = rows;
            (_sortedRows, _sortedField, _sortedFolderCount) = (sorted, field, folderCount);
            Error = null;
            NeedsReauthentication = false;
            SignInMayHelp = false;

            // A listing that works proves the sign-in does (macOS 1.6 markSignInWorks): the
            // sidebar's dot turns green again without a trip through Sign In.
            if (location.AccountId is { } signedIn && !provider.IsLocal && provider is not Core.Search.OfflineIndexProvider)
            {
                _services.Accounts.MarkSignInWorks(signedIn);
            }

            UpdateVaultState(location, provider, items);
            IsRefreshLoad = _listedLocation == location;
            ApplyView();
            ItemsListed?.Invoke(this, items);
            if (_lockedVaultPath is { } lockedVault && location.AccountId is { } vaultAccount)
            {
                _ = TryStoredVaultPasswordAsync(vaultAccount, lockedVault, generation);
            }
            Loaded?.Invoke(this, select);

            // After the rows, never with them: a listing must not wait for its tags.
            _ = LoadTagsAsync(provider, rows, generation);
            RecognizeVaultsAsync(rows, generation).Forget("recognising vaults");

            // An upload, delete or new folder changed what this folder holds, and the free
            // space or quota with it: macOS re-probes when the item count changes.
            if (_listedLocation == location && previous.Count != _allRows.Count)
            {
                if (location.AccountId is { } changed)
                {
                    _services.Accounts.InvalidateQuota(changed);
                }

                _ = UpdateQuotaAsync();
            }

            _listedLocation = location;
        }
        catch (OperationCanceledException)
        {
        }
        catch (Exception e)
        {
            if (generation != _loadGeneration)
            {
                return;
            }

            // The local folder on screen was deleted (or moved) outside FileFluss, noticed by
            // the folder watch: go up to the nearest folder that still exists, as Explorer does,
            // rather than leave "Item not found" in its place. Only for a refresh the panel did
            // by itself — a path the user typed or a Retry still says what's wrong.
            if (quiet && location.IsLocal && e is CloudProviderException { Kind: CloudErrorKind.NotFound }
                && await NearestExistingFolderAsync(location.Path) is { } ancestor
                && generation == _loadGeneration && _location == location)
            {
                SupportLogger.Shared.Log($"{location.Path} is gone; showing {ancestor}", "Panel", LogLevel.Notice);
                await NavigateCoreAsync(PanelLocation.Local(ancestor), addToHistory: true, []);
                return;
            }

            if (generation != _loadGeneration)
            {
                return;
            }

            SupportLogger.Shared.Log($"Listing {location.Path} failed: {e.Message}", "Panel", LogLevel.Error);
            ClearRows();
            Error = e.Message;
            SignInMayHelp = location.AccountId is not null && e is CloudProviderException { MayBeSignInProblem: true };
            if (e is CloudProviderException { NeedsReauthentication: true } && location.AccountId is { } id)
            {
                NeedsReauthentication = true;
                _services.Accounts.MarkNeedsReauthentication(id);
            }
        }
        finally
        {
            if (generation == _loadGeneration)
            {
                IsLoading = false;
            }
        }
    }

    /// <summary>
    /// The closest parent of <paramref name="path"/> that exists, or null (a drive or share that
    /// has gone altogether). Asks the disk, so on the thread pool: a dropped share answers slowly.
    /// </summary>
    internal static Task<string?> NearestExistingFolderAsync(string path) => Task.Run(() =>
    {
        try
        {
            for (var folder = Path.GetDirectoryName(Path.TrimEndingDirectorySeparator(path)); folder is not null; folder = Path.GetDirectoryName(folder))
            {
                if (Directory.Exists(folder))
                {
                    return folder;
                }
            }
        }
        catch (Exception e) when (e is ArgumentException or IOException or UnauthorizedAccessException)
        {
        }

        return null;
    });

    // MARK: - Tags

    /// <summary>Whose tags this panel shows, or null where there are none to show (inside an archive, an unplugged drive).</summary>
    public Core.Services.TagScope? TagScope => IsReadOnlyLocation ? null : Core.Services.TagScope.For(_provider);

    private bool IsReadOnlyLocation => _location.IsArchive || _location.IsOfflineDrive;

    /// <summary>
    /// Looks up the tags of the rows on screen and hands each row its own. Rows a refresh
    /// kept still show what they had, so nothing flickers while this runs.
    /// </summary>
    private async Task LoadTagsAsync(FileProvider provider, IReadOnlyList<FileRowViewModel> rows, int generation)
    {
        try
        {
            if (IsReadOnlyLocation || Core.Services.TagScope.For(provider) is not { } scope)
            {
                foreach (var row in rows)
                {
                    row.Tags = FileTags.None;
                }

                return;
            }

            var store = _services.Tags;
            var folder = _location.Path;
            var (found, toSend) = await Task.Run(async () =>
            {
                var items = rows.Select(r => r.Item).ToList();
                var record = store.ResolveDetailed(scope, items);
                var tags = new Dictionary<string, IReadOnlyList<FileTag>>(
                    record.Tags, scope.CaseSensitivePaths ? StringComparer.Ordinal : StringComparer.OrdinalIgnoreCase);
                var pending = new List<(string Path, IReadOnlyList<FileTag> Tags)>();

                // A service with labels of its own is asked for them, and the two sides are
                // brought into step (see NativeTagSync). If it can't be asked, FileFluss's
                // record is shown as it is.
                var support = provider.NativeTagSupport;
                if (support != Core.Services.NativeTagSupport.None)
                {
                    try
                    {
                        var native = await provider.NativeTagsAsync(folder).ConfigureAwait(false);
                        foreach (var item in items)
                        {
                            if (!item.IsModifiable)
                            {
                                continue;
                            }

                            var stored = tags.TryGetValue(item.Path, out var known) ? known : FileTags.None;
                            var outcome = Core.Services.NativeTagSync.Reconcile(
                                stored,
                                native.TryGetValue(item.Path, out var labels) ? labels : FileTags.None,
                                support,
                                record.NewlySeen.Contains(item.Path),
                                FileTags.Standard);
                            if (!outcome.Tags.SameAs(stored))
                            {
                                store.SetTags(scope, item.Path, outcome.Tags, item.Id);
                                tags[item.Path] = outcome.Tags;
                            }

                            if (outcome.Push is { } push)
                            {
                                pending.Add((item.Path, push));
                            }
                        }
                    }
                    catch (Exception e) when (e is not OperationCanceledException)
                    {
                        SupportLogger.Shared.Log($"Labels of {folder} could not be read: {e.Message}", "Tags", LogLevel.Error);
                    }
                }

                return (tags, pending);
            });

            if (generation == _loadGeneration)
            {
                foreach (var row in rows)
                {
                    row.Tags = found.TryGetValue(row.Path, out var tags) ? tags : FileTags.None;
                }
            }

            // What a transfer brought and the service hasn't been told. Sent even if the panel
            // has moved on: next time the item is listed it would no longer count as just written.
            if (toSend.Count > 0)
            {
                await Task.Run(async () =>
                {
                    foreach (var (path, tags) in toSend)
                    {
                        try
                        {
                            await provider.SetNativeTagsAsync(path, tags).ConfigureAwait(false);
                        }
                        catch (Exception e)
                        {
                            SupportLogger.Shared.Log($"Labels of {path} could not be written: {e.Message}", "Tags", LogLevel.Error);
                        }
                    }
                });
            }
        }
        catch (Exception e)
        {
            SupportLogger.Shared.Log($"Tags for {_location.Path} could not be read: {e.Message}", "Tags", LogLevel.Error);
        }
    }

    /// <summary>Reads the tags of the folder on screen again, after they were changed from the other panel.</summary>
    public void ReloadTags()
    {
        if (_loadedProvider is { } provider)
        {
            _ = LoadTagsAsync(provider, _allRows, _loadGeneration);
        }
    }

    /// <summary>
    /// Adds or removes a tag on the given rows. The dots change at once; the record is written
    /// behind them, and so are the service's own labels where it has any. Returns the item
    /// whose labels the service refused and why, or null when all went well.
    /// </summary>
    public async Task<(string Name, string Message)?> ChangeTagsAsync(IReadOnlyList<FileRowViewModel> rows, TagChange change)
    {
        if (TagScope is not { } scope)
        {
            return null;
        }

        var store = _services.Tags;
        var changed = new List<(string Path, string Name, IReadOnlyList<FileTag> Tags)>();
        foreach (var row in rows)
        {
            if (!row.Item.IsModifiable)
            {
                continue;
            }

            var updated = change.Apply(row.Tags);
            row.Tags = updated;
            store.SetTags(scope, row.Path, updated, row.Item.Id);
            changed.Add((row.Path, row.Name, updated));
        }

        if (_provider is not { } provider || provider.NativeTagSupport == Core.Services.NativeTagSupport.None)
        {
            return null;
        }

        var support = provider.NativeTagSupport;
        var failure = await Task.Run(async () =>
        {
            (string Name, string Message)? first = null;
            foreach (var (path, name, tags) in changed)
            {
                try
                {
                    await provider.SetNativeTagsAsync(path, Core.Services.NativeTagSync.NativeForm(tags, support)).ConfigureAwait(false);
                }
                catch (Exception e)
                {
                    first ??= (name, e.Message);
                }
            }

            return first;
        });

        if (failure is not null)
        {
            // What the service has is what counts; show that again.
            ReloadTags();
        }

        return failure;
    }

    /// <summary>Every successful listing, so the search index can learn from browsing.</summary>
    public event EventHandler<IReadOnlyList<CloudFileItem>>? ItemsListed;

    /// <summary>A folder's size became known ("Calculate Folder Size"): a list sorted by size moves it into place.</summary>
    public void OnFolderSizeKnown()
    {
        if (_sortField == SortField.Size)
        {
            _sortedField = null;
            ApplyView();
        }
    }

    private void ClearRows()
    {
        _viewGeneration++;
        _allRows = [];
        (_sortedRows, _sortedField, _sortedFolderCount) = ([], _sortField, 0);
        Rows = [];
    }

    /// <summary>
    /// Shows <see cref="_allRows"/> as the view options say. Only a different sort column
    /// sorts again (off the UI thread for big folders); the direction, hidden files and the
    /// quick filter work on the sorted order in one pass.
    /// </summary>
    private void ApplyView()
    {
        if (_sortedField == _sortField)
        {
            Rows = VisibleRows();
            return;
        }

        var generation = ++_viewGeneration;
        var rows = _allRows;
        var field = _sortField;
        var culture = System.Globalization.CultureInfo.CurrentCulture;
        if (rows.Count < SortOffThreadThreshold)
        {
            Apply(SortRows(rows, field, culture));
            return;
        }

        _ = SortInBackgroundAsync();

        async Task SortInBackgroundAsync()
        {
            try
            {
                var sorted = await Task.Run(() => SortRows(rows, field, culture));
                if (generation == _viewGeneration && ReferenceEquals(rows, _allRows))
                {
                    Apply(sorted);
                }
            }
            catch (Exception e)
            {
                SupportLogger.Shared.Log($"Sorting failed: {e.Message}", "Panel", LogLevel.Error);
            }
        }

        void Apply((List<FileRowViewModel> Rows, int FolderCount) sorted)
        {
            (_sortedRows, _sortedField, _sortedFolderCount) = (sorted.Rows, field, sorted.FolderCount);
            Rows = VisibleRows();
        }
    }

    /// <summary>The sorted rows in the chosen direction (folders stay first), without hidden or filtered-out ones.</summary>
    private List<FileRowViewModel> VisibleRows()
    {
        var hideHidden = !_showHiddenFiles;
        var isCloud = IsCloud;
        var needle = string.IsNullOrWhiteSpace(_filterText) ? null : _filterText.Trim();
        var sorted = _sortedRows;
        var visible = new List<FileRowViewModel>(sorted.Count);

        void Add(FileRowViewModel row)
        {
            if (hideHidden && (row.Item.IsHidden || (isCloud && CloudFileItem.IsDotHidden(row.Name))))
            {
                return;
            }

            if (needle is not null && !row.Name.Contains(needle, StringComparison.CurrentCultureIgnoreCase))
            {
                return;
            }

            visible.Add(row);
        }

        if (_sortAscending)
        {
            foreach (var row in sorted)
            {
                Add(row);
            }
        }
        else
        {
            // Descending reverses folders and files separately: folders first, as in Explorer.
            for (var i = _sortedFolderCount - 1; i >= 0; i--)
            {
                Add(sorted[i]);
            }

            for (var i = sorted.Count - 1; i >= _sortedFolderCount; i--)
            {
                Add(sorted[i]);
            }
        }

        return visible;
    }

    /// <summary>The listing as rows, keeping the row of every item that did not change (thread-safe: no UI state is touched).</summary>
    internal static List<FileRowViewModel> BuildRows(IReadOnlyList<CloudFileItem> items, IReadOnlyList<FileRowViewModel> previous, bool isLocal, bool hideExtension, Core.Providers.CloudProvider? previewSource = null)
    {
        var byName = new Dictionary<string, FileRowViewModel>(previous.Count, StringComparer.Ordinal);
        foreach (var row in previous)
        {
            byName.TryAdd(row.Name, row);
        }

        var rows = new List<FileRowViewModel>(items.Count);
        foreach (var item in items)
        {
            if (byName.TryGetValue(item.Name, out var old) && old.CanReuseFor(item, isLocal, hideExtension, previewSource))
            {
                rows.Add(old);
            }
            else
            {
                rows.Add(new FileRowViewModel(item, isLocal, hideExtension, previewSource) { FolderSize = old?.FolderSize });
            }
        }

        return rows;
    }

    /// <summary>
    /// <paramref name="rows"/> in ascending order of <paramref name="field"/>, folders first
    /// (Explorer's rule), ties broken by name; and how many folders lead. Thread-safe.
    /// </summary>
    internal static (List<FileRowViewModel> Rows, int FolderCount) SortRows(IReadOnlyList<FileRowViewModel> rows, SortField field, System.Globalization.CultureInfo culture)
    {
        var names = NaturalStringComparer.Instance;
        var kinds = culture.CompareInfo;
        Comparison<FileRowViewModel> byField = field switch
        {
            SortField.Date => (a, b) => a.Item.ModificationDate.CompareTo(b.Item.ModificationDate),
            SortField.DateCreated => (a, b) => a.Item.CreationDate.CompareTo(b.Item.CreationDate),
            SortField.Size => (a, b) => a.SortSize.CompareTo(b.SortSize),
            SortField.Kind => (a, b) => kinds.Compare(a.TypeText, b.TypeText, System.Globalization.CompareOptions.IgnoreCase),
            _ => (a, b) => names.Compare(a.Name, b.Name),
        };

        var list = rows.ToList();
        list.Sort((a, b) =>
        {
            if (a.IsDirectory != b.IsDirectory)
            {
                return a.IsDirectory ? -1 : 1;
            }

            var result = byField(a, b);
            return result == 0 && field != SortField.Name ? names.Compare(a.Name, b.Name) : result;
        });
        return (list, list.Count(r => r.IsDirectory));
    }

    /// <summary>
    /// The storage part of the status bar: the account's quota (macOS <c>CloudQuotaFormatter</c>)
    /// or the local volume's "X free of Y" (<c>LocalVolumeFormatter</c>).
    /// </summary>
    private async Task UpdateQuotaAsync()
    {
        var location = _location;
        PanelUsage? usage = null;
        try
        {
            if (IsOffline || location.IsOfflineDrive)
            {
                // Nothing to ask: the source is not reachable, and that is the point.
            }
            else if (location.AccountId is { } id)
            {
                var quota = await _services.Accounts.QuotaAsync(id);
                if (quota is not null)
                {
                    var name = Account?.DisplayName ?? string.Empty;
                    usage = new PanelUsage(CloudQuotaFormatter.Summary(quota, name), CloudQuotaFormatter.Short(quota), CloudQuotaFormatter.Fraction(quota), name);
                }
            }
            else if (location.IsLocal && location.Path.Length > 0)
            {
                var capacity = await Task.Run(() => VolumeCapacity(location.Path));
                if (capacity is { } volume)
                {
                    var text = LocalVolumeFormatter.Summary(volume.Free, volume.Total);
                    usage = new PanelUsage(text, text, volume.Total > 0 ? Math.Clamp(1 - ((double)volume.Free / volume.Total), 0, 1) : null, null);
                }
            }
        }
        catch (Exception e)
        {
            SupportLogger.Shared.Log($"Storage summary failed: {e.Message}", "Panel");
        }

        if (location == _location)
        {
            Usage = usage;
        }
    }

    /// <summary>Free and total bytes of the volume holding <paramref name="path"/>, or null (UNC shares, unready drives).</summary>
    private static (long Free, long Total)? VolumeCapacity(string path)
    {
        try
        {
            var root = Path.GetPathRoot(Path.GetFullPath(path));
            if (string.IsNullOrEmpty(root) || root.StartsWith(@"\\", StringComparison.Ordinal))
            {
                return null;
            }

            var drive = new DriveInfo(root);
            return drive.IsReady && drive.TotalSize > 0 ? (drive.AvailableFreeSpace, drive.TotalSize) : null;
        }
        catch (Exception e) when (e is ArgumentException or IOException or UnauthorizedAccessException)
        {
            return null;
        }
    }

    // MARK: - Live updates of local folders

    /// <summary>
    /// Watches the local folder on screen. The watcher is set up on the thread pool — on a
    /// network share or a sleeping disk, opening the folder can take seconds.
    /// </summary>
    private void Watch()
    {
        var generation = ++_watchGeneration;
        if (_watcher is { } previous)
        {
            // Closing a watch on an unreachable share can wait for the server too.
            _ = Task.Run(previous.Dispose);
        }

        _watcher = null;
        if (!IsLocal || CurrentPath.Length == 0)
        {
            return;
        }

        var path = CurrentPath;
        _ = WatchAsync();

        async Task WatchAsync()
        {
            var watcher = await Task.Run(() => CreateWatcher(path));
            if (generation == _watchGeneration)
            {
                _watcher = watcher;
            }
            else
            {
                watcher?.Dispose();
            }
        }
    }

    private FileSystemWatcher? CreateWatcher(string path)
    {
        try
        {
            if (!Directory.Exists(path))
            {
                return null;
            }

            var watcher = new FileSystemWatcher(path)
            {
                IncludeSubdirectories = false,
                NotifyFilter = NotifyFilters.FileName | NotifyFilters.DirectoryName | NotifyFilters.Size | NotifyFilters.LastWrite | NotifyFilters.Attributes,
            };
            FileSystemEventHandler changed = (_, _) => OnWatcherEvent();
            watcher.Created += changed;
            watcher.Deleted += changed;
            watcher.Changed += changed;
            watcher.Renamed += (_, _) => OnWatcherEvent();

            // Too many changes at once (its buffer overflowed), or the folder itself went away
            // or its share dropped: the watcher has missed changes or stopped. List again, and
            // watch afresh — a folder that is gone then shows why instead of going stale.
            watcher.Error += (_, e) =>
            {
                SupportLogger.Shared.Log($"Folder watch interrupted: {e.GetException().Message}", "Panel", LogLevel.Notice);
                Application.Current?.Dispatcher.BeginInvoke(() =>
                {
                    if (ReferenceEquals(_watcher, watcher))
                    {
                        Watch();
                        _ = RefreshAsync(quiet: true);
                    }
                }, DispatcherPriority.Background);
            };
            watcher.EnableRaisingEvents = true;
            return watcher;
        }
        catch (Exception e) when (e is IOException or ArgumentException or UnauthorizedAccessException)
        {
            return null;
        }
    }

    /// <summary>
    /// A copy into the folder raises thousands of events: only one hop to the UI thread is in
    /// flight at a time, however many arrive meanwhile.
    /// </summary>
    private void OnWatcherEvent()
    {
        if (Interlocked.Exchange(ref _watchSignalled, 1) == 0)
        {
            Application.Current?.Dispatcher.BeginInvoke(OnFolderChanged, DispatcherPriority.Background);
        }
    }

    /// <summary>
    /// Re-lists once the folder has been quiet for a moment — and, while it keeps changing,
    /// at least every <see cref="MaxWatchDelayMs"/>, so a long copy shows its progress.
    /// </summary>
    private void OnFolderChanged()
    {
        Volatile.Write(ref _watchSignalled, 0);
        var now = Environment.TickCount64;
        if (!_watchDebounce.IsEnabled)
        {
            _watchBurstStart = now;
        }

        _watchDebounce.Stop();
        if (now - _watchBurstStart >= MaxWatchDelayMs)
        {
            _watchBurstStart = now;
            _ = RefreshAsync(quiet: true);
            return;
        }

        _watchDebounce.Start();
    }

    // MARK: - Breadcrumbs

    private List<BreadcrumbSegment> BuildBreadcrumbs()
    {
        // Inside an archive: the folder it sits in, then the archive, then the folders in it —
        // so every crumb is somewhere the panel can go.
        var segments = CrumbsFor(_location.ArchiveContainer ?? _location);
        if (_location.IsArchive)
        {
            segments.Add((_location.ArchiveName, _location with { Path = "/" }));
            var accumulated = "/";
            foreach (var part in Core.IO.CloudPath.Components(CurrentPath))
            {
                accumulated = Core.IO.CloudPath.Combine(accumulated, part);
                segments.Add((part, _location with { Path = accumulated }));
            }
        }

        return segments.Select((s, i) => new BreadcrumbSegment(s.Title, s.Location, i == segments.Count - 1)).ToList();
    }

    private List<(string Title, PanelLocation Location)> CrumbsFor(PanelLocation location)
    {
        var segments = new List<(string Title, PanelLocation Location)>();
        if (location.IsOfflineDrive)
        {
            var root = location with { Path = "/" };
            segments.Add((OfflineDriveName, root));
            var accumulated = "/";
            foreach (var part in Core.IO.CloudPath.Components(location.Path))
            {
                accumulated = Core.IO.CloudPath.Combine(accumulated, part);
                segments.Add((part, location with { Path = accumulated }));
            }
        }
        else if (location.IsCloud)
        {
            var account = _services.Accounts.Find(location.AccountId!.Value);
            var root = account?.EffectiveRootPath ?? "/";
            segments.Add((account?.DisplayName ?? L("Cloud"), location with { Path = root }));
            var path = location.Path;
            if (Core.IO.CloudPath.IsWithin(path, root) && Core.IO.CloudPath.Normalize(path) != Core.IO.CloudPath.Normalize(root))
            {
                var relative = Core.IO.CloudPath.Normalize(path)[Core.IO.CloudPath.Normalize(root).TrimEnd('/').Length..];
                var accumulated = Core.IO.CloudPath.Normalize(root);
                foreach (var part in relative.Split('/', StringSplitOptions.RemoveEmptyEntries))
                {
                    accumulated = Core.IO.CloudPath.Combine(accumulated, part);
                    segments.Add((part, location with { Path = accumulated }));
                }
            }
            else if (Core.IO.CloudPath.Normalize(path) != Core.IO.CloudPath.Normalize(root))
            {
                var accumulated = "/";
                foreach (var part in Core.IO.CloudPath.Components(path))
                {
                    accumulated = Core.IO.CloudPath.Combine(accumulated, part);
                    segments.Add((part, location with { Path = accumulated }));
                }
            }
        }
        else
        {
            segments.Add((L("This PC"), PanelLocation.Local(string.Empty)));
            var path = location.Path;
            if (path.Length > 0)
            {
                var chain = new List<string>();
                for (var current = path; !string.IsNullOrEmpty(current); current = Path.GetDirectoryName(Path.TrimEndingDirectorySeparator(current)) ?? string.Empty)
                {
                    chain.Add(current);
                    if (Path.GetPathRoot(current) == current)
                    {
                        break;
                    }
                }

                chain.Reverse();
                foreach (var folder in chain)
                {
                    segments.Add((LocalFileProvider.DisplayName(folder), PanelLocation.Local(folder)));
                }
            }
        }

        return segments;
    }

    // MARK: - Helpers for commands

    public FileRowViewModel? RowNamed(string name) => _allRows.FirstOrDefault(r => string.Equals(r.Name, name, StringComparison.OrdinalIgnoreCase));

    /// <summary>
    /// Retry, and Try Again beside the way back: the provider as it is now, then the folder
    /// listed again — reading the saved sign-in afresh when the account has none, since it may
    /// only have been unreadable for a moment.
    /// </summary>
    public async Task RetryAsync()
    {
        _provider = _services.ProviderFor(_location);
        OnPropertyChanged(nameof(Provider));
        await LoadAsync(null, quiet: false);
    }

    /// <summary>A removed or disconnected account: the provider is gone, refresh the error state.</summary>
    public void ProviderInvalidated()
    {
        _provider = _services.ProviderFor(_location);
        OnPropertyChanged(nameof(Provider));
    }

    public void NotifyLanguageChanged()
    {
        foreach (var row in _allRows)
        {
            row.OnLanguageChanged();
        }

        if (_sortField == SortField.Kind)
        {
            // Type names are in the new language now, and may order differently.
            _sortedField = null;
            ApplyView();
        }

        OnAllPropertiesChanged();
    }
}
