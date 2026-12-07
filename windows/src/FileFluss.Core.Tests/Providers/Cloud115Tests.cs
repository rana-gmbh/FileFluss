// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Text;
using System.Text.Json;
using FileFluss.Core.Formatting;
using FileFluss.Core.Models;
using FileFluss.Core.Providers;
using FileFluss.Core.Providers.Cloud115;
using FileFluss.Core.Security;
using FileFluss.Core.Services;
using FileFluss.Core.Tests.Support;

namespace FileFluss.Core.Tests.Providers;

/// <summary>
/// Port of the macOS <c>Cloud115Tests</c> — 115's encodings, how listings become entries — plus
/// the HTTP behaviour of the Windows provider against a scripted server.
/// </summary>
[Collection("Localization")]
public sealed class Cloud115Tests
{
    private static JsonElement Json(string text) => JsonSerializer.Deserialize<JsonElement>(text);

    // MARK: - Encodings

    [Fact]
    public void RsaWith115sPublicKeyMatchesAModexpComputedElsewhere()
    {
        byte[] block = [0, 2, .. Enumerable.Range(1, 125).Select(i => (byte)i), 0];
        var expected = Convert.FromHexString(
            "5ead52bfd362414e7caded2d545d2627d70c40ac0eb13fdead3fcba13a8b2da12f20010bf391829f897e7b50b65d94e6" +
            "6bf83d04bd1ccbe079ca25139c6f39da81f880e722989cb4898c24b3e45cd36b1aafc5c9f77d885ae0370167d28ba4e9" +
            "311d9f625867656a3a0c39c44a793329e4e527eb2940ade6c3d134159746f462");
        Assert.Equal(expected, Cloud115Crypto.RsaPublic(block));
    }

    [Fact]
    public void M115RequestsComeOutAsWholeRsaBlocks()
    {
        var encoded = Cloud115Crypto.M115Encode(Encoding.UTF8.GetBytes("""{"pickcode":"abcdefghijklmnop"}"""), Cloud115Crypto.M115Key());
        Assert.Equal(128, Convert.FromBase64String(encoded).Length);
    }

    [Fact]
    public void TheXorScramblingUndoesItself()
    {
        var key = Cloud115Crypto.XorDeriveKey(Enumerable.Range(0, 16).Select(i => (byte)i).ToArray(), 4);
        var original = Encoding.UTF8.GetBytes("hello, 115 – a payload of odd length");
        var data = original.ToArray();
        Cloud115Crypto.XorTransform(data, key);
        Assert.NotEqual(original, data);
        Cloud115Crypto.XorTransform(data, key);
        Assert.Equal(original, data);
    }

    [Fact]
    public void Crc32IsTheIeeeOne() => Assert.Equal(0xCBF43926u, Cloud115Crypto.Crc32("123456789"u8));

    [Fact]
    public void Lz4BlocksWithLiteralsAndABackReferenceDecode()
    {
        // "abc", then 9 bytes copied from 3 back, then "!".
        byte[] block = [0x35, 0x61, 0x62, 0x63, 0x03, 0x00, 0x10, 0x21];
        Assert.Equal("abcabcabcabc!", Encoding.UTF8.GetString(Cloud115Crypto.Lz4DecompressBlock(block, 100)));
    }

    [Fact]
    public void ABrokenLz4ReferenceIsRefusedNotReadOutOfBounds()
        => Assert.Throws<CloudProviderException>(() => Cloud115Crypto.Lz4DecompressBlock([0x10, 0x61, 0x09, 0x00], 100));

    [Fact]
    public void AnEc115AnswerDecryptsToItsLz4Payload()
    {
        var json = """{"status":2,"statuscode":0}"""u8.ToArray();
        // One literal-only LZ4 sequence: length nibble 15, then the rest.
        byte[] block = [0xF0, (byte)(json.Length - 15), .. json];
        block = [(byte)(block.Length & 0xff), (byte)(block.Length >> 8), .. block];
        Assert.Equal(json, Cloud115Crypto.EcDecrypt(Cloud115Crypto.EcEncrypt(block)));
    }

