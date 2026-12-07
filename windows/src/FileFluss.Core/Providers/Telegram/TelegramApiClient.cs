// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Collections.Concurrent;
using System.Globalization;
using System.Reflection;
using FileFluss.Core.Models;
using FileFluss.Core.Net;

namespace FileFluss.Core.Providers.Telegram;

/// <summary>
/// What a Telegram account keeps between launches — the macOS <c>TelegramCredentials</c>. The
/// authorization keys are the sign-in itself: whoever holds them is signed in as the user.
/// </summary>
public sealed class TelegramCredentials
{
    public int ApiId { get; set; }

    public string ApiHash { get; set; } = string.Empty;

    public string PhoneNumber { get; set; } = string.Empty;

    public int HomeDc { get; set; } = 2;

    public bool TestMode { get; set; }

    /// <summary>Authorization keys by data center.</summary>
    public Dictionary<int, byte[]> AuthKeys { get; set; } = [];

    /// <summary>Data centers whose key has been signed in (export/import authorization).</summary>
    public HashSet<int> AuthorizedDcs { get; set; } = [];

    public long? UserId { get; set; }

    public string UserName { get; set; } = string.Empty;

    public bool IsPremium { get; set; }

    /// <summary>Data center addresses from <c>help.getConfig</c>.</summary>
    public Dictionary<int, string> DcAddresses { get; set; } = [];

    /// <summary>Channels FileFluss created, so they're found even if the chat list skips them.</summary>
    public List<TelegramChat> KnownChannels { get; set; } = [];

    [System.Text.Json.Serialization.JsonIgnore]
    public bool IsSignedIn => UserId is not null;

    public TelegramCredentials Copy() => new()
    {
        ApiId = ApiId,
        ApiHash = ApiHash,
        PhoneNumber = PhoneNumber,
        HomeDc = HomeDc,
        TestMode = TestMode,
        AuthKeys = new Dictionary<int, byte[]>(AuthKeys),
        AuthorizedDcs = [.. AuthorizedDcs],
        UserId = UserId,
        UserName = UserName,
        IsPremium = IsPremium,
        DcAddresses = new Dictionary<int, string>(DcAddresses),
        KnownChannels = [.. KnownChannels],
    };
}

public enum TelegramCodeDelivery
{
    /// <summary>The code went to the user's other Telegram apps.</summary>
    App,

    /// <summary>By SMS, call or e-mail.</summary>
    Other,

    /// <summary>Telegram signed the user in without a code.</summary>
    SignedIn,
}

/// <summary>Telegram's API over MTProto, for one account — port of the macOS <c>TelegramAPIClient</c> actor.</summary>
internal sealed class TelegramApiClient : IDisposable
{
    public const int PartSize = 512 * 1024;
    public const int DownloadChunk = 1024 * 1024;
    public const int ParallelParts = 4;
    private static readonly TimeSpan ListingLifetime = TimeSpan.FromSeconds(20);

    private readonly TLSchema _schema = TLSchema.Shared;
    private readonly Lock _gate = new();
    private readonly TelegramCredentials _credentials;
    private readonly Dictionary<int, TelegramSession> _sessions = [];
    private readonly Dictionary<int, Task<TelegramSession>> _opening = [];
    private readonly ConcurrentDictionary<string, (DateTimeOffset Date, List<TelegramMediaFile> Files)> _messageCache = new();
    private (DateTimeOffset Date, IReadOnlyList<(string Name, TelegramChat Chat)> Chats)? _chatList;

    // Newest message per chat (or a channel's creation date), shown as the chat's date.
    private readonly ConcurrentDictionary<string, DateTimeOffset> _chatDates = new(StringComparer.Ordinal);
    private long _timeOffset;
    private string? _phoneCodeHash;

    public TelegramApiClient(TelegramCredentials credentials)
    {
        _credentials = credentials.Copy();
    }

    /// <summary>Called with a copy whenever the credentials change (new key, data centers, channels).</summary>
    public Action<TelegramCredentials>? CredentialsChanged { get; set; }

    /// <summary>Waits out flood waits; tests make it instant.</summary>
    internal Func<TimeSpan, CancellationToken, Task> Delay { get; set; } = Task.Delay;

    /// <summary>Opens a connection to a data center; tests swap in a fake.</summary>
    internal Func<string, int, CancellationToken, Task<ITelegramTransport>> Connect { get; set; }
        = async (host, port, token) => await TelegramTcpTransport.ConnectAsync(host, port, token).ConfigureAwait(false);

    public TelegramCredentials Credentials
    {
        get
        {
            lock (_gate)
            {
                return _credentials.Copy();
            }
        }
    }

    private void Mutate(Action<TelegramCredentials> change)
    {
        TelegramCredentials copy;
        lock (_gate)
        {
            change(_credentials);
            copy = _credentials.Copy();
        }

        CredentialsChanged?.Invoke(copy);
    }

    public void Dispose()
    {
        List<TelegramSession> sessions;
        lock (_gate)
        {
            sessions = [.. _sessions.Values];
            _sessions.Clear();
            _opening.Clear();
        }

        foreach (var session in sessions)
        {
            session.Close();
        }
    }

    // MARK: - Calls

