// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Collections.Concurrent;
using System.Globalization;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using FileFluss.Core.Diagnostics;
using FileFluss.Core.Formatting;
using FileFluss.Core.IO;
using FileFluss.Core.Models;
using FileFluss.Core.Net;

namespace FileFluss.Core.Providers.Cloud115;

/// <summary>How an account signed in, which decides the API it talks to.</summary>
internal enum Cloud115Kind
{
    /// <summary>115's Open Platform, with the user's own AppID: documented, OAuth tokens that refresh themselves.</summary>
    OpenPlatform,

    /// <summary>The session 115's own apps get from a QR sign-in: the web API, with cookies that last until 115 ends the session.</summary>
    Cookie,
}

/// <summary>What an account keeps of its 115 sign-in (macOS <c>Cloud115Credentials</c>).</summary>
internal sealed record Cloud115Credentials
{
    public Cloud115Kind Kind { get; init; }

    /// <summary>The Open Platform AppID the tokens belong to. Empty for <see cref="Cloud115Kind.Cookie"/>.</summary>
    public string AppId { get; init; } = string.Empty;

    public string AccessToken { get; init; } = string.Empty;

    public string RefreshToken { get; init; } = string.Empty;

    public DateTimeOffset ExpiresAt { get; init; } = DateTimeOffset.MaxValue;

    /// <summary><c>UID=…; CID=…; SEID=…; KID=…</c> for <see cref="Cloud115Kind.Cookie"/>, empty otherwise.</summary>
    public string Cookie { get; init; } = string.Empty;

    public string UserId { get; init; } = string.Empty;

    public string UserName { get; init; } = string.Empty;

    /// <summary>Secrets masked: see <see cref="SecretRecordPrinter"/>.</summary>
    private bool PrintMembers(StringBuilder builder) => SecretRecordPrinter.Print(
        builder,
        (nameof(Kind), Kind),
        (nameof(AppId), AppId),
        (nameof(AccessToken), SecretRecordPrinter.Secret(AccessToken)),
        (nameof(RefreshToken), SecretRecordPrinter.Secret(RefreshToken)),
        (nameof(ExpiresAt), ExpiresAt),
        (nameof(Cookie), SecretRecordPrinter.Secret(Cookie)),
        (nameof(UserId), UserId),
        (nameof(UserName), UserName));
}

/// <summary>A QR sign-in in progress: show <see cref="Png"/>, then wait with <see cref="Cloud115ApiClient.CompleteQrLoginAsync"/>.</summary>
/// <param name="Content">What the QR code holds (a <c>https://115.com/scan/…</c> link).</param>
/// <param name="AppId">The AppID for an Open Platform sign-in, null for 115's own.</param>
internal sealed record Cloud115QrCode(string Uid, string Time, string Sign, string Content, byte[]? Png, string? AppId, string? CodeVerifier)
{
    /// <summary>Secrets masked: see <see cref="SecretRecordPrinter"/>.</summary>
    private bool PrintMembers(StringBuilder builder) => SecretRecordPrinter.Print(
        builder,
        (nameof(Uid), Uid),
        (nameof(Time), Time),
        (nameof(Sign), Sign),
        (nameof(Content), Content),
        (nameof(Png), Png),
        (nameof(AppId), AppId),
        (nameof(CodeVerifier), SecretRecordPrinter.Secret(CodeVerifier)));
}

/// <summary>One item of a 115 folder.</summary>
internal sealed record Cloud115Entry(string Id, string Name, bool IsFolder, long Size, string PickCode, string Sha1, DateTimeOffset? Modified)
{
    public static readonly Cloud115Entry Root = new("0", string.Empty, true, 0, string.Empty, string.Empty, null);

    public CloudFileItem ToItem(string parentPath) => new(
        Id,
        Name,
        CloudPath.Combine(parentPath, Name),
        IsFolder,
        IsFolder ? 0 : Size,
        Modified ?? CloudFileItem.UnknownDate,
        Sha1.Length == 0 ? null : Sha1.ToLowerInvariant())
    {
        IsHidden = CloudFileItem.IsDotHidden(Name),
    };
}

/// <summary>
/// 115 (115.com), China's large personal cloud drive — port of the macOS
/// <c>Cloud115APIClient</c>.
///
/// <para>Two ways in, one client. With an Open Platform AppID the account uses 115's
/// documented API (proapi.115.com/open/…) and OAuth tokens. Without one, it signs in the way
/// 115's own apps do — a QR code scanned in the 115 app — and uses the web API those apps use
/// (webapi.115.com). Both address everything by numeric id, the root being "0"; FileFluss
/// addresses by path, so the client keeps a path → entry cache filled from listings.</para>
///
/// <para>115 limits how fast one client may call it and answers a burst with an HTML page and
/// HTTP 405, so calls are spaced out.</para>
/// </summary>
internal sealed class Cloud115ApiClient
{
    // MARK: - Hosts

    internal const string OpenApi = "https://proapi.115.com";
    internal const string PassportApi = "https://passportapi.115.com";
    internal const string QrApi = "https://qrcodeapi.115.com";
    internal const string WebApi = "https://webapi.115.com";

    /// <summary>Where to create an Open Platform app and find its AppID.</summary>
    public const string OpenPlatformUrl = "https://open.115.com";

    /// <summary>115 hands out download links only to clients that look like its own, and binds each link to the User-Agent that asked for it.</summary>
    internal const string UserAgent = "Mozilla/5.0 115Browser/" + Cloud115Crypto.UploadAppVersion;

    /// <summary>What 115's own clients send when they start an upload.</summary>
    internal const string UploadUserAgent = "Mozilla/5.0 115disk/" + Cloud115Crypto.UploadAppVersion
        + " 115Browser/" + Cloud115Crypto.UploadAppVersion + " 115wangpan_android/" + Cloud115Crypto.UploadAppVersion;

    /// <summary>
    /// Which of 115's own app sessions the QR sign-in takes over. A sign-in ends that app's
    /// earlier session on the same account, so it's one people rarely use: the Alipay mini program.
    /// </summary>
    internal const string CookieLoginApp = "alipaymini";

    /// <summary>The Open Platform serves at most this many entries per page.</summary>
    internal const int PageSize = 1150;

    /// <summary>Files from this size up go to OSS in parts.</summary>
    internal const long MultipartThreshold = 256L * 1024 * 1024;

    internal const long MinimumPartSize = 20L * 1024 * 1024;

    private static readonly TimeSpan RefreshMargin = TimeSpan.FromMinutes(5);

    // MARK: - State

    private readonly HttpClient _http;
    private readonly Action<Cloud115Credentials> _persist;
    private readonly Lock _gate = new();
    private readonly SemaphoreSlim _refreshGate = new(1, 1);
    private readonly ConcurrentDictionary<string, Cloud115Entry> _pathCache = new(StringComparer.Ordinal) { ["/"] = Cloud115Entry.Root };
    private Cloud115Credentials _credentials;
    private DateTimeOffset _nextRequestSlot = DateTimeOffset.MinValue;

    /// <summary><c>user_id</c> and <c>userkey</c> for the cookie upload, fetched once.</summary>
    private (string UserId, string UserKey)? _uploadIdentity;

    /// <param name="persist">Called with every refreshed credential set before it is used: each Open Platform refresh spends the old refresh token.</param>
    public Cloud115ApiClient(HttpClient http, Cloud115Credentials credentials, Action<Cloud115Credentials> persist)
    {
        _http = http;
        _credentials = credentials;
        _persist = persist;
    }

    /// <summary>Waits between calls and before retries; tests make it instant.</summary>
    internal Func<TimeSpan, CancellationToken, Task> Delay { get; set; } = Task.Delay;

    /// <summary><see cref="MultipartThreshold"/>; tests lower it.</summary>
    internal long MultipartThresholdBytes { get; set; } = MultipartThreshold;

    /// <summary><see cref="MinimumPartSize"/>; tests lower it.</summary>
    internal long MinimumPartBytes { get; set; } = MinimumPartSize;

    /// <summary>Minimum time between two API calls.</summary>
    internal TimeSpan RequestSpacing { get; set; } = TimeSpan.FromMilliseconds(400);

    public Cloud115Credentials Credentials
    {
        get
        {
            lock (_gate)
            {
                return _credentials;
            }
        }
    }

    // MARK: - QR sign-in

    /// <summary>Starts a sign-in. With an AppID it's the Open Platform's device-code flow (PKCE, no secret); without, 115's own QR sign-in.</summary>
    public static async Task<Cloud115QrCode> BeginQrLoginAsync(HttpClient http, string? appId, CancellationToken cancellationToken)
    {
        appId = appId?.Trim();
        if (!string.IsNullOrEmpty(appId))
        {
            var verifier = Base64Url(RandomNumberGenerator.GetBytes(48));
            var challenge = Base64Url(SHA256.HashData(Encoding.UTF8.GetBytes(verifier)));
            var json = await PostFormAsync(
                http,
                $"{PassportApi}/open/authDeviceCode",
                [("client_id", appId), ("code_challenge", challenge), ("code_challenge_method", "sha256")],
                cancellationToken).ConfigureAwait(false);
            return QrCode(PassportData(json), appId, verifier);
        }

        var token = await GetJsonAsync(http, $"{QrApi}/api/1.0/web/1.0/token/", null, cancellationToken).ConfigureAwait(false);
        return QrCode(PassportData(token), null, null);
    }

