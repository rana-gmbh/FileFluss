// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Collections.Concurrent;
using System.IO;
using FileFluss.Core.IO;
using FileFluss.Core.Models;
using FileFluss.Core.Providers;
using FileFluss.Core.Security;

namespace FileFluss.Core.Tests.Support;

/// <summary>
/// A cloud account held in memory, for engine tests. Paths are POSIX. Server-side move/copy
/// can be switched off to exercise the byte-copy fallback, and individual paths can be made
/// to fail.
/// </summary>
public sealed class MemoryCloudProvider : CloudProvider
{
    private readonly ConcurrentDictionary<string, Node> _nodes;
    private readonly bool _caseSensitive;

    /// <param name="caseSensitive">False stands in for a store that folds case (Windows shares, OneDrive): "/A.txt" finds "/a.txt".</param>
    public MemoryCloudProvider(CloudProviderType type = CloudProviderType.WebDav, bool caseSensitive = true)
        : base(Guid.NewGuid(), new MemoryCredentialStore())
    {
        ProviderType = type;
        _caseSensitive = caseSensitive;
        _nodes = new ConcurrentDictionary<string, Node>(caseSensitive ? StringComparer.Ordinal : StringComparer.OrdinalIgnoreCase);
        _nodes["/"] = new Node(true, [], DateTimeOffset.Now);
    }

    private sealed record Node(bool IsDirectory, byte[] Content, DateTimeOffset Modified);

    public override CloudProviderType ProviderType { get; }

    public override bool IsCaseSensitive => _caseSensitive;

    protected override string CredentialKeyPrefix => "memory";

    public override bool IsAuthenticated => true;

    public override ConnectSpec ConnectSpec => new();

    public bool SupportsServerSide { get; set; } = true;

    /// <summary>Set to stand in for a service with labels of its own (MEGA, kDrive).</summary>
    public Services.NativeTagSupport NativeSupport { get; set; } = Services.NativeTagSupport.None;

    /// <summary>The "service's own" labels, by item path.</summary>
    public Dictionary<string, IReadOnlyList<FileTag>> Labels { get; } = new(StringComparer.Ordinal);

    public override Services.NativeTagSupport NativeTagSupport => NativeSupport;

    public override Task<IReadOnlyDictionary<string, IReadOnlyList<FileTag>>> NativeTagsAsync(string folderPath, CancellationToken cancellationToken = default)
    {
        var folder = CloudPath.Normalize(folderPath);
        IReadOnlyDictionary<string, IReadOnlyList<FileTag>> found = Labels
            .Where(pair => CloudPath.Parent(pair.Key) == folder)
            .ToDictionary(pair => pair.Key, pair => pair.Value, StringComparer.Ordinal);
        return Task.FromResult(found);
    }

    public override Task SetNativeTagsAsync(string path, IReadOnlyList<FileTag> tags, CancellationToken cancellationToken = default)
    {
        if (tags.Count == 0)
        {
            Labels.Remove(CloudPath.Normalize(path));
        }
        else
        {
            Labels[CloudPath.Normalize(path)] = tags;
        }

        return Task.CompletedTask;
    }

    public int ServerSideCalls { get; private set; }

    public HashSet<string> FailingUploads { get; } = new(StringComparer.Ordinal);

    /// <summary>Folders whose listing fails as an unreadable folder's would (no permission).</summary>
    public HashSet<string> UnlistableFolders { get; } = new(StringComparer.Ordinal);

    /// <summary>Names whose upload "succeeds" but stores only half the bytes — a server that lost the tail.</summary>
    public HashSet<string> TruncatingUploads { get; } = new(StringComparer.Ordinal);

    /// <summary>False to stand in for a store that files uploads elsewhere (WordPress).</summary>
    public bool VerifiableArrivals { get; set; } = true;

    public override bool CanVerifyArrivals => VerifiableArrivals;

    /// <summary>Runs before each upload with the target path (to throw, or to change the world mid-transfer).</summary>
    public Action<string>? OnUpload { get; set; }

    /// <summary>Remote paths whose download fails with a server error.</summary>
    public HashSet<string> FailingDownloads { get; } = new(StringComparer.Ordinal);

    /// <summary>Runs before each download, e.g. to hold one back until something else happened.</summary>
    public Func<string, CancellationToken, Task>? BeforeDownload { get; set; }

