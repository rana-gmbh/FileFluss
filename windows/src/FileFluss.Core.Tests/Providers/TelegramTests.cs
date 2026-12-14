// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Buffers.Binary;
using System.Text;
using System.Threading.Channels;
using FileFluss.Core.Models;
using FileFluss.Core.Providers;
using FileFluss.Core.Providers.Telegram;
using FileFluss.Core.Security;
using FileFluss.Core.Tests.Support;

namespace FileFluss.Core.Tests.Providers;

/// <summary>Telegram's cryptography and wire format (macOS <c>TelegramTests</c>).</summary>
public sealed class TelegramCryptoTests
{
    private static string Hex(byte[] data) => Convert.ToHexStringLower(data);

    [Fact]
    public void ModularExponentiationMatchesReference()
    {
        // Python: pow(0x1234567890abcdef1234567890abcdef, 0x10001, p)
        var result = System.Numerics.BigInteger.ModPow(TelegramCrypto.FromBigEndian(Convert.FromHexString("1234567890abcdef1234567890abcdef")), 0x10001, TelegramCrypto.KnownPrime);
        Assert.Equal(
            "068ee31a4b61da2bc83951a0b4fe3de8545cf95318f3d05f18a0a4288c41e9c64a5f0a2eac7b4c1ef5b59b14792cfff988260f03425c7e2475bcf7a96c24a6eb299ce57607fef8e648af774952600a04f13b3e99ddc58fa11241f2eb5eff8f980232cf8e6e0dc5c0c151324eb2f579ce36d123dd0567a565a56538efc034987cd74dd92a1edaecf7fb29b925fce42dd5bc344e5315328aab431fc09fb22b052ef6c995ba60c43a9692e25e9832dc37bfcb389960bceb5db3b1cae6f99cea5a382b1b7526091fe2e04c186834ee3cc385b41fb32137c7645f5a3d06461793ffda0e61d37d37bec43328dda871128a004d945401e326e299afa6dd6d9c91d58658",
            Hex(TelegramCrypto.ToBigEndian(result)));
        Assert.Equal(new byte[] { 0, 0, 0, 1 }, TelegramCrypto.ToBigEndian(1, 4));
    }

    [Fact]
    public void FactorizesTheDocumentedPq()
    {
        // From Telegram's "Creating an authorization key" example.
        Assert.Equal((0x494C553BUL, 0x53911073UL), TelegramCrypto.Factorize(0x17ED48941A08F981));
    }

    [Fact]
    public void KnownPrimeIsASafePrimeForGenerator3()
    {
        TelegramCrypto.CheckDhParameters(TelegramCrypto.KnownPrime, 3);
        Assert.Throws<TelegramException>(() => TelegramCrypto.CheckDhParameters(TelegramCrypto.KnownPrime, 2));
        Assert.True(TelegramCrypto.IsProbablePrime(TelegramCrypto.KnownPrime, rounds: 2));
        Assert.False(TelegramCrypto.IsProbablePrime(TelegramCrypto.KnownPrime + 2, rounds: 2));
    }

    [Fact]
    public void IgeMatchesOpenSslVector()
    {
        // OpenSSL's AES-128-IGE test vector (test/igetest.c).
        var key = Convert.FromHexString("5468697320697320616E20696D706C65");
        var iv = Convert.FromHexString("6D656E746174696F6E206F6620494745206D6F646520666F72204F70656E5353");
        var plaintext = Convert.FromHexString("99706487A1CDE613BC6DE0B6F24B1C7AA448C8B9C3403E3467A8CAD89340F53B");
        var ciphertext = Convert.FromHexString("4C2E204C6574277320686F70652042656E20676F74206974207269676874210A");
        Assert.Equal(ciphertext, TelegramCrypto.IgeEncrypt(plaintext, key, iv));
        Assert.Equal(plaintext, TelegramCrypto.IgeDecrypt(ciphertext, key, iv));
    }

    [Fact]
    public void IgeRoundTripsWith256BitKeys()
    {
        var key = TelegramCrypto.RandomBytes(32);
        var iv = TelegramCrypto.RandomBytes(32);
        var plaintext = TelegramCrypto.RandomBytes(16 * 33);
        var encrypted = TelegramCrypto.IgeEncrypt(plaintext, key, iv);
        Assert.NotEqual(plaintext, encrypted);
        Assert.Equal(plaintext, TelegramCrypto.IgeDecrypt(encrypted, key, iv));
        Assert.Throws<TelegramException>(() => TelegramCrypto.IgeEncrypt(new byte[15], key, iv));
    }

    [Fact]
    public void ProductionKeyFingerprint()
        => Assert.Equal(0xd09d1d85de64fd85UL, unchecked((ulong)TelegramCrypto.ProductionKey.Fingerprint));

    [Fact]
    public void RsaPadProducesA256ByteBlock()
    {
        var encrypted = TelegramCrypto.RsaPadEncrypt(Enumerable.Repeat((byte)7, 96).ToArray(), TelegramCrypto.ProductionKey);
        Assert.Equal(256, encrypted.Length);
        Assert.True(TelegramCrypto.FromBigEndian(encrypted) < TelegramCrypto.ProductionKey.Modulus);
    }

    [Fact]
    public void MessageKeysAreDirectional()
    {
        var authKey = TelegramCrypto.RandomBytes(256);
        var plaintext = TelegramCrypto.RandomBytes(64);
        var toServer = TelegramCrypto.MessageKey(authKey, plaintext, 0);
        Assert.Equal(16, toServer.Length);
        Assert.NotEqual(toServer, TelegramCrypto.MessageKey(authKey, plaintext, 8));
        var (key, iv) = TelegramCrypto.MessageKeys(authKey, toServer, 0);
        Assert.Equal(32, key.Length);
        Assert.Equal(32, iv.Length);
    }