    [Fact]
    public void TheKecTokenIs48BytesWithItsCrcAtTheEnd()
    {
        var token = Convert.FromBase64String(Cloud115Crypto.EcToken(1_796_304_134));
        Assert.Equal(48, token.Length);
        // The time, in seconds, little-endian in bytes 20…23, masked with byte 15.
        var mask = token[15];
        var time = 0u;
        for (var i = 0; i < 4; i++)
        {
            time |= (uint)(token[20 + i] ^ mask) << (8 * i);
        }

        Assert.Equal(1_796_304_134u, time);
        var crc = Cloud115Crypto.Crc32([.. "^j>WD3Kr?J2gLFjD4W2y@"u8, .. token.AsSpan(0, 44)]);
        Assert.Equal(new[] { (byte)crc, (byte)(crc >> 8), (byte)(crc >> 16), (byte)(crc >> 24) }, token[44..]);
    }

    [Fact]
    public void OssV1SignaturesSortTheXossHeaders()
    {
        var header = Cloud115Crypto.OssAuthorization(
            "PUT",
            "application/octet-stream",
            "Thu, 03 Dec 2026 12:00:00 GMT",
            new Dictionary<string, string> { ["x-oss-security-token"] = "tok", ["X-OSS-Callback"] = "Y2I=" },
            "/bucket/obj/key",
            "id",
            "secret");
        Assert.Equal("OSS id:MCvpNxvD9wMjwLXgQXNBSjxikB0=", header);
    }

    [Fact]
    public void HttpDatesAreRfc1123InGmt()
        => Assert.Equal("Thu, 03 Dec 2026 12:00:00 GMT", Cloud115Crypto.HttpDate(new DateTimeOffset(2026, 12, 3, 13, 0, 0, TimeSpan.FromHours(1))));

    [Fact]
    public void TheUploadSignaturesMatchTheirRecipe()
    {
        var inner = Cloud115Crypto.Sha1Hex(Encoding.UTF8.GetBytes("42" + "ABC" + "U_1_0" + "0"));
        Assert.Equal(Cloud115Crypto.Sha1Hex(Encoding.UTF8.GetBytes("key" + inner + "000000")).ToUpperInvariant(),
            Cloud115Crypto.UploadSignature("42", "key", "ABC", "U_1_0"));
        Assert.Equal(32, Cloud115Crypto.UploadToken("42", "ABC", "10", string.Empty, string.Empty, "1", "36.0.1").Length);
    }

    [Theory]
    [InlineData("", "", "36.0.1", "a22d6cfe59fff8198fd2dcec2fbf8c51")]
    [InlineData("2BC2FE51", "ABCDEF", "36.0.1", "d5332deae1c79d1b0224672292ae4791")]
    public void TheUploadTokenCarriesTheClientVersionItIsTold(string signKey, string signValue, string version, string expected)
    {
        // Golden values worked out apart from this code; the Mac checks the same.
        const string fileId = "3F786850E387550FDAB836ED7E6DC881DE23001B";
        Assert.Equal(expected, Cloud115Crypto.UploadToken("103708085", fileId, "12", signKey, signValue, "1796304134000", version));
        Assert.NotEqual(expected, Cloud115Crypto.UploadToken("103708085", fileId, "12", signKey, signValue, "1796304134000", "27.0.5.7"));
    }

