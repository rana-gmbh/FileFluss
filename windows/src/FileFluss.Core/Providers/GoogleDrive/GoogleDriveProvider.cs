// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Collections.Concurrent;
using System.Net;
using System.Text;
using FileFluss.Core.Diagnostics;
using FileFluss.Core.IO;
using FileFluss.Core.Models;
using FileFluss.Core.Net;
using FileFluss.Core.Security;

namespace FileFluss.Core.Providers.GoogleDrive;

/// <summary>
/// Persisted credentials of a full-access Google Drive account (macOS <c>GoogleDriveCredentials</c>).
/// <paramref name="ClientId"/> and <paramref name="ClientSecret"/> are the user's own OAuth client,
/// or null for FileFluss's: a refresh token only works with the client that issued it. Optional,
/// so credentials saved before they existed still load.
/// </summary>
internal sealed record GoogleDriveCredentials(
    string AccessToken,
    string RefreshToken,
    DateTimeOffset ExpiresAt,
    string UserEmail,
    string DisplayName,
    string? ClientId = null,
    string? ClientSecret = null)
{
    /// <summary>Secrets masked: see <see cref="SecretRecordPrinter"/>.</summary>
    private bool PrintMembers(StringBuilder builder) => SecretRecordPrinter.Print(
        builder,
        (nameof(AccessToken), SecretRecordPrinter.Secret(AccessToken)),
        (nameof(RefreshToken), SecretRecordPrinter.Secret(RefreshToken)),
        (nameof(ExpiresAt), ExpiresAt),
        (nameof(UserEmail), UserEmail),
        (nameof(DisplayName), DisplayName),
        (nameof(ClientId), ClientId),
        (nameof(ClientSecret), SecretRecordPrinter.Secret(ClientSecret)));
}

/// <summary>
/// "Google Drive" — full <c>drive</c> scope (Project A, see <see cref="GoogleOAuthClient"/>).
///
/// <para>Drive addresses items by id, not path, so paths are resolved by walking the tree
/// one name query per component and cached (path → id, mimeType, shared-drive id). Drive
/// allows duplicate names in one folder; the first match wins, as on macOS.</para>
///
/// <para>The user's shared drives appear under a synthetic top-level <c>/Shared drives</c>
/// folder, mirroring Drive's own web UI; My Drive stays at the root so existing
/// <c>/Foo</c> paths (favourites, sync rules) keep resolving.</para>
/// </summary>
[CloudProvider(CloudProviderType.GoogleDrive)]
public sealed class GoogleDriveProvider : CloudProvider
{
    /// <summary>Name of the synthetic container that groups the user's shared drives.</summary>
    internal const string SharedDrivesFolderName = "Shared drives";

    /// <summary>Id of that container. Never sent to the API — operations on virtual nodes are refused first.</summary>
    internal const string SharedDrivesSentinelId = "filefluss-shared-drives-root";

    /// <summary>The form's mode that signs in with the user's own Google OAuth client.</summary>
    internal const string OwnClientMode = "ownClient";

    /// <summary>
    /// The form's browser-only mode: FileFluss's client for a new account, the client the
    /// account already uses for an existing one.
    /// </summary>
    internal const string BrowserMode = "browser";

    internal const string ClientIdKey = "clientId";
    internal const string ClientSecretKey = "clientSecret";

    private const string LogCategory = "googleDrive";
    private const string SharedDrivesPath = "/" + SharedDrivesFolderName;

    /// <summary>
    /// Workspace documents have no bytes of their own; they are exported on download and the
    /// local file gets the matching extension ("Report" → "Report.docx").
    /// </summary>
    private static readonly Dictionary<string, (string MimeType, string Extension)> ExportFormats = new(StringComparer.Ordinal)
    {
        ["application/vnd.google-apps.document"] = ("application/vnd.openxmlformats-officedocument.wordprocessingml.document", "docx"),
        ["application/vnd.google-apps.spreadsheet"] = ("application/vnd.openxmlformats-officedocument.spreadsheetml.sheet", "xlsx"),
        ["application/vnd.google-apps.presentation"] = ("application/vnd.openxmlformats-officedocument.presentationml.presentation", "pptx"),
        ["application/vnd.google-apps.drawing"] = ("application/pdf", "pdf"),
    };

    private static readonly Dictionary<string, string> ExportExtensions = ExportFormats.ToDictionary(e => e.Key, e => e.Value.Extension, StringComparer.Ordinal);

    private static readonly CachedFile RootEntry = new("root", GoogleDriveApi.FolderMimeType);

    private readonly HttpClient _http;

    /// <summary>
    /// Path → (id, mimeType, shared-drive id). Not pruned against listings
    /// (<c>RetainPathChildren</c>) on purpose: a listing right after an upload can miss the
    /// new file through Drive's index lag, and dropping its id here would make the next
    /// replace POST a duplicate instead of PATCHing it.
    /// </summary>
    private readonly ConcurrentDictionary<string, CachedFile> _pathCache = new(StringComparer.Ordinal);

    /// <summary>Folder ids CreateDirectoryAsync created or confirmed live this session, so a cached folder is checked against Drive once, not per upload.</summary>
    private readonly ConcurrentDictionary<string, byte> _confirmedFolderIds = new(StringComparer.Ordinal);

    /// <summary>The user's shared drives. Rarely change: the root listing reuses this, the "Shared drives" listing refreshes it.</summary>
    private volatile IReadOnlyList<SharedDrive>? _sharedDrives;

    private volatile GoogleTokenSession? _session;

    public GoogleDriveProvider(Guid accountId, ICredentialStore credentials)
        : this(accountId, credentials, null)
    {
    }

    internal GoogleDriveProvider(Guid accountId, ICredentialStore credentials, HttpMessageHandler? handler)
        : base(accountId, credentials)
    {
        _http = handler is null ? CloudHttp.Create() : new HttpClient(handler, disposeHandler: false) { Timeout = Timeout.InfiniteTimeSpan };
        _pathCache["/"] = RootEntry;
        if (Credentials.Load<GoogleDriveCredentials>(CredentialKey) is { } stored)
        {
            _session = CreateSession(stored);
        }
    }

    public override CloudProviderType ProviderType => CloudProviderType.GoogleDrive;

    protected override string CredentialKeyPrefix => "googledrive";

    public override bool IsAuthenticated => _session is not null;

    /// <summary>Test seam: the browser round trip. Defaults to the loopback listener.</summary>
    internal OAuthRunner Authenticator { get; set; } = (url, ct) => OAuthLoopback.AuthenticateAsync(url, ct);

    /// <summary>Test seam: base delay of the upload 404 retry and the new-folder poll.</summary>
    internal TimeSpan RetryDelay { get; set; } = TimeSpan.FromMilliseconds(500);

    /// <summary>Test seam: the wait before a resumable-upload chunk is sent again.</summary>
    internal Func<TimeSpan, CancellationToken, Task> Delay { get; set; } = Task.Delay;

    internal TimeSpan FolderPollDelay { get; set; } = TimeSpan.FromMilliseconds(400);

    // MARK: - Connecting

