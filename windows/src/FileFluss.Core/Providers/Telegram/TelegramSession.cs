// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Buffers.Binary;
using System.Net.Sockets;
using System.Text;
using System.Threading.Channels;
using FileFluss.Core.Diagnostics;

namespace FileFluss.Core.Providers.Telegram;

// MARK: - Errors

internal enum TelegramErrorKind
{
    Malformed,
    UnknownConstructor,
    MissingField,
    InsecureParameters,

    /// <summary>An RPC error from Telegram, e.g. 400 PHONE_CODE_INVALID.</summary>
    Rpc,

    /// <summary>A transport-level error code (e.g. -404: the server doesn't know the key).</summary>
    Transport,
    ConnectionClosed,
    Timeout,
}

/// <summary>Port of the macOS <c>TelegramError</c>; the message is already localized.</summary>
internal sealed class TelegramException : Exception
{
    public TelegramException(TelegramErrorKind kind, string detail = "", int code = 0, Exception? inner = null)
        : base(Describe(kind, detail, code), inner)
    {
        Kind = kind;
        Detail = detail;
        Code = code;
    }

    public TelegramErrorKind Kind { get; }

    /// <summary>For <see cref="TelegramErrorKind.Rpc"/>: Telegram's error text, e.g. <c>FLOOD_WAIT_30</c>.</summary>
    public string Detail { get; }

    public int Code { get; }

    public static TelegramException Rpc(int code, string message) => new(TelegramErrorKind.Rpc, message, code);

    public string? RpcMessage => Kind == TelegramErrorKind.Rpc ? Detail : null;

    /// <summary>The seconds in a FLOOD_WAIT_X / FLOOD_PREMIUM_WAIT_X error.</summary>
    public int? FloodWaitSeconds => NumberAfter("FLOOD_WAIT_", "FLOOD_PREMIUM_WAIT_", "SLOWMODE_WAIT_");

    /// <summary>The data center in a PHONE_MIGRATE_X / USER_MIGRATE_X / NETWORK_MIGRATE_X / FILE_MIGRATE_X error.</summary>
    public int? MigrateDc => NumberAfter("PHONE_MIGRATE_", "USER_MIGRATE_", "NETWORK_MIGRATE_", "FILE_MIGRATE_", "STATS_MIGRATE_");

    /// <summary>The session's sign-in is gone; the user has to sign in again.</summary>
    public bool IsUnauthorized => Kind == TelegramErrorKind.Rpc &&
        (Code == 401 || Detail is "AUTH_KEY_UNREGISTERED" or "AUTH_KEY_INVALID" or "SESSION_REVOKED" or "SESSION_EXPIRED" or "USER_DEACTIVATED" or "USER_DEACTIVATED_BAN");

    private int? NumberAfter(params string[] prefixes)
    {
        if (Kind != TelegramErrorKind.Rpc)
        {
            return null;
        }

        foreach (var prefix in prefixes)
        {
            if (Detail.StartsWith(prefix, StringComparison.Ordinal) && int.TryParse(Detail[prefix.Length..], out var value))
            {
                return value;
            }
        }

        return null;
    }

    private static string Describe(TelegramErrorKind kind, string detail, int code) => kind switch
    {
        TelegramErrorKind.Malformed or TelegramErrorKind.UnknownConstructor or TelegramErrorKind.MissingField
            => Localization.L("Telegram sent an answer FileFluss couldn't read."),
        TelegramErrorKind.InsecureParameters
            => Localization.L("Telegram's server sent encryption parameters that failed FileFluss's security checks."),
        TelegramErrorKind.Rpc => UserMessage(detail),
        TelegramErrorKind.Transport => Localization.L("Telegram closed the connection (error {0}).", code),
        TelegramErrorKind.ConnectionClosed => Localization.L("The connection to Telegram was lost."),
        _ => Localization.L("Telegram didn't answer in time."),
    };