    /// <summary>
    /// Calls an API function and returns its decoded result. Waits out short flood waits,
    /// follows data center migrations and reconnects after a lost connection.
    /// </summary>
    public async Task<object> CallAsync(TLObject obj, int? dc = null, TimeSpan? timeout = null, CancellationToken cancellationToken = default)
    {
        var function = _schema.Combinator(obj.Name);
        var body = _schema.Encode(obj);
        int target;
        lock (_gate)
        {
            target = dc ?? _credentials.HomeDc;
        }

        var reconnects = 0;
        while (true)
        {
            cancellationToken.ThrowIfCancellationRequested();
            var session = await SessionAsync(target, cancellationToken).ConfigureAwait(false);
            try
            {
                var initialized = session.IsInitialized;
                var data = await session.InvokeAsync(initialized ? body : WrapInitConnection(body), timeout, cancellationToken).ConfigureAwait(false);
                session.IsInitialized = true;
                return _schema.Decode(data, function.Type);
            }
            catch (TelegramException error)
            {
                if (error.FloodWaitSeconds is { } seconds)
                {
                    if (seconds > 60)
                    {
                        throw;
                    }

                    await Delay(TimeSpan.FromSeconds(seconds + 1), cancellationToken).ConfigureAwait(false);
                    continue;
                }

                if (error.MigrateDc is { } migrate && migrate != target)
                {
                    lock (_gate)
                    {
                        if (!error.Detail.StartsWith("FILE_MIGRATE_", StringComparison.Ordinal) && !_credentials.IsSignedIn)
                        {
                            _credentials.HomeDc = migrate;
                        }
                    }

                    target = migrate;
                    continue;
                }

                switch (error.Kind)
                {
                    case TelegramErrorKind.ConnectionClosed or TelegramErrorKind.Timeout or TelegramErrorKind.Transport:
                        if (error.Kind == TelegramErrorKind.Transport && error.Code == -404)
                        {
                            // The server no longer knows this key.
                            bool home;
                            Mutate(c =>
                            {
                                c.AuthKeys.Remove(target);
                                c.AuthorizedDcs.Remove(target);
                            });
                            lock (_gate)
                            {
                                home = target == _credentials.HomeDc && _credentials.IsSignedIn;
                            }

                            if (home)
                            {
                                Drop(target);
                                throw CloudProviderException.Unauthorized();
                            }
                        }

                        Drop(target);
                        if (++reconnects > 2)
                        {
                            throw;
                        }

                        continue;
                    default:
                        if (error.IsUnauthorized && Credentials.IsSignedIn)
                        {
                            throw CloudProviderException.Unauthorized();
                        }

                        throw;
                }
            }
            catch (CloudProviderException error) when (error.Kind == CloudErrorKind.NetworkError && reconnects < 2)
            {
                Drop(target);
                reconnects++;
            }
        }
    }

    public async Task<TLObject> CallObjectAsync(TLObject obj, int? dc = null, TimeSpan? timeout = null, CancellationToken cancellationToken = default)
        => await CallAsync(obj, dc, timeout, cancellationToken).ConfigureAwait(false) as TLObject
           ?? throw new TelegramException(TelegramErrorKind.Malformed);

    private byte[] WrapInitConnection(byte[] query)
    {
        var appVersion = typeof(TelegramApiClient).Assembly.GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion.Split('+')[0] ?? "1.0";
        var language = CultureInfo.CurrentUICulture.TwoLetterISOLanguageName;
        int apiId;
        lock (_gate)
        {
            apiId = _credentials.ApiId;
        }

        return _schema.Encode(new TLObject("invokeWithLayer")
        {
            ["layer"] = TLSchema.Layer,
            ["query"] = new TLObject("initConnection")
            {
                ["api_id"] = apiId,
                ["device_model"] = "PC",
                ["system_version"] = $"Windows {Environment.OSVersion.Version}",
                ["app_version"] = $"FileFluss {appVersion}",
                ["system_lang_code"] = language,
                ["lang_pack"] = string.Empty,
                ["lang_code"] = language,
                ["query"] = new TLSerialized(query),
            },
        });
    }

    private void Drop(int dc)
    {
        TelegramSession? session;
        lock (_gate)
        {
            _opening.Remove(dc);
            _sessions.Remove(dc, out session);
        }

        session?.Close();
    }

    private Task<TelegramSession> SessionAsync(int dc, CancellationToken cancellationToken)
    {
        lock (_gate)
        {
            if (_sessions.TryGetValue(dc, out var session) && !session.IsClosed)
            {
                return Task.FromResult(session);
            }

            if (_opening.TryGetValue(dc, out var opening))
            {
                return opening.WaitAsync(cancellationToken);
            }

            var task = OpenAndKeepAsync(dc);
            _opening[dc] = task;
            return task.WaitAsync(cancellationToken);
        }
    }

    private async Task<TelegramSession> OpenAndKeepAsync(int dc)
    {
        try
        {
            var session = await OpenSessionAsync(dc).ConfigureAwait(false);
            lock (_gate)
            {
                _sessions[dc] = session;
            }

            return session;
        }
        finally
        {
            lock (_gate)
            {
                _opening.Remove(dc);
            }
        }
    }

    private async Task<TelegramSession> OpenSessionAsync(int dc)
    {
        byte[]? key;
        bool testMode;
        (string Host, int Port) address;
        lock (_gate)
        {
            key = _credentials.AuthKeys.GetValueOrDefault(dc);
            testMode = _credentials.TestMode;
            address = TelegramDataCenters.Address(dc, testMode, _credentials.DcAddresses);
        }

        var transport = await Connect(address.Host, address.Port, CancellationToken.None).ConfigureAwait(false);
        TelegramSession session;
        try
        {
            if (key is not null)
            {
                session = new TelegramSession(dc, transport, key, 0, _timeOffset);
            }
            else
            {
                using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(30));
                var result = await TelegramHandshake.RunAsync(transport, dc, testMode, timeout.Token).ConfigureAwait(false);
                _timeOffset = result.TimeOffset;
                Mutate(c => c.AuthKeys[dc] = result.AuthKey);
                session = new TelegramSession(dc, transport, result.AuthKey, result.ServerSalt, result.TimeOffset);
            }
        }
        catch
        {
            transport.Close();
            throw;
        }

        session.Start();

        // Another data center (where a file lives) has to be told who we are.
        bool needsImport;
        lock (_gate)
        {
            needsImport = dc != _credentials.HomeDc && _credentials.IsSignedIn && !_credentials.AuthorizedDcs.Contains(dc);
        }

