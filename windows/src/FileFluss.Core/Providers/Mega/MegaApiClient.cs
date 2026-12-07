// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Net;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using FileFluss.Core.Diagnostics;
using FileFluss.Core.IO;
using FileFluss.Core.Models;
using FileFluss.Core.Net;

namespace FileFluss.Core.Providers.Mega;

/// <summary>
/// MEGA's JSON command API (<c>POST https://g.api.mega.co.nz/cs</c>, a batch of commands per
/// request) plus the account's decrypted node tree. MEGA addresses everything by handle and
/// stores names encrypted, so the whole tree is fetched once (<c>a: f</c>), decrypted with the
/// master key and cached; paths resolve against that cache.
/// </summary>
internal sealed class MegaApiClient
{
    internal const string ApiUrl = "https://g.api.mega.co.nz/cs";

    private static readonly TimeSpan FetchTimeout = TimeSpan.FromMinutes(5);

    private readonly HttpClient _http;
    private readonly byte[] _masterKey;
    private readonly Lock _gate = new();
    private readonly SemaphoreSlim _fetchGate = new(1, 1);

    // Guarded by _gate. Handle → node, and handle → decrypted node key (8 words for files —
    // [k0^n0, k1^n1, k2^m0, k3^m1, n0, n1, m0, m1] — or 4 words for folders).
    private Dictionary<string, MegaNode> _nodes = new(StringComparer.Ordinal);
    private Dictionary<string, uint[]> _nodeKeys = new(StringComparer.Ordinal);
    private string? _rootHandle;

    // Guarded by _gate. Parent handle → its children, in the order _nodes enumerates them, so a
    // path is resolved one dictionary lookup per component instead of a scan of every node per
    // component (a full-account walk was folders × nodes comparisons, all under the lock).
    // Built on first use and dropped by every change to _nodes.
    private Dictionary<string, List<MegaNode>>? _children;
    private static readonly List<MegaNode> NoChildren = [];

    // When the tree was last fetched (guarded by _gate). It used to be fetched once per session
    // and never again, so whatever changed on the web or a phone stayed invisible until the app
    // restarted, and a sync planned — and deleted — from that stale picture.
    private DateTimeOffset? _fetchedAt;

    // Bumped by every command that changes the tree. A fetch that overlaps one may predate it,
    // and is repeated rather than allowed to roll the change back in the cache.
    private long _mutationGeneration;

    /// <summary>
    /// How old the tree may be before a listing or an operation fetches it again: long enough
    /// that one sync run's walk through every folder, or a quick series of clicks, reuses one
    /// fetch; short enough that a change made elsewhere is seen almost at once. Tests change it.
    /// </summary>
    internal TimeSpan NodeTreeMaxAge { get; set; } = TimeSpan.FromSeconds(10);

    public MegaApiClient(HttpClient http, MegaCredentials credentials)
    {
        _http = http;
        Credentials = credentials;
        _masterKey = MegaCrypto.ToBytes(credentials.MasterKey);
    }

    public MegaCredentials Credentials { get; }

    /// <summary>Back-off unit between EAGAIN (-3) retries; tests shorten it.</summary>
    internal TimeSpan RetryDelayUnit { get; set; } = TimeSpan.FromMilliseconds(500);

    // MARK: - Authentication

    /// <summary>
    /// Pre-login (<c>us0</c>) tells the account version and salt; v2 derives the password key
    /// and user handle with PBKDF2, v1 with <c>prepare_key</c> + <c>stringhash</c>. The login
    /// (<c>us</c>) returns the encrypted master key and either an RSA-encrypted session id
    /// (<c>csid</c> + <c>privk</c>) or a temporary one (<c>tsid</c>).
    /// </summary>
    public static async Task<MegaCredentials> LoginAsync(
        HttpClient http,
        string email,
        string password,
        string? mfaCode,
        Action<string?>? status,
        CancellationToken cancellationToken)
    {
        var preLogin = await RequestAsync(http, null, Batch(new JsonObject { ["a"] = "us0", ["user"] = email }), status, cancellationToken).ConfigureAwait(false);
        var info = First(preLogin);
        if (info.ValueKind != JsonValueKind.Object || info.GetInt64("v") is not { } version)
        {
            throw CloudProviderException.InvalidResponse();
        }

        byte[] passwordKey;
        string userHandle;
        if (version == 2)
        {
            var salt = MegaCrypto.Base64UrlDecode(info.GetString("s")) ?? throw CloudProviderException.InvalidResponse();
            var derived = await Task.Run(() => MegaCrypto.DeriveV2(password, salt), cancellationToken).ConfigureAwait(false);
            passwordKey = derived[..16];
            userHandle = MegaCrypto.Base64UrlEncode(derived.AsSpan(16, 16));
        }
        else
        {
            passwordKey = await Task.Run(() => MegaCrypto.PrepareKeyV1(password), cancellationToken).ConfigureAwait(false);
            userHandle = MegaCrypto.StringHash(email, passwordKey);
        }

        var login = new JsonObject { ["a"] = "us", ["user"] = email, ["uh"] = userHandle };
        if (version == 2)
        {
            login["sek"] = null; // no session encryption key
        }

        if (!string.IsNullOrEmpty(mfaCode))
        {
            // The 6-digit TOTP goes in "mfa"; without it a 2FA account answers -26 (EMFAREQUIRED).
            login["mfa"] = mfaCode;
        }

        JsonElement loginResult;
        try
        {
            loginResult = await RequestAsync(http, null, Batch(login), status, cancellationToken).ConfigureAwait(false);
        }
        catch (CloudProviderException e) when (e.Kind == CloudErrorKind.NotFound)
        {
            // ENOENT (-9) from `us` means the email/password pair didn't match; "Item not
            // found" (what macOS showed) would be meaningless in the sign-in form.
            throw CloudProviderException.InvalidCredentials();
        }

        var data = First(loginResult);
        if (data.ValueKind != JsonValueKind.Object)
        {
            throw CloudProviderException.InvalidResponse();
        }

        var encryptedMasterKey = MegaCrypto.Base64UrlDecode(data.GetString("k"));
        if (encryptedMasterKey is not { Length: >= 16 })
        {
            throw CloudProviderException.InvalidResponse();
        }

        var masterKey = MegaCrypto.DecryptEcb(passwordKey, encryptedMasterKey.AsSpan(0, 16));

        string sessionId;
        if (data.GetString("tsid") is { } tsid && MegaCrypto.Base64UrlDecode(tsid) is { Length: >= 32 } tsidBytes)
        {
            // Temporary session: the first 16 bytes encrypted with the master key must equal the
            // last 16 (the web client's check; the Swift port decrypted instead and rejected
            // every tsid).
            var check = MegaCrypto.EncryptEcb(masterKey, tsidBytes.AsSpan(0, 16));
            if (!check.AsSpan().SequenceEqual(tsidBytes.AsSpan(tsidBytes.Length - 16)))
            {
                throw CloudProviderException.InvalidCredentials();
            }

            sessionId = tsid;
        }
        else if (data.GetString("csid") is { } csid && data.GetString("privk") is { } privk)
        {
            // RSA session: decrypt the private key (p, q, d, u as MPIs) with the master key,
            // then the session id with the private key. The id is its first 43 bytes.
            var privateKeyData = MegaCrypto.Base64UrlDecode(privk) ?? throw CloudProviderException.InvalidResponse();
            var privateKey = MegaCrypto.ReadMpiSequence(MegaCrypto.DecryptEcb(masterKey, privateKeyData), 4);
            var csidData = MegaCrypto.Base64UrlDecode(csid) ?? throw CloudProviderException.InvalidResponse();
            var encryptedSid = MegaCrypto.ReadMpi(csidData, out _) ?? [];
            var sid = MegaCrypto.RsaDecrypt(encryptedSid, privateKey);
            sessionId = MegaCrypto.Base64UrlEncode(sid.AsSpan(0, Math.Min(43, sid.Length)));
        }
        else
        {
            throw CloudProviderException.InvalidResponse();
        }

        SupportLogger.Shared.Log($"[Mega] Successfully authenticated as {email}", "Mega");
        return new MegaCredentials(sessionId, MegaCrypto.ToWords(masterKey), email);
    }