    [Fact]
    public void TheUploadStartIsLaidOutAs115sOwnClientsSendIt()
    {
        const string fileId = "3F786850E387550FDAB836ED7E6DC881DE23001B";
        List<(string, string)> Form(string signKey, string signValue)
            => Cloud115ApiClient.CookieInitForm("103708085", "key", "a b.txt", "12", fileId, "U_1_42", signKey, signValue, "1796304134");

        var first = Form(string.Empty, string.Empty);
        // 115 refuses an appid, and a layout other than its clients'.
        Assert.Equal(
            ["appversion", "fileid", "filename", "filesize", "sig", "t", "target", "token", "topupload", "userid", "userkey"],
            first.Select(field => field.Item1));
        var values = first.ToDictionary(field => field.Item1, field => field.Item2);
        Assert.Equal(Cloud115Crypto.UploadAppVersion, values["appversion"]);
        Assert.Equal("key", values["userkey"]);
        Assert.Equal(
            Cloud115Crypto.UploadToken("103708085", fileId, "12", string.Empty, string.Empty, "1796304134", Cloud115Crypto.UploadAppVersion),
            values["token"]);
        var second = Form("2BC2FE51", "ABCDEF").Select(field => field.Item1).ToList();
        Assert.Contains("sign_key", second);
        Assert.Equal(second.Order(StringComparer.Ordinal), second);
        Assert.Contains("115disk/" + Cloud115Crypto.UploadAppVersion, Cloud115ApiClient.UploadUserAgent, StringComparison.Ordinal);
    }

    // MARK: - QR code

    [Fact]
    public void QrCodesAreValidPngsOfTheRightSize()
    {
        var png = QrCodeImage.Png("https://115.com/scan/dg-0123456789abcdef0123456789abcdef", scale: 10);
        Assert.Equal(new byte[] { 0x89, 0x50, 0x4E, 0x47 }, png[..4]);

        // 54 bytes need version 4 at level M: 33 modules, plus 4 on each side, at 10 px.
        var width = (png[16] << 24) | (png[17] << 16) | (png[18] << 8) | png[19];
        Assert.Equal((33 + 8) * 10, width);
    }

    [Fact]
    public void QrCodesCarryTheirFinderPatternsAndTimingLines()
    {
        var modules = QrCodeImage.Encode("115"u8.ToArray());
        Assert.Equal(21, modules.GetLength(0));
        for (var i = 0; i < 7; i++)
        {
            // The finder's dark outer ring, top-left.
            Assert.True(modules[0, i]);
            Assert.True(modules[i, 0]);
        }

        Assert.False(modules[1, 1]);
        Assert.True(modules[3, 3]);
        for (var i = 8; i < 13; i++)
        {
            Assert.Equal(i % 2 == 0, modules[6, i]);
        }
    }

    // MARK: - Listings

    [Fact]
    public void OpenPlatformListingsLeaveTheRecycleBinOut()
    {
        var json = Json("""
            {"state":true,"cid":"2000000000000000001","count":3,"data":[
              {"fid":"2000000000000000002","aid":"1","pid":"2000000000000000001","fc":"0","fn":"Fotos","upt":1764000000},
              {"fid":"2000000000000000003","aid":"1","fc":"1","fn":"Bericht.pdf","fs":12345,"pc":"abcpick","sha1":"AABBCC","upt":1764000100},
              {"fid":"2000000000000000004","aid":"7","fc":"1","fn":"Gelöscht.txt","fs":1}
            ]}
            """);
        var page = Cloud115ApiClient.OpenListingPage(json, "2000000000000000001");
        Assert.Equal(["Fotos", "Bericht.pdf"], page.Entries.Select(e => e.Name));
        Assert.True(page.Entries[0].IsFolder);
        Assert.Equal("2000000000000000003", page.Entries[1].Id);
        Assert.Equal("abcpick", page.Entries[1].PickCode);
        Assert.Equal(12345, page.Entries[1].Size);
        Assert.Equal(3, page.Consumed);
        Assert.Equal("/Docs/Bericht.pdf", page.Entries[1].ToItem("/Docs").Path);
        Assert.Equal("aabbcc", page.Entries[1].ToItem("/Docs").Checksum);
    }

    [Fact]
    public void AListingForAnotherFolderThanAskedIsNotTakenForIt()
    {
        // 115 answers an id it doesn't know with the root.
        var json = Json("""{"state":true,"cid":0,"count":1,"data":[{"fid":"1","fc":"0","fn":"A"}]}""");
        Assert.Equal(CloudErrorKind.NotFound, Assert.Throws<CloudProviderException>(() => Cloud115ApiClient.OpenListingPage(json, "123")).Kind);
    }

