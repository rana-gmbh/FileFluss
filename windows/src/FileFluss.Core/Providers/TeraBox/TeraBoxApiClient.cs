// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Globalization;
using System.Net;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;
using FileFluss.Core.Diagnostics;
using FileFluss.Core.IO;
using FileFluss.Core.Models;
using FileFluss.Core.Net;

namespace FileFluss.Core.Providers.TeraBox;

/// <summary>What an account keeps of its TeraBox sign-in: the cookies TeraBox's website sets once you've signed in on it (macOS <c>TeraBoxCredentials</c>).</summary>
internal sealed record TeraBoxCredentials
{
    /// <summary>Where the account signed in, e.g. <c>https://www.terabox.com</c>.</summary>
    public string Origin { get; init; } = string.Empty;

    /// <summary>The website's cookies, by name. <c>ndus</c> is the sign-in itself.</summary>
    public Dictionary<string, string> Cookies { get; init; } = new(StringComparer.Ordinal);

    /// <summary>The account's name, as TeraBox shows it.</summary>
    public string UserName { get; init; } = string.Empty;

    /// <summary>Whether these cookies hold a sign-in at all.</summary>
    [JsonIgnore]
    public bool IsSignedIn => Cookies.TryGetValue(TeraBoxApiClient.SessionCookie, out var value) && value.Length > 0;

    /// <summary>Secrets masked: see <see cref="SecretRecordPrinter"/>.</summary>
    private bool PrintMembers(StringBuilder builder) => SecretRecordPrinter.Print(
        builder,
        (nameof(Origin), Origin),
        (nameof(Cookies), SecretRecordPrinter.Secret(Cookies)),
        (nameof(UserName), UserName),
        (nameof(IsSignedIn), IsSignedIn));
}

/// <summary>
/// TeraBox (terabox.com) — the whole drive of a TeraBox account. Port of the macOS
/// <c>TeraBoxAPIClient</c>.
///
/// <para>TeraBox's public Open Platform needs keys TeraBox hands out at its discretion, and even
/// then only reaches a folder of the app's own. So this speaks the interface of TeraBox's own
/// website instead: the user signs in there (in a FileFluss window), and the client sends the
/// website's cookies along, together with the page token (<c>jsToken</c>) and <c>bdstoken</c>
/// the website embeds in its pages. Both are read again from the page when TeraBox says they've
/// gone stale.</para>
///
/// <para>This is not an official interface. TeraBox may change it at any time.</para>
/// </summary>
internal sealed partial class TeraBoxApiClient
{
    /// <summary>TeraBox's sign-in page, shown in FileFluss's sign-in window.</summary>
    internal static readonly Uri LoginUrl = new("https://www.terabox.com/login");

    /// <summary>The cookie that is the sign-in.</summary>
    internal const string SessionCookie = "ndus";

    /// <summary>The website's drive page, which carries the page tokens.</summary>
    internal const string DrivePath = "/main";

    internal const string UserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36";

    /// <summary>The website's own app id, sent with every call as the website does.</summary>
    internal const string WebAppId = "250528";

    internal const int PageSize = 100;

    /// <summary>Upload blocks are 4 MB; above 4 GB they double, and again above 8 GB…</summary>
    internal const long BaseBlockSize = 4 * 1024 * 1024;

    /// <summary>TeraBox's answers for "page token missing or out of date".</summary>
    internal static readonly HashSet<long> StaleTokenErrnos = [4000023, 450016];

    private static readonly JsonSerializerOptions CompactJson = new() { Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping };

    private readonly HttpClient _http;
    private readonly Action<TeraBoxCredentials>? _credentialsChanged;
    private readonly SemaphoreSlim _pageGate = new(1, 1);
    private readonly SemaphoreSlim _uploadHostGate = new(1, 1);
    private readonly object _lock = new();
    private TeraBoxCredentials _credentials;
    private PageTokens? _page;
    private string? _uploadHost;

    public TeraBoxApiClient(HttpClient http, TeraBoxCredentials credentials, Action<TeraBoxCredentials>? credentialsChanged = null)
    {
        _http = http;
        _credentials = credentials;
        _credentialsChanged = credentialsChanged;
    }

    /// <summary>The tokens every call needs, read from the website's page.</summary>
    internal sealed record PageTokens(string JsToken, string BdsToken, string ApiOrigin, string DomainPrefix)
    {
        /// <summary>Secrets masked: see <see cref="SecretRecordPrinter"/>.</summary>
        private bool PrintMembers(StringBuilder builder) => SecretRecordPrinter.Print(
            builder,
            (nameof(JsToken), SecretRecordPrinter.Secret(JsToken)),
            (nameof(BdsToken), SecretRecordPrinter.Secret(BdsToken)),
            (nameof(ApiOrigin), ApiOrigin),
            (nameof(DomainPrefix), DomainPrefix));
    }

    /// <summary>Waits between retries; tests make it instant.</summary>
    internal Func<TimeSpan, CancellationToken, Task> Delay { get; set; } = Task.Delay;

    public TeraBoxCredentials Credentials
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

