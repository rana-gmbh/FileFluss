// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Net;

namespace FileFluss.Core.Net;

/// <summary>
/// A request body sent as several pieces of memory one after the other, without joining them.
///
/// <para>For a chunk of a multipart upload: the part header, the chunk (a slice of the one
/// buffer the upload reuses for every chunk) and the closing boundary. Building the body in a
/// <see cref="MemoryStream"/> and calling <c>ToArray()</c> copied every 16 MB chunk three or four
/// times onto the large object heap.</para>
///
/// <para>The pieces are only read, and only while the request is sent, so the caller must not
/// change them until the request has finished.</para>
/// </summary>
internal sealed class SegmentedContent(params ReadOnlyMemory<byte>[] segments) : HttpContent
{
    protected override async Task SerializeToStreamAsync(Stream stream, TransportContext? context, CancellationToken cancellationToken)
    {
        foreach (var segment in segments)
        {
            await stream.WriteAsync(segment, cancellationToken).ConfigureAwait(false);
        }
    }

    protected override Task SerializeToStreamAsync(Stream stream, TransportContext? context)
        => SerializeToStreamAsync(stream, context, CancellationToken.None);

    protected override bool TryComputeLength(out long length)
    {
        length = 0;
        foreach (var segment in segments)
        {
            length += segment.Length;
        }

        return true;
    }
}