    [Fact]
    public void WebApiListingsTakeAFoldersIdFromCidAndAFilesFromFid()
    {
        var json = Json("""
            {"state":true,"cid":"0","count":2,"data":[
              {"cid":"3000000000000000001","pid":"0","n":"Musik","t":"1764000000"},
              {"fid":"3000000000000000002","cid":"0","n":"Lied.mp3","s":"4096","pc":"pick2","sha":"DDEE","t":"2026-12-03 15:04"}
            ]}
            """);
        var page = Cloud115ApiClient.CookieListingPage(json, "0");
        Assert.Equal(2, page.Entries.Count);
        Assert.True(page.Entries[0].IsFolder);
        Assert.Equal("3000000000000000001", page.Entries[0].Id);
        Assert.False(page.Entries[1].IsFolder);
        Assert.Equal("3000000000000000002", page.Entries[1].Id);
        Assert.Equal(4096, page.Entries[1].Size);

        // 15:04 in China is 07:04 UTC.
        Assert.Equal(new DateTimeOffset(2026, 12, 3, 7, 4, 0, TimeSpan.Zero), page.Entries[1].Modified);
    }

    [Fact]
    public void ADownloadLinkIsFoundUnderTheFilesId()
    {
        Assert.Equal("https://cdn.115.com/a?t=1",
            Cloud115ApiClient.FirstDownloadLink(Json("""{"2323423573680609857":{"file_name":"a.txt","url":{"url":"https://cdn.115.com/a?t=1"}}}""")));
        Assert.Null(Cloud115ApiClient.FirstDownloadLink(Json("""{"1":{"file_name":"a.txt","url":false}}""")));
    }

    [Fact]
    public void CodesThatEndTheSignIn()
    {
        Assert.True(Cloud115ApiClient.IsAuthCode(99));
        Assert.True(Cloud115ApiClient.IsAuthCode(40140125));
        Assert.True(Cloud115ApiClient.IsAuthCode(990001));
        Assert.False(Cloud115ApiClient.IsAuthCode(20004));
    }

    [Fact]
    public void TheRangeCheckHashesBothEndsOfTheRange()
    {
        var path = Path.Combine(Path.GetTempPath(), $"115-range-{Guid.NewGuid()}");
        File.WriteAllText(path, "0123456789");
        try
        {
            // SHA-1 of "2345".
            Assert.Equal("D2F75E8204FEDF2EACD261E2461B2964E3BFD5BE", Cloud115ApiClient.Sha1OfRange(path, "2-5"));
            var digest = Cloud115ApiClient.DigestOf(path);
            Assert.Equal(10, digest.Size);
            Assert.Equal(digest.Sha1, digest.PreId);
            Assert.Equal("87ACEC17CD9DCD20A716CC2CF67417B71C8A7016", digest.Sha1);
        }
        finally
        {
            File.Delete(path);
        }
    }

    [Fact]
    public void ARangePastTheEndHashesWhatTheFileHasWithoutAllocatingTheRange()
    {
        var path = Path.Combine(Path.GetTempPath(), $"115-range-{Guid.NewGuid()}");
        File.WriteAllText(path, "0123456789");
        try
        {
            // "89": the file ends there, however far the server's range goes — even past
            // anything an array could hold, which used to be allocated up front.
            var tail = Convert.ToHexString(System.Security.Cryptography.SHA1.HashData("89"u8));
            Assert.Equal(tail, Cloud115ApiClient.Sha1OfRange(path, "8-20"));
            Assert.Equal(tail, Cloud115ApiClient.Sha1OfRange(path, $"8-{long.MaxValue}"));

            // Starting past the end: nothing to hash.
            Assert.Equal(Convert.ToHexString(System.Security.Cryptography.SHA1.HashData([])), Cloud115ApiClient.Sha1OfRange(path, "50-60"));
            Assert.Equal(CloudErrorKind.InvalidResponse, Assert.Throws<CloudProviderException>(() => Cloud115ApiClient.Sha1OfRange(path, "5-2")).Kind);
        }
        finally
        {
            File.Delete(path);
        }
    }

