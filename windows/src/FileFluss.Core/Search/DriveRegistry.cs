// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

namespace FileFluss.Core.Search;

/// <summary>
/// The drives the sidebar's Drives section lists — the model half of macOS <c>DriveMonitor</c>.
/// Combines two sources of truth:
/// <list type="bullet">
/// <item><b>Live state</b>: the volumes mounted now, which the app reports through
/// <see cref="UpdateMounted"/> at launch and on every device change (Core does no Win32).</item>
/// <item><b>Persisted state</b>: drives seen before, kept in the index database, so an
/// indexed drive that is unplugged still appears — offline — and stays browsable and
/// searchable from its index.</item>
/// </list>
/// Thread-safe; <see cref="Changed"/> is raised on the thread that made the change.
/// Persisting happens outside <see cref="_gate"/>: a save waits behind any running index
/// write, and the UI thread's reads (<see cref="Drives"/>, <see cref="IsOnline"/>) must not
/// wait with it.
/// </summary>
public sealed class DriveRegistry
{
    private readonly SearchIndex _index;
    private readonly string? _systemRoot;
    private readonly Lock _gate = new();
    private List<KnownDrive>? _loaded;

    /// <summary>Serializes saves, so a stale snapshot never overwrites a newer one.</summary>
    private readonly Lock _saveGate = new();

    /// <summary>Bumped (under <see cref="_gate"/>) for every snapshot taken for saving.</summary>
    private long _snapshotVersion;

    /// <summary>The newest snapshot written (under <see cref="_saveGate"/>).</summary>
    private long _savedVersion;

    /// <summary>Drive id → its current root, for mounted drives. Absent ⇒ offline.</summary>
    private Dictionary<string, string> _liveRoots = new(StringComparer.Ordinal);

    /// <param name="systemRoot">The Windows volume, excluded from the list; defaults to the running system's.</param>
    /// <remarks>
    /// Cheap: the persisted drives are read on first use, not here — opening the database
    /// (SQLite's first load, the schema check) costs ~80 ms the app's startup shouldn't pay
    /// on the UI thread before the window appears.
    /// </remarks>
    public DriveRegistry(SearchIndex index, string? systemRoot = null)
    {
        _index = index;
        _systemRoot = systemRoot;
    }

    /// <summary>The persisted drives, read on first use. Callers hold <see cref="_gate"/>.</summary>
    private List<KnownDrive> Known
    {
        get
        {
            if (_loaded is null)
            {
                _loaded = _index.LoadKnownDrives().ToList();

                // On a fresh launch nothing is mounted yet as far as we know: drop every entry that
                // was never indexed, so yesterday's one-off stick doesn't linger in today's sidebar.
                if (PruneUnindexedOffline())
                {
                    // First use only, so it is saved under the gate; every later change saves outside it.
                    Persist(Snapshot());
                }
            }

            return _loaded;
        }
    }

    public event EventHandler? Changed;

    /// <summary>Every known drive — mounted ones and indexed offline ones — with <see cref="KnownDrive.IsOnline"/> filled in.</summary>
    public IReadOnlyList<KnownDrive> Drives
    {
        get
        {
            lock (_gate)
            {
                return Known.Select(WithLiveState).ToList();
            }
        }
    }

    public IReadOnlyList<KnownDrive> OnlineDrives => Drives.Where(d => d.IsOnline).ToList();

    /// <summary>Unplugged drives that have an index — what offline search and offline browsing cover.</summary>
    public IReadOnlyList<KnownDrive> OfflineIndexedDrives => Drives.Where(d => !d.IsOnline && d.IsIndexed).ToList();

    public KnownDrive? Find(string driveId)
    {
        lock (_gate)
        {
            var drive = Known.FirstOrDefault(d => d.Id == driveId);
            return drive is null ? null : WithLiveState(drive);
        }
    }

    public bool IsOnline(string driveId)
    {
        lock (_gate)
        {
            return _liveRoots.ContainsKey(driveId);
        }
    }

    /// <summary>The drive's current root (<c>E:\</c>) while it is mounted; null when offline.</summary>
    public string? RootPathFor(string driveId)
    {
        lock (_gate)
        {
            return _liveRoots.GetValueOrDefault(driveId);
        }
    }

    /// <summary>
    /// The full set of mounted volumes, as the app sees them now. Classifies each, merges new
    /// ones into the list (keeping what is known about returning ones), and drops never-indexed
    /// drives that are gone.
    /// </summary>
    public void UpdateMounted(IEnumerable<DriveIdentity> mounted)
    {
        PendingSave snapshot;
        lock (_gate)
        {
            var live = new Dictionary<string, string>(StringComparer.Ordinal);
            foreach (var identity in mounted)
            {
                if (DriveClassifier.Classify(identity, _systemRoot) is not { } kind)
                {
                    continue;
                }

                var id = identity.SourceId;
                live[id] = identity.RootPath;
                var index = Known.FindIndex(d => d.Id == id);
                if (index >= 0)
                {
                    Known[index] = Known[index] with { Label = identity.Label, Kind = kind, LastRootPath = identity.RootPath };
                }
                else
                {
                    Known.Add(new KnownDrive { Id = id, VolumeId = identity.Id, Label = identity.Label, Kind = kind, LastRootPath = identity.RootPath });
                }
            }

            _liveRoots = live;

            // Every transition can leave behind a never-indexed entry whose volume just went.
            PruneUnindexedOffline();
            snapshot = Snapshot();
        }

        Persist(snapshot);
        Changed?.Invoke(this, EventArgs.Empty);
    }