    public static string UserMessage(string message)
    {
        switch (message)
        {
            case "API_ID_INVALID" or "API_ID_PUBLISHED_FLOOD":
                return Localization.L("Telegram doesn't accept this api_id and api_hash. Copy both again from my.telegram.org.");
            case "PHONE_NUMBER_INVALID":
                return Localization.L("Telegram doesn't know this phone number. Enter it with the country code, e.g. +49 170 1234567.");
            case "PHONE_NUMBER_BANNED" or "USER_DEACTIVATED_BAN":
                return Localization.L("Telegram has banned this phone number.");
            case "PHONE_NUMBER_UNOCCUPIED":
                return Localization.L("This phone number has no Telegram account. Create one in the Telegram app first.");
            case "PHONE_CODE_INVALID" or "PHONE_CODE_EMPTY":
                return Localization.L("The login code is wrong. Check it and try again.");
            case "PHONE_CODE_EXPIRED":
                return Localization.L("The login code has expired. Start the sign-in again to get a new one.");
            case "PASSWORD_HASH_INVALID":
                return Localization.L("The password is wrong.");
            case "AUTH_KEY_UNREGISTERED" or "AUTH_KEY_INVALID" or "SESSION_REVOKED" or "SESSION_EXPIRED" or "USER_DEACTIVATED":
                return Localization.L("Telegram ended this sign-in. Sign in again.");
            case "CHANNELS_TOO_MUCH":
                return Localization.L("This Telegram account has joined or created the maximum number of channels.");
            case "FILE_PARTS_INVALID" or "FILE_PART_SIZE_INVALID" or "FILE_PART_TOO_BIG":
                return Localization.L("Telegram refused the file's upload.");
            case "MEDIA_CAPTION_TOO_LONG":
                return Localization.L("The path is too long for Telegram. Use shorter folder or file names.");
            case "CHAT_ADMIN_REQUIRED" or "CHAT_WRITE_FORBIDDEN" or "MESSAGE_AUTHOR_REQUIRED" or "MESSAGE_EDIT_TIME_EXPIRED":
                return Localization.L("Telegram doesn't allow changing this item.");
            default:
                if (message.StartsWith("FLOOD_WAIT_", StringComparison.Ordinal) || message.StartsWith("FLOOD_PREMIUM_WAIT_", StringComparison.Ordinal))
                {
                    return Localization.L("Telegram asks FileFluss to wait {0} seconds. Try again later.", message.Split('_')[^1]);
                }

                return Localization.L("Telegram reported an error: {0}", message);
        }
    }
}

// MARK: - Transport

internal interface ITelegramTransport
{
    /// <summary>Queues one packet; packets go out in the order they were queued.</summary>
    void Send(byte[] packet);

    /// <summary>The next packet from the server.</summary>
    Task<byte[]> ReceiveAsync(CancellationToken cancellationToken);

    void Close();
}

/// <summary>TCP with MTProto's "intermediate" framing: 0xeeeeeeee once, then each packet prefixed with its 4-byte little-endian length.</summary>
internal sealed class TelegramTcpTransport : ITelegramTransport
{
    private readonly TcpClient _client;
    private readonly NetworkStream _stream;
    private readonly Channel<byte[]> _outgoing = Channel.CreateUnbounded<byte[]>(new UnboundedChannelOptions { SingleReader = true });
    private readonly CancellationTokenSource _closed = new();
    private volatile Exception? _failure;

    private TelegramTcpTransport(TcpClient client)
    {
        _client = client;
        _stream = client.GetStream();
        _outgoing.Writer.TryWrite([0xee, 0xee, 0xee, 0xee]);
        _ = Task.Run(WriteLoopAsync);
    }