    [Fact]
    public void HashingStopsWhenTheUploadIsCancelled()
    {
        var path = Path.Combine(Path.GetTempPath(), $"115-cancel-{Guid.NewGuid()}");
        File.WriteAllBytes(path, new byte[64 * 1024]);
        try
        {
            using var cancelled = new CancellationTokenSource();
            cancelled.Cancel();
            Assert.ThrowsAny<OperationCanceledException>(() => Cloud115ApiClient.DigestOf(path, cancelled.Token));
            Assert.ThrowsAny<OperationCanceledException>(() => Cloud115ApiClient.Sha1OfRange(path, "0-1000", cancelled.Token));
        }
        finally
        {
            File.Delete(path);
        }
    }

    [Fact]
    public void FormsAreEncodedAsOnMacOs()
        => Assert.Equal("a%20b=x%2By&fid%5B0%5D=%C3%B6", Cloud115ApiClient.FormEncode([("a b", "x+y"), ("fid[0]", "ö")]));

    // MARK: - Provider against a scripted server

    private static (Cloud115Provider Provider, FakeHttpHandler Http, MemoryCredentialStore Store, Guid Id) Connected(Cloud115Credentials credentials)
    {
        var http = new FakeHttpHandler();
        var store = new MemoryCredentialStore();
        var id = Guid.NewGuid();
        store.Save($"cloud115.{id}", credentials);
        var provider = new Cloud115Provider(id, store, http) { Delay = (_, _) => Task.CompletedTask };
        provider.Client!.RequestSpacing = TimeSpan.Zero;
        return (provider, http, store, id);
    }

    private static readonly Cloud115Credentials CookieSession = new()
    {
        Kind = Cloud115Kind.Cookie,
        Cookie = "UID=1; CID=2; SEID=3; KID=4",
        UserId = "1",
        UserName = "Ana",
    };

    [Fact]
    public async Task ACookieSessionListsFoldersByIdWithItsCookies()
    {
        var (provider, http, _, _) = Connected(CookieSession);
        http.On(HttpMethod.Get, "webapi.115.com/files?", (request, _) =>
        {
            var query = System.Web.HttpUtility.ParseQueryString(request.RequestUri!.Query);
            return FakeHttpHandler.Json(query["cid"] == "0"
                ? """{"state":true,"cid":"0","count":1,"data":[{"cid":"77","pid":"0","n":"Fotos","t":"1764000000"}]}"""
                : """{"state":true,"cid":"77","count":1,"data":[{"fid":"78","cid":"77","n":"a.jpg","s":"5","pc":"p","sha":"AB"}]}""");
        });

        var items = await provider.ListDirectoryAsync("/Fotos", TestContext.Current.CancellationToken);

        Assert.Equal("/Fotos/a.jpg", Assert.Single(items).Path);
        Assert.All(http.Requests, r =>
        {
            Assert.Equal("UID=1; CID=2; SEID=3; KID=4", r.Headers["Cookie"]);
            // The recorder joins the User-Agent's product tokens with commas; on the wire they are spaced.
            Assert.Contains("115Browser/", r.Headers["User-Agent"], StringComparison.Ordinal);
        });
    }

    [Fact]
    public async Task AFirewallRefusalIsWaitedOutAndRetried()
    {
        var (provider, http, _, _) = Connected(CookieSession);
        var calls = 0;
        http.On(HttpMethod.Get, "webapi.115.com/files?", (_, _) => ++calls == 1
            ? new HttpResponseMessage(System.Net.HttpStatusCode.MethodNotAllowed) { Content = new StringContent("<html>blocked</html>") }
            : FakeHttpHandler.Json("""{"state":true,"cid":"0","count":0,"data":[]}"""));

        Assert.Empty(await provider.ListDirectoryAsync("/", TestContext.Current.CancellationToken));
        Assert.Equal(2, calls);
    }

    [Fact]
    public async Task AnEndedCookieSessionAsksToSignInAgain()
    {
        var (provider, http, _, _) = Connected(CookieSession);
        http.OnJson(HttpMethod.Get, "webapi.115.com/files?", """{"state":false,"errno":990001,"error":"登录超时"}""");

        var error = await Assert.ThrowsAsync<CloudProviderException>(() => provider.ListDirectoryAsync("/", TestContext.Current.CancellationToken));
        Assert.True(error.NeedsReauthentication);
    }

