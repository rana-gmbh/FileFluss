// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using FileFluss.Core.Diagnostics;
using FileFluss.Core.Formatting;
using FileFluss.Core.IO;
using FileFluss.Core.Models;
using FileFluss.Core.Providers;
using FileFluss.Core.Storage;
using static FileFluss.Core.Localization;

namespace FileFluss.Core.Transfers;

public enum ConflictChoice
{
    Replace,
    Skip,
    KeepBoth,
    Stop,
}

public sealed record ConflictResolution(ConflictChoice Choice, bool ApplyToAll);

/// <summary>An item that already exists at the destination, for the side-by-side dialog.</summary>
public sealed record ConflictInfo(
    CloudFileItem Source,
    CloudFileItem Destination,
    int RemainingConflicts,
    FileProvider SourceProvider,
    FileProvider DestinationProvider);

public delegate Task<ConflictResolution> ConflictResolver(ConflictInfo conflict, CancellationToken cancellationToken);

/// <summary>What to copy or move, from where to where.</summary>
public sealed record TransferRequest(
    FileProvider Source,
    IReadOnlyList<CloudFileItem> Items,
    FileProvider Destination,
    string DestinationPath,
    bool IsMove)
{
    /// <summary>Asks the user about name clashes. Null replaces silently (sync uses its own plan).</summary>
    public ConflictResolver? ResolveConflict { get; init; }

    /// <summary>Keep the source's "Date modified" on the copy, as Explorer and Finder do.</summary>
    public bool PreserveModificationDates { get; init; } = true;

    /// <summary>Name to give each top-level item at the destination, when it differs (sync's "keep both").</summary>
    public IReadOnlyDictionary<string, string>? DestinationNames { get; init; }

    /// <summary>Where tags are kept, so they travel with what is copied or moved. Null uses the app's store.</summary>
    public Services.TagStore? Tags { get; init; }

    /// <summary>Told, on the transfer's thread, that the account's service moved or copied a folder: where it was and where it, or the copy, is.</summary>
    public Action<string, string>? FolderPlacedOnServer { get; init; }

    /// <summary>Told, on the transfer's thread, which folders that arrived on the destination account are Cryptomator vaults.</summary>
    public Action<IReadOnlyList<string>>? VaultsArrived { get; init; }
}

/// <summary>
/// Copies or moves items between any two <see cref="FileProvider"/>s — local↔local,
/// local↔cloud, cloud↔cloud, same account or not. The single place this happens; paste,
/// drag & drop, the sidebar, F5/F6 and sync all route here, because the rules that make a
/// move safe were the ones that diverged when each call site had its own copy:
///
/// <list type="bullet">
/// <item>A source is deleted only after it arrived — never on a failure, a skip or a cancel.</item>
/// <item>Within one account the server moves or copies; only when it can't do the bytes travel.</item>
/// <item>Cloud↔cloud goes through a staging file that is always cleaned up.</item>
/// <item>Names from the network are made safe before they touch the local disk.</item>
/// </list>
/// </summary>
public static class TransferEngine
{
    /// <summary>What the transfer list calls it, from the two sides and the verb.</summary>
    public static TransferOperation OperationFor(FileProvider source, FileProvider destination, bool isMove)
    {
        if (isMove)
        {
            return TransferOperation.Moving;
        }

        if (source.IsLocal && !destination.IsLocal)
        {
            return TransferOperation.Uploading;
        }

        if (!source.IsLocal && destination.IsLocal)
        {
            return TransferOperation.Downloading;
        }

        return TransferOperation.Copying;
    }

    public static TransferProgress CreateProgress(TransferRequest request, PanelSide panel)
    {
        var progress = new TransferProgress(OperationFor(request.Source, request.Destination, request.IsMove), request.Items.Count, panel)
        {
            IsCloudToCloud = !request.Source.IsLocal && !request.Destination.IsLocal && !ReferenceEquals(request.Source, request.Destination),
        };
        progress.SetItems(request.Items);
        return progress;
    }

    /// <summary>Runs the transfer to completion. Never throws; outcomes are recorded on <paramref name="progress"/>.</summary>
    public static async Task RunAsync(TransferRequest request, TransferProgress progress)
    {
        var ct = progress.CancellationToken;
        SupportLogger.Shared.Log(
            $"Transfer start: {(request.IsMove ? "move" : "copy")} {request.Items.Count} item(s) → {request.DestinationPath}",
            "Transfer");
        try
        {
            await RunCoreAsync(request, progress, ct).ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested)
        {
            // Recorded by Cancel(); the completion summary says so.
        }
        catch (Exception e)
        {
            // Includes a cancellation nobody asked for — an HTTP timeout surfaces as one, and
            // swallowing it would end the transfer as "Done" with nothing done.
            progress.Fail(Describe(e));
            SupportLogger.Shared.Log($"Transfer failed: {e.Message}", "Transfer", LogLevel.Error);
        }
        finally
        {
            progress.Complete();
            SupportLogger.Shared.Log($"Transfer end: {progress.CompletionSummary}", "Transfer");
            LogFailures(progress);
        }
    }

    /// <summary>At most this many failed items are written to the support log, one line each.</summary>
    internal const int LoggedFailureLimit = 50;

    /// <summary>
    /// Which items failed and why: the summary alone ("Copied 6 of 8 — 1 failed") left a support
    /// case with nothing to go on. Capped, so a transfer with thousands of failures doesn't fill
    /// the log; the logger masks anything that looks like a credential.
    /// </summary>
    internal static void LogFailures(TransferProgress progress)
    {
        var failures = progress.Results.Where(r => r.Status == TransferItemStatus.Failed).ToList();
        foreach (var failure in failures.Take(LoggedFailureLimit))
        {
            SupportLogger.Shared.Log($"Transfer item failed: {failure.Name} — {failure.ErrorMessage}", "Transfer", LogLevel.Error);
        }

        if (failures.Count > LoggedFailureLimit)
        {
            SupportLogger.Shared.Log($"Transfer item failed: +{failures.Count - LoggedFailureLimit} more", "Transfer", LogLevel.Error);
        }
    }

