// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Web;
using FileFluss.Core.Models;
using FileFluss.Core.Providers;
using FileFluss.Core.Providers.TeraBox;
using FileFluss.Core.Security;
using FileFluss.Core.Tests.Support;

namespace FileFluss.Core.Tests.Providers;

/// <summary>TeraBox through its website (macOS <c>TeraBoxTests</c>).</summary>
public sealed class TeraBoxProviderTests : IDisposable
{
    private const string Origin = "https://www.terabox.test";

    private readonly Guid _accountId = Guid.NewGuid();
    private readonly MemoryCredentialStore _store = new();
    private readonly FakeHttpHandler _http = new();
    private readonly string _temp = Path.Combine(Path.GetTempPath(), "ff-terabox-" + Guid.NewGuid().ToString("N"));

    public TeraBoxProviderTests() => Directory.CreateDirectory(_temp);

    public void Dispose() => Directory.Delete(_temp, recursive: true);

    private string Key => $"terabox.{_accountId}";

    // MARK: - Fixtures

    /// <summary>The drive page as TeraBox serves it to someone signed in, cut to what the client reads.</summary>
    private static string DrivePage(string jsToken = "ABC123", string bdstoken = "bds", string? origin = null, string prefix = "www")
    {
        var domain = origin is null
            ? $"\"urlDomainPrefix\":\"{prefix}\","
            : $"\"newDomain\":{{\"origin\":\"{origin}\",\"host\":\"x\",\"urlDomainPrefix\":\"{prefix}\"}},";
        return $"<script>var templateData = {{\"bdstoken\":\"{bdstoken}\",\"pcftoken\":\"p\",{domain}\"jsToken\":\"function%20fn%28a%29%7Bwindow.jsToken%20%3D%20a%7D%3Bfn%28%22{jsToken}%22%29\"}};</script>";
    }

    private static string Entry(string name, string folder = "/", bool isDir = false, long size = 10)
    {
        var path = folder == "/" ? $"/{name}" : $"{folder}/{name}";
        return $$"""{"server_filename":"{{name}}","path":"{{path}}","isdir":{{(isDir ? 1 : 0)}},"size":{{size}},"fs_id":1,"server_mtime":1700000000,"local_mtime":1600000000}""";
    }

    private static TeraBoxCredentials SignIn() => new()
    {
        Origin = Origin,
        Cookies = new Dictionary<string, string> { ["ndus"] = "session", ["browserid"] = "b" },
    };

    private FakeHttpHandler WithDrivePage(string? page = null)
        => _http.OnText(HttpMethod.Get, $"{Origin}/main", page ?? DrivePage(), mediaType: "text/html");

    private TeraBoxApiClient Client() => new(_http.CreateClient(), SignIn()) { Delay = (_, _) => Task.CompletedTask };

    private TeraBoxProvider Fresh() => new(_accountId, _store, _http) { Delay = (_, _) => Task.CompletedTask };

    private static string? Query(Uri uri, string name) => HttpUtility.ParseQueryString(uri.Query)[name];

    private static CloudProviderException? Error(string json, Action<JsonElement, string> check)
    {
        try
        {
            check(JsonSerializer.Deserialize<JsonElement>(json), "/x");
            return null;
        }
        catch (CloudProviderException e)
        {
            return e;
        }
    }

    // MARK: - Sign-in

    [Fact]
    public void TheSignInKeepsTeraBoxsCookiesAndWaitsForTheSessionCookie()
    {
        var page = new Uri("https://www.terabox.com/main?category=all");
        WebCookie[] cookies =
        [
            new("ndus", "s1", ".terabox.com"),
            new("csrfToken", "c", "www.terabox.com"),
            new("other", "x", ".example.com"),
            new("empty", string.Empty, ".terabox.com"),
        ];

        var credentials = TeraBoxApiClient.CredentialsFromCookies(cookies, page);

        Assert.NotNull(credentials);
        Assert.Equal("https://www.terabox.com", credentials.Origin);
        Assert.Equal(new Dictionary<string, string> { ["ndus"] = "s1", ["csrfToken"] = "c" }, credentials.Cookies);
        Assert.Null(TeraBoxApiClient.CredentialsFromCookies(cookies.Where(c => c.Name != "ndus"), page));
    }

