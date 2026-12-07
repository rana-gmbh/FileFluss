// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Globalization;
using System.Net;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using FileFluss.Core.Diagnostics;
using FileFluss.Core.IO;
using FileFluss.Core.Models;
using FileFluss.Core.Net;

namespace FileFluss.Core.Providers.IDrive;

/// <summary>What an account keeps of its IDrive sign-in (macOS <c>IDriveCredentials</c>).</summary>
internal sealed record IDriveCredentials
{
    /// <summary>The account token IDrive's web app keeps after a sign-in: a JWT that IDrive swaps for a newer one now and then, in a response header.</summary>
    public string AccountToken { get; init; } = string.Empty;

    /// <summary>The sign-in name (IDrive's usernames are email addresses).</summary>
    public string UserName { get; init; } = string.Empty;

    /// <summary>The EVS server holding the account's Cloud Drive, from the token.</summary>
    public string DriveServer { get; init; } = string.Empty;

    /// <summary>Secrets masked: see <see cref="SecretRecordPrinter"/>.</summary>
    private bool PrintMembers(StringBuilder builder) => SecretRecordPrinter.Print(
        builder,
        (nameof(AccountToken), SecretRecordPrinter.Secret(AccountToken)),
        (nameof(UserName), UserName),
        (nameof(DriveServer), DriveServer));
}

/// <summary>
/// IDrive (idrive.com) — the Cloud Drive of a personal IDrive account, not IDrive e2. Port of
/// the macOS <c>IDriveAPIClient</c>.
///
/// <para>IDrive has no public API for it, so this speaks the interface of IDrive's own web app.
/// Sign-in happens on IDrive's login page (it has a captcha), which leaves an account token
/// behind; with it the client asks IDrive's gateway for a Cloud Drive token and then talks to
/// the account's EVS server (<c>https://&lt;server&gt;/evs/v2/…</c>), which addresses
/// everything by path.</para>
///
/// <para>The account token is renewed by IDrive itself: any gateway answer may carry a newer
/// one in its <c>authorization</c> or <c>x-reverse-access-tkn</c> header, which then replaces
/// the stored one.</para>
/// </summary>
internal sealed class IDriveApiClient
{
    internal const string Gateway = "https://www.idrive.com";

    /// <summary>IDrive's own login page, shown in FileFluss's sign-in window.</summary>
    internal static readonly Uri LoginUrl = new("https://www.idrive.com/idrive/login/loginForm");

    /// <summary>Where the web app lives; reaching it means the sign-in is done.</summary>
    internal const string WebAppPathPrefix = "/app";

    internal const string UserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36";

    /// <summary>Files up to this size go up in one request, the way the web app sends them.</summary>
    internal const long SingleRequestLimit = 1024 * 1024;

    private readonly HttpClient _http;
    private readonly Action<IDriveCredentials>? _credentialsChanged;
    private readonly SemaphoreSlim _driveTokenGate = new(1, 1);
    private readonly object _lock = new();
    private IDriveCredentials _credentials;
    private string? _driveToken;

    public IDriveApiClient(HttpClient http, IDriveCredentials credentials, Action<IDriveCredentials>? credentialsChanged = null)
    {
        _http = http;
        _credentials = credentials;
        _credentialsChanged = credentialsChanged;
    }

    /// <summary>Waits between retries; tests make it instant.</summary>
    internal Func<TimeSpan, CancellationToken, Task> Delay { get; set; } = Task.Delay;

    public IDriveCredentials Credentials
    {
        get
        {
            lock (_lock)
            {
                return _credentials;
            }
        }
    }

    // MARK: - Sign-in

    /// <summary>Credentials from the token the login page left behind. The token names the account and its Cloud Drive server.</summary>
    public static IDriveCredentials CredentialsFromAccountToken(string token)
    {
        token = BareToken(token);
        var claims = JwtClaims(token) ?? throw CloudProviderException.InvalidCredentials();
        var server = DriveServer(claims);
        if (server is null)
        {
            var names = string.Join(',', claims.EnumerateObject().Select(p => p.Name).Order(StringComparer.Ordinal));
            SupportLogger.Shared.Log($"[IDrive] token has no drive server; claims: {names}", "idrive", LogLevel.Error);
            throw CloudProviderException.CommandFailed(Localization.L("IDrive didn't say which server holds your Cloud Drive."));
        }

        var name = new[] { "username", "userName", "email", "emailId", "sub", "uid" }
            .Select(key => Str(claims, key))
            .FirstOrDefault(value => !string.IsNullOrEmpty(value)) ?? string.Empty;
        return new IDriveCredentials { AccountToken = token, UserName = name, DriveServer = server };
    }