    /// <summary>Credentials from the cookies a sign-in window holds, for the page it ended on: the ones of TeraBox's domain, or null while there's no sign-in.</summary>
    public static TeraBoxCredentials? CredentialsFromCookies(IEnumerable<WebCookie> cookies, Uri page)
    {
        var host = page.Host.ToLowerInvariant();
        if (host.Length == 0)
        {
            return null;
        }

        var domain = RegistrableDomain(host);
        var picked = new Dictionary<string, string>(StringComparer.Ordinal);
        foreach (var cookie in cookies)
        {
            if (cookie.Value.Length == 0)
            {
                continue;
            }

            var cookieDomain = cookie.Domain.ToLowerInvariant().Trim('.');
            if (cookieDomain != domain && !cookieDomain.EndsWith("." + domain, StringComparison.Ordinal))
            {
                continue;
            }

            // A cookie of the exact host wins over the domain-wide one.
            if (!picked.ContainsKey(cookie.Name) || cookieDomain == host)
            {
                picked[cookie.Name] = cookie.Value;
            }
        }

        var credentials = new TeraBoxCredentials { Origin = $"{page.Scheme}://{host}", Cookies = picked };
        return credentials.IsSignedIn ? credentials : null;
    }

    /// <summary>Checks the sign-in reaches the drive and learns the account's name.</summary>
    public async Task<TeraBoxCredentials> CompleteSignInAsync(CancellationToken cancellationToken)
    {
        await CurrentPageTokensAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            var json = await ApiAsync("/passport/get_info", [], null, cancellationToken).ConfigureAwait(false);
            var info = json.TryGetProperty("data", out var data) && data.ValueKind == JsonValueKind.Object ? data : json;
            var name = new[] { "display_name", "username", "email" }.Select(key => Str(info, key)).FirstOrDefault(value => !string.IsNullOrEmpty(value));
            if (name is not null)
            {
                lock (_lock)
                {
                    _credentials = _credentials with { UserName = name };
                }
            }
        }
        catch (CloudProviderException e) when (e.Kind != CloudErrorKind.Cancelled)
        {
            // The name is a nicety; the drive is reachable.
        }

