// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Globalization;
using System.Text;
using System.Text.Json.Serialization;

namespace FileFluss.Core.Providers.Telegram;

// How FileFluss lays out a Telegram account as folders and files — port of the macOS
// TelegramIndex.
//
// - The top level lists "Saved Messages" and every broadcast channel the account created;
//   each is a folder.
// - Inside one of them, every message with a file is a file. A file FileFluss uploaded
//   carries its path inside that chat as its caption ("/Projects/2026/report.pdf"), which is
//   what makes nested folders possible: renaming or moving inside a chat only edits captions.
// - Files that came from elsewhere (no path caption) sit at the chat's top level under their
//   own file name.
// - An empty folder is kept by a tiny marker file named ".filefluss-folder" whose caption is
//   the folder's path with a trailing slash.

/// <summary>Saved Messages (<see cref="ChannelId"/> null) or a channel.</summary>
public sealed record TelegramChat(long? ChannelId, long AccessHash, string Title)
{
    public static TelegramChat Saved { get; } = new(null, 0, TelegramPaths.SavedMessagesName);

    [JsonIgnore]
    public bool IsSaved => ChannelId is null;

    [JsonIgnore]
    public string Key => ChannelId is { } id ? $"c{id}" : "saved";
}

internal abstract record TelegramFileLocation(long Id, long AccessHash, byte[] FileReference, int DcId);

internal sealed record TelegramDocumentLocation(long Id, long AccessHash, byte[] FileReference, int DcId)
    : TelegramFileLocation(Id, AccessHash, FileReference, DcId);

internal sealed record TelegramPhotoLocation(long Id, long AccessHash, byte[] FileReference, int DcId, string SizeType)
    : TelegramFileLocation(Id, AccessHash, FileReference, DcId);

/// <summary>One message that carries a file.</summary>
/// <param name="FileName">The document's own file name, if it has one.</param>
internal sealed record TelegramMediaFile(
    int MessageId,
    DateTimeOffset Date,
    string Caption,
    string? FileName,
    string MimeType,
    long Size,
    TelegramFileLocation Location,
    bool IsPhoto);

/// <param name="RelativePath">Path inside the chat, "/a/b/name.ext".</param>
internal sealed record TelegramIndexEntry(string RelativePath, TelegramMediaFile File)
{
    public string Name => TelegramPaths.LastComponent(RelativePath);
}

internal static class TelegramPaths
{
    /// <summary>The fixed top-level name for Saved Messages, the same in every language so that paths in sync rules keep working.</summary>
    public const string SavedMessagesName = "Saved Messages";

    public const string FolderMarkerName = ".filefluss-folder";

    /// <summary>Telegram's caption limit for accounts without Premium.</summary>
    public const int CaptionLimit = 1024;

    public static readonly byte[] FolderMarkerContent = Encoding.UTF8.GetBytes("FileFluss folder\n");

    private static readonly Dictionary<string, string> ExtensionByMime = new(StringComparer.OrdinalIgnoreCase)
    {
        ["image/jpeg"] = "jpeg",
        ["image/png"] = "png",
        ["image/gif"] = "gif",
        ["image/webp"] = "webp",
        ["image/heic"] = "heic",
        ["video/mp4"] = "mp4",
        ["video/quicktime"] = "mov",
        ["video/webm"] = "webm",
        ["audio/mpeg"] = "mp3",
        ["audio/mp4"] = "m4a",
        ["audio/ogg"] = "ogg",
        ["audio/x-wav"] = "wav",
        ["audio/wav"] = "wav",
        ["application/pdf"] = "pdf",
        ["application/zip"] = "zip",
        ["text/plain"] = "txt",
        ["application/json"] = "json",
    };

    /// <summary>Splits "/Chat/a/b.txt" into ("Chat", "/a/b.txt"); the root gives null.</summary>
    public static (string Chat, string Relative)? Split(string path)
    {
        var components = path.Split('/', StringSplitOptions.RemoveEmptyEntries);
        if (components.Length == 0)
        {
            return null;
        }

        return (components[0], components.Length == 1 ? "/" : "/" + string.Join('/', components.Skip(1)));
    }

    public static string LastComponent(string path) => path.Split('/', StringSplitOptions.RemoveEmptyEntries).LastOrDefault() ?? string.Empty;

    public static string Parent(string relativePath)
    {
        var components = relativePath.Split('/', StringSplitOptions.RemoveEmptyEntries);
        return components.Length > 1 ? "/" + string.Join('/', components[..^1]) : "/";
    }

    public static string Join(string folder, string name) => folder == "/" ? "/" + name : folder + "/" + name;