    internal static string? DriveServer(JsonElement claims)
    {
        var server = Str(claims, "driveServerAddress")?.Trim();
        if (string.IsNullOrEmpty(server))
        {
            return null;
        }

        // A bare host; tolerate a scheme or trailing slash all the same.
        return server.Replace("https://", string.Empty, StringComparison.Ordinal)
            .Replace("http://", string.Empty, StringComparison.Ordinal)
            .Trim('/');
    }

    /// <summary>When the account token runs out, if it says.</summary>
    public static DateTimeOffset? ExpiryOfAccountToken(string token)
        => JwtClaims(BareToken(token)) is { } claims && I64(claims, "exp") is { } exp ? DateTimeOffset.FromUnixTimeSeconds(exp) : null;

    // MARK: - Gateway (account token)

    /// <summary>
    /// A call to IDrive's gateway with the account token, handled the way the web app handles
    /// it: a newer token in the answer replaces the old one; "refresh in progress" (425) and
    /// "stale token" (410) are waited out; a logout (451) or a lasting 401 means signing in again.
    /// </summary>
    internal async Task<byte[]> GatewayGetAsync(string path, CancellationToken cancellationToken)
    {
        var retries = 0;
        while (true)
        {
            using var request = new HttpRequestMessage(HttpMethod.Get, Gateway + path);
            request.Headers.Authorization = CloudHttp.Bearer(Credentials.AccountToken);
            request.Headers.TryAddWithoutValidation("User-Agent", UserAgent);
            request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
            using var response = await _http.SendApiAsync(request, cancellationToken).ConfigureAwait(false);
            var body = await response.Content.ReadAsByteArrayAsync(cancellationToken).ConfigureAwait(false);

            var renewed = false;
            if (RenewedToken(response) is { } fresh && fresh != Credentials.AccountToken)
            {
                AdoptAccountToken(fresh);
                renewed = true;
            }

            var status = (int)response.StatusCode;
            if (response.IsSuccessStatusCode)
            {
                return body;
            }

            if (renewed && retries < 5)
            {
                retries++;
                continue;
            }

            var activeStatus = Header(response, "x-active-status")?.ToLowerInvariant();
            var refreshStatus = Header(response, "x-refresh-status")?.ToLowerInvariant();
            if (status == 451 && activeStatus == "logout")
            {
                SupportLogger.Shared.Log("[IDrive] gateway: signed out", "idrive");
                throw CloudProviderException.NotAuthenticated();
            }

            if ((status == 425 && refreshStatus == "in-progress") || (status == 410 && activeStatus == "stale-token"))
            {
                if (retries >= 5)
                {
                    throw CloudProviderException.NotAuthenticated();
                }

                retries++;
                await Delay(TimeSpan.FromMilliseconds(500 << retries), cancellationToken).ConfigureAwait(false);
                continue;
            }

            if (status == 401)
            {
                if (retries >= 3)
                {
                    throw CloudProviderException.NotAuthenticated();
                }

                retries++;
                await Delay(TimeSpan.FromMilliseconds(500 << retries), cancellationToken).ConfigureAwait(false);
                continue;
            }

            if (status == 403 && Header(response, "x-account-status") == "C")
            {
                throw CloudProviderException.CommandFailed(Localization.L("This IDrive account has been cancelled."));
            }

            SupportLogger.Shared.Log($"[IDrive] gateway HTTP {status} for {path}", "idrive", LogLevel.Error);
            throw MapStatus(status);
        }
    }

    internal static string? RenewedToken(HttpResponseMessage response)
    {
        foreach (var name in new[] { "authorization", "x-reverse-access-tkn" })
        {
            if (Header(response, name) is { } value && BareToken(value) is { Length: > 0 } token)
            {
                return token;
            }
        }

        return null;
    }

    private static string? Header(HttpResponseMessage response, string name)
        => response.Headers.TryGetValues(name, out var values) ? values.FirstOrDefault() : null;

    private void AdoptAccountToken(string token)
    {
        IDriveCredentials updated;
        lock (_lock)
        {
            updated = _credentials with { AccountToken = token };
            if (JwtClaims(token) is { } claims && DriveServer(claims) is { } server)
            {
                updated = updated with { DriveServer = server };
            }

            _credentials = updated;
        }

        SupportLogger.Shared.Log("[IDrive] account token renewed by IDrive", "idrive");
        _credentialsChanged?.Invoke(updated);
    }