    [Fact]
    public void SrpProofMatchesReferenceImplementation()
    {
        // Computed independently (Python, Telegram's documented SRP) with a fixed `a` — the same vector as on macOS.
        var p = TelegramCrypto.ToBigEndian(TelegramCrypto.KnownPrime, 256);
        var srpB = Convert.FromHexString("39d5a58164af02f5d8a6c3526a86600b773f7419a003453e6027c6a867310a0994fbc4b43be2ab2cdefd6e76e69d5db0eda3b0f6e84cd8f5e66788eed890f0fbe4c65ec15e4a71a80facfd1b565c5ea56c4ffc67324630d2422a2407e9d51d7435b4c1368c1de5aa52a663f79d9cd5dc89d8c984632ed488a474fa565f2689e7305c2bfa388975faf8eceb4424b2611147668494260dfadd28615a07ba847c27523b38af1018ef03e499c3ff28373dd10d04a867f0220e0f325802df289600e738d42023ebaea92d683d05388b08fec9fe678f2efdab1dc0251580bfcb191581237c105963f0f1067c6fa3792b016d68284f4e201aaaaa37be5989b7fb9857e9");
        var salt1 = Enumerable.Range(1, 40).Select(i => (byte)i).ToArray();
        var salt2 = Enumerable.Range(100, 16).Select(i => (byte)i).ToArray();
        var answer = TelegramCrypto.ComputeSrpAnswer("hunter2 ü", salt1, salt2, 3, p, srpB, Enumerable.Repeat((byte)5, 256).ToArray());
        Assert.Equal(
            "3b4f3b84b9cdeb41d080253f00337e7c1a0578b6ffe22f461354a0236f796ecadc509329d44f64df346c895d71e92f15f6f1c785cd19df15713cd7062f3e52e725d17ccd00bdb5dab5d8fca14316d9a6f891d4a7c326146fc58f348797d927181277fbe402ed9fe3d1bf8366dc701c8354cdc070fb61455980ccec20df97f84dcc82ad8aa162165a8dc99571c21516180e2611e7ed17647a8cf2c106d0f0c1215e1e8567b977ea6b82a9d62c536c96cc1d09b0a7faca8bff6d986ee75fd204bce17dd21bd09cda614a93e9f79fb877b917f2a6cab82e5d04fcbe5629f2bb653ff0fed50bcad2be584c6d666afe1cd76f04a58d7b9fb04131c1d90536652414f6",
            Hex(answer.A));
        Assert.Equal("1be1302c7ba86d9e486d1f53ed6c4647d7a5f209c430bdbac0a11fc6e19578cf", Hex(answer.M1));
    }

    [Fact]
    public void GzipPackedContentInflates()
    {
        var packed = Convert.FromHexString("1f8b08000000000002ff73cbcc4975cb292d2e5648afca2c5028492d2e5170a3b21800ea53fed364000000");
        Assert.Equal(string.Concat(Enumerable.Repeat("FileFluss gzip test ", 5)), Encoding.UTF8.GetString(TelegramGzip.Inflate(packed)));
        Assert.Throws<TelegramException>(() => TelegramGzip.Inflate([1, 2, 3]));
    }
}

public sealed class TelegramSchemaTests
{
    private readonly TLSchema _schema = TLSchema.Shared;

    [Fact]
    public void StringsArePaddedToFourBytes()
    {
        foreach (var length in new[] { 0, 1, 3, 253, 254, 1000 })
        {
            var w = new TLWriter();
            w.Bytes(new byte[length]);
            var data = w.ToArray();
            Assert.Equal(0, data.Length % 4);
            var r = new TLReader(data);
            Assert.Equal(length, r.Bytes().Length);
            Assert.Equal(0, r.Remaining);
        }
    }

    [Fact]
    public void SchemaIsEmbeddedAndParsed()
    {
        Assert.True(_schema.Count > 1500);
        Assert.Equal("Updates", _schema.Combinator("messages.sendMedia").Type);
        Assert.Equal("resPQ", _schema.ById(0x5162463)?.Name);
        Assert.Contains(_schema.Combinator("message").Params, p => p.Name == "media" && p.Condition?.Bit == 9);
    }

    [Fact]
    public void FlagsAreComputedFromPresentFields()
    {
        var data = _schema.Encode(new TLObject("messages.deleteMessages") { ["revoke"] = true, ["id"] = new List<object> { 5, 6 } });
        var r = new TLReader(data);
        Assert.Equal(0xe58e95d2u, r.UInt32());
        Assert.Equal(1u, r.UInt32()); // flags: revoke
        Assert.Equal(TLSchema.VectorId, r.UInt32());
        Assert.Equal(2, r.Int32());
    }

    [Fact]
    public void MessagesRoundTripThroughTheSchema()
    {
        var encoded = _schema.Encode(new TLObject("messages.messages")
        {
            ["messages"] = new List<object> { TelegramFakeServer.DocumentMessage(42, "/Projekte/2026/Bericht.pdf", "Bericht.pdf", 5_000_000_000, docId: 77, dcId: 4) },
            ["topics"] = new List<object>(),
            ["chats"] = new List<object>(),
            ["users"] = new List<object>(),
        });
        var decoded = _schema.DecodeObject(encoded, "messages.Messages");
        var file = TelegramApiClient.MediaFile(decoded.Objects("messages").First());
        Assert.NotNull(file);
        Assert.Equal(42, file.MessageId);
        Assert.Equal(5_000_000_000, file.Size);
        Assert.Equal("Bericht.pdf", file.FileName);
        Assert.Equal("/Projekte/2026/Bericht.pdf", file.Caption);
        var location = Assert.IsType<TelegramDocumentLocation>(file.Location);
        Assert.Equal(77, location.Id);
        Assert.Equal(4, location.DcId);
    }