    [Fact]
    public async Task AnOpenPlatformTokenThatLapsedIsRefreshedOnceAndKept()
    {
        var (provider, http, store, id) = Connected(new Cloud115Credentials
        {
            Kind = Cloud115Kind.OpenPlatform,
            AppId = "100",
            AccessToken = "old",
            RefreshToken = "r1",
            ExpiresAt = DateTimeOffset.UtcNow.AddHours(1),
        });
        http.On(HttpMethod.Get, "proapi.115.com/open/ufile/files", (request, _) => FakeHttpHandler.Json(
            request.Headers.Authorization?.Parameter == "new"
                ? """{"state":true,"cid":"0","count":1,"data":[{"fid":"5","aid":"1","fc":"1","fn":"x.txt","fs":3,"pc":"pc"}]}"""
                : """{"state":false,"code":40140125,"message":"access_token 已过期"}"""));
        http.OnJson(HttpMethod.Post, "passportapi.115.com/open/refreshToken", """{"state":1,"code":0,"data":{"access_token":"new","refresh_token":"r2","expires_in":7200}}""");

        var items = await provider.ListDirectoryAsync("/", TestContext.Current.CancellationToken);

        Assert.Equal("/x.txt", Assert.Single(items).Path);
        Assert.Contains("refresh_token=r1", http.Single(HttpMethod.Post, "/open/refreshToken").Body, StringComparison.Ordinal);
        var stored = store.Load<Cloud115Credentials>($"cloud115.{id}");
        Assert.Equal("r2", stored!.RefreshToken);
    }

    [Fact]
    public async Task DeletingGoesToTheRecycleBinByIdAndParent()
    {
        var (provider, http, _, _) = Connected(CookieSession);
        http.OnJson(HttpMethod.Get, "webapi.115.com/files?", """{"state":true,"cid":"0","count":1,"data":[{"fid":"9","cid":"0","n":"old.txt","s":"1","pc":"p"}]}""");
        http.OnJson(HttpMethod.Post, "webapi.115.com/rb/delete", """{"state":true}""");

        await provider.DeleteItemAsync("/old.txt", TestContext.Current.CancellationToken);

        Assert.Equal("pid=0&fid%5B0%5D=9", http.Single(HttpMethod.Post, "/rb/delete").Body);
    }

    [Fact]
    public async Task TheOpenPlatformSignInKeepsItsAppIdForEditing()
    {
        var (provider, _, _, _) = Connected(new Cloud115Credentials { Kind = Cloud115Kind.OpenPlatform, AppId = "100123", AccessToken = "a", RefreshToken = "r" });
        Assert.Equal("100123", provider.GetEditableConnectValues()[Cloud115Provider.AppIdKey]);

        var (cookie, _, _, _) = Connected(CookieSession);
        Assert.Empty(cookie.GetEditableConnectValues());
        await Task.CompletedTask;
    }

    // MARK: - OSS multipart: a failed part is sent again

    /// <summary>A cookie session whose OSS uploads go in 4-byte parts, waiting without sleeping.</summary>
    private static (Cloud115ApiClient Client, FakeHttpHandler Http, List<TimeSpan> Delays, string File) MultipartSession(string contents)
    {
        var (provider, http, _, _) = Connected(CookieSession);
        var delays = new List<TimeSpan>();
        var client = provider.Client!;
        client.Delay = (wait, _) =>
        {
            delays.Add(wait);
            return Task.CompletedTask;
        };
        client.MultipartThresholdBytes = 4;
        client.MinimumPartBytes = 4;
        http.OnJson(HttpMethod.Get, "uplb.115.com/3.0/gettoken.php", """{"AccessKeyId":"AK","AccessKeySecret":"SK","SecurityToken":"ST","endpoint":"https://oss-test.aliyuncs.com"}""");
        http.OnText(HttpMethod.Post, "?uploads", "<InitiateMultipartUploadResult><UploadId>U1</UploadId></InitiateMultipartUploadResult>", mediaType: "application/xml");
        http.OnJson(HttpMethod.Post, "?uploadId=U1", """{"state":true,"data":{"file_id":"F1"}}""");
        http.OnText(HttpMethod.Delete, "?uploadId=U1", string.Empty);
        var file = Path.Combine(Path.GetTempPath(), $"ff-115-{Guid.NewGuid():N}.bin");
        File.WriteAllText(file, contents);
        return (client, http, delays, file);
    }