    public static async Task<TelegramTcpTransport> ConnectAsync(string host, int port, CancellationToken cancellationToken)
    {
        var client = new TcpClient { NoDelay = true };
        try
        {
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
            timeout.CancelAfter(TimeSpan.FromSeconds(15));
            await client.ConnectAsync(host, port, timeout.Token).ConfigureAwait(false);
            client.Client.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.KeepAlive, true);
            return new TelegramTcpTransport(client);
        }
        catch (Exception e) when (e is SocketException or OperationCanceledException && !cancellationToken.IsCancellationRequested)
        {
            client.Dispose();
            throw CloudProviderException.Network(e);
        }
    }

    public void Send(byte[] packet)
    {
        var frame = new byte[packet.Length + 4];
        BinaryPrimitives.WriteInt32LittleEndian(frame, packet.Length);
        packet.CopyTo(frame, 4);
        _outgoing.Writer.TryWrite(frame);
    }

    private async Task WriteLoopAsync()
    {
        try
        {
            await foreach (var frame in _outgoing.Reader.ReadAllAsync(_closed.Token).ConfigureAwait(false))
            {
                await _stream.WriteAsync(frame, _closed.Token).ConfigureAwait(false);
            }
        }
        catch (Exception e)
        {
            _failure ??= e;
            Close();
        }
    }

    public async Task<byte[]> ReceiveAsync(CancellationToken cancellationToken)
    {
        var header = await ReadAsync(4, cancellationToken).ConfigureAwait(false);
        var length = BinaryPrimitives.ReadInt32LittleEndian(header);
        if (length < 4 || length > 16 * 1024 * 1024)
        {
            throw new TelegramException(TelegramErrorKind.Malformed);
        }

        return await ReadAsync(length, cancellationToken).ConfigureAwait(false);
    }

    private async Task<byte[]> ReadAsync(int count, CancellationToken cancellationToken)
    {
        var buffer = new byte[count];
        var read = 0;
        try
        {
            while (read < count)
            {
                var n = await _stream.ReadAsync(buffer.AsMemory(read), cancellationToken).ConfigureAwait(false);
                if (n == 0)
                {
                    throw _failure is { } failure ? CloudProviderException.Network(failure) : new TelegramException(TelegramErrorKind.ConnectionClosed);
                }

                read += n;
            }
        }
        catch (IOException e)
        {
            throw _closed.IsCancellationRequested ? new TelegramException(TelegramErrorKind.ConnectionClosed) : CloudProviderException.Network(e);
        }
        catch (ObjectDisposedException)
        {
            throw new TelegramException(TelegramErrorKind.ConnectionClosed);
        }

        return buffer;
    }

    public void Close()
    {
        if (_closed.IsCancellationRequested)
        {
            return;
        }

        _closed.Cancel();
        _outgoing.Writer.TryComplete();
        _client.Dispose();
    }
}

// MARK: - Unencrypted messages (key exchange)

internal static class TelegramPlainMessage
{
    public static void Send(byte[] body, ITelegramTransport transport, long messageId)
    {
        var w = new TLWriter();
        w.Int64(0);
        w.Int64(messageId);
        w.Int32(body.Length);
        w.Raw(body);
        transport.Send(w.ToArray());
    }

    public static async Task<byte[]> ReceiveAsync(ITelegramTransport transport, CancellationToken cancellationToken)
    {
        var packet = await transport.ReceiveAsync(cancellationToken).ConfigureAwait(false);
        var r = new TLReader(packet);
        if (packet.Length == 4)
        {
            throw new TelegramException(TelegramErrorKind.Transport, code: r.Int32());
        }

        if (r.Int64() != 0)
        {
            throw new TelegramException(TelegramErrorKind.Malformed);
        }

        r.Int64();
        return r.Raw(r.Int32());
    }
}

// MARK: - Key exchange

internal sealed record TelegramAuthKeyResult(byte[] AuthKey, long ServerSalt, long TimeOffset)
{
    /// <summary>Secrets masked: see <see cref="SecretRecordPrinter"/>.</summary>
    private bool PrintMembers(StringBuilder builder) => SecretRecordPrinter.Print(
        builder,
        (nameof(AuthKey), SecretRecordPrinter.Secret(AuthKey)),
        (nameof(ServerSalt), ServerSalt),
        (nameof(TimeOffset), TimeOffset));
}