    [Fact]
    public void BoxedVectorsOfPrimitivesDecode()
    {
        var w = new TLWriter();
        w.UInt32(TLSchema.VectorId);
        w.Int32(2);
        w.Int64(10);
        w.Int64(-1);
        Assert.Equal(new object[] { 10L, -1L }, (List<object>)_schema.Decode(w.ToArray(), "Vector<long>"));
    }

    [Fact]
    public void UnknownConstructorsAndMissingFieldsAreRefused()
    {
        var w = new TLWriter();
        w.UInt32(0xdeadbeef);
        Assert.Throws<TelegramException>(() => _schema.Decode(w.ToArray(), "Updates"));
        Assert.Throws<TelegramException>(() => _schema.Encode(new TLObject("auth.sendCode") { ["phone_number"] = "1" }));
    }

    [Fact]
    public void OwnChannelsAreRecognised()
    {
        TLObject Channel(bool creator = true, bool broadcast = true)
        {
            var o = new TLObject("channel") { ["id"] = 9L, ["access_hash"] = 3L, ["title"] = "Fotos" };
            o["creator"] = creator ? true : null;
            o["broadcast"] = broadcast ? true : null;
            return o;
        }

        Assert.Equal(new TelegramChat(9, 3, "Fotos"), TelegramApiClient.OwnChannel(Channel()));
        Assert.Null(TelegramApiClient.OwnChannel(Channel(creator: false)));
        Assert.Null(TelegramApiClient.OwnChannel(Channel(broadcast: false)));
    }
}

public sealed class TelegramIndexTests
{
    private static TelegramMediaFile File(int id, string caption = "", string? name = null, string mime = "application/octet-stream", bool photo = false)
        => new(id, DateTimeOffset.FromUnixTimeSeconds(1_700_000_000 + id), caption, name, mime, 10, new TelegramDocumentLocation(id, 0, [], 2), photo);

    [Fact]
    public void SplitsPaths()
    {
        Assert.Null(TelegramPaths.Split("/"));
        Assert.Equal(("Saved Messages", "/"), TelegramPaths.Split("/Saved Messages"));
        Assert.Equal(("Fotos", "/2026/a.jpg"), TelegramPaths.Split("/Fotos/2026/a.jpg/"));
        Assert.Equal("/a", TelegramPaths.Parent("/a/b"));
        Assert.Equal("/", TelegramPaths.Parent("/a"));
        Assert.Equal("/x", TelegramPaths.Join("/", "x"));
        Assert.Equal("/a/x", TelegramPaths.Join("/a", "x"));
    }

    [Fact]
    public void OnlyPathCaptionsArePaths()
    {
        Assert.Equal("/a/b.txt", TelegramPaths.CaptionPath("/a/b.txt"));
        Assert.Null(TelegramPaths.CaptionPath("Urlaub 2026"));
        Assert.Null(TelegramPaths.CaptionPath("/a\nb"));
        Assert.Null(TelegramPaths.CaptionPath("/"));
        Assert.Null(TelegramPaths.CaptionPath("/a//b"));
    }

    [Fact]
    public void FilesWithoutPathCaptionsUseTheirOwnNames()
    {
        Assert.Equal("Scan.pdf", TelegramPaths.DefaultName(File(1, name: "Scan.pdf")));
        Assert.Equal("a∕b.txt", TelegramPaths.DefaultName(File(2, name: "a/b.txt")));
        Assert.Equal("video_3.mp4", TelegramPaths.DefaultName(File(3, mime: "video/mp4")));
        Assert.Equal("photo_4.jpg", TelegramPaths.DefaultName(File(4, mime: "image/jpeg", photo: true)));
    }

    [Fact]
    public void BuildsNestedFoldersFromCaptions()
    {
        var index = new TelegramChatIndex([
            File(1, caption: "/Projekte/2026/Bericht.pdf"),
            File(2, caption: "/Projekte/Notizen.txt"),
            File(3, name: "Foto.jpg"),
            File(4, caption: "/Leer/", name: TelegramPaths.FolderMarkerName),
        ]);
        Assert.Equal(new HashSet<string> { "/", "/Projekte", "/Projekte/2026", "/Leer" }, index.Folders.ToHashSet());
        var (folders, files) = index.Children("/");
        Assert.Equal(["Leer", "Projekte"], folders);
        Assert.Equal(["Foto.jpg"], files.Select(f => f.Name));
        Assert.Equal(["Notizen.txt"], index.Children("/Projekte").Files.Select(f => f.Name));
        Assert.Equal(2, index.EntriesUnder("/Projekte").Count);
        Assert.Equal([4], index.MarkerIdsUnder("/Leer").Select(m => m.Id));
        Assert.False(index.Files.ContainsKey("/Leer/.filefluss-folder"));
    }

    [Fact]
    public void ListingEveryFolderOfABigChatStaysLinear()
    {
        // 1,000 folders of 20 files each, listed folder by folder as a walk does.
        var messages = new List<TelegramMediaFile>();
        for (var folder = 0; folder < 1_000; folder++)
        {
            messages.AddRange(Enumerable.Range(0, 20).Select(file => File(folder * 20 + file, caption: $"/d{folder:D4}/f{19 - file:D2}.txt")));
        }

        var index = new TelegramChatIndex(messages);

        var (top, rootFiles) = index.Children("/");
        Assert.Equal(1_000, top.Count);
        Assert.Equal("d0000", top[0]);
        Assert.Empty(rootFiles);
        for (var folder = 0; folder < 1_000; folder++)
        {
            var (subfolders, files) = index.Children($"/d{folder:D4}");
            Assert.Empty(subfolders);
            Assert.Equal(20, files.Count);
            Assert.Equal("f00.txt", files[0].Name);
        }

        Assert.Empty(index.Children("/missing").Files);
    }