    /// <summary>
    /// Add, or no sign-in saved: the user's own Google OAuth client, with the steps to get one,
    /// or FileFluss's, with the notice that it is at Google's 100-user cap. Edit: sign in again
    /// with the client the account uses (what a panel's Sign In Again runs), or switch it to an
    /// own client. As on macOS (<c>GoogleDriveClientChoice</c>).
    /// </summary>
    public override ConnectSpec ConnectSpec
    {
        get
        {
            var ownClient = new ConnectMode(OwnClientMode, "Own Google Client", OwnClientFields()) { OpensBrowser = true };
            if (_session is not { } session)
            {
                var fileFluss = new ConnectMode(BrowserMode, "FileFluss Client",
                [
                    ConnectField.Info("Click Connect to sign in with your Google account. Your browser will open for authentication."),
                    ConnectField.Warning("FileFluss's own Google client has reached Google's limit of 100 users. It only works for Google accounts that were connected with it before."),
                ]) { OpensBrowser = true };
                return new ConnectSpec([ownClient, fileFluss]);
            }

            List<ConnectField> again =
            [
                ConnectField.Info("Click Re-authorize to sign in again. Your browser will open and the existing token is replaced once you complete the flow."),
                ConnectField.Info(session.Client.IsOwn ? "Signs in with your own Google client." : "Signs in with FileFluss's Google client."),
            ];
            if (session.Client.IsOwn)
            {
                // The usual reason an own client stops working.
                again.Add(ConnectField.Info("If Google ends the sign-in every 7 days, your Google Cloud project is still in Testing. Publish it under Audience so its status is In production."));
                again.Add(ConnectField.Link("Open Audience in Google Cloud Console", GoogleOAuthClient.AudienceUrl));
            }

            return new ConnectSpec([new ConnectMode(BrowserMode, "Sign In Again", again) { OpensBrowser = true }, ownClient]);
        }
    }

    private static ConnectField[] OwnClientFields()
    {
        List<ConnectField> fields =
        [
            ConnectField.Info("Full access to your whole Drive needs your own Google OAuth client. It's free, takes about five minutes to set up, and has no user limit."),
            new(ClientIdKey, ConnectFieldKind.Text, "Client ID") { Help = "A Client ID ends in .apps.googleusercontent.com." },
            new(ClientSecretKey, ConnectFieldKind.Password, "Client Secret"),
            ConnectField.Info("How do I get a Client ID and Secret?"),
        ];
        fields.AddRange(GoogleOAuthClient.SetupSteps.Select(step => ConnectField.Link(step.Caption, step.Url)));
        fields.Add(ConnectField.Info("When you sign in, Google warns that it hasn't verified the app. That's expected for your own client: choose Advanced and continue to your app."));
        return [.. fields];
    }

    /// <summary>
    /// The own client's ID and secret, for the Edit form and for a new account to reuse. The
    /// secret is an exception to "never secrets" on purpose: Google doesn't treat a Desktop
    /// client's secret as confidential (PKCE protects the exchange; FileFluss's own is in its
    /// source), and the macOS form fills it in as well.
    /// </summary>
    public override IReadOnlyDictionary<string, string> GetEditableConnectValues()
        => _session?.Client is { IsOwn: true } client
            ? new Dictionary<string, string> { [ClientIdKey] = client.ClientId, [ClientSecretKey] = client.ClientSecret }
            : new Dictionary<string, string>();

    public override IReadOnlyList<string> ReusableConnectValueKeys => [ClientIdKey, ClientSecretKey];

    /// <summary>The client this sign-in uses: the one typed in, else the account's own, else FileFluss's.</summary>
    private GoogleOAuthClient ClientFor(ConnectValues values)
    {
        if (values.Mode != OwnClientMode)
        {
            return _session?.Client ?? GoogleOAuthClient.FullDrive;
        }

        var clientId = values.GetTrimmed(ClientIdKey);
        var clientSecret = values.GetTrimmed(ClientSecretKey);
        if (!GoogleOAuthClient.LooksLikeClientId(clientId))
        {
            throw CloudProviderException.CommandFailed(Localization.L("A Client ID ends in .apps.googleusercontent.com."));
        }

        if (clientSecret.Length == 0)
        {
            throw CloudProviderException.InvalidCredentials();
        }

        return GoogleOAuthClient.Own(clientId, clientSecret);
    }

    public override async Task<ConnectResult> ConnectAsync(ConnectValues values, IConnectPrompt prompt, CancellationToken cancellationToken = default)
    {
        var client = ClientFor(values);
        prompt.ShowStatus(Localization.L("Waiting for sign-in in browser…"));
        try
        {
            var signIn = await client.SignInAsync(_http, Authenticator, cancellationToken).ConfigureAwait(false);
            var credentials = new GoogleDriveCredentials(
                signIn.Token.AccessToken,
                signIn.Token.RefreshToken,
                signIn.Token.ExpiresAt,
                signIn.UserEmail,
                signIn.DisplayName,
                client.IsOwn ? client.ClientId : null,
                client.IsOwn ? client.ClientSecret : null);

            // Only now, with a working token in hand, replace what was stored. The session is
            // swapped first so a refresh still in flight on the old one can't overwrite it.
            _session = CreateSession(credentials);
            ResetCaches();
            Credentials.Save(CredentialKey, credentials);
            SupportLogger.Shared.Log(client.IsOwn ? "Signed in to Google Drive with an own OAuth client" : "Signed in to Google Drive", LogCategory);
            return new ConnectResult(credentials.DisplayName);
        }
        finally
        {
            prompt.ShowStatus(null);
        }
    }

    public override Task DisconnectAsync()
    {
        _session = null;
        ResetCaches();
        return base.DisconnectAsync();
    }

    private GoogleTokenSession CreateSession(GoogleDriveCredentials stored)
        => new(
            _http,
            stored is { ClientId: { Length: > 0 } clientId, ClientSecret: { } clientSecret }
                ? GoogleOAuthClient.Own(clientId, clientSecret)
                : GoogleOAuthClient.FullDrive,
            new GoogleToken(stored.AccessToken, stored.RefreshToken, stored.ExpiresAt),
            stored.UserEmail,
            stored.DisplayName,
            PersistRefreshed);

    /// <summary>Saves a refreshed token at once — unless the account was disconnected or re-signed meanwhile.</summary>
    private void PersistRefreshed(GoogleTokenSession session)
    {
        if (!ReferenceEquals(_session, session))
        {
            return;
        }

        var token = session.Token;
        var own = session.Client.IsOwn;
        Credentials.Save(CredentialKey, new GoogleDriveCredentials(
            token.AccessToken,
            token.RefreshToken,
            token.ExpiresAt,
            session.UserEmail,
            session.DisplayName,
            own ? session.Client.ClientId : null,
            own ? session.Client.ClientSecret : null));
    }

    private void ResetCaches()
    {
        _pathCache.Clear();
        _pathCache["/"] = RootEntry;
        _sharedDrives = null;
    }

    private GoogleTokenSession RequireSession() => _session ?? throw CloudProviderException.NotAuthenticated();

    // MARK: - Listing