internal static class TelegramHandshake
{
    /// <summary>Creates a permanent authorization key with the server at the other end of <paramref name="transport"/> (Telegram's "creating an authorization key").</summary>
    public static async Task<TelegramAuthKeyResult> RunAsync(ITelegramTransport transport, int dcId, bool testMode, CancellationToken cancellationToken)
    {
        var schema = TLSchema.Shared;
        long lastMessageId = 0;
        long MessageId(long offset)
        {
            var id = TelegramSession.MakeMessageId(offset);
            if (id <= lastMessageId)
            {
                id = lastMessageId + 4;
            }

            lastMessageId = id;
            return id;
        }

        async Task<TLObject> CallAsync(TLObject obj, string result, long offset = 0)
        {
            TelegramPlainMessage.Send(schema.Encode(obj), transport, MessageId(offset));
            var body = await TelegramPlainMessage.ReceiveAsync(transport, cancellationToken).ConfigureAwait(false);
            return schema.DecodeObject(body, result);
        }

        static TelegramException Insecure() => new(TelegramErrorKind.InsecureParameters);

        var nonce = TelegramCrypto.RandomBytes(16);
        var resPq = await CallAsync(new TLObject("req_pq_multi") { ["nonce"] = new TLRaw(nonce) }, "ResPQ").ConfigureAwait(false);
        if (resPq.Bytes("nonce") is not { } echoed || !echoed.AsSpan().SequenceEqual(nonce) ||
            resPq.Bytes("server_nonce") is not { } serverNonce || resPq.Bytes("pq") is not { Length: <= 8 } pqData)
        {
            throw new TelegramException(TelegramErrorKind.Malformed);
        }

        var pq = pqData.Aggregate(0UL, (acc, b) => acc << 8 | b);
        if (TelegramCrypto.Factorize(pq) is not (var p, var q))
        {
            throw Insecure();
        }

        var fingerprints = resPq.Vector("server_public_key_fingerprints")?.OfType<long>().ToHashSet() ?? [];
        var candidates = testMode ? new[] { TelegramCrypto.TestKey, TelegramCrypto.ProductionKey } : [TelegramCrypto.ProductionKey, TelegramCrypto.TestKey];
        var key = candidates.FirstOrDefault(k => fingerprints.Contains(k.Fingerprint)) ?? throw Insecure();

        var newNonce = TelegramCrypto.RandomBytes(32);
        var pBytes = TelegramCrypto.ToBigEndian(p);
        var qBytes = TelegramCrypto.ToBigEndian(q);
        var inner = schema.Encode(new TLObject("p_q_inner_data_dc")
        {
            ["pq"] = pqData,
            ["p"] = pBytes,
            ["q"] = qBytes,
            ["nonce"] = new TLRaw(nonce),
            ["server_nonce"] = new TLRaw(serverNonce),
            ["new_nonce"] = new TLRaw(newNonce),
            ["dc"] = testMode ? 10000 + dcId : dcId,
        });
        var encrypted = TelegramCrypto.RsaPadEncrypt(inner, key);
        var dhParams = await CallAsync(
            new TLObject("req_DH_params")
            {
                ["nonce"] = new TLRaw(nonce),
                ["server_nonce"] = new TLRaw(serverNonce),
                ["p"] = pBytes,
                ["q"] = qBytes,
                ["public_key_fingerprint"] = key.Fingerprint,
                ["encrypted_data"] = encrypted,
            },
            "Server_DH_Params").ConfigureAwait(false);
        if (dhParams.Name != "server_DH_params_ok" || !Same(dhParams.Bytes("nonce"), nonce) ||
            !Same(dhParams.Bytes("server_nonce"), serverNonce) || dhParams.Bytes("encrypted_answer") is not { } encryptedAnswer)
        {
            throw Insecure();
        }

        var tmpKey = TelegramCrypto.Concat(TelegramCrypto.Sha1(newNonce, serverNonce), TelegramCrypto.Sha1(serverNonce, newNonce)[..12]);
        var tmpIv = TelegramCrypto.Concat(TelegramCrypto.Sha1(serverNonce, newNonce)[12..20], TelegramCrypto.Sha1(newNonce, newNonce), newNonce[..4]);
        var answerWithHash = TelegramCrypto.IgeDecrypt(encryptedAnswer, tmpKey, tmpIv);
        if (answerWithHash.Length <= 20)
        {
            throw new TelegramException(TelegramErrorKind.Malformed);
        }

        var answerReader = new TLReader(answerWithHash[20..]);
        var dhInner = schema.DecodeBoxedObject(answerReader);
        var answerData = answerWithHash[20..(20 + answerReader.Position)];
        if (!TelegramCrypto.Sha1(answerData).AsSpan().SequenceEqual(answerWithHash.AsSpan(0, 20)) ||
            dhInner.Name != "server_DH_inner_data" || !Same(dhInner.Bytes("nonce"), nonce) ||
            !Same(dhInner.Bytes("server_nonce"), serverNonce) ||
            dhInner.Int("g") is not { } g || dhInner.Bytes("dh_prime") is not { } primeData ||
            dhInner.Bytes("g_a") is not { } gAData || dhInner.Int("server_time") is not { } serverTime)
        {
            throw Insecure();
        }

        var prime = TelegramCrypto.FromBigEndian(primeData);
        var gA = TelegramCrypto.FromBigEndian(gAData);
        TelegramCrypto.CheckDhParameters(prime, g);
        TelegramCrypto.CheckDhValue(gA, prime);
        var timeOffset = serverTime - DateTimeOffset.UtcNow.ToUnixTimeSeconds();

        long retryId = 0;
        for (var attempt = 0; attempt < 4; attempt++)
        {
            var b = TelegramCrypto.FromBigEndian(TelegramCrypto.RandomBytes(256));
            var gB = System.Numerics.BigInteger.ModPow(g, b, prime);
            TelegramCrypto.CheckDhValue(gB, prime);
            var clientInner = schema.Encode(new TLObject("client_DH_inner_data")
            {
                ["nonce"] = new TLRaw(nonce),
                ["server_nonce"] = new TLRaw(serverNonce),
                ["retry_id"] = retryId,
                ["g_b"] = TelegramCrypto.ToBigEndian(gB),
            });
            var dataWithHash = TelegramCrypto.Concat(TelegramCrypto.Sha1(clientInner), clientInner);
            var padding = (16 - dataWithHash.Length % 16) % 16;
            dataWithHash = TelegramCrypto.Concat(dataWithHash, TelegramCrypto.RandomBytes(padding));
            var encryptedInner = TelegramCrypto.IgeEncrypt(dataWithHash, tmpKey, tmpIv);
            var answer = await CallAsync(
                new TLObject("set_client_DH_params")
                {
                    ["nonce"] = new TLRaw(nonce),
                    ["server_nonce"] = new TLRaw(serverNonce),
                    ["encrypted_data"] = encryptedInner,
                },
                "Set_client_DH_params_answer",
                timeOffset).ConfigureAwait(false);

            var authKey = TelegramCrypto.ToBigEndian(System.Numerics.BigInteger.ModPow(gA, b, prime), 256);
            var auxHash = TelegramCrypto.Sha1(authKey)[..8];
            byte[] NonceHash(byte n) => TelegramCrypto.Sha1(newNonce, [n], auxHash)[4..20];
            switch (answer.Name)
            {
                case "dh_gen_ok":
                    if (!Same(answer.Bytes("new_nonce_hash1"), NonceHash(1)))
                    {
                        throw Insecure();
                    }

                    var salt = BinaryPrimitives.ReadInt64LittleEndian(TelegramCrypto.Xor(newNonce.AsSpan(0, 8), serverNonce.AsSpan(0, 8)));
                    return new TelegramAuthKeyResult(authKey, salt, timeOffset);
                case "dh_gen_retry":
                    if (!Same(answer.Bytes("new_nonce_hash2"), NonceHash(2)))
                    {
                        throw Insecure();
                    }

                    retryId = BinaryPrimitives.ReadInt64LittleEndian(auxHash);
                    break;
                default:
                    throw Insecure();
            }
        }

        throw Insecure();
    }

