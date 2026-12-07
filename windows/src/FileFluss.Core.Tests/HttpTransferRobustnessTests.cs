// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Net;
using FileFluss.Core.Net;
using FileFluss.Core.Providers;

namespace FileFluss.Core.Tests;

public sealed class HttpTransferRobustnessTests : IDisposable
{
    private readonly string _root = Path.Combine(Path.GetTempPath(), "ff-http-" + Guid.NewGuid().ToString("N"));

    public HttpTransferRobustnessTests() => Directory.CreateDirectory(_root);

    public void Dispose() => Directory.Delete(_root, recursive: true);

    [Fact]
    public async Task AStalledBodyFailsInsteadOfHangingAndLeavesNoFile()
    {
        var target = Path.Combine(_root, "stalled.bin");
        using var response = new HttpResponseMessage(HttpStatusCode.OK) { Content = new StreamContent(new StallingStream(100)) };

        var save = HttpTransfer.SaveToFileAsync(response, target, null, TimeSpan.FromMilliseconds(200), CancellationToken.None);
        var finished = await Task.WhenAny(save, Task.Delay(TimeSpan.FromSeconds(10)));

        Assert.Same(save, finished);
        var error = await Assert.ThrowsAsync<CloudProviderException>(() => save);
        Assert.Equal(CloudErrorKind.NetworkError, error.Kind);
        Assert.Empty(Directory.GetFiles(_root));
    }

    [Fact]
    public async Task ABodyShorterThanItsContentLengthIsNotSavedAsComplete()
    {
        var target = Path.Combine(_root, "short.bin");
        var content = new StreamContent(new MemoryStream(new byte[10]));
        content.Headers.ContentLength = 20;
        using var response = new HttpResponseMessage(HttpStatusCode.OK) { Content = content };

        var error = await Assert.ThrowsAsync<CloudProviderException>(() => HttpTransfer.SaveToFileAsync(response, target, null, CancellationToken.None));

        Assert.Equal(CloudErrorKind.NetworkError, error.Kind);
        Assert.Empty(Directory.GetFiles(_root));
    }

    [Fact]
    public async Task AFailedDownloadKeepsThePreviousFile()
    {
        var target = Path.Combine(_root, "keep.txt");
        await File.WriteAllTextAsync(target, "previous version");
        var content = new StreamContent(new ThrowingStream(5));
        using var response = new HttpResponseMessage(HttpStatusCode.OK) { Content = content };

        await Assert.ThrowsAnyAsync<Exception>(() => HttpTransfer.SaveToFileAsync(response, target, null, CancellationToken.None));

        Assert.Equal("previous version", await File.ReadAllTextAsync(target));
        Assert.Single(Directory.GetFiles(_root));
    }