    /// <summary>The path inside a chat a caption names, or null when the caption is ordinary text. Folder markers end in "/".</summary>
    public static string? CaptionPath(string caption)
        => caption.StartsWith('/') && caption.Length > 1 && !caption.Contains('\n', StringComparison.Ordinal) && !caption.Contains("//", StringComparison.Ordinal)
            ? caption
            : null;

    /// <summary>The name a file without a path caption is listed under.</summary>
    public static string DefaultName(TelegramMediaFile file)
    {
        if (file.FileName?.Trim() is { Length: > 0 } name)
        {
            return Sanitize(name);
        }

        var extension = file.IsPhoto ? "jpg" : ExtensionByMime.GetValueOrDefault(file.MimeType) ?? "bin";
        var prefix = file.IsPhoto || file.MimeType.StartsWith("image/", StringComparison.Ordinal) ? "photo"
            : file.MimeType.StartsWith("video/", StringComparison.Ordinal) ? "video"
            : file.MimeType.StartsWith("audio/", StringComparison.Ordinal) ? "audio"
            : "file";
        return $"{prefix}_{file.MessageId}.{extension}";
    }

    /// <summary>A name usable as one path component.</summary>
    public static string Sanitize(string name)
    {
        var cleaned = name.Replace("/", "∕", StringComparison.Ordinal).Replace("\n", " ", StringComparison.Ordinal).Trim();
        return cleaned.Length == 0 ? "_" : cleaned;
    }

    /// <summary>"name.ext" → "name (suffix).ext".</summary>
    public static string Disambiguate(string name, string suffix)
    {
        var dot = name.LastIndexOf('.');
        if (dot <= 0 || dot == name.Length - 1)
        {
            return $"{name} ({suffix})";
        }

        return $"{name[..dot]} ({suffix}){name[dot..]}";
    }

    /// <summary>Top-level folder names: Saved Messages first, then channels by title. Titles that clash get the channel's id appended.</summary>
    public static IReadOnlyList<(string Name, TelegramChat Chat)> ChatNames(IEnumerable<TelegramChat> chats)
    {
        var result = new List<(string, TelegramChat)> { (SavedMessagesName, TelegramChat.Saved) };
        var channels = chats.Where(c => !c.IsSaved).ToList();
        var counts = channels.GroupBy(c => Sanitize(c.Title).ToLowerInvariant()).ToDictionary(g => g.Key, g => g.Count());
        var named = new List<(string Name, TelegramChat Chat)>();
        foreach (var chat in channels)
        {
            var name = Sanitize(chat.Title);
            var lower = name.ToLowerInvariant();
            if (counts[lower] > 1 || lower == SavedMessagesName.ToLowerInvariant())
            {
                name = $"{name} ({chat.ChannelId})";
            }

            named.Add((name, chat));
        }

        named.Sort((a, b) => string.Compare(a.Name, b.Name, CultureInfo.CurrentCulture, CompareOptions.IgnoreCase | CompareOptions.NumericOrdering));
        result.AddRange(named);
        return result;
    }
}

/// <summary>The folders and files of one chat, built from its file messages.</summary>
internal sealed class TelegramChatIndex
{
    private readonly Dictionary<string, TelegramIndexEntry> _files = new(StringComparer.Ordinal);
    private readonly HashSet<string> _folders = new(StringComparer.Ordinal) { "/" };
    private readonly Dictionary<string, List<int>> _markers = new(StringComparer.Ordinal);
    private readonly Dictionary<string, DateTimeOffset> _folderDates = new(StringComparer.Ordinal);

    /// <summary>
    /// Each folder's direct children, sorted, built on the first listing: the index is cached
    /// per chat and listed folder by folder, and scanning every file and folder for each
    /// listing made a walk of a big chat quadratic. The index doesn't change once built.
    /// </summary>
    private readonly Lazy<Dictionary<string, (List<string> Folders, List<TelegramIndexEntry> Files)>> _children;