    // MARK: - Node tree

    public async Task FetchNodesAsync(CancellationToken cancellationToken)
    {
        // A fetch that overlapped a change of our own may not contain it; taking it would roll
        // the change back in the cache (and make an idempotent create create a second folder).
        JsonElement result;
        for (var attempt = 1; ; attempt++)
        {
            var generation = Interlocked.Read(ref _mutationGeneration);
            result = await CallAsync(new JsonObject { ["a"] = "f", ["c"] = 1 }, cancellationToken, FetchTimeout).ConfigureAwait(false);
            if (generation == Interlocked.Read(ref _mutationGeneration) || attempt >= 3)
            {
                break;
            }
        }

        var payload = First(result);
        if (payload.ValueKind != JsonValueKind.Object || !payload.TryGetProperty("f", out var files) || files.ValueKind != JsonValueKind.Array)
        {
            throw CloudProviderException.InvalidResponse();
        }

        var nodes = new Dictionary<string, MegaNode>(StringComparer.Ordinal);
        var keys = new Dictionary<string, uint[]>(StringComparer.Ordinal);
        string? root = null;
        var undecryptable = 0;
        using var masterAes = MegaCrypto.CreateAes(_masterKey);

        // The account's own handle (the owner of its Cloud Drive root) picks the right part of a
        // node key; the share keys open nodes others put into folders this account shares.
        var ownHandle = files.EnumerateArray().FirstOrDefault(n => n.GetInt64("t") == 2).GetString("u");
        var shareKeys = ShareKeys(masterAes, payload, files);

        foreach (var nodeData in files.EnumerateArray())
        {
            if (nodeData.GetString("h") is not { } handle || nodeData.GetInt64("t") is not { } typeValue)
            {
                continue;
            }

            var type = (int)typeValue;
            string name;
            string? attributeJson = null;
            switch (type)
            {
                case 2:
                    name = "Cloud Drive";
                    root = handle;
                    break;
                case 3:
                    name = "Inbox";
                    break;
                case 4:
                    name = "Trash";
                    break;
                default:
                    var decrypted = nodeData.GetString("a") is { } attributes && nodeData.GetString("k") is { } keyField
                        ? DecryptNodeAttributes(masterAes, attributes, keyField, ownHandle, shareKeys)
                        : null;
                    if (decrypted is null)
                    {
                        // No key this account holds opens the node. It used to be listed as
                        // "Unknown" — siblings then collided under one name — and downloaded as
                        // garbage. Left out instead (and with it anything inside it).
                        undecryptable++;
                        continue;
                    }

                    name = decrypted.Value.Name;
                    attributeJson = decrypted.Value.Json;
                    keys[handle] = decrypted.Value.Key;
                    break;
            }

            nodes[handle] = new MegaNode(
                handle,
                nodeData.GetString("p") ?? string.Empty,
                name,
                type,
                nodeData.GetInt64("s") ?? 0,
                nodeData.GetDouble("ts") ?? 0,
                attributeJson);
        }

        lock (_gate)
        {
            _nodes = nodes;
            _children = null;
            _nodeKeys = keys;
            _rootHandle = root;
            _fetchedAt = DateTimeOffset.UtcNow;
        }

        SupportLogger.Shared.Log($"[Mega] Loaded {nodes.Count} nodes", "Mega");
        if (undecryptable > 0)
        {
            SupportLogger.Shared.Log($"[Mega] {undecryptable} node(s) have no key this account can open; left out", "Mega", LogLevel.Notice);
        }
    }