    private static async Task RunCoreAsync(TransferRequest request, TransferProgress progress, CancellationToken ct)
    {
        var source = request.Source;
        var destination = request.Destination;
        var sameProvider = ReferenceEquals(source, destination);

        // What is already at the destination, for conflict detection and unique naming. Names
        // match as the destination folds them, and regardless of Unicode form (FileNames).
        var matcher = MatcherFor(destination);
        var existing = await ListOrEmptyAsync(destination, request.DestinationPath, ct).ConfigureAwait(false);
        var existingByName = new Dictionary<string, CloudFileItem>(matcher);
        foreach (var item in existing)
        {
            existingByName.TryAdd(item.Name, item);
        }

        var takenNames = new HashSet<string>(existingByName.Keys, matcher);

        // Names this batch has already claimed. Two sources can land on one name — "a.txt" and
        // "A.txt" from a case-sensitive store onto NTFS, or "a:b" and "a_b" once made legal —
        // and the second would silently overwrite the first (and a move would then delete both).
        var plannedNames = new HashSet<string>(matcher);
        var resolutions = await ResolveConflictsAsync(request, existingByName, ct).ConfigureAwait(false);

        // Plan the whole tree first: real totals for the progress bar, and one listing pass.
        progress.SetPhase(TransferPhase.Preparing);
        var plans = new List<ItemPlan>();
        long expectedBytes = 0;
        var totalFiles = 0;
        foreach (var (item, choice) in resolutions)
        {
            ct.ThrowIfCancellationRequested();
            if (choice is ConflictChoice.Skip or ConflictChoice.Stop)
            {
                progress.RecordSkip(item.Name);
                continue;
            }

            if (!item.IsModifiable && request.IsMove)
            {
                progress.RecordFailure(item.Name, L("\"{0}\" can't be moved.", item.Name));
                continue;
            }

            if (sameProvider && IsSelfOrDescendant(source, item, request.DestinationPath))
            {
                progress.RecordFailure(item.Name, L("A folder can't be copied or moved into itself."));
                continue;
            }

            var targetName = TargetNameFor(request, item);
            if (!destination.IsLocal && CloudPath.IsTraversalName(targetName))
            {
                // A hostile source listing "..": it must not climb out of the destination folder.
                progress.RecordFailure(item.Name, SafeLocalPath.UnsafeName(targetName).Message);
                continue;
            }

            var clash = existingByName.GetValueOrDefault(targetName);

            // Moving /A/foo/foo to /A: the item it would replace is a folder holding the item
            // itself, so "Replace" would delete both. (A folder onto a folder merges instead.)
            if (sameProvider && choice == ConflictChoice.Replace && !item.IsDirectory &&
                clash is { IsDirectory: true } && IsInside(source, item.Path, clash.Path))
            {
                progress.RecordFailure(item.Name, L("“{0}” can't replace a folder it's inside.", item.Name));
                continue;
            }

            // Copying onto itself (same folder, same account) is Explorer's "- Copy".
            var sameFolder = sameProvider && PathsEqual(source, source.GetParentPath(item.Path), request.DestinationPath);
            if (sameFolder)
            {
                if (request.IsMove)
                {
                    progress.RecordSkip(item.Name);
                    continue;
                }

                targetName = UniqueName(targetName, takenNames);
                clash = null;
            }
            else if (choice == ConflictChoice.KeepBoth || plannedNames.Contains(targetName))
            {
                targetName = UniqueName(targetName, takenNames);
                clash = null;
            }
            else if (choice == ConflictChoice.Replace && clash is not null && clash.IsDirectory == item.IsDirectory &&
                     (item.IsDirectory || destination.IsLocal))
            {
                // Land on the existing item's own spelling. NTFS keeps "Café" in NFC and NFD as
                // two files, so writing the other form would put a twin beside the original
                // instead of replacing it; a merged folder must be the folder that is there.
                targetName = clash.Name;
            }

            takenNames.Add(targetName);
            plannedNames.Add(targetName);
            var plan = new ItemPlan(item, targetName, choice == ConflictChoice.Replace && clash is not null, clash);
            plans.Add(plan);

            if (UsesServerSide(request, plan))
            {
                // Server-side: no bytes counted, the tree walk would only cost time.
                continue;
            }

            if (item.IsDirectory)
            {
                try
                {
                    plan.Tree = await WalkPlanAsync(request, plan, ct).ConfigureAwait(false);
                }
                catch (OperationCanceledException) when (ct.IsCancellationRequested)
                {
                    throw;
                }
                catch (Exception e)
                {
                    // This folder can't be read at all: it fails on its own, the other items
                    // still go (it used to end the whole transfer before anything was written).
                    plan.WalkFailure = Describe(e);
                    plan.Tree = [];
                    SupportLogger.Shared.Log($"Transfer: {item.Path} can't be read: {e.Message}", "Transfer", LogLevel.Error);
                }

                totalFiles += plan.Tree.Count(e => !e.Item.IsDirectory);
                expectedBytes += plan.Tree.Where(e => !e.Item.IsDirectory).Sum(e => Math.Max(0, e.Item.Size));
            }
            else
            {
                totalFiles++;
                expectedBytes += Math.Max(0, item.Size);
            }
        }

        // Between two accounts every file passes through the staging folder, which may be on a
        // nearly full disk the destination's quota says nothing about. The sizes are summed
        // already, so checking costs nothing; stopping here with a reason beats failing half
        // way with a disk-full error (macOS 1.6). Only the files between their download and the
        // end of their upload are staged, so it's the largest file that must fit.
        if (progress.IsCloudToCloud && StagingNeedFor(plans) is { WouldExceed: true } need)
        {
            var message = L(
                "The files pass through this Mac on the way between the two accounts: that needs {0} on {1}, which has {2} free. Free up space, or choose another folder in Settings → Storage.",
                ByteFormatter.Format(need.Needed),
                need.VolumeName,
                ByteFormatter.Format(Math.Max(0, need.Free ?? 0)));
            SupportLogger.Shared.Log($"Cloud-to-cloud refused: needs {need.Needed} bytes staged on {need.VolumeName}, {need.Free} free", "Transfer", LogLevel.Error);
            progress.Fail(message);
            return;
        }

        progress.SetPlan(totalFiles, progress.IsCloudToCloud ? expectedBytes * 2 : expectedBytes);
        progress.SetPhase(progress.IsCloudToCloud ? TransferPhase.Downloading : TransferPhase.Copying);

        // Between two accounts the downloads run ahead of the uploads, so one file goes up
        // while the next ones come down.
        Staging? staging = progress.IsCloudToCloud ? StartStaging(request, plans, progress, ct) : null;

        // Between a cloud and this PC a few files travel at once: a folder of small files is
        // otherwise bound by two round trips per file. One limit for the files of all items;
        // the items themselves are taken up a few at a time, in order.
        var fileSlots = MovesFilesConcurrently(request) ? new TransferSlots(ConcurrentFileTransfers) : null;
        var items = new Lanes(fileSlots is null ? null : new TransferSlots(ConcurrentFileTransfers));
        try
        {
            try
            {
                foreach (var plan in plans)
                {
                    ct.ThrowIfCancellationRequested();
                    await items.RunAsync(() => TransferPlanAsync(plan), 1, ct).ConfigureAwait(false);
                }
            }
            catch
            {
                // Cancelled: nothing still in flight may outlive the transfer.
                await items.SettleAsync().ConfigureAwait(false);
                throw;
            }

            await items.AllAsync().ConfigureAwait(false);
        }
        finally
        {
            if (staging is not null)
            {
                if (staging.Prefetcher is { } prefetcher)
                {
                    await prefetcher.DisposeAsync().ConfigureAwait(false);
                }

                TryDeleteDirectory(staging.Directory);
            }
        }

        // One item, start to finish: copied, checked, its tags carried and, for a move, its source removed.
        async Task TransferPlanAsync(ItemPlan plan)
        {
            var targetPath = destination.CombinePath(request.DestinationPath, plan.TargetName);
            try
            {
                if (plan.WalkFailure is { } unreadableFolder)
                {
                    progress.RecordFailure(plan.Item.Name, unreadableFolder);
                    return;
                }

                if (UsesServerSide(request, plan) && await TryServerSideAsync(request, plan, targetPath, ct).ConfigureAwait(false))
                {
                    CarryTagsServerSide(request, plan, targetPath);
                    if (plan.Item.IsDirectory)
                    {
                        request.FolderPlacedOnServer?.Invoke(plan.Item.Path, targetPath);
                    }

                    progress.RecordSuccess(plan.Item.Name);
                    return;
                }

                if (plan.Tree is null && plan.Item.IsDirectory)
                {
                    // Server-side failed over to a byte copy; the tree wasn't walked yet.
                    plan.Tree = await WalkPlanAsync(request, plan, ct).ConfigureAwait(false);
                }

                var asStored = plan.AsStored ?? request;
                if (NeedsMerge(plan) && await VaultThatCannotMergeAsync(asStored, plan, targetPath, ct).ConfigureAwait(false) is { } vaultName)
                {
                    progress.RecordFailure(plan.Item.Name, L("“{0}” is a Cryptomator vault and can't be merged with another folder of the same name. Choose Keep Both, or rename one of them.", vaultName));
                    return;
                }

                // What couldn't be read is reported now, whatever becomes of the rest.
                RecordUnreadable(request, progress, plan);

                if (progress.IsCloudToCloud || (!source.IsLocal && !destination.IsLocal))
                {
                    staging ??= new Staging(StagingLocation.StagingDirectory("transfer"));
                }

                var outcome = await CopyItemAsync(asStored, plan, targetPath, staging, fileSlots, progress, ct).ConfigureAwait(false);
                var failures = outcome.Failures;
                if (failures.Count > 0)
                {
                    var fileCount = plan.Tree?.Count(e => !e.Item.IsDirectory) ?? 1;
                    var message = FailureSummary(failures, fileCount, plan.Tree is not null);
                    if (plan.Tree is not null && outcome.Arrivals.Count > 0)
                    {
                        // The folder is there without some of its files: incomplete, not failed.
                        progress.RecordPartial(plan.Item.Name, message, failures.Count, fileCount);
                    }
                    else
                    {
                        progress.RecordFailure(plan.Item.Name, message);
                    }

                    return;
                }

                await LearnSourceLabelsAsync(asStored, plan, ct).ConfigureAwait(false);
                CarryTags(request, plan, targetPath, outcome.Arrivals);
                if (plan.Vaults.Count > 0)
                {
                    request.VaultsArrived?.Invoke(plan.Vaults.Select(key => PathOf(destination, targetPath, key)).ToList());
                }

                if (request.IsMove)
                {
                    // The source goes only once the copy is confirmed whole at the
                    // destination: a provider that reported success for a truncated upload
                    // must not cost the user the only complete copy.
                    if (await VerifyArrivalsAsync(asStored, outcome.Arrivals, ct).ConfigureAwait(false) is { } incomplete)
                    {
                        progress.RecordFailure(plan.Item.Name, L("\"{0}\" didn't arrive complete, so the original was kept.", incomplete));
                        SupportLogger.Shared.Log($"Move of {plan.Item.Name}: {incomplete} failed verification, source kept", "Transfer", LogLevel.Error);
                        return;
                    }

                    if (plan.Item.IsDirectory && destination is CloudProvider account && source is Cryptomator.CryptomatorOverlayProvider overlay)
                    {
                        // The folder, or the vaults in it that were read in full: only those leave.
                        foreach (var key in plan.Unreadable.Count == 0 ? [string.Empty] : plan.Vaults.Where(vault => !HoldsUnreadable(plan, vault)))
                        {
                            overlay.FolderWasCopiedToMove(PathOf(source, plan.Item.Path, key), account, PathOf(destination, targetPath, key));
                        }
                    }

                    // What goes one by one was read as stored, and is deleted as such.
                    await DeleteSourceAsync(plan.Unreadable.Count == 0 ? source : asStored.Source, plan, outcome.Arrivals, ct).ConfigureAwait(false);
                    ForgetMovedSourceTags(request, plan, outcome.Arrivals);
                }

                progress.RecordSuccess(plan.Item.Name);
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested)
            {
                throw;
            }
            catch (Exception e)
            {
                progress.RecordFailure(plan.Item.Name, Describe(e));
                SupportLogger.Shared.Log($"Transfer of {plan.Item.Name} failed: {e.Message}", "Transfer", LogLevel.Error);
            }
            finally
            {
                // Whatever of this item is still coming down is no longer wanted.
                staging?.Done(plan);
            }
        }
    }

    /// <summary>
    /// Files moved at once between a cloud and this PC (the macOS app uses the same number).
    /// Thousands of small files are bound by round trips, not bandwidth; a few in flight hide
    /// most of them without tripping the services' rate limits.
    /// </summary>
    public const int ConcurrentFileTransfers = 4;

    /// <summary>
    /// A file this big takes every place and travels alone (the macOS app's threshold): it is
    /// bound by bandwidth, not round trips, and sharing the line would only slow it down while
    /// several partial uploads competed for the same connection.
    /// </summary>
    public const long LargeFileBytes = 64L * 1024 * 1024;

    /// <summary>How many of the places a file takes: all of them when it is large.</summary>
    private static int SlotsFor(CloudFileItem file) => file.Size >= LargeFileBytes ? ConcurrentFileTransfers : 1;

    /// <summary>
    /// Whether files travel several at once: between a cloud account and this PC. Between two
    /// accounts the downloads already run ahead of the uploads, and a copy on this PC goes
    /// through the shell's copy one file at a time, as Explorer's does.
    /// </summary>
    private static bool MovesFilesConcurrently(TransferRequest request)
        => request.Source.IsLocal != request.Destination.IsLocal &&
           (request.Source is CloudProvider || request.Destination is CloudProvider);

    /// <summary>
    /// The places a transfer's requests share. A file normally takes one and a large one takes
    /// them all; a folder listed or created on the way takes one too, so a tree of many small
    /// folders can't add requests beyond the limit. Places are handed out first come, first
    /// served: a large file waiting for the line to clear isn't overtaken by small ones
    /// forever. A waiter takes all its places at once, so two large files can never each hold
    /// half and wait for the other.
    /// </summary>
    internal sealed class TransferSlots(int capacity)
    {
        private readonly Lock _gate = new();
        private readonly LinkedList<(int Weight, TaskCompletionSource Ready)> _waiting = new();
        private readonly int _capacity = capacity;
        private int _free = capacity;

        public Task WaitAsync(int weight, CancellationToken ct)
        {
            weight = Math.Clamp(weight, 1, _capacity);
            LinkedListNode<(int Weight, TaskCompletionSource Ready)> node;
            lock (_gate)
            {
                ct.ThrowIfCancellationRequested();
                if (_waiting.Count == 0 && _free >= weight)
                {
                    _free -= weight;
                    return Task.CompletedTask;
                }

                node = _waiting.AddLast((weight, new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously)));
            }