        if (needsImport)
        {
            try
            {
                var exported = await CallObjectAsync(new TLObject("auth.exportAuthorization") { ["dc_id"] = dc }).ConfigureAwait(false);
                if (exported.Long("id") is not { } id || exported.Bytes("bytes") is not { } bytes)
                {
                    throw new TelegramException(TelegramErrorKind.Malformed);
                }

                var importQuery = _schema.Encode(new TLObject("auth.importAuthorization") { ["id"] = id, ["bytes"] = bytes });
                await session.InvokeAsync(WrapInitConnection(importQuery)).ConfigureAwait(false);
                session.IsInitialized = true;
                Mutate(c => c.AuthorizedDcs.Add(dc));
            }
            catch
            {
                session.Close();
                throw;
            }
        }

        return session;
    }

    // MARK: - Sign-in

    /// <summary>Step 1: Telegram sends a login code.</summary>
    public async Task<TelegramCodeDelivery> SendCodeAsync(CancellationToken cancellationToken)
    {
        var c = Credentials;
        var result = await CallObjectAsync(
            new TLObject("auth.sendCode")
            {
                ["phone_number"] = c.PhoneNumber,
                ["api_id"] = c.ApiId,
                ["api_hash"] = c.ApiHash,
                ["settings"] = new TLObject("codeSettings"),
            },
            cancellationToken: cancellationToken).ConfigureAwait(false);
        if (result.Name == "auth.sentCodeSuccess" && result.Object("authorization") is { } authorization)
        {
            await FinishSignInAsync(authorization, cancellationToken).ConfigureAwait(false);
            return TelegramCodeDelivery.SignedIn;
        }

        _phoneCodeHash = result.String("phone_code_hash") ?? throw new TelegramException(TelegramErrorKind.Malformed);
        return result.Object("type")?.Name == "auth.sentCodeTypeApp" ? TelegramCodeDelivery.App : TelegramCodeDelivery.Other;
    }

    /// <summary>Step 2: the code. Returns the password hint (possibly empty) when the account has a cloud password; null when signed in.</summary>
    public async Task<string?> SignInAsync(string code, CancellationToken cancellationToken)
    {
        var hash = _phoneCodeHash ?? throw CloudProviderException.NotAuthenticated();
        try
        {
            var result = await CallObjectAsync(
                new TLObject("auth.signIn")
                {
                    ["phone_number"] = Credentials.PhoneNumber,
                    ["phone_code_hash"] = hash,
                    ["phone_code"] = code,
                },
                cancellationToken: cancellationToken).ConfigureAwait(false);
            await FinishSignInAsync(result, cancellationToken).ConfigureAwait(false);
            return null;
        }
        catch (TelegramException e) when (e.RpcMessage == "SESSION_PASSWORD_NEEDED")
        {
            var password = await CallObjectAsync(new TLObject("account.getPassword"), cancellationToken: cancellationToken).ConfigureAwait(false);
            return password.String("hint") ?? string.Empty;
        }
    }

    /// <summary>Step 3: the cloud password (two-step verification), proven with SRP.</summary>
    public async Task CheckPasswordAsync(string password, CancellationToken cancellationToken)
    {
        var state = await CallObjectAsync(new TLObject("account.getPassword"), cancellationToken: cancellationToken).ConfigureAwait(false);
        if (state.Object("current_algo") is not { Name: "passwordKdfAlgoSHA256SHA256PBKDF2HMACSHA512iter100000SHA256ModPow" } algo ||
            algo.Bytes("salt1") is not { } salt1 || algo.Bytes("salt2") is not { } salt2 || algo.Int("g") is not { } g ||
            algo.Bytes("p") is not { } p || state.Bytes("srp_B") is not { } srpB || state.Long("srp_id") is not { } srpId)
        {
            throw new TelegramException(TelegramErrorKind.Malformed);
        }

        var answer = TelegramCrypto.ComputeSrpAnswer(password, salt1, salt2, g, p, srpB);
        var result = await CallObjectAsync(
            new TLObject("auth.checkPassword")
            {
                ["password"] = new TLObject("inputCheckPasswordSRP") { ["srp_id"] = srpId, ["A"] = answer.A, ["M1"] = answer.M1 },
            },
            cancellationToken: cancellationToken).ConfigureAwait(false);
        await FinishSignInAsync(result, cancellationToken).ConfigureAwait(false);
    }

    private async Task FinishSignInAsync(TLObject authorization, CancellationToken cancellationToken)
    {
        if (authorization.Name == "auth.authorizationSignUpRequired")
        {
            throw TelegramException.Rpc(400, "PHONE_NUMBER_UNOCCUPIED");
        }

        if (authorization.Object("user") is not { } user || user.Long("id") is not { } id)
        {
            throw new TelegramException(TelegramErrorKind.Malformed);
        }

        Mutate(c =>
        {
            c.UserId = id;
            c.AuthorizedDcs.Add(c.HomeDc);
            Apply(c, user);
        });
        _phoneCodeHash = null;
        await RefreshDataCentersAsync(cancellationToken).ConfigureAwait(false);
    }

    private static void Apply(TelegramCredentials c, TLObject user)
    {
        var full = string.Join(' ', new[] { user.String("first_name"), user.String("last_name") }.Where(s => !string.IsNullOrEmpty(s)));
        c.UserName = full.Length > 0 ? full : user.String("username") ?? c.PhoneNumber;
        c.IsPremium = user.Flag("premium");
    }

    /// <summary>Learns the current data center addresses. Best effort.</summary>
    public async Task RefreshDataCentersAsync(CancellationToken cancellationToken)
    {
        TLObject config;
        try
        {
            config = await CallObjectAsync(new TLObject("help.getConfig"), cancellationToken: cancellationToken).ConfigureAwait(false);
        }
        catch (Exception e) when (e is TelegramException or CloudProviderException)
        {
            return;
        }

        var addresses = new Dictionary<int, string>();
        foreach (var option in config.Objects("dc_options"))
        {
            if (option.Flag("ipv6") || option.Flag("media_only") || option.Flag("cdn") || option.Flag("tcpo_only") ||
                option["secret"] is not null || option.Int("id") is not { } id || option.String("ip_address") is not { } ip ||
                option.Int("port") != 443)
            {
                continue;
            }

            addresses[id] = ip;
        }

        if (addresses.Count > 0)
        {
            Mutate(c => c.DcAddresses = addresses);
        }
    }

    /// <summary>Refreshes name and Premium status (which sets the upload limit).</summary>
    public async Task RefreshAccountAsync(CancellationToken cancellationToken)
    {
        var users = await CallAsync(new TLObject("users.getUsers") { ["id"] = new List<object> { new TLObject("inputUserSelf") } }, cancellationToken: cancellationToken).ConfigureAwait(false);
        if (users is List<object> list && list.OfType<TLObject>().FirstOrDefault() is { Name: "user" } user)
        {
            Mutate(c => Apply(c, user));
        }
    }

    public async Task LogOutAsync()
    {
        try
        {
            await CallAsync(new TLObject("auth.logOut"), timeout: TimeSpan.FromSeconds(10)).ConfigureAwait(false);
        }
        catch (Exception e) when (e is TelegramException or CloudProviderException or OperationCanceledException)
        {
            // Best effort: the account is forgotten here either way.
        }

        Dispose();
    }

    // MARK: - Chats

    private static TLObject InputPeer(TelegramChat chat)
        => chat.ChannelId is { } id
            ? new TLObject("inputPeerChannel") { ["channel_id"] = id, ["access_hash"] = chat.AccessHash }
            : new TLObject("inputPeerSelf");

    private static TLObject InputChannel(TelegramChat chat)
        => chat.ChannelId is { } id
            ? new TLObject("inputChannel") { ["channel_id"] = id, ["access_hash"] = chat.AccessHash }
            : throw CloudProviderException.NotImplemented();

    /// <summary>Saved Messages and the broadcast channels this account created.</summary>
    public async Task<IReadOnlyList<(string Name, TelegramChat Chat)>> ChatsAsync(CancellationToken cancellationToken)
    {
        if (_chatList is { } cached && DateTimeOffset.UtcNow - cached.Date < ListingLifetime)
        {
            return cached.Chats;
        }

        var channels = new Dictionary<long, TelegramChat>();
        foreach (var folder in new int?[] { null, 1 })
        {
            var offsetDate = 0;
            for (var page = 0; page < 30; page++)
            {
                var request = new TLObject("messages.getDialogs")
                {
                    ["offset_date"] = offsetDate,
                    ["offset_id"] = 0,
                    ["offset_peer"] = new TLObject("inputPeerEmpty"),
                    ["limit"] = 100,
                    ["hash"] = 0L,
                };
                if (folder is { } folderId)
                {
                    request["folder_id"] = folderId;
                }

                var result = await CallObjectAsync(request, cancellationToken: cancellationToken).ConfigureAwait(false);
                if (result.Name == "messages.dialogsNotModified")
                {
                    break;
                }

                foreach (var chat in result.Objects("chats"))
                {
                    if (OwnChannel(chat) is { } own)
                    {
                        channels[own.ChannelId!.Value] = own;
                        NoteActivity(own.Key, UnixDate(chat.Int("date")));
                    }
                }

                foreach (var message in result.Objects("messages"))
                {
                    var peer = message.Object("peer_id");
                    var key = peer?.Name switch
                    {
                        "peerChannel" when peer.Long("channel_id") is { } channelId => $"c{channelId}",
                        "peerUser" when Credentials.UserId is { } self && peer.Long("user_id") == self => "saved",
                        _ => null,
                    };
                    if (key is not null)
                    {
                        NoteActivity(key, UnixDate(message.Int("date")));
                    }
                }

                var dialogs = result.Objects("dialogs").Count();
                var dates = result.Objects("messages").Select(m => m.Int("date")).OfType<int>().ToList();
                if (result.Name != "messages.dialogsSlice" || dialogs < 100 || dates.Count == 0 || dates.Min() == offsetDate)
                {
                    break;
                }

                offsetDate = dates.Min();
            }
        }

        // Channels FileFluss made that the chat list didn't show.
        var missing = Credentials.KnownChannels.Where(c => c.ChannelId is { } id && !channels.ContainsKey(id)).ToList();
        if (missing.Count > 0)
        {
            var stillThere = new HashSet<string>(StringComparer.Ordinal);
            foreach (var chat in missing)
            {
                try
                {
                    var result = await CallObjectAsync(new TLObject("channels.getChannels") { ["id"] = new List<object> { InputChannel(chat) } }, cancellationToken: cancellationToken).ConfigureAwait(false);
                    foreach (var raw in result.Objects("chats"))
                    {
                        if (OwnChannel(raw) is { } own)
                        {
                            channels[own.ChannelId!.Value] = own;
                            stillThere.Add(own.Key);
                            NoteActivity(own.Key, UnixDate(raw.Int("date")));
                        }
                    }
                }
                catch (TelegramException)
                {
                    // Gone, or no longer ours.
                }
            }

            var gone = missing.Select(c => c.Key).Where(k => !stillThere.Contains(k)).ToHashSet(StringComparer.Ordinal);
            Mutate(c => c.KnownChannels.RemoveAll(known => gone.Contains(known.Key)));
        }

        var named = TelegramPaths.ChatNames(channels.Values);
        _chatList = (DateTimeOffset.UtcNow, named);
        return named;
    }

    /// <summary>The chat's newest message date, if the chat list showed one.</summary>
    public DateTimeOffset? LastActivity(TelegramChat chat) => _chatDates.TryGetValue(chat.Key, out var date) ? date : null;

    private void NoteActivity(string key, DateTimeOffset? date)
    {
        if (date is { } value)
        {
            _chatDates.AddOrUpdate(key, value, (_, existing) => existing < value ? value : existing);
        }
    }

    private static DateTimeOffset? UnixDate(int? seconds)
        => seconds is > 0 ? DateTimeOffset.FromUnixTimeSeconds(seconds.Value) : null;

    public static TelegramChat? OwnChannel(TLObject chat)
    {
        if (chat.Name != "channel" || !chat.Flag("creator") || !chat.Flag("broadcast") || chat.Flag("left") || chat.Flag("min") ||
            chat.Long("id") is not { } id || chat.Long("access_hash") is not { } hash)
        {
            return null;
        }

        return new TelegramChat(id, hash, chat.String("title") ?? string.Empty);
    }

    public async Task<TelegramChat?> ChatNamedAsync(string name, CancellationToken cancellationToken)
        => (await ChatsAsync(cancellationToken).ConfigureAwait(false)).Where(c => c.Name == name).Select(c => c.Chat).FirstOrDefault();

    public async Task<TelegramChat> CreateChannelAsync(string title, CancellationToken cancellationToken)
    {
        var updates = await CallObjectAsync(
            new TLObject("channels.createChannel") { ["broadcast"] = true, ["title"] = title, ["about"] = "FileFluss" },
            cancellationToken: cancellationToken).ConfigureAwait(false);
        var raw = updates.Objects("chats").FirstOrDefault(c => c.Name == "channel");
        if (raw?.Long("id") is not { } id || raw.Long("access_hash") is not { } hash)
        {
            throw new TelegramException(TelegramErrorKind.Malformed);
        }

        var chat = new TelegramChat(id, hash, title);
        Mutate(c => c.KnownChannels.Add(chat));
        _chatList = null;
        return chat;
    }

    public async Task RenameChannelAsync(TelegramChat chat, string title, CancellationToken cancellationToken)
    {
        try
        {
            await CallAsync(new TLObject("channels.editTitle") { ["channel"] = InputChannel(chat), ["title"] = title }, cancellationToken: cancellationToken).ConfigureAwait(false);
        }
        catch (TelegramException e) when (e.RpcMessage == "CHAT_NOT_MODIFIED")
        {
        }

        Mutate(c =>
        {
            var index = c.KnownChannels.FindIndex(k => k.Key == chat.Key);
            if (index >= 0)
            {
                c.KnownChannels[index] = c.KnownChannels[index] with { Title = title };
            }
        });
        _chatList = null;
    }

    public async Task DeleteChannelAsync(TelegramChat chat, CancellationToken cancellationToken)
    {
        await CallAsync(new TLObject("channels.deleteChannel") { ["channel"] = InputChannel(chat) }, cancellationToken: cancellationToken).ConfigureAwait(false);
        Mutate(c => c.KnownChannels.RemoveAll(k => k.Key == chat.Key));
        _chatList = null;
        _messageCache.TryRemove(chat.Key, out _);
    }

    // MARK: - Listing

    public async Task<TelegramChatIndex> IndexAsync(TelegramChat chat, CancellationToken cancellationToken)
        => new(await FilesAsync(chat, cancellationToken).ConfigureAwait(false));

    private async Task<List<TelegramMediaFile>> FilesAsync(TelegramChat chat, CancellationToken cancellationToken)
    {
        if (_messageCache.TryGetValue(chat.Key, out var cached) && DateTimeOffset.UtcNow - cached.Date < ListingLifetime)
        {
            lock (cached.Files)
            {
                return [.. cached.Files];
            }
        }

        var results = await Task.WhenAll(
            SearchAsync(chat, "inputMessagesFilterDocument", cancellationToken),
            SearchAsync(chat, "inputMessagesFilterPhotoVideo", cancellationToken),
            SearchAsync(chat, "inputMessagesFilterMusic", cancellationToken)).ConfigureAwait(false);
        var byId = new Dictionary<int, TelegramMediaFile>();
        foreach (var file in results.SelectMany(r => r))
        {
            byId[file.MessageId] = file;
        }

        var files = byId.Values.OrderBy(f => f.MessageId).ToList();
        _messageCache[chat.Key] = (DateTimeOffset.UtcNow, files);
        return [.. files];
    }

    private async Task<List<TelegramMediaFile>> SearchAsync(TelegramChat chat, string filter, CancellationToken cancellationToken)
    {
        var result = new List<TelegramMediaFile>();
        var offsetId = 0;
        var seen = 0;
        for (var page = 0; page < 5000; page++)
        {
            var answer = await CallObjectAsync(
                new TLObject("messages.search")
                {
                    ["peer"] = InputPeer(chat),
                    ["q"] = string.Empty,
                    ["filter"] = new TLObject(filter),
                    ["min_date"] = 0,
                    ["max_date"] = 0,
                    ["offset_id"] = offsetId,
                    ["add_offset"] = 0,
                    ["limit"] = 100,
                    ["max_id"] = 0,
                    ["min_id"] = 0,
                    ["hash"] = 0L,
                },
                cancellationToken: cancellationToken).ConfigureAwait(false);
            var messages = answer.Objects("messages").ToList();
            seen += messages.Count;
            result.AddRange(messages.Select(MediaFile).OfType<TelegramMediaFile>());
            var ids = messages.Select(m => m.Int("id")).OfType<int>().ToList();
            if (ids.Count == 0 || ids.Min() == offsetId || answer.Name == "messages.messages")
            {
                break;
            }

            if (answer.Int("count") is { } total && seen >= total)
            {
                break;
            }

            offsetId = ids.Min();
        }

        return result;
    }

    /// <summary>The file a message carries, if any.</summary>
    public static TelegramMediaFile? MediaFile(TLObject message)
    {
        if (message.Name != "message" || message.Int("id") is not { } id || message.Object("media") is not { } media)
        {
            return null;
        }

        var date = DateTimeOffset.FromUnixTimeSeconds(message.Int("date") ?? 0);
        var caption = message.String("message") ?? string.Empty;
        if (media.Name == "messageMediaDocument" && media.Object("document") is { Name: "document" } doc &&
            doc.Long("id") is { } docId && doc.Long("access_hash") is { } hash && doc.Bytes("file_reference") is { } reference)
        {
            var fileName = doc.Objects("attributes").FirstOrDefault(a => a.Name == "documentAttributeFilename")?.String("file_name");
            return new TelegramMediaFile(
                id,
                date,
                caption,
                fileName,
                doc.String("mime_type") ?? "application/octet-stream",
                doc.Long("size") ?? 0,
                new TelegramDocumentLocation(docId, hash, reference, doc.Int("dc_id") ?? 0),
                IsPhoto: false);
        }

        if (media.Name == "messageMediaPhoto" && media.Object("photo") is { Name: "photo" } photo &&
            photo.Long("id") is { } photoId && photo.Long("access_hash") is { } photoHash && photo.Bytes("file_reference") is { } photoReference)
        {
            (string Type, long Size)? best = null;
            foreach (var size in photo.Objects("sizes"))
            {
                if (size.String("type") is not { } type)
                {
                    continue;
                }

                long bytes;
                switch (size.Name)
                {
                    case "photoSize":
                        bytes = size.Int("size") ?? 0;
                        break;
                    case "photoSizeProgressive":
                        bytes = size.Vector("sizes")?.OfType<int>().LastOrDefault() ?? 0;
                        break;
                    default:
                        continue;
                }

                if (bytes > (best?.Size ?? -1))
                {
                    best = (type, bytes);
                }
            }

            if (best is not { } chosen)
            {
                return null;
            }

            return new TelegramMediaFile(
                id,
                date,
                caption,
                null,
                "image/jpeg",
                chosen.Size,
                new TelegramPhotoLocation(photoId, photoHash, photoReference, photo.Int("dc_id") ?? 0, chosen.Type),
                IsPhoto: true);
        }

        return null;
    }

    /// <summary>Forget a chat's cached listing (after changes FileFluss can't apply locally).</summary>
    public void Invalidate(TelegramChat chat) => _messageCache.TryRemove(chat.Key, out _);

    private void UpdateCache(TelegramChat chat, Action<List<TelegramMediaFile>> change)
    {
        if (_messageCache.TryGetValue(chat.Key, out var cached))
        {
            lock (cached.Files)
            {
                change(cached.Files);
            }
        }
    }

    // MARK: - Messages

    private static IEnumerable<TLObject> MessagesIn(TLObject? updates)
    {
        if (updates is null)
        {
            return [];
        }

        var list = updates.Objects("updates").ToList();
        if (updates.Name == "updateShort" && updates.Object("update") is { } single)
        {
            list = [single];
        }

        return list
            .Where(u => u.Name is "updateNewMessage" or "updateNewChannelMessage" or "updateEditMessage" or "updateEditChannelMessage")
            .Select(u => u.Object("message"))
            .OfType<TLObject>();
    }

    /// <summary>Sets a message's caption: renames and moves inside a chat.</summary>
    public async Task SetCaptionAsync(string caption, int messageId, TelegramChat chat, CancellationToken cancellationToken)
    {
        if (caption.Length > TelegramPaths.CaptionLimit)
        {
            throw TelegramException.Rpc(400, "MEDIA_CAPTION_TOO_LONG");
        }

        try
        {
            await CallAsync(new TLObject("messages.editMessage") { ["peer"] = InputPeer(chat), ["id"] = messageId, ["message"] = caption }, cancellationToken: cancellationToken).ConfigureAwait(false);
        }
        catch (TelegramException e) when (e.RpcMessage == "MESSAGE_NOT_MODIFIED")
        {
        }

        UpdateCache(chat, files =>
        {
            var i = files.FindIndex(f => f.MessageId == messageId);
            if (i >= 0)
            {
                files[i] = files[i] with { Caption = caption };
            }
        });
    }

    public async Task DeleteMessagesAsync(IReadOnlyList<int> ids, TelegramChat chat, CancellationToken cancellationToken)
    {
        foreach (var batch in ids.Chunk(100))
        {
            var idList = batch.Cast<object>().ToList();
            var request = chat.IsSaved
                ? new TLObject("messages.deleteMessages") { ["revoke"] = true, ["id"] = idList }
                : new TLObject("channels.deleteMessages") { ["channel"] = InputChannel(chat), ["id"] = idList };
            await CallAsync(request, cancellationToken: cancellationToken).ConfigureAwait(false);
        }

        var removed = ids.ToHashSet();
        UpdateCache(chat, files => files.RemoveAll(f => removed.Contains(f.MessageId)));
    }

    /// <summary>Copies messages to another (or the same) chat without re-uploading. Returns the new message ids, in the order of <paramref name="ids"/>.</summary>
    public async Task<IReadOnlyList<int>> ForwardAsync(IReadOnlyList<int> ids, TelegramChat source, TelegramChat target, CancellationToken cancellationToken)
    {
        var newIds = new List<int>();
        foreach (var batch in ids.Chunk(100))
        {
            var randomIds = batch.Select(_ => TelegramCrypto.RandomInt64()).ToList();
            var updates = await CallObjectAsync(
                new TLObject("messages.forwardMessages")
                {
                    ["drop_author"] = true,
                    ["from_peer"] = InputPeer(source),
                    ["id"] = batch.Cast<object>().ToList(),
                    ["random_id"] = randomIds.Cast<object>().ToList(),
                    ["to_peer"] = InputPeer(target),
                },
                cancellationToken: cancellationToken).ConfigureAwait(false);
            var byRandom = new Dictionary<long, int>();
            foreach (var update in updates.Objects("updates").Where(u => u.Name == "updateMessageID"))
            {
                if (update.Long("random_id") is { } random && update.Int("id") is { } id)
                {
                    byRandom[random] = id;
                }
            }

            var added = MessagesIn(updates).Select(MediaFile).OfType<TelegramMediaFile>().ToList();
            foreach (var random in randomIds)
            {
                newIds.Add(byRandom.TryGetValue(random, out var id) ? id : throw new TelegramException(TelegramErrorKind.Malformed));
            }

            NoteActivity(target.Key, added.Count > 0 ? added.Max(f => f.Date) : null);
            UpdateCache(target, files =>
            {
                var known = files.Select(f => f.MessageId).ToHashSet();
                files.AddRange(added.Where(f => !known.Contains(f.MessageId)));
            });
        }

        return newIds;
    }

    /// <summary>A message's file again, with a fresh file reference.</summary>
    public async Task<TelegramMediaFile> RefreshedFileAsync(int messageId, TelegramChat chat, CancellationToken cancellationToken)
    {
        var ids = new List<object> { new TLObject("inputMessageID") { ["id"] = messageId } };
        var request = chat.IsSaved
            ? new TLObject("messages.getMessages") { ["id"] = ids }
            : new TLObject("channels.getMessages") { ["channel"] = InputChannel(chat), ["id"] = ids };
        var result = await CallObjectAsync(request, cancellationToken: cancellationToken).ConfigureAwait(false);
        var file = result.Objects("messages").Select(MediaFile).OfType<TelegramMediaFile>().FirstOrDefault()
            ?? throw CloudProviderException.NotFound(messageId.ToString(CultureInfo.InvariantCulture));
        UpdateCache(chat, files =>
        {
            var i = files.FindIndex(f => f.MessageId == messageId);
            if (i >= 0)
            {
                files[i] = files[i] with { Location = file.Location };
            }
        });
        return file;
    }

    // MARK: - Upload

    /// <summary>Uploads a local file as a document with <paramref name="caption"/>; returns its message.</summary>
    public async Task<TelegramMediaFile> UploadAsync(string localPath, string fileName, string caption, TelegramChat chat, ByteProgress? onBytes, CancellationToken cancellationToken)
    {
        if (caption.Length > TelegramPaths.CaptionLimit)
        {
            throw TelegramException.Rpc(400, "MEDIA_CAPTION_TOO_LONG");
        }

        var size = new FileInfo(localPath).Length;
        if (size == 0)
        {
            throw CloudProviderException.CommandFailed(Localization.L("Telegram can't store empty files."));
        }

        var limit = Credentials.IsPremium ? TelegramProvider.PremiumUploadLimit : TelegramProvider.UploadLimit;
        if (size > limit)
        {
            throw CloudProviderException.FileTooLarge(size, limit);
        }

        var fileId = TelegramCrypto.RandomInt64();
        var parts = (int)((size + PartSize - 1) / PartSize);
        var big = size > 10 * 1024 * 1024;
        await using (var stream = new FileStream(localPath, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 16, useAsync: true))
        {
            using var partsCancellation = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
            var inFlight = new List<Task<int>>();
            try
            {
                for (var part = 0; part < parts; part++)
                {
                    if (inFlight.Count >= ParallelParts)
                    {
                        var done = await Task.WhenAny(inFlight).ConfigureAwait(false);
                        inFlight.Remove(done);

                        // Awaited on its own line: inside onBytes?.Invoke(…) the await (and with
                        // it a failed part) was skipped whenever nobody listened for progress.
                        var sent = await done.ConfigureAwait(false);
                        onBytes?.Invoke(sent);
                    }

                    cancellationToken.ThrowIfCancellationRequested();
                    var data = new byte[(int)Math.Min(PartSize, size - (long)part * PartSize)];
                    await stream.ReadExactlyAsync(data, cancellationToken).ConfigureAwait(false);
                    var request = big
                        ? new TLObject("upload.saveBigFilePart") { ["file_id"] = fileId, ["file_part"] = part, ["file_total_parts"] = parts, ["bytes"] = data }
                        : new TLObject("upload.saveFilePart") { ["file_id"] = fileId, ["file_part"] = part, ["bytes"] = data };
                    inFlight.Add(SavePartAsync(request, data.Length, partsCancellation.Token));
                }

                while (inFlight.Count > 0)
                {
                    var done = await Task.WhenAny(inFlight).ConfigureAwait(false);
                    inFlight.Remove(done);
                    var sent = await done.ConfigureAwait(false);
                    onBytes?.Invoke(sent);
                }
            }
            catch
            {
                // One part failed (or the upload was cancelled): the upload is lost, so the
                // other parts stop instead of going on sending, and what they end with is observed.
                await partsCancellation.CancelAsync().ConfigureAwait(false);
                await DrainAsync(inFlight).ConfigureAwait(false);
                throw;
            }
        }

        var inputFile = big
            ? new TLObject("inputFileBig") { ["id"] = fileId, ["parts"] = parts, ["name"] = fileName }
            : new TLObject("inputFile") { ["id"] = fileId, ["parts"] = parts, ["name"] = fileName, ["md5_checksum"] = string.Empty };
        var updates = await CallObjectAsync(
            new TLObject("messages.sendMedia")
            {
                ["peer"] = InputPeer(chat),
                ["media"] = new TLObject("inputMediaUploadedDocument")
                {
                    ["force_file"] = true,
                    ["file"] = inputFile,
                    ["mime_type"] = S3.S3MimeTypes.For(fileName) ?? "application/octet-stream",
                    ["attributes"] = new List<object> { new TLObject("documentAttributeFilename") { ["file_name"] = fileName } },
                },
                ["message"] = caption,
                ["random_id"] = TelegramCrypto.RandomInt64(),
            },
            timeout: TimeSpan.FromSeconds(120),
            cancellationToken: cancellationToken).ConfigureAwait(false);
        var file = MessagesIn(updates).Select(MediaFile).OfType<TelegramMediaFile>().FirstOrDefault()
            ?? throw new TelegramException(TelegramErrorKind.Malformed);
        NoteActivity(chat.Key, file.Date);
        UpdateCache(chat, files =>
        {
            files.RemoveAll(f => f.MessageId == file.MessageId);
            files.Add(file);
        });
        return file;
    }

    /// <summary>
    /// Saves one part. <see cref="CallAsync"/> already waits out flood waits and reconnects
    /// after a lost connection; a server-side failure (RPC 500, or -503 "Timeout") is retried
    /// here, since saving the same part again simply replaces it.
    /// </summary>
    private Task<int> SavePartAsync(TLObject request, int length, CancellationToken cancellationToken)
        => ChunkRetry.RunAsync(
            async _ =>
            {
                object result;
                try
                {
                    result = await CallAsync(request, cancellationToken: cancellationToken).ConfigureAwait(false);
                }
                catch (TelegramException e) when (e.Kind == TelegramErrorKind.Rpc && (e.Code >= 500 || e.Code == -503))
                {
                    throw ChunkRetry.Transient(e);
                }

                return result is true ? length : throw new TelegramException(TelegramErrorKind.Malformed);
            },
            Delay,
            $"[Telegram] Upload part {request["file_part"]}",
            "Telegram",
            cancellationToken);

    // MARK: - Download

    private static TLObject InputLocation(TelegramMediaFile file) => file.Location switch
    {
        TelegramPhotoLocation photo => new TLObject("inputPhotoFileLocation")
        {
            ["id"] = photo.Id,
            ["access_hash"] = photo.AccessHash,
            ["file_reference"] = photo.FileReference,
            ["thumb_size"] = photo.SizeType,
        },
        var document => new TLObject("inputDocumentFileLocation")
        {
            ["id"] = document.Id,
            ["access_hash"] = document.AccessHash,
            ["file_reference"] = document.FileReference,
            ["thumb_size"] = string.Empty,
        },
    };

    /// <summary>
    /// Downloads into a sibling "*.fileflusspart" file and renames it on success, as
    /// <see cref="HttpTransfer"/> does: the transfer engine downloads straight onto the target,
    /// so writing there directly would leave a cut-off file in place of the user's own copy
    /// when the download fails or is cancelled.
    /// </summary>
    public async Task DownloadAsync(TelegramMediaFile initial, TelegramChat chat, string localPath, ByteProgress? onBytes, CancellationToken cancellationToken)
    {
        var partial = localPath + ".fileflusspart";
        try
        {
            await DownloadToAsync(initial, chat, partial, onBytes, cancellationToken).ConfigureAwait(false);
            File.Move(partial, localPath, overwrite: true);
        }
        catch
        {
            try
            {
                File.Delete(partial);
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException)
            {
                // Best effort; the next attempt overwrites it.
            }

            throw;
        }
    }

    private async Task DownloadToAsync(TelegramMediaFile initial, TelegramChat chat, string localPath, ByteProgress? onBytes, CancellationToken cancellationToken)
    {
        var file = initial;
        await using var stream = new FileStream(localPath, FileMode.Create, FileAccess.Write, FileShare.None, 1 << 16, useAsync: true);
        if (file.Size <= 0)
        {
            return;
        }

        var chunks = (int)((file.Size + DownloadChunk - 1) / DownloadChunk);
        var next = 0;
        var refreshed = false;

        // A batch fetched again after a refreshed file reference re-reads chunks already
        // written; each chunk counts towards progress once, so the bar never passes 100%.
        var counted = new HashSet<int>();
        while (next < chunks)
        {
            var batchEnd = Math.Min(chunks, next + ParallelParts * 2);
            var location = InputLocation(file);
            var dc = file.Location.DcId;
            var inFlight = new List<Task<(int Index, byte[] Bytes)>>();
            using var batchCancellation = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
            try
            {
                var chunk = next;
                while (chunk < batchEnd || inFlight.Count > 0)
                {
                    while (inFlight.Count < ParallelParts && chunk < batchEnd)
                    {
                        inFlight.Add(GetChunkAsync(location, chunk, dc, batchCancellation.Token));
                        chunk++;
                    }

                    var done = await Task.WhenAny(inFlight).ConfigureAwait(false);
                    inFlight.Remove(done);
                    var (index, bytes) = await done.ConfigureAwait(false);
                    stream.Position = (long)index * DownloadChunk;
                    await stream.WriteAsync(bytes, cancellationToken).ConfigureAwait(false);
                    if (counted.Add(index))
                    {
                        onBytes?.Invoke(bytes.Length);
                    }
                }

                next = batchEnd;
            }
            catch (Exception e)
            {
                // The batch is lost either way: the chunks still in flight stop instead of
                // downloading on in the background, and what they end with is observed.
                await batchCancellation.CancelAsync().ConfigureAwait(false);
                await DrainAsync(inFlight).ConfigureAwait(false);
                if (e is TelegramException telegram && telegram.RpcMessage?.StartsWith("FILE_REFERENCE_", StringComparison.Ordinal) == true && !refreshed)
                {
                    // File references expire; fetch the message again and go on from the first chunk of this batch.
                    refreshed = true;
                    file = await RefreshedFileAsync(file.MessageId, chat, cancellationToken).ConfigureAwait(false);
                    continue;
                }

                throw;
            }
        }

        stream.SetLength(file.Size);
    }

    /// <summary>Waits out tasks that are being abandoned, observing whatever they fail with.</summary>
    private static async Task DrainAsync(IEnumerable<Task> tasks)
    {
        try
        {
            await Task.WhenAll(tasks).ConfigureAwait(false);
        }
        catch (Exception)
        {
            // Already failing over or out; their results are fetched again or not needed.
        }
    }

    private async Task<(int Index, byte[] Bytes)> GetChunkAsync(TLObject location, int index, int dc, CancellationToken cancellationToken)
    {
        var result = await CallObjectAsync(
            new TLObject("upload.getFile") { ["location"] = location, ["offset"] = (long)index * DownloadChunk, ["limit"] = DownloadChunk },
            dc > 0 ? dc : null,
            TimeSpan.FromSeconds(120),
            cancellationToken).ConfigureAwait(false);
        if (result.Name != "upload.file" || result.Bytes("bytes") is not { } bytes)
        {
            throw new TelegramException(TelegramErrorKind.Malformed);
        }

        return (index, bytes);
    }
}