    /// <summary>
    /// Share keys by share handle: those of folders this account shares (<c>ok</c>, wrapped with
    /// the master key) and of incoming shares wrapped the same way (<c>sk</c> of 16 bytes;
    /// RSA-wrapped ones can't be opened without the private key, which isn't kept).
    /// </summary>
    private static Dictionary<string, byte[]> ShareKeys(Aes masterAes, JsonElement payload, JsonElement files)
    {
        var keys = new Dictionary<string, byte[]>(StringComparer.Ordinal);
        void Add(string? handle, string? wrapped)
        {
            if (handle is not null && MegaCrypto.Base64UrlDecode(wrapped) is { Length: 16 } data)
            {
                keys[handle] = masterAes.DecryptEcb(data, PaddingMode.None);
            }
        }

        if (payload.TryGetProperty("ok", out var shares) && shares.ValueKind == JsonValueKind.Array)
        {
            foreach (var share in shares.EnumerateArray())
            {
                Add(share.GetString("h"), share.GetString("k"));
            }
        }

        foreach (var node in files.EnumerateArray())
        {
            Add(node.GetString("h"), node.GetString("sk"));
        }

        return keys;
    }

    public async Task<IReadOnlyList<CloudFileItem>> ListFolderAsync(string path, CancellationToken cancellationToken)
    {
        await EnsureNodesAsync(cancellationToken).ConfigureAwait(false);
        lock (_gate)
        {
            var parent = ResolveHandleLocked(path);
            return ChildrenLocked(parent)
                .Where(n => n.Type <= 1)
                .Select(n => n.ToItem(ChildPath(path, n.Name)))
                .OrderBy(i => i.IsDirectory ? 0 : 1)
                .ThenBy(i => i.Name, StringComparer.CurrentCultureIgnoreCase)
                .ToList();
        }
    }

    public async Task<CloudFileItem> StatAsync(string path, CancellationToken cancellationToken)
    {
        await EnsureNodesAsync(cancellationToken).ConfigureAwait(false);
        lock (_gate)
        {
            var handle = ResolveHandleLocked(path);
            return _nodes.TryGetValue(handle, out var node) ? node.ToItem(path) : throw CloudProviderException.NotFound(path);
        }
    }

    public async Task<long> FolderSizeAsync(string path, CancellationToken cancellationToken)
    {
        await EnsureNodesAsync(cancellationToken).ConfigureAwait(false);
        lock (_gate)
        {
            long total = 0;
            var pending = new Stack<string>();
            pending.Push(ResolveHandleLocked(path));
            while (pending.Count > 0)
            {
                foreach (var node in ChildrenLocked(pending.Pop()))
                {
                    if (node.Type == 1)
                    {
                        pending.Push(node.Handle);
                    }
                    else
                    {
                        total += node.Size;
                    }
                }
            }

            return total;
        }
    }

    /// <summary>Case-insensitive name search over the cached tree, below <paramref name="path"/> or the whole drive.</summary>
    public async Task<IReadOnlyList<CloudFileItem>> SearchAsync(string query, string? path, CancellationToken cancellationToken)
    {
        await EnsureNodesAsync(cancellationToken).ConfigureAwait(false);
        lock (_gate)
        {
            string? searchRoot = null;
            if (path is not null && !CloudPath.IsRoot(path))
            {
                try
                {
                    searchRoot = ResolveHandleLocked(path);
                }
                catch (CloudProviderException)
                {
                    searchRoot = null;
                }
            }

            // Only results inside Cloud Drive: Inbox and Trash entries have no path a panel
            // can open (macOS returned them with "/Trash/…" paths that then failed to resolve).
            searchRoot ??= _rootHandle;
            return _nodes.Values
                .Where(n => n.Type <= 1 && n.Name.Contains(query, StringComparison.CurrentCultureIgnoreCase))
                .Where(n => searchRoot is null || IsDescendantLocked(n.Handle, searchRoot))
                .Select(n => n.ToItem(BuildPathLocked(n.Handle)))
                .ToList();
        }
    }

    // MARK: - Transfers

    public async Task DownloadAsync(string remotePath, string localPath, ByteProgress? onBytes, CancellationToken cancellationToken)
    {
        await EnsureNodesAsync(cancellationToken).ConfigureAwait(false);
        string handle;
        bool hasKey;
        lock (_gate)
        {
            handle = ResolveHandleLocked(remotePath);
            if (!_nodes.TryGetValue(handle, out var node) || !node.IsFile)
            {
                throw CloudProviderException.NotFound(remotePath);
            }

            hasKey = _nodeKeys.ContainsKey(handle);
        }

        if (!hasKey)
        {
            SupportLogger.Shared.Log("[Mega] Key missing for a file, re-fetching node tree", "Mega");
            await RefetchNodesAsync(cancellationToken).ConfigureAwait(false);
        }

        var result = await CallAsync(new JsonObject { ["a"] = "g", ["g"] = 1, ["n"] = handle }, cancellationToken).ConfigureAwait(false);
        var url = First(result).GetString("g") ?? throw CloudProviderException.InvalidResponse();

        uint[]? key;
        lock (_gate)
        {
            _nodeKeys.TryGetValue(handle, out key);
        }

        // macOS wrote the still-encrypted bytes when the key was missing; a file that looks
        // complete but is ciphertext is worse than an error.
        if (key is not { Length: >= 8 })
        {
            throw CloudProviderException.InvalidResponse();
        }

        var contentKey = MegaCrypto.AttributeKey(key);
        var counter = new byte[16];
        MegaCrypto.ToBytes([key[4], key[5]]).CopyTo(counter, 0);
        var storedMac = MegaCrypto.ToBytes([key[6], key[7]]);

        using var request = new HttpRequestMessage(HttpMethod.Get, ForceHttps(url));
        using var response = await _http.SendTransferAsync(request, cancellationToken).ConfigureAwait(false);
        CloudHttp.ThrowForStatus(response, remotePath);

        var cipher = await response.Content.ReadAsStreamAsync(cancellationToken).ConfigureAwait(false);

        // Files uploaded by FileFluss for macOS carry an all-zero MAC (it never computed one),
        // so only a real MAC is checked.
        var verify = storedMac.Any(b => b != 0) ? storedMac : null;
        using var plain = new HttpResponseMessage(HttpStatusCode.OK)
        {
            Content = new StreamContent(new MegaDecryptingStream(cipher, contentKey, counter, verify), HttpTransfer.BufferSize),
        };
        await HttpTransfer.SaveToFileAsync(plain, localPath, onBytes, cancellationToken).ConfigureAwait(false);
    }