    [Fact]
    public void SameNamesGetTheMessageIdAppended()
    {
        var index = new TelegramChatIndex([File(5, name: "IMG.jpg"), File(9, name: "IMG.jpg")]);
        Assert.Equal(9, index.Files["/IMG.jpg"].File.MessageId);
        Assert.Equal(5, index.Files["/IMG (5).jpg"].File.MessageId);
    }

    [Fact]
    public void AFolderWinsItsNameOverAFile()
    {
        var index = new TelegramChatIndex([File(1, caption: "/Docs"), File(2, caption: "/Docs/a.txt")]);
        Assert.Contains("/Docs", index.Folders);
        Assert.Equal(1, index.Files["/Docs (1)"].File.MessageId);
    }

    [Fact]
    public void ChatNamesAreUniqueAndSavedMessagesComesFirst()
    {
        var names = TelegramPaths.ChatNames([
            new TelegramChat(1, 0, "Backup"),
            new TelegramChat(2, 0, "Backup"),
            new TelegramChat(3, 0, "Archiv/2026"),
            new TelegramChat(4, 0, "Saved Messages"),
        ]).Select(n => n.Name);
        Assert.Equal(["Saved Messages", "Archiv∕2026", "Backup (1)", "Backup (2)", "Saved Messages (4)"], names);
    }

    [Fact]
    public void PhoneNumbersAndApiCredentials()
    {
        Assert.Equal("491701234567", TelegramProvider.NormalizedPhoneNumber("+49 (170) 123-4567"));
        Assert.Equal("491701234567", TelegramProvider.NormalizedPhoneNumber("0049 170 1234567"));
        Assert.Equal(123456, TelegramProvider.ValidateApiCredentials(" 123456 ", "0123456789abcdef0123456789abcdef"));
        Assert.Null(TelegramProvider.ValidateApiCredentials("abc", "0123456789abcdef0123456789abcdef"));
        Assert.Null(TelegramProvider.ValidateApiCredentials("1", "short"));
    }

    [Fact]
    public void UploadLimitsFollowPremium()
    {
        Assert.Equal(2_097_152_000, TelegramProvider.UploadLimit);
        Assert.Equal(4_194_304_000, TelegramProvider.PremiumUploadLimit);
    }
}

/// <summary>The provider end to end, against <see cref="TelegramFakeServer"/> speaking real (encrypted) MTProto.</summary>
public sealed class TelegramProviderTests : IDisposable
{
    private readonly Guid _accountId = Guid.NewGuid();
    private readonly MemoryCredentialStore _store = new();
    private readonly TelegramFakeServer _server = new();
    private readonly string _temp = Path.Combine(Path.GetTempPath(), "ff-telegram-" + Guid.NewGuid().ToString("N"));

    public TelegramProviderTests() => Directory.CreateDirectory(_temp);

    public void Dispose() => Directory.Delete(_temp, recursive: true);

    private string Key => $"telegram.{_accountId}";

    private TelegramProvider SignedIn()
    {
        _store.Save(Key, new TelegramCredentials
        {
            ApiId = 1,
            ApiHash = new string('a', 32),
            PhoneNumber = "491701234567",
            AuthKeys = new Dictionary<int, byte[]> { [2] = _server.AuthKey },
            AuthorizedDcs = [2],
            UserId = 7,
            UserName = "Ada",
        });
        return new TelegramProvider(_accountId, _store) { Connect = _server.ConnectAsync };
    }

    [Fact]
    public async Task SignsInWithCodeAndCloudPassword()
    {
        _server.Handle("auth.sendCode", _ => new TLObject("auth.sentCode")
        {
            ["type"] = new TLObject("auth.sentCodeTypeApp") { ["length"] = 5 },
            ["phone_code_hash"] = "hash",
        });
        _server.Handle("auth.signIn", _ => TelegramException.Rpc(401, "SESSION_PASSWORD_NEEDED"));
        _server.Handle("account.getPassword", _ => new TLObject("account.password")
        {
            ["has_password"] = true,
            ["current_algo"] = new TLObject("passwordKdfAlgoSHA256SHA256PBKDF2HMACSHA512iter100000SHA256ModPow")
            {
                ["salt1"] = new byte[] { 1, 2, 3 },
                ["salt2"] = new byte[] { 4, 5, 6 },
                ["g"] = 3,
                ["p"] = TelegramCrypto.ToBigEndian(TelegramCrypto.KnownPrime, 256),
            },
            ["srp_B"] = TelegramCrypto.ToBigEndian(12345678901234567, 256),
            ["srp_id"] = 99L,
            ["hint"] = "pet",
            ["new_algo"] = new TLObject("passwordKdfAlgoUnknown"),
            ["new_secure_algo"] = new TLObject("securePasswordKdfAlgoUnknown"),
            ["secure_random"] = new byte[] { 0 },
        });
        _server.Handle("auth.checkPassword", request =>
        {
            Assert.Equal(99L, request.Object("password")!.Long("srp_id"));
            return Authorization();
        });
        _server.Handle("help.getConfig", _ => TelegramException.Rpc(500, "NOT_NEEDED_HERE"));

        var provider = new TelegramProvider(_accountId, _store) { Connect = _server.ConnectAsync, InitialAuthKeys = new() { [2] = _server.AuthKey } };
        var prompt = new ScriptedConnectPrompt();
        prompt.Codes.Enqueue("12 345");
        prompt.Codes.Enqueue("secret");
        var result = await provider.ConnectAsync(Values("+49 170 1234567"), prompt);

        Assert.Equal("Ada Lovelace", result.AccountLabel);
        Assert.True(provider.IsAuthenticated);
        Assert.Equal("12345", _server.Requests("auth.signIn").Single().String("phone_code"));
        Assert.Equal("491701234567", _server.Requests("auth.sendCode").Single().String("phone_number"));
        var stored = _store.Load<TelegramCredentials>(Key);
        Assert.NotNull(stored);
        Assert.Equal(7, stored.UserId);
        Assert.Equal(_server.AuthKey, stored.AuthKeys[2]);
        Assert.Equal("1", provider.GetEditableConnectValues()[TelegramProvider.ApiIdKey]);

        // The api_hash is a secret field: the account list never keeps it.
        Assert.False(provider.KeptConnection()!.ContainsKey(TelegramProvider.ApiHashKey));
    }