    private static HttpResponseMessage Part(string etag)
    {
        var response = new HttpResponseMessage(System.Net.HttpStatusCode.OK) { Content = new ByteArrayContent([]) };
        response.Headers.TryAddWithoutValidation("ETag", etag);
        return response;
    }

    private static int PartNumber(HttpRequestMessage request)
        => int.Parse(System.Web.HttpUtility.ParseQueryString(request.RequestUri!.Query)["partNumber"]!, System.Globalization.CultureInfo.InvariantCulture);

    [Fact]
    public async Task AnOssPartThatFailsOnceIsSentAgain()
    {
        var (client, http, delays, file) = MultipartSession("0123456789");
        var failed = false;
        http.On(HttpMethod.Put, "partNumber=", (request, _) =>
        {
            var number = PartNumber(request);
            if (number == 2 && !failed)
            {
                failed = true;
                return new HttpResponseMessage(System.Net.HttpStatusCode.InternalServerError) { Content = new StringContent("<Error><Code>InternalError</Code></Error>") };
            }

            return Part($"\"e{number}\"");
        });
        long reported = 0;

        try
        {
            await client.OssUploadAsync(file, 10, "bkt", "dir/f.bin", "{}", "{}", delta => reported += delta, TestContext.Current.CancellationToken);
        }
        finally
        {
            File.Delete(file);
        }

        var parts = http.Requests.Where(r => r.Method == HttpMethod.Put).Select(r => r.Body).ToList();
        Assert.Equal(["0123", "4567", "4567", "89"], parts);
        var complete = http.Requests.Single(r => r.Method == HttpMethod.Post && r.Uri.Query.Contains("uploadId=U1", StringComparison.Ordinal));
        Assert.Contains("<Part><PartNumber>2</PartNumber><ETag>\"e2\"</ETag></Part>", complete.Body);
        Assert.Equal(10, reported);
        var wait = Assert.Single(delays);
        Assert.InRange(wait, TimeSpan.FromSeconds(1), TimeSpan.FromSeconds(1.5));
        Assert.DoesNotContain(http.Requests, r => r.Method == HttpMethod.Delete);
    }

    [Fact]
    public async Task ARefusedOssPartIsNotRetried()
    {
        var (client, http, delays, file) = MultipartSession("0123456789");
        http.On(HttpMethod.Put, "partNumber=", (_, _) => new HttpResponseMessage(System.Net.HttpStatusCode.Forbidden)
        {
            Content = new StringContent("<Error><Code>AccessDenied</Code><Message>denied</Message></Error>"),
        });

        try
        {
            await Assert.ThrowsAsync<CloudProviderException>(() => client.OssUploadAsync(file, 10, "bkt", "dir/f.bin", "{}", "{}", null, TestContext.Current.CancellationToken));
        }
        finally
        {
            File.Delete(file);
        }

        Assert.Single(http.Requests, r => r.Method == HttpMethod.Put);
        Assert.Empty(delays);

        // The half-finished part set is aborted.
        Assert.Single(http.Requests, r => r.Method == HttpMethod.Delete);
    }

    [Fact]
    public void ItIsACloudStorageProviderWithLastingIds()
    {
        Assert.Equal("115", CloudProviderType.Cloud115.DisplayName());
        Assert.Equal(ProviderCategory.CloudStorage, CloudProviderType.Cloud115.Category());
        Assert.True(CloudProviderType.Cloud115.HasLastingItemIds());
        Assert.Equal("\"cloud115\"", JsonSerializer.Serialize(CloudProviderType.Cloud115));
    }
}