    /// <summary>
    /// Encrypts with a fresh random key and nonce (AES-CTR) while computing MEGA's file MAC, and
    /// posts the ciphertext chunk by chunk to <c>{uploadUrl}/{offset}</c> (the last chunk's
    /// answer is the completion handle); then creates the node with the key, nonce and
    /// meta-MAC folded into its 8-word key.
    /// <para>macOS read the whole file into memory, posted it in one request and left the MAC
    /// zero — which MEGA accepts, but its own apps then flag the file as corrupt.</para>
    /// </summary>
    public async Task UploadAsync(string localPath, string folderPath, string fileName, ByteProgress? onBytes, CancellationToken cancellationToken)
    {
        await EnsureNodesAsync(cancellationToken).ConfigureAwait(false);
        var parentHandle = ResolveHandle(folderPath);
        var fileSize = new FileInfo(localPath).Length;

        var uploadResult = await CallAsync(new JsonObject { ["a"] = "u", ["s"] = fileSize }, cancellationToken).ConfigureAwait(false);
        var uploadUrl = ForceHttps(First(uploadResult).GetString("p") ?? throw CloudProviderException.InvalidResponse());

        var contentKey = RandomNumberGenerator.GetBytes(16);
        var nonce = RandomNumberGenerator.GetBytes(8);
        var counter = new byte[16];
        nonce.CopyTo(counter, 0);

        string? completionHandle = null;
        byte[] metaMac;
        using (var ctr = new MegaAesCtr(contentKey, counter))
        using (var mac = new MegaMac(contentKey, nonce))
        await using (var file = HttpTransfer.OpenForUpload(localPath))
        {
            if (fileSize == 0)
            {
                completionHandle = await PostChunkAsync(uploadUrl, 0, ReadOnlyMemory<byte>.Empty, cancellationToken).ConfigureAwait(false);
            }

            var buffer = new byte[MegaMac.ChunkSize(8)];
            foreach (var (offset, length) in MegaMac.Chunks(fileSize))
            {
                await file.ReadExactlyAsync(buffer.AsMemory(0, length), cancellationToken).ConfigureAwait(false);
                mac.Update(buffer.AsSpan(0, length));
                ctr.Transform(buffer.AsSpan(0, length));
                var answer = await PostChunkAsync(uploadUrl, offset, buffer.AsMemory(0, length), cancellationToken).ConfigureAwait(false);
                if (answer.Length > 0)
                {
                    completionHandle = answer;
                }

                onBytes?.Invoke(length);
            }

            metaMac = mac.FinishMetaMac();
        }

        if (string.IsNullOrEmpty(completionHandle))
        {
            throw CloudProviderException.InvalidResponse();
        }

        var nodeKey = MegaCrypto.ComposeFileKey(contentKey, nonce, metaMac);
        var put = await CallAsync(
            new JsonObject
            {
                ["a"] = "p",
                ["t"] = parentHandle,
                ["n"] = new JsonArray(new JsonObject
                {
                    ["h"] = completionHandle,
                    ["t"] = 0,
                    ["a"] = MegaCrypto.EncryptAttributes(fileName, contentKey),
                    ["k"] = MegaCrypto.Base64UrlEncode(MegaCrypto.EncryptEcb(_masterKey, MegaCrypto.ToBytes(nodeKey))),
                }),
            },
            cancellationToken).ConfigureAwait(false);

        var newHandles = CacheCreatedNodes(put, fileName, fileSize, nodeKey);

        // MEGA's `a: p` always creates a new node even when a sibling has the same name, so a
        // "replace" would leave two files (and a delete would remove only one). Once the new
        // node is committed, remove older files with the same parent and name.
        List<string> stale;
        lock (_gate)
        {
            stale = ChildrenLocked(parentHandle)
                .Where(n => !newHandles.Contains(n.Handle) && n.Name == fileName && n.IsFile)
                .Select(n => n.Handle)
                .ToList();
        }

        foreach (var handle in stale)
        {
            try
            {
                await CallAsync(new JsonObject { ["a"] = "d", ["n"] = handle }, cancellationToken).ConfigureAwait(false);
            }
            catch (CloudProviderException)
            {
                // Best effort, as on macOS: the new file is in place either way.
            }

            lock (_gate)
            {
                _nodes.Remove(handle);
                _children = null;
                _nodeKeys.Remove(handle);
            }
        }
    }

    // MARK: - Mutations

    public async Task DeleteAsync(string path, CancellationToken cancellationToken)
    {
        await EnsureNodesAsync(cancellationToken).ConfigureAwait(false);
        var handle = ResolveHandle(path);
        await CallAsync(new JsonObject { ["a"] = "d", ["n"] = handle }, cancellationToken).ConfigureAwait(false);
        lock (_gate)
        {
            _nodes.Remove(handle);
            _children = null;
            _nodeKeys.Remove(handle);
        }
    }