    public override async Task<IReadOnlyList<CloudFileItem>> ListDirectoryAsync(string path, CancellationToken cancellationToken = default)
    {
        RequireSession();
        path = GoogleDriveApi.Trim(path);

        // The virtual container lists the shared drives rather than querying the files API.
        if (path == SharedDrivesPath)
        {
            return await ListSharedDrivesAsFoldersAsync(cancellationToken).ConfigureAwait(false);
        }

        var wasCached = path != "/" && _pathCache.ContainsKey(path);
        var folder = await ResolveAsync(path, cancellationToken).ConfigureAwait(false);
        var files = await ListChildrenAsync(folder, cancellationToken).ConfigureAwait(false);

        // "'<id>' in parents" for a folder that no longer exists, or sits in the trash, isn't an
        // error — it is an empty result. A stale cached id (the folder was deleted or recreated
        // on the web) would make the folder look empty and a Mirror from it delete the
        // destination, so an empty listing of a cached folder is confirmed before it counts.
        if (files.Count == 0 && wasCached && await LiveFileAsync(folder.Id, cancellationToken).ConfigureAwait(false) is not { Trashed: not true })
        {
            _pathCache.RemovePathSubtree(path);
            folder = await ResolveAsync(path, cancellationToken).ConfigureAwait(false);
            files = await ListChildrenAsync(folder, cancellationToken).ConfigureAwait(false);
        }

        // Children inherit the folder's drive scope so their own listings stay corpus-scoped.
        foreach (var file in files)
        {
            _pathCache[GoogleDriveApi.Child(path, file.Name)] = new CachedFile(file.Id, file.MimeType, folder.DriveId);
        }

        var items = files.Select(f => f.ToItem(path)).ToList();

        // "Shared drives" appears at the My Drive root only when the user belongs to one.
        if (path == "/")
        {
            try
            {
                if ((await ListSharedDrivesAsync(forceRefresh: false, cancellationToken).ConfigureAwait(false)).Count > 0)
                {
                    items.Add(SharedDrivesContainerItem());
                }
            }
            catch (CloudProviderException e)
            {
                SupportLogger.Shared.Log($"Listing shared drives failed: {e.Message}", LogCategory, LogLevel.Notice);
            }
        }

        return items;
    }

    /// <summary>
    /// Every listed child of a folder: Google documents under their exported names, the Google
    /// types that can't be downloaded left out (see <see cref="GoogleWorkspaceNaming"/>).
    /// </summary>
    private async Task<List<GoogleDriveFile>> ListChildrenAsync(CachedFile folder, CancellationToken cancellationToken)
    {
        var files = new List<GoogleDriveFile>();
        string? pageToken = null;
        var guard = new PageGuard("Google Drive listing");
        do
        {
            var query = new List<(string, string)>
            {
                ("q", $"'{folder.Id}' in parents and trashed = false"),
                ("fields", "nextPageToken,files(id,name,mimeType,size,modifiedTime,md5Checksum)"),
                ("pageSize", "1000"),
                ("orderBy", "folder,name"),
            };
            query.AddRange(DriveQuery(folder.DriveId));
            if (pageToken is not null)
            {
                query.Add(("pageToken", pageToken));
            }

            var page = await ApiAsync<GoogleFileList>(HttpMethod.Get, "/files", query, null, cancellationToken).ConfigureAwait(false);
            files.AddRange((page.Files ?? []).Select(f => f.Listed(ExportExtensions)).OfType<GoogleDriveFile>());
            pageToken = string.IsNullOrEmpty(page.NextPageToken) ? null : page.NextPageToken;
            if (pageToken is not null)
            {
                guard.Follow(pageToken);
            }
        }
        while (pageToken is not null);

        return files;
    }

    /// <summary>The file's current state, or null when Drive no longer knows the id.</summary>
    private async Task<GoogleDriveFile?> LiveFileAsync(string id, CancellationToken cancellationToken)
    {
        try
        {
            return await ApiAsync<GoogleDriveFile>(HttpMethod.Get, $"/files/{CloudHttp.Escape(id)}", [("fields", "id,name,mimeType,trashed,parents")], null, cancellationToken)
                .ConfigureAwait(false);
        }
        catch (CloudProviderException e) when (e.Kind == CloudErrorKind.NotFound)
        {
            return null;
        }
    }

    /// <summary>The shared drives as folders under "/Shared drives", priming the path cache so descending is one hop.</summary>
    private async Task<IReadOnlyList<CloudFileItem>> ListSharedDrivesAsFoldersAsync(CancellationToken cancellationToken)
    {
        var drives = await ListSharedDrivesAsync(forceRefresh: true, cancellationToken).ConfigureAwait(false);
        var items = new List<CloudFileItem>(drives.Count);
        foreach (var drive in drives)
        {
            var drivePath = GoogleDriveApi.Child(SharedDrivesPath, drive.Name);
            _pathCache[drivePath] = new CachedFile(drive.Id, GoogleDriveApi.FolderMimeType, drive.Id);
            items.Add(new CloudFileItem("d" + drive.Id, drive.Name, drivePath, true, 0, CloudFileItem.UnknownDate)
            {
                IconOverride = "drive",
                Role = CloudItemRole.DriveRoot,
            });
        }

        return items;
    }

    private static CloudFileItem SharedDrivesContainerItem()
        => new("d" + SharedDrivesSentinelId, SharedDrivesFolderName, SharedDrivesPath, true, 0, CloudFileItem.UnknownDate)
        {
            IconOverride = "drive",
            Role = CloudItemRole.VirtualContainer,
        };

    /// <summary>The shared drives the user is a member of; cached unless <paramref name="forceRefresh"/>.</summary>
    private async Task<IReadOnlyList<SharedDrive>> ListSharedDrivesAsync(bool forceRefresh, CancellationToken cancellationToken)
    {
        if (!forceRefresh && _sharedDrives is { } cached)
        {
            return cached;
        }

        var drives = new List<SharedDrive>();
        string? pageToken = null;
        var guard = new PageGuard("Google Drive listing");
        do
        {
            var query = new List<(string, string)> { ("pageSize", "100") };
            if (pageToken is not null)
            {
                query.Add(("pageToken", pageToken));
            }

            var page = await ApiAsync<SharedDriveList>(HttpMethod.Get, "/drives", query, null, cancellationToken).ConfigureAwait(false);
            drives.AddRange((page.Drives ?? []).Select(d => new SharedDrive(d.Id, d.Name)));
            pageToken = string.IsNullOrEmpty(page.NextPageToken) ? null : page.NextPageToken;
            if (pageToken is not null)
            {
                guard.Follow(pageToken);
            }
        }
        while (pageToken is not null);

        _sharedDrives = drives;
        return drives;
    }

    /// <summary>
    /// <c>supportsAllDrives</c> declares the client understands shared drives (otherwise
    /// shared-drive items are rejected). Inside a shared drive the request also scopes the
    /// corpus to it; My Drive keeps the default corpus so shared-drive items don't leak in.
    /// </summary>
    private static IEnumerable<(string, string)> DriveQuery(string? driveId)
    {
        yield return ("supportsAllDrives", "true");
        if (driveId is not null)
        {
            yield return ("includeItemsFromAllDrives", "true");
            yield return ("corpora", "drive");
            yield return ("driveId", driveId);
        }
    }