    private static bool Same(byte[]? a, byte[] b) => a is not null && a.AsSpan().SequenceEqual(b);
}

// MARK: - Encrypted session

/// <summary>
/// One MTProto session over one connection to one data center — port of the macOS
/// <c>TelegramSession</c> actor: encrypts requests, matches answers to them, acknowledges what
/// the server sends and copes with the service messages (new salt, clock skew, containers, gzip).
/// </summary>
internal sealed class TelegramSession
{
    private readonly ITelegramTransport _transport;
    private readonly byte[] _authKey;
    private readonly byte[] _authKeyId;
    private readonly long _sessionId = TelegramCrypto.RandomInt64();
    private readonly Lock _gate = new();
    private readonly Dictionary<Guid, Request> _requests = [];
    private readonly Dictionary<long, Guid> _messageToRequest = [];
    private readonly List<long> _pendingAcks = [];
    private readonly CancellationTokenSource _closing = new();
    private long _serverSalt;
    private long _timeOffset;
    private int _seqNo;
    private long _lastMessageId;
    private Task? _receiveTask;

    public TelegramSession(int dcId, ITelegramTransport transport, byte[] authKey, long serverSalt, long timeOffset)
    {
        DcId = dcId;
        _transport = transport;
        _authKey = authKey;
        _authKeyId = TelegramCrypto.Sha1(authKey)[12..20];
        _serverSalt = serverSalt;
        _timeOffset = timeOffset;
    }

