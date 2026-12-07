// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Runtime.ExceptionServices;

namespace FileFluss.Core.Transfers;

/// <summary>
/// Downloads files ahead of the uploads that consume them, for a transfer that passes through
/// this PC on its way from one cloud account to another (macOS <c>DownloadPrefetcher</c>).
/// </summary>
/// <remarks>
/// <para>
/// The engine used to download a file, upload it, and only then start on the next one, so one
/// connection always sat idle. Here the files are fetched in the order the uploads will want
/// them, a few at a time, and each is handed to its upload the moment it has landed — while
/// the next ones are still coming down.
/// </para>
/// <para>
/// Two limits keep it from running away: <see cref="Limits.ConcurrentDownloads"/> in flight at
/// once, and <see cref="Limits.FilesAhead"/> / <see cref="Limits.BytesAhead"/> held in the
/// staging folder (downloaded or downloading) before their upload has finished with them —
/// which is what bounds the disk space a transfer uses. A file bigger than the byte allowance
/// is still fetched, alone, once everything before it is done.
/// </para>
/// <para>
/// The consumer asks for files in ascending order with <see cref="TakeAsync"/> and gives each
/// back with <see cref="Release"/>, which deletes it. Asking for a file gives up every earlier
/// one it never asked for: their downloads stop and their copies go. Disposing ends it all,
/// waits for downloads still running to stop, and leaves nothing behind.
/// </para>
/// </remarks>
public sealed class DownloadPrefetcher : IAsyncDisposable
{
    public sealed record Limits(int ConcurrentDownloads, int FilesAhead, long BytesAhead)
    {
        /// <summary>Three downloads at a time and up to eight files or 1 GB staged.</summary>
        public static Limits Standard { get; } = new(3, 8, 1L << 30);
    }

    /// <summary>Fetches file <c>index</c> into <c>folder</c>, a fresh folder of its own, and returns where it landed.</summary>
    public delegate Task<string> Fetch(int index, string folder, CancellationToken cancellationToken);

    private enum State
    {
        Waiting,
        Downloading,
        Ready,
        Failed,
        Taken,
        Done,
    }

    private sealed class Slot
    {
        public State State;
        public string? Folder;
        public string? Path;
        public Exception? Error;
        public TaskCompletionSource<string>? Waiter;
        public CancellationTokenSource? Cancellation;
        public Task? Task;
    }

    private readonly Lock _gate = new();
    private readonly long[] _sizes;
    private readonly Slot[] _slots;
    private readonly string _stagingDirectory;
    private readonly Limits _limits;
    private readonly Fetch _fetch;
    private readonly CancellationToken _cancellationToken;
    private readonly HashSet<int> _held = [];
    private long _heldBytes;
    private int _next;
    private int _inFlight;

    /// <summary>Every slot below this has been given up already: no slot ever goes back to waiting.</summary>
    private int _discardedBelow;
    private bool _disposed;

    public DownloadPrefetcher(
        IReadOnlyList<long> sizes, string stagingDirectory, Limits limits, Fetch fetch, CancellationToken cancellationToken = default)
    {
        _sizes = sizes.Select(s => Math.Max(0, s)).ToArray();
        _slots = _sizes.Select(_ => new Slot()).ToArray();
        _stagingDirectory = stagingDirectory;
        _limits = limits with
        {
            ConcurrentDownloads = Math.Max(1, limits.ConcurrentDownloads),
            FilesAhead = Math.Max(1, limits.FilesAhead),
            BytesAhead = Math.Max(0, limits.BytesAhead),
        };
        _fetch = fetch;
        _cancellationToken = cancellationToken;
    }

    public int Count => _slots.Length;

    /// <summary>The most files ever held at once, for checking the limits hold.</summary>
    public int PeakHeldFiles { get; private set; }

    /// <summary>The most downloads ever in flight at once.</summary>
    public int PeakConcurrentDownloads { get; private set; }