    /// <summary>
    /// "/Shared drives" and "/Shared drives/&lt;name&gt;": neither can be created, renamed or
    /// deleted through the files API. Refusing them up front turns a would-be attempt to
    /// operate on (or destroy) a whole shared drive into a clear error.
    /// </summary>
    private static bool IsVirtualSharedDriveNode(string path)
    {
        var components = GoogleDriveApi.Components(path);
        return components.Length is >= 1 and <= 2 && components[0] == SharedDrivesFolderName;
    }

    // MARK: - Path resolution

    /// <summary>
    /// Resolves a path to its cached entry by walking each component with a name query
    /// inside its parent. Below "/Shared drives/&lt;name&gt;" (whose id is the shared drive's
    /// id, doubling as its root folder) entries carry that drive id.
    /// </summary>
    private async Task<CachedFile> ResolveAsync(string path, CancellationToken cancellationToken)
    {
        path = GoogleDriveApi.Trim(path);
        if (_pathCache.TryGetValue(path, out var cached))
        {
            return cached;
        }

        var components = GoogleDriveApi.Components(path);
        if (components.Length == 0)
        {
            return RootEntry;
        }

        if (components[0] == SharedDrivesFolderName)
        {
            return await ResolveSharedDrivePathAsync(components, cancellationToken).ConfigureAwait(false);
        }

        return await WalkAsync(components, 0, RootEntry, string.Empty, cancellationToken).ConfigureAwait(false);
    }

    private async Task<CachedFile> ResolveSharedDrivePathAsync(string[] components, CancellationToken cancellationToken)
    {
        if (components.Length == 1)
        {
            return new CachedFile(SharedDrivesSentinelId, GoogleDriveApi.FolderMimeType);
        }

        var driveName = components[1];
        var drivePath = GoogleDriveApi.Child(SharedDrivesPath, driveName);
        if (!_pathCache.TryGetValue(drivePath, out var driveEntry))
        {
            var drive = (await ListSharedDrivesAsync(false, cancellationToken).ConfigureAwait(false)).FirstOrDefault(d => d.Name == driveName)
                // The cached list may predate a newly added drive.
                ?? (await ListSharedDrivesAsync(true, cancellationToken).ConfigureAwait(false)).FirstOrDefault(d => d.Name == driveName)
                ?? throw CloudProviderException.NotFound(drivePath);
            driveEntry = new CachedFile(drive.Id, GoogleDriveApi.FolderMimeType, drive.Id);
            _pathCache[drivePath] = driveEntry;
        }

        return components.Length == 2
            ? driveEntry
            : await WalkAsync(components, 2, driveEntry, drivePath, cancellationToken).ConfigureAwait(false);
    }

    private async Task<CachedFile> WalkAsync(string[] components, int start, CachedFile parent, string basePath, CancellationToken cancellationToken)
    {
        var current = parent;
        var currentPath = basePath;
        for (var i = start; i < components.Length; i++)
        {
            var name = components[i];
            currentPath += "/" + name;
            if (_pathCache.TryGetValue(currentPath, out var hit))
            {
                current = hit;
                continue;
            }

            var query = new List<(string, string)>
            {
                ("q", $"'{current.Id}' in parents and name = '{GoogleDriveApi.QueryLiteral(name)}' and trashed = false"),
                ("fields", "files(id,name,mimeType)"),
                ("pageSize", "1"),
            };
            query.AddRange(DriveQuery(current.DriveId));
            var page = await ApiAsync<GoogleFileList>(HttpMethod.Get, "/files", query, null, cancellationToken).ConfigureAwait(false);
            var file = page.Files?.FirstOrDefault();
            if (file is null && GoogleWorkspaceNaming.ExportedOrigin(name, ExportExtensions) is { } origin)
            {
                // A Google document lists under its exported name ("Report.docx" for the Doc
                // "Report"); look it up by its Drive name and type.
                var types = string.Join(" or ", origin.MimeTypes.Select(t => $"mimeType = '{t}'"));
                var docQuery = new List<(string, string)>
                {
                    ("q", $"'{current.Id}' in parents and name = '{GoogleDriveApi.QueryLiteral(origin.Name)}' and ({types}) and trashed = false"),
                    ("fields", "files(id,name,mimeType)"),
                    ("pageSize", "1"),
                };
                docQuery.AddRange(DriveQuery(current.DriveId));
                file = (await ApiAsync<GoogleFileList>(HttpMethod.Get, "/files", docQuery, null, cancellationToken).ConfigureAwait(false)).Files?.FirstOrDefault();
            }

            if (file is null)
            {
                throw CloudProviderException.NotFound(currentPath);
            }
            current = new CachedFile(file.Id, file.MimeType, current.DriveId);
            _pathCache[currentPath] = current;
        }

        return current;
    }

    // MARK: - Download

    /// <summary>The export extension of a Workspace document (the listing that produced the item filled the path cache).</summary>
    public override async ValueTask<string?> ExportExtensionAsync(CloudFileItem item, CancellationToken cancellationToken = default)
    {
        if (item.IsDirectory || IsVirtualSharedDriveNode(item.Path))
        {
            return null;
        }

        // A document listed under its exported name ("Report.docx") downloads under exactly that
        // name; only a bare document name gets the extension.
        var file = await ResolveAsync(item.Path, cancellationToken).ConfigureAwait(false);
        return ExportFormats.TryGetValue(file.MimeType, out var export) && GoogleWorkspaceNaming.NeedsExtensionAppended(item.Path, export.Extension)
            ? export.Extension
            : null;
    }

    public override async Task DownloadFileAsync(string remotePath, string localPath, ByteProgress? onBytes = null, CancellationToken cancellationToken = default)
    {
        var session = RequireSession();
        var file = await ResolveAsync(remotePath, cancellationToken).ConfigureAwait(false);

        string url;
        var target = localPath;
        if (ExportFormats.TryGetValue(file.MimeType, out var export))
        {
            url = $"{GoogleDriveApi.ApiBase}/files/{CloudHttp.Escape(file.Id)}/export?mimeType={CloudHttp.Escape(export.MimeType)}&supportsAllDrives=true";

            // A path that already carries the export extension (the name a listing gives the
            // document) is written exactly where asked; only a bare document name gets it appended.
            if (GoogleWorkspaceNaming.NeedsExtensionAppended(remotePath, export.Extension))
            {
                target = localPath + "." + export.Extension;
            }
        }
        else
        {
            url = $"{GoogleDriveApi.ApiBase}/files/{CloudHttp.Escape(file.Id)}?alt=media&supportsAllDrives=true";
        }

        var accessToken = await session.AccessTokenAsync(cancellationToken).ConfigureAwait(false);
        using var request = new HttpRequestMessage(HttpMethod.Get, url);
        request.Headers.Authorization = CloudHttp.Bearer(accessToken);
        using var response = await _http.SendTransferAsync(request, cancellationToken).ConfigureAwait(false);
        if (!response.IsSuccessStatusCode)
        {
            var body = await response.ReadBodySnippetAsync(cancellationToken).ConfigureAwait(false);
            SupportLogger.Shared.Log($"Download failed: HTTP {(int)response.StatusCode}: {body}", LogCategory, LogLevel.Error);
            throw MapError((int)response.StatusCode, GoogleDriveApi.ParseErrorMessage(body), remotePath);
        }

        await HttpTransfer.SaveToFileAsync(response, target, onBytes, cancellationToken).ConfigureAwait(false);
    }