    public async Task CreateFolderAsync(string path, CancellationToken cancellationToken)
    {
        await EnsureNodesAsync(cancellationToken).ConfigureAwait(false);

        // Idempotent: MEGA allows duplicate folder names, so a naive create produces many
        // siblings with the same name.
        if (TryResolveHandle(path) is not null)
        {
            return;
        }

        var folderName = CloudPath.Name(path);
        var parentHandle = ResolveHandle(CloudPath.Parent(path));
        var folderKey = RandomNumberGenerator.GetBytes(16);
        var result = await CallAsync(
            new JsonObject
            {
                ["a"] = "p",
                ["t"] = parentHandle,
                ["n"] = new JsonArray(new JsonObject
                {
                    ["h"] = "xxxxxxxx",
                    ["t"] = 1,
                    ["a"] = MegaCrypto.EncryptAttributes(folderName, folderKey),
                    ["k"] = MegaCrypto.Base64UrlEncode(MegaCrypto.EncryptEcb(_masterKey, folderKey)),
                }),
            },
            cancellationToken).ConfigureAwait(false);

        // The folder key is cached too (macOS didn't, so renaming a folder it had just created
        // encrypted the new name with the master key).
        CacheCreatedNodes(result, folderName, 0, MegaCrypto.ToWords(folderKey));
    }

    public async Task RenameAsync(string path, string newName, CancellationToken cancellationToken)
    {
        await EnsureNodesAsync(cancellationToken).ConfigureAwait(false);
        var handle = ResolveHandle(path);
        var key = NodeKey(handle);
        if (key is null)
        {
            await RefetchNodesAsync(cancellationToken).ConfigureAwait(false);
            key = NodeKey(handle) ?? throw CloudProviderException.InvalidResponse();
        }

        // All the attributes, not just the name: the block is replaced whole, and one holding
        // only the name would take the item's label, favourite mark and the rest away with
        // the old name.
        string? current;
        lock (_gate)
        {
            current = _nodes.TryGetValue(handle, out var existing) ? existing.Attributes : null;
        }

        var json = MegaAttributes.Json(current, newName);

        // The attribute command takes the new attributes as "at" (macOS sent "attr").
        var attributes = MegaCrypto.EncryptAttributeJson(json, MegaCrypto.AttributeKey(key));
        await CallAsync(new JsonObject { ["a"] = "a", ["n"] = handle, ["at"] = attributes }, cancellationToken).ConfigureAwait(false);

        lock (_gate)
        {
            if (_nodes.TryGetValue(handle, out var node))
            {
                _nodes[handle] = node with { Name = newName, Attributes = json };
                _children = null;
            }
        }
    }

    // MARK: - Labels

    /// <summary>
    /// MEGA's colour labels of the items in one folder, by item path. Read from the nodes
    /// already in memory: a label is part of an item's attributes, which were decrypted for
    /// its name.
    /// </summary>
    public async Task<Dictionary<string, int>> LabelsAsync(string path, CancellationToken cancellationToken)
    {
        await EnsureNodesAsync(cancellationToken).ConfigureAwait(false);
        var parent = ResolveHandle(path);
        var labels = new Dictionary<string, int>(StringComparer.Ordinal);
        lock (_gate)
        {
            foreach (var node in ChildrenLocked(parent))
            {
                if (node.Type > 1)
                {
                    continue;
                }

                var label = MegaAttributes.Label(node.Attributes);
                if (label != 0)
                {
                    labels[CloudPath.Combine(path, node.Name)] = label;
                }
            }
        }

        return labels;
    }

    /// <summary>Sets an item's colour label (1…7), or takes it off (0).</summary>
    public async Task SetLabelAsync(string path, int label, CancellationToken cancellationToken)
    {
        await EnsureNodesAsync(cancellationToken).ConfigureAwait(false);
        var handle = ResolveHandle(path);
        var key = NodeKey(handle);
        if (key is null)
        {
            await RefetchNodesAsync(cancellationToken).ConfigureAwait(false);
            key = NodeKey(handle) ?? throw CloudProviderException.InvalidResponse();
        }

        MegaNode? node;
        lock (_gate)
        {
            _nodes.TryGetValue(handle, out node);
        }

        // Without the item's own attributes there is nothing safe to write: the block would
        // have to be made up, name included.
        if (node?.Attributes is not { } current)
        {
            throw CloudProviderException.InvalidResponse();
        }

        if (MegaAttributes.Label(current) == label)
        {
            return;
        }

        var json = MegaAttributes.Json(current, node.Name, label);
        var attributes = MegaCrypto.EncryptAttributeJson(json, MegaCrypto.AttributeKey(key));
        await CallAsync(new JsonObject { ["a"] = "a", ["n"] = handle, ["at"] = attributes }, cancellationToken).ConfigureAwait(false);

        lock (_gate)
        {
            if (_nodes.TryGetValue(handle, out var latest))
            {
                _nodes[handle] = latest with { Attributes = json };
                _children = null;
            }
        }
    }

    /// <summary>
    /// The <c>uq</c> command: <c>cstrg</c> is the storage used, <c>mstrg</c> the plan's maximum.
    /// A missing or zero maximum surfaces as used-only.
    /// </summary>
    public async Task<CloudStorageQuota?> StorageQuotaAsync(CancellationToken cancellationToken)
    {
        var result = await CallAsync(new JsonObject { ["a"] = "uq", ["strg"] = 1, ["v"] = 1 }, cancellationToken).ConfigureAwait(false);
        var first = First(result);
        if (first.ValueKind != JsonValueKind.Object)
        {
            return null;
        }

        var total = first.GetInt64("mstrg");
        return new CloudStorageQuota(first.GetInt64("cstrg") ?? 0, total is > 0 ? total : null);
    }

    // MARK: - HTTP