    /// <summary>Inserts or replaces a drive's persisted record.</summary>
    public void Upsert(KnownDrive drive)
    {
        PendingSave snapshot;
        lock (_gate)
        {
            var stored = drive with { IsOnline = false, RootPath = null };
            var index = Known.FindIndex(d => d.Id == drive.Id);
            if (index >= 0)
            {
                Known[index] = stored;
            }
            else
            {
                Known.Add(stored);
            }

            snapshot = Snapshot();
        }

        Persist(snapshot);
        Changed?.Invoke(this, EventArgs.Empty);
    }

    /// <summary>Records a completed index run, with the count the index actually holds.</summary>
    public void RecordIndexed(string driveId, DateTimeOffset when, int totalFiles, long totalBytes)
    {
        PendingSave snapshot;
        lock (_gate)
        {
            var index = Known.FindIndex(d => d.Id == driveId);
            if (index < 0)
            {
                return;
            }

            Known[index] = Known[index] with { LastIndexed = when, TotalFiles = totalFiles, TotalBytes = totalBytes };
            snapshot = Snapshot();
        }

        Persist(snapshot);
        Changed?.Invoke(this, EventArgs.Empty);
    }

    /// <summary>Stops tracking a drive entirely ("Forget Drive"). The caller clears its index if it had one.</summary>
    public void Forget(string driveId)
    {
        PendingSave snapshot;
        lock (_gate)
        {
            if (Known.RemoveAll(d => d.Id == driveId) == 0)
            {
                return;
            }

            snapshot = Snapshot();
        }

        Persist(snapshot);
        Changed?.Invoke(this, EventArgs.Empty);
    }

    /// <summary>
    /// "Remove Offline Index": drops the drive's index; a mounted drive stays listed as
    /// not indexed, an unplugged one is forgotten.
    /// </summary>
    public void RemoveOfflineIndex(string driveId)
    {
        _index.DropSource(driveId);
        PendingSave snapshot;
        lock (_gate)
        {
            var index = Known.FindIndex(d => d.Id == driveId);
            if (index < 0)
            {
                return;
            }

            if (_liveRoots.ContainsKey(driveId))
            {
                Known[index] = Known[index] with { LastIndexed = null, TotalFiles = 0, TotalBytes = 0 };
            }
            else
            {
                Known.RemoveAt(index);
            }

            snapshot = Snapshot();
        }

        Persist(snapshot);
        Changed?.Invoke(this, EventArgs.Empty);
    }

    /// <summary>
    /// After "Erase All Indexes": no drive claims an index any more, and unplugged ones —
    /// now with nothing to show — leave the list.
    /// </summary>
    public void ClearIndexedState()
    {
        PendingSave snapshot;
        lock (_gate)
        {
            for (var i = 0; i < Known.Count; i++)
            {
                Known[i] = Known[i] with { LastIndexed = null, TotalFiles = 0, TotalBytes = 0 };
            }

            PruneUnindexedOffline();
            snapshot = Snapshot();
        }

        Persist(snapshot);
        Changed?.Invoke(this, EventArgs.Empty);
    }

    /// <summary>Drops every drive that is neither mounted nor indexed. Indexed offline drives stay: their index is still searchable.</summary>
    private bool PruneUnindexedOffline()
        => Known.RemoveAll(d => d.LastIndexed is null && !_liveRoots.ContainsKey(d.Id)) > 0;

    private KnownDrive WithLiveState(KnownDrive drive)
        => _liveRoots.TryGetValue(drive.Id, out var root)
            ? drive with { IsOnline = true, RootPath = root }
            : drive with { IsOnline = false, RootPath = null };

    /// <summary>The list as it stands, numbered for <see cref="Persist"/>. Callers hold <see cref="_gate"/>.</summary>
    private PendingSave Snapshot() => new(Known.ToList(), ++_snapshotVersion);

    /// <summary>
    /// Writes a snapshot unless a newer one is already on disk. Called after <see cref="_gate"/>
    /// is released: two changes racing to save land in the order they were made.
    /// </summary>
    private void Persist(PendingSave snapshot)
    {
        lock (_saveGate)
        {
            if (snapshot.Version <= _savedVersion)
            {
                return;
            }

            _index.SaveKnownDrives(snapshot.Drives);
            _savedVersion = snapshot.Version;
        }
    }

    private readonly record struct PendingSave(List<KnownDrive> Drives, long Version);
}