    // MARK: - Upload

    public override async Task UploadFileAsync(string localPath, string remotePath, ByteProgress? onBytes = null, CancellationToken cancellationToken = default)
    {
        var session = RequireSession();
        remotePath = GoogleDriveApi.Trim(remotePath);
        var parentPath = GetParentPath(remotePath);
        var fileName = GetName(remotePath);

        // Files belong inside a specific shared drive, not in the synthetic container.
        if (parentPath == SharedDrivesPath)
        {
            throw CloudProviderException.NotImplemented();
        }

        var parentWasCached = _pathCache.ContainsKey(parentPath);
        var parent = await ResolveAsync(parentPath, cancellationToken).ConfigureAwait(false);

        // Prefer the cached id (from a listing or an earlier upload): a Drive query for a
        // just-uploaded file can miss through index lag, and then the next replace would POST
        // a duplicate. But check it first. Listings only ever add to the cache, so the id may be
        // of a file since trashed on the web (the PATCH would succeed *into the trash* and the
        // sync never converge) or moved to another folder (the PATCH would overwrite it there).
        // A Google document is never overwritten with bytes either. Query when nothing usable is
        // cached.
        string? existingId = null;
        var fromCache = false;
        if (_pathCache.TryGetValue(remotePath, out var cached) && !GoogleWorkspaceNaming.IsGoogleNative(cached.MimeType))
        {
            if (await LiveFileAsync(cached.Id, cancellationToken).ConfigureAwait(false) is { Trashed: not true } live &&
                (parent.Id == RootEntry.Id || live.Parents is null || live.Parents.Contains(parent.Id)))
            {
                existingId = cached.Id;
                fromCache = true;
            }
            else
            {
                _pathCache.RemovePathSubtree(remotePath);
            }
        }

        if (!fromCache)
        {
            existingId = await FindExistingIdAsync(parent, fileName, cancellationToken).ConfigureAwait(false);
        }

        var modified = new DateTimeOffset(File.GetLastWriteTimeUtc(localPath));
        var created = new DateTimeOffset(File.GetCreationTimeUtc(localPath));

        var uploader = new GoogleDriveUploader(_http, session.AccessTokenAsync, MapUploadError, LogCategory)
        {
            RetryNotFound = true,
            RetryDelay = RetryDelay,
            Delay = Delay,
        };
        GoogleDriveFile uploaded;
        try
        {
            uploaded = await uploader.UploadAsync(localPath, fileName, parent.Id, existingId, modified, created, onBytes, cancellationToken).ConfigureAwait(false);
        }
        catch (CloudProviderException e) when (((fromCache && existingId is not null) || parentWasCached) && e.Kind == CloudErrorKind.NotFound)
        {
            // The cached id of the file or of its folder is of something deleted outside
            // FileFluss (in the Drive web app, say): every replace PATCHed that id and failed until
            // the app restarted. Forget it, ask Drive what is there now, and upload once more — as
            // a new file if nothing is.
            SupportLogger.Shared.Log($"Cached file id for {remotePath} is gone; looking the file up again", LogCategory, LogLevel.Notice);
            _pathCache.RemovePathSubtree(remotePath);
            if (parentWasCached)
            {
                _pathCache.RemovePathSubtree(parentPath);
                parent = await ResolveAsync(parentPath, cancellationToken).ConfigureAwait(false);
            }

            existingId = await FindExistingIdAsync(parent, fileName, cancellationToken).ConfigureAwait(false);
            uploaded = await uploader.UploadAsync(localPath, fileName, parent.Id, existingId, modified, created, onBytes, cancellationToken).ConfigureAwait(false);
        }

        // Cache the id so a following replace/delete needn't query (index lag again), in the
        // parent's drive scope.
        _pathCache[remotePath] = new CachedFile(uploaded.Id, uploaded.MimeType, parent.DriveId);

        // A replacement couldn't carry the timestamps (403 on the upload PATCH); stamp them now.
        if (existingId is not null)
        {
            try
            {
                await PatchTimestampsAsync(uploaded.Id, modified, created, cancellationToken).ConfigureAwait(false);
            }
            catch (CloudProviderException e)
            {
                SupportLogger.Shared.Log($"Timestamp PATCH failed: {e.Message}", LogCategory, LogLevel.Notice);
            }
        }
    }

    /// <summary>The id of the file an upload replaces, or null to create one (also when the lookup fails).</summary>
    private async Task<string?> FindExistingIdAsync(CachedFile parent, string name, CancellationToken cancellationToken)
    {
        try
        {
            return await FindFileIdAsync(parent, name, cancellationToken).ConfigureAwait(false);
        }
        catch (CloudProviderException)
        {
            return null;
        }
    }

    /// <summary>
    /// A file's id by name within a parent, without populating the folder cache; null when absent.
    /// A Google document of that name doesn't count: its content can't be replaced by an upload.
    /// </summary>
    private async Task<string?> FindFileIdAsync(CachedFile parent, string name, CancellationToken cancellationToken)
    {
        var query = new List<(string, string)>
        {
            ("q", $"'{parent.Id}' in parents and name = '{GoogleDriveApi.QueryLiteral(name)}' and trashed = false"),
            ("fields", "files(id,name,mimeType)"),
            ("pageSize", "10"),
        };
        query.AddRange(DriveQuery(parent.DriveId));
        var page = await ApiAsync<GoogleFileList>(HttpMethod.Get, "/files", query, null, cancellationToken).ConfigureAwait(false);
        return page.Files?.FirstOrDefault(f => !GoogleWorkspaceNaming.IsGoogleNative(f.MimeType))?.Id;
    }

    /// <summary>Path-keyed timestamp stamping, so a cross-account copy keeps the source's mtime.</summary>
    public override async Task SetModificationDateAsync(string path, DateTimeOffset date, CancellationToken cancellationToken = default)
    {
        RequireSession();
        var file = await ResolveAsync(path, cancellationToken).ConfigureAwait(false);
        await PatchTimestampsAsync(file.Id, date, null, cancellationToken).ConfigureAwait(false);
    }

    /// <summary>Metadata-only PATCH of modifiedTime/createdTime. A refusal is logged and ignored, as on macOS.</summary>
    private async Task PatchTimestampsAsync(string fileId, DateTimeOffset? modified, DateTimeOffset? created, CancellationToken cancellationToken)
    {
        var accessToken = await RequireSession().AccessTokenAsync(cancellationToken).ConfigureAwait(false);
        using var request = new HttpRequestMessage(HttpMethod.Patch, $"{GoogleDriveApi.ApiBase}/files/{CloudHttp.Escape(fileId)}?supportsAllDrives=true")
        {
            Content = new StringContent(GoogleDriveApi.BuildMetadata(null, null, modified, created), System.Text.Encoding.UTF8, "application/json"),
        };
        request.Headers.Authorization = CloudHttp.Bearer(accessToken);
        using var response = await _http.SendApiAsync(request, cancellationToken).ConfigureAwait(false);
        if (!response.IsSuccessStatusCode)
        {
            SupportLogger.Shared.Log($"Timestamp PATCH ignored: HTTP {(int)response.StatusCode}", LogCategory, LogLevel.Notice);
        }
    }