    /// <summary>The Cloud Drive token the EVS server wants, fetched once and again whenever the server calls it invalid. Concurrent callers share one fetch.</summary>
    private async Task<string> CurrentDriveTokenAsync(CancellationToken cancellationToken)
    {
        if (Volatile.Read(ref _driveToken) is { } token)
        {
            return token;
        }

        await _driveTokenGate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            if (_driveToken is { } existing)
            {
                return existing;
            }

            var fetched = await FetchDriveTokenAsync(cancellationToken).ConfigureAwait(false);
            Volatile.Write(ref _driveToken, fetched);
            return fetched;
        }
        finally
        {
            _driveTokenGate.Release();
        }
    }

    private async Task<string> FetchDriveTokenAsync(CancellationToken cancellationToken)
    {
        var body = await GatewayGetAsync("/auth/authenticate/cloud/token/drive", cancellationToken).ConfigureAwait(false);
        var json = Parse(body) ?? throw CloudProviderException.InvalidResponse();
        var token = Str(json, "driveToken") ?? Str(json, "token");
        if (string.IsNullOrEmpty(token))
        {
            var names = string.Join(',', json.EnumerateObject().Select(p => p.Name).Order(StringComparer.Ordinal));
            SupportLogger.Shared.Log($"[IDrive] no driveToken; fields: {names}", "idrive", LogLevel.Error);
            throw CloudProviderException.InvalidResponse();
        }

        if (DriveServer(json) is { } server && server != Credentials.DriveServer)
        {
            IDriveCredentials updated;
            lock (_lock)
            {
                updated = _credentials = _credentials with { DriveServer = server };
            }

            _credentialsChanged?.Invoke(updated);
        }

        return token;
    }

    private void InvalidateDriveToken(string token) => Interlocked.CompareExchange(ref _driveToken, null, token);

    // MARK: - EVS (Cloud Drive)

    internal Uri EvsUrl(string operation) => new($"https://{Credentials.DriveServer}/evs/v2/{operation}");

    /// <summary>
    /// A form POST to the EVS server. <c>json=yes</c> and <c>sync_acc=yes</c> (Cloud Drive
    /// rather than a backup device) go with every call. An "INVALID TOKEN" answer fetches a new
    /// drive token and tries once more.
    /// </summary>
    internal async Task<JsonElement> EvsAsync(string operation, IReadOnlyList<(string Key, string Value)> fields, CancellationToken cancellationToken, bool idempotent = true)
    {
        var form = fields.Concat([("json", "yes"), ("sync_acc", "yes")]).ToList();
        for (var attempt = 0; attempt < 2; attempt++)
        {
            var token = await CurrentDriveTokenAsync(cancellationToken).ConfigureAwait(false);
            var (status, body) = await SendAsync(() =>
            {
                var request = new HttpRequestMessage(HttpMethod.Post, EvsUrl(operation)) { Content = FormContent(form) };
                request.Headers.TryAddWithoutValidation("x-auth-token", token);
                request.Headers.TryAddWithoutValidation("User-Agent", UserAgent);
                return request;
            }, idempotent, cancellationToken).ConfigureAwait(false);
            var json = Parse(body);
            if (json is { } answer && IsInvalidToken(answer))
            {
                InvalidateDriveToken(token);
                if (attempt == 0)
                {
                    continue;
                }

                throw CloudProviderException.NotAuthenticated();
            }

            var path = FirstPath(fields);
            if (status is < 200 or > 299)
            {
                if (json is { } failed && EvsError(failed, path) is { } error)
                {
                    throw error;
                }

                SupportLogger.Shared.Log($"[IDrive] {operation} HTTP {status}", "idrive", LogLevel.Error);
                throw MapStatus(status);
            }

            if (json is not { } result)
            {
                throw CloudProviderException.InvalidResponse();
            }

            if (EvsError(result, path) is { } reported)
            {
                SupportLogger.Shared.Log($"[IDrive] {operation}: {Str(result, "desc")}", "idrive", LogLevel.Error);
                throw reported;
            }

            return result;
        }

        throw CloudProviderException.NotAuthenticated();
    }

    /// <summary>Retries what a busy server lost, for calls that may run twice.</summary>
    private async Task<(int Status, byte[] Body)> SendAsync(Func<HttpRequestMessage> makeRequest, bool idempotent, CancellationToken cancellationToken)
    {
        var delay = TimeSpan.FromSeconds(1);
        for (var attempt = 1; ; attempt++)
        {
            using var request = makeRequest();
            using var response = await _http.SendApiAsync(request, cancellationToken).ConfigureAwait(false);
            var status = (int)response.StatusCode;
            var busy = status == 429 || (idempotent && status is 500 or 502 or 503 or 504);
            if (busy && attempt < 4)
            {
                await Delay(delay, cancellationToken).ConfigureAwait(false);
                delay *= 2;
                continue;
            }

            return (status, await response.Content.ReadAsByteArrayAsync(cancellationToken).ConfigureAwait(false));
        }
    }

    internal static bool IsInvalidToken(JsonElement json)
        => string.Equals(Str(json, "desc")?.Trim(), "INVALID TOKEN", StringComparison.OrdinalIgnoreCase);

    /// <summary>The error an EVS answer reports, if it reports one.</summary>
    internal static CloudProviderException? EvsError(JsonElement json, string? path)
    {
        if (!string.Equals(Str(json, "message"), "ERROR", StringComparison.OrdinalIgnoreCase))
        {
            return null;
        }

        var desc = Str(json, "desc")?.Trim() ?? string.Empty;
        var upper = desc.ToUpperInvariant();
        if (upper == "OVER LIMIT" || upper.Contains("QUOTA", StringComparison.Ordinal))
        {
            return CloudProviderException.QuotaExceeded();
        }

        if (upper == "INVALID TOKEN")
        {
            return CloudProviderException.NotAuthenticated();
        }

        if (upper.Contains("NO SUCH", StringComparison.Ordinal) || upper.Contains("NOT FOUND", StringComparison.Ordinal)
            || upper.Contains("NOT EXIST", StringComparison.Ordinal))
        {
            return CloudProviderException.NotFound(path ?? desc);
        }

        return CloudProviderException.CommandFailed(desc.Length == 0 ? Localization.L("IDrive reported an error.") : desc);
    }

    private static string? FirstPath(IReadOnlyList<(string Key, string Value)> fields)
        => fields.FirstOrDefault(f => f.Key is "p" or "oldpath").Value;

    // MARK: - Listing

    public async Task<IReadOnlyList<CloudFileItem>> ListFolderAsync(string path, CancellationToken cancellationToken)
    {
        var folder = CloudPath.Normalize(path);
        var json = await EvsAsync("browseFolder", [("p", folder)], cancellationToken).ConfigureAwait(false);
        return Listing(json, folder);
    }

    internal static IReadOnlyList<CloudFileItem> Listing(JsonElement json, string folder)
    {
        if (!json.TryGetProperty("contents", out var contents))
        {
            // An empty folder may come without a list, but only in a successful answer:
            // anything else must not look like an empty folder.
            if (string.Equals(Str(json, "message"), "SUCCESS", StringComparison.OrdinalIgnoreCase))
            {
                return [];
            }

            throw UnreadableListing();
        }

        if (contents.ValueKind != JsonValueKind.Array)
        {
            throw UnreadableListing();
        }

        var result = new List<CloudFileItem>(contents.GetArrayLength());
        foreach (var item in contents.EnumerateArray())
        {
            if (item.ValueKind != JsonValueKind.Object || Str(item, "name") is not { Length: > 0 } name)
            {
                throw UnreadableListing();
            }

            // Entries with a `url` are links, not files that can be fetched.
            if (Str(item, "url") is { Length: > 0 })
            {
                continue;
            }

            var isFolder = item.TryGetProperty("is_dir", out var dir) && Truthy(dir);
            var itemPath = CloudPath.Combine(folder, name);
            result.Add(new CloudFileItem(
                itemPath,
                name,
                itemPath,
                isFolder,
                isFolder ? 0 : I64(item, "size") ?? 0,
                Date(item, "lmd_web") ?? CloudFileItem.UnknownDate));
        }

        return result;
    }

    private static CloudProviderException UnreadableListing()
        => CloudProviderException.CommandFailed(Localization.L("The server sent a folder listing FileFluss couldn't read."));

    /// <summary><c>lmd_web</c> is Unix time, in seconds or (13 digits) milliseconds.</summary>
    internal static DateTimeOffset? Date(JsonElement item, string key)
    {
        if (I64(item, key) is not { } number || number <= 0)
        {
            return null;
        }

        return number.ToString(CultureInfo.InvariantCulture).Length >= 13
            ? DateTimeOffset.FromUnixTimeMilliseconds(number)
            : DateTimeOffset.FromUnixTimeSeconds(number);
    }

    public async Task<CloudFileItem> GetFileMetadataAsync(string path, CancellationToken cancellationToken)
    {
        path = CloudPath.Normalize(path);
        if (path == "/")
        {
            return new CloudFileItem("/", string.Empty, "/", true, 0, CloudFileItem.UnknownDate);
        }

        var siblings = await ListFolderAsync(CloudPath.Parent(path), cancellationToken).ConfigureAwait(false);
        return siblings.FirstOrDefault(item => item.Name == CloudPath.Name(path)) ?? throw CloudProviderException.NotFound(path);
    }

    public async Task<long> FolderSizeAsync(string path, CancellationToken cancellationToken)
    {
        var json = await EvsAsync("getProperties", [("p", CloudPath.Normalize(path)), ("trash", "no"), ("device_id", string.Empty)], cancellationToken).ConfigureAwait(false);
        return I64(json, "size") ?? throw CloudProviderException.InvalidResponse();
    }

    public async Task<CloudStorageQuota?> StorageQuotaAsync(CancellationToken cancellationToken)
    {
        var body = await GatewayGetAsync("/user-srvc/users/info/quota?t=cd", cancellationToken).ConfigureAwait(false);
        if (Parse(body) is not { } json)
        {
            return null;
        }

        var used = I64(json, "syncUsedQuota") ?? I64(json, "usedQuota");
        var total = I64(json, "syncMaxQuota") ?? I64(json, "maxQuota");
        return used is null ? null : new CloudStorageQuota(used.Value, total > 0 ? total : null);
    }

    // MARK: - Download

    /// <summary>
    /// The most a download's body is read into memory to look for an error answer. IDrive's are
    /// a few hundred bytes; anything longer is the file itself and streams to disk.
    /// </summary>
    private const int ErrorAnswerLimit = 4096;

    public async Task DownloadAsync(string remotePath, string localPath, ByteProgress? onBytes, CancellationToken cancellationToken)
    {
        var path = CloudPath.Normalize(remotePath);
        for (var attempt = 0; attempt < 2; attempt++)
        {
            var token = await CurrentDriveTokenAsync(cancellationToken).ConfigureAwait(false);
            var query = FormEncode([("version", "0"), ("p", path), ("x-auth-token", token)]);
            using var request = new HttpRequestMessage(HttpMethod.Get, new Uri($"{EvsUrl("downloadFile")}?{query}"));
            request.Headers.TryAddWithoutValidation("User-Agent", UserAgent);
            using var response = await _http.SendTransferAsync(request, cancellationToken).ConfigureAwait(false);

            // Failures come back as a small JSON answer instead of the file. Only a small body is
            // read into memory to look for one: a JSON file of any size streams to disk below.
            var isJson = response.Content.Headers.ContentType?.MediaType?.Contains("json", StringComparison.OrdinalIgnoreCase) == true;
            if ((isJson || !response.IsSuccessStatusCode)
                && await HttpTransfer.ReadSmallBodyAsync(response, ErrorAnswerLimit, cancellationToken).ConfigureAwait(false) is { } body)
            {
                var json = Parse(body);
                if (json is { } answer && IsInvalidToken(answer))
                {
                    InvalidateDriveToken(token);
                    if (attempt == 0)
                    {
                        continue;
                    }

                    throw CloudProviderException.NotAuthenticated();
                }

                if (json is { } failed && EvsError(failed, path) is { } error)
                {
                    throw error;
                }

                if (!response.IsSuccessStatusCode)
                {
                    SupportLogger.Shared.Log($"[IDrive] download HTTP {(int)response.StatusCode}", "idrive", LogLevel.Error);
                    throw MapStatus((int)response.StatusCode, path);
                }

                // A small JSON file that really is a JSON file: ReadSmallBodyAsync left it in the
                // response, so it is saved like any other download (through ".fileflusspart").
            }
            else if (!response.IsSuccessStatusCode)
            {
                SupportLogger.Shared.Log($"[IDrive] download HTTP {(int)response.StatusCode}", "idrive", LogLevel.Error);
                throw MapStatus((int)response.StatusCode, path);
            }

            await HttpTransfer.SaveToFileAsync(response, localPath, onBytes, cancellationToken).ConfigureAwait(false);
            return;
        }

        throw CloudProviderException.NotAuthenticated();
    }

    // MARK: - Upload

    /// <summary>
    /// The web app's upload: a session, then the file in chunks to the target folder, then a
    /// closing call with the file's MD5. Files up to 1 MB go in a single request. Uploading
    /// over an existing file makes a new version of it.
    /// </summary>
    public async Task UploadAsync(string localPath, string remotePath, ByteProgress? onBytes, CancellationToken cancellationToken)
    {
        var path = CloudPath.Normalize(remotePath);
        var folder = CloudPath.Parent(path);
        var name = CloudPath.Name(path);
        var info = new FileInfo(localPath);
        var size = info.Length;
        var lmd = new DateTimeOffset(info.LastWriteTimeUtc).ToUnixTimeMilliseconds().ToString(CultureInfo.InvariantCulture);
        var checksum = await Md5HexAsync(localPath, cancellationToken).ConfigureAwait(false);

        var session = await EvsAsync("upload_session", [("file_name", name), ("file_size", size.ToString(CultureInfo.InvariantCulture))], cancellationToken, idempotent: false).ConfigureAwait(false);
        var sessionId = Str(session, "upload_session_id") ?? string.Empty;

        (string, string)[] common =
        [
            ("file_name", name), ("p", folder), ("json", "yes"), ("lmd", lmd), ("file_size", size.ToString(CultureInfo.InvariantCulture)),
        ];
        if (size <= SingleRequestLimit)
        {
            var data = await File.ReadAllBytesAsync(localPath, cancellationToken).ConfigureAwait(false);
            await UploadChunkAsync([("chunk", "0"), ("totalChunks", "1")], data, name, [.. common, ("total_checksum", checksum)], cancellationToken).ConfigureAwait(false);
            onBytes?.Invoke(size);
            return;
        }

        if (sessionId.Length == 0)
        {
            SupportLogger.Shared.Log("[IDrive] upload_session without an id", "idrive", LogLevel.Error);
            throw CloudProviderException.InvalidResponse();
        }

        var chunkSize = ChunkSize(size);
        var chunks = (int)((size + chunkSize - 1) / chunkSize);
        var total = chunks.ToString(CultureInfo.InvariantCulture);
        await using var stream = HttpTransfer.OpenForUpload(localPath);
        var buffer = new byte[chunkSize];
        for (var index = 0; index < chunks; index++)
        {
            cancellationToken.ThrowIfCancellationRequested();
            stream.Position = index * chunkSize;
            var read = await stream.ReadAtLeastAsync(buffer, (int)Math.Min(chunkSize, size - stream.Position), throwOnEndOfStream: false, cancellationToken).ConfigureAwait(false);
            await UploadChunkAsync(
                [("chunk", index.ToString(CultureInfo.InvariantCulture)), ("totalChunks", total), ("upload_session_id", sessionId)],
                buffer.AsMemory(0, read), name, common, cancellationToken).ConfigureAwait(false);
            onBytes?.Invoke(read);
        }

        await UploadChunkAsync(
            [("chunk", total), ("totalChunks", total), ("upload_session_id", sessionId)],
            null, name, [.. common, ("total_checksum", checksum), ("close_session", "true")], cancellationToken).ConfigureAwait(false);
    }

    /// <summary>The web app's chunk sizes: 1 MB, 4 MB above 16 MB, 16 MB above 96 MB.</summary>
    internal static long ChunkSize(long size)
    {
        if (size / 6_291_456.0 > 16)
        {
            return 16 * 1024 * 1024;
        }

        return size / 4_194_304.0 > 4 ? 4 * 1024 * 1024 : 1024 * 1024;
    }

    /// <summary>
    /// One multipart request to <c>upload</c>. Without <paramref name="file"/> the field still goes
    /// along, as the web app sends it on the closing call. The chunk is sent from the caller's
    /// buffer as it is, never copied into a body of its own.
    /// </summary>
    private async Task UploadChunkAsync(
        IReadOnlyList<(string Key, string Value)> before, ReadOnlyMemory<byte>? file, string fileName,
        IReadOnlyList<(string Key, string Value)> after, CancellationToken cancellationToken)
    {
        for (var attempt = 0; attempt < 3; attempt++)
        {
            var token = await CurrentDriveTokenAsync(cancellationToken).ConfigureAwait(false);
            var boundary = $"FileFluss-{Guid.NewGuid():N}";
            var (head, tail) = MultipartFrame(boundary, before, file is not null, fileName, after);
            using var request = new HttpRequestMessage(HttpMethod.Post, EvsUrl("upload"))
            {
                Content = file is { } chunk ? new SegmentedContent(head, chunk, tail) : new SegmentedContent(head, tail),
            };
            request.Content.Headers.TryAddWithoutValidation("Content-Type", $"multipart/form-data; boundary={boundary}");
            request.Headers.TryAddWithoutValidation("x-auth-token", token);
            request.Headers.TryAddWithoutValidation("User-Agent", UserAgent);

            int status;
            byte[] body;
            try
            {
                using var response = await _http.SendApiAsync(request, cancellationToken, TimeSpan.FromMinutes(5)).ConfigureAwait(false);
                status = (int)response.StatusCode;
                body = await response.Content.ReadAsByteArrayAsync(cancellationToken).ConfigureAwait(false);
            }
            catch (CloudProviderException e) when (e.Kind == CloudErrorKind.NetworkError && attempt < 2)
            {
                await Delay(TimeSpan.FromSeconds(2), cancellationToken).ConfigureAwait(false);
                continue;
            }

            var json = Parse(body);
            if (json is { } answer && IsInvalidToken(answer))
            {
                InvalidateDriveToken(token);
                if (attempt < 2)
                {
                    continue;
                }

                throw CloudProviderException.NotAuthenticated();
            }

            if (status is 500 or 502 or 503 or 504 && attempt < 2)
            {
                await Delay(TimeSpan.FromSeconds(2), cancellationToken).ConfigureAwait(false);
                continue;
            }

            if (status == 413)
            {
                throw CloudProviderException.FileTooLarge(0, null);
            }

            if (json is { } failed && EvsError(failed, fileName) is { } error)
            {
                throw error;
            }

            if (status is < 200 or > 299)
            {
                throw MapStatus(status);
            }

            if (json is not { } result || !string.Equals(Str(result, "message"), "SUCCESS", StringComparison.OrdinalIgnoreCase))
            {
                SupportLogger.Shared.Log("[IDrive] upload answered without SUCCESS", "idrive", LogLevel.Error);
                throw CloudProviderException.CommandFailed(Localization.L("IDrive didn't accept the upload."));
            }

            return;
        }

        throw CloudProviderException.CommandFailed(Localization.L("IDrive didn't accept the upload."));
    }

    /// <summary>The whole multipart body, file included, as one array. For tests: uploads send <see cref="MultipartFrame"/> around the chunk.</summary>
    internal static byte[] MultipartBody(
        string boundary, IReadOnlyList<(string Key, string Value)> before, byte[]? file, string fileName, IReadOnlyList<(string Key, string Value)> after)
    {
        var (head, tail) = MultipartFrame(boundary, before, file is not null, fileName, after);
        return [.. head, .. file ?? [], .. tail];
    }

    /// <summary>
    /// What goes before and after the file's bytes in a multipart <c>upload</c> body. Without a
    /// file, the "file" field is sent as the text "null" and the head is followed directly by the tail.
    /// </summary>
    internal static (byte[] Head, byte[] Tail) MultipartFrame(
        string boundary, IReadOnlyList<(string Key, string Value)> before, bool hasFile, string fileName, IReadOnlyList<(string Key, string Value)> after)
    {
        var head = new StringBuilder();
        void Field(StringBuilder into, string name, string value) => into.Append($"--{boundary}\r\nContent-Disposition: form-data; name=\"{name}\"\r\n\r\n{value}\r\n");

        foreach (var (key, value) in before)
        {
            Field(head, key, value);
        }

        var tail = new StringBuilder();
        if (hasFile)
        {
            var quoted = fileName.Replace("\"", "%22", StringComparison.Ordinal).Replace("\r", string.Empty, StringComparison.Ordinal).Replace("\n", string.Empty, StringComparison.Ordinal);
            head.Append($"--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"{quoted}\"\r\nContent-Type: application/octet-stream\r\n\r\n");
            tail.Append("\r\n");
        }
        else
        {
            Field(head, "file", "null");
        }

        foreach (var (key, value) in after)
        {
            Field(tail, key, value);
        }

        tail.Append($"--{boundary}--\r\n");
        return (Encoding.UTF8.GetBytes(head.ToString()), Encoding.UTF8.GetBytes(tail.ToString()));
    }

    internal static async Task<string> Md5HexAsync(string localPath, CancellationToken cancellationToken)
    {
        await using var stream = HttpTransfer.OpenForUpload(localPath);
        var hash = await MD5.HashDataAsync(stream, cancellationToken).ConfigureAwait(false);
        return Convert.ToHexStringLower(hash);
    }

    // MARK: - Changes

    public async Task CreateFolderAsync(string path, CancellationToken cancellationToken)
    {
        path = CloudPath.Normalize(path);
        if (path == "/")
        {
            return;
        }

        try
        {
            await EvsAsync("createFolder", [("p", CloudPath.Parent(path)), ("foldername", CloudPath.Name(path))], cancellationToken, idempotent: false).ConfigureAwait(false);
        }
        catch (CloudProviderException e) when (e.Kind == CloudErrorKind.CommandFailed && e.Message.Contains("EXIST", StringComparison.OrdinalIgnoreCase))
        {
            // Already there.
        }
    }

    public async Task DeleteAsync(string path, CancellationToken cancellationToken)
    {
        path = CloudPath.Normalize(path);
        if (path == "/")
        {
            throw CloudProviderException.CommandFailed(Localization.L("The root folder can't be deleted."));
        }

        // Goes to IDrive's trash.
        var json = await EvsAsync("deleteFile", [("trash", "no"), ("p", DeletePath(path))], cancellationToken, idempotent: false).ConfigureAwait(false);
        CheckItemResults(json, path);
    }

    /// <summary>The web app names what it deletes as its folder path plus "/" with the leading slash dropped, plus the name: "A/b.txt", but "/b.txt" at the top.</summary>
    internal static string DeletePath(string path) => (CloudPath.Parent(path) + "/")[1..] + CloudPath.Name(path);

    public async Task RenameAsync(string path, string newName, CancellationToken cancellationToken)
    {
        path = CloudPath.Normalize(path);
        var target = CloudPath.Combine(CloudPath.Parent(path), newName);
        if (target == path)
        {
            return;
        }

        var json = await EvsAsync("renameFileFolder", [("oldpath", path), ("newpath", target)], cancellationToken, idempotent: false).ConfigureAwait(false);
        CheckItemResults(json, path);
    }

    public async Task MoveAsync(string path, string newPath, CancellationToken cancellationToken)
    {
        var source = CloudPath.Normalize(path);
        var target = CloudPath.Normalize(newPath);
        if (source == target)
        {
            return;
        }

        var targetFolder = CloudPath.Parent(target);
        if (targetFolder != CloudPath.Parent(source))
        {
            var json = await EvsAsync("move", [("p", targetFolder), ("fileFolderPaths", source)], cancellationToken, idempotent: false).ConfigureAwait(false);
            CheckItemResults(json, source);
        }

        if (CloudPath.Name(target) != CloudPath.Name(source))
        {
            await RenameAsync(CloudPath.Combine(targetFolder, CloudPath.Name(source)), CloudPath.Name(target), cancellationToken).ConfigureAwait(false);
        }
    }

    public async Task CopyAsync(string path, string newPath, CancellationToken cancellationToken)
    {
        var source = CloudPath.Normalize(path);
        var target = CloudPath.Normalize(newPath);
        var targetFolder = CloudPath.Parent(target);
        if (source == target)
        {
            return;
        }

        if (targetFolder == CloudPath.Parent(source))
        {
            // IDrive copies under the same name, which here is taken.
            throw CloudProviderException.NotImplemented();
        }

        var json = await EvsAsync("copyPasteFileFolder", [("p", targetFolder), ("fileFolderPaths", source)], cancellationToken, idempotent: false).ConfigureAwait(false);
        CheckItemResults(json, source);
        if (CloudPath.Name(target) != CloudPath.Name(source))
        {
            await RenameAsync(CloudPath.Combine(targetFolder, CloudPath.Name(source)), CloudPath.Name(target), cancellationToken).ConfigureAwait(false);
        }
    }

    /// <summary>Calls on several items answer per item in <c>contents</c>.</summary>
    internal static void CheckItemResults(JsonElement json, string path)
    {
        if (!json.TryGetProperty("contents", out var items) || items.ValueKind != JsonValueKind.Array)
        {
            return;
        }

        foreach (var item in items.EnumerateArray())
        {
            if (string.Equals(Str(item, "result"), "ERROR", StringComparison.OrdinalIgnoreCase))
            {
                var desc = Str(item, "desc")?.Trim() ?? string.Empty;
                throw EvsError(JsonSerializer.SerializeToElement(new Dictionary<string, string> { ["message"] = "ERROR", ["desc"] = desc }), path)!;
            }
        }
    }

    // MARK: - Helpers

    internal static CloudProviderException MapStatus(int status, string? path = null) => status switch
    {
        401 => CloudProviderException.NotAuthenticated(),
        403 => CloudProviderException.Unauthorized(),
        _ => CloudHttp.StatusError((HttpStatusCode)status, path),
    };

    internal static string BareToken(string value)
    {
        var token = value.Trim();
        if (token.StartsWith("bearer ", StringComparison.OrdinalIgnoreCase))
        {
            token = token[7..];
        }

        // localStorage values sometimes arrive JSON-quoted.
        if (token.Length >= 2 && token[0] == '"' && token[^1] == '"')
        {
            token = token[1..^1];
        }

        return token.Trim();
    }

    internal static JsonElement? JwtClaims(string token)
    {
        var parts = token.Split('.');
        if (parts.Length != 3)
        {
            return null;
        }

        try
        {
            var payload = parts[1].Replace('-', '+').Replace('_', '/');
            payload = payload.PadRight(payload.Length + ((4 - (payload.Length % 4)) % 4), '=');
            return Parse(Convert.FromBase64String(payload));
        }
        catch (FormatException)
        {
            return null;
        }
    }

    internal static string FormEncode(IEnumerable<(string Key, string Value)> fields)
        => string.Join('&', fields.Select(f => $"{Uri.EscapeDataString(f.Key)}={Uri.EscapeDataString(f.Value)}"));

    private static ByteArrayContent FormContent(IEnumerable<(string Key, string Value)> fields)
    {
        var content = new ByteArrayContent(Encoding.UTF8.GetBytes(FormEncode(fields)));
        content.Headers.ContentType = new MediaTypeHeaderValue("application/x-www-form-urlencoded") { CharSet = "utf-8" };
        return content;
    }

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

    internal static string? Str(JsonElement element, string key)
        => element.ValueKind == JsonValueKind.Object && element.TryGetProperty(key, out var value)
            ? value.ValueKind switch
            {
                JsonValueKind.String => value.GetString(),
                JsonValueKind.Number => value.GetRawText(),
                _ => null,
            }
            : null;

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
            _ => null,
        };
    }

    internal static bool Truthy(JsonElement value) => value.ValueKind switch
    {
        JsonValueKind.True => true,
        JsonValueKind.Number => value.TryGetDouble(out var number) && number != 0,
        JsonValueKind.String => value.GetString() is "1" || string.Equals(value.GetString(), "true", StringComparison.OrdinalIgnoreCase)
            || string.Equals(value.GetString(), "yes", StringComparison.OrdinalIgnoreCase),
        _ => false,
    };
}