    [Fact]
    public async Task ConnectingTakesTheCookiesFromTheSignInWindowAndKeepsThem()
    {
        WithDrivePage()
            .OnJson(HttpMethod.Get, "/passport/get_info", """{"errno":0,"data":{"display_name":"Robert"}}""")
            .OnJson(HttpMethod.Get, "/api/list", """{"errno":0,"list":[]}""");
        var prompt = new ScriptedConnectPrompt
        {
            WebSignInCookies = [new("ndus", "s1", ".terabox.test"), new("browserid", "b", ".terabox.test")],
            WebSignInPage = new Uri($"{Origin}/ai/index"),
        };
        using var provider = Fresh();

        var result = await provider.ConnectAsync(new ConnectValues("default", new Dictionary<string, string>()), prompt);

        Assert.Equal("Robert", result.AccountLabel);
        Assert.True(provider.IsAuthenticated);
        var request = Assert.Single(prompt.WebSignIns);
        Assert.Equal("https://www.terabox.com/login", request.StartUrl.AbsoluteUri);
        Assert.False(request.IsSignedIn(new Uri("https://www.terabox.com/login?redirect=main")));
        Assert.True(request.IsSignedIn(new Uri("https://www.terabox.com/ai/index")));
        var stored = _store.Load<TeraBoxCredentials>(Key);
        Assert.NotNull(stored);
        Assert.Equal(Origin, stored.Origin);
        Assert.Equal("s1", stored.Cookies["ndus"]);
        Assert.Equal("Robert", stored.UserName);

        var list = _http.Single(HttpMethod.Get, "/api/list");
        Assert.Equal("browserid=b; ndus=s1", list.Headers["Cookie"]);
    }

    [Fact]
    public async Task ClosingTheSignInWindowCancels()
    {
        using var provider = Fresh();
        var error = await Assert.ThrowsAsync<CloudProviderException>(
            () => provider.ConnectAsync(new ConnectValues("default", new Dictionary<string, string>()), new ScriptedConnectPrompt()));
        Assert.Equal(CloudErrorKind.Cancelled, error.Kind);
        Assert.Empty(_http.Requests);
    }

    [Fact]
    public void AStoredSignInIsTakenUpAgain()
    {
        _store.Save(Key, SignIn());
        using var provider = Fresh();
        Assert.True(provider.IsAuthenticated);

        _store.Save(Key, SignIn() with { Cookies = new Dictionary<string, string>() });
        using var signedOut = Fresh();
        Assert.False(signedOut.IsAuthenticated);
    }

    [Fact]
    public async Task FreshCookiesFromTeraBoxAreSavedAtOnce()
    {
        _store.Save(Key, SignIn());
        _http.On(HttpMethod.Get, $"{Origin}/main", (_, _) =>
        {
            var response = new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(DrivePage(), Encoding.UTF8, "text/html") };
            response.Headers.Add("Set-Cookie", "ndus=renewed; Path=/; Domain=.terabox.test");
            response.Headers.Add("Set-Cookie", "browserid=; expires=Thu, 01-Jan-1970 00:00:01 GMT");
            return response;
        }).OnJson(HttpMethod.Get, "/api/list", """{"errno":0,"list":[]}""");
        using var provider = Fresh();

        await provider.ListDirectoryAsync("/");