    /// <summary>Runs before each upload with the target path, e.g. to hold uploads back and count them.</summary>
    public Func<string, CancellationToken, Task>? BeforeUpload { get; set; }

    /// <summary>Runs before each listing with the folder's path, e.g. to make listings slow.</summary>
    public Func<string, CancellationToken, Task>? BeforeList { get; set; }

    /// <summary>Calls in the order they happen: "down:", "downloaded:", "up:", "mkdir:" plus the path.</summary>
    public Action<string>? Log { get; set; }

    /// <summary>Set to give the account a sharing API; it builds the link for a path.</summary>
    public Func<string, CloudShareLink>? ShareLinkFactory { get; set; }

    public override ShareLinkCapabilities ShareLinkCapabilities
        => ShareLinkFactory is null ? ShareLinkCapabilities.Unsupported : new ShareLinkCapabilities { CanCreate = true };

    public override Task<CloudShareLink> CreateShareLinkAsync(string path, ShareLinkOptions options, CancellationToken cancellationToken = default)
        => ShareLinkFactory is { } factory && Exists(path)
            ? Task.FromResult(factory(CloudPath.Normalize(path)))
            : throw CloudProviderException.NotImplemented();

    public override Task<ConnectResult> ConnectAsync(ConnectValues values, IConnectPrompt prompt, CancellationToken cancellationToken = default)
        => Task.FromResult(new ConnectResult("memory"));

    // MARK: - Test helpers

    public void AddFile(string path, string content, DateTimeOffset? modified = null)
    {
        EnsureParents(path);
        _nodes[CloudPath.Normalize(path)] = new Node(false, System.Text.Encoding.UTF8.GetBytes(content), modified ?? DateTimeOffset.Now);
    }

    public void AddFolder(string path)
    {
        EnsureParents(path);
        _nodes[CloudPath.Normalize(path)] = new Node(true, [], DateTimeOffset.Now);
    }

    public void AddBytes(string path, byte[] content)
    {
        EnsureParents(path);
        _nodes[CloudPath.Normalize(path)] = new Node(false, content, DateTimeOffset.Now);
    }

    public byte[] ReadBytes(string path) => _nodes[CloudPath.Normalize(path)].Content;

    public bool Exists(string path) => _nodes.ContainsKey(CloudPath.Normalize(path));

    public string Read(string path) => System.Text.Encoding.UTF8.GetString(_nodes[CloudPath.Normalize(path)].Content);

    public DateTimeOffset ModifiedAt(string path) => _nodes[CloudPath.Normalize(path)].Modified;

    public IReadOnlyCollection<string> AllPaths => _nodes.Keys.Order().ToList();

    private void EnsureParents(string path)
    {
        var parent = CloudPath.Parent(path);
        while (!_nodes.ContainsKey(parent))
        {
            _nodes[parent] = new Node(true, [], DateTimeOffset.Now);
            parent = CloudPath.Parent(parent);
        }
    }

    /// <summary>Sizes the listings claim for these paths instead of the content's, to stand in for big files cheaply.</summary>
    public ConcurrentDictionary<string, long> ListedSizes { get; } = new(StringComparer.Ordinal);

    private CloudFileItem ToItem(string path, Node node)
        => new(path, CloudPath.Name(path), path, node.IsDirectory, ListedSizes.TryGetValue(path, out var size) ? size : node.Content.Length, node.Modified);

    // MARK: - Contract

    public override async Task<IReadOnlyList<CloudFileItem>> ListDirectoryAsync(string path, CancellationToken cancellationToken = default)
    {
        if (BeforeList is { } beforeList)
        {
            await beforeList(path, cancellationToken);
        }

        return List(path);
    }

    private IReadOnlyList<CloudFileItem> List(string path)
    {
        var normalized = CloudPath.Normalize(path);
        if (!_nodes.TryGetValue(normalized, out var node) || !node.IsDirectory)
        {
            throw CloudProviderException.NotFound(path);
        }

        if (UnlistableFolders.Contains(normalized))
        {
            throw CloudProviderException.CommandFailed($"You don't have permission to open \"{CloudPath.Name(normalized)}\".");
        }

        IReadOnlyList<CloudFileItem> children = _nodes
            .Where(kv => kv.Key != "/" && CloudPath.Parent(kv.Key) == normalized)
            .Select(kv => ToItem(kv.Key, kv.Value))
            .ToList();
        return children;
    }