    public int DcId { get; }

    public bool IsClosed { get; private set; }

    /// <summary>Set once the first request (wrapped in initConnection) has gone out.</summary>
    public bool IsInitialized { get; set; }

    private sealed record Request(byte[] Body, TaskCompletionSource<byte[]> Completion);

    public void Start()
    {
        lock (_gate)
        {
            _receiveTask ??= Task.Run(ReceiveLoopAsync);
        }
    }

    /// <summary>Sends a serialized request and returns the serialized <c>result</c> of its rpc_result, or throws the server's rpc_error.</summary>
    public async Task<byte[]> InvokeAsync(byte[] body, TimeSpan? timeout = null, CancellationToken cancellationToken = default)
    {
        var token = Guid.NewGuid();
        var completion = new TaskCompletionSource<byte[]>(TaskCreationOptions.RunContinuationsAsynchronously);
        lock (_gate)
        {
            if (IsClosed)
            {
                throw new TelegramException(TelegramErrorKind.ConnectionClosed);
            }

            _requests[token] = new Request(body, completion);
            _messageToRequest[SendEncrypted(body, contentRelated: true)] = token;
        }

        try
        {
            return await completion.Task.WaitAsync(timeout ?? TimeSpan.FromSeconds(60), cancellationToken).ConfigureAwait(false);
        }
        catch (TimeoutException)
        {
            Forget(token);
            throw new TelegramException(TelegramErrorKind.Timeout);
        }
        catch (OperationCanceledException)
        {
            Forget(token);
            throw;
        }
    }

    public void Close()
    {
        lock (_gate)
        {
            if (IsClosed)
            {
                return;
            }

            IsClosed = true;
        }

        _closing.Cancel();
        _transport.Close();
        FailAll(new TelegramException(TelegramErrorKind.ConnectionClosed));
    }

    // MARK: Sending

    public static long MakeMessageId(long timeOffset)
    {
        var nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() + timeOffset * 1000;
        var seconds = nowMs / 1000;
        var fraction = (long)(nowMs % 1000 / 1000.0 * 4_294_967_296) & ~3L;
        return seconds << 32 | fraction;
    }

    private long NextMessageId()
    {
        var id = MakeMessageId(_timeOffset);
        if (id <= _lastMessageId)
        {
            id = _lastMessageId + 4;
        }

        _lastMessageId = id;
        return id;
    }

    private int NextSeqNo(bool contentRelated)
    {
        if (contentRelated)
        {
            return _seqNo++ * 2 + 1;
        }

        return _seqNo * 2;
    }

    /// <summary>Called with <see cref="_gate"/> held.</summary>
    private long SendEncrypted(byte[] body, bool contentRelated)
    {
        var messageId = NextMessageId();
        var w = new TLWriter();
        w.Int64(_serverSalt);
        w.Int64(_sessionId);
        w.Int64(messageId);
        w.Int32(NextSeqNo(contentRelated));
        w.Int32(body.Length);
        w.Raw(body);
        var unpadded = w.Length;
        var padding = 12 + (16 - (unpadded + 12) % 16) % 16;
        var plaintext = TelegramCrypto.Concat(w.ToArray(), TelegramCrypto.RandomBytes(padding));
        var msgKey = TelegramCrypto.MessageKey(_authKey, plaintext, 0);
        var (key, iv) = TelegramCrypto.MessageKeys(_authKey, msgKey, 0);
        _transport.Send(TelegramCrypto.Concat(_authKeyId, msgKey, TelegramCrypto.IgeEncrypt(plaintext, key, iv)));
        return messageId;
    }