    /// <summary>Raised once, from a background thread, when every download has finished or been given up.</summary>
    public event EventHandler? AllDownloaded;

    private bool _reportedAllDownloaded;

    public void Start()
    {
        lock (_gate)
        {
            Pump();
        }

        ReportIfAllDownloaded();
    }

    /// <summary>
    /// The staged copy of file <paramref name="index"/>, once it has downloaded. Throws the
    /// download's own exception if it failed, and <see cref="OperationCanceledException"/> once
    /// the prefetcher is disposed or <paramref name="cancellationToken"/> fires.
    /// </summary>
    public async Task<string> TakeAsync(int index, CancellationToken cancellationToken = default)
    {
        TaskCompletionSource<string> waiter;
        lock (_gate)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            ArgumentOutOfRangeException.ThrowIfNegative(index);
            ArgumentOutOfRangeException.ThrowIfGreaterThanOrEqual(index, _slots.Length);
            DiscardBelowLocked(index);
            var slot = _slots[index];
            switch (slot.State)
            {
                case State.Ready:
                    slot.State = State.Taken;
                    return slot.Path!;
                case State.Failed:
                    slot.State = State.Done;
                    Pump();
                    ExceptionDispatchInfo.Capture(slot.Error!).Throw();
                    break;
                case State.Taken:
                case State.Done:
                    throw new InvalidOperationException($"File {index} was already taken or given up.");
            }

            waiter = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
            slot.Waiter = waiter;
            Pump();
        }