    public TelegramChatIndex(IEnumerable<TelegramMediaFile> messages)
    {
        _children = new Lazy<Dictionary<string, (List<string> Folders, List<TelegramIndexEntry> Files)>>(BuildChildren);

        var byPath = new Dictionary<string, List<TelegramMediaFile>>(StringComparer.Ordinal);
        void Add(string path, TelegramMediaFile file)
        {
            if (!byPath.TryGetValue(path, out var list))
            {
                byPath[path] = list = [];
            }

            list.Add(file);
        }

        foreach (var file in messages)
        {
            if (TelegramPaths.CaptionPath(file.Caption) is { } path)
            {
                if (path.EndsWith('/'))
                {
                    if (file.FileName == TelegramPaths.FolderMarkerName)
                    {
                        var folder = path[..^1];
                        if (!_markers.TryGetValue(folder, out var ids))
                        {
                            _markers[folder] = ids = [];
                        }

                        ids.Add(file.MessageId);
                        AddFolder(folder, file.Date);
                        continue;
                    }

                    Add("/" + TelegramPaths.DefaultName(file), file);
                    continue;
                }

                Add(path, file);
            }
            else
            {
                Add("/" + TelegramPaths.DefaultName(file), file);
            }
        }

        foreach (var (path, group) in byPath)
        {
            var sorted = group.OrderByDescending(f => f.MessageId).ToList();
            for (var i = 0; i < sorted.Count; i++)
            {
                var file = sorted[i];
                var finalPath = i == 0
                    ? path
                    : TelegramPaths.Join(TelegramPaths.Parent(path), TelegramPaths.Disambiguate(TelegramPaths.LastComponent(path), file.MessageId.ToString(CultureInfo.InvariantCulture)));
                _files[finalPath] = new TelegramIndexEntry(finalPath, file);
                AddFolder(TelegramPaths.Parent(finalPath), file.Date);
            }
        }

        // A file and a folder of the same name: the folder wins the plain name.
        foreach (var path in _files.Keys.Where(_folders.Contains).ToList())
        {
            var entry = _files[path];
            _files.Remove(path);
            var renamed = TelegramPaths.Join(TelegramPaths.Parent(path), TelegramPaths.Disambiguate(entry.Name, entry.File.MessageId.ToString(CultureInfo.InvariantCulture)));
            _files[renamed] = new TelegramIndexEntry(renamed, entry.File);
        }
    }

    public IReadOnlyDictionary<string, TelegramIndexEntry> Files => _files;

    /// <summary>Folder paths without a trailing slash; "/" is the chat itself.</summary>
    public IReadOnlySet<string> Folders => _folders;

    /// <summary>Newest message date under each folder, for the folders' dates.</summary>
    public IReadOnlyDictionary<string, DateTimeOffset> FolderDates => _folderDates;

    private void AddFolder(string folder, DateTimeOffset date)
    {
        var current = folder;
        while (true)
        {
            _folders.Add(current);
            if (!_folderDates.TryGetValue(current, out var existing) || existing < date)
            {
                _folderDates[current] = date;
            }

            if (current == "/")
            {
                break;
            }

            current = TelegramPaths.Parent(current);
        }
    }

    /// <summary>The direct children of a folder: subfolder names and files.</summary>
    public (IReadOnlyList<string> Folders, IReadOnlyList<TelegramIndexEntry> Files) Children(string folder)
        => _children.Value.TryGetValue(folder, out var children) ? ([.. children.Folders], [.. children.Files]) : ([], []);

    private Dictionary<string, (List<string> Folders, List<TelegramIndexEntry> Files)> BuildChildren()
    {
        var children = new Dictionary<string, (List<string> Folders, List<TelegramIndexEntry> Files)>(StringComparer.Ordinal);
        (List<string> Folders, List<TelegramIndexEntry> Files) Of(string parent)
        {
            if (!children.TryGetValue(parent, out var lists))
            {
                children[parent] = lists = ([], []);
            }

            return lists;
        }

        foreach (var folder in _folders.Where(f => f != "/"))
        {
            Of(TelegramPaths.Parent(folder)).Folders.Add(TelegramPaths.LastComponent(folder));
        }

        foreach (var entry in _files.Values)
        {
            Of(TelegramPaths.Parent(entry.RelativePath)).Files.Add(entry);
        }

        foreach (var (folders, files) in children.Values)
        {
            folders.Sort(StringComparer.Ordinal);
            files.Sort((a, b) => string.CompareOrdinal(a.RelativePath, b.RelativePath));
        }

        return children;
    }

    /// <summary>Everything inside a folder, at any depth.</summary>
    public IReadOnlyList<TelegramIndexEntry> EntriesUnder(string folder)
    {
        if (folder == "/")
        {
            return [.. _files.Values];
        }

        var prefix = folder + "/";
        return [.. _files.Values.Where(e => e.RelativePath.StartsWith(prefix, StringComparison.Ordinal))];
    }

    /// <summary>Marker messages inside a folder (its own and its subfolders').</summary>
    public IReadOnlyList<(string Folder, int Id)> MarkerIdsUnder(string folder)
        => [.. _markers
            .Where(pair => folder == "/" || pair.Key == folder || pair.Key.StartsWith(folder + "/", StringComparison.Ordinal))
            .SelectMany(pair => pair.Value.Select(id => (pair.Key, id)))];
}