    private static Cloud115QrCode QrCode(JsonElement data, string? appId, string? verifier)
    {
        if (Str(data, "uid") is not { Length: > 0 } uid || Str(data, "time") is not { } time ||
            Str(data, "sign") is not { } sign || Str(data, "qrcode") is not { } content)
        {
            throw CloudProviderException.InvalidResponse();
        }

        byte[]? png;
        try
        {
            png = QrCodeImage.Png(content);
        }
        catch (ArgumentException)
        {
            png = null;
        }

        return new Cloud115QrCode(uid, time, sign, content, png, appId, verifier);
    }

    /// <summary>
    /// Waits until the code was scanned and confirmed in the 115 app, then signs in. Throws
    /// when the code expires or the sign-in is declined.
    /// </summary>
    public static async Task<Cloud115Credentials> CompleteQrLoginAsync(
        HttpClient http,
        Cloud115QrCode qr,
        Func<TimeSpan, CancellationToken, Task> delay,
        CancellationToken cancellationToken)
    {
        var deadline = DateTimeOffset.UtcNow.AddMinutes(5);
        var confirmed = false;
        while (!confirmed)
        {
            cancellationToken.ThrowIfCancellationRequested();
            if (DateTimeOffset.UtcNow >= deadline)
            {
                throw QrExpired();
            }

            var url = $"{QrApi}/get/status/?{FormEncode([
                ("uid", qr.Uid), ("time", qr.Time), ("sign", qr.Sign),
                ("_", DateTimeOffset.UtcNow.ToUnixTimeSeconds().ToString(CultureInfo.InvariantCulture)),
            ])}";
            JsonElement json;
            try
            {
                // A long poll: 115 answers when the status changes or its own timeout runs out.
                json = await GetJsonAsync(http, url, TimeSpan.FromSeconds(45), cancellationToken).ConfigureAwait(false);
            }
            catch (CloudProviderException e) when (e.Kind == CloudErrorKind.NetworkError && e.InnerException is TimeoutException)
            {
                continue;
            }

            if (I64(json, "state") == 0)
            {
                throw QrExpired();
            }

            var status = Obj(json, "data") is { } data ? I64(data, "status") ?? 0 : 0;
            switch (status)
            {
                case 2:
                    confirmed = true;
                    break;
                case -1:
                    throw QrExpired();
                case -2:
                    throw CloudProviderException.CommandFailed(Localization.L("The sign-in was declined in the 115 app."));
                default:
                    // Waiting or scanned; 115 may answer at once, so don't spin.
                    await delay(TimeSpan.FromSeconds(1), cancellationToken).ConfigureAwait(false);
                    break;
            }
        }

        if (qr.AppId is { } appId && qr.CodeVerifier is { } verifier)
        {
            var json = await PostFormAsync(http, $"{PassportApi}/open/deviceCodeToToken", [("uid", qr.Uid), ("code_verifier", verifier)], cancellationToken).ConfigureAwait(false);
            var data = PassportData(json);
            if (Str(data, "access_token") is not { } access || Str(data, "refresh_token") is not { } refresh)
            {
                throw CloudProviderException.InvalidResponse();
            }

            var credentials = new Cloud115Credentials
            {
                Kind = Cloud115Kind.OpenPlatform,
                AppId = appId,
                AccessToken = access,
                RefreshToken = refresh,
                ExpiresAt = DateTimeOffset.UtcNow.AddSeconds(I64(data, "expires_in") ?? 7200),
            };
            try
            {
                var client = new Cloud115ApiClient(http, credentials, _ => { }) { Delay = delay };
                var user = await client.OpenUserIdentityAsync(cancellationToken).ConfigureAwait(false);
                credentials = credentials with { UserId = user.Id, UserName = user.Name };
            }
            catch (CloudProviderException)
            {
                // The name is only for the account's label.
            }

            return credentials;
        }

        var login = await PostFormAsync(
            http,
            $"{PassportApi}/app/1.0/{CookieLoginApp}/1.0/login/qrcode",
            [("account", qr.Uid), ("app", CookieLoginApp)],
            cancellationToken).ConfigureAwait(false);
        var loginData = PassportData(login);
        if (Obj(loginData, "cookie") is not { } cookie ||
            Str(cookie, "UID") is not { } uidCookie || Str(cookie, "CID") is not { } cid || Str(cookie, "SEID") is not { } seid)
        {
            throw CloudProviderException.InvalidResponse();
        }

        var kid = Str(cookie, "KID") ?? string.Empty;
        return new Cloud115Credentials
        {
            Kind = Cloud115Kind.Cookie,
            Cookie = $"UID={uidCookie}; CID={cid}; SEID={seid}; KID={kid}",
            UserId = Str(loginData, "user_id") ?? string.Empty,
            UserName = Str(loginData, "user_name") ?? string.Empty,
        };
    }

    private static CloudProviderException QrExpired()
        => CloudProviderException.CommandFailed(Localization.L("The QR code expired before it was confirmed. Try again for a new one."));

    /// <summary>Passport and QR endpoints: <c>state</c> 1 and <c>code</c> 0 when it worked.</summary>
    private static JsonElement PassportData(JsonElement json)
    {
        var code = I64(json, "code") ?? 0;
        var state = !json.TryGetProperty("state", out var stateValue) || Truthy(stateValue);
        if (code != 0 || !state)
        {
            var message = Str(json, "message") ?? Str(json, "error") ?? string.Empty;
            SupportLogger.Shared.Log($"[115] passport error {code}: {message}", "115", LogLevel.Error);
            if (IsAuthCode(code))
            {
                throw CloudProviderException.NotAuthenticated();
            }

            throw CloudProviderException.CommandFailed(message.Length == 0 ? Localization.L("115 reported error {0}.", code) : message);
        }

        return Obj(json, "data") ?? throw CloudProviderException.InvalidResponse();
    }

    // MARK: - Token refresh (Open Platform)

    private async Task RefreshIfNeededAsync(CancellationToken cancellationToken)
    {
        var current = Credentials;
        if (current.Kind != Cloud115Kind.OpenPlatform || DateTimeOffset.UtcNow < current.ExpiresAt - RefreshMargin)
        {
            return;
        }

        await RefreshAsync(current.AccessToken, cancellationToken).ConfigureAwait(false);
    }

    /// <summary>
    /// Replaces <paramref name="staleToken"/> unless another caller already did. One refresh at
    /// a time: 115's refresh tokens are single-use, and a second refresh with the same one
    /// would end the sign-in.
    /// </summary>
    private async Task RefreshAsync(string staleToken, CancellationToken cancellationToken)
    {
        await _refreshGate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            var current = Credentials;
            if (current.AccessToken != staleToken)
            {
                return;
            }

            if (current.RefreshToken.Length == 0)
            {
                throw CloudProviderException.NotAuthenticated();
            }

            // Not the caller's token: abandoning a refresh 115 already carried out would lose the new pair for good.
            var json = await PostFormAsync(_http, $"{PassportApi}/open/refreshToken", [("refresh_token", current.RefreshToken)], CancellationToken.None).ConfigureAwait(false);
            var data = PassportData(json);
            if (Str(data, "access_token") is not { } access || Str(data, "refresh_token") is not { } refresh)
            {
                throw CloudProviderException.InvalidResponse();
            }

            var refreshed = current with
            {
                AccessToken = access,
                RefreshToken = refresh,
                ExpiresAt = DateTimeOffset.UtcNow.AddSeconds(I64(data, "expires_in") ?? 7200),
            };
            lock (_gate)
            {
                _credentials = refreshed;
            }

            // Stored before anything else uses the new pair: the old refresh token is spent.
            _persist(refreshed);
            SupportLogger.Shared.Log("[115] Access token refreshed", "115");
        }
        finally
        {
            _refreshGate.Release();
        }
    }

    // MARK: - Account

    internal async Task<(string Id, string Name)> OpenUserIdentityAsync(CancellationToken cancellationToken)
    {
        var user = await OpenUserInfoAsync(cancellationToken).ConfigureAwait(false);
        return (Str(user, "user_id") ?? string.Empty, Str(user, "user_name") ?? string.Empty);
    }

    private async Task<JsonElement> OpenUserInfoAsync(CancellationToken cancellationToken)
        => await OpenCallAsync(HttpMethod.Get, "/open/user/info", [], null, cancellationToken).ConfigureAwait(false) is { ValueKind: JsonValueKind.Object } data
            ? data
            : throw CloudProviderException.InvalidResponse();

    public async Task<CloudStorageQuota?> StorageQuotaAsync(CancellationToken cancellationToken)
    {
        JsonElement? space;
        if (Credentials.Kind == Cloud115Kind.OpenPlatform)
        {
            space = Obj(await OpenUserInfoAsync(cancellationToken).ConfigureAwait(false), "rt_space_info");
        }
        else
        {
            var (json, _) = await CookieCallAsync(HttpMethod.Get, $"{WebApi}/files/index_info", [], null, true, cancellationToken).ConfigureAwait(false);
            space = Obj(json, "data") is { } data ? Obj(data, "space_info") : null;
        }

        if (space is not { } info)
        {
            return null;
        }

        long? Size(string key) => Obj(info, key) is { } value ? I64(value, "size") : null;
        if (Size("all_use") is not { } used)
        {
            return null;
        }

        return new CloudStorageQuota(used, Size("all_total") is > 0 and var total ? total : null);
    }

    // MARK: - Listing

    public async Task<IReadOnlyList<CloudFileItem>> ListFolderAsync(string path, CancellationToken cancellationToken)
    {
        var normalized = CloudPath.Normalize(path);
        var folder = await ResolveFolderAsync(normalized, cancellationToken).ConfigureAwait(false);
        var entries = await ListEntriesAsync(folder.Id, cancellationToken).ConfigureAwait(false);
        foreach (var entry in entries)
        {
            _pathCache[CloudPath.Combine(normalized, entry.Name)] = entry;
        }

        _pathCache.RetainPathChildren(normalized, entries.Select(e => e.Name).ToHashSet(StringComparer.Ordinal));
        return entries.Select(e => e.ToItem(normalized)).ToList();
    }

    /// <summary>Every entry directly inside the folder <paramref name="folderId"/>, all pages.</summary>
    private async Task<List<Cloud115Entry>> ListEntriesAsync(string folderId, CancellationToken cancellationToken)
    {
        var all = new List<Cloud115Entry>();
        var offset = 0;
        var guard = new PageGuard("115 listing");
        while (true)
        {
            cancellationToken.ThrowIfCancellationRequested();
            guard.Count();
            var page = offset.ToString(CultureInfo.InvariantCulture);
            var size = PageSize.ToString(CultureInfo.InvariantCulture);
            (List<Cloud115Entry> Entries, int Total, int Consumed) result;
            if (Credentials.Kind == Cloud115Kind.OpenPlatform)
            {
                var json = await OpenEnvelopeAsync(
                    HttpMethod.Get,
                    "/open/ufile/files",
                    [("cid", folderId), ("limit", size), ("offset", page), ("show_dir", "1"), ("cur", "1"), ("asc", "1"), ("o", "file_name")],
                    null,
                    [],
                    cancellationToken).ConfigureAwait(false);
                result = OpenListingPage(json, folderId);
            }
            else
            {
                var (json, _) = await CookieCallAsync(
                    HttpMethod.Get,
                    $"{WebApi}/files",
                    [
                        ("aid", "1"), ("cid", folderId), ("o", "file_name"), ("asc", "1"), ("offset", page), ("show_dir", "1"),
                        ("limit", size), ("snap", "0"), ("natsort", "0"), ("record_open_time", "1"), ("format", "json"), ("fc_mix", "0"),
                    ],
                    null,
                    true,
                    cancellationToken).ConfigureAwait(false);
                result = CookieListingPage(json, folderId);
            }

            all.AddRange(result.Entries);
            offset += result.Consumed;
            if (result.Consumed == 0 || offset >= result.Total)
            {
                break;
            }
        }

        return all;
    }

    /// <summary>
    /// One page of <c>/open/ufile/files</c>. 115 answers a folder id it doesn't know with the
    /// root instead, which would make a deleted folder look like it holds the whole drive — so
    /// the answer's <c>cid</c> must match.
    /// </summary>
    internal static (List<Cloud115Entry> Entries, int Total, int Consumed) OpenListingPage(JsonElement json, string folderId)
    {
        if (Str(json, "cid") is { } cid && cid != folderId)
        {
            throw CloudProviderException.NotFound(folderId);
        }

        var items = ListingItems(json);
        var entries = new List<Cloud115Entry>();
        foreach (var item in items)
        {
            // In the recycle bin or deleted: not part of the folder.
            if (Str(item, "aid") is { } aid && aid != "1")
            {
                continue;
            }

            if (Str(item, "fid") is not { } id || Str(item, "fn") is not { } name)
            {
                throw CloudProviderException.InvalidResponse();
            }

            var modified = (I64(item, "upt") ?? I64(item, "uet")) is { } seconds ? DateTimeOffset.FromUnixTimeSeconds(seconds) : (DateTimeOffset?)null;
            entries.Add(new Cloud115Entry(
                id,
                name,
                Str(item, "fc") == "0",
                I64(item, "fs") ?? 0,
                Str(item, "pc") ?? string.Empty,
                Str(item, "sha1") ?? string.Empty,
                modified));
        }

        return (entries, (int)(I64(json, "count") ?? items.Count), items.Count);
    }

    /// <summary>One page of <c>webapi.115.com/files</c>. A folder carries its own id in <c>cid</c> and no <c>fid</c>; a file has a <c>fid</c>, and <c>cid</c> is its folder.</summary>
    internal static (List<Cloud115Entry> Entries, int Total, int Consumed) CookieListingPage(JsonElement json, string folderId)
    {
        if (Str(json, "cid") is { } cid && cid != folderId)
        {
            throw CloudProviderException.NotFound(folderId);
        }

        var items = ListingItems(json);
        var entries = new List<Cloud115Entry>();
        foreach (var item in items)
        {
            if (Str(item, "n") is not { } name)
            {
                throw CloudProviderException.InvalidResponse();
            }

            var fileId = Str(item, "fid") ?? string.Empty;
            var isFolder = fileId.Length == 0;
            var id = isFolder ? Str(item, "cid") : fileId;
            if (id is null)
            {
                throw CloudProviderException.InvalidResponse();
            }

            entries.Add(new Cloud115Entry(
                id,
                name,
                isFolder,
                I64(item, "s") ?? 0,
                Str(item, "pc") ?? string.Empty,
                Str(item, "sha") ?? string.Empty,
                CookieDate(item)));
        }

        return (entries, (int)(I64(json, "count") ?? entries.Count), items.Count);
    }

    private static List<JsonElement> ListingItems(JsonElement json)
    {
        if (!json.TryGetProperty("data", out var data) || data.ValueKind != JsonValueKind.Array)
        {
            throw CloudProviderException.InvalidResponse();
        }

        var items = data.EnumerateArray().ToList();
        return items.All(i => i.ValueKind == JsonValueKind.Object) ? items : throw CloudProviderException.InvalidResponse();
    }

    private static readonly TimeSpan ChinaOffset = TimeSpan.FromHours(8);

    /// <summary><c>te</c> (seconds) when present; otherwise <c>t</c>, which is seconds for a folder but "yyyy-MM-dd HH:mm" in China's time for a file.</summary>
    internal static DateTimeOffset? CookieDate(JsonElement item)
    {
        foreach (var key in (string[])["te", "t", "tp"])
        {
            if (Str(item, key) is not { Length: > 0 } raw)
            {
                continue;
            }

            if (long.TryParse(raw, NumberStyles.Integer, CultureInfo.InvariantCulture, out var seconds))
            {
                return DateTimeOffset.FromUnixTimeSeconds(seconds);
            }

            if (DateTime.TryParseExact(raw, "yyyy-MM-dd HH:mm", CultureInfo.InvariantCulture, DateTimeStyles.None, out var local))
            {
                return new DateTimeOffset(local, ChinaOffset);
            }
        }

        return null;
    }

    public async Task<CloudFileItem> GetFileMetadataAsync(string path, CancellationToken cancellationToken)
    {
        var normalized = CloudPath.Normalize(path);
        var entry = await ResolveEntryAsync(normalized, cancellationToken).ConfigureAwait(false);
        return entry.ToItem(CloudPath.Parent(normalized));
    }

    // MARK: - Download

    public async Task DownloadAsync(string remotePath, string localPath, ByteProgress? onBytes, CancellationToken cancellationToken)
    {
        var entry = await ResolveEntryAsync(CloudPath.Normalize(remotePath), cancellationToken).ConfigureAwait(false);
        if (entry.IsFolder || entry.PickCode.Length == 0)
        {
            throw CloudProviderException.NotFound(remotePath);
        }

        var (url, cookies) = await DownloadUrlAsync(entry.PickCode, cancellationToken).ConfigureAwait(false);
        using var request = new HttpRequestMessage(HttpMethod.Get, url);
        request.Headers.TryAddWithoutValidation("User-Agent", UserAgent);
        if (cookies is not null)
        {
            request.Headers.TryAddWithoutValidation("Cookie", cookies);
        }

        using var response = await _http.SendTransferAsync(request, cancellationToken).ConfigureAwait(false);
        if (!response.IsSuccessStatusCode)
        {
            SupportLogger.Shared.Log($"[115] download HTTP {(int)response.StatusCode}", "115", LogLevel.Error);
            throw CloudHttp.StatusError(response.StatusCode, remotePath);
        }

        await HttpTransfer.SaveToFileAsync(response, localPath, onBytes, cancellationToken).ConfigureAwait(false);
    }

    /// <summary>A link for one file, and the cookies to fetch it with (cookie sign-in only). The link only works with <see cref="UserAgent"/>.</summary>
    private async Task<(Uri Url, string? Cookies)> DownloadUrlAsync(string pickCode, CancellationToken cancellationToken)
    {
        string? link;
        string? cookies = null;
        if (Credentials.Kind == Cloud115Kind.OpenPlatform)
        {
            var data = await OpenCallAsync(HttpMethod.Post, "/open/ufile/downurl", [], [("pick_code", pickCode)], cancellationToken).ConfigureAwait(false);
            link = FirstDownloadLink(data);
        }
        else
        {
            var key = Cloud115Crypto.M115Key();
            var payload = JsonSerializer.SerializeToUtf8Bytes(new Dictionary<string, string> { ["pickcode"] = pickCode });
            var encoded = Cloud115Crypto.M115Encode(payload, key);
            var (json, answer) = await CookieCallAsync(
                HttpMethod.Post,
                $"{OpenApi}/app/chrome/downurl",
                [("t", DateTimeOffset.UtcNow.ToUnixTimeSeconds().ToString(CultureInfo.InvariantCulture))],
                [("data", encoded)],
                true,
                cancellationToken).ConfigureAwait(false);
            var wrapped = Str(json, "data") ?? throw CloudProviderException.InvalidResponse();
            var decoded = Cloud115Crypto.M115Decode(wrapped, key);
            link = FirstDownloadLink(Parse(decoded));

            cookies = Credentials.Cookie;
            foreach (var setCookie in answer.SetCookies)
            {
                var pair = setCookie.Split(';', 2)[0].Trim();
                if (pair.Contains('=', StringComparison.Ordinal))
                {
                    cookies += "; " + pair;
                }
            }
        }

        if (link is null || !Uri.TryCreate(link, UriKind.Absolute, out var url))
        {
            throw CloudProviderException.CommandFailed(Localization.L("115 didn't give a download link for this file."));
        }

        return (url, cookies);
    }

    /// <summary><c>{ "&lt;file id&gt;": { "url": { "url": "…" } } }</c>, the same in both APIs.</summary>
    internal static string? FirstDownloadLink(JsonElement? data)
    {
        if (data is not { ValueKind: JsonValueKind.Object } byId)
        {
            return null;
        }

        foreach (var property in byId.EnumerateObject())
        {
            var info = property.Value;
            if (info.ValueKind != JsonValueKind.Object)
            {
                continue;
            }

            if (Obj(info, "url") is { } url && Str(url, "url") is { Length: > 0 } nested)
            {
                return nested;
            }

            if (Str(info, "url") is { } plain && plain.StartsWith("http", StringComparison.Ordinal))
            {
                return plain;
            }
        }

        return null;
    }

    // MARK: - Upload

    /// <summary>
    /// 115 keeps two files of the same name side by side, so a replacement uploads first and
    /// removes the old file only once the new one is stored. Uploading starts by sending the
    /// file's SHA-1: when 115 already holds those bytes, that is the whole upload.
    /// </summary>
    public async Task UploadAsync(string localPath, string remotePath, ByteProgress? onBytes, CancellationToken cancellationToken)
    {
        var path = CloudPath.Normalize(remotePath);
        var name = CloudPath.Name(path);
        var parent = await ResolveFolderAsync(CloudPath.Parent(path), cancellationToken).ConfigureAwait(false);
        var before = await ListEntriesAsync(parent.Id, cancellationToken).ConfigureAwait(false);
        var existing = before.FirstOrDefault(e => e.Name == name);
        if (existing is { IsFolder: true })
        {
            throw CloudProviderException.CommandFailed(Localization.L("A folder named “{0}” is already there.", name));
        }

        var digest = await Task.Run(() => DigestOf(localPath, cancellationToken), cancellationToken).ConfigureAwait(false);
        var target = $"U_1_{parent.Id}";
        var signKey = string.Empty;
        var signValue = string.Empty;
        var init = default(JsonElement);
        for (var round = 0; round < 4; round++)
        {
            init = await InitUploadAsync(name, digest, target, signKey, signValue, cancellationToken).ConfigureAwait(false);
            var check = I64(init, "status") ?? 0;
            if (check is not (6 or 7 or 8) || Str(init, "sign_key") is not { } key || Str(init, "sign_check") is not { } range)
            {
                break;
            }

            signKey = key;
            signValue = await Task.Run(() => Sha1OfRange(localPath, range, cancellationToken), cancellationToken).ConfigureAwait(false);
        }

        var status = I64(init, "status") ?? 0;
        var newId = Str(init, "file_id") ?? Str(init, "fileid");
        if (status == 2)
        {
            onBytes?.Invoke(digest.Size);
        }
        else
        {
            if (Str(init, "bucket") is not { } bucket || Str(init, "object") is not { } objectKey)
            {
                var message = Str(init, "statusmsg") ?? Str(init, "message") ?? string.Empty;
                throw CloudProviderException.CommandFailed(message.Length == 0 ? Localization.L("115 didn't accept the upload.") : message);
            }

            var callback = FirstObject(init.TryGetProperty("callback", out var callbackValue) ? callbackValue : null);
            var result = await OssUploadAsync(
                localPath,
                digest.Size,
                bucket,
                objectKey,
                callback is { } c ? Str(c, "callback") ?? string.Empty : string.Empty,
                callback is { } v ? Str(v, "callback_var") ?? string.Empty : string.Empty,
                onBytes,
                cancellationToken).ConfigureAwait(false);
            if (Obj(result, "data") is { } data && Str(data, "file_id") is { } stored)
            {
                newId = stored;
            }
        }

        // Find what was stored and give it the place of the old file.
        var after = await ListEntriesAsync(parent.Id, cancellationToken).ConfigureAwait(false);
        var previous = before.Select(e => e.Id).ToHashSet(StringComparer.Ordinal);
        var uploaded = after.FirstOrDefault(e => !string.IsNullOrEmpty(newId) && e.Id == newId && e.Id != existing?.Id)
            ?? after.FirstOrDefault(e => !previous.Contains(e.Id) && e.Name == name)
            ?? after.FirstOrDefault(e => !previous.Contains(e.Id) && string.Equals(e.Sha1, digest.Sha1, StringComparison.OrdinalIgnoreCase));
        if (existing is not null && uploaded is not null && uploaded.Id != existing.Id)
        {
            await DeleteIdsAsync([existing.Id], parent.Id, cancellationToken).ConfigureAwait(false);
        }

        if (uploaded is not null && uploaded.Name != name)
        {
            await RenameIdAsync(uploaded.Id, name, cancellationToken).ConfigureAwait(false);
        }

        _pathCache.RemovePathSubtree(path);
        if (uploaded is not null)
        {
            _pathCache[path] = uploaded with { Name = name };
        }
    }

    /// <param name="Sha1">Upper-case SHA-1 of the whole file.</param>
    /// <param name="PreId">Upper-case SHA-1 of the first 128 KiB.</param>
    internal sealed record Digest(long Size, string Sha1, string PreId);

    internal static Digest DigestOf(string localPath, CancellationToken cancellationToken = default)
    {
        const int headLength = 128 * 1024;
        using var whole = IncrementalHash.CreateHash(HashAlgorithmName.SHA1);
        using var head = IncrementalHash.CreateHash(HashAlgorithmName.SHA1);
        using var file = new FileStream(localPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, HttpTransfer.BufferSize);
        var buffer = new byte[4 * 1024 * 1024];
        long size = 0;
        int read;
        while ((read = file.Read(buffer, 0, buffer.Length)) > 0)
        {
            // A multi-GB file takes a while; cancelling the upload stops it here.
            cancellationToken.ThrowIfCancellationRequested();
            whole.AppendData(buffer, 0, read);
            if (size < headLength)
            {
                head.AppendData(buffer, 0, (int)Math.Min(read, headLength - size));
            }

            size += read;
        }

        return new Digest(size, Convert.ToHexString(whole.GetHashAndReset()), Convert.ToHexString(head.GetHashAndReset()));
    }

    /// <summary>
    /// SHA-1 of the bytes <c>a</c> to <c>b</c>, both included, for 115's second check — of the
    /// part of that range the file has. Hashed through a fixed buffer: the range comes from
    /// the server, and allocating whatever it names could ask for gigabytes (or more than an
    /// array can hold).
    /// </summary>
    internal static string Sha1OfRange(string localPath, string range, CancellationToken cancellationToken = default)
    {
        var bounds = range.Split('-');
        if (bounds.Length != 2 ||
            !long.TryParse(bounds[0], NumberStyles.Integer, CultureInfo.InvariantCulture, out var start) ||
            !long.TryParse(bounds[1], NumberStyles.Integer, CultureInfo.InvariantCulture, out var end) ||
            start < 0 ||
            end < start)
        {
            throw CloudProviderException.InvalidResponse();
        }

        using var file = new FileStream(localPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA1);
        var remaining = Math.Max(0, Math.Min(end, file.Length - 1) - start + 1);
        if (remaining > 0)
        {
            file.Seek(start, SeekOrigin.Begin);
            var buffer = new byte[(int)Math.Min(remaining, 1024 * 1024)];
            int read;
            while (remaining > 0 && (read = file.Read(buffer, 0, (int)Math.Min(buffer.Length, remaining))) > 0)
            {
                cancellationToken.ThrowIfCancellationRequested();
                hash.AppendData(buffer, 0, read);
                remaining -= read;
            }
        }

        return Convert.ToHexString(hash.GetHashAndReset());
    }

    private async Task<JsonElement> InitUploadAsync(string name, Digest digest, string target, string signKey, string signValue, CancellationToken cancellationToken)
    {
        var size = digest.Size.ToString(CultureInfo.InvariantCulture);
        if (Credentials.Kind == Cloud115Kind.OpenPlatform)
        {
            var form = new List<(string, string)>
            {
                ("file_name", name), ("file_size", size), ("target", target), ("fileid", digest.Sha1), ("preid", digest.PreId), ("topupload", "0"),
            };
            if (signKey.Length > 0)
            {
                form.Add(("sign_key", signKey));
                form.Add(("sign_val", signValue));
            }

            // A second check arrives as an error envelope with its data.
            var json = await OpenEnvelopeAsync(HttpMethod.Post, "/open/upload/init", [], form, [700, 701, 702], cancellationToken).ConfigureAwait(false);
            return FirstObject(json.TryGetProperty("data", out var data) ? data : null)
                ?? throw CloudProviderException.CommandFailed(Str(json, "message") ?? Localization.L("115 didn't accept the upload."));
        }

        var identity = await CookieUploadIdentityAsync(cancellationToken).ConfigureAwait(false);
        // In seconds: k_ec holds it in four bytes, and 115 checks it.
        var timestamp = DateTimeOffset.UtcNow.ToUnixTimeSeconds().ToString(CultureInfo.InvariantCulture);
        var fields = CookieInitForm(identity.UserId, identity.UserKey, name, size, digest.Sha1, target, signKey, signValue, timestamp);
        var body = Cloud115Crypto.EcEncrypt(Encoding.UTF8.GetBytes(FormEncode(fields)));
        var url = $"https://uplb.115.com/4.0/initupload.php?k_ec={Uri.EscapeDataString(Cloud115Crypto.EcToken(long.Parse(timestamp, CultureInfo.InvariantCulture)))}";
        var cookie = Credentials.Cookie;
        var answer = await SendAsync(
            () =>
            {
                var content = new ByteArrayContent(body);
                content.Headers.ContentType = new MediaTypeHeaderValue("application/x-www-form-urlencoded");
                var request = new HttpRequestMessage(HttpMethod.Post, url) { Content = content };
                request.Headers.TryAddWithoutValidation("User-Agent", UploadUserAgent);
                request.Headers.TryAddWithoutValidation("Cookie", cookie);
                return request;
            },
            idempotent: false,
            cancellationToken).ConfigureAwait(false);
        var result = Parse(Cloud115Crypto.EcDecrypt(answer.Body)) ?? throw CloudProviderException.InvalidResponse();
        var code = I64(result, "statuscode") ?? 0;
        if (code != 0 && code != 701)
        {
            var message = Str(result, "statusmsg") ?? string.Empty;
            SupportLogger.Shared.Log($"[115] initupload {code}: {message}", "115", LogLevel.Error);
            throw CloudProviderException.CommandFailed(message.Length == 0 ? Localization.L("115 reported error {0}.", code) : message);
        }

        return result;
    }

    private async Task<(string UserId, string UserKey)> CookieUploadIdentityAsync(CancellationToken cancellationToken)
    {
        if (_uploadIdentity is { } known)
        {
            return known;
        }

        var (json, _) = await CookieCallAsync(HttpMethod.Get, $"{WebApi}/files/uploadinfo", [], null, true, cancellationToken).ConfigureAwait(false);
        if (Str(json, "user_id") is not { } userId || Str(json, "userkey") is not { Length: > 0 } userKey)
        {
            throw CloudProviderException.InvalidResponse();
        }

        _uploadIdentity = (userId, userKey);
        return (userId, userKey);
    }

    /// <summary>
    /// The cookie sign-in's upload start, laid out as 115's own clients send
    /// it: no appid, the userkey along, the fields sorted by name. Laid out
    /// otherwise, 115 answers "token invalid".
    /// </summary>
    internal static List<(string, string)> CookieInitForm(
        string userId, string userKey, string name, string size, string fileId, string target,
        string signKey, string signValue, string timestamp)
    {
        const string appVersion = Cloud115Crypto.UploadAppVersion;
        var fields = new List<(string, string)>
        {
            ("appversion", appVersion), ("userid", userId), ("userkey", userKey),
            ("filename", name), ("filesize", size), ("fileid", fileId), ("target", target),
            ("sig", Cloud115Crypto.UploadSignature(userId, userKey, fileId, target)),
            ("topupload", "true"), ("t", timestamp),
            ("token", Cloud115Crypto.UploadToken(userId, fileId, size, signKey, signValue, timestamp, appVersion)),
        };
        if (signKey.Length > 0)
        {
            fields.Add(("sign_key", signKey));
            fields.Add(("sign_val", signValue));
        }

        fields.Sort((a, b) => string.CompareOrdinal(a.Item1, b.Item1));
        return fields;
    }

    private sealed record OssToken(string EndpointHost, string AccessKeyId, string AccessKeySecret, string SecurityToken, DateTimeOffset FetchedAt)
    {
        /// <summary>Secrets masked: see <see cref="SecretRecordPrinter"/>.</summary>
        private bool PrintMembers(StringBuilder builder) => SecretRecordPrinter.Print(
            builder,
            (nameof(EndpointHost), EndpointHost),
            (nameof(AccessKeyId), AccessKeyId),
            (nameof(AccessKeySecret), SecretRecordPrinter.Secret(AccessKeySecret)),
            (nameof(SecurityToken), SecretRecordPrinter.Secret(SecurityToken)),
            (nameof(FetchedAt), FetchedAt));
    }

    private async Task<OssToken> OssTokenAsync(CancellationToken cancellationToken)
    {
        JsonElement token;
        if (Credentials.Kind == Cloud115Kind.OpenPlatform)
        {
            token = FirstObject(await OpenCallAsync(HttpMethod.Get, "/open/upload/get_token", [], null, cancellationToken).ConfigureAwait(false))
                ?? throw CloudProviderException.InvalidResponse();
        }
        else
        {
            (token, _) = await CookieCallAsync(HttpMethod.Get, "https://uplb.115.com/3.0/gettoken.php", [], null, false, cancellationToken).ConfigureAwait(false);
        }

        string? Value(string key) => token.EnumerateObject()
            .Where(p => string.Equals(p.Name, key, StringComparison.OrdinalIgnoreCase))
            .Select(p => ValueString(p.Value))
            .FirstOrDefault(v => v is not null);

        if (Value("AccessKeyId") is not { } id || (Value("AccessKeySecret") ?? Value("AccessKeySecrett")) is not { } secret ||
            Value("SecurityToken") is not { } securityToken)
        {
            throw CloudProviderException.CommandFailed(Localization.L("115 didn't give upload credentials."));
        }

        var host = (Value("endpoint") ?? "oss-cn-shenzhen.aliyuncs.com")
            .Replace("https://", string.Empty, StringComparison.Ordinal)
            .Replace("http://", string.Empty, StringComparison.Ordinal)
            .TrimEnd('/');
        return new OssToken(host, id, secret, securityToken, DateTimeOffset.UtcNow);
    }

    /// <summary>
    /// Puts the file into 115's Aliyun OSS bucket. 115 learns of it through the callback OSS
    /// makes when the object is complete; its answer is what OSS returns, and is returned here.
    /// </summary>
    internal async Task<JsonElement> OssUploadAsync(
        string localPath,
        long size,
        string bucket,
        string objectKey,
        string callback,
        string callbackVar,
        ByteProgress? onBytes,
        CancellationToken cancellationToken)
    {
        var token = await OssTokenAsync(cancellationToken).ConfigureAwait(false);
        var callbackHeaders = new Dictionary<string, string>
        {
            ["x-oss-callback"] = Convert.ToBase64String(Encoding.UTF8.GetBytes(callback)),
            ["x-oss-callback-var"] = Convert.ToBase64String(Encoding.UTF8.GetBytes(callbackVar)),
        };

        if (size < MultipartThresholdBytes)
        {
            var (status, body, _) = await OssSendAsync(HttpMethod.Put, bucket, objectKey, null, callbackHeaders, token,
                ProgressStreamContent.FromFile(localPath, onBytes), cancellationToken).ConfigureAwait(false);
            if (OssTokenExpired(status, body))
            {
                token = await OssTokenAsync(cancellationToken).ConfigureAwait(false);
                (status, body, _) = await OssSendAsync(HttpMethod.Put, bucket, objectKey, null, callbackHeaders, token,
                    ProgressStreamContent.FromFile(localPath, null), cancellationToken).ConfigureAwait(false);
            }

            return CallbackResult(status, body);
        }

        // Multipart, in order.
        var (startStatus, startBody, _) = await OssSendAsync(HttpMethod.Post, bucket, objectKey, "uploads", [], token, null, cancellationToken).ConfigureAwait(false);
        CheckOss(startStatus, startBody);
        var uploadId = XmlValue("UploadId", startBody) ?? throw CloudProviderException.InvalidResponse();

        var partSize = Math.Max(MinimumPartBytes, (size + 9_999) / 10_000);
        var etags = new List<string>();
        var progress = new WebDav.HighWaterProgress(onBytes);
        try
        {
            for (var (number, offset) = (1, 0L); offset < size; number++, offset += partSize)
            {
                cancellationToken.ThrowIfCancellationRequested();

                // STS credentials last an hour.
                if (DateTimeOffset.UtcNow - token.FetchedAt > TimeSpan.FromMinutes(45))
                {
                    token = await OssTokenAsync(cancellationToken).ConfigureAwait(false);
                }

                var length = Math.Min(partSize, size - offset);
                var partOffset = offset;
                var subresource = $"partNumber={number.ToString(CultureInfo.InvariantCulture)}&uploadId={uploadId}";

                // A part PUT again replaces the earlier one, so a passing failure is retried.
                var etag = await ChunkRetry.RunAsync(
                    async _ =>
                    {
                        var (status, body, partETag) = await OssSendAsync(HttpMethod.Put, bucket, objectKey, subresource, [], token,
                            new ProgressStreamContent(new FileSliceStream(localPath, partOffset, length), progress.NextAttempt(partOffset), length), cancellationToken).ConfigureAwait(false);
                        if (OssTokenExpired(status, body))
                        {
                            token = await OssTokenAsync(cancellationToken).ConfigureAwait(false);
                            (status, body, partETag) = await OssSendAsync(HttpMethod.Put, bucket, objectKey, subresource, [], token,
                                new ProgressStreamContent(new FileSliceStream(localPath, partOffset, length), progress.NextAttempt(partOffset), length), cancellationToken).ConfigureAwait(false);
                        }

                        CheckOssPart(status, body);
                        return partETag ?? throw CloudProviderException.InvalidResponse();
                    },
                    Delay,
                    $"[115] OSS part {number}",
                    "115",
                    cancellationToken).ConfigureAwait(false);
                etags.Add(etag);
            }

            var xml = new StringBuilder("<CompleteMultipartUpload>");
            for (var index = 0; index < etags.Count; index++)
            {
                xml.Append(CultureInfo.InvariantCulture, $"<Part><PartNumber>{index + 1}</PartNumber><ETag>{etags[index]}</ETag></Part>");
            }

            xml.Append("</CompleteMultipartUpload>");
            var complete = new ByteArrayContent(Encoding.UTF8.GetBytes(xml.ToString()));
            complete.Headers.ContentType = new MediaTypeHeaderValue("application/xml");
            var (doneStatus, doneBody, _) = await OssSendAsync(HttpMethod.Post, bucket, objectKey, $"uploadId={uploadId}", callbackHeaders, token, complete, cancellationToken).ConfigureAwait(false);
            return CallbackResult(doneStatus, doneBody);
        }
        catch
        {
            try
            {
                await OssSendAsync(HttpMethod.Delete, bucket, objectKey, $"uploadId={uploadId}", [], token, null, CancellationToken.None).ConfigureAwait(false);
            }
            catch (CloudProviderException)
            {
                // The upload already failed; an unaborted part set expires on its own.
            }

            throw;
        }
    }

    /// <summary>One signed OSS request: its status, body and ETag.</summary>
    private async Task<(int Status, byte[] Body, string? ETag)> OssSendAsync(
        HttpMethod method,
        string bucket,
        string objectKey,
        string? subresource,
        Dictionary<string, string> extraOssHeaders,
        OssToken token,
        HttpContent? content,
        CancellationToken cancellationToken)
    {
        var encodedObject = string.Join('/', objectKey.Split('/').Select(Uri.EscapeDataString));
        var query = subresource is null ? string.Empty : "?" + subresource;
        using var request = new HttpRequestMessage(method, $"https://{bucket}.{token.EndpointHost}/{encodedObject}{query}") { Content = content };
        var date = Cloud115Crypto.HttpDate();
        var ossHeaders = new Dictionary<string, string>(extraOssHeaders) { ["x-oss-security-token"] = token.SecurityToken };
        foreach (var (name, value) in ossHeaders)
        {
            request.Headers.TryAddWithoutValidation(name, value);
        }

        request.Headers.TryAddWithoutValidation("Date", date);
        var contentType = content?.Headers.ContentType?.ToString() ?? string.Empty;
        request.Headers.TryAddWithoutValidation("Authorization", Cloud115Crypto.OssAuthorization(
            method.Method,
            contentType,
            date,
            ossHeaders,
            $"/{bucket}/{objectKey}{query}",
            token.AccessKeyId,
            token.AccessKeySecret));
        using var response = await _http.SendTransferAsync(request, cancellationToken).ConfigureAwait(false);
        var body = await response.Content.ReadAsByteArrayAsync(cancellationToken).ConfigureAwait(false);
        var etag = response.Headers.TryGetValues("ETag", out var values) ? values.FirstOrDefault() : null;
        return ((int)response.StatusCode, body, etag);
    }

    private static bool OssTokenExpired(int status, byte[] body)
        => status == 403 && XmlValue("Code", body) is "SecurityTokenExpired" or "InvalidAccessKeyId";

    /// <summary><see cref="CheckOss"/> for a multipart part, its error tied to the status so a passing one is retried.</summary>
    private static void CheckOssPart(int status, byte[] body)
    {
        try
        {
            CheckOss(status, body);
        }
        catch (CloudProviderException e)
        {
            throw ChunkRetry.FromStatus(e, status);
        }
    }

    private static void CheckOss(int status, byte[] body)
    {
        if (status is >= 200 and < 300)
        {
            return;
        }

        var message = XmlValue("Message", body) ?? XmlValue("Code", body) ?? string.Empty;
        SupportLogger.Shared.Log($"[115] OSS HTTP {status}: {message}", "115", LogLevel.Error);
        if (status == 413)
        {
            throw CloudProviderException.FileTooLarge(0, null);
        }

        throw message.Length == 0 ? CloudProviderException.ServerError(status) : CloudProviderException.CommandFailed(message);
    }

    /// <summary>115's answer to OSS's callback: <c>{"state": true, "data": {…}}</c>.</summary>
    internal static JsonElement CallbackResult(int status, byte[] body)
    {
        CheckOss(status, body);
        JsonElement? json;
        try
        {
            json = Parse(body);
        }
        catch (CloudProviderException)
        {
            json = null;
        }

        if (json is not { } result)
        {
            return JsonSerializer.Deserialize<JsonElement>("{}");
        }

        if (result.TryGetProperty("state", out var state) && !Truthy(state))
        {
            var message = Str(result, "message") ?? Str(result, "error") ?? string.Empty;
            throw CloudProviderException.CommandFailed(message.Length == 0 ? Localization.L("115 didn't accept the upload.") : message);
        }

        return result;
    }

    internal static string? XmlValue(string tag, byte[] body)
    {
        var text = Encoding.UTF8.GetString(body);
        var open = text.IndexOf($"<{tag}>", StringComparison.Ordinal);
        if (open < 0)
        {
            return null;
        }

        var start = open + tag.Length + 2;
        var close = text.IndexOf($"</{tag}>", start, StringComparison.Ordinal);
        return close < 0 ? null : text[start..close];
    }

    // MARK: - Changes

    public async Task CreateFolderAsync(string path, CancellationToken cancellationToken)
    {
        path = CloudPath.Normalize(path);
        try
        {
            if ((await ResolveEntryAsync(path, cancellationToken).ConfigureAwait(false)).IsFolder)
            {
                return;
            }
        }
        catch (CloudProviderException e) when (e.Kind == CloudErrorKind.NotFound)
        {
        }

        var parent = await ResolveFolderAsync(CloudPath.Parent(path), cancellationToken).ConfigureAwait(false);
        var name = CloudPath.Name(path);
        string? newId;
        if (Credentials.Kind == Cloud115Kind.OpenPlatform)
        {
            var data = await OpenCallAsync(HttpMethod.Post, "/open/folder/add", [], [("pid", parent.Id), ("file_name", name)], cancellationToken).ConfigureAwait(false);
            newId = data is { ValueKind: JsonValueKind.Object } created ? Str(created, "file_id") : null;
        }
        else
        {
            var (json, _) = await CookieCallAsync(HttpMethod.Post, $"{WebApi}/files/add", [], [("pid", parent.Id), ("cname", name)], true, cancellationToken).ConfigureAwait(false);
            newId = Str(json, "cid") ?? Str(json, "file_id");
        }

        if (!string.IsNullOrEmpty(newId))
        {
            _pathCache[path] = new Cloud115Entry(newId, name, true, 0, string.Empty, string.Empty, DateTimeOffset.UtcNow);
        }
    }

    /// <summary>To 115's recycle bin, where the user can restore it.</summary>
    public async Task DeleteAsync(string path, CancellationToken cancellationToken)
    {
        path = CloudPath.Normalize(path);
        if (path == "/")
        {
            throw CloudProviderException.CommandFailed(Localization.L("The root folder can't be deleted."));
        }

        var entry = await ResolveEntryAsync(path, cancellationToken).ConfigureAwait(false);
        var parent = await ResolveFolderAsync(CloudPath.Parent(path), cancellationToken).ConfigureAwait(false);
        await DeleteIdsAsync([entry.Id], parent.Id, cancellationToken).ConfigureAwait(false);
        _pathCache.RemovePathSubtree(path);
    }

    private async Task DeleteIdsAsync(IReadOnlyList<string> ids, string parentId, CancellationToken cancellationToken)
    {
        if (Credentials.Kind == Cloud115Kind.OpenPlatform)
        {
            await OpenCallAsync(HttpMethod.Post, "/open/ufile/delete", [], [("file_ids", string.Join(',', ids)), ("parent_id", parentId)], cancellationToken).ConfigureAwait(false);
            return;
        }

        var form = new List<(string, string)> { ("pid", parentId) };
        form.AddRange(ids.Select((id, index) => ($"fid[{index.ToString(CultureInfo.InvariantCulture)}]", id)));
        await CookieCallAsync(HttpMethod.Post, $"{WebApi}/rb/delete", [], form, true, cancellationToken).ConfigureAwait(false);
    }

    public async Task RenameAsync(string path, string newName, CancellationToken cancellationToken)
    {
        path = CloudPath.Normalize(path);
        var entry = await ResolveEntryAsync(path, cancellationToken).ConfigureAwait(false);
        await RenameIdAsync(entry.Id, newName, cancellationToken).ConfigureAwait(false);
        _pathCache.RemovePathSubtree(path);
        _pathCache[CloudPath.Combine(CloudPath.Parent(path), newName)] = entry with { Name = newName };
    }

    private async Task RenameIdAsync(string id, string newName, CancellationToken cancellationToken)
    {
        if (Credentials.Kind == Cloud115Kind.OpenPlatform)
        {
            await OpenCallAsync(HttpMethod.Post, "/open/ufile/update", [], [("file_id", id), ("file_name", newName)], cancellationToken).ConfigureAwait(false);
        }
        else
        {
            await CookieCallAsync(HttpMethod.Post, $"{WebApi}/files/batch_rename", [], [($"files_new_name[{id}]", newName)], true, cancellationToken).ConfigureAwait(false);
        }
    }

    public async Task MoveAsync(string path, string newPath, CancellationToken cancellationToken)
    {
        var source = CloudPath.Normalize(path);
        var destination = CloudPath.Normalize(newPath);
        var entry = await ResolveEntryAsync(source, cancellationToken).ConfigureAwait(false);
        var newName = CloudPath.Name(destination);
        var targetParentPath = CloudPath.Parent(destination);
        if (CloudPath.Parent(source) != targetParentPath)
        {
            var target = await ResolveFolderAsync(targetParentPath, cancellationToken).ConfigureAwait(false);
            if (Credentials.Kind == Cloud115Kind.OpenPlatform)
            {
                await OpenCallAsync(HttpMethod.Post, "/open/ufile/move", [], [("file_ids", entry.Id), ("to_cid", target.Id)], cancellationToken).ConfigureAwait(false);
            }
            else
            {
                await CookieCallAsync(HttpMethod.Post, $"{WebApi}/files/move", [], [("pid", target.Id), ("fid[0]", entry.Id)], true, cancellationToken).ConfigureAwait(false);
            }
        }

        if (entry.Name != newName)
        {
            await RenameIdAsync(entry.Id, newName, cancellationToken).ConfigureAwait(false);
        }

        _pathCache.RemovePathSubtree(source);
        _pathCache[destination] = entry with { Name = newName };
    }

    /// <summary>115's copy names no new id, so the copy is whatever appears in the target folder that wasn't there before.</summary>
    public async Task CopyAsync(string path, string newPath, CancellationToken cancellationToken)
    {
        var source = CloudPath.Normalize(path);
        var destination = CloudPath.Normalize(newPath);
        var entry = await ResolveEntryAsync(source, cancellationToken).ConfigureAwait(false);
        var target = await ResolveFolderAsync(CloudPath.Parent(destination), cancellationToken).ConfigureAwait(false);
        var before = (await ListEntriesAsync(target.Id, cancellationToken).ConfigureAwait(false)).Select(e => e.Id).ToHashSet(StringComparer.Ordinal);
        if (Credentials.Kind == Cloud115Kind.OpenPlatform)
        {
            await OpenCallAsync(HttpMethod.Post, "/open/ufile/copy", [], [("pid", target.Id), ("file_id", entry.Id), ("nodupli", "0")], cancellationToken).ConfigureAwait(false);
        }
        else
        {
            await CookieCallAsync(HttpMethod.Post, $"{WebApi}/files/copy", [], [("pid", target.Id), ("fid[0]", entry.Id)], true, cancellationToken).ConfigureAwait(false);
        }

        var added = (await ListEntriesAsync(target.Id, cancellationToken).ConfigureAwait(false))
            .Where(e => !before.Contains(e.Id) && e.IsFolder == entry.IsFolder)
            .ToList();
        var copy = added.FirstOrDefault(e => e.Name == entry.Name) ?? added.FirstOrDefault()
            ?? throw CloudProviderException.CommandFailed(Localization.L("115 reported the copy as done, but it isn't in the target folder."));
        var newName = CloudPath.Name(destination);
        if (copy.Name != newName)
        {
            await RenameIdAsync(copy.Id, newName, cancellationToken).ConfigureAwait(false);
            copy = copy with { Name = newName };
        }

        _pathCache.RemovePathSubtree(destination);
        _pathCache[destination] = copy;
    }

    // MARK: - Path resolution

    private async Task<Cloud115Entry> ResolveFolderAsync(string path, CancellationToken cancellationToken)
    {
        var entry = await ResolveEntryAsync(path, cancellationToken).ConfigureAwait(false);
        return entry.IsFolder ? entry : throw CloudProviderException.NotFound(path);
    }

    /// <summary>Walks the path from the root, listing each parent once and caching every child it sees on the way.</summary>
    private async Task<Cloud115Entry> ResolveEntryAsync(string path, CancellationToken cancellationToken)
    {
        path = CloudPath.Normalize(path);
        if (_pathCache.TryGetValue(path, out var cached))
        {
            return cached;
        }

        var parentPath = CloudPath.Parent(path);
        var parent = await ResolveFolderAsync(parentPath, cancellationToken).ConfigureAwait(false);
        var name = CloudPath.Name(path);
        var children = await ListEntriesAsync(parent.Id, cancellationToken).ConfigureAwait(false);
        foreach (var child in children)
        {
            _pathCache[CloudPath.Combine(parentPath, child.Name)] = child;
        }

        if (children.FirstOrDefault(c => c.Name == name) is { } match)
        {
            return match;
        }

        _pathCache.RemovePathSubtree(path);
        throw CloudProviderException.NotFound(path);
    }

    // MARK: - HTTP: Open Platform

    /// <summary><c>data</c> of an Open Platform call that has to succeed.</summary>
    private async Task<JsonElement?> OpenCallAsync(HttpMethod method, string path, IReadOnlyList<(string, string)> query, IReadOnlyList<(string, string)>? form, CancellationToken cancellationToken)
    {
        var json = await OpenEnvelopeAsync(method, path, query, form, [], cancellationToken).ConfigureAwait(false);
        return json.TryGetProperty("data", out var data) ? data : null;
    }

    /// <summary>
    /// The whole answer of an Open Platform call. Refreshes ahead of expiry, and once more when
    /// 115 says the token has lapsed (code 99 or 401…).
    /// </summary>
    private async Task<JsonElement> OpenEnvelopeAsync(
        HttpMethod method,
        string path,
        IReadOnlyList<(string, string)> query,
        IReadOnlyList<(string, string)>? form,
        long[] acceptCodes,
        CancellationToken cancellationToken)
    {
        var url = $"{OpenApi}{path}{(query.Count == 0 ? string.Empty : "?" + FormEncode(query))}";
        var refreshed = false;
        while (true)
        {
            await RefreshIfNeededAsync(cancellationToken).ConfigureAwait(false);
            var token = Credentials.AccessToken;
            var answer = await SendAsync(
                () =>
                {
                    var request = new HttpRequestMessage(method, url);
                    request.Headers.Authorization = CloudHttp.Bearer(token);
                    request.Headers.TryAddWithoutValidation("User-Agent", UserAgent);
                    if (form is not null)
                    {
                        request.Content = FormContent(form);
                    }

                    return request;
                },
                method == HttpMethod.Get,
                cancellationToken).ConfigureAwait(false);
            var json = Parse(answer.Body) ?? throw CloudProviderException.InvalidResponse();
            if (json.TryGetProperty("state", out var state) && Truthy(state))
            {
                return json;
            }

            var code = I64(json, "code") ?? I64(json, "errno") ?? 0;
            if (acceptCodes.Contains(code))
            {
                return json;
            }

            if (IsAuthCode(code) && !refreshed)
            {
                refreshed = true;
                SupportLogger.Shared.Log($"[115] {path} → code {code}, refreshing", "115");
                await RefreshAsync(token, cancellationToken).ConfigureAwait(false);
                continue;
            }

            throw ApiError(code, Str(json, "message") ?? Str(json, "error"));
        }
    }

    // MARK: - HTTP: cookie sign-in

    private async Task<(JsonElement Json, Answer Answer)> CookieCallAsync(
        HttpMethod method,
        string url,
        IReadOnlyList<(string, string)> query,
        IReadOnlyList<(string, string)>? form,
        bool checkState,
        CancellationToken cancellationToken)
    {
        var full = query.Count == 0 ? url : $"{url}?{FormEncode(query)}";
        var cookie = Credentials.Cookie;
        var answer = await SendAsync(
            () =>
            {
                var request = new HttpRequestMessage(method, full);
                request.Headers.TryAddWithoutValidation("Cookie", cookie);
                request.Headers.TryAddWithoutValidation("User-Agent", UserAgent);
                request.Headers.TryAddWithoutValidation("Accept", "application/json, text/plain, */*");
                if (form is not null)
                {
                    request.Content = FormContent(form);
                }

                return request;
            },
            method == HttpMethod.Get,
            cancellationToken).ConfigureAwait(false);
        var json = Parse(answer.Body) ?? throw CloudProviderException.InvalidResponse();
        if (checkState && !(json.TryGetProperty("state", out var state) && Truthy(state)))
        {
            var code = I64(json, "errno") ?? I64(json, "errNo") ?? I64(json, "code") ?? 0;
            throw ApiError(code, Str(json, "error") ?? Str(json, "msg") ?? Str(json, "message"));
        }

        return (json, answer);
    }

    // MARK: - HTTP: shared

    internal sealed record Answer(byte[] Body, IReadOnlyList<string> SetCookies)
    {
        /// <summary>Secrets masked: see <see cref="SecretRecordPrinter"/>.</summary>
        private bool PrintMembers(StringBuilder builder) => SecretRecordPrinter.Print(
            builder,
            (nameof(Body), Body),
            (nameof(SetCookies), SecretRecordPrinter.Secret(SetCookies)));
    }

    /// <summary>
    /// Spaced out, and retried after a pause when 115's firewall turns the call away (HTTP 405
    /// with a web page) or it's busy.
    /// </summary>
    private async Task<Answer> SendAsync(Func<HttpRequestMessage> build, bool idempotent, CancellationToken cancellationToken)
    {
        var delay = TimeSpan.FromSeconds(2);
        for (var attempt = 1; ; attempt++)
        {
            await PaceAsync(cancellationToken).ConfigureAwait(false);
            using var request = build();
            using var response = await _http.SendApiAsync(request, cancellationToken).ConfigureAwait(false);
            var status = (int)response.StatusCode;
            if (response.IsSuccessStatusCode)
            {
                var body = await response.Content.ReadAsByteArrayAsync(cancellationToken).ConfigureAwait(false);
                var cookies = response.Headers.TryGetValues("Set-Cookie", out var values) ? values.ToList() : [];
                return new Answer(body, cookies);
            }

            var busy = status is 405 or 429 || (idempotent && status is 500 or 502 or 503 or 504);
            if (busy && attempt < 4)
            {
                SupportLogger.Shared.Log($"[115] HTTP {status}, waiting before retry {attempt}", "115");
                await Delay(delay, cancellationToken).ConfigureAwait(false);
                delay *= 2;
                continue;
            }

            SupportLogger.Shared.Log($"[115] HTTP {status} for {request.RequestUri?.AbsolutePath}", "115", LogLevel.Error);
            throw MapHttpStatus(status);
        }
    }

    private async Task PaceAsync(CancellationToken cancellationToken)
    {
        TimeSpan wait;
        lock (_gate)
        {
            var now = DateTimeOffset.UtcNow;
            var slot = now > _nextRequestSlot ? now : _nextRequestSlot;
            _nextRequestSlot = slot + RequestSpacing;
            wait = slot - now;
        }

        if (wait > TimeSpan.Zero)
        {
            await Delay(wait, cancellationToken).ConfigureAwait(false);
        }
    }

    internal static CloudProviderException MapHttpStatus(int status) => status switch
    {
        401 => CloudProviderException.NotAuthenticated(),
        403 => CloudProviderException.Unauthorized(),
        404 => CloudProviderException.NotFound(string.Empty),
        405 or 429 => CloudProviderException.RateLimited(),
        _ => CloudProviderException.ServerError(status),
    };

    /// <summary>Codes that mean the sign-in no longer holds: 99 and 401… on the Open Platform, 990001 ("login timed out") on the web API.</summary>
    internal static bool IsAuthCode(long code)
        => code is 99 or 990001 || code.ToString(CultureInfo.InvariantCulture).StartsWith("401", StringComparison.Ordinal);

    internal static CloudProviderException ApiError(long code, string? message)
    {
        if (IsAuthCode(code))
        {
            return CloudProviderException.NotAuthenticated();
        }

        message = message?.Trim() ?? string.Empty;
        SupportLogger.Shared.Log($"[115] API error {code}: {message}", "115", LogLevel.Error);
        return CloudProviderException.CommandFailed(message.Length > 0 ? message : Localization.L("115 reported error {0}.", code));
    }

    private static async Task<JsonElement> GetJsonAsync(HttpClient http, string url, TimeSpan? timeout, CancellationToken cancellationToken)
    {
        using var request = new HttpRequestMessage(HttpMethod.Get, url);
        request.Headers.TryAddWithoutValidation("User-Agent", UserAgent);
        using var response = await http.SendApiAsync(request, cancellationToken, timeout ?? TimeSpan.FromSeconds(30)).ConfigureAwait(false);
        if (!response.IsSuccessStatusCode)
        {
            throw MapHttpStatus((int)response.StatusCode);
        }

        return Parse(await response.Content.ReadAsByteArrayAsync(cancellationToken).ConfigureAwait(false)) ?? throw CloudProviderException.InvalidResponse();
    }

    private static async Task<JsonElement> PostFormAsync(HttpClient http, string url, IReadOnlyList<(string, string)> fields, CancellationToken cancellationToken)
    {
        using var request = new HttpRequestMessage(HttpMethod.Post, url) { Content = FormContent(fields) };
        request.Headers.TryAddWithoutValidation("User-Agent", UserAgent);
        using var response = await http.SendApiAsync(request, cancellationToken).ConfigureAwait(false);
        if (!response.IsSuccessStatusCode)
        {
            throw MapHttpStatus((int)response.StatusCode);
        }

        return Parse(await response.Content.ReadAsByteArrayAsync(cancellationToken).ConfigureAwait(false)) ?? throw CloudProviderException.InvalidResponse();
    }

    // MARK: - Encoding

    /// <summary>Form encoding as macOS sends it: everything but unreserved ASCII percent-encoded, spaces as %20.</summary>
    internal static string FormEncode(IEnumerable<(string Key, string Value)> fields)
        => string.Join('&', fields.Select(f => $"{Uri.EscapeDataString(f.Key)}={Uri.EscapeDataString(f.Value)}"));

    private static ByteArrayContent FormContent(IEnumerable<(string Key, string Value)> fields)
    {
        var content = new ByteArrayContent(Encoding.UTF8.GetBytes(FormEncode(fields)));
        content.Headers.ContentType = new MediaTypeHeaderValue("application/x-www-form-urlencoded");
        return content;
    }

    internal static string Base64Url(byte[] data)
        => Convert.ToBase64String(data).Replace('+', '-').Replace('/', '_').TrimEnd('=');

    /// <summary>A JSON object, or null when the bytes aren't one.</summary>
    private static JsonElement? Parse(byte[] body)
    {
        try
        {
            var element = JsonSerializer.Deserialize<JsonElement>(body);
            return element.ValueKind == JsonValueKind.Object ? element : null;
        }
        catch (JsonException)
        {
            return null;
        }
    }

    /// <summary>An object, or the first object of an array: 115 documents several answers as arrays that arrive as objects, and the other way round.</summary>
    internal static JsonElement? FirstObject(JsonElement? value) => value switch
    {
        { ValueKind: JsonValueKind.Object } single => single,
        { ValueKind: JsonValueKind.Array } list => list.EnumerateArray().FirstOrDefault(e => e.ValueKind == JsonValueKind.Object) is { ValueKind: JsonValueKind.Object } first ? first : null,
        _ => null,
    };

    internal static JsonElement? Obj(JsonElement element, string key)
        => element.ValueKind == JsonValueKind.Object && element.TryGetProperty(key, out var value) && value.ValueKind == JsonValueKind.Object ? value : null;

    /// <summary>A string or number property as text — 115 sends ids and sizes either way.</summary>
    internal static string? Str(JsonElement element, string key)
        => element.ValueKind == JsonValueKind.Object && element.TryGetProperty(key, out var value) ? ValueString(value) : null;

    private static string? ValueString(JsonElement value) => value.ValueKind switch
    {
        JsonValueKind.String => value.GetString(),
        JsonValueKind.Number => value.GetRawText(),
        _ => null,
    };

    internal static long? I64(JsonElement element, string key)
    {
        if (element.ValueKind != JsonValueKind.Object || !element.TryGetProperty(key, out var value))
        {
            return null;
        }

        return value.ValueKind switch
        {
            JsonValueKind.Number when value.TryGetInt64(out var number) => number,
            JsonValueKind.Number when value.TryGetDouble(out var real) => (long)real,
            JsonValueKind.String when long.TryParse(value.GetString()?.Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out var parsed) => parsed,
            JsonValueKind.True => 1,
            JsonValueKind.False => 0,
            _ => null,
        };
    }

    internal static bool Truthy(JsonElement value) => value.ValueKind switch
    {
        JsonValueKind.True => true,
        JsonValueKind.Number => value.TryGetDouble(out var number) && number != 0,
        JsonValueKind.String => value.GetString() is "1" || string.Equals(value.GetString(), "true", StringComparison.OrdinalIgnoreCase),
        _ => false,
    };
}