    // MARK: - Mutations

    public override async Task DeleteItemAsync(string path, CancellationToken cancellationToken = default)
    {
        RequireSession();
        path = GoogleDriveApi.Trim(path);
        if (IsVirtualSharedDriveNode(path))
        {
            throw CloudProviderException.NotImplemented();
        }

        var file = await ResolveAsync(path, cancellationToken).ConfigureAwait(false);
        await ApiVoidAsync(HttpMethod.Delete, $"/files/{CloudHttp.Escape(file.Id)}", path, cancellationToken).ConfigureAwait(false);

        // A folder takes its subtree with it: evicting only the exact key would leave the
        // children mapped to dead ids, and a later op at a re-created path would get
        // "File not found: <id>".
        _pathCache.RemovePathSubtree(path);
    }

    public override async Task CreateDirectoryAsync(string path, CancellationToken cancellationToken = default)
    {
        RequireSession();
        path = GoogleDriveApi.Trim(path);
        var parentPath = GetParentPath(path);

        // Creating a shared drive is out of scope for a folder-create.
        if (IsVirtualSharedDriveNode(path) || parentPath == SharedDrivesPath)
        {
            throw CloudProviderException.NotImplemented();
        }

        // Idempotent: Drive allows duplicate folder names, so a naive create would multiply
        // folders on every retry. Done when something already resolves at this path.
        //
        // A cached id may be stale, though (the folder was deleted or trashed on the web):
        // trusting it created nothing, and every upload into the folder then failed. A cached hit
        // is confirmed once per session — this runs before every file a sync uploads, so it must
        // stay cheap.
        if (_pathCache.TryGetValue(path, out var cachedFolder) && !_confirmedFolderIds.ContainsKey(cachedFolder.Id))
        {
            if (await LiveFileAsync(cachedFolder.Id, cancellationToken).ConfigureAwait(false) is { Trashed: not true })
            {
                _confirmedFolderIds.TryAdd(cachedFolder.Id, 0);
            }
            else
            {
                _pathCache.RemovePathSubtree(path);
            }
        }

        try
        {
            await ResolveAsync(path, cancellationToken).ConfigureAwait(false);
            return;
        }
        catch (CloudProviderException e) when (e.Kind == CloudErrorKind.NotFound)
        {
        }

        var parent = await ResolveAsync(parentPath, cancellationToken).ConfigureAwait(false);
        var created = await ApiAsync<GoogleDriveFile>(
            HttpMethod.Post,
            "/files",
            [],
            new { name = GetName(path), mimeType = GoogleDriveApi.FolderMimeType, parents = new[] { parent.Id } },
            cancellationToken).ConfigureAwait(false);

        // Inherit the parent's drive scope (macOS dropped it here, so a folder created in a
        // shared drive listed empty until the cache was rebuilt).
        _pathCache[path] = new CachedFile(created.Id, created.MimeType, parent.DriveId);
        _confirmedFolderIds.TryAdd(created.Id, 0);

        // Drive occasionally hands back a folder id that isn't usable as an upload parent yet
        // (the upload then answers 404 "File not found: <id>"). Poll until it is queryable,
        // about 2.4 s at most.
        for (var attempt = 0; attempt < 4; attempt++)
        {
            if (attempt > 0)
            {
                await Task.Delay(FolderPollDelay * attempt, cancellationToken).ConfigureAwait(false);
            }

            try
            {
                await ApiAsync<GoogleDriveFile>(HttpMethod.Get, $"/files/{CloudHttp.Escape(created.Id)}", [("fields", "id,name,mimeType")], null, cancellationToken).ConfigureAwait(false);
                return;
            }
            catch (CloudProviderException e) when (e.Kind == CloudErrorKind.NotFound)
            {
            }
        }
    }

    public override async Task RenameItemAsync(string path, string newName, CancellationToken cancellationToken = default)
    {
        RequireSession();
        path = GoogleDriveApi.Trim(path);
        if (IsVirtualSharedDriveNode(path))
        {
            throw CloudProviderException.NotImplemented();
        }

        var file = await ResolveAsync(path, cancellationToken).ConfigureAwait(false);

        // A Google document lists under its exported name ("Report.docx"); renaming it to
        // "Notes.docx" means the document is called "Notes".
        var driveName = newName;
        if (ExportExtensions.TryGetValue(file.MimeType, out var extension) &&
            !GoogleWorkspaceNaming.NeedsExtensionAppended(newName, extension) &&
            newName.Length > extension.Length + 1)
        {
            driveName = newName[..^(extension.Length + 1)];
        }

        await ApiAsync<GoogleDriveFile>(HttpMethod.Patch, $"/files/{CloudHttp.Escape(file.Id)}", [], new { name = driveName }, cancellationToken, itemPath: path).ConfigureAwait(false);

        // Every descendant's path changed with a folder rename, so the old subtree goes. The
        // item keeps its id: re-key just that entry; descendants re-resolve lazily.
        _pathCache.RemovePathSubtree(path);
        var listedName = GoogleWorkspaceNaming.ListedName(driveName, file.MimeType, ExportExtensions) ?? newName;
        _pathCache[GoogleDriveApi.Child(GetParentPath(path), listedName)] = file;
    }

    public override async Task<CloudFileItem> GetFileMetadataAsync(string path, CancellationToken cancellationToken = default)
    {
        RequireSession();
        path = GoogleDriveApi.Trim(path);

        // The sentinel id is never sent to the API.
        if (path == SharedDrivesPath)
        {
            return SharedDrivesContainerItem();
        }

        var file = await ResolveAsync(path, cancellationToken).ConfigureAwait(false);
        var metadata = await ApiAsync<GoogleDriveFile>(
            HttpMethod.Get,
            $"/files/{CloudHttp.Escape(file.Id)}",
            [("fields", "id,name,mimeType,size,modifiedTime,md5Checksum")],
            null,
            cancellationToken,
            itemPath: path).ConfigureAwait(false);

        // Under the name its listing gives it, so the path round-trips.
        return (metadata.Listed(ExportExtensions) ?? metadata).ToItem(GetParentPath(path));
    }

    // MARK: - Search