    public override async Task DownloadFileAsync(string remotePath, string localPath, ByteProgress? onBytes = null, CancellationToken cancellationToken = default)
    {
        if (BeforeDownload is { } before)
        {
            await before(remotePath, cancellationToken);
        }

        Log?.Invoke("down:" + remotePath);
        if (!_nodes.TryGetValue(CloudPath.Normalize(remotePath), out var node) || node.IsDirectory)
        {
            throw CloudProviderException.NotFound(remotePath);
        }

        if (FailingDownloads.Contains(CloudPath.Normalize(remotePath)))
        {
            throw CloudProviderException.ServerError(503);
        }

        await File.WriteAllBytesAsync(localPath, node.Content, cancellationToken);
        onBytes?.Invoke(node.Content.Length);
        Log?.Invoke("downloaded:" + remotePath);
    }

    public override async Task UploadFileAsync(string localPath, string remotePath, ByteProgress? onBytes = null, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (BeforeUpload is { } before)
        {
            await before(remotePath, cancellationToken);
        }

        if (FailingUploads.Contains(CloudPath.Name(remotePath)))
        {
            throw CloudProviderException.ServerError(500);
        }

        OnUpload?.Invoke(remotePath);
        Log?.Invoke("up:" + remotePath);
        var bytes = await File.ReadAllBytesAsync(localPath, cancellationToken);
        if (TruncatingUploads.Contains(CloudPath.Name(remotePath)))
        {
            bytes = bytes[..(bytes.Length / 2)];
        }

        EnsureParents(remotePath);
        _nodes[CloudPath.Normalize(remotePath)] = new Node(false, bytes, DateTimeOffset.Now);
        onBytes?.Invoke(bytes.Length);
    }

    public override Task DeleteItemAsync(string path, CancellationToken cancellationToken = default)
    {
        var normalized = CloudPath.Normalize(path);
        if (!_nodes.ContainsKey(normalized))
        {
            throw CloudProviderException.NotFound(path);
        }

        foreach (var key in _nodes.Keys.Where(k => CloudPath.IsWithin(k, normalized)).ToList())
        {
            _nodes.TryRemove(key, out _);
        }

        return Task.CompletedTask;
    }

    public override Task CreateDirectoryAsync(string path, CancellationToken cancellationToken = default)
    {
        Log?.Invoke("mkdir:" + path);
        AddFolder(path);
        return Task.CompletedTask;
    }

    public override Task RenameItemAsync(string path, string newName, CancellationToken cancellationToken = default)
        => MoveTree(path, CloudPath.Combine(CloudPath.Parent(path), newName), copy: false);

    public override Task MoveItemAsync(string path, string newPath, CancellationToken cancellationToken = default)
    {
        if (!SupportsServerSide)
        {
            throw CloudProviderException.NotImplemented();
        }

        ServerSideCalls++;
        return MoveTree(path, newPath, copy: false);
    }

    public override Task CopyItemAsync(string path, string newPath, CancellationToken cancellationToken = default)
    {
        if (!SupportsServerSide)
        {
            throw CloudProviderException.NotImplemented();
        }

        ServerSideCalls++;
        return MoveTree(path, newPath, copy: true);
    }

    public override Task SetModificationDateAsync(string path, DateTimeOffset date, CancellationToken cancellationToken = default)
    {
        var normalized = CloudPath.Normalize(path);
        _nodes[normalized] = _nodes[normalized] with { Modified = date };
        return Task.CompletedTask;
    }

    public override Task<CloudFileItem> GetFileMetadataAsync(string path, CancellationToken cancellationToken = default)
    {
        var normalized = CloudPath.Normalize(path);
        return _nodes.TryGetValue(normalized, out var node)
            ? Task.FromResult(ToItem(normalized, node))
            : throw CloudProviderException.NotFound(path);
    }

    private Task MoveTree(string from, string to, bool copy)
    {
        var source = CloudPath.Normalize(from);
        var target = CloudPath.Normalize(to);
        if (!_nodes.ContainsKey(source))
        {
            throw CloudProviderException.NotFound(from);
        }

        EnsureParents(target);
        foreach (var key in _nodes.Keys.Where(k => CloudPath.IsWithin(k, source)).OrderBy(k => k.Length).ToList())
        {
            var node = _nodes[key];
            _nodes[target + key[source.Length..]] = node;
            if (!copy)
            {
                _nodes.TryRemove(key, out _);
            }
        }

        return Task.CompletedTask;
    }
}