            return WaitInLineAsync(node, ct);
        }

        private async Task WaitInLineAsync(LinkedListNode<(int Weight, TaskCompletionSource Ready)> node, CancellationToken ct)
        {
            using (ct.Register(() => GiveUp(node, ct)))
            {
                await node.Value.Ready.Task.ConfigureAwait(false);
            }
        }

        /// <summary>A cancelled waiter leaves the line, unless its places were already handed over.</summary>
        private void GiveUp(LinkedListNode<(int Weight, TaskCompletionSource Ready)> node, CancellationToken ct)
        {
            lock (_gate)
            {
                if (node.List is null)
                {
                    return;
                }

                _waiting.Remove(node);
                node.Value.Ready.TrySetCanceled(ct);
                HandOutLocked();
            }
        }

        public void Release(int weight)
        {
            lock (_gate)
            {
                _free += Math.Clamp(weight, 1, _capacity);
                HandOutLocked();
            }
        }

        private void HandOutLocked()
        {
            while (_waiting.First is { } first && first.Value.Weight <= _free)
            {
                _free -= first.Value.Weight;
                _waiting.RemoveFirst();
                first.Value.Ready.TrySetResult();
            }
        }

        /// <summary>Runs <paramref name="request"/> in one place: a folder listed or created on the way.</summary>
        public async Task<T> RunAsync<T>(Func<Task<T>> request, CancellationToken ct)
        {
            await WaitAsync(1, ct).ConfigureAwait(false);
            try
            {
                return await request().ConfigureAwait(false);
            }
            finally
            {
                Release(1);
            }
        }
    }

    /// <summary>
    /// Work started under a limit shared with others, and awaited together: nothing a scope
    /// starts outlives it. Without a limit each piece runs inline, one after the other.
    /// Only the flow that owns it starts work, so the list needs no lock.
    /// </summary>
    private sealed class Lanes(TransferSlots? slots)
    {
        private readonly List<Task> _running = [];

        /// <summary>Waits for <paramref name="weight"/> free places, then starts <paramref name="work"/> beside what is running.</summary>
        public async Task RunAsync(Func<Task> work, int weight, CancellationToken ct)
        {
            if (slots is null)
            {
                await work().ConfigureAwait(false);
                return;
            }

            await slots.WaitAsync(weight, ct).ConfigureAwait(false);
            if (_running.Count >= 64)
            {
                // Finished work holds nothing worth keeping; a failure is kept to be reported.
                _running.RemoveAll(t => t.IsCompletedSuccessfully);
            }

            _running.Add(Task.Run(
                async () =>
                {
                    try
                    {
                        await work().ConfigureAwait(false);
                    }
                    finally
                    {
                        slots.Release(weight);
                    }
                },
                CancellationToken.None));
        }

        /// <summary>Everything started has finished; the first failure, or the cancellation, is rethrown.</summary>
        public Task AllAsync() => Task.WhenAll(_running);

        /// <summary>Everything started has finished, however it ended: the caller is already on its way out with a reason.</summary>
        public async Task SettleAsync()
        {
            try
            {
                await Task.WhenAll(_running).ConfigureAwait(false);
            }
            catch (Exception e) when (e is not OutOfMemoryException)
            {
            }
        }
    }

    /// <summary>Test seam: other prefetch limits, per async flow so parallel tests don't see each other's.</summary>
    internal static readonly AsyncLocal<DownloadPrefetcher.Limits?> PrefetchLimitsOverride = new();

    /// <summary>Test seam: told the staging folder of a transfer between two accounts.</summary>
    internal static readonly AsyncLocal<Action<string>?> StagingStarted = new();

    /// <summary>
    /// The staging folder of a transfer between two accounts, and the downloads running ahead
    /// into it: every file of every plan, in the order the copy will reach them.
    /// </summary>
    private sealed class Staging(string directory)
    {
        public string Directory { get; } = directory;

        public DownloadPrefetcher? Prefetcher { get; set; }

        /// <summary>Each file's place in the prefetcher, by the very item the copy is handed.</summary>
        public Dictionary<CloudFileItem, int> Indexes { get; } = new(ReferenceEqualityComparer.Instance);

        /// <summary>One past the last prefetcher index belonging to each plan.</summary>
        public Dictionary<ItemPlan, int> PlanEnds { get; } = new(ReferenceEqualityComparer.Instance);

        /// <summary>The copy has finished with <paramref name="plan"/>, however it went.</summary>
        public void Done(ItemPlan plan)
        {
            if (Prefetcher is { } prefetcher && PlanEnds.TryGetValue(plan, out var end))
            {
                prefetcher.DiscardBelow(end);
            }
        }
    }

    private static Staging StartStaging(TransferRequest request, List<ItemPlan> plans, TransferProgress progress, CancellationToken ct)
    {
        var staging = new Staging(StagingLocation.StagingDirectory("transfer"));
        StagingStarted.Value?.Invoke(staging.Directory);
        var files = new List<CloudFileItem>();
        var sources = new List<FileProvider>();
        foreach (var plan in plans)
        {
            if (plan.WalkFailure is null)
            {
                if (!plan.Item.IsDirectory)
                {
                    staging.Indexes[plan.Item] = files.Count;
                    files.Add(plan.Item);
                }
                else
                {
                    foreach (var entry in plan.Tree ?? [])
                    {
                        if (!entry.Item.IsDirectory)
                        {
                            staging.Indexes[entry.Item] = files.Count;
                            files.Add(entry.Item);
                        }
                    }
                }
            }

            var from = (plan.AsStored ?? request).Source;
            while (sources.Count < files.Count)
            {
                sources.Add(from);
            }

            staging.PlanEnds[plan] = files.Count;
        }

        if (files.Count == 0)
        {
            return staging;
        }

        // Never plan to use more than half of what's free; the largest file was checked to fit.
        var limits = PrefetchLimitsOverride.Value ?? DownloadPrefetcher.Limits.Standard;
        var largest = files.Max(f => Math.Max(0, f.Size));
        if (StagingSpace.For(Math.Max(1, largest)) is { Free: { } free })
        {
            limits = limits with { BytesAhead = Math.Min(limits.BytesAhead, Math.Max(largest, free / 2)) };
        }

        staging.Prefetcher = new DownloadPrefetcher(files.Select(f => f.Size).ToList(), staging.Directory, limits, async (index, folder, token) =>
        {
            var item = files[index];
            var requested = SafeLocalPath.Destination(item.Name, folder);
            long reported = 0;
            await sources[index].DownloadFileAsync(item.Path, requested, d =>
            {
                Interlocked.Add(ref reported, d);
                progress.AddPrefetchedDownloadBytes(d);
            }, token).ConfigureAwait(false);
            progress.TopUp(upload: false, Interlocked.Read(ref reported), item.Size);

            // A Google document arrives exported ("<name>.docx").
            var staged = DownloadedFile.Locate(requested);
            if (item.HasKnownModificationDate)
            {
                // Some providers (Nextcloud's X-OC-Mtime) carry the local mtime through upload.
                TrySetLocalDate(staged, item.ModificationDate);
            }

            return staged;
        }, ct);
        staging.Prefetcher.Start();
        return staging;
    }

    /// <summary>The largest file of the planned byte copies: what the staging folder must hold at once.</summary>
    private static StagingNeed? StagingNeedFor(IEnumerable<ItemPlan> plans)
    {
        long largest = 0;
        foreach (var plan in plans)
        {
            if (plan.Tree is { } tree)
            {
                foreach (var entry in tree)
                {
                    if (!entry.Item.IsDirectory)
                    {
                        largest = Math.Max(largest, entry.Item.Size);
                    }
                }
            }
            else if (!plan.Item.IsDirectory)
            {
                largest = Math.Max(largest, plan.Item.Size);
            }
        }

        return StagingSpace.For(largest);
    }

    // MARK: - Conflicts

    private static async Task<List<(CloudFileItem Item, ConflictChoice? Choice)>> ResolveConflictsAsync(
        TransferRequest request,
        Dictionary<string, CloudFileItem> existingByName,
        CancellationToken ct)
    {
        var results = new List<(CloudFileItem, ConflictChoice?)>();
        ConflictChoice? applyToAll = null;
        var sameProvider = ReferenceEquals(request.Source, request.Destination);
        var items = request.Items;
        for (var index = 0; index < items.Count; index++)
        {
            var item = items[index];
            var targetName = TargetNameFor(request, item);
            var inSameFolder = sameProvider && PathsEqual(request.Source, request.Source.GetParentPath(item.Path), request.DestinationPath);
            if (inSameFolder || !existingByName.TryGetValue(targetName, out var clash))
            {
                results.Add((item, null));
                continue;
            }

            ConflictChoice choice;
            if (request.ResolveConflict is null)
            {
                choice = ConflictChoice.Replace;
            }
            else if (applyToAll is { } saved)
            {
                choice = saved;
            }
            else
            {
                var remaining = items.Skip(index + 1).Count(i => existingByName.ContainsKey(TargetNameFor(request, i)));
                var resolution = await request.ResolveConflict(
                    new ConflictInfo(item, clash, remaining, request.Source, request.Destination), ct).ConfigureAwait(false);
                choice = resolution.Choice;
                if (resolution.ApplyToAll)
                {
                    applyToAll = choice;
                }
            }

            if (choice == ConflictChoice.Stop)
            {
                for (var rest = index; rest < items.Count; rest++)
                {
                    results.Add((items[rest], ConflictChoice.Stop));
                }

                return results;
            }

            results.Add((item, choice));
        }

        return results;
    }

    /// <summary>The name an item gets at the destination: sync's rename if any, made legal on the local disk.</summary>
    private static string TargetNameFor(TransferRequest request, CloudFileItem item)
    {
        var name = request.DestinationNames?.GetValueOrDefault(item.Name) ?? item.Name;
        return NeedsLocalName(request) ? SafeLocalPath.FileName(name) : name;
    }

    /// <summary>
    /// Whether names must be made legal for the local disk: only those that came off a server.
    /// A name the local disk already holds is legal there, and "fixing" it anyway renamed files
    /// on a plain copy (a leading space trimmed, a 234-character name cut to 200).
    /// </summary>
    private static bool NeedsLocalName(TransferRequest request) => request.Destination.IsLocal && !request.Source.IsLocal;

    private static StringComparer MatcherFor(FileProvider destination) => FileNames.MatchComparer(!destination.IsCaseSensitive);

    /// <summary>
    /// What the user reads for a failure. A cancellation nobody requested is a timeout, and a
    /// full disk says so in the user's language rather than as a raw Win32 message.
    /// </summary>
    internal static string Describe(Exception e) => e switch
    {
        OperationCanceledException => L("The request timed out."),
        IOException { HResult: unchecked((int)0x80070070) or unchecked((int)0x80070027) } => L("Not enough space"),
        _ => e.Message,
    };

    /// <summary>"name (2).ext" — Explorer's rule — unique against <paramref name="taken"/>.</summary>
    public static string UniqueName(string name, ISet<string> taken)
    {
        if (!taken.Contains(name))
        {
            return name;
        }

        var dot = name.LastIndexOf('.');
        var (stem, extension) = dot > 0 ? (name[..dot], name[dot..]) : (name, string.Empty);
        for (var counter = 2; ; counter++)
        {
            var candidate = $"{stem} ({counter}){extension}";
            if (!taken.Contains(candidate))
            {
                return candidate;
            }
        }
    }

    // MARK: - Server-side

    private static bool NeedsMerge(ItemPlan plan)
        => plan.Replace && plan.Existing is { IsDirectory: true } && plan.Item.IsDirectory;

    /// <summary>
    /// Whether the provider should move/copy this item itself. Within one cloud account,
    /// always (the bytes never leave the server). On the local disk only a move within one
    /// volume — a rename; copies stream with progress, as Explorer's do.
    /// </summary>
    private static bool UsesServerSide(TransferRequest request, ItemPlan plan)
    {
        if (!ReferenceEquals(request.Source, request.Destination) || NeedsMerge(plan))
        {
            return false;
        }

        if (!request.Source.IsLocal)
        {
            return true;
        }

        return request.IsMove && string.Equals(
            Path.GetPathRoot(Path.GetFullPath(plan.Item.Path)),
            Path.GetPathRoot(Path.GetFullPath(request.DestinationPath)),
            StringComparison.OrdinalIgnoreCase);
    }

    private static async Task<bool> TryServerSideAsync(TransferRequest request, ItemPlan plan, string targetPath, CancellationToken ct)
    {
        var provider = request.Source;

        // Replace sets the old item aside rather than deleting it, so a move that fails, or a
        // provider that turns out not to support moves at all, can put it back (macOS 1.6).
        string? setAside = null;
        if (plan.Replace && plan.Existing is { } existing)
        {
            var asideName = TemporaryReplacementName(existing.Name);
            try
            {
                await provider.RenameItemAsync(existing.Path, asideName, ct).ConfigureAwait(false);
                setAside = provider.CombinePath(provider.GetParentPath(existing.Path), asideName);
            }
            catch (CloudProviderException e) when (e.Kind == CloudErrorKind.NotImplemented)
            {
                // Nothing can be set aside here; clear the way as before.
                await DeleteExistingAsync(provider, existing.Path, ct).ConfigureAwait(false);
            }
        }

        try
        {
            if (request.IsMove)
            {
                await provider.MoveItemAsync(plan.Item.Path, targetPath, ct).ConfigureAwait(false);
            }
            else
            {
                await provider.CopyItemAsync(plan.Item.Path, targetPath, ct).ConfigureAwait(false);
            }
        }
        catch (Exception e)
        {
            if (setAside is not null && plan.Existing is { } original)
            {
                await TryRestoreAsync(provider, setAside, original.Name).ConfigureAwait(false);
            }

            if (e is CloudProviderException { Kind: CloudErrorKind.NotImplemented })
            {
                return false;
            }

            throw;
        }

        if (setAside is not null)
        {
            try
            {
                await DeleteExistingAsync(provider, setAside, CancellationToken.None).ConfigureAwait(false);
            }
            catch (Exception e) when (e is not OperationCanceledException)
            {
                SupportLogger.Shared.Log($"Replaced item kept as {setAside}: {e.Message}", "Transfer", LogLevel.Error);
            }
        }

        return true;
    }

    private static async Task TryRestoreAsync(FileProvider provider, string setAside, string name)
    {
        try
        {
            await provider.RenameItemAsync(setAside, name, CancellationToken.None).ConfigureAwait(false);
        }
        catch (Exception e)
        {
            SupportLogger.Shared.Log($"Couldn't put {setAside} back as {name}: {e.Message}", "Transfer", LogLevel.Error);
        }
    }

    // MARK: - Replacing

    /// <summary>
    /// A name for the new copy while it's being written next to the item it will replace
    /// (macOS <c>FileSystemService.temporaryReplacementName</c>). Visible on purpose: if the app
    /// dies part way, whatever is left can be seen and deleted. The extension stays last
    /// because some servers judge an upload by it.
    /// </summary>
    public static string TemporaryReplacementName(string name)
    {
        var tag = Guid.NewGuid().ToString("N")[..8];
        var dot = name.LastIndexOf('.');
        var (stem, extension) = dot > 0 ? (name[..dot], name[(dot + 1)..]) : (name, string.Empty);

        // Leaves room in the 255 characters most file systems allow for a name.
        var root = stem.Length > 150 ? stem[..150] : stem;
        var temporary = $"{root}.filefluss-part-{tag}";
        return extension.Length == 0 ? temporary : $"{temporary}.{extension}";
    }

    /// <summary>
    /// Replaces the item at <paramref name="existingPath"/> with one <paramref name="write"/>
    /// creates, without ever leaving neither (macOS <c>CloudProvider.replacingItem</c>).
    /// <paramref name="write"/> gets a temporary path beside the old item and returns where the
    /// new one landed (an exported document gains an extension). Only once it has finished does
    /// the old item go and the new one take its place, so a failed upload, a full account or a
    /// cancel leaves things as they were.
    /// </summary>
    /// <returns>The final path of the new item.</returns>
    internal static async Task<string> ReplaceAsync(
        FileProvider provider, string existingPath, string finalName, Func<string, Task<string>> write, CancellationToken ct)
    {
        var parent = provider.GetParentPath(existingPath);
        var temporaryName = TemporaryReplacementName(finalName);
        var temporaryPath = provider.CombinePath(parent, temporaryName);
        string landed = temporaryPath;
        try
        {
            landed = await write(temporaryPath).ConfigureAwait(false);
            ct.ThrowIfCancellationRequested();
            await DeleteExistingAsync(provider, existingPath, ct).ConfigureAwait(false);
        }
        catch
        {
            // Whichever step failed, the old item is still there.
            await TryDeleteQuietlyAsync(provider, landed).ConfigureAwait(false);
            if (landed != temporaryPath)
            {
                await TryDeleteQuietlyAsync(provider, temporaryPath).ConfigureAwait(false);
            }

            throw;
        }

        // "Report.filefluss-part-1a2b3c4d.docx" → "Report.docx": whatever the write appended stays.
        var landedName = provider.GetName(landed);
        var name = landedName.StartsWith(temporaryName, StringComparison.Ordinal)
            ? finalName + landedName[temporaryName.Length..]
            : finalName;
        try
        {
            // Past the point of no return: the old item is gone, so a cancel must not stop this.
            await provider.RenameItemAsync(landed, name, CancellationToken.None).ConfigureAwait(false);
        }
        catch (Exception e)
        {
            SupportLogger.Shared.Log($"Replacement {landed} couldn't be renamed to {name}: {e.Message}", "Transfer", LogLevel.Error);
            throw CloudProviderException.CommandFailed(
                L("The new copy of “{0}” was uploaded, but it couldn't be renamed and is still called “{1}”.", name, landedName), e);
        }

        return provider.CombinePath(parent, name);
    }

    private static async Task TryDeleteQuietlyAsync(FileProvider provider, string path)
    {
        try
        {
            if (provider.IsLocal)
            {
                // A half-written copy isn't worth a place in the Recycle Bin.
                await Task.Run(() => LocalFileProvider.DeletePermanently(path)).ConfigureAwait(false);
            }
            else
            {
                await provider.DeleteItemAsync(path, CancellationToken.None).ConfigureAwait(false);
            }
        }
        catch (Exception e) when (e is not OutOfMemoryException)
        {
            // Never written, or already gone: nothing to clean up.
        }
    }

    // MARK: - Tags

    // Tags are FileFluss's own record of an item (Services.TagStore), so they travel only if
    // the transfer takes them along. A transfer never fails over them: whatever goes wrong
    // here is logged and the files are where they were asked to be.

    /// <summary>The server moved or copied the item whole: its tags, and those of everything inside it, follow.</summary>
    private static void CarryTagsServerSide(TransferRequest request, ItemPlan plan, string targetPath)
    {
        if (Services.TagScope.For(request.Source) is not { } scope)
        {
            return;
        }

        try
        {
            var store = request.Tags ?? Services.TagStore.Shared;
            if (request.IsMove)
            {
                store.MoveSubtree(scope, plan.Item.Path, targetPath);
            }
            else
            {
                store.CopySubtree(scope, plan.Item.Path, scope, targetPath, replaceDestination: true);
            }
        }
        catch (Exception e)
        {
            SupportLogger.Shared.Log($"Tags of {plan.Item.Name} did not follow it: {e.Message}", "Tags", LogLevel.Error);
        }
    }

    /// <summary>
    /// A folder from a service with labels of its own (MEGA, kDrive): what is inside it may
    /// never have been listed in a panel, so the record knows nothing of it yet. The service is
    /// asked, folder by folder, and the record brought into step before the tags are carried.
    /// </summary>
    private static async Task LearnSourceLabelsAsync(TransferRequest request, ItemPlan plan, CancellationToken ct)
    {
        var source = request.Source;
        var support = source.NativeTagSupport;
        if (support == Services.NativeTagSupport.None || !plan.Item.IsDirectory || plan.Tree is null ||
            Services.TagScope.For(source) is not { } scope)
        {
            return;
        }

        try
        {
            var store = request.Tags ?? Services.TagStore.Shared;
            var byFolder = plan.Tree.GroupBy(e => source.GetParentPath(e.Item.Path), StringComparer.Ordinal);
            foreach (var folder in byFolder)
            {
                var native = await source.NativeTagsAsync(folder.Key, ct).ConfigureAwait(false);
                foreach (var entry in folder)
                {
                    var stored = store.Tags(scope, entry.Item.Path);
                    var outcome = Services.NativeTagSync.Reconcile(
                        stored,
                        native.TryGetValue(entry.Item.Path, out var labels) ? labels : FileTags.None,
                        support,
                        pending: false,
                        FileTags.Standard);
                    if (!outcome.Tags.SameAs(stored))
                    {
                        store.SetTags(scope, entry.Item.Path, outcome.Tags, entry.Item.Id);
                    }
                }
            }
        }
        catch (Exception e) when (e is not OperationCanceledException)
        {
            SupportLogger.Shared.Log($"Labels inside {plan.Item.Name} could not be read: {e.Message}", "Tags", LogLevel.Error);
        }
    }

    /// <summary>
    /// The bytes travelled. The copy takes the source's tags and keeps any it already had: a
    /// sync that refreshes a file must not take off the tag someone gave it on the other side.
    /// </summary>
    private static void CarryTags(TransferRequest request, ItemPlan plan, string targetPath, IReadOnlyList<Arrival> arrivals)
    {
        if (Services.TagScope.For(request.Source) is not { } from || Services.TagScope.For(request.Destination) is not { } to)
        {
            return;
        }

        try
        {
            var store = request.Tags ?? Services.TagStore.Shared;

            // The item and what is inside it, by position in the tree, and each file again by
            // where it actually landed: a name that isn't legal at the destination was changed
            // on the way, and a downloaded document may have gained an extension.
            store.CopyArrivals(from, plan.Item.Path, to, targetPath, arrivals.Select(a => (a.SourcePath, a.DestinationPath)));
        }
        catch (Exception e)
        {
            SupportLogger.Shared.Log($"Tags of {plan.Item.Name} did not follow it: {e.Message}", "Tags", LogLevel.Error);
        }
    }

    /// <summary>After a move by bytes: what was deleted at the source is forgotten, and only that.</summary>
    private static void ForgetMovedSourceTags(TransferRequest request, ItemPlan plan, IReadOnlyList<Arrival> arrivals)
    {
        if (Services.TagScope.For(request.Source) is not { } scope)
        {
            return;
        }

        try
        {
            var store = request.Tags ?? Services.TagStore.Shared;
            if (request.Source.IsLocal && plan.Item.IsDirectory && Directory.Exists(plan.Item.Path))
            {
                // Something stayed behind in the folder (saved into it while it travelled).
                store.RemoveSubtrees(scope, arrivals.Select(a => a.SourcePath));
                return;
            }

            store.RemoveSubtree(scope, plan.Item.Path);
        }
        catch (Exception e)
        {
            SupportLogger.Shared.Log($"Tags of {plan.Item.Name} were not cleared at its old place: {e.Message}", "Tags", LogLevel.Error);
        }
    }

    // MARK: - Byte copies

    /// <summary>A file this transfer wrote, for verifying a move before its source goes.</summary>
    private sealed record Arrival(string SourcePath, string DestinationPath, long ExpectedSize);

    /// <summary>One thing that didn't arrive: its name, when there is one, and why.</summary>
    internal sealed record CopyFailure(string? Name, string Reason)
    {
        public override string ToString() => Name is null ? Reason : $"{Name}: {Reason}";
    }

    /// <summary>
    /// "1 of 96 files failed: “Report.docx”", then the reason on a line of its own, as on the
    /// Mac. A lone file that failed is just the reason.
    /// </summary>
    internal static string FailureSummary(IReadOnlyList<CopyFailure> failures, int fileCount, bool isFolder)
    {
        var first = failures[0];
        if (!isFolder && failures.Count == 1)
        {
            return first.Reason;
        }

        var count = L("{0} of {1} files failed: {2}", failures.Count, Math.Max(1, Math.Max(fileCount, failures.Count)), first.Name is { } name ? L("“{0}”", name) : first.Reason);
        return first.Name is null ? count : count + "\n" + first.Reason;
    }

    /// <summary>
    /// What a copy wrote and what failed. Files of one folder finish in any order, so they
    /// report through <see cref="AddFailure"/> and <see cref="AddArrival"/>; the lists are read
    /// once everything has finished.
    /// </summary>
    private sealed class CopyOutcome
    {
        private readonly Lock _gate = new();

        public List<CopyFailure> Failures { get; } = [];

        public List<Arrival> Arrivals { get; } = [];

        public void AddFailure(CopyFailure failure)
        {
            lock (_gate)
            {
                Failures.Add(failure);
            }
        }

        public void AddArrival(Arrival arrival)
        {
            lock (_gate)
            {
                Arrivals.Add(arrival);
            }
        }
    }

    /// <param name="fileSlots">The limit on files in flight when several travel at once; null copies one at a time.</param>
    private static async Task<CopyOutcome> CopyItemAsync(
        TransferRequest request,
        ItemPlan plan,
        string targetPath,
        Staging? staging,
        TransferSlots? fileSlots,
        TransferProgress progress,
        CancellationToken ct)
    {
        var destination = request.Destination;
        var outcome = new CopyOutcome();

        if (!plan.Item.IsDirectory)
        {
            var weight = SlotsFor(plan.Item);
            if (fileSlots is not null)
            {
                await fileSlots.WaitAsync(weight, ct).ConfigureAwait(false);
            }

            try
            {
                if (plan.Replace && plan.Existing is { } existing && (existing.IsDirectory || !destination.IsLocal))
                {
                    // A local file is overwritten by the staged copy only once that is complete
                    // (the old one survives a failure). Anywhere else the new copy is written
                    // beside the old item under a temporary name and swapped in when whole:
                    // deleting first lost the old version to any failed upload.
                    if (destination.CanVerifyArrivals)
                    {
                        Arrival? written = null;
                        var final = await ReplaceAsync(destination, existing.Path, plan.TargetName, async temporary =>
                        {
                            written = await CopyFileAsync(request, plan.Item, temporary, staging, progress, ct).ConfigureAwait(false);
                            return written.DestinationPath;
                        }, ct).ConfigureAwait(false);
                        outcome.Arrivals.Add(written! with { DestinationPath = final });
                        await RestampAfterRenameAsync(request, plan.Item, final, ct).ConfigureAwait(false);
                        return outcome;
                    }

                    // An upload that doesn't land where it was sent (WordPress files it under
                    // the month) can't be renamed into place; clear the way as before.
                    await DeleteExistingAsync(destination, existing.Path, ct).ConfigureAwait(false);
                }

                outcome.Arrivals.Add(await CopyFileAsync(request, plan.Item, targetPath, staging, progress, ct).ConfigureAwait(false));
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested)
            {
                throw;
            }
            catch (Exception e)
            {
                outcome.Failures.Add(new CopyFailure(null, Describe(e)));
            }
            finally
            {
                fileSlots?.Release(weight);
            }

            return outcome;
        }

        if (plan.Replace && plan.Existing is { IsDirectory: false } fileInTheWay)
        {
            if (destination.CanVerifyArrivals)
            {
                // A folder replacing a file: built beside it under a temporary name, swapped in
                // only when every file arrived.
                try
                {
                    var built = string.Empty;
                    var final = await ReplaceAsync(destination, fileInTheWay.Path, plan.TargetName, async temporary =>
                    {
                        built = temporary;
                        await CopyTreeAsync(request, plan, temporary, staging, fileSlots, progress, outcome, ct).ConfigureAwait(false);
                        if (outcome.Failures.Count > 0)
                        {
                            throw CloudProviderException.CommandFailed(outcome.Failures[0].ToString());
                        }

                        return temporary;
                    }, ct).ConfigureAwait(false);

                    // What arrived did so under the temporary folder, which now has its real name.
                    var written = outcome.Arrivals.ToList();
                    outcome.Arrivals.Clear();
                    foreach (var arrival in written)
                    {
                        outcome.Arrivals.Add(arrival with { DestinationPath = final + arrival.DestinationPath[built.Length..] });
                    }

                    await RestampAfterRenameAsync(request, plan.Item, final, ct).ConfigureAwait(false);
                }
                catch (OperationCanceledException) when (ct.IsCancellationRequested)
                {
                    throw;
                }
                catch (Exception e)
                {
                    if (outcome.Failures.Count == 0)
                    {
                        outcome.Failures.Add(new CopyFailure(null, Describe(e)));
                    }

                    // The new folder was taken away again and the file is back: nothing arrived,
                    // so this is a failure, not an incomplete folder.
                    outcome.Arrivals.Clear();
                }

                return outcome;
            }

            await DeleteExistingAsync(destination, fileInTheWay.Path, ct).ConfigureAwait(false);
        }

        await CopyTreeAsync(request, plan, targetPath, staging, fileSlots, progress, outcome, ct).ConfigureAwait(false);
        return outcome;
    }

    /// <summary>Some servers count a rename as a change; the copy keeps the source's date all the same.</summary>
    private static async Task RestampAfterRenameAsync(TransferRequest request, CloudFileItem item, string path, CancellationToken ct)
    {
        if (request.PreserveModificationDates && item.HasKnownModificationDate && !request.Destination.IsLocal)
        {
            await TryStampAsync(request.Destination, path, item.ModificationDate, ct).ConfigureAwait(false);
        }
    }

    /// <summary>
    /// Copies a top-level folder's tree to <paramref name="targetPath"/>, recording what arrived
    /// and what failed on <paramref name="outcome"/>.
    ///
    /// <para>The tree is gone through in order, and every folder is created on the way, before
    /// anything inside it. With <paramref name="fileSlots"/> the files then travel several at a
    /// time (a large one alone), and each folder listed or created here takes a place too;
    /// names are settled here, in order, so a file's place never depends on which of its
    /// neighbours finished first. Nothing started outlives this call.</para>
    /// </summary>
    private static async Task CopyTreeAsync(
        TransferRequest request,
        ItemPlan plan,
        string targetPath,
        Staging? staging,
        TransferSlots? fileSlots,
        TransferProgress progress,
        CopyOutcome outcome,
        CancellationToken ct)
    {
        var destination = request.Destination;

        // A folder listed or created takes one of the places the files share.
        Task<T> Request<T>(Func<Task<T>> request) => fileSlots is null ? request() : fileSlots.RunAsync(request, ct);
        Task CreateFolderAsync(string path) => Request(async () =>
        {
            await destination.CreateDirectoryAsync(path, ct).ConfigureAwait(false);
            return true;
        });

        // Folders merge into an existing folder of the same name, as Explorer does.
        await CreateFolderAsync(targetPath).ConfigureAwait(false);
        var createdFolders = new Dictionary<string, string>(StringComparer.Ordinal) { [string.Empty] = targetPath };

        // Per destination folder: what was there before (listed lazily, and only for folders
        // that existed — a merge), and what this transfer has put there so far.
        var matcher = MatcherFor(destination);
        var fresh = new HashSet<string>(StringComparer.Ordinal);
        if (!NeedsMerge(plan))
        {
            fresh.Add(targetPath);
        }

        var existingIn = new Dictionary<string, Dictionary<string, CloudFileItem>>(StringComparer.Ordinal);
        var placedIn = new Dictionary<string, HashSet<string>>(StringComparer.Ordinal);
        var files = new Lanes(fileSlots);

        try
        {
            foreach (var entry in plan.Tree ?? [])
            {
                ct.ThrowIfCancellationRequested();
                if (!createdFolders.TryGetValue(entry.ParentKey, out var parentPath))
                {
                    outcome.AddFailure(new CopyFailure(entry.Item.Name, L("Item not found: {0}", entry.ParentKey)));
                    continue;
                }

                string name, path;
                CloudFileItem? clash = null;
                try
                {
                    if (!existingIn.TryGetValue(parentPath, out var before))
                    {
                        before = new Dictionary<string, CloudFileItem>(matcher);
                        if (!fresh.Contains(parentPath))
                        {
                            foreach (var child in await Request(() => ListOrEmptyAsync(destination, parentPath, ct)).ConfigureAwait(false))
                            {
                                before.TryAdd(child.Name, child);
                            }
                        }

                        existingIn[parentPath] = before;
                    }

                    if (!placedIn.TryGetValue(parentPath, out var placed))
                    {
                        placed = new HashSet<string>(matcher);
                        placedIn[parentPath] = placed;
                    }

                    name = NeedsLocalName(request) ? SafeLocalPath.FileName(entry.Item.Name) : entry.Item.Name;
                    if (!destination.IsLocal && CloudPath.IsTraversalName(name))
                    {
                        // Its children are skipped too: their parent key never gets a created folder.
                        outcome.AddFailure(new CopyFailure(entry.Item.Name, SafeLocalPath.UnsafeName(name).Message));
                        continue;
                    }

                    if (placed.Contains(name))
                    {
                        // Another entry of this folder already landed on this name (case folding,
                        // Unicode form, or characters Windows can't hold): number this one.
                        var taken = new HashSet<string>(placed, matcher);
                        taken.UnionWith(before.Keys);
                        name = UniqueName(name, taken);
                    }
                    else if (before.TryGetValue(name, out clash) && clash.IsDirectory == entry.Item.IsDirectory)
                    {
                        // Merging: land on the existing item's own spelling (see the top level).
                        name = clash.Name;
                    }

                    placed.Add(name);
                    path = destination.CombinePath(parentPath, name);
                    if (entry.Item.IsDirectory)
                    {
                        await CreateFolderAsync(path).ConfigureAwait(false);
                        createdFolders[entry.Key] = path;
                        if (clash is null)
                        {
                            fresh.Add(path);
                        }

                        continue;
                    }
                }
                catch (OperationCanceledException) when (ct.IsCancellationRequested)
                {
                    throw;
                }
                catch (Exception e)
                {
                    // A folder that couldn't be created never enters createdFolders, so its
                    // children fail with "not found" rather than landing somewhere else.
                    outcome.AddFailure(new CopyFailure(entry.Item.Name, Describe(e)));
                    continue;
                }

                var (file, fileName, filePath, inTheWay) = (entry.Item, name, path, clash);
                await files.RunAsync(() => CopyTreeFileAsync(request, file, fileName, filePath, inTheWay, staging, progress, outcome, ct), SlotsFor(file), ct).ConfigureAwait(false);
            }
        }
        catch
        {
            await files.SettleAsync().ConfigureAwait(false);
            throw;
        }

        await files.AllAsync().ConfigureAwait(false);

        // Last, once nothing more is written into it.
        if (request.PreserveModificationDates && plan.Item.HasKnownModificationDate)
        {
            await TryStampAsync(destination, targetPath, plan.Item.ModificationDate, ct).ConfigureAwait(false);
        }
    }

    /// <summary>One file of a folder's tree, to the name and place <see cref="CopyTreeAsync"/> settled for it.</summary>
    private static async Task CopyTreeFileAsync(
        TransferRequest request,
        CloudFileItem item,
        string name,
        string path,
        CloudFileItem? clash,
        Staging? staging,
        TransferProgress progress,
        CopyOutcome outcome,
        CancellationToken ct)
    {
        var destination = request.Destination;
        try
        {
            if (clash is { IsDirectory: false } && !destination.IsLocal)
            {
                // Merging into an existing cloud folder: providers that keep duplicates
                // would end up with two, so the new copy is written beside the old one
                // and swapped in once complete.
                if (destination.CanVerifyArrivals)
                {
                    Arrival? written = null;
                    var final = await ReplaceAsync(destination, clash.Path, name, async temporary =>
                    {
                        written = await CopyFileAsync(request, item, temporary, staging, progress, ct).ConfigureAwait(false);
                        return written.DestinationPath;
                    }, ct).ConfigureAwait(false);
                    outcome.AddArrival(written! with { DestinationPath = final });
                    await RestampAfterRenameAsync(request, item, final, ct).ConfigureAwait(false);
                    return;
                }

                await DeleteExistingAsync(destination, clash.Path, ct).ConfigureAwait(false);
            }

            outcome.AddArrival(await CopyFileAsync(request, item, path, staging, progress, ct).ConfigureAwait(false));
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested)
        {
            throw;
        }
        catch (Exception e)
        {
            outcome.AddFailure(new CopyFailure(item.Name, Describe(e)));
        }
    }

    /// <summary>Clears the item a "Replace" overwrites. Already gone (a retried fallback, another client) is fine.</summary>
    private static async Task DeleteExistingAsync(FileProvider provider, string path, CancellationToken ct)
    {
        try
        {
            await provider.DeleteItemAsync(path, ct).ConfigureAwait(false);
        }
        catch (CloudProviderException e) when (e.Kind == CloudErrorKind.NotFound)
        {
        }
    }

    /// <returns>Where the file landed and how big it should be there (-1 when unknowable, as for an exported document).</returns>
    private static async Task<Arrival> CopyFileAsync(
        TransferRequest request,
        CloudFileItem item,
        string targetPath,
        Staging? staging,
        TransferProgress progress,
        CancellationToken ct)
    {
        // Other files may be on their way beside this one: it keeps its own byte count, and
        // leaves the list of files in flight however it ends.
        var file = progress.StartFile(item.Name, item.Size);
        var completed = false;
        try
        {
            var arrival = await CopyFileBytesAsync(request, item, targetPath, staging, progress, file, ct).ConfigureAwait(false);
            completed = true;
            return arrival;
        }
        finally
        {
            progress.FinishFile(file, completed);
        }
    }

    private static async Task<Arrival> CopyFileBytesAsync(
        TransferRequest request,
        CloudFileItem item,
        string targetPath,
        Staging? staging,
        TransferProgress progress,
        TransferFile file,
        CancellationToken ct)
    {
        var source = request.Source;
        var destination = request.Destination;
        var expectedSize = item.Size;

        if (destination is CloudProvider cloud && source.IsLocal)
        {
            CloudProviderException.EnforceUploadSizeLimit(item.Path, cloud.MaxUploadFileSize);
        }

        long reported = 0;
        if (source.IsLocal && destination.IsLocal)
        {
            await LocalFileProvider.CopyFileHandler(item.Path, targetPath, d => { reported += d; progress.AddDownloadBytes(file, d); }, ct).ConfigureAwait(false);
            progress.TopUp(upload: false, reported, item.Size);
        }
        else if (source.IsLocal)
        {
            await destination.UploadFileAsync(item.Path, targetPath, d => { Interlocked.Add(ref reported, d); progress.AddUploadBytes(file, d); }, ct).ConfigureAwait(false);
            progress.TopUp(upload: true, reported, item.Size);
        }
        else if (destination.IsLocal)
        {
            await source.DownloadFileAsync(item.Path, targetPath, d => { Interlocked.Add(ref reported, d); progress.AddDownloadBytes(file, d); }, ct).ConfigureAwait(false);
            progress.TopUp(upload: false, reported, item.Size);

            // An exported Google document lands as "<name>.docx"; stamp that file.
            var landed = DownloadedFile.Locate(targetPath);
            if (DownloadedFile.AddedExtension(targetPath, landed).Length > 0)
            {
                expectedSize = -1;
            }

            targetPath = landed;

            // Whatever comes down from an account came from someone else's server, as a
            // browser download does: SmartScreen and Protected View check it when opened
            // (macOS 1.6 quarantines every download for Gatekeeper the same way). An archive
            // panel is no server: its files carry the mark only when the archive itself does,
            // which the archive provider has already applied — as Extract does. Marking every
            // file out of a local, unmarked zip opened Office documents in Protected View.
            if (source is not Archives.ArchiveProvider)
            {
                MarkOfTheWeb.Apply(landed);
            }
        }
        else if (ReferenceEquals(source, destination) && await TryServerSideFileCopyAsync(source, item, targetPath, ct).ConfigureAwait(false))
        {
            // A same-account file inside a merge: the server copied it.
        }
        else
        {
            // Cloud → cloud: stage locally, then upload. Every byte travels twice. Normally the
            // file was downloaded ahead, while the previous one went up.
            int? prefetched = staging?.Prefetcher is not null && staging.Indexes.TryGetValue(item, out var slot) ? slot : null;
            var requested = SafeLocalPath.Destination(Guid.NewGuid().ToString("N") + "-" + item.Name, staging?.Directory ?? StagingLocation.StagingDirectory("transfer"));
            var staged = requested;
            try
            {
                progress.SetPhase(TransferPhase.Downloading);
                if (prefetched is { } index)
                {
                    staged = await staging!.Prefetcher!.TakeAsync(index, ct).ConfigureAwait(false);
                    requested = SafeLocalPath.Destination(item.Name, Path.GetDirectoryName(staged)!);
                }
                else
                {
                    await source.DownloadFileAsync(item.Path, requested, d => { Interlocked.Add(ref reported, d); progress.AddDownloadBytes(file, d); }, ct).ConfigureAwait(false);
                    progress.TopUp(upload: false, reported, item.Size);
                    staged = DownloadedFile.Locate(requested);
                }

                // A Google document arrives exported ("<name>.docx"); it travels on under that name.
                var added = DownloadedFile.AddedExtension(requested, staged);
                if (added.Length > 0)
                {
                    expectedSize = -1;
                    if (!targetPath.EndsWith(added, StringComparison.OrdinalIgnoreCase))
                    {
                        targetPath += added;
                    }
                }

                if (item.HasKnownModificationDate)
                {
                    // Some providers (Nextcloud's X-OC-Mtime) carry the local mtime through upload.
                    TrySetLocalDate(staged, item.ModificationDate);
                }

                if (destination is CloudProvider cloudDestination)
                {
                    CloudProviderException.EnforceUploadSizeLimit(staged, cloudDestination.MaxUploadFileSize);
                }

                progress.SetPhase(TransferPhase.Uploading);
                long uploaded = 0;
                await destination.UploadFileAsync(staged, targetPath, d => { Interlocked.Add(ref uploaded, d); progress.AddUploadBytes(file, d); }, ct).ConfigureAwait(false);
                progress.TopUp(upload: true, uploaded, item.Size);
            }
            finally
            {
                if (prefetched is { } index)
                {
                    staging!.Prefetcher!.Release(index);
                }

                TryDeleteFile(staged);
                TryDeleteFile(requested);
                progress.SetPhase(TransferPhase.Downloading);
            }
        }

        if (request.PreserveModificationDates && item.HasKnownModificationDate)
        {
            await TryStampAsync(destination, targetPath, item.ModificationDate, ct).ConfigureAwait(false);
        }

        return new Arrival(item.Path, targetPath, expectedSize);
    }

    private static async Task<bool> TryServerSideFileCopyAsync(FileProvider provider, CloudFileItem item, string targetPath, CancellationToken ct)
    {
        try
        {
            await provider.CopyItemAsync(item.Path, targetPath, ct).ConfigureAwait(false);
            return true;
        }
        catch (CloudProviderException e) when (e.Kind == CloudErrorKind.NotImplemented)
        {
            return false;
        }
    }

    private static async Task TryStampAsync(FileProvider destination, string path, DateTimeOffset date, CancellationToken ct)
    {
        if (destination.IsLocal)
        {
            TrySetLocalDate(path, date);
            return;
        }

        try
        {
            await destination.SetModificationDateAsync(path, date, ct).ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
            throw;
        }
        catch (Exception)
        {
            // Best-effort: providers without the API keep the upload time.
        }
    }

    private static void TrySetLocalDate(string path, DateTimeOffset date)
    {
        try
        {
            if (File.Exists(path))
            {
                File.SetLastWriteTimeUtc(path, date.UtcDateTime);
            }
            else if (Directory.Exists(path))
            {
                Directory.SetLastWriteTimeUtc(path, date.UtcDateTime);
            }
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or ArgumentOutOfRangeException)
        {
        }
    }

    // MARK: - Move clean-up

    /// <summary>
    /// Checks every file a move wrote: present at the destination, and — where both sides know
    /// it — the size the source has. Returns the name of the first file that fails, or null.
    /// A local source is measured now, so a file that changed while it travelled fails too.
    /// </summary>
    private static async Task<string?> VerifyArrivalsAsync(TransferRequest request, IReadOnlyList<Arrival> arrivals, CancellationToken ct)
    {
        var source = request.Source;
        var destination = request.Destination;
        if (arrivals.Count == 0 || !destination.CanVerifyArrivals)
        {
            return null;
        }

        long Expected(Arrival arrival)
        {
            if (arrival.ExpectedSize < 0 || !source.IsLocal)
            {
                return arrival.ExpectedSize;
            }

            try
            {
                var info = new FileInfo(arrival.SourcePath);
                return info.Exists ? info.Length : -1;
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException)
            {
                return -1;
            }
        }

        if (destination.IsLocal)
        {
            return await Task.Run(() =>
            {
                foreach (var arrival in arrivals)
                {
                    var info = new FileInfo(arrival.DestinationPath);
                    var expected = Expected(arrival);
                    if (!info.Exists || (expected >= 0 && info.Length != expected))
                    {
                        return Path.GetFileName(arrival.DestinationPath);
                    }
                }

                return null;
            }, ct).ConfigureAwait(false);
        }

        // One listing per destination folder rather than one metadata call per file.
        var matcher = MatcherFor(destination);
        foreach (var folder in arrivals.GroupBy(a => destination.GetParentPath(a.DestinationPath), StringComparer.Ordinal))
        {
            var listed = new Dictionary<string, CloudFileItem>(matcher);
            try
            {
                foreach (var child in await destination.ListDirectoryAsync(folder.Key, ct).ConfigureAwait(false))
                {
                    listed.TryAdd(child.Name, child);
                }
            }
            catch (CloudProviderException e) when (e.Kind == CloudErrorKind.NotFound)
            {
            }

            foreach (var arrival in folder)
            {
                var name = destination.GetName(arrival.DestinationPath);
                if (!listed.TryGetValue(name, out var landed))
                {
                    // Listings can lag an upload by a moment; ask for the file itself.
                    try
                    {
                        landed = await destination.GetFileMetadataAsync(arrival.DestinationPath, ct).ConfigureAwait(false);
                    }
                    catch (CloudProviderException e) when (e.Kind == CloudErrorKind.NotFound)
                    {
                        return name;
                    }
                }

                var expected = Expected(arrival);
                if (landed.IsDirectory || (expected >= 0 && landed.Size >= 0 && landed.Size != expected))
                {
                    return name;
                }
            }
        }

        return null;
    }

    private static async Task DeleteSourceAsync(FileProvider source, ItemPlan plan, IReadOnlyList<Arrival> arrivals, CancellationToken ct)
    {
        var item = plan.Item;
        if (!source.IsLocal)
        {
            if (plan.Unreadable.Count > 0 && plan.Tree is { } walked)
            {
                await DeletePartlyMovedAsync(source, walked, plan.Unreadable, arrivals, ct).ConfigureAwait(false);
                return;
            }

            await source.DeleteItemAsync(item.Path, ct).ConfigureAwait(false);
            return;
        }

        // Explorer deletes a moved source outright once the copy is complete; sending it to
        // the Recycle Bin would make a move to another drive leave a second copy behind.
        if (!item.IsDirectory || plan.Tree is null)
        {
            await Task.Run(() => LocalFileProvider.DeletePermanently(item.Path), ct).ConfigureAwait(false);
            return;
        }

        // A folder goes file by file — only what was copied — and then each folder that is left
        // empty. Something saved into the folder while it travelled stays where it is instead
        // of being deleted uncopied.
        await Task.Run(() =>
        {
            foreach (var arrival in arrivals)
            {
                try
                {
                    LocalFileProvider.DeletePermanently(arrival.SourcePath);
                }
                catch (CloudProviderException e) when (e.Kind == CloudErrorKind.NotFound)
                {
                }
            }

            var folders = plan.Tree
                .Where(e => e.Item.IsDirectory)
                .OrderByDescending(e => e.Key.Count(c => c == '/'))
                .Select(e => e.Item)
                .Append(item);
            foreach (var folder in folders)
            {
                TryRemoveEmptyDirectory(folder);
            }
        }, ct).ConfigureAwait(false);
    }

    /// <summary>
    /// A moved account folder of which some subfolders couldn't be read: deleting the folder
    /// would take them along uncopied. Each subfolder whose whole tree was read goes in one
    /// call; files sitting in a folder that also holds an unreadable part go one by one, and
    /// only if they arrived. The unreadable folders and every folder above them stay.
    /// </summary>
    private static async Task DeletePartlyMovedAsync(FileProvider source, List<TreeEntry> tree, List<(string Key, string Reason)> unreadable, IReadOnlyList<Arrival> arrivals, CancellationToken ct)
    {
        // An unreadable folder and all its ancestors are incomplete ("" is the moved folder).
        var incomplete = new HashSet<string>(StringComparer.Ordinal) { string.Empty };
        foreach (var (key, _) in unreadable)
        {
            var current = key;
            while (current.Length > 0)
            {
                incomplete.Add(current);
                var slash = current.LastIndexOf('/');
                current = slash >= 0 ? current[..slash] : string.Empty;
            }
        }

        var arrived = new HashSet<string>(arrivals.Select(a => a.SourcePath), StringComparer.Ordinal);
        foreach (var entry in tree.Where(e => incomplete.Contains(e.ParentKey)))
        {
            ct.ThrowIfCancellationRequested();
            if (entry.Item.IsDirectory ? incomplete.Contains(entry.Key) : !arrived.Contains(entry.Item.Path))
            {
                continue;
            }

            try
            {
                await source.DeleteItemAsync(entry.Item.Path, ct).ConfigureAwait(false);
            }
            catch (CloudProviderException e) when (e.Kind == CloudErrorKind.NotFound)
            {
            }
        }
    }

    private static void TryRemoveEmptyDirectory(CloudFileItem folder)
    {
        try
        {
            // A junction is removed as a link (its target is not this move's to delete); a real
            // folder only when nothing is left in it.
            if (folder.IsSymlink || !Directory.EnumerateFileSystemEntries(folder.Path).Any())
            {
                Directory.Delete(folder.Path, recursive: false);
            }
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
        }
    }

    // MARK: - Tree walking

    /// <summary>One file or folder under a top-level folder, keyed by its relative path.</summary>
    internal sealed record TreeEntry(CloudFileItem Item, string Key, string ParentKey);

    private sealed class ItemPlan(CloudFileItem item, string targetName, bool replace, CloudFileItem? existing)
    {
        public CloudFileItem Item { get; } = item;

        public string TargetName { get; } = targetName;

        public bool Replace { get; } = replace;

        public CloudFileItem? Existing { get; } = existing;

        /// <summary>Folders and files beneath a top-level folder, parents before children.</summary>
        public List<TreeEntry>? Tree { get; set; }

        /// <summary>
        /// Subfolders that couldn't be listed (relative key, reason): left out of the copy and
        /// reported as failed, and — in a move — left at the source with their parents.
        /// </summary>
        public List<(string Key, string Reason)> Unreadable { get; } = [];

        /// <summary>The Cryptomator vaults in the tree, by the key of their folder; "" is the item itself.</summary>
        public IReadOnlyList<string> Vaults { get; set; } = [];

        /// <summary>The request with both sides as this item's vaults need them (see <see cref="WalkPlanAsync"/>).</summary>
        public TransferRequest? AsStored { get; set; }

        /// <summary>Why the top-level folder itself couldn't be listed; the item then fails on its own.</summary>
        public string? WalkFailure { get; set; }
    }

    /// <summary>
    /// The tree beneath <paramref name="root"/>. A subfolder that can't be listed (no
    /// permission, a listing the server refuses) is recorded in <paramref name="unreadable"/>
    /// and left out — never read as empty — so the rest still copies; one unreadable folder
    /// deep in a tree used to fail the whole transfer before anything was written. The root's
    /// own listing failing throws: there is nothing to copy then.
    ///
    /// <para>Only transfers walk like this. Sync enumerates on its own and still refuses to
    /// plan when a folder can't be read (a Mirror must never take "unreadable" for "empty").</para>
    /// </summary>
    /// <summary>Folder listings a plan's walk keeps in flight; as many as a virtual-files tree uses.</summary>
    private const int ParallelWalkListings = 4;

    /// <summary>
    /// Every entry beneath <paramref name="root"/>, breadth first. Up to
    /// <see cref="ParallelWalkListings"/> folders are listed at once ("Preparing…" for a cloud
    /// tree with thousands of folders took folders × round trips), but their results are taken
    /// in queue order, so the entries — and every parent before its children — come out as
    /// they did one listing at a time.
    /// </summary>
    internal static async Task<List<TreeEntry>> WalkAsync(FileProvider provider, CloudFileItem root, List<(string Key, string Reason)> unreadable, CancellationToken ct)
    {
        var entries = new List<TreeEntry>();
        HashSet<TreeEntry>? leftOut = null;
        var folders = new List<WalkFolder> { new(root.Path, string.Empty, null) };
        var started = 0;
        for (var next = 0; next < folders.Count; next++)
        {
            ct.ThrowIfCancellationRequested();
            while (started < folders.Count && started - next < ParallelWalkListings)
            {
                var folder = folders[started++];
                folder.Listing = ListForWalkAsync(provider, folder.Path, ct);
            }

            var (path, key, folderEntry) = (folders[next].Path, folders[next].Key, folders[next].Entry);
            var (children, error) = await folders[next].Listing!.ConfigureAwait(false);
            folders[next].Listing = null;
            if (error is not null)
            {
                if (folderEntry is null || (error is OperationCanceledException && ct.IsCancellationRequested))
                {
                    System.Runtime.ExceptionServices.ExceptionDispatchInfo.Capture(error).Throw();
                }

                // Not created empty at the destination, and not counted.
                unreadable.Add((key, Describe(error)));
                (leftOut ??= []).Add(folderEntry!);
                SupportLogger.Shared.Log($"Transfer: {path} can't be read and is left out: {error.Message}", "Transfer", LogLevel.Notice);
                continue;
            }

            // In Explorer's order, so a folder's files go across (and show under the bar) as
            // "01", "02", … rather than as the volume or server lists them (macOS sorts the same).
            foreach (var child in children!.OrderBy(c => c.Name, StorageTreeBuilder.NameComparer))
            {
                // Junctions and symlinked folders are copied as what they point to only one
                // level deep — following them recursively can loop forever.
                var childKey = key.Length == 0 ? child.Name : key + "/" + child.Name;
                var entry = new TreeEntry(child, childKey, key);
                entries.Add(entry);
                if (child.IsDirectory && !(provider.IsLocal && child.IsSymlink))
                {
                    folders.Add(new WalkFolder(child.Path, childKey, entry));
                }
            }
        }

        return leftOut is null ? entries : entries.Where(e => !leftOut.Contains(e)).ToList();
    }

    /// <summary>
    /// Walks a top-level folder, and settles how the Cryptomator vaults in it travel from one
    /// place on an account to another: as they are stored, whether they are locked or open on
    /// either side. The files taken out of an open vault, and whatever comes down to this PC,
    /// are read through it as ever.
    /// </summary>
    private static async Task<List<TreeEntry>> WalkPlanAsync(TransferRequest request, ItemPlan plan, CancellationToken ct)
    {
        if (request.Source is not CloudProvider source || request.Destination is not CloudProvider destination || destination.IsLocal)
        {
            return await WalkAsync(request.Source, plan.Item, plan.Unreadable, ct).ConfigureAwait(false);
        }

        var reader = Cryptomator.CryptomatorOverlayProvider.KeepingVaultsEncrypted(source, plan.Item.Path);
        var tree = await WalkAsync(reader, plan.Item, plan.Unreadable, ct).ConfigureAwait(false);
        plan.Vaults = tree
            .GroupBy(e => e.ParentKey, StringComparer.Ordinal)
            .Where(folder => Cryptomator.CryptomatorVaultProvider.LooksLikeVault(folder.Select(e => e.Item)))
            .Select(folder => folder.Key)
            .ToList();

        var targetPath = destination.CombinePath(request.DestinationPath, plan.TargetName);
        var arriving = plan.Vaults.Select(key => PathOf(destination, targetPath, key)).ToList();
        if (ReferenceEquals(source, destination))
        {
            // Still one provider on both sides: the service copies the files itself where it can.
            var account = Cryptomator.CryptomatorOverlayProvider.KeepingVaultsEncrypted(source, [plan.Item.Path, .. arriving]);
            plan.AsStored = request with { Source = account, Destination = account };
        }
        else
        {
            plan.AsStored = request with { Source = reader, Destination = Cryptomator.CryptomatorOverlayProvider.KeepingVaultsEncrypted(destination, arriving) };
        }

        return tree;
    }

    /// <summary>The path of a tree's folder below <paramref name="root"/>.</summary>
    private static string PathOf(FileProvider provider, string root, string key)
        => key.Split('/', StringSplitOptions.RemoveEmptyEntries).Aggregate(root, provider.CombinePath);

    private static bool HoldsUnreadable(ItemPlan plan, string key)
        => plan.Unreadable.Any(u => key.Length == 0 || Cryptomator.CryptomatorVaultProvider.IsInFolder(u.Key, key));

    /// <summary>
    /// Folders merge into one of the same name, but a vault only into a copy of itself: in
    /// another vault its files would replace the key that opens the ones there, and between
    /// ordinary files it would hide them. Returns the name of the first vault that has to stay away.
    /// </summary>
    private static async Task<string?> VaultThatCannotMergeAsync(TransferRequest request, ItemPlan plan, string targetPath, CancellationToken ct)
    {
        const string Config = Cryptomator.CryptomatorVaultConfig.FileName;
        foreach (var key in plan.Vaults)
        {
            var there = PathOf(request.Destination, targetPath, key);
            var existing = await ListOrEmptyAsync(request.Destination, there, ct).ConfigureAwait(false);
            if (existing.Count == 0)
            {
                continue;
            }

            var isCopy = false;
            if (existing.Any(i => !i.IsDirectory && i.Name == Config))
            {
                using var scratch = new Cryptomator.CryptomatorVaultProvider.ScratchFolder();
                var (ours, theirs) = (scratch.File("ours"), scratch.File("theirs"));
                await request.Source.DownloadFileAsync(PathOf(request.Source, plan.Item.Path, key + "/" + Config), ours, null, ct).ConfigureAwait(false);
                await request.Destination.DownloadFileAsync(request.Destination.CombinePath(there, Config), theirs, null, ct).ConfigureAwait(false);
                var configs = await Task.WhenAll(File.ReadAllBytesAsync(ours, ct), File.ReadAllBytesAsync(theirs, ct)).ConfigureAwait(false);
                isCopy = configs[0].SequenceEqual(configs[1]);
            }

            if (!isCopy)
            {
                return request.Destination.GetName(there);
            }
        }

        return null;
    }

    /// <summary>One folder of a walk, and its listing once asked for.</summary>
    private sealed class WalkFolder(string path, string key, TreeEntry? entry)
    {
        public string Path { get; } = path;

        public string Key { get; } = key;

        public TreeEntry? Entry { get; } = entry;

        public Task<(IReadOnlyList<CloudFileItem>? Children, Exception? Error)>? Listing { get; set; }
    }

    /// <summary>A listing that never throws: its failure comes back to be handled in walk order, and is never left unobserved.</summary>
    private static async Task<(IReadOnlyList<CloudFileItem>? Children, Exception? Error)> ListForWalkAsync(FileProvider provider, string path, CancellationToken ct)
    {
        try
        {
            return (await provider.ListDirectoryAsync(path, ct).ConfigureAwait(false), null);
        }
        catch (Exception e)
        {
            return (null, e);
        }
    }

    /// <summary>Each unreadable part of a folder as its own failed item ("Folder\Sub\Locked"), with its reason.</summary>
    private static void RecordUnreadable(TransferRequest request, TransferProgress progress, ItemPlan plan)
    {
        foreach (var (key, reason) in plan.Unreadable)
        {
            var relative = request.Source.IsLocal ? key.Replace('/', Path.DirectorySeparatorChar) : key;
            var separator = request.Source.IsLocal ? Path.DirectorySeparatorChar : '/';
            progress.RecordFailure(plan.Item.Name + separator + relative, reason);
        }
    }

    private static async Task<IReadOnlyList<CloudFileItem>> ListOrEmptyAsync(FileProvider provider, string path, CancellationToken ct)
    {
        try
        {
            return await provider.ListDirectoryAsync(path, ct).ConfigureAwait(false);
        }
        catch (CloudProviderException e) when (e.Kind == CloudErrorKind.NotFound)
        {
            return [];
        }
    }

    private static bool IsSelfOrDescendant(FileProvider provider, CloudFileItem item, string destinationPath)
    {
        if (!item.IsDirectory)
        {
            return false;
        }

        if (provider.IsLocal)
        {
            var source = Path.TrimEndingDirectorySeparator(Path.GetFullPath(item.Path));
            var target = Path.TrimEndingDirectorySeparator(Path.GetFullPath(destinationPath));
            return target.Equals(source, StringComparison.OrdinalIgnoreCase) ||
                   target.StartsWith(source + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase);
        }

        return CloudPath.IsWithin(destinationPath, item.Path);
    }

    /// <summary>Whether <paramref name="path"/> sits somewhere below <paramref name="folder"/>.</summary>
    private static bool IsInside(FileProvider provider, string path, string folder)
    {
        if (provider.IsLocal)
        {
            var parent = Path.TrimEndingDirectorySeparator(Path.GetFullPath(folder)) + Path.DirectorySeparatorChar;
            return Path.GetFullPath(path).StartsWith(parent, StringComparison.OrdinalIgnoreCase);
        }

        return !PathsEqual(provider, path, folder) && CloudPath.IsWithin(path, folder);
    }

    private static bool PathsEqual(FileProvider provider, string a, string b)
        => provider.IsLocal
            ? string.Equals(Path.TrimEndingDirectorySeparator(a), Path.TrimEndingDirectorySeparator(b), StringComparison.OrdinalIgnoreCase)
            : CloudPath.Normalize(a) == CloudPath.Normalize(b);

    private static void TryDeleteFile(string path)
    {
        try
        {
            File.Delete(path);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
        }
    }

    private static void TryDeleteDirectory(string path)
    {
        try
        {
            Directory.Delete(path, recursive: true);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
        }
    }
}