    /// <summary>
    /// Name search, scoped to a folder's direct children when <paramref name="path"/> is
    /// given. Capped at about 500 results.
    /// </summary>
    public override async Task<IReadOnlyList<CloudFileItem>?> SearchFilesAsync(string query, string? path, CancellationToken cancellationToken = default)
    {
        RequireSession();
        var literal = GoogleDriveApi.QueryLiteral(query);
        var q = $"name contains '{literal}' and trashed = false";
        string? driveId = null;
        var scope = path is null ? "/" : GoogleDriveApi.Trim(path);
        if (scope != "/")
        {
            // The synthetic container has nothing searchable of its own.
            if (scope == SharedDrivesPath)
            {
                return [];
            }

            var folder = await ResolveAsync(scope, cancellationToken).ConfigureAwait(false);
            driveId = folder.DriveId;
            q = $"'{folder.Id}' in parents and name contains '{literal}' and trashed = false";
        }

        var files = new List<GoogleDriveFile>();
        string? pageToken = null;
        var guard = new PageGuard("Google Drive listing");
        do
        {
            var items = new List<(string, string)>
            {
                ("q", q),
                ("fields", "nextPageToken,files(id,name,mimeType,size,modifiedTime,md5Checksum,parents)"),
                ("pageSize", "100"),
            };
            items.AddRange(DriveQuery(driveId));
            if (pageToken is not null)
            {
                items.Add(("pageToken", pageToken));
            }

            var page = await ApiAsync<GoogleFileList>(HttpMethod.Get, "/files", items, null, cancellationToken).ConfigureAwait(false);
            files.AddRange(page.Files ?? []);
            pageToken = string.IsNullOrEmpty(page.NextPageToken) ? null : page.NextPageToken;
            if (pageToken is not null)
            {
                guard.Follow(pageToken);
            }
        }
        while (pageToken is not null && files.Count < 500);

        // A scoped search only matches direct children, so their folder is the scope. A
        // global hit's folder is taken from the path cache when known; macOS placed every
        // hit at "/".
        return files
            .Select(f => f.Listed(ExportExtensions))
            .OfType<GoogleDriveFile>()
            .Select(f => f.ToItem(scope != "/" ? scope : CachedPathOf(f.Parents?.FirstOrDefault()) ?? "/"))
            .ToList();
    }

    private string? CachedPathOf(string? id)
        => id is null ? null : _pathCache.FirstOrDefault(entry => entry.Value.Id == id).Key;

    // MARK: - Quota

    public override async Task<CloudStorageQuota?> StorageQuotaAsync(CancellationToken cancellationToken = default)
    {
        if (_session is not { } session)
        {
            return null;
        }

        var accessToken = await session.AccessTokenAsync(cancellationToken).ConfigureAwait(false);
        return await GoogleDriveApi.StorageQuotaAsync(_http, accessToken, cancellationToken).ConfigureAwait(false);
    }

    // MARK: - Thumbnails

    /// <summary>
    /// Drive makes previews of images, videos and PDFs itself; this looks up the file's
    /// short-lived <c>thumbnailLink</c> and fetches it. A listed file's id is used directly;
    /// only an item without one (none in practice) costs a path walk, and the shared-drive
    /// nodes and folders it might resolve to have no preview.
    /// </summary>
    public override async Task<byte[]?> ThumbnailAsync(CloudFileItem item, int maxPixelSize, CancellationToken cancellationToken = default)
    {
        if (item.IsDirectory || item.Role != CloudItemRole.Normal)
        {
            return null;
        }

        var session = RequireSession();
        string fileId;
        if (GoogleDriveApi.DriveFileId(item.Id) is { } listedId)
        {
            fileId = listedId;
        }
        else
        {
            var path = GoogleDriveApi.Trim(item.Path);
            if (IsVirtualSharedDriveNode(path))
            {
                return null;
            }

            var cached = await ResolveAsync(path, cancellationToken).ConfigureAwait(false);
            if (cached.MimeType == GoogleDriveApi.FolderMimeType || cached.Id == SharedDrivesSentinelId)
            {
                return null;
            }

            fileId = cached.Id;
        }

        return await GoogleDriveApi.FetchThumbnailAsync(
            _http,
            session,
            fileId,
            maxPixelSize,
            (status, body) => MapError(status, GoogleDriveApi.ParseErrorMessage(body), item.Path),
            LogCategory,
            cancellationToken).ConfigureAwait(false);
    }

    // MARK: - Share links

    /// <summary>
    /// Drive's "anyone with the link" permission has no password, no expiry (those exist only
    /// on permissions for a named person) and no view-without-download mode, so there is
    /// nothing an update could change. Creating, reading back and revoking work; a Workspace
    /// admin can still forbid sharing, which surfaces as Google's own message.
    /// </summary>
    public override ShareLinkCapabilities ShareLinkCapabilities { get; } = new()
    {
        CanCreate = true,
        CanQueryExisting = true,
        CanUpdate = false,
        CanRemove = true,
    };

    /// <summary>Grants the <c>anyone</c>/<c>reader</c> permission and reads back Drive's two link forms. <paramref name="options"/> has nothing Drive could honour.</summary>
    public override async Task<CloudShareLink> CreateShareLinkAsync(string path, ShareLinkOptions options, CancellationToken cancellationToken = default)
    {
        var fileId = await ShareableFileIdAsync(path, cancellationToken).ConfigureAwait(false);

        // Drive doesn't support concurrent permission changes on one file: the metadata read
        // starts only after the permission write returned.
        await ApiAsync<PermissionBody>(
            HttpMethod.Post,
            $"/files/{CloudHttp.Escape(fileId)}/permissions",
            [("supportsAllDrives", "true")],
            new { role = "reader", type = "anyone" },
            cancellationToken,
            surfaceServerMessage: true).ConfigureAwait(false);

        return await ShareLinkAsync(fileId, cancellationToken).ConfigureAwait(false);
    }

    /// <summary>
    /// The link, when the file carries the public <c>anyone</c> permission. <c>webViewLink</c>
    /// exists whether or not a file is shared, so only the permissions list can answer.
    /// </summary>
    public override async Task<CloudShareLink?> ExistingShareLinkAsync(string path, CancellationToken cancellationToken = default)
    {
        var fileId = await ShareableFileIdAsync(path, cancellationToken).ConfigureAwait(false);
        return await AnyonePermissionIdAsync(fileId, cancellationToken).ConfigureAwait(false) is null
            ? null
            : await ShareLinkAsync(fileId, cancellationToken).ConfigureAwait(false);
    }

    /// <summary>Revokes the public permission only; permissions for named people stay.</summary>
    public override async Task RemoveShareLinkAsync(string path, CancellationToken cancellationToken = default)
    {
        var fileId = await ShareableFileIdAsync(path, cancellationToken).ConfigureAwait(false);
        var permissionId = await AnyonePermissionIdAsync(fileId, cancellationToken).ConfigureAwait(false)
            ?? throw CloudProviderException.CommandFailed(Localization.L("This file isn't shared with anyone who has the link."));
        await ApiVoidAsync(HttpMethod.Delete, $"/files/{CloudHttp.Escape(fileId)}/permissions/{CloudHttp.Escape(permissionId)}", path, cancellationToken).ConfigureAwait(false);
    }

    private async Task<string> ShareableFileIdAsync(string path, CancellationToken cancellationToken)
    {
        RequireSession();
        path = GoogleDriveApi.Trim(path);
        if (IsVirtualSharedDriveNode(path))
        {
            throw CloudProviderException.NotImplemented();
        }

        return (await ResolveAsync(path, cancellationToken).ConfigureAwait(false)).Id;
    }

    /// <summary>The id of the file's <c>type: anyone</c> permission, or null. 403/404 stay errors with Google's message.</summary>
    private async Task<string?> AnyonePermissionIdAsync(string fileId, CancellationToken cancellationToken)
    {
        var list = await ApiAsync<PermissionList>(
            HttpMethod.Get,
            $"/files/{CloudHttp.Escape(fileId)}/permissions",
            [("supportsAllDrives", "true"), ("fields", "permissions(id,type,role)")],
            null,
            cancellationToken,
            surfaceServerMessage: true).ConfigureAwait(false);
        return (list.Permissions ?? []).FirstOrDefault(p => string.Equals(p.Type, "anyone", StringComparison.OrdinalIgnoreCase))?.Id;
    }

