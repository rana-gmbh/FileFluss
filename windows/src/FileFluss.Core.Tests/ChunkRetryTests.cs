// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Net;
using System.Net.Http.Headers;
using FileFluss.Core.Net;
using FileFluss.Core.Providers;
using FileFluss.Core.Providers.WebDav;
using FileFluss.Core.Tests.Support;

namespace FileFluss.Core.Tests;

public sealed class ChunkRetryTests
{
    private readonly List<TimeSpan> _delays = [];

    private Task Delay(TimeSpan wait, CancellationToken cancellationToken)
    {
        _delays.Add(wait);
        return Task.CompletedTask;
    }

    private Task<int> Run(Func<int, Task<int>> attempt, CancellationToken cancellationToken = default)
        => ChunkRetry.RunAsync(attempt, Delay, "test chunk", "Test", cancellationToken);

    /// <summary>An error as a provider makes it from a failed chunk response.</summary>
    private static CloudProviderException Failed(HttpStatusCode status, TimeSpan? retryAfter = null)
    {
        using var response = new HttpResponseMessage(status) { RequestMessage = new HttpRequestMessage(HttpMethod.Put, "https://upload.example/chunk") };
        if (retryAfter is { } wait)
        {
            response.Headers.RetryAfter = new RetryConditionHeaderValue(wait);
        }

        return ChunkRetry.FromResponse(CloudHttp.StatusError(status), response);
    }

    [Fact]
    public async Task ABrokenConnectionIsRetriedAndTheAttemptKnowsItsNumber()
    {
        var attempts = new List<int>();

        var result = await Run(attempt =>
        {
            attempts.Add(attempt);
            return attempt == 1 ? throw CloudProviderException.Network(new HttpRequestException("reset")) : Task.FromResult(42);
        });

        Assert.Equal(42, result);
        Assert.Equal([1, 2], attempts);
        var wait = Assert.Single(_delays);
        Assert.InRange(wait, TimeSpan.FromSeconds(1), TimeSpan.FromSeconds(1.5));
    }

    [Theory]
    [InlineData(HttpStatusCode.RequestTimeout)]
    [InlineData(HttpStatusCode.TooManyRequests)]
    [InlineData(HttpStatusCode.InternalServerError)]
    [InlineData(HttpStatusCode.BadGateway)]
    [InlineData(HttpStatusCode.ServiceUnavailable)]
    [InlineData(HttpStatusCode.GatewayTimeout)]
    public async Task PassingStatusesAreRetried(HttpStatusCode status)
    {
        var calls = 0;

        var result = await Run(_ => ++calls == 1 ? throw Failed(status) : Task.FromResult(calls));

        Assert.Equal(2, result);
    }

    [Theory]
    [InlineData(HttpStatusCode.BadRequest)]
    [InlineData(HttpStatusCode.Unauthorized)]
    [InlineData(HttpStatusCode.Forbidden)]
    [InlineData(HttpStatusCode.NotFound)]
    [InlineData(HttpStatusCode.Conflict)]
    [InlineData(HttpStatusCode.RequestEntityTooLarge)]
    [InlineData(HttpStatusCode.NotImplemented)]
    [InlineData(HttpStatusCode.InsufficientStorage)]
    public async Task StatusesThatMeanARealProblemAreNotRetried(HttpStatusCode status)
    {
        var calls = 0;

        await Assert.ThrowsAsync<CloudProviderException>(() => Run(_ =>
        {
            calls++;
            throw Failed(status);
        }));

        Assert.Equal(1, calls);
        Assert.Empty(_delays);
    }

    [Fact]
    public async Task RetriesStopAfterThreeAttemptsWithTheLastError()
    {
        var calls = 0;

        var error = await Assert.ThrowsAsync<CloudProviderException>(() => Run(_ =>
        {
            calls++;
            throw Failed(calls == 3 ? HttpStatusCode.GatewayTimeout : HttpStatusCode.BadGateway);
        }));

        Assert.Equal(ChunkRetry.MaxAttempts, calls);
        Assert.Equal(504, error.StatusCode);
        Assert.Equal(2, _delays.Count);
        Assert.InRange(_delays[1], TimeSpan.FromSeconds(2), TimeSpan.FromSeconds(2.5));
    }