    private void Resend(long oldMessageId)
    {
        if (!_messageToRequest.Remove(oldMessageId, out var token) || !_requests.TryGetValue(token, out var request))
        {
            return;
        }

        _messageToRequest[SendEncrypted(request.Body, contentRelated: true)] = token;
    }

    private void Forget(Guid token)
    {
        lock (_gate)
        {
            _requests.Remove(token);
            foreach (var id in _messageToRequest.Where(pair => pair.Value == token).Select(pair => pair.Key).ToList())
            {
                _messageToRequest.Remove(id);
            }
        }
    }

    private void Complete(long messageId, byte[]? result, Exception? error)
    {
        if (!_messageToRequest.Remove(messageId, out var token) || !_requests.Remove(token, out var request))
        {
            return;
        }

        if (error is not null)
        {
            request.Completion.TrySetException(error);
        }
        else
        {
            request.Completion.TrySetResult(result!);
        }
    }

    private void FailAll(Exception error)
    {
        List<Request> pending;
        lock (_gate)
        {
            pending = [.. _requests.Values];
            _requests.Clear();
            _messageToRequest.Clear();
        }

        foreach (var request in pending)
        {
            request.Completion.TrySetException(error);
        }
    }

    // MARK: Receiving

    private async Task ReceiveLoopAsync()
    {
        while (!IsClosed)
        {
            try
            {
                var packet = await _transport.ReceiveAsync(_closing.Token).ConfigureAwait(false);
                lock (_gate)
                {
                    HandlePacket(packet);
                    FlushAcks();
                }
            }
            catch (Exception e)
            {
                bool wasOpen;
                lock (_gate)
                {
                    wasOpen = !IsClosed;
                    IsClosed = true;
                }

                if (wasOpen)
                {
                    SupportLogger.Shared.Log($"[Telegram] DC{DcId} connection ended: {e.Message}", "telegram");
                    _transport.Close();
                    FailAll(e is OperationCanceledException ? new TelegramException(TelegramErrorKind.ConnectionClosed) : e);
                }

                return;
            }
        }
    }

    private void HandlePacket(byte[] packet)
    {
        if (packet.Length == 4)
        {
            throw new TelegramException(TelegramErrorKind.Transport, code: BinaryPrimitives.ReadInt32LittleEndian(packet));
        }

        if (packet.Length < 24 + 16 || !packet.AsSpan(0, 8).SequenceEqual(_authKeyId))
        {
            throw new TelegramException(TelegramErrorKind.Malformed);
        }

        var msgKey = packet[8..24];
        var (key, iv) = TelegramCrypto.MessageKeys(_authKey, msgKey, 8);
        var plaintext = TelegramCrypto.IgeDecrypt(packet[24..], key, iv);
        if (!TelegramCrypto.MessageKey(_authKey, plaintext, 8).AsSpan().SequenceEqual(msgKey))
        {
            throw new TelegramException(TelegramErrorKind.InsecureParameters);
        }

        var r = new TLReader(plaintext);
        r.Int64(); // salt
        if (r.Int64() != _sessionId)
        {
            return;
        }

        var messageId = r.Int64();
        var seq = r.Int32();
        var length = r.Int32();
        if (length < 0 || length > r.Remaining || r.Remaining - length < 12 || r.Remaining - length > 1024)
        {
            throw new TelegramException(TelegramErrorKind.Malformed);
        }

        HandleMessage(messageId, seq, r.Raw(length));
    }

