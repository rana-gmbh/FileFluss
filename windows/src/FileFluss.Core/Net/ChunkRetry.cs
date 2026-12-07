// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using FileFluss.Core.Diagnostics;
using FileFluss.Core.Providers;

namespace FileFluss.Core.Net;

/// <summary>
/// Retries one chunk (or part, or shard) of an upload through a passing failure, so a single
/// 429, 5xx or dropped connection no longer throws away a multi-gigabyte upload and starts it
/// again from zero. <see cref="TransientRetryHandler"/> deliberately never replays a body
/// streamed from a file; this is the provider-side loop that owns those.
///
/// <list type="bullet">
/// <item>At most <see cref="MaxAttempts"/> attempts per chunk, waiting 1 s, then 2 s — or as long
/// as a 429/503's <c>Retry-After</c> asks. A longer wait than <see cref="MaxRetryAfter"/> isn't
/// slept through: the error goes back to the caller.</item>
/// <item>Passing failures are a broken connection, HTTP 408, 429, 500, 502, 503, 504, and
/// whatever the provider marks with <see cref="Transient"/>. Every other status (400, 401, 403,
/// 404, 409, 413, 507…) means a real problem and fails at once.</item>
/// <item>A request the shared <see cref="TransientRetryHandler"/> already went round with (a body
/// held in memory) isn't retried again here.</item>
/// </list>
///
/// The attempt callback gets its number (1, 2, 3), so a resumable protocol can ask the server
/// where to continue before it sends again.
/// </summary>
internal static class ChunkRetry
{
    public const int MaxAttempts = 3;

    public static readonly TimeSpan MaxRetryAfter = TimeSpan.FromSeconds(60);

    private const string StatusKey = "FileFluss.ChunkRetry.Status";
    private const string RetryAfterKey = "FileFluss.ChunkRetry.RetryAfter";
    private const string TransientKey = "FileFluss.ChunkRetry.Transient";

    /// <summary>
    /// Runs <paramref name="attempt"/> until it succeeds, fails for good, or has run
    /// <see cref="MaxAttempts"/> times; the last error is the one thrown.
    /// </summary>
    /// <param name="delay">The provider's injectable delay, so tests don't sleep.</param>
    /// <param name="what">What the chunk is, for the support log ("chunk 3", "part @1048576").</param>
    public static async Task<T> RunAsync<T>(
        Func<int, Task<T>> attempt,
        Func<TimeSpan, CancellationToken, Task> delay,
        string what,
        string logCategory,
        CancellationToken cancellationToken)
    {
        for (var number = 1; ; number++)
        {
            cancellationToken.ThrowIfCancellationRequested();
            try
            {
                return await attempt(number).ConfigureAwait(false);
            }
            catch (Exception e) when (number < MaxAttempts && !cancellationToken.IsCancellationRequested && WaitBeforeRetry(e, number) is { } wait)
            {
                SupportLogger.Shared.Log($"{what} failed ({Describe(e)}), retrying in {wait.TotalSeconds:0.#} s (attempt {number + 1} of {MaxAttempts})", logCategory, LogLevel.Notice);
                await delay(wait, cancellationToken).ConfigureAwait(false);
            }
        }
    }

    /// <summary>Runs an attempt that returns nothing.</summary>
    public static Task RunAsync(
        Func<int, Task> attempt,
        Func<TimeSpan, CancellationToken, Task> delay,
        string what,
        string logCategory,
        CancellationToken cancellationToken)
        => RunAsync(
            async number =>
            {
                await attempt(number).ConfigureAwait(false);
                return true;
            },
            delay,
            what,
            logCategory,
            cancellationToken);

    /// <summary>
    /// Ties the error made from a failed chunk response to that response's status and
    /// <c>Retry-After</c>, so <see cref="RunAsync{T}"/> can tell a passing failure from a real one.
    /// </summary>
    public static TException FromResponse<TException>(TException error, HttpResponseMessage response)
        where TException : Exception
    {
        TransientRetryHandler.MarkAlreadyRetried(error, response);
        return FromStatus(error, (int)response.StatusCode, TransientRetryHandler.RetryAfter(response));
    }

    /// <summary>Ties an error to the HTTP status it came from, for protocols that only keep the status.</summary>
    public static TException FromStatus<TException>(TException error, int status, TimeSpan? retryAfter = null)
        where TException : Exception
    {
        error.Data[StatusKey] = status;
        if (retryAfter is { } wait)
        {
            error.Data[RetryAfterKey] = wait;
        }

        return error;
    }

    /// <summary>
    /// Marks an error the provider knows to be passing (MEGA's "try again", a server that
    /// accepted a chunk but committed none of it), optionally with how long to wait.
    /// </summary>
    public static TException Transient<TException>(TException error, TimeSpan? retryAfter = null)
        where TException : Exception
    {
        error.Data[TransientKey] = true;
        if (retryAfter is { } wait)
        {
            error.Data[RetryAfterKey] = wait;
        }

        return error;
    }

    /// <summary>Whether <paramref name="status"/> is a passing failure worth sending the chunk again for.</summary>
    public static bool IsTransientStatus(int status) => status is 408 or 429 or 500 or 502 or 503 or 504;

    /// <summary>How long to wait before attempt <paramref name="failed"/> + 1, or null when <paramref name="error"/> isn't worth retrying.</summary>
    internal static TimeSpan? WaitBeforeRetry(Exception error, int failed)
    {
        if (error is OperationCanceledException || CloudProviderException.FindCertificateChange(error) is not null ||
            TransientRetryHandler.WasAlreadyRetried(error))
        {
            return null;
        }

        var status = error.Data[StatusKey] as int? ?? (error as CloudProviderException)?.StatusCode;
        var marked = error.Data[TransientKey] is true;
        if (!marked && !(status is { } code ? IsTransientStatus(code) : IsBrokenConnection(error)))
        {
            return null;
        }

        // Retry-After counts on a 429 or 503 (other statuses don't define it), and on a wait the provider set.
        if (error.Data[RetryAfterKey] is TimeSpan retryAfter && (marked || status is 429 or 503))
        {
            return retryAfter <= MaxRetryAfter ? retryAfter : null;
        }

        return Backoff(failed);
    }

    /// <summary>1 s, then 2 s, with a little jitter so parallel transfers don't retry in lockstep.</summary>
    internal static TimeSpan Backoff(int failed)
        => TimeSpan.FromSeconds(1 << Math.Clamp(failed - 1, 0, 4)) + TimeSpan.FromMilliseconds(Random.Shared.Next(0, 250));

    private static bool IsBrokenConnection(Exception error) => error switch
    {
        CloudProviderException { Kind: CloudErrorKind.NetworkError } => true,

        // The local file went away or shrank: sending again won't help.
        FileNotFoundException or DirectoryNotFoundException or EndOfStreamException => false,

        // Reading the answer to a chunk can fail after the request went out.
        HttpRequestException or IOException => true,
        _ => false,
    };

    private static string Describe(Exception error)
        => error.Data[StatusKey] is int status ? $"HTTP {status}" : error.Message;
}