    [Fact]
    public async Task RetryAfterIsWaitedOutOnA429Or503()
    {
        var calls = 0;

        await Run(_ => ++calls switch
        {
            1 => throw Failed(HttpStatusCode.TooManyRequests, TimeSpan.FromSeconds(9)),
            2 => throw Failed(HttpStatusCode.ServiceUnavailable, TimeSpan.FromSeconds(3)),
            _ => Task.FromResult(0),
        });

        Assert.Equal([TimeSpan.FromSeconds(9), TimeSpan.FromSeconds(3)], _delays);
    }

    [Fact]
    public async Task ARetryAfterLongerThanAMinuteIsHandedBack()
    {
        var calls = 0;

        var error = await Assert.ThrowsAsync<CloudProviderException>(() => Run(_ =>
        {
            calls++;
            throw Failed(HttpStatusCode.TooManyRequests, TimeSpan.FromMinutes(5));
        }));

        Assert.Equal(CloudErrorKind.RateLimited, error.Kind);
        Assert.Equal(1, calls);
        Assert.Empty(_delays);
    }

    [Fact]
    public async Task ARequestTheSharedHandlerAlreadyRetriedIsNotRetriedAgain()
    {
        var fake = new FakeHttpHandler().On(HttpMethod.Post, "/chunk", (_, _) => new HttpResponseMessage(HttpStatusCode.ServiceUnavailable));
        using var http = new HttpClient(new TransientRetryHandler(fake, _ => TimeSpan.Zero)) { Timeout = Timeout.InfiniteTimeSpan };
        var calls = 0;

        await Assert.ThrowsAsync<CloudProviderException>(() => Run(async _ =>
        {
            calls++;
            using var response = await http.PostAsync("https://upload.example/chunk", new ByteArrayContent([1, 2, 3]));
            throw ChunkRetry.FromResponse(CloudHttp.StatusError(response.StatusCode), response);
        }));

        Assert.Equal(1, calls);
        Assert.Equal(TransientRetryHandler.MaxAttempts, fake.Requests.Count);
    }

    [Fact]
    public async Task AnErrorTheProviderMarksAsPassingIsRetriedWithItsWait()
    {
        var calls = 0;

        await Run(_ => ++calls == 1 ? throw ChunkRetry.Transient(CloudProviderException.InvalidResponse(), TimeSpan.Zero) : Task.FromResult(0));

        Assert.Equal([TimeSpan.Zero], _delays);
    }

    [Fact]
    public async Task OtherErrorsAndCancellationAreNotRetried()
    {
        var calls = 0;
        await Assert.ThrowsAsync<CloudProviderException>(() => Run(_ =>
        {
            calls++;
            throw CloudProviderException.InvalidResponse();
        }));
        await Assert.ThrowsAsync<FileNotFoundException>(() => Run(_ =>
        {
            calls++;
            throw new FileNotFoundException("gone");
        }));

        using var cancellation = new CancellationTokenSource();
        await Assert.ThrowsAsync<CloudProviderException>(() => Run(
            _ =>
            {
                calls++;
                cancellation.Cancel();
                throw CloudProviderException.Network(new HttpRequestException("reset"));
            },
            cancellation.Token));

        Assert.Equal(3, calls);
        Assert.Empty(_delays);
    }

    [Fact]
    public void ProgressFromAnOffsetCountsOnlyWhatIsNew()
    {
        long reported = 0;
        var progress = new HighWaterProgress(delta => reported += delta);

        // 10 bytes of a chunk at 0 go out, then the chunk is resent from offset 4 (the server
        // kept four), then the next chunk starts at 14.
        progress.NextAttempt(0)!(10);
        progress.NextAttempt(4)!(10);
        Assert.Equal(14, reported);

        // Skipping ahead to bytes the server already holds counts them too.
        progress.NextAttempt(20)!(5);
        Assert.Equal(25, reported);
    }
}