        Assert.Equal(new Dictionary<string, string> { ["ndus"] = "renewed" }, _store.Load<TeraBoxCredentials>(Key)!.Cookies);
    }

    [Fact]
    public void ThePageTokensComeOutOfTheDrivePage()
    {
        var tokens = TeraBoxApiClient.ParsePageTokens(DrivePage(origin: "https:\\/\\/dm.terabox.com", prefix: "dm"), "https://www.terabox.com");
        Assert.Equal(new TeraBoxApiClient.PageTokens("ABC123", "bds", "https://dm.terabox.com", "dm"), tokens);

        Assert.Equal("https://www.terabox.com", TeraBoxApiClient.ParsePageTokens(DrivePage(), "https://www.terabox.com")!.ApiOrigin);
        Assert.Null(TeraBoxApiClient.ParsePageTokens("<html></html>", "https://www.terabox.com"));
    }

    [Fact]
    public void RegionHostsAndDomains()
    {
        Assert.Equal("terabox.com", TeraBoxApiClient.RegistrableDomain("www.terabox.com"));
        Assert.Equal("https://jp.terabox.com", TeraBoxApiClient.OriginWithPrefix("https://www.terabox.com", "jp"));
    }

    // MARK: - Download signature

    [Fact]
    public void TheDownloadSignatureIsRc4InBase64()
    {
        // RC4's published test vector: key "Key", "Plaintext" → BB F3 16 E8 D9 40 AF 0A D3.
        Assert.Equal(Convert.ToBase64String([0xBB, 0xF3, 0x16, 0xE8, 0xD9, 0x40, 0xAF, 0x0A, 0xD3]), TeraBoxApiClient.DownloadSign("Key", "Plaintext"));
        Assert.Equal(string.Empty, TeraBoxApiClient.DownloadSign(string.Empty, "x"));
    }

    // MARK: - Listing

    [Fact]
    public async Task ListingsPageThroughKeepTheOriginalTimeAndSendThePageToken()
    {
        var firstPage = string.Join(',', Enumerable.Range(0, 100).Select(n => Entry($"f{n}.txt", "/Docs")));
        WithDrivePage().On(HttpMethod.Get, "/api/list", (request, _) =>
            FakeHttpHandler.Json($$"""{"errno":0,"list":[{{(Query(request.RequestUri!, "page") == "1" ? firstPage : Entry("Sub", "/Docs", isDir: true, size: 4096))}}]}"""));

        var items = await Client().ListFolderAsync("Docs/", CancellationToken.None);

        Assert.Equal(101, items.Count);
        Assert.Equal("/Docs/f0.txt", items[0].Path);
        Assert.Equal(DateTimeOffset.FromUnixTimeSeconds(1_600_000_000), items[0].ModificationDate);
        Assert.Null(items[0].Checksum);
        Assert.True(items[^1].IsDirectory);
        Assert.Equal(0, items[^1].Size);

        var calls = _http.Requests.Where(r => r.Uri.AbsolutePath == "/api/list").ToList();
        Assert.Equal(2, calls.Count);
        Assert.All(calls, call =>
        {
            Assert.Equal("ABC123", Query(call.Uri, "jsToken"));
            Assert.Equal("bds", Query(call.Uri, "bdstoken"));
            Assert.Equal("/Docs", Query(call.Uri, "dir"));
        });
    }

    [Fact]
    public async Task AServerThatIgnoresThePageStopsTheListingInsteadOfLoopingForever()
    {
        var fullPage = string.Join(',', Enumerable.Range(0, 100).Select(n => Entry($"f{n}.txt", "/Docs")));
        WithDrivePage().On(HttpMethod.Get, "/api/list", (_, _) => FakeHttpHandler.Json($$"""{"errno":0,"list":[{{fullPage}}]}"""));

        var error = await Assert.ThrowsAsync<CloudProviderException>(() => Client().ListFolderAsync("/Docs", CancellationToken.None));

        Assert.Equal(CloudErrorKind.InvalidResponse, error.Kind);
        Assert.Equal(2, _http.Requests.Count(r => r.Uri.AbsolutePath == "/api/list"));
    }

    [Fact]
    public async Task AStalePageTokenIsReadAgainFromThePage()
    {
        var fetches = 0;
        _http.On(HttpMethod.Get, $"{Origin}/main", (_, _) =>
            new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(DrivePage($"T{++fetches}"), Encoding.UTF8, "text/html") });
        _http.On(HttpMethod.Get, "/api/list", (request, _) => FakeHttpHandler.Json(
            Query(request.RequestUri!, "jsToken") == "T1" ? """{"errno":4000023}""" : """{"errno":0,"list":[]}"""));

        await Client().ListFolderAsync("/", CancellationToken.None);

        Assert.Equal(2, fetches);
        Assert.Equal("T2", Query(_http.Requests.Last().Uri, "jsToken"));
    }

    [Fact]
    public async Task ADrivePageWithoutABdstokenMeansSignedOut()
    {
        WithDrivePage(DrivePage(bdstoken: string.Empty));
        var error = await Assert.ThrowsAsync<CloudProviderException>(() => Client().ListFolderAsync("/", CancellationToken.None));
        Assert.Equal(CloudErrorKind.NotAuthenticated, error.Kind);
    }

    [Fact]
    public async Task TheAccountsRegionHostIsFollowed()
    {
        WithDrivePage().On(HttpMethod.Get, "/api/list", (request, _) =>
        {
            if (request.RequestUri!.Host == "dm.terabox.test")
            {
                return FakeHttpHandler.Json("""{"errno":0,"list":[]}""");
            }

            var moved = FakeHttpHandler.Json("""{"errno":-6}""");
            moved.Headers.Add("Url-Domain-Prefix", "dm");
            return moved;
        });

        await Client().ListFolderAsync("/", CancellationToken.None);

        Assert.Equal("dm.terabox.test", _http.Requests.Last().Uri.Host);
    }

    // MARK: - Download

    [Fact]
    public async Task ADownloadFollowsTheLinkFromTheFilesDetails()
    {
        WithDrivePage()
            .OnJson(HttpMethod.Get, "/api/filemetas", """{"errno":0,"info":[{"fs_id":7,"server_filename":"a.txt","dlink":"https://dl.terabox.test/file/a"}]}""")
            .OnBytes(HttpMethod.Get, "https://dl.terabox.test/file/a", "content"u8.ToArray());
        var target = Path.Combine(_temp, "a.txt");

        await Client().DownloadAsync("/a.txt", target, null, CancellationToken.None);

        Assert.Equal("content", await File.ReadAllTextAsync(target));
        var meta = _http.Single(HttpMethod.Get, "/api/filemetas");
        Assert.Equal("[\"/a.txt\"]", Query(meta.Uri, "target"));
        Assert.Equal("1", Query(meta.Uri, "dlink"));
    }

    [Fact]
    public async Task WithoutALinkInTheDetailsTheSignedDownloadCallGivesOne()
    {
        WithDrivePage()
            .OnJson(HttpMethod.Get, "/api/filemetas", """{"errno":0,"info":[{"fs_id":7,"server_filename":"a.txt"}]}""")
            .OnJson(HttpMethod.Get, "/api/home/info", """{"errno":0,"data":{"sign1":"Plaintext","sign3":"Key","timestamp":1700000000}}""")
            .OnJson(HttpMethod.Get, "/api/download", """{"errno":0,"dlink":[{"fs_id":7,"dlink":"https://dl.terabox.test/file/b"}]}""")
            .OnBytes(HttpMethod.Get, "https://dl.terabox.test/file/b", "signed"u8.ToArray());
        var target = Path.Combine(_temp, "b.txt");

        await Client().DownloadAsync("/a.txt", target, null, CancellationToken.None);

        Assert.Equal("signed", await File.ReadAllTextAsync(target));
        var download = _http.Single(HttpMethod.Get, "/api/download");
        Assert.Equal("[7]", Query(download.Uri, "fidlist"));
        Assert.Equal(TeraBoxApiClient.DownloadSign("Key", "Plaintext"), Query(download.Uri, "sign"));
        Assert.Equal("1700000000", Query(download.Uri, "timestamp"));
    }

    // MARK: - Upload

    [Fact]
    public async Task AnUploadAnnouncesTheBlocksSendsTheOnesAskedForAndCreatesTheFile()
    {
        var content = "hello terabox"u8.ToArray();
        var md5 = Convert.ToHexStringLower(MD5.HashData(content));
        WithDrivePage()
            .OnJson(HttpMethod.Post, "/api/precreate", """{"errno":0,"uploadid":"U1","return_type":1,"block_list":[0]}""")
            .OnJson(HttpMethod.Post, "/api/create", """{"errno":0}""")
            .OnJson(HttpMethod.Get, "https://d.terabox.test/rest/2.0/pcs/file?method=locateupload", """{"host":"c-up.terabox.test"}""")
            .OnJson(HttpMethod.Post, "https://c-up.terabox.test/rest/2.0/pcs/superfile2", $$"""{"md5":"{{md5}}"}""");
        var file = Path.Combine(_temp, "hello.txt");
        await File.WriteAllBytesAsync(file, content);
        long reported = 0;

        await Client().UploadAsync(file, "/Docs/hello.txt", bytes => reported += bytes, CancellationToken.None);

        Assert.Equal(content.Length, reported);
        Assert.Equal(
            new[] { "/main", "/api/precreate", "/rest/2.0/pcs/file", "/rest/2.0/pcs/superfile2", "/api/create" },
            _http.Requests.Select(r => r.Uri.AbsolutePath));
        var precreate = _http.Single(HttpMethod.Post, "/api/precreate");
        Assert.Contains($"block_list=%5B%22{md5}%22%5D", precreate.Body);
        Assert.Contains("target_path=%2FDocs", precreate.Body);
        Assert.Contains("rtype=3", precreate.Body);
        var block = _http.Single(HttpMethod.Post, "/superfile2");
        Assert.Equal("U1", Query(block.Uri, "uploadid"));
        Assert.Equal("0", Query(block.Uri, "partseq"));
        Assert.Equal("/Docs/hello.txt", Query(block.Uri, "path"));
        Assert.Contains("hello terabox", block.Body);
    }

    [Fact]
    public async Task AFileTeraBoxHasAlreadyIsCreatedWithoutSendingIt()
    {
        WithDrivePage().OnJson(HttpMethod.Post, "/api/precreate", """{"errno":0,"return_type":2}""");
        var file = Path.Combine(_temp, "same.txt");
        await File.WriteAllTextAsync(file, "same");

        await Client().UploadAsync(file, "/same.txt", null, CancellationToken.None);

        Assert.Equal(new[] { "/main", "/api/precreate" }, _http.Requests.Select(r => r.Uri.AbsolutePath));
    }

    [Fact]
    public void TheUploadHostIsLookedUpOnTheRegionsHostThenOnTeraBoxsGeneralOnes()
    {
        Assert.Equal(new[] { "d.terabox.com", "jp-data.terabox.com" }, TeraBoxApiClient.UploadLookupHosts("https://www.terabox.com", "www"));
        Assert.Equal(new[] { "dm-data.terabox.com", "d.terabox.com", "jp-data.terabox.com" }, TeraBoxApiClient.UploadLookupHosts("https://dm.terabox.com", "dm"));
    }

    [Fact]
    public void BlockSizesDoubleForEach4Gb()
    {
        const long gb = 1024L * 1024 * 1024;
        Assert.Equal(4 * 1024 * 1024, TeraBoxApiClient.BlockSize(10));
        Assert.Equal(4 * 1024 * 1024, TeraBoxApiClient.BlockSize(4 * gb));
        Assert.Equal(8 * 1024 * 1024, TeraBoxApiClient.BlockSize(5 * gb));
        Assert.Equal(16 * 1024 * 1024, TeraBoxApiClient.BlockSize(9 * gb));
    }

    // MARK: - Changes

    [Fact]
    public async Task MovesAndCopiesNameTheTargetFolderAndName()
    {
        WithDrivePage().OnJson(HttpMethod.Post, "/api/filemanager", """{"errno":0,"info":[{"errno":0}]}""");
        var client = Client();

        await client.MoveAsync("/a.txt", "/Docs/b.txt", CancellationToken.None);

        var move = _http.Single(HttpMethod.Post, "/api/filemanager");
        Assert.Equal("move", Query(move.Uri, "opera"));
        var form = HttpUtility.ParseQueryString(move.Body!);
        Assert.Equal("""[{"path":"/a.txt","dest":"/Docs","newname":"b.txt"}]""", form["filelist"]);
        Assert.Equal("fail", form["ondup"]);
    }

    [Fact]
    public async Task AFailedItemInAChangeIsReported()
    {
        WithDrivePage().OnJson(HttpMethod.Post, "/api/filemanager", """{"errno":12,"info":[{"errno":-9,"path":"/gone"}]}""");
        var error = await Assert.ThrowsAsync<CloudProviderException>(() => Client().DeleteAsync("/gone", CancellationToken.None));
        Assert.Equal(CloudErrorKind.NotFound, error.Kind);
    }

    [Fact]
    public async Task CreatingAFolderThatIsThereAlreadySucceeds()
    {
        WithDrivePage().OnJson(HttpMethod.Post, "/api/create", """{"errno":-8}""");
        await Client().CreateFolderAsync("/Docs", CancellationToken.None);
        var form = HttpUtility.ParseQueryString(_http.Single(HttpMethod.Post, "/api/create").Body!);
        Assert.Equal("1", form["isdir"]);
        Assert.Equal("/Docs", form["path"]);
    }

    [Theory]
    [InlineData("a:b.txt", false)]
    [InlineData("a?b", false)]
    [InlineData("a|b", false)]
    [InlineData("a\"b", false)]
    [InlineData("a<b", false)]
    [InlineData("a>b", false)]
    [InlineData("a*b", false)]
    [InlineData("emoji😀.txt", false)]
    [InlineData("flag🇩🇪", false)]
    [InlineData("tab\tx", false)]
    [InlineData("nl\nx", false)]
    [InlineData("del\u007Fx", false)]
    [InlineData("a\\b.txt", true)]
    [InlineData(" lead.txt", true)]
    [InlineData("trail.", true)]
    [InlineData(".DS_Store", true)]
    [InlineData("Icon\r", true)]
    [InlineData("sun☀.txt", true)]
    [InlineData("heart❤️.txt", true)]
    [InlineData("中文名.txt", true)]
    [InlineData("a%b#c&d+e;f'g", true)]
    public void TeraBoxsNameRules(string name, bool accepted) => Assert.Equal(accepted, TeraBoxApiClient.AcceptsName(name));

    [Fact]
    public async Task NamesTeraBoxRefusesAreRefusedBeforeAnythingIsSentNamingTheItem()
    {
        var client = Client();
        var error = await Assert.ThrowsAsync<CloudProviderException>(() => client.CreateFolderAsync("/Docs/Notes: 2026", CancellationToken.None));
        Assert.Equal(CloudErrorKind.CommandFailed, error.Kind);
        Assert.Contains("Notes: 2026", error.Message);
        await Assert.ThrowsAsync<CloudProviderException>(() => client.RenameAsync("/a.txt", "a?.txt", CancellationToken.None));
        await Assert.ThrowsAsync<CloudProviderException>(() => client.MoveAsync("/a.txt", "/B/😀.txt", CancellationToken.None));
        var file = Path.Combine(_temp, "x.txt");
        await File.WriteAllTextAsync(file, "x");
        await Assert.ThrowsAsync<CloudProviderException>(() => client.UploadAsync(file, "/a|b.txt", null, CancellationToken.None));
        Assert.Empty(_http.Requests);
    }

    // MARK: - Errors

    [Fact]
    public void ErrorsMapToWhatTheyMean()
    {
        Assert.Null(Error("""{"errno":0}""", TeraBoxApiClient.Check));
        Assert.Equal(CloudErrorKind.NotAuthenticated, Error("""{"errno":-6}""", TeraBoxApiClient.Check)!.Kind);
        Assert.Equal(CloudErrorKind.NotFound, Error("""{"errno":-9}""", TeraBoxApiClient.Check)!.Kind);
        Assert.Equal(CloudErrorKind.QuotaExceeded, Error("""{"errno":-10}""", TeraBoxApiClient.Check)!.Kind);
        var refused = Error("""{"errno":777,"show_msg":"Nope"}""", TeraBoxApiClient.Check)!;
        Assert.Equal((CloudErrorKind.CommandFailed, "Nope"), (refused.Kind, refused.Message));
        var server = Error("""{"errno":"31"}""", TeraBoxApiClient.Check)!;
        Assert.Equal((CloudErrorKind.ServerError, 31), (server.Kind, server.StatusCode));
    }

    [Fact]
    public void AMissingFilesDetailsAreNotFoundHoweverTeraBoxSaysIt()
    {
        static bool IsNotFound(string json) => Error(json, TeraBoxApiClient.CheckMetas)?.Kind == CloudErrorKind.NotFound;
        Assert.True(IsNotFound("""{"errno":12}"""));
        Assert.True(IsNotFound("""{"errno":12,"info":[{"errno":-9}]}"""));
        Assert.True(IsNotFound("""{"errno":0,"info":[{"errno":-9}]}"""));
        Assert.False(IsNotFound("""{"errno":0,"info":[{"errno":0,"server_filename":"x"}]}"""));
    }
}