    [Fact]
    public async Task AWrongCodeIsAskedForAgainAndCancellingStops()
    {
        _server.Handle("auth.sendCode", _ => new TLObject("auth.sentCode")
        {
            ["type"] = new TLObject("auth.sentCodeTypeSms") { ["length"] = 5 },
            ["phone_code_hash"] = "hash",
        });
        _server.Handle("auth.signIn", _ => TelegramException.Rpc(400, "PHONE_CODE_INVALID"));

        var provider = new TelegramProvider(_accountId, _store) { Connect = _server.ConnectAsync, InitialAuthKeys = new() { [2] = _server.AuthKey } };
        var prompt = new ScriptedConnectPrompt();
        prompt.Codes.Enqueue("11111");
        var error = await Assert.ThrowsAsync<CloudProviderException>(() => provider.ConnectAsync(Values("+49 170 1234567"), prompt));

        Assert.Equal(CloudErrorKind.Cancelled, error.Kind);
        Assert.Single(_server.Requests("auth.signIn"));
        Assert.False(provider.IsAuthenticated);
        Assert.Null(_store.Load(Key));
    }

    [Fact]
    public async Task MalformedApiCredentialsAreRefusedBeforeAnythingIsSent()
    {
        var provider = new TelegramProvider(_accountId, _store) { Connect = _server.ConnectAsync };
        var values = new ConnectValues("default", new Dictionary<string, string>
        {
            [TelegramProvider.ApiIdKey] = "abc",
            [TelegramProvider.ApiHashKey] = "x",
            [TelegramProvider.PhoneKey] = "+49 170 1234567",
        });
        await Assert.ThrowsAsync<CloudProviderException>(() => provider.ConnectAsync(values, new ScriptedConnectPrompt()));
        Assert.Equal(0, _server.Connections);
    }

    [Fact]
    public async Task ListsChatsFoldersAndFiles()
    {
        _server.Handle("messages.getDialogs", _ => Dialogs(Channel(50, "Backup"), Channel(51, "Joined", creator: false)));
        _server.SavedMessages.Add(TelegramFakeServer.DocumentMessage(1, "/Projekte/Bericht.pdf", "Bericht.pdf", 1234));
        _server.SavedMessages.Add(TelegramFakeServer.DocumentMessage(2, "Urlaub", "Strand.jpg", 99));
        using var provider = SignedIn();

        var root = await provider.ListDirectoryAsync("/");
        Assert.Equal(["Saved Messages", "Backup"], root.Select(i => i.Name));
        Assert.Equal(CloudItemRole.DriveRoot, root[0].Role);
        Assert.Equal(CloudItemRole.Normal, root[1].Role);

        var saved = await provider.ListDirectoryAsync("/Saved Messages");
        Assert.Equal(["Projekte", "Strand.jpg"], saved.Select(i => i.Name));
        Assert.True(saved[0].IsDirectory);
        Assert.Equal("/Saved Messages/Strand.jpg", saved[1].Path);

        var nested = await provider.ListDirectoryAsync("/Saved Messages/Projekte");
        var report = Assert.Single(nested);
        Assert.Equal(1234, report.Size);
        Assert.Equal(1234 + 99, await provider.FolderSizeAsync("/Saved Messages"));
        await Assert.ThrowsAsync<CloudProviderException>(() => provider.ListDirectoryAsync("/Nope"));
    }

    [Fact]
    public async Task ChatsCarryTheirNewestMessageDate()
    {
        var backup = Channel(50, "Backup");
        backup["date"] = 1_600_000_000;
        var empty = Channel(52, "Leer");
        empty["date"] = 1_650_000_000;
        var inBackup = TelegramFakeServer.DocumentMessage(9, "/a.txt", "a.txt", 1);
        inBackup["peer_id"] = new TLObject("peerChannel") { ["channel_id"] = 50L };
        inBackup["date"] = 1_700_000_500;
        var dialogs = Dialogs(backup, empty);
        dialogs["messages"] = new List<object> { TelegramFakeServer.DocumentMessage(3, "/b.txt", "b.txt", 1), inBackup };
        _server.Handle("messages.getDialogs", _ => dialogs);
        using var provider = SignedIn();

        var root = (await provider.ListDirectoryAsync("/")).ToDictionary(i => i.Name, i => i.ModificationDate.ToUnixTimeSeconds());
        Assert.Equal(1_700_000_003, root["Saved Messages"]);
        Assert.Equal(1_700_000_500, root["Backup"]);
        Assert.Equal(1_650_000_000, root["Leer"]);
    }