    private void HandleMessage(long id, int seq, byte[] body)
    {
        if ((seq & 1) == 1)
        {
            _pendingAcks.Add(id);
        }

        var r = new TLReader(body);
        switch (r.UInt32())
        {
            case 0xf35c6d01: // rpc_result
            {
                var requestId = r.Int64();
                var result = r.Raw(r.Remaining);
                if (result.Length >= 4 && BinaryPrimitives.ReadUInt32LittleEndian(result) == TLSchema.GzipPackedId)
                {
                    var g = new TLReader(result);
                    g.UInt32();
                    result = TelegramGzip.Inflate(g.Bytes());
                }

                if (result.Length >= 4 && BinaryPrimitives.ReadUInt32LittleEndian(result) == 0x2144ca19)
                {
                    var e = new TLReader(result);
                    e.UInt32();
                    var code = e.Int32();
                    var message = Encoding.UTF8.GetString(e.Bytes());
                    Complete(requestId, null, TelegramException.Rpc(code, message));
                }
                else
                {
                    Complete(requestId, result, null);
                }

                break;
            }

            case 0x73f1f8dc: // msg_container
            {
                var count = r.Int32();
                for (var i = 0; i < count; i++)
                {
                    var innerId = r.Int64();
                    var innerSeq = r.Int32();
                    var innerLength = r.Int32();
                    HandleMessage(innerId, innerSeq, r.Raw(innerLength));
                }

                break;
            }

            case TLSchema.GzipPackedId:
                HandleMessage(id, 0, TelegramGzip.Inflate(r.Bytes()));
                break;
            case 0x9ec20908: // new_session_created
                r.Int64();
                r.Int64();
                _serverSalt = r.Int64();
                break;
            case 0xedab447b: // bad_server_salt
            {
                var badId = r.Int64();
                r.Int32();
                r.Int32();
                _serverSalt = r.Int64();
                Resend(badId);
                break;
            }

            case 0xa7eff811: // bad_msg_notification
            {
                var badId = r.Int64();
                r.Int32();
                var code = r.Int32();
                switch (code)
                {
                    case 16 or 17:
                        _timeOffset = (id >> 32) - DateTimeOffset.UtcNow.ToUnixTimeSeconds();
                        Resend(badId);
                        break;
                    case 32 or 33:
                        _seqNo = Math.Max(0, _seqNo + (code == 32 ? 16 : -16));
                        Resend(badId);
                        break;
                    default:
                        Complete(badId, null, TelegramException.Rpc(code, $"BAD_MSG_{code}"));
                        break;
                }

                break;
            }

            case 0x347773c5: // pong
                Complete(r.Int64(), body, null);
                break;
            case 0x276d3ec6: // msg_detailed_info
                r.Int64();
                _pendingAcks.Add(r.Int64());
                break;
            case 0x809db6df: // msg_new_detailed_info
                _pendingAcks.Add(r.Int64());
                break;
            default:
                break; // acks, updates and the like
        }
    }

    private void FlushAcks()
    {
        if (_pendingAcks.Count == 0 || IsClosed)
        {
            return;
        }

        var w = new TLWriter();
        w.UInt32(0x62d6b459);
        w.UInt32(TLSchema.VectorId);
        w.Int32(_pendingAcks.Count);
        foreach (var ack in _pendingAcks)
        {
            w.Int64(ack);
        }

        _pendingAcks.Clear();
        SendEncrypted(w.ToArray(), contentRelated: false);
    }
}

// MARK: - Data centers

internal static class TelegramDataCenters
{
    /// <summary>Telegram's published addresses; <c>help.getConfig</c> refreshes them after sign-in.</summary>
    public static readonly IReadOnlyDictionary<int, string> Production = new Dictionary<int, string>
    {
        [1] = "149.154.175.53",
        [2] = "149.154.167.51",
        [3] = "149.154.175.100",
        [4] = "149.154.167.91",
        [5] = "91.108.56.130",
    };

    public static readonly IReadOnlyDictionary<int, string> Test = new Dictionary<int, string>
    {
        [1] = "149.154.175.10",
        [2] = "149.154.167.40",
        [3] = "149.154.175.117",
    };

    public static (string Host, int Port) Address(int dc, bool testMode, IReadOnlyDictionary<int, string>? overrides = null)
    {
        var table = testMode ? Test : Production;
        var host = overrides?.GetValueOrDefault(dc) ?? table.GetValueOrDefault(dc) ?? table[2];
        return (host, 443);
    }
}