    /// <summary>One command, retried on EAGAIN (-3) with a growing back-off — MEGA sends it as a bare integer when overloaded.</summary>
    private async Task<JsonElement> CallAsync(JsonObject command, CancellationToken cancellationToken, TimeSpan? timeout = null)
    {
        var body = Batch(command);

        // Put, delete, move, attribute writes: anything that changes the tree.
        if (command["a"]?.GetValue<string>() is "p" or "d" or "m" or "a")
        {
            Interlocked.Increment(ref _mutationGeneration);
        }

        for (var attempt = 0; ; attempt++)
        {
            try
            {
                return await RequestAsync(_http, Credentials.SessionId, body, null, cancellationToken, timeout).ConfigureAwait(false);
            }
            catch (CloudProviderException e) when (e.Kind == CloudErrorKind.ServerError && e.StatusCode == -3 && attempt < 4)
            {
                await Task.Delay(RetryDelayUnit * (attempt + 1), cancellationToken).ConfigureAwait(false);
            }
        }
    }

    internal static async Task<JsonElement> RequestAsync(
        HttpClient http,
        string? sessionId,
        string body,
        Action<string?>? status,
        CancellationToken cancellationToken,
        TimeSpan? timeout = null)
    {
        var sequence = Random.Shared.NextInt64(0, 0x1_0000_0000);
        var url = $"{ApiUrl}?id={sequence}" + (sessionId is null ? string.Empty : "&sid=" + Uri.EscapeDataString(sessionId));

        using var request = BuildRequest(url, body, null);
        using var response = await http.SendApiAsync(request, cancellationToken, timeout).ConfigureAwait(false);
        if ((int)response.StatusCode == 402)
        {
            // Anti-abuse proof-of-work: solve the X-Hashcash challenge and send the request again.
            var challenge = response.Headers.TryGetValues("X-Hashcash", out var values) ? values.FirstOrDefault() : null;
            if (challenge is null)
            {
                throw CloudProviderException.InvalidResponse();
            }

            SupportLogger.Shared.Log("[Mega] Solving hashcash challenge…", "Mega");
            status?.Invoke(Localization.L("Solving security challenge — may take a moment…"));
            var solution = await Task.Run(() => MegaCrypto.SolveHashcash(challenge, cancellationToken), cancellationToken).ConfigureAwait(false);
            SupportLogger.Shared.Log("[Mega] Hashcash solved", "Mega");

            using var retryRequest = BuildRequest(url, body, solution);
            using var retry = await http.SendApiAsync(retryRequest, cancellationToken, timeout).ConfigureAwait(false);
            if (!retry.IsSuccessStatusCode)
            {
                throw CloudProviderException.InvalidResponse();
            }

            return Parse(await retry.Content.ReadAsByteArrayAsync(cancellationToken).ConfigureAwait(false));
        }

        if (!response.IsSuccessStatusCode)
        {
            throw CloudProviderException.ServerError((int)response.StatusCode);
        }

        return Parse(await response.Content.ReadAsByteArrayAsync(cancellationToken).ConfigureAwait(false));
    }

    /// <summary>
    /// The response is an array with one result per command — or, on a transient overload, a
    /// bare negative integer for the whole batch. A negative first result is that command's error.
    /// </summary>
    internal static JsonElement Parse(byte[] data)
    {
        JsonElement root;
        try
        {
            using var document = JsonDocument.Parse(data);
            root = document.RootElement.Clone();
        }
        catch (JsonException)
        {
            throw CloudProviderException.InvalidResponse();
        }

        if (root.ValueKind == JsonValueKind.Number)
        {
            throw MapError(root.TryGetInt32(out var code) ? code : 0);
        }

        if (root.ValueKind != JsonValueKind.Array)
        {
            throw CloudProviderException.InvalidResponse();
        }

        if (root.GetArrayLength() > 0 && root[0].ValueKind == JsonValueKind.Number && root[0].TryGetInt32(out var first) && first < 0)
        {
            throw MapError(first);
        }

        return root;
    }

    internal static CloudProviderException MapError(int code) => code switch
    {
        -2 => CloudProviderException.InvalidCredentials(),
        -4 => CloudProviderException.QuotaExceeded(),
        -6 => CloudProviderException.RateLimited(),
        -9 => CloudProviderException.NotFound("Object not found"),
        -11 => CloudProviderException.Unauthorized(),
        -14 => CloudProviderException.NotFound("Temporary not available"),

        // ESID: the session expired or was revoked. macOS reported a generic server error;
        // Unauthorized gives the panel its "sign in again" banner.
        -15 => CloudProviderException.Unauthorized(),
        -16 => CloudProviderException.RateLimited(),
        -17 => CloudProviderException.QuotaExceeded(), // over quota
        -26 => CloudProviderException.TwoFactorRequired(), // EMFAREQUIRED — 2FA code missing or wrong
        _ => CloudProviderException.ServerError(code),
    };

    private static HttpRequestMessage BuildRequest(string url, string body, string? hashcash)
    {
        var request = new HttpRequestMessage(HttpMethod.Post, url)
        {
            Content = new StringContent(body, Encoding.UTF8, "application/json"),
        };
        if (hashcash is not null)
        {
            request.Headers.TryAddWithoutValidation("X-Hashcash", hashcash);
        }

        return request;
    }

    private static string Batch(JsonObject command) => new JsonArray(command).ToJsonString();

    private static JsonElement First(JsonElement result)
        => result.ValueKind == JsonValueKind.Array && result.GetArrayLength() > 0 ? result[0] : default;

    /// <summary>MEGA may hand out http:// transfer URLs; the content is encrypted either way, but stay on TLS as macOS does.</summary>
    private static string ForceHttps(string url)
        => url.StartsWith("http://", StringComparison.OrdinalIgnoreCase) ? "https://" + url[7..] : url;