    [Fact]
    public async Task RenamingAndMovingInsideAChatOnlyRewritesCaptions()
    {
        _server.Handle("messages.getDialogs", _ => Dialogs());
        _server.SavedMessages.Add(TelegramFakeServer.DocumentMessage(1, "/A/x.txt", "x.txt", 1));
        _server.SavedMessages.Add(TelegramFakeServer.DocumentMessage(2, "/A/B/y.txt", "y.txt", 1));
        _server.Handle("messages.editMessage", _ => new TLObject("updates")
        {
            ["updates"] = new List<object>(),
            ["users"] = new List<object>(),
            ["chats"] = new List<object>(),
            ["date"] = 0,
            ["seq"] = 0,
        });
        using var provider = SignedIn();

        await provider.RenameItemAsync("/Saved Messages/A", "C");
        var captions = _server.Requests("messages.editMessage").ToDictionary(r => r.Int("id")!.Value, r => r.String("message"));
        Assert.Equal("/C/x.txt", captions[1]);
        Assert.Equal("/C/B/y.txt", captions[2]);
        Assert.Empty(_server.Requests("upload.saveFilePart"));

        var moved = await provider.ListDirectoryAsync("/Saved Messages/C/B");
        Assert.Equal("y.txt", Assert.Single(moved).Name);
        await Assert.ThrowsAsync<CloudProviderException>(() => provider.RenameItemAsync("/Saved Messages", "Other"));
        await Assert.ThrowsAsync<CloudProviderException>(() => provider.RenameItemAsync("/Saved Messages/C", "a/b"));
    }

    [Fact]
    public async Task UploadsSendsAndReplacesAFile()
    {
        _server.Handle("messages.getDialogs", _ => Dialogs());
        _server.SavedMessages.Add(TelegramFakeServer.DocumentMessage(1, "/Docs/a.txt", "a.txt", 3));
        _server.Handle("upload.saveFilePart", _ => true);
        _server.Handle("messages.sendMedia", request =>
        {
            var media = request.Object("media")!;
            Assert.True(media.Flag("force_file"));
            Assert.Equal("a.txt", media.Objects("attributes").Single().String("file_name"));
            return new TLObject("updates")
            {
                ["updates"] = new List<object>
                {
                    new TLObject("updateNewMessage")
                    {
                        ["message"] = TelegramFakeServer.DocumentMessage(5, request.String("message")!, "a.txt", 700_000),
                        ["pts"] = 1,
                        ["pts_count"] = 1,
                    },
                },
                ["users"] = new List<object>(),
                ["chats"] = new List<object>(),
                ["date"] = 0,
                ["seq"] = 0,
            };
        });
        _server.Handle("messages.deleteMessages", _ => new TLObject("messages.affectedMessages") { ["pts"] = 1, ["pts_count"] = 1 });
        using var provider = SignedIn();

        var local = Path.Combine(_temp, "a.txt");
        await File.WriteAllBytesAsync(local, new byte[700_000]);
        long reported = 0;
        await provider.UploadFileAsync(local, "/Saved Messages/Docs/a.txt", delta => Interlocked.Add(ref reported, delta));

        Assert.Equal(700_000, reported);
        var parts = _server.Requests("upload.saveFilePart");
        Assert.Equal(2, parts.Count);
        Assert.Equal(700_000, parts.Sum(p => p.Bytes("bytes")!.Length));
        Assert.Equal("/Docs/a.txt", _server.Requests("messages.sendMedia").Single().String("message"));
        Assert.Equal([1], _server.Requests("messages.deleteMessages").Single().Vector("id")!.Cast<int>());

        await Assert.ThrowsAsync<CloudProviderException>(() => provider.UploadFileAsync(local, "/a.txt"));
    }

    /// <summary>Answers messages.sendMedia with the uploaded document, as Telegram does.</summary>
    private void SendMediaAnswers(int size) => _server.Handle("messages.sendMedia", request => new TLObject("updates")
    {
        ["updates"] = new List<object>
        {
            new TLObject("updateNewMessage")
            {
                ["message"] = TelegramFakeServer.DocumentMessage(5, request.String("message")!, "a.bin", size),
                ["pts"] = 1,
                ["pts_count"] = 1,
            },
        },
        ["users"] = new List<object>(),
        ["chats"] = new List<object>(),
        ["date"] = 0,
        ["seq"] = 0,
    });

    [Fact]
    public async Task APartTheServerFailsOnceIsSavedAgain()
    {
        _server.Handle("messages.getDialogs", _ => Dialogs());
        var failures = 0;
        _server.Handle("upload.saveFilePart", request =>
            request.Int("file_part") == 1 && Interlocked.Increment(ref failures) == 1 ? TelegramException.Rpc(500, "INTERNAL") : true);
        SendMediaAnswers(700_000);
        using var provider = SignedIn();
        var delays = new List<TimeSpan>();
        provider.Delay = (wait, _) =>
        {
            lock (delays)
            {
                delays.Add(wait);
            }

            return Task.CompletedTask;
        };
        var local = Path.Combine(_temp, "a.bin");
        await File.WriteAllBytesAsync(local, new byte[700_000]);
        long reported = 0;

        await provider.UploadFileAsync(local, "/Saved Messages/a.bin", delta => Interlocked.Add(ref reported, delta));

        Assert.Equal(700_000, reported);
        Assert.Equal([0, 1, 1], _server.Requests("upload.saveFilePart").Select(p => p.Int("file_part")).Order());
        Assert.Single(delays);
    }