    /// <summary>
    /// <c>webContentLink</c> exists only for files with bytes behind them; Docs/Sheets/Slides
    /// come back with the landing page alone.
    /// </summary>
    private async Task<CloudShareLink> ShareLinkAsync(string fileId, CancellationToken cancellationToken)
    {
        var links = await ApiAsync<FileLinks>(
            HttpMethod.Get,
            $"/files/{CloudHttp.Escape(fileId)}",
            [("supportsAllDrives", "true"), ("fields", "webViewLink,webContentLink")],
            null,
            cancellationToken,
            surfaceServerMessage: true).ConfigureAwait(false);

        if (!Uri.TryCreate(links.WebViewLink, UriKind.Absolute, out var view))
        {
            throw CloudProviderException.InvalidResponse();
        }

        return new CloudShareLink(view)
        {
            DirectDownloadUrl = Uri.TryCreate(links.WebContentLink, UriKind.Absolute, out var direct) ? direct : null,
        };
    }

    // MARK: - HTTP

    /// <summary>
    /// A Drive API call. Every <c>/files</c> call declares shared-drive support. A 401 forces
    /// one token refresh and a retry — Google can revoke an access token before its expiry.
    /// </summary>
    /// <param name="surfaceServerMessage">
    /// Throw <see cref="CloudErrorKind.CommandFailed"/> with Google's own message. The
    /// sharing path uses it: "your admin has disabled link sharing" is only explicable
    /// server-side.
    /// </param>
    private async Task<T> ApiAsync<T>(
        HttpMethod method,
        string apiPath,
        IEnumerable<(string Key, string Value)> query,
        object? body,
        CancellationToken cancellationToken,
        bool surfaceServerMessage = false,
        string? itemPath = null)
    {
        using var response = await SendAsync(method, apiPath, query, body, cancellationToken).ConfigureAwait(false);
        if (!response.IsSuccessStatusCode)
        {
            throw await FailureAsync(response, method, apiPath, surfaceServerMessage, itemPath, cancellationToken).ConfigureAwait(false);
        }

        return await response.ReadJsonAsync<T>(cancellationToken).ConfigureAwait(false);
    }

    private async Task ApiVoidAsync(HttpMethod method, string apiPath, string? itemPath, CancellationToken cancellationToken)
    {
        using var response = await SendAsync(method, apiPath, [], null, cancellationToken).ConfigureAwait(false);
        if (!response.IsSuccessStatusCode)
        {
            throw await FailureAsync(response, method, apiPath, false, itemPath, cancellationToken).ConfigureAwait(false);
        }
    }

    private async Task<HttpResponseMessage> SendAsync(HttpMethod method, string apiPath, IEnumerable<(string Key, string Value)> query, object? body, CancellationToken cancellationToken)
    {
        var session = RequireSession();
        var items = query.ToList();
        if (apiPath.StartsWith("/files", StringComparison.Ordinal) && !items.Any(i => i.Key == "supportsAllDrives"))
        {
            items.Add(("supportsAllDrives", "true"));
        }

        var url = GoogleDriveApi.ApiBase + apiPath + (items.Count > 0 ? "?" + GoogleDriveApi.QueryString(items) : string.Empty);
        var accessToken = await session.AccessTokenAsync(cancellationToken).ConfigureAwait(false);
        var response = await SendOnceAsync(method, url, body, accessToken, cancellationToken).ConfigureAwait(false);
        if (response.StatusCode == HttpStatusCode.Unauthorized)
        {
            SupportLogger.Shared.Log($"{method} {apiPath} → 401, force-refreshing and retrying once", LogCategory);
            response.Dispose();
            accessToken = await session.RefreshAfterRejectionAsync(accessToken, cancellationToken).ConfigureAwait(false);
            response = await SendOnceAsync(method, url, body, accessToken, cancellationToken).ConfigureAwait(false);
        }

        return response;
    }

    private async Task<HttpResponseMessage> SendOnceAsync(HttpMethod method, string url, object? body, string accessToken, CancellationToken cancellationToken)
    {
        using var request = new HttpRequestMessage(method, url);
        request.Headers.Authorization = CloudHttp.Bearer(accessToken);
        if (body is not null)
        {
            request.Content = CloudHttp.JsonContent(body);
        }

        return await _http.SendApiAsync(request, cancellationToken).ConfigureAwait(false);
    }

    private static async Task<CloudProviderException> FailureAsync(
        HttpResponseMessage response, HttpMethod method, string apiPath, bool surfaceServerMessage, string? itemPath, CancellationToken cancellationToken)
    {
        var status = (int)response.StatusCode;
        var body = await response.ReadBodySnippetAsync(cancellationToken, 1000).ConfigureAwait(false);
        SupportLogger.Shared.Log($"{method} {apiPath} → HTTP {status}: {body}", LogCategory, LogLevel.Error);
        var message = GoogleDriveApi.ParseErrorMessage(body);
        if (surfaceServerMessage && !string.IsNullOrEmpty(message))
        {
            return CloudProviderException.CommandFailed(message);
        }

        return MapError(status, message, itemPath);
    }

    private static CloudProviderException MapUploadError(int status, string body)
        => MapError(status, GoogleDriveApi.ParseErrorMessage(body), null);

    /// <summary>
    /// The macOS mapping. A 403 that carries Google's explanation ("Drive API not enabled",
    /// "insufficient permissions") is a server error, a bare 403 an authorization problem.
    /// </summary>
    internal static CloudProviderException MapError(int status, string? googleMessage, string? itemPath) => status switch
    {
        401 => CloudProviderException.Unauthorized(),
        403 => googleMessage is not null ? CloudProviderException.ServerError(403) : CloudProviderException.Unauthorized(),
        404 => CloudProviderException.NotFound(itemPath ?? googleMessage ?? "Resource not found"),
        429 => CloudProviderException.RateLimited(),
        507 => CloudProviderException.QuotaExceeded(),
        _ => CloudProviderException.ServerError(status),
    };

    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            _http.Dispose();
        }

        base.Dispose(disposing);
    }

    // MARK: - Types

    /// <param name="DriveId">The shared drive the entry lives in; null for My Drive. Threaded through resolution so queries scope to the right corpus.</param>
    private readonly record struct CachedFile(string Id, string MimeType, string? DriveId = null);

    private sealed record SharedDrive(string Id, string Name);

    private sealed class SharedDriveList
    {
        public IReadOnlyList<DriveBody>? Drives { get; init; }

        public string? NextPageToken { get; init; }

        internal sealed class DriveBody
        {
            public string Id { get; init; } = string.Empty;

            public string Name { get; init; } = string.Empty;
        }
    }

    private sealed class PermissionBody
    {
        public string? Id { get; init; }
    }

    private sealed class PermissionList
    {
        /// <summary>Absent rather than empty on some responses.</summary>
        public IReadOnlyList<Permission>? Permissions { get; init; }

        internal sealed class Permission
        {
            public string? Id { get; init; }

            public string? Type { get; init; }

            public string? Role { get; init; }
        }
    }

    private sealed class FileLinks
    {
        public string? WebViewLink { get; init; }

        public string? WebContentLink { get; init; }
    }
}