        return Credentials;
    }

    // MARK: - Page tokens

    internal async Task<PageTokens> CurrentPageTokensAsync(CancellationToken cancellationToken)
    {
        if (Volatile.Read(ref _page) is { } page)
        {
            return page;
        }

        await _pageGate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            if (Volatile.Read(ref _page) is { } existing)
            {
                return existing;
            }

            var fetched = await FetchPageTokensAsync(cancellationToken).ConfigureAwait(false);
            Volatile.Write(ref _page, fetched);
            return fetched;
        }
        finally
        {
            _pageGate.Release();
        }
    }

    private void InvalidatePageTokens(PageTokens stale) => Interlocked.CompareExchange(ref _page, null, stale);

    /// <summary>Loads the website's drive page, which carries the tokens every call needs. A sign-in that has run out sends it to the login page instead.</summary>
    private async Task<PageTokens> FetchPageTokensAsync(CancellationToken cancellationToken)
    {
        var origin = Credentials.Origin;
        using var request = new HttpRequestMessage(HttpMethod.Get, origin + DrivePath);
        request.Headers.TryAddWithoutValidation("User-Agent", UserAgent);
        request.Headers.TryAddWithoutValidation("Cookie", CookieHeader());
        request.Headers.TryAddWithoutValidation("Accept", "text/html,application/xhtml+xml");
        using var response = await _http.SendApiAsync(request, cancellationToken).ConfigureAwait(false);
        AdoptCookies(response);

        var landed = response.RequestMessage?.RequestUri;
        var location = response.Headers.Location;
        if (landed?.AbsolutePath.StartsWith("/login", StringComparison.Ordinal) == true
            || (location is not null && (location.IsAbsoluteUri ? location.AbsolutePath : location.OriginalString).StartsWith("/login", StringComparison.Ordinal)))
        {
            SupportLogger.Shared.Log("[TeraBox] the drive page sent us to the login page: signed out", "terabox");
            throw CloudProviderException.NotAuthenticated();
        }

        if (!response.IsSuccessStatusCode)
        {
            throw MapStatus((int)response.StatusCode);
        }

        var html = await response.Content.ReadAsStringAsync(cancellationToken).ConfigureAwait(false);
        var tokens = ParsePageTokens(html, origin);
        if (tokens is null)
        {
            SupportLogger.Shared.Log($"[TeraBox] no page token in the drive page ({html.Length} chars)", "terabox", LogLevel.Error);
            throw CloudProviderException.CommandFailed(Localization.L("TeraBox's website has changed, and FileFluss can't read it anymore."));
        }

        if (tokens.BdsToken.Length == 0)
        {
            // The page of someone signed out has an empty bdstoken.
            SupportLogger.Shared.Log("[TeraBox] the drive page has no bdstoken: signed out", "terabox");
            throw CloudProviderException.NotAuthenticated();
        }

        return tokens;
    }

    internal static PageTokens? ParsePageTokens(string html, string fallbackOrigin)
    {
        if (JsTokenPattern().Match(html) is not { Success: true } jsToken)
        {
            return null;
        }

        var bdstoken = BdsTokenPattern().Match(html) is { Success: true } bds ? bds.Groups[1].Value : string.Empty;
        var apiOrigin = (OriginPattern().Match(html) is { Success: true } origin ? origin.Groups[1].Value : fallbackOrigin)
            .Replace("\\/", "/", StringComparison.Ordinal);
        var host = Uri.TryCreate(apiOrigin, UriKind.Absolute, out var url) ? url.Host : string.Empty;
        var prefix = PrefixPattern().Match(html) is { Success: true } found
            ? found.Groups[1].Value
            : host.Split('.')[0] is { Length: > 0 } first ? first : "www";
        return new PageTokens(jsToken.Groups[1].Value, bdstoken, apiOrigin, prefix);
    }

    [GeneratedRegex("fn%28%22([0-9A-Za-z]+)%22%29")]
    private static partial Regex JsTokenPattern();

    [GeneratedRegex("\"bdstoken\":\"([^\"]*)\"")]
    private static partial Regex BdsTokenPattern();

    [GeneratedRegex("\"newDomain\":\\{\"origin\":\"(https:[^\"]+)\"")]
    private static partial Regex OriginPattern();

    [GeneratedRegex("\"urlDomainPrefix\":\"([^\"]*)\"")]
    private static partial Regex PrefixPattern();

    // MARK: - Calls

    /// <summary>
    /// A call to the website's API, made the way the website makes it. A stale page token is
    /// fetched again; a move to another region host is followed; "not signed in" means signing
    /// in again. With <paramref name="form"/> it is a POST, which isn't repeated on a lost answer.
    /// </summary>
    internal async Task<JsonElement> ApiAsync(
        string path, IReadOnlyList<(string Key, string Value)> query, IReadOnlyList<(string Key, string Value)>? form, CancellationToken cancellationToken)
    {
        for (var attempt = 1; ; attempt++)
        {
            var tokens = await CurrentPageTokensAsync(cancellationToken).ConfigureAwait(false);
            (string, string)[] common =
            [
                ("app_id", WebAppId), ("web", "1"), ("channel", "dubox"), ("clienttype", "0"),
                ("jsToken", tokens.JsToken), ("bdstoken", tokens.BdsToken),
            ];
            using var request = new HttpRequestMessage(form is null ? HttpMethod.Get : HttpMethod.Post, $"{tokens.ApiOrigin}{path}?{FormEncode([.. common, .. query])}");
            request.Headers.TryAddWithoutValidation("User-Agent", UserAgent);
            request.Headers.TryAddWithoutValidation("Cookie", CookieHeader());
            request.Headers.TryAddWithoutValidation("Accept", "application/json, text/plain, */*");
            request.Headers.TryAddWithoutValidation("Referer", tokens.ApiOrigin + DrivePath);
            request.Headers.TryAddWithoutValidation("X-Requested-With", "XMLHttpRequest");
            if (form is not null)
            {
                request.Content = new ByteArrayContent(Encoding.UTF8.GetBytes(FormEncode(form)));
                request.Content.Headers.ContentType = new MediaTypeHeaderValue("application/x-www-form-urlencoded");
            }

            HttpResponseMessage response;
            try
            {
                response = await _http.SendApiAsync(request, cancellationToken).ConfigureAwait(false);
            }
            catch (CloudProviderException e) when (e.Kind == CloudErrorKind.NetworkError && attempt < 3 && form is null)
            {
                await Delay(TimeSpan.FromSeconds(2), cancellationToken).ConfigureAwait(false);
                continue;
            }

            using (response)
            {
                AdoptCookies(response);
                var status = (int)response.StatusCode;
                if (!response.IsSuccessStatusCode)
                {
                    if (status is 500 or 502 or 503 or 504 && attempt < 3 && form is null)
                    {
                        await Delay(TimeSpan.FromSeconds(2), cancellationToken).ConfigureAwait(false);
                        continue;
                    }

                    throw MapStatus(status);
                }

                var body = await response.Content.ReadAsByteArrayAsync(cancellationToken).ConfigureAwait(false);
                if (Parse(body) is not { } json)
                {
                    SupportLogger.Shared.Log($"[TeraBox] {path} answered without JSON ({body.Length} bytes)", "terabox", LogLevel.Error);
                    throw CloudProviderException.InvalidResponse();
                }

                var errno = I64(json, "errno") ?? 0;
                if (StaleTokenErrnos.Contains(errno) && attempt < 3)
                {
                    SupportLogger.Shared.Log($"[TeraBox] page token stale (errno {errno}); reading the page again", "terabox");
                    InvalidatePageTokens(tokens);
                    continue;
                }

                if (errno == -6)
                {
                    if (Header(response, "Url-Domain-Prefix") is { Length: > 0 } prefix && attempt < 3
                        && OriginWithPrefix(tokens.ApiOrigin, prefix) is { } moved && moved != tokens.ApiOrigin)
                    {
                        SupportLogger.Shared.Log($"[TeraBox] the account lives on the {prefix} host", "terabox");
                        Interlocked.CompareExchange(ref _page, tokens with { ApiOrigin = moved, DomainPrefix = prefix }, tokens);
                        continue;
                    }

                    throw CloudProviderException.NotAuthenticated();
                }

                if (errno == 9000)
                {
                    throw CloudProviderException.CommandFailed(Localization.L("TeraBox isn't available in your region."));
                }

                return json;
            }
        }
    }

    private string CookieHeader()
        => string.Join("; ", Credentials.Cookies.OrderBy(c => c.Key, StringComparer.Ordinal).Select(c => $"{c.Key}={c.Value}"));

    /// <summary>TeraBox sets fresh cookies in its answers now and then; they replace the stored ones, so a restart doesn't fall back to old ones.</summary>
    private void AdoptCookies(HttpResponseMessage response)
    {
        if (!response.Headers.TryGetValues("Set-Cookie", out var values))
        {
            return;
        }

        TeraBoxCredentials updated;
        lock (_lock)
        {
            var cookies = new Dictionary<string, string>(_credentials.Cookies, StringComparer.Ordinal);
            foreach (var header in values)
            {
                if (ParseSetCookie(header) is not { } cookie)
                {
                    continue;
                }

                if (cookie.Expired)
                {
                    // Expiring the sign-in cookie would sign us out; leave that to TeraBox's
                    // next answer rather than trusting one header.
                    if (cookie.Name != SessionCookie)
                    {
                        cookies.Remove(cookie.Name);
                    }
                }
                else if (cookie.Value.Length > 0)
                {
                    cookies[cookie.Name] = cookie.Value;
                }
            }

            if (cookies.Count == _credentials.Cookies.Count && cookies.All(c => _credentials.Cookies.TryGetValue(c.Key, out var old) && old == c.Value))
            {
                return;
            }

            updated = _credentials = _credentials with { Cookies = cookies };
        }

        _credentialsChanged?.Invoke(updated);
    }

    /// <summary>A <c>Set-Cookie</c> header's name and value, and whether it deletes the cookie.</summary>
    internal static (string Name, string Value, bool Expired)? ParseSetCookie(string header)
    {
        var parts = header.Split(';');
        var pair = parts[0];
        var equals = pair.IndexOf('=', StringComparison.Ordinal);
        if (equals <= 0)
        {
            return null;
        }

        var name = pair[..equals].Trim();
        var value = pair[(equals + 1)..].Trim();
        var expired = false;
        foreach (var attribute in parts.Skip(1))
        {
            var separator = attribute.IndexOf('=', StringComparison.Ordinal);
            if (separator < 0)
            {
                continue;
            }

            var key = attribute[..separator].Trim();
            var setting = attribute[(separator + 1)..].Trim();
            if (key.Equals("max-age", StringComparison.OrdinalIgnoreCase)
                && long.TryParse(setting, NumberStyles.Integer, CultureInfo.InvariantCulture, out var seconds) && seconds <= 0)
            {
                expired = true;
            }
            else if (key.Equals("expires", StringComparison.OrdinalIgnoreCase)
                && DateTimeOffset.TryParse(setting.Replace('-', ' '), CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out var expires)
                && expires < DateTimeOffset.UtcNow)
            {
                expired = true;
            }
        }

        return (name, value, expired);
    }

    // MARK: - Listing

    public async Task<IReadOnlyList<CloudFileItem>> ListFolderAsync(string path, CancellationToken cancellationToken)
    {
        var dir = CloudPath.Normalize(path);
        var items = new List<CloudFileItem>();

        // A server that ignores "page" would answer the first page forever: a page is followed
        // by the first entry it starts with, which no later page of a real listing repeats.
        var guard = new PageGuard("TeraBox listing");
        for (var page = 1; ; page++)
        {
            var json = await ApiAsync("/api/list",
            [
                ("dir", dir), ("page", page.ToString(CultureInfo.InvariantCulture)), ("num", PageSize.ToString(CultureInfo.InvariantCulture)),
                ("order", "name"), ("desc", "0"),
            ], null, cancellationToken).ConfigureAwait(false);
            Check(json, dir);
            List<JsonElement> entries = json.TryGetProperty("list", out var list) && list.ValueKind == JsonValueKind.Array ? list.EnumerateArray().ToList() : [];
            items.AddRange(entries.Select(entry => Item(entry, dir)).OfType<CloudFileItem>());
            if (entries.Count < PageSize)
            {
                return items;
            }

            guard.Follow(Str(entries[0], "path") ?? entries[0].GetRawText());
        }
    }

    internal static CloudFileItem? Item(JsonElement entry, string folder)
    {
        if (entry.ValueKind != JsonValueKind.Object || Str(entry, "server_filename") is not { Length: > 0 } name)
        {
            return null;
        }

        var path = Str(entry, "path") is { Length: > 0 } given ? CloudPath.Normalize(given) : CloudPath.Combine(folder, name);
        var isFolder = (I64(entry, "isdir") ?? 0) == 1;

        // No checksum: the website's md5 isn't the file's plain MD5, so it can't be compared
        // with one computed here.

        // The time the file had where it came from, when TeraBox kept it.
        var local = I64(entry, "local_mtime") ?? 0;
        var server = I64(entry, "server_mtime") ?? 0;
        var seconds = local > 0 ? local : server;
        return new CloudFileItem(
            Str(entry, "fs_id") ?? path,
            name,
            path,
            isFolder,
            isFolder ? 0 : I64(entry, "size") ?? 0,
            seconds > 0 ? DateTimeOffset.FromUnixTimeSeconds(seconds) : CloudFileItem.UnknownDate);
    }

    public async Task<CloudFileItem> GetFileMetadataAsync(string path, CancellationToken cancellationToken)
    {
        path = CloudPath.Normalize(path);
        if (path == "/")
        {
            return new CloudFileItem("/", string.Empty, "/", true, 0, CloudFileItem.UnknownDate);
        }

        var json = await ApiAsync("/api/filemetas", [("target", JsonText(new[] { path }))], null, cancellationToken).ConfigureAwait(false);
        CheckMetas(json, path);
        return FirstInfo(json) is { } entry && Item(entry, CloudPath.Parent(path)) is { } item ? item : throw CloudProviderException.NotFound(path);
    }

    /// <summary>The details call answers a missing file with errno 12 ("not all done") and the reason in the file's own entry, or no entry at all.</summary>
    internal static void CheckMetas(JsonElement json, string path)
    {
        if (FirstInfo(json) is { } entry && (I64(entry, "errno") ?? 0) != 0)
        {
            Check(entry, path);
        }

        if (I64(json, "errno") == 12)
        {
            throw CloudProviderException.NotFound(path);
        }

        Check(json, path);
    }

    private static JsonElement? FirstInfo(JsonElement json)
        => json.TryGetProperty("info", out var info) && info.ValueKind == JsonValueKind.Array && info.GetArrayLength() > 0 ? info[0] : null;

    public async Task<long> FolderSizeAsync(string path, CancellationToken cancellationToken)
    {
        long total = 0;
        foreach (var entry in await ListFolderAsync(path, cancellationToken).ConfigureAwait(false))
        {
            total += entry.IsDirectory ? await FolderSizeAsync(entry.Path, cancellationToken).ConfigureAwait(false) : entry.Size;
        }

        return total;
    }

    public async Task<CloudStorageQuota?> StorageQuotaAsync(CancellationToken cancellationToken)
    {
        var json = await ApiAsync("/api/quota", [("checkexpire", "1"), ("checkfree", "1")], null, cancellationToken).ConfigureAwait(false);
        if ((I64(json, "errno") ?? 0) != 0 || I64(json, "used") is not { } used)
        {
            return null;
        }

        return new CloudStorageQuota(used, I64(json, "total"));
    }

    // MARK: - Download

    /// <summary>The file's download link, then the file. The link comes from the file's details; when TeraBox doesn't give one there, from the website's own download call.</summary>
    public async Task DownloadAsync(string remotePath, string localPath, ByteProgress? onBytes, CancellationToken cancellationToken)
    {
        var path = CloudPath.Normalize(remotePath);
        var link = await DownloadLinkAsync(path, cancellationToken).ConfigureAwait(false);
        using var request = new HttpRequestMessage(HttpMethod.Get, link);
        request.Headers.TryAddWithoutValidation("User-Agent", UserAgent);
        request.Headers.TryAddWithoutValidation("Cookie", CookieHeader());
        using var response = await _http.SendTransferAsync(request, cancellationToken).ConfigureAwait(false);
        var type = response.Content.Headers.ContentType?.MediaType ?? string.Empty;
        if (!response.IsSuccessStatusCode || type.Contains("text/html", StringComparison.OrdinalIgnoreCase))
        {
            SupportLogger.Shared.Log($"[TeraBox] download HTTP {(int)response.StatusCode}, {type}", "terabox", LogLevel.Error);
            throw response.IsSuccessStatusCode ? CloudProviderException.InvalidResponse() : MapStatus((int)response.StatusCode, path);
        }

        await HttpTransfer.SaveToFileAsync(response, localPath, onBytes, cancellationToken).ConfigureAwait(false);
    }

    internal async Task<Uri> DownloadLinkAsync(string path, CancellationToken cancellationToken)
    {
        var meta = await ApiAsync("/api/filemetas", [("target", JsonText(new[] { path })), ("dlink", "1"), ("origin", "dlna")], null, cancellationToken).ConfigureAwait(false);
        CheckMetas(meta, path);
        var entry = FirstInfo(meta);
        if (entry is { } info && Str(info, "dlink") is { Length: > 0 } link && Uri.TryCreate(link, UriKind.Absolute, out var url))
        {
            return url;
        }

        if (entry is not { } file || Str(file, "fs_id") is not { Length: > 0 } fsId)
        {
            throw CloudProviderException.NotFound(path);
        }

        SupportLogger.Shared.Log("[TeraBox] no link in the file's details; asking the download call", "terabox");
        return await SignedDownloadLinkAsync(fsId, path, cancellationToken).ConfigureAwait(false);
    }

    /// <summary>The website's own download call, signed the way the website signs it.</summary>
    internal async Task<Uri> SignedDownloadLinkAsync(string fsId, string path, CancellationToken cancellationToken)
    {
        var home = await ApiAsync("/api/home/info", [], null, cancellationToken).ConfigureAwait(false);
        var info = home.TryGetProperty("data", out var data) && data.ValueKind == JsonValueKind.Object ? data : default;
        if (info.ValueKind != JsonValueKind.Object || Str(info, "sign3") is not { } key || Str(info, "sign1") is not { } text)
        {
            throw CloudProviderException.CommandFailed(Localization.L("TeraBox didn't give a download link."));
        }

        var timestamp = Str(info, "timestamp") ?? DateTimeOffset.UtcNow.ToUnixTimeSeconds().ToString(CultureInfo.InvariantCulture);
        var json = await ApiAsync("/api/download",
        [
            ("type", "dlink"), ("vip", "2"), ("fidlist", $"[{fsId}]"),
            ("sign", DownloadSign(key, text)), ("timestamp", timestamp), ("need_speed", "0"),
        ], null, cancellationToken).ConfigureAwait(false);
        Check(json, path);
        if (json.TryGetProperty("dlink", out var links) && links.ValueKind == JsonValueKind.Array && links.GetArrayLength() > 0
            && Str(links[0], "dlink") is { Length: > 0 } link && Uri.TryCreate(link, UriKind.Absolute, out var url))
        {
            return url;
        }

        throw CloudProviderException.CommandFailed(Localization.L("TeraBox didn't give a download link."));
    }

    /// <summary>The download call's <c>sign</c>: <c>sign1</c> enciphered with RC4 under the key <c>sign3</c>, in Base64 — what the function TeraBox sends along computes.</summary>
    internal static string DownloadSign(string key, string text)
    {
        var keyBytes = Encoding.UTF8.GetBytes(key);
        if (keyBytes.Length == 0)
        {
            return string.Empty;
        }

        var state = new byte[256];
        for (var n = 0; n < 256; n++)
        {
            state[n] = (byte)n;
        }

        var j = 0;
        for (var n = 0; n < 256; n++)
        {
            j = (j + state[n] + keyBytes[n % keyBytes.Length]) & 0xFF;
            (state[n], state[j]) = (state[j], state[n]);
        }

        var input = Encoding.UTF8.GetBytes(text);
        var output = new byte[input.Length];
        var i = 0;
        j = 0;
        for (var n = 0; n < input.Length; n++)
        {
            i = (i + 1) & 0xFF;
            j = (j + state[i]) & 0xFF;
            (state[i], state[j]) = (state[j], state[i]);
            output[n] = (byte)(input[n] ^ state[(state[i] + state[j]) & 0xFF]);
        }

        return Convert.ToBase64String(output);
    }

    // MARK: - Upload

    /// <summary>
    /// The website's upload: announce the file with the MD5 of each block, send the blocks
    /// TeraBox asks for to its upload host, then create the file from them. A file TeraBox
    /// already has is created at once, without sending anything. An existing file is replaced.
    /// </summary>
    public async Task UploadAsync(string localPath, string remotePath, ByteProgress? onBytes, CancellationToken cancellationToken)
    {
        var path = CloudPath.Normalize(remotePath);
        CheckName(path);
        var folder = CloudPath.Parent(path);
        var info = new FileInfo(localPath);
        var size = info.Length;
        var mtime = new DateTimeOffset(info.LastWriteTimeUtc).ToUnixTimeSeconds().ToString(CultureInfo.InvariantCulture);
        var blockSize = BlockSize(size);
        var blocks = await BlockMd5sAsync(localPath, blockSize, cancellationToken).ConfigureAwait(false);
        var blockList = JsonText(blocks);
        var sizeText = size.ToString(CultureInfo.InvariantCulture);

        var pre = await ApiAsync("/api/precreate", [],
        [
            ("path", path), ("size", sizeText), ("isdir", "0"), ("autoinit", "1"), ("rtype", "3"),
            ("target_path", folder), ("block_list", blockList), ("local_mtime", mtime),
            ("file_limit_switch_v34", "true"),
        ], cancellationToken).ConfigureAwait(false);
        Check(pre, path);
        if (I64(pre, "return_type") == 2)
        {
            // TeraBox has the file already.
            onBytes?.Invoke(size);
            return;
        }

        if (Str(pre, "uploadid") is not { Length: > 0 } uploadId)
        {
            SupportLogger.Shared.Log("[TeraBox] precreate without an upload id", "terabox", LogLevel.Error);
            throw CloudProviderException.InvalidResponse();
        }

        HashSet<int> wanted = pre.TryGetProperty("block_list", out var asked) && asked.ValueKind == JsonValueKind.Array
            ? asked.EnumerateArray().Select(AsInt64).OfType<long>().Select(index => (int)index).ToHashSet()
            : [];
        var needed = wanted.Count > 0 ? wanted : Enumerable.Range(0, blocks.Count).ToHashSet();

        var host = await UploadHostAsync(cancellationToken).ConfigureAwait(false);
        await using (var stream = HttpTransfer.OpenForUpload(localPath))
        {
            var buffer = new byte[blockSize];
            for (var index = 0; index < blocks.Count; index++)
            {
                cancellationToken.ThrowIfCancellationRequested();
                var length = (int)Math.Min(blockSize, size - (index * blockSize));
                if (!needed.Contains(index))
                {
                    onBytes?.Invoke(length);
                    continue;
                }

                stream.Position = index * blockSize;
                var read = await stream.ReadAtLeastAsync(buffer.AsMemory(0, length), length, throwOnEndOfStream: false, cancellationToken).ConfigureAwait(false);
                await UploadBlockAsync(buffer.AsMemory(0, read), index, blocks[index], path, uploadId, host, cancellationToken).ConfigureAwait(false);
                onBytes?.Invoke(read);
            }
        }

        var created = await ApiAsync("/api/create", [],
        [
            ("path", path), ("size", sizeText), ("isdir", "0"), ("rtype", "3"), ("uploadid", uploadId),
            ("target_path", folder), ("block_list", blockList), ("local_mtime", mtime),
        ], cancellationToken).ConfigureAwait(false);
        Check(created, path);
    }

    /// <summary>Blocks of 4 MB; the size doubles for each 4 GB the file is larger.</summary>
    internal static long BlockSize(long size)
    {
        var block = BaseBlockSize;
        var threshold = 4L * 1024 * 1024 * 1024;
        while (size > threshold)
        {
            block *= 2;
            threshold *= 2;
        }

        return block;
    }

    internal static async Task<IReadOnlyList<string>> BlockMd5sAsync(string localPath, long blockSize, CancellationToken cancellationToken)
    {
        await using var stream = HttpTransfer.OpenForUpload(localPath);
        var buffer = new byte[blockSize];
        var sums = new List<string>();
        while (true)
        {
            var read = await stream.ReadAtLeastAsync(buffer, buffer.Length, throwOnEndOfStream: false, cancellationToken).ConfigureAwait(false);
            if (read == 0)
            {
                break;
            }

            sums.Add(Convert.ToHexStringLower(MD5.HashData(buffer.AsSpan(0, read))));
        }

        // An empty file is one empty block.
        return sums.Count == 0 ? [Convert.ToHexStringLower(MD5.HashData(Array.Empty<byte>()))] : sums;
    }

    /// <summary>The host blocks go to, as TeraBox names it for the account's region. The region's own lookup host comes first where there is one; <c>d.</c> answers for every account.</summary>
    private async Task<string> UploadHostAsync(CancellationToken cancellationToken)
    {
        if (Volatile.Read(ref _uploadHost) is { } known)
        {
            return known;
        }

        await _uploadHostGate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            if (_uploadHost is { } existing)
            {
                return existing;
            }

            var tokens = await CurrentPageTokensAsync(cancellationToken).ConfigureAwait(false);
            foreach (var lookup in UploadLookupHosts(tokens.ApiOrigin, tokens.DomainPrefix))
            {
                try
                {
                    using var request = new HttpRequestMessage(HttpMethod.Get, $"https://{lookup}/rest/2.0/pcs/file?method=locateupload");
                    request.Headers.TryAddWithoutValidation("User-Agent", UserAgent);
                    request.Headers.TryAddWithoutValidation("Cookie", CookieHeader());
                    using var response = await _http.SendApiAsync(request, cancellationToken).ConfigureAwait(false);
                    var body = await response.Content.ReadAsByteArrayAsync(cancellationToken).ConfigureAwait(false);
                    if (Parse(body) is { } json && Str(json, "host") is { Length: > 0 } host)
                    {
                        Volatile.Write(ref _uploadHost, host);
                        return host;
                    }
                }
                catch (CloudProviderException e) when (e.Kind == CloudErrorKind.NetworkError)
                {
                    // No such host for this region; the next one may answer.
                }

                SupportLogger.Shared.Log($"[TeraBox] no upload host from {lookup}", "terabox");
            }
        }
        finally
        {
            _uploadHostGate.Release();
        }

        SupportLogger.Shared.Log("[TeraBox] locateupload without a host", "terabox", LogLevel.Error);
        throw CloudProviderException.CommandFailed(Localization.L("TeraBox didn't say where to upload."));
    }

    internal static IReadOnlyList<string> UploadLookupHosts(string apiOrigin, string prefix)
    {
        var domain = RegistrableDomain(Uri.TryCreate(apiOrigin, UriKind.Absolute, out var url) ? url.Host : "terabox.com");
        var hosts = new List<string>();
        if (prefix.Length > 0 && prefix != "www")
        {
            hosts.Add($"{prefix}-data.{domain}");
        }

        hosts.Add($"d.{domain}");
        hosts.Add($"jp-data.{domain}");
        return hosts;
    }

    /// <summary>Sends one block from the caller's buffer as it is, never copied into a body of its own.</summary>
    private async Task UploadBlockAsync(ReadOnlyMemory<byte> data, int index, string md5, string path, string uploadId, string host, CancellationToken cancellationToken)
    {
        for (var attempt = 1; ; attempt++)
        {
            var tokens = await CurrentPageTokensAsync(cancellationToken).ConfigureAwait(false);
            var query = FormEncode(
            [
                ("method", "upload"), ("app_id", WebAppId), ("web", "1"), ("channel", "dubox"), ("clienttype", "0"),
                ("jsToken", tokens.JsToken), ("path", path), ("uploadid", uploadId), ("partseq", index.ToString(CultureInfo.InvariantCulture)),
            ]);
            var boundary = $"FileFluss-{Guid.NewGuid():N}";
            var head = Encoding.UTF8.GetBytes($"--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"blob\"\r\nContent-Type: application/octet-stream\r\n\r\n");
            var tail = Encoding.UTF8.GetBytes($"\r\n--{boundary}--\r\n");
            using var request = new HttpRequestMessage(HttpMethod.Post, $"https://{host}/rest/2.0/pcs/superfile2?{query}")
            {
                Content = new SegmentedContent(head, data, tail),
            };
            request.Content.Headers.TryAddWithoutValidation("Content-Type", $"multipart/form-data; boundary={boundary}");
            request.Headers.TryAddWithoutValidation("User-Agent", UserAgent);
            request.Headers.TryAddWithoutValidation("Cookie", CookieHeader());
            request.Headers.TryAddWithoutValidation("Origin", tokens.ApiOrigin);

            try
            {
                using var response = await _http.SendApiAsync(request, cancellationToken, TimeSpan.FromMinutes(5)).ConfigureAwait(false);
                var status = (int)response.StatusCode;
                var json = Parse(await response.Content.ReadAsByteArrayAsync(cancellationToken).ConfigureAwait(false));
                if (response.IsSuccessStatusCode && json is { } answer && Str(answer, "md5") == md5)
                {
                    return;
                }

                var code = json is { } failed ? I64(failed, "error_code") ?? I64(failed, "errno") ?? 0 : 0;
                SupportLogger.Shared.Log($"[TeraBox] block {index} not taken: HTTP {status}, code {code}", "terabox", LogLevel.Error);
                if (attempt >= 3)
                {
                    throw response.IsSuccessStatusCode
                        ? CloudProviderException.CommandFailed(Localization.L("TeraBox didn't accept the upload."))
                        : MapStatus(status);
                }
            }
            catch (CloudProviderException e) when (e.Kind == CloudErrorKind.NetworkError && attempt < 3)
            {
                SupportLogger.Shared.Log($"[TeraBox] block {index}: connection lost; trying again", "terabox");
            }

            await Delay(TimeSpan.FromSeconds(2), cancellationToken).ConfigureAwait(false);
        }
    }

    // MARK: - Changes

    public async Task CreateFolderAsync(string path, CancellationToken cancellationToken)
    {
        path = CloudPath.Normalize(path);
        if (path == "/")
        {
            return;
        }

        CheckName(path);
        var json = await ApiAsync("/api/create", [("a", "commit")],
        [
            ("path", path), ("isdir", "1"), ("rtype", "0"), ("block_list", "[]"),
        ], cancellationToken).ConfigureAwait(false);

        // A folder that's there already is what was asked for.
        if (I64(json, "errno") == -8)
        {
            return;
        }

        Check(json, path);
    }

    public Task DeleteAsync(string path, CancellationToken cancellationToken)
    {
        path = CloudPath.Normalize(path);
        if (path == "/")
        {
            throw CloudProviderException.CommandFailed(Localization.L("The root folder can't be deleted."));
        }

        return ManageAsync("delete", new[] { path }, path, cancellationToken);
    }

    public Task RenameAsync(string path, string newName, CancellationToken cancellationToken)
    {
        path = CloudPath.Normalize(path);
        CheckName(newName);
        return ManageAsync("rename", new[] { new Dictionary<string, string> { ["path"] = path, ["newname"] = newName } }, path, cancellationToken);
    }

    public Task MoveAsync(string path, string newPath, CancellationToken cancellationToken)
        => Relocate("move", path, newPath, cancellationToken);

    public Task CopyAsync(string path, string newPath, CancellationToken cancellationToken)
        => Relocate("copy", path, newPath, cancellationToken);

    private Task Relocate(string operation, string path, string newPath, CancellationToken cancellationToken)
    {
        path = CloudPath.Normalize(path);
        var target = CloudPath.Normalize(newPath);
        CheckName(target);
        var entry = new Dictionary<string, string> { ["path"] = path, ["dest"] = CloudPath.Parent(target), ["newname"] = CloudPath.Name(target) };
        return ManageAsync(operation, new[] { entry }, path, cancellationToken);
    }

    private async Task ManageAsync(string operation, object list, string path, CancellationToken cancellationToken)
    {
        var json = await ApiAsync("/api/filemanager", [("opera", operation), ("async", "0"), ("onnest", "fail")],
        [
            ("filelist", JsonText(list)), ("ondup", "fail"),
        ], cancellationToken).ConfigureAwait(false);
        if (json.TryGetProperty("info", out var results) && results.ValueKind == JsonValueKind.Array)
        {
            foreach (var result in results.EnumerateArray())
            {
                if ((I64(result, "errno") ?? 0) != 0)
                {
                    Check(result, path);
                }
            }
        }

        Check(json, path);
    }

    // MARK: - Names

    /// Whether TeraBox takes <paramref name="name"/>. It refuses <c>: ? | " &lt; &gt; *</c>,
    /// characters beyond the Basic Multilingual Plane (most emoji) and control characters other
    /// than CR, which macOS's "Icon\r" files carry.
    internal static bool AcceptsName(string name)
        => !name.EnumerateRunes().Any(rune => (rune.IsBmp && ":?|\"<>*".Contains((char)rune.Value))
            || rune.Value > 0xFFFF
            || (rune.Value < 0x20 && rune.Value != 0x0D)
            || rune.Value == 0x7F);

    /// Refuses a name TeraBox would refuse, before anything is sent, and says which: TeraBox itself answers only "invalid file name".
    internal static void CheckName(string path)
    {
        var name = CloudPath.Name(CloudPath.Normalize(path));
        if (!AcceptsName(name))
        {
            throw CloudProviderException.CommandFailed(Localization.L(
                "TeraBox doesn't accept the name “{0}”: names there can't contain : ? | \" < > *, most emoji or control characters. Rename it, then try again.", name));
        }
    }

    // MARK: - Answers

    /// <summary>TeraBox answers with an <c>errno</c>; 0 is success.</summary>
    internal static void Check(JsonElement json, string path)
    {
        var errno = I64(json, "errno") ?? 0;
        if (errno == 0)
        {
            return;
        }

        SupportLogger.Shared.Log($"[TeraBox] errno {errno}", "terabox", LogLevel.Error);
        throw errno switch
        {
            -6 => CloudProviderException.NotAuthenticated(),
            -7 => CloudProviderException.CommandFailed(Localization.L("Invalid file name.")),
            -8 or 12 or 31061 => CloudProviderException.CommandFailed(Localization.L("A file with that name already exists.")),
            -9 or 31066 => CloudProviderException.NotFound(path),
            -10 => CloudProviderException.QuotaExceeded(),
            58 => CloudProviderException.FileTooLarge(0, null),
            _ when (Str(json, "show_msg") ?? Str(json, "errmsg")) is { Length: > 0 } message => CloudProviderException.CommandFailed(message),
            _ => CloudProviderException.ServerError((int)errno),
        };
    }

    internal static CloudProviderException MapStatus(int status, string? path = null) => status switch
    {
        401 or 403 => CloudProviderException.NotAuthenticated(),
        _ => CloudHttp.StatusError((HttpStatusCode)status, path),
    };

    // MARK: - Helpers

    /// <summary><c>www.terabox.com</c> → <c>terabox.com</c>.</summary>
    internal static string RegistrableDomain(string host)
        => string.Join('.', host.ToLowerInvariant().Split('.', StringSplitOptions.RemoveEmptyEntries).TakeLast(2));

    /// <summary>The origin on another region host: <c>https://www.terabox.com</c> with <c>dm</c> → <c>https://dm.terabox.com</c>.</summary>
    internal static string? OriginWithPrefix(string origin, string prefix)
        => Uri.TryCreate(origin, UriKind.Absolute, out var url) && url.Host.Length > 0 ? $"https://{prefix}.{RegistrableDomain(url.Host)}" : null;

    private static string? Header(HttpResponseMessage response, string name)
        => response.Headers.TryGetValues(name, out var values) ? values.FirstOrDefault() : null;

    internal static string JsonText(object value) => JsonSerializer.Serialize(value, CompactJson);

    /// <summary>Every character but the unreserved ones percent-encoded, as the website sends them.</summary>
    internal static string FormEncode(IEnumerable<(string Key, string Value)> fields)
        => string.Join('&', fields.Select(f => $"{Uri.EscapeDataString(f.Key)}={Uri.EscapeDataString(f.Value)}"));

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
        => element.ValueKind == JsonValueKind.Object && element.TryGetProperty(key, out var value) ? AsInt64(value) : null;

    private static long? AsInt64(JsonElement value) => value.ValueKind switch
    {
        JsonValueKind.Number when value.TryGetInt64(out var number) => number,
        JsonValueKind.Number when value.TryGetDouble(out var real) => (long)real,
        JsonValueKind.String when long.TryParse(value.GetString()?.Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out var parsed) => parsed,
        _ => null,
    };
}