        ReportIfAllDownloaded();
        using (cancellationToken.Register(() => waiter.TrySetCanceled(cancellationToken)))
        {
            return await waiter.Task.ConfigureAwait(false);
        }
    }

    /// <summary>The consumer is done with file <paramref name="index"/>: its staged copy goes, and the room is free.</summary>
    public void Release(int index)
    {
        lock (_gate)
        {
            if (index < 0 || index >= _slots.Length || _slots[index].State != State.Taken)
            {
                return;
            }

            _slots[index].State = State.Done;
            LetGo(index);
            Pump();
        }

        ReportIfAllDownloaded();
    }

    /// <summary>Gives up every file below <paramref name="index"/> that hasn't been taken.</summary>
    public void DiscardBelow(int index)
    {
        lock (_gate)
        {
            DiscardBelowLocked(index);
            Pump();
        }

        ReportIfAllDownloaded();
    }

    /// <summary>Stops everything: downloads are cancelled and waited for, waiters are told, staged copies deleted.</summary>
    public async ValueTask DisposeAsync()
    {
        List<Task> running;
        lock (_gate)
        {
            if (_disposed)
            {
                return;
            }

            _disposed = true;
            running = [];
            foreach (var slot in _slots)
            {
                slot.Waiter?.TrySetCanceled();
                slot.Waiter = null;
                slot.Cancellation?.Cancel();
                if (slot.Task is { } task)
                {
                    running.Add(task);
                }
            }
        }

        // Each catches its own exceptions, so this only waits.
        await Task.WhenAll(running).ConfigureAwait(false);

        lock (_gate)
        {
            for (var i = 0; i < _slots.Length; i++)
            {
                _slots[i].State = State.Done;
                RemoveFolder(i);
                _slots[i].Cancellation?.Dispose();
                _slots[i].Cancellation = null;
            }

            _held.Clear();
            _heldBytes = 0;
        }
    }

    // MARK: - Private (called with _gate held)

    private void Pump()
    {
        if (_disposed)
        {
            return;
        }

        while (_next < _slots.Length && _inFlight < _limits.ConcurrentDownloads)
        {
            if (_slots[_next].State != State.Waiting)
            {
                _next++;
                continue;
            }

            var size = _sizes[_next];
            var fits = _held.Count == 0 || (_held.Count < _limits.FilesAhead && _heldBytes + size <= _limits.BytesAhead);
            if (!fits)
            {
                break;
            }

            Begin(_next);
            _next++;
        }
    }

    private void Begin(int index)
    {
        var slot = _slots[index];
        var folder = Path.Combine(_stagingDirectory, $"{index}-{Guid.NewGuid():N}");
        slot.Folder = folder;
        slot.State = State.Downloading;
        slot.Cancellation = CancellationTokenSource.CreateLinkedTokenSource(_cancellationToken);
        _held.Add(index);
        _heldBytes += _sizes[index];
        _inFlight++;
        PeakHeldFiles = Math.Max(PeakHeldFiles, _held.Count);
        PeakConcurrentDownloads = Math.Max(PeakConcurrentDownloads, _inFlight);
        var token = slot.Cancellation.Token;
        slot.Task = Task.Run(async () =>
        {
            string? path = null;
            Exception? error = null;
            try
            {
                Directory.CreateDirectory(folder);
                token.ThrowIfCancellationRequested();
                path = await _fetch(index, folder, token).ConfigureAwait(false);
            }
            catch (Exception e)
            {
                error = e;
            }

            Finished(index, path, error);
        }, CancellationToken.None);
    }

    private void Finished(int index, string? path, Exception? error)
    {
        lock (_gate)
        {
            var slot = _slots[index];
            _inFlight--;
            if (slot.State != State.Downloading || _disposed)
            {
                // Given up while it ran: nothing wants what it fetched.
                RemoveFolder(index);
                Pump();
            }
            else if (error is null)
            {
                slot.Path = path;
                var waiter = slot.Waiter;
                slot.Waiter = null;
                slot.State = waiter is not null && waiter.TrySetResult(path!) ? State.Taken : State.Ready;
                Pump();
            }
            else
            {
                // A failed download holds no room: its folder goes now.
                LetGo(index);
                var waiter = slot.Waiter;
                slot.Waiter = null;
                if (waiter is not null && waiter.TrySetException(error))
                {
                    slot.State = State.Done;
                }
                else
                {
                    slot.State = State.Failed;
                    slot.Error = error;
                }

                Pump();
            }
        }

        ReportIfAllDownloaded();
    }

    private void DiscardBelowLocked(int index)
    {
        // From where the last call stopped: starting at 0 every time made a transfer of many
        // files quadratic, under the lock every download completion also takes.
        var end = Math.Min(index, _slots.Length);
        var start = _discardedBelow;
        if (end > _discardedBelow)
        {
            _discardedBelow = end;
        }

        for (var i = start; i < end; i++)
        {
            var slot = _slots[i];
            switch (slot.State)
            {
                case State.Waiting:
                    slot.State = State.Done;
                    break;
                case State.Downloading:
                    slot.State = State.Done;
                    slot.Cancellation?.Cancel();
                    // The folder goes when the download reports back.
                    Unhold(i);
                    break;
                case State.Ready:
                case State.Failed:
                    slot.State = State.Done;
                    LetGo(i);
                    break;
            }
        }
    }

    private void LetGo(int index)
    {
        Unhold(index);
        RemoveFolder(index);
    }

    private void Unhold(int index)
    {
        if (_held.Remove(index))
        {
            _heldBytes -= _sizes[index];
        }
    }

    private void RemoveFolder(int index)
    {
        if (_slots[index].Folder is not { } folder)
        {
            return;
        }

        _slots[index].Folder = null;
        try
        {
            if (Directory.Exists(folder))
            {
                Directory.Delete(folder, recursive: true);
            }
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            // Swept with the staging folder at the end.
        }
    }

    private void ReportIfAllDownloaded()
    {
        bool report;
        lock (_gate)
        {
            report = !_reportedAllDownloaded && _next >= _slots.Length && _inFlight == 0;
            if (report)
            {
                _reportedAllDownloaded = true;
            }
        }

        if (report)
        {
            AllDownloaded?.Invoke(this, EventArgs.Empty);
        }
    }
}