    /// <summary>
    /// Posts one encrypted chunk. The answer is empty for intermediate chunks, the completion
    /// handle for the last, or a negative error code. Chunks are idempotent per offset, so
    /// transient failures are retried.
    /// </summary>
    private async Task<string> PostChunkAsync(string uploadUrl, long offset, ReadOnlyMemory<byte> data, CancellationToken cancellationToken)
    {
        for (var attempt = 0; ; attempt++)
        {
            var retry = attempt < 2;
            try
            {
                using var request = new HttpRequestMessage(HttpMethod.Post, $"{uploadUrl}/{offset}")
                {
                    Content = new ReadOnlyMemoryContent(data),
                };
                request.Content.Headers.ContentType = new MediaTypeHeaderValue("application/octet-stream");
                using var response = await _http.SendTransferAsync(request, cancellationToken).ConfigureAwait(false);
                var text = (await response.Content.ReadAsStringAsync(cancellationToken).ConfigureAwait(false)).Trim();
                if (!response.IsSuccessStatusCode)
                {
                    var status = (int)response.StatusCode;
                    if (retry && status is 500 or 502 or 503 or 504)
                    {
                        await Task.Delay(RetryDelayUnit * (attempt + 1), cancellationToken).ConfigureAwait(false);
                        continue;
                    }

                    throw CloudHttp.StatusError(response.StatusCode);
                }

                if (long.TryParse(text, out var code) && code < 0)
                {
                    if (retry && code == -3)
                    {
                        await Task.Delay(RetryDelayUnit * (attempt + 1), cancellationToken).ConfigureAwait(false);
                        continue;
                    }

                    throw MapError((int)code);
                }

                return text;
            }
            catch (CloudProviderException e) when (retry && e.Kind == CloudErrorKind.NetworkError)
            {
                await Task.Delay(RetryDelayUnit * (attempt + 1), cancellationToken).ConfigureAwait(false);
            }
        }
    }

    // MARK: - Cache

    /// <summary>Fetches the node tree unless the one in memory is younger than <see cref="NodeTreeMaxAge"/>.</summary>
    private async Task EnsureNodesAsync(CancellationToken cancellationToken)
    {
        if (HasFreshNodes)
        {
            return;
        }

        await _fetchGate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            // Whoever waited behind a fetch uses its result.
            if (!HasFreshNodes)
            {
                await FetchNodesAsync(cancellationToken).ConfigureAwait(false);
            }
        }
        finally
        {
            _fetchGate.Release();
        }
    }

    private async Task RefetchNodesAsync(CancellationToken cancellationToken)
    {
        await _fetchGate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            await FetchNodesAsync(cancellationToken).ConfigureAwait(false);
        }
        finally
        {
            _fetchGate.Release();
        }
    }

    private bool HasFreshNodes
    {
        get
        {
            lock (_gate)
            {
                return _nodes.Count > 0 && _fetchedAt is { } fetchedAt && DateTimeOffset.UtcNow - fetchedAt < NodeTreeMaxAge;
            }
        }
    }

    private uint[]? NodeKey(string handle)
    {
        lock (_gate)
        {
            return _nodeKeys.TryGetValue(handle, out var key) ? key : null;
        }
    }

    private HashSet<string> CacheCreatedNodes(JsonElement result, string name, long size, uint[] key)
    {
        var handles = new HashSet<string>(StringComparer.Ordinal);
        var payload = First(result);
        if (payload.ValueKind != JsonValueKind.Object || !payload.TryGetProperty("f", out var created) || created.ValueKind != JsonValueKind.Array)
        {
            return handles;
        }

        var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000.0;
        lock (_gate)
        {
            foreach (var nodeData in created.EnumerateArray())
            {
                if (nodeData.GetString("h") is not { } handle || nodeData.GetInt64("t") is not { } type)
                {
                    continue;
                }

                _nodes[handle] = new MegaNode(handle, nodeData.GetString("p") ?? string.Empty, name, (int)type, size, now, MegaAttributes.Json(null, name));
                _children = null;
                _nodeKeys[handle] = key;
                handles.Add(handle);
            }
        }

        return handles;
    }

    private string ResolveHandle(string path)
    {
        lock (_gate)
        {
            return ResolveHandleLocked(path);
        }
    }

    private string? TryResolveHandle(string path)
    {
        try
        {
            return ResolveHandle(path);
        }
        catch (CloudProviderException e) when (e.Kind == CloudErrorKind.NotFound)
        {
            return null;
        }
    }

    private string ResolveHandleLocked(string path)
    {
        var current = _rootHandle ?? throw CloudProviderException.NotFound("Root folder not found");
        foreach (var component in CloudPath.Components(path))
        {
            var child = ChildrenLocked(current).FirstOrDefault(n => n.Name == component)
                ?? throw CloudProviderException.NotFound(path);
            current = child.Handle;
        }

        return current;
    }

    /// <summary>A folder's children (call under <c>_gate</c>), in the order a scan of every node used to find them.</summary>
    private List<MegaNode> ChildrenLocked(string parent)
    {
        if (_children is null)
        {
            _children = new Dictionary<string, List<MegaNode>>(StringComparer.Ordinal);
            ChildrenIndexBuilds++;
            foreach (var node in _nodes.Values)
            {
                if (!_children.TryGetValue(node.ParentHandle, out var siblings))
                {
                    siblings = [];
                    _children[node.ParentHandle] = siblings;
                }

                siblings.Add(node);
            }
        }

        return _children.TryGetValue(parent, out var children) ? children : NoChildren;
    }

    /// <summary>How often the children index was built (for tests).</summary>
    internal int ChildrenIndexBuilds { get; private set; }

    private bool IsDescendantLocked(string handle, string ancestor)
    {
        var current = handle;
        var steps = 0;
        while (_nodes.TryGetValue(current, out var node) && steps++ < 10_000)
        {
            if (node.ParentHandle == ancestor)
            {
                return true;
            }

            if (node.ParentHandle.Length == 0)
            {
                return false;
            }

            current = node.ParentHandle;
        }

        return false;
    }

    private string BuildPathLocked(string handle)
    {
        var components = new List<string>();
        var current = handle;
        while (_nodes.TryGetValue(current, out var node) && components.Count < 10_000)
        {
            if (node.Handle == _rootHandle)
            {
                break;
            }

            components.Insert(0, node.Name);
            current = node.ParentHandle;
        }

        return "/" + string.Join('/', components);
    }

    private static string ChildPath(string directory, string name) => directory == "/" ? "/" + name : directory + "/" + name;

    /// <summary>
    /// Decrypts a node's key with the master key (4 words for a folder, 8 for a file), caches it
    /// and decrypts the name with it. Null when the key or the attributes don't fit.
    /// </summary>
    /// <summary>
    /// A node's name, attributes and key. A node key reads <c>owner:key</c> or, for a node in a
    /// shared folder, <c>id:key/id:key…</c> — one part per party able to open it, each wrapped with
    /// that party's key. The part for this account (its own handle, master key) is tried first,
    /// then parts for shares it holds the key of, then any other part with the master key. Taking
    /// the first part blindly decrypted shared nodes with the wrong key. A key only counts once
    /// the attributes it opens begin with "MEGA"; before that it isn't returned, so a wrong key
    /// can't be cached and used for a download.
    /// </summary>
    internal static (string Name, string Json, uint[] Key)? DecryptNodeAttributes(
        Aes masterAes,
        string attributes,
        string keyField,
        string? ownHandle,
        IReadOnlyDictionary<string, byte[]> shareKeys)
    {
        var parts = new List<(string Id, byte[] Key)>();
        foreach (var part in keyField.Split('/'))
        {
            var colon = part.IndexOf(':', StringComparison.Ordinal);
            if (colon > 0 && MegaCrypto.Base64UrlDecode(part[(colon + 1)..]) is { } data)
            {
                parts.Add((part[..colon], data));
            }
        }

        var candidates = new List<(byte[] Wrapped, byte[]? With)>();
        candidates.AddRange(parts.Where(p => p.Id == ownHandle).Select(p => (p.Key, (byte[]?)null)));
        candidates.AddRange(parts.Where(p => shareKeys.ContainsKey(p.Id)).Select(p => (p.Key, (byte[]?)shareKeys[p.Id])));
        candidates.AddRange(parts.Where(p => p.Id != ownHandle).Select(p => (p.Key, (byte[]?)null)));

        foreach (var (wrapped, with) in candidates)
        {
            if (Unwrap(wrapped, with) is not { } nodeKey)
            {
                continue;
            }

            if (MegaCrypto.DecryptAttributes(attributes, MegaCrypto.AttributeKey(nodeKey)) is { } decrypted)
            {
                return (decrypted.Name, decrypted.Json, nodeKey);
            }
        }

        return null;

        uint[]? Unwrap(byte[] wrapped, byte[]? shareKey)
        {
            var length = wrapped.Length / 4 >= 8 ? 32 : wrapped.Length / 4 == 4 ? 16 : 0;
            if (length == 0)
            {
                return null;
            }

            if (shareKey is null)
            {
                return MegaCrypto.ToWords(masterAes.DecryptEcb(wrapped.AsSpan(0, length), PaddingMode.None));
            }

            using var aes = MegaCrypto.CreateAes(shareKey);
            return MegaCrypto.ToWords(aes.DecryptEcb(wrapped.AsSpan(0, length), PaddingMode.None));
        }
    }
}