    [Fact]
    public async Task APartTheServerRefusesIsNotSavedAgainAndFailsTheUpload()
    {
        _server.Handle("messages.getDialogs", _ => Dialogs());
        _server.Handle("upload.saveFilePart", request => request.Int("file_part") == 1 ? TelegramException.Rpc(400, "FILE_PART_INVALID") : true);
        SendMediaAnswers(700_000);
        using var provider = SignedIn();
        provider.Delay = (_, _) => throw new InvalidOperationException("no wait expected");
        var local = Path.Combine(_temp, "a.bin");
        await File.WriteAllBytesAsync(local, new byte[700_000]);

        // No progress callback: a failed part used to go unnoticed then, and the file was sent without it.
        var error = await Assert.ThrowsAsync<CloudProviderException>(() => provider.UploadFileAsync(local, "/Saved Messages/a.bin"));

        Assert.Contains("FILE_PART_INVALID", error.Message, StringComparison.Ordinal);
        Assert.Single(_server.Requests("upload.saveFilePart"), p => p.Int("file_part") == 1);
        Assert.Empty(_server.Requests("messages.sendMedia"));
    }

    [Fact]
    public async Task DownloadsInChunksAndRefreshesAnExpiredFileReference()
    {
        _server.Handle("messages.getDialogs", _ => Dialogs());
        var content = new byte[(TelegramApiClient.DownloadChunk * 2) + 10];
        Random.Shared.NextBytes(content);
        _server.SavedMessages.Add(TelegramFakeServer.DocumentMessage(1, "/big.bin", "big.bin", content.Length, reference: [1]));
        _server.Handle("messages.getMessages", _ => new TLObject("messages.messages")
        {
            ["messages"] = new List<object> { TelegramFakeServer.DocumentMessage(1, "/big.bin", "big.bin", content.Length, reference: [2]) },
            ["topics"] = new List<object>(),
            ["chats"] = new List<object>(),
            ["users"] = new List<object>(),
        });
        _server.Handle("upload.getFile", request =>
        {
            var location = request.Object("location")!;
            if (location.Bytes("file_reference")![0] == 1)
            {
                return TelegramException.Rpc(400, "FILE_REFERENCE_EXPIRED");
            }

            var offset = (int)request.Long("offset")!.Value;
            var limit = request.Int("limit")!.Value;
            return new TLObject("upload.file")
            {
                ["type"] = new TLObject("storage.filePartial"),
                ["mtime"] = 0,
                ["bytes"] = content[offset..Math.Min(content.Length, offset + limit)],
            };
        });
        using var provider = SignedIn();

        var local = Path.Combine(_temp, "big.bin");
        await provider.DownloadFileAsync("/Saved Messages/big.bin", local);

        Assert.Equal(content, await File.ReadAllBytesAsync(local));
        Assert.Single(_server.Requests("messages.getMessages"));
    }

    [Fact]
    public async Task ATopLevelFolderIsAChannel()
    {
        _server.Handle("messages.getDialogs", _ => Dialogs());
        _server.Handle("channels.createChannel", request => new TLObject("updates")
        {
            ["updates"] = new List<object>(),
            ["users"] = new List<object>(),
            ["chats"] = new List<object> { Channel(60, request.String("title")!) },
            ["date"] = 0,
            ["seq"] = 0,
        });
        using var provider = SignedIn();

        await provider.CreateDirectoryAsync("/Archiv");

        Assert.True(_server.Requests("channels.createChannel").Single().Flag("broadcast"));
        var stored = _store.Load<TelegramCredentials>(Key);
        Assert.Equal(60, Assert.Single(stored!.KnownChannels).ChannelId);
        await Assert.ThrowsAsync<CloudProviderException>(() => provider.DeleteItemAsync("/Saved Messages"));
    }

    [Fact]
    public async Task ARevokedSessionAsksForANewSignIn()
    {
        _server.Handle("messages.getDialogs", _ => TelegramException.Rpc(401, "AUTH_KEY_UNREGISTERED"));
        using var provider = SignedIn();

        var error = await Assert.ThrowsAsync<CloudProviderException>(() => provider.ListDirectoryAsync("/"));
        Assert.True(error.NeedsReauthentication);
    }

    // MARK: - Fixtures

    private static ConnectValues Values(string phone) => new("default", new Dictionary<string, string>
    {
        [TelegramProvider.ApiIdKey] = "1",
        [TelegramProvider.ApiHashKey] = new string('a', 32),
        [TelegramProvider.PhoneKey] = phone,
    });

    private static TLObject Authorization() => new("auth.authorization")
    {
        ["user"] = new TLObject("user") { ["id"] = 7L, ["first_name"] = "Ada", ["last_name"] = "Lovelace", ["premium"] = true },
    };

    private static TLObject Channel(long id, string title, bool creator = true)
    {
        var channel = new TLObject("channel")
        {
            ["broadcast"] = true,
            ["id"] = id,
            ["access_hash"] = id * 10,
            ["title"] = title,
            ["photo"] = new TLObject("chatPhotoEmpty"),
            ["date"] = 0,
        };
        channel["creator"] = creator ? true : null;
        return channel;
    }

    private static TLObject Dialogs(params TLObject[] chats) => new("messages.dialogs")
    {
        ["dialogs"] = new List<object>(),
        ["messages"] = new List<object>(),
        ["chats"] = chats.Cast<object>().ToList(),
        ["users"] = new List<object>(),
    };
}

/// <summary>
/// A Telegram data center in memory: decrypts what the client sends with a shared
/// authorization key, hands each request to a handler, and answers with encrypted rpc_results —
/// the real MTProto framing, minus the network and the key exchange.
/// </summary>
internal sealed class TelegramFakeServer
{
    private readonly Dictionary<string, Func<TLObject, object>> _handlers = new(StringComparer.Ordinal);
    private readonly List<TLObject> _requests = [];
    private int _connections;

