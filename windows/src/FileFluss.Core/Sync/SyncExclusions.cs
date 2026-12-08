// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Text;

namespace FileFluss.Core.Sync;

/// <summary>
/// Names a sync and Compare Folders leave out, on both sides (macOS <c>SyncExclusions</c>): an
/// excluded item is never copied, replaced or deleted, and nothing inside an excluded folder is
/// either. A pattern is matched against the name of each file and folder, at any depth below the
/// folder being synced, ignoring case; <c>*</c> stands for any run of characters and <c>?</c> for
/// one. A name rather than a path, because a sync between a PC, a NAS and a Mac sees the same
/// file under three different roots.
/// </summary>
public sealed class SyncExclusions
{
    /// <summary>
    /// What a new installation starts with: the files Windows and Office leave beside documents.
    /// A Mac's <c>.DS_Store</c> needs no rule: dotfiles never take part in a sync that touches
    /// the local disk.
    /// </summary>
    public static readonly IReadOnlyList<string> DefaultPatterns =
    [
        "Thumbs.db",
        "desktop.ini",
        "~$*",
        "$RECYCLE.BIN",
        "System Volume Information",
    ];

    public static readonly SyncExclusions None = new([]);

    private readonly string[] _folded;

    public SyncExclusions(IEnumerable<string> patterns)
    {
        Patterns = Normalized(patterns);
        _folded = [.. Patterns.Select(Fold)];
    }

    /// <summary>The patterns, trimmed, without blanks or repeats (case ignored), in the order given.</summary>
    public IReadOnlyList<string> Patterns { get; }

    public bool IsEmpty => Patterns.Count == 0;

    /// <summary>Whether a file or folder called <paramref name="name"/> is left out.</summary>
    public bool Excludes(string name)
    {
        if (_folded.Length == 0)
        {
            return false;
        }

        var folded = Fold(name);
        return _folded.Any(pattern => Glob(pattern, folded));
    }

    /// <summary>Whether the item at "Folder/Sub/file.txt" is left out: its own name or a folder's above it matches.</summary>
    public bool ExcludesPath(string relativePath)
        => _folded.Length != 0 && relativePath.Split('/', StringSplitOptions.RemoveEmptyEntries).Any(Excludes);

    /// <summary>The patterns that leave out an item called <paramref name="name"/>.</summary>
    public IReadOnlyList<string> PatternsExcluding(string name)
    {
        var folded = Fold(name);
        return [.. Patterns.Where((_, i) => Glob(_folded[i], folded))];
    }

    /// <summary>Every entry whose path isn't left out.</summary>
    public IReadOnlyList<SyncEntry> Filter(IReadOnlyList<SyncEntry> entries)
        => IsEmpty ? entries : [.. entries.Where(e => !ExcludesPath(e.RelativePath))];

    /// <summary>
    /// The entries that stay, and the paths of the ones that matched by their own name. What's
    /// inside an excluded folder goes with it unreported, as in a scan that never enters it.
    /// </summary>
    public (IReadOnlyList<SyncEntry> Kept, IReadOnlyList<string> ExcludedPaths) Split(IReadOnlyList<SyncEntry> entries)
    {
        if (IsEmpty)
        {
            return (entries, []);
        }

        var kept = new List<SyncEntry>();
        var excluded = new List<string>();
        foreach (var entry in entries)
        {
            var parts = entry.RelativePath.Split('/', StringSplitOptions.RemoveEmptyEntries);
            if (parts.Length == 0 || parts[..^1].Any(Excludes))
            {
                continue;
            }

            if (Excludes(parts[^1]))
            {
                excluded.Add(entry.RelativePath);
            }
            else
            {
                kept.Add(entry);
            }
        }

        return (kept, excluded);
    }

    /// <summary>Trims every pattern and drops blanks, anything with a slash, and repeats that differ only in case.</summary>
    public static IReadOnlyList<string> Normalized(IEnumerable<string> patterns)
    {
        var seen = new HashSet<string>(StringComparer.Ordinal);
        var result = new List<string>();
        foreach (var raw in patterns)
        {
            var pattern = raw.Trim();
            if (pattern.Length == 0 || pattern.Contains('/') || pattern.Contains('\\'))
            {
                continue;
            }

            if (seen.Add(Fold(pattern)))
            {
                result.Add(pattern);
            }
        }

        return result;
    }

    /// <summary>Items excluded on both sides are one item, however each side spells it.</summary>
    public static int DistinctCount(IEnumerable<string> paths) => paths.Select(Fold).Distinct(StringComparer.Ordinal).Count();

    // MARK: - Editing the list (Settings and the context menu)

    /// <summary>What the context menu offers for items with these names.</summary>
    public enum MenuState
    {
        /// <summary>Some aren't excluded yet: adding their names excludes them.</summary>
        CanExclude,

        /// <summary>All are excluded by their exact names, which can be removed.</summary>
        CanInclude,

        /// <summary>All are excluded, some by a wildcard that covers other names too, so the menu can't lift it.</summary>
        ExcludedByPattern,
    }

    public MenuState StateFor(IReadOnlyCollection<string> names)
    {
        if (names.Any(name => !Excludes(name)))
        {
            return MenuState.CanExclude;
        }

        return names.All(name => PatternsExcluding(name).All(pattern => IsExactName(pattern, name)))
            ? MenuState.CanInclude
            : MenuState.ExcludedByPattern;
    }

    /// <summary>The list with every name that isn't excluded yet added as its exact name.</summary>
    public IReadOnlyList<string> Excluding(IEnumerable<string> names)
        => Normalized([.. Patterns, .. names.Where(name => !Excludes(name))]);

    /// <summary>The list without the exact-name patterns that exclude these names.</summary>
    public IReadOnlyList<string> Including(IReadOnlyCollection<string> names)
        => [.. Patterns.Where(pattern => !names.Any(name => IsExactName(pattern, name)))];

    private static bool IsExactName(string pattern, string name)
        => pattern.IndexOfAny(['*', '?']) < 0 && Fold(pattern) == Fold(name);

    // MARK: - Matching

    /// <summary>Case and Unicode form folded away: a Mac's decomposed "Café" is a PC's precomposed one.</summary>
    private static string Fold(string text) => text.Normalize(NormalizationForm.FormC).ToLowerInvariant();

    /// <summary><c>*</c> and <c>?</c> wildcards, everything else literal. Only the last star is ever backtracked to.</summary>
    private static bool Glob(string pattern, string name)
    {
        int p = 0, n = 0, star = -1, resume = 0;
        while (n < name.Length)
        {
            if (p < pattern.Length && (pattern[p] == '?' || pattern[p] == name[n]))
            {
                p++;
                n++;
            }
            else if (p < pattern.Length && pattern[p] == '*')
            {
                star = p++;
                resume = n;
            }
            else if (star >= 0)
            {
                p = star + 1;
                n = ++resume;
            }
            else
            {
                return false;
            }
        }

        while (p < pattern.Length && pattern[p] == '*')
        {
            p++;
        }

        return p == pattern.Length;
    }
}