/// <summary>
/// Decrypts a MEGA download as it streams (AES-CTR) and, when the node carries a real MAC,
/// checks it at the end: a mismatch throws from the final read, so
/// <see cref="HttpTransfer.SaveToFileAsync"/> discards the staged file instead of keeping a
/// corrupted one.
/// </summary>
internal sealed class MegaDecryptingStream : Stream
{
    private readonly Stream _inner;
    private readonly MegaAesCtr _ctr;
    private readonly MegaMac? _mac;
    private readonly byte[]? _expectedMac;
    private bool _finished;

    public MegaDecryptingStream(Stream inner, ReadOnlySpan<byte> contentKey, ReadOnlySpan<byte> counter, byte[]? expectedMetaMac)
    {
        _inner = inner;
        _ctr = new MegaAesCtr(contentKey, counter);
        _expectedMac = expectedMetaMac;
        _mac = expectedMetaMac is null ? null : new MegaMac(contentKey, counter[..8]);
    }

    public override bool CanRead => true;

    public override bool CanSeek => false;

    public override bool CanWrite => false;

    public override long Length => throw new NotSupportedException();

    public override long Position
    {
        get => throw new NotSupportedException();
        set => throw new NotSupportedException();
    }

    public override int Read(byte[] buffer, int offset, int count) => Read(buffer.AsSpan(offset, count));

    public override int Read(Span<byte> buffer)
    {
        var read = _inner.Read(buffer);
        return Process(buffer[..read]);
    }

    public override async ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default)
    {
        var read = await _inner.ReadAsync(buffer, cancellationToken).ConfigureAwait(false);
        return Process(buffer.Span[..read]);
    }

    public override Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken)
        => ReadAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();

    public override void Flush()
    {
    }

    public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();

    public override void SetLength(long value) => throw new NotSupportedException();

    public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();

    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            _inner.Dispose();
            _ctr.Dispose();
            _mac?.Dispose();
        }

        base.Dispose(disposing);
    }

    private int Process(Span<byte> chunk)
    {
        if (chunk.Length > 0)
        {
            _ctr.Transform(chunk);
            _mac?.Update(chunk);
            return chunk.Length;
        }

        if (!_finished && _mac is not null && _expectedMac is not null)
        {
            _finished = true;
            if (!_mac.FinishMetaMac().AsSpan().SequenceEqual(_expectedMac))
            {
                SupportLogger.Shared.Log("[Mega] Downloaded file failed the MAC check", "Mega", LogLevel.Error);
                throw CloudProviderException.CommandFailed(Localization.L("The downloaded file is corrupted: its MEGA integrity check (MAC) does not match."));
            }
        }

        return 0;
    }
}