    [Fact]
    public async Task UserCancelStillSurfacesAsCancellation()
    {
        var target = Path.Combine(_root, "cancel.bin");
        using var cts = new CancellationTokenSource(TimeSpan.FromMilliseconds(100));
        using var response = new HttpResponseMessage(HttpStatusCode.OK) { Content = new StreamContent(new StallingStream(0)) };

        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => HttpTransfer.SaveToFileAsync(response, target, null, cts.Token));
        Assert.Empty(Directory.GetFiles(_root));
    }

    [Fact]
    public async Task ASmallBodyIsReadAndCanStillBeSaved()
    {
        var target = Path.Combine(_root, "small.json");
        using var response = new HttpResponseMessage(HttpStatusCode.OK) { Content = new StreamContent(new OneWayStream("{\"a\":1}"u8.ToArray())) };
        response.Content.Headers.TryAddWithoutValidation("Content-Type", "application/json");

        var body = await HttpTransfer.ReadSmallBodyAsync(response, 4096, CancellationToken.None);

        Assert.Equal("{\"a\":1}"u8.ToArray(), body);
        Assert.Equal("application/json", response.Content.Headers.ContentType?.MediaType);
        long reported = 0;
        await HttpTransfer.SaveToFileAsync(response, target, bytes => reported += bytes, CancellationToken.None);
        Assert.Equal(body, await File.ReadAllBytesAsync(target));
        Assert.Equal(7, reported);
    }

    [Fact]
    public async Task ALongBodyOfUnknownLengthIsNotHeldButSavedWhole()
    {
        var target = Path.Combine(_root, "long.json");
        var data = new byte[100_000];
        new Random(7).NextBytes(data);
        using var response = new HttpResponseMessage(HttpStatusCode.OK) { Content = new StreamContent(new OneWayStream(data)) };
        Assert.Null(response.Content.Headers.ContentLength);

        Assert.Null(await HttpTransfer.ReadSmallBodyAsync(response, 4096, CancellationToken.None));

        long reported = 0;
        await HttpTransfer.SaveToFileAsync(response, target, bytes => reported += bytes, CancellationToken.None);
        Assert.Equal(data, await File.ReadAllBytesAsync(target));
        Assert.Equal(data.Length, reported);
        Assert.Single(Directory.GetFiles(_root));
    }

    [Fact]
    public async Task ABodyWithALongContentLengthIsNotReadAtAll()
    {
        var stream = new OneWayStream(new byte[10_000]);
        using var response = new HttpResponseMessage(HttpStatusCode.OK) { Content = new StreamContent(stream) };
        response.Content.Headers.ContentLength = 10_000;

        Assert.Null(await HttpTransfer.ReadSmallBodyAsync(response, 4096, CancellationToken.None));
        Assert.Equal(0, stream.Consumed);
    }

    [Fact]
    public async Task SegmentedContentSendsItsPiecesInOrderWithTheirLength()
    {
        var buffer = "xxABCDEFyy"u8.ToArray();
        using var content = new SegmentedContent("head|"u8.ToArray(), buffer.AsMemory(2, 6), "|tail"u8.ToArray());

        Assert.Equal(16, content.Headers.ContentLength);
        Assert.Equal("head|ABCDEF|tail", await content.ReadAsStringAsync());
    }

    /// <summary>A forward-only body of unknown length, as a chunked HTTP response is.</summary>
    private sealed class OneWayStream(byte[] data) : Stream
    {
        public int Consumed { get; private set; }

        public override bool CanRead => true;

        public override bool CanSeek => false;

        public override bool CanWrite => false;

        public override long Length => throw new NotSupportedException();

        public override long Position { get => throw new NotSupportedException(); set => throw new NotSupportedException(); }

        public override int Read(byte[] buffer, int offset, int count) => Read(buffer.AsSpan(offset, count));

        public override int Read(Span<byte> buffer)
        {
            // Small reads, so the sniff has to loop like it would on a network stream.
            var n = Math.Min(Math.Min(buffer.Length, 1000), data.Length - Consumed);
            data.AsSpan(Consumed, n).CopyTo(buffer);
            Consumed += n;
            return n;
        }

        public override ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default)
            => ValueTask.FromResult(Read(buffer.Span));

        public override void Flush()
        {
        }

        public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();

        public override void SetLength(long value) => throw new NotSupportedException();

        public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();
    }

    /// <summary>Yields some bytes, then never answers again (until cancelled) — a half-open connection.</summary>
    private sealed class StallingStream(int bytesFirst) : Stream
    {
        private int _remaining = bytesFirst;

        public override bool CanRead => true;

        public override bool CanSeek => false;

        public override bool CanWrite => false;

        public override long Length => throw new NotSupportedException();

        public override long Position { get => throw new NotSupportedException(); set => throw new NotSupportedException(); }

        public override async ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default)
        {
            if (_remaining > 0)
            {
                var n = Math.Min(_remaining, buffer.Length);
                _remaining -= n;
                return n;
            }

            await Task.Delay(Timeout.Infinite, cancellationToken);
            return 0;
        }

        public override int Read(byte[] buffer, int offset, int count) => throw new NotSupportedException();

        public override void Flush()
        {
        }

        public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();

        public override void SetLength(long value) => throw new NotSupportedException();

        public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();
    }

    /// <summary>Yields some bytes, then fails like a reset connection.</summary>
    private sealed class ThrowingStream(int bytesFirst) : Stream
    {
        private int _remaining = bytesFirst;

        public override bool CanRead => true;

        public override bool CanSeek => false;

        public override bool CanWrite => false;

        public override long Length => throw new NotSupportedException();

        public override long Position { get => throw new NotSupportedException(); set => throw new NotSupportedException(); }

        public override ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default)
        {
            if (_remaining > 0)
            {
                var n = Math.Min(_remaining, buffer.Length);
                _remaining -= n;
                return ValueTask.FromResult(n);
            }

            throw new IOException("connection reset", new System.Net.Sockets.SocketException(10054));
        }

        public override int Read(byte[] buffer, int offset, int count) => throw new NotSupportedException();

        public override void Flush()
        {
        }

        public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();

        public override void SetLength(long value) => throw new NotSupportedException();

        public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();
    }
}
