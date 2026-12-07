// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Net;
using System.Text;
using System.Text.Json;
using FileFluss.Core.Models;
using FileFluss.Core.Providers;
using FileFluss.Core.Providers.IDrive;
using FileFluss.Core.Security;
using FileFluss.Core.Tests.Support;

namespace FileFluss.Core.Tests.Providers;

/// <summary>
/// Port of the macOS <c>IDriveTests</c> — the sign-in token, listings, paths and upload
/// bodies — plus the HTTP behaviour of the Windows provider against a scripted server.
/// </summary>
[Collection("Localization")]
public sealed class IDriveTests
{
    private const string Server = "evsweb64.idrivesync.com";

    private static JsonElement Json(string text) => JsonSerializer.Deserialize<JsonElement>(text);

    private static string Jwt(object claims)
    {
        static string B64(byte[] data) => Convert.ToBase64String(data).Replace('+', '-').Replace('/', '_').TrimEnd('=');
        return $"{B64(Encoding.UTF8.GetBytes("{\"alg\":\"HS256\"}"))}.{B64(JsonSerializer.SerializeToUtf8Bytes(claims))}.signature";
    }

    private static readonly string AccountToken = Jwt(new { username = "someone@example.com", driveServerAddress = Server, exp = 1_900_000_000 });

    // MARK: - Pure helpers

    [Fact]
    public void TheSignInTokenNamesTheAccountAndItsCloudDriveServer()
    {
        var credentials = IDriveApiClient.CredentialsFromAccountToken($"\"{AccountToken}\"");
        Assert.Equal(AccountToken, credentials.AccountToken);
        Assert.Equal("someone@example.com", credentials.UserName);
        Assert.Equal(Server, credentials.DriveServer);
        Assert.Equal(DateTimeOffset.FromUnixTimeSeconds(1_900_000_000), IDriveApiClient.ExpiryOfAccountToken(AccountToken));
    }

    [Fact]
    public void ATokenWithoutADriveServerIsRefused()
    {
        Assert.Throws<CloudProviderException>(() => IDriveApiClient.CredentialsFromAccountToken(Jwt(new { username = "x" })));
        Assert.Throws<CloudProviderException>(() => IDriveApiClient.CredentialsFromAccountToken("not a token"));
    }

    [Fact]
    public void ListingsBecomeItemsWithFullPathsSizesAndDates()
    {
        var items = IDriveApiClient.Listing(Json("""
            {"message":"SUCCESS","path":"/FileFluss Test","contents":[
              {"name":"Docs","is_dir":true,"size":"0","lmd_web":"1700000000"},
              {"name":"a.txt","is_dir":false,"size":"1234","lmd_web":1700000000000},
              {"name":"link","is_dir":false,"url":"https://example.com"}]}
            """), "/FileFluss Test");
        Assert.Equal(2, items.Count);
        Assert.Equal("/FileFluss Test/Docs", items[0].Path);
        Assert.True(items[0].IsDirectory);
        Assert.Equal("/FileFluss Test/a.txt", items[1].Path);
        Assert.Equal(1234, items[1].Size);
        Assert.Equal(DateTimeOffset.FromUnixTimeSeconds(1_700_000_000), items[1].ModificationDate);
    }

    [Fact]
    public void AnUnreadableListingIsAnErrorNotAnEmptyFolder()
    {
        Assert.Throws<CloudProviderException>(() => IDriveApiClient.Listing(Json("""{"message":"ERROR"}"""), "/"));
        Assert.Throws<CloudProviderException>(() => IDriveApiClient.Listing(Json("""{"message":"SUCCESS","contents":[{"size":"1"}]}"""), "/"));
        Assert.Empty(IDriveApiClient.Listing(Json("""{"message":"SUCCESS"}"""), "/"));
    }

    [Fact]
    public void ErrorsMapToWhatTheyMean()
    {
        Assert.Null(IDriveApiClient.EvsError(Json("""{"message":"SUCCESS"}"""), null));
        Assert.Equal(CloudErrorKind.QuotaExceeded, IDriveApiClient.EvsError(Json("""{"message":"ERROR","desc":"OVER LIMIT"}"""), null)!.Kind);
        Assert.Equal(CloudErrorKind.NotFound, IDriveApiClient.EvsError(Json("""{"message":"ERROR","desc":"No such file or directory"}"""), "/x")!.Kind);
        var other = IDriveApiClient.EvsError(Json("""{"message":"ERROR","desc":"Something odd"}"""), null)!;
        Assert.Equal(CloudErrorKind.CommandFailed, other.Kind);
        Assert.Equal("Something odd", other.Message);
        Assert.True(IDriveApiClient.IsInvalidToken(Json("""{"message":"ERROR","desc":" invalid token "}""")));
    }

    [Fact]
    public void DeletesNameItemsTheWayTheWebAppDoes()
    {
        Assert.Equal("A/B/c.txt", IDriveApiClient.DeletePath("/A/B/c.txt"));
        Assert.Equal("/c.txt", IDriveApiClient.DeletePath("/c.txt"));
    }

    [Fact]
    public void ChunkSizesFollowTheWebApp()
    {
        Assert.Equal(1024 * 1024, IDriveApiClient.ChunkSize(2 * 1024 * 1024));
        Assert.Equal(4 * 1024 * 1024, IDriveApiClient.ChunkSize(17 * 1024 * 1024));
        Assert.Equal(16 * 1024 * 1024, IDriveApiClient.ChunkSize(200 * 1024 * 1024));
    }

    [Fact]
    public void UploadRequestsCarryTheFieldsInTheWebAppsOrder()
    {
        var body = Encoding.UTF8.GetString(IDriveApiClient.MultipartBody("B", [("chunk", "0")], Encoding.UTF8.GetBytes("hi"), "a\"b.txt", [("p", "/")]));
        Assert.Equal(
            "--B\r\nContent-Disposition: form-data; name=\"chunk\"\r\n\r\n0\r\n"
            + "--B\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a%22b.txt\"\r\nContent-Type: application/octet-stream\r\n\r\nhi\r\n"
            + "--B\r\nContent-Disposition: form-data; name=\"p\"\r\n\r\n/\r\n--B--\r\n",
            body);
        var closing = Encoding.UTF8.GetString(IDriveApiClient.MultipartBody("B", [], null, "x", []));
        Assert.Contains("name=\"file\"\r\n\r\nnull\r\n", closing, StringComparison.Ordinal);
    }

    // MARK: - Provider against a scripted server

    private static (IDriveProvider Provider, FakeHttpHandler Http, MemoryCredentialStore Store, Guid Id) Fresh()
    {
        var http = new FakeHttpHandler();
        var store = new MemoryCredentialStore();
        var id = Guid.NewGuid();
        var provider = new IDriveProvider(id, store, http) { Delay = (_, _) => Task.CompletedTask };
        return (provider, http, store, id);
    }

    private static FakeHttpHandler DriveToken(FakeHttpHandler http, string token = "drive-1")
        => http.OnJson(HttpMethod.Get, "/auth/authenticate/cloud/token/drive", $$"""{"driveToken":"{{token}}"}""");

    [Fact]
    public async Task ConnectingTakesTheTokenFromTheSignInWindowAndKeepsIt()
    {
        var (provider, http, store, id) = Fresh();
        DriveToken(http).OnJson(HttpMethod.Post, "/evs/v2/browseFolder", """{"message":"SUCCESS","contents":[]}""");
        var prompt = new ScriptedConnectPrompt { WebSignInResult = AccountToken };

        var result = await provider.ConnectAsync(new ConnectValues("default", new Dictionary<string, string>()), prompt);

        Assert.Equal("someone@example.com", result.AccountLabel);
        var request = Assert.Single(prompt.WebSignIns);
        Assert.Equal("https://www.idrive.com/idrive/login/loginForm", request.StartUrl.AbsoluteUri);
        Assert.False(request.IsSignedIn(new Uri("https://www.idrive.com/idrive/login/loginForm")));
        Assert.True(request.IsSignedIn(new Uri("https://www.idrive.com/app/webconsole/drive/all")));
        Assert.Equal(AccountToken, store.Load<IDriveCredentials>($"idrive.{id}")!.AccountToken);

        var tokenCall = http.Single(HttpMethod.Get, "/cloud/token/drive");
        Assert.Equal($"Bearer {AccountToken}", tokenCall.Headers["Authorization"]);
        var browse = http.Single(HttpMethod.Post, "/evs/v2/browseFolder");
        Assert.Equal($"https://{Server}/evs/v2/browseFolder", browse.Uri.AbsoluteUri);
        Assert.Equal("drive-1", browse.Headers["x-auth-token"]);
        Assert.Equal("p=%2F&json=yes&sync_acc=yes", browse.Body);
    }

    [Fact]
    public async Task ClosingTheSignInWindowCancels()
    {
        var (provider, http, _, _) = Fresh();
        var error = await Assert.ThrowsAsync<CloudProviderException>(
            () => provider.ConnectAsync(new ConnectValues("default", new Dictionary<string, string>()), new ScriptedConnectPrompt()));
        Assert.Equal(CloudErrorKind.Cancelled, error.Kind);
        Assert.Empty(http.Requests);
        Assert.False(provider.IsAuthenticated);
    }

    private static (IDriveProvider Provider, FakeHttpHandler Http, MemoryCredentialStore Store, Guid Id) Connected()
    {
        var (provider, http, store, id) = Fresh();
        store.Save($"idrive.{id}", IDriveApiClient.CredentialsFromAccountToken(AccountToken));
        provider = new IDriveProvider(id, store, http) { Delay = (_, _) => Task.CompletedTask };
        return (provider, http, store, id);
    }

    [Fact]
    public async Task AnInvalidDriveTokenIsFetchedAgainOnce()
    {
        var (provider, http, _, _) = Connected();
        var tokens = 0;
        http.On(HttpMethod.Get, "/cloud/token/drive", (_, _) => FakeHttpHandler.Json($$"""{"driveToken":"drive-{{++tokens}}"}"""));
        http.On(HttpMethod.Post, "/evs/v2/browseFolder", (request, _) =>
            request.Headers.GetValues("x-auth-token").Single() == "drive-1"
                ? FakeHttpHandler.Json("""{"message":"ERROR","desc":"INVALID TOKEN"}""", HttpStatusCode.Forbidden)
                : FakeHttpHandler.Json("""{"message":"SUCCESS","contents":[{"name":"a.txt","is_dir":false,"size":"3"}]}"""));

        var items = await provider.ListDirectoryAsync("/");

        Assert.Equal("/a.txt", Assert.Single(items).Path);
        Assert.Equal(2, tokens);
    }

    [Fact]
    public async Task ANewerAccountTokenFromIDriveIsSavedAtOnce()
    {
        var (provider, http, store, id) = Connected();
        var renewed = Jwt(new { username = "someone@example.com", driveServerAddress = Server, exp = 2_000_000_000 });
        http.On(HttpMethod.Get, "/cloud/token/drive", (_, _) =>
        {
            var response = FakeHttpHandler.Json("""{"driveToken":"drive-1"}""");
            response.Headers.TryAddWithoutValidation("x-reverse-access-tkn", renewed);
            return response;
        });
        http.OnJson(HttpMethod.Post, "/evs/v2/browseFolder", """{"message":"SUCCESS","contents":[]}""");

        await provider.ListDirectoryAsync("/");

        Assert.Equal(renewed, store.Load<IDriveCredentials>($"idrive.{id}")!.AccountToken);
    }

    [Fact]
    public async Task ASignedOutSessionAsksForANewSignIn()
    {
        var (provider, http, _, _) = Connected();
        http.On(HttpMethod.Get, "/cloud/token/drive", (_, _) =>
        {
            var response = new HttpResponseMessage((HttpStatusCode)451);
            response.Headers.TryAddWithoutValidation("x-active-status", "logout");
            return response;
        });

        var error = await Assert.ThrowsAsync<CloudProviderException>(() => provider.ListDirectoryAsync("/"));
        Assert.Equal(CloudErrorKind.NotAuthenticated, error.Kind);
    }

    [Fact]
    public async Task DeletingSendsTheWebAppsPathAndGoesToTheTrash()
    {
        var (provider, http, _, _) = Connected();
        DriveToken(http).OnJson(HttpMethod.Post, "/evs/v2/deleteFile", """{"message":"SUCCESS"}""");

        await provider.DeleteItemAsync("/FileFluss Test/a b.txt");

        Assert.Equal("trash=no&p=FileFluss%20Test%2Fa%20b.txt&json=yes&sync_acc=yes", http.Single(HttpMethod.Post, "/deleteFile").Body);
    }

    [Fact]
    public async Task MovingToAnotherNameMovesThenRenames()
    {
        var (provider, http, _, _) = Connected();
        DriveToken(http)
            .OnJson(HttpMethod.Post, "/evs/v2/move", """{"message":"SUCCESS","contents":[{"result":"SUCCESS"}]}""")
            .OnJson(HttpMethod.Post, "/evs/v2/renameFileFolder", """{"message":"SUCCESS"}""");

        await provider.MoveItemAsync("/A/x.txt", "/B/y.txt");

        Assert.Equal("p=%2FB&fileFolderPaths=%2FA%2Fx.txt&json=yes&sync_acc=yes", http.Single(HttpMethod.Post, "/move").Body);
        Assert.Equal("oldpath=%2FB%2Fx.txt&newpath=%2FB%2Fy.txt&json=yes&sync_acc=yes", http.Single(HttpMethod.Post, "/renameFileFolder").Body);
    }

    [Fact]
    public async Task AFailedItemInAMoveIsReported()
    {
        var (provider, http, _, _) = Connected();
        DriveToken(http).OnJson(HttpMethod.Post, "/evs/v2/move", """{"message":"SUCCESS","contents":[{"result":"ERROR","desc":"Destination exists"}]}""");

        var error = await Assert.ThrowsAsync<CloudProviderException>(() => provider.MoveItemAsync("/A/x.txt", "/B/x.txt"));
        Assert.Equal("Destination exists", error.Message);
    }

    [Fact]
    public async Task ASmallFileGoesUpInOneRequestWithItsMd5()
    {
        var (provider, http, _, _) = Connected();
        DriveToken(http)
            .OnJson(HttpMethod.Post, "/evs/v2/upload_session", """{"message":"SUCCESS","upload_session_id":"S1"}""")
            .OnJson(HttpMethod.Post, "/evs/v2/upload", """{"message":"SUCCESS"}""");
        var file = Path.GetTempFileName();
        try
        {
            await File.WriteAllTextAsync(file, "hello");
            long reported = 0;
            await provider.UploadFileAsync(file, "/Docs/hello.txt", bytes => reported += bytes);

            Assert.Equal(5, reported);
            var upload = http.Requests.Single(r => r.Uri.AbsolutePath == "/evs/v2/upload");
            Assert.Contains("name=\"totalChunks\"\r\n\r\n1\r\n", upload.Body, StringComparison.Ordinal);
            Assert.Contains("name=\"p\"\r\n\r\n/Docs\r\n", upload.Body, StringComparison.Ordinal);
            Assert.Contains("name=\"total_checksum\"\r\n\r\n5d41402abc4b2a76b9719d911017c592\r\n", upload.Body, StringComparison.Ordinal);
            Assert.DoesNotContain("upload_session_id", upload.Body, StringComparison.Ordinal);
        }
        finally
        {
            File.Delete(file);
        }
    }

    [Fact]
    public async Task ALargerFileGoesUpInChunksAndAClosingCall()
    {
        var (provider, http, _, _) = Connected();
        DriveToken(http)
            .OnJson(HttpMethod.Post, "/evs/v2/upload_session", """{"message":"SUCCESS","upload_session_id":"S1"}""")
            .OnJson(HttpMethod.Post, "/evs/v2/upload", """{"message":"SUCCESS"}""");
        var file = Path.GetTempFileName();
        try
        {
            // A different letter per chunk: every chunk is sent from the same reused buffer, so
            // each request must carry its own chunk, not whatever the buffer held later.
            const int Mb = 1024 * 1024;
            await File.WriteAllBytesAsync(file, [.. Enumerable.Repeat((byte)'a', Mb), .. Enumerable.Repeat((byte)'b', Mb), .. Enumerable.Repeat((byte)'c', 10)]);
            long reported = 0;
            await provider.UploadFileAsync(file, "/big.bin", bytes => reported += bytes);

            Assert.Equal((2 * 1024 * 1024) + 10, reported);
            var uploads = http.Requests.Where(r => r.Uri.AbsolutePath == "/evs/v2/upload").ToList();
            Assert.Equal(4, uploads.Count);
            Assert.Contains("\r\n\r\n" + new string('a', Mb) + "\r\n--", uploads[0].Body, StringComparison.Ordinal);
            Assert.Contains("\r\n\r\n" + new string('b', Mb) + "\r\n--", uploads[1].Body, StringComparison.Ordinal);
            Assert.Contains("\r\n\r\n" + new string('c', 10) + "\r\n--", uploads[2].Body, StringComparison.Ordinal);
            Assert.All(uploads, u => Assert.Contains("name=\"upload_session_id\"\r\n\r\nS1\r\n", u.Body, StringComparison.Ordinal));
            Assert.Contains("name=\"chunk\"\r\n\r\n3\r\n", uploads[3].Body, StringComparison.Ordinal);
            Assert.Contains("name=\"close_session\"\r\n\r\ntrue\r\n", uploads[3].Body, StringComparison.Ordinal);
            Assert.Contains("name=\"file\"\r\n\r\nnull\r\n", uploads[3].Body, StringComparison.Ordinal);
        }
        finally
        {
            File.Delete(file);
        }
    }

    [Fact]
    public async Task AJsonFileStreamsToDiskInsteadOfBeingHeldInMemory()
    {
        var (provider, http, _, _) = Connected();
        var json = "[" + string.Join(",", Enumerable.Range(0, 5000).Select(i => i.ToString(System.Globalization.CultureInfo.InvariantCulture))) + "]";
        DriveToken(http).On(HttpMethod.Get, "downloadFile", (_, _) => FakeHttpHandler.Json(json));
        var folder = Directory.CreateTempSubdirectory("ff-idrive-");
        try
        {
            var target = Path.Combine(folder.FullName, "data.json");
            long reported = 0;
            await provider.DownloadFileAsync("/data.json", target, bytes => reported += bytes);

            Assert.Equal(json, await File.ReadAllTextAsync(target));
            Assert.Equal(Encoding.UTF8.GetByteCount(json), reported);
            Assert.Single(Directory.GetFiles(folder.FullName));
        }
        finally
        {
            folder.Delete(recursive: true);
        }
    }

    [Fact]
    public async Task ASmallJsonFileIsSavedAndAnErrorAnswerIsNot()
    {
        var (provider, http, _, _) = Connected();
        var answers = new Queue<HttpResponseMessage>([
            FakeHttpHandler.Json("""{"a":1}"""),
            FakeHttpHandler.Json("""{"message":"ERROR","desc":"No such file or directory"}"""),
        ]);
        DriveToken(http).On(HttpMethod.Get, "downloadFile", (_, _) => answers.Dequeue());
        var folder = Directory.CreateTempSubdirectory("ff-idrive-");
        try
        {
            var target = Path.Combine(folder.FullName, "small.json");
            await provider.DownloadFileAsync("/small.json", target);
            Assert.Equal("""{"a":1}""", await File.ReadAllTextAsync(target));

            var missing = Path.Combine(folder.FullName, "missing.json");
            await Assert.ThrowsAsync<CloudProviderException>(() => provider.DownloadFileAsync("/missing.json", missing));
            Assert.False(File.Exists(missing));
            Assert.Single(Directory.GetFiles(folder.FullName));
        }
        finally
        {
            folder.Delete(recursive: true);
        }
    }

    [Fact]
    public void IsACloudStorageProviderNamedIDrive()
    {
        Assert.Equal("IDrive", CloudProviderType.IDrive.DisplayName());
        Assert.Equal(ProviderCategory.CloudStorage, CloudProviderType.IDrive.Category());
        Assert.Equal("\"idrive\"", JsonSerializer.Serialize(CloudProviderType.IDrive));
    }
}