    public byte[] AuthKey { get; } = TelegramCrypto.RandomBytes(256);

    /// <summary>The messages <c>messages.search</c> finds in Saved Messages (filters ignored; documents only appear once by id).</summary>
    public List<TLObject> SavedMessages { get; } = [];

    public int Connections => _connections;

    public void Handle(string function, Func<TLObject, object> handler) => _handlers[function] = handler;

    public List<TLObject> Requests(string function)
    {
        lock (_requests)
        {
            return [.. _requests.Where(r => r.Name == function)];
        }
    }

    public Task<ITelegramTransport> ConnectAsync(string host, int port, CancellationToken cancellationToken)
    {
        Interlocked.Increment(ref _connections);
        return Task.FromResult<ITelegramTransport>(new Connection(this));
    }

    public static TLObject DocumentMessage(int id, string caption, string fileName, long size, long docId = 0, int dcId = 2, byte[]? reference = null) => new("message")
    {
        ["out"] = true,
        ["id"] = id,
        ["peer_id"] = new TLObject("peerUser") { ["user_id"] = 7L },
        ["date"] = 1_700_000_000 + id,
        ["message"] = caption,
        ["media"] = new TLObject("messageMediaDocument")
        {
            ["document"] = new TLObject("document")
            {
                ["id"] = docId == 0 ? 1000L + id : docId,
                ["access_hash"] = -5L,
                ["file_reference"] = reference ?? [1, 2, 3],
                ["date"] = 1_700_000_000,
                ["mime_type"] = "application/octet-stream",
                ["size"] = size,
                ["dc_id"] = dcId,
                ["attributes"] = new List<object> { new TLObject("documentAttributeFilename") { ["file_name"] = fileName } },
            },
        },
    };

    private object Answer(TLObject request)
    {
        lock (_requests)
        {
            _requests.Add(request);
        }

        if (_handlers.TryGetValue(request.Name, out var handler))
        {
            return handler(request);
        }

        if (request.Name == "messages.search")
        {
            var filter = request.Object("filter")!.Name;
            var messages = filter == "inputMessagesFilterDocument" ? SavedMessages.Cast<object>().ToList() : [];
            return new TLObject("messages.messages")
            {
                ["messages"] = messages,
                ["topics"] = new List<object>(),
                ["chats"] = new List<object>(),
                ["users"] = new List<object>(),
            };
        }

        return TelegramException.Rpc(400, $"NO_HANDLER_{request.Name}");
    }

    private sealed class Connection(TelegramFakeServer server) : ITelegramTransport
    {
        private readonly Channel<byte[]> _incoming = Channel.CreateUnbounded<byte[]>();
        private readonly TLSchema _schema = TLSchema.Shared;
        private long _sessionId;
        private long _nextId = 1L << 40;

        public void Send(byte[] packet)
        {
            var authKey = server.AuthKey;
            var msgKey = packet[8..24];
            var (key, iv) = TelegramCrypto.MessageKeys(authKey, msgKey, 0);
            var r = new TLReader(TelegramCrypto.IgeDecrypt(packet[24..], key, iv));
            r.Int64();
            _sessionId = r.Int64();
            var messageId = r.Int64();
            r.Int32();
            var body = r.Raw(r.Int32());
            if (BinaryPrimitives.ReadUInt32LittleEndian(body) == 0x62d6b459)
            {
                return; // msgs_ack
            }

            var request = _schema.DecodeBoxedObject(new TLReader(body));
            while (request.Name is "invokeWithLayer" or "initConnection")
            {
                request = request.Object("query")!;
            }

            var w = new TLWriter();
            switch (server.Answer(request))
            {
                case TelegramException { Kind: TelegramErrorKind.Rpc } error:
                    w.UInt32(0xf35c6d01);
                    w.Int64(messageId);
                    w.UInt32(0x2144ca19);
                    w.Int32(error.Code);
                    w.Bytes(Encoding.UTF8.GetBytes(error.Detail));
                    break;
                case bool value:
                    w.UInt32(0xf35c6d01);
                    w.Int64(messageId);
                    w.UInt32(value ? TLSchema.BoolTrueId : TLSchema.BoolFalseId);
                    break;
                case TLObject result:
                    w.UInt32(0xf35c6d01);
                    w.Int64(messageId);
                    w.Raw(_schema.Encode(result));
                    break;
            }

            Reply(w.ToArray());
        }

        private void Reply(byte[] body)
        {
            var w = new TLWriter();
            w.Int64(0);
            w.Int64(_sessionId);
            w.Int64(Interlocked.Add(ref _nextId, 4) | 1);
            w.Int32(1);
            w.Int32(body.Length);
            w.Raw(body);
            var padding = 12 + (16 - (w.Length + 12) % 16) % 16;
            var plaintext = TelegramCrypto.Concat(w.ToArray(), TelegramCrypto.RandomBytes(padding));
            var msgKey = TelegramCrypto.MessageKey(server.AuthKey, plaintext, 8);
            var (key, iv) = TelegramCrypto.MessageKeys(server.AuthKey, msgKey, 8);
            _incoming.Writer.TryWrite(TelegramCrypto.Concat(TelegramCrypto.Sha1(server.AuthKey)[12..20], msgKey, TelegramCrypto.IgeEncrypt(plaintext, key, iv)));
        }

        public async Task<byte[]> ReceiveAsync(CancellationToken cancellationToken)
        {
            try
            {
                return await _incoming.Reader.ReadAsync(cancellationToken);
            }
            catch (ChannelClosedException)
            {
                throw new TelegramException(TelegramErrorKind.ConnectionClosed);
            }
        }

        public void Close() => _incoming.Writer.TryComplete();
    }
}
