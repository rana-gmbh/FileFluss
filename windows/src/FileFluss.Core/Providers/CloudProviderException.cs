// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using FileFluss.Core.Formatting;

namespace FileFluss.Core.Providers;

/// <summary>The macOS <c>CloudProviderError</c> cases.</summary>
public enum CloudErrorKind
{
    NotAuthenticated,
    NotImplemented,
    NetworkError,
    Unauthorized,

    /// <summary>The server wants a one-time code as well; add-account flows re-prompt for it.</summary>
    TwoFactorRequired,
    NotFound,
    QuotaExceeded,
    RateLimited,
    ServerError,

    /// <summary>A non-HTTP transport (SFTP, FTP) failing with a human-readable message.</summary>
    CommandFailed,
    InvalidResponse,
    InvalidCredentials,
    FileTooLarge,
    Cancelled,
}

/// <summary>
/// The one exception type providers throw for expected failures. The message is already
/// localized and fit to show the user; <see cref="Kind"/> lets callers react (re-auth banner
/// on <see cref="CloudErrorKind.Unauthorized"/>, fallback on
/// <see cref="CloudErrorKind.NotImplemented"/>, 2FA prompt on
/// <see cref="CloudErrorKind.TwoFactorRequired"/>).
/// </summary>
public sealed class CloudProviderException : Exception
{
    private CloudProviderException(CloudErrorKind kind, string message, Exception? inner = null)
        : base(message, inner)
    {
        Kind = kind;
    }

    public CloudErrorKind Kind { get; }

    /// <summary>HTTP status for <see cref="CloudErrorKind.ServerError"/>.</summary>
    public int? StatusCode { get; private init; }

    /// <summary>The item a <see cref="CloudErrorKind.NotFound"/> refers to.</summary>
    public string? ItemPath { get; private init; }

    public long? FileBytes { get; private init; }

    public long? ProviderLimitBytes { get; private init; }

    /// <summary>True for the two "sign in again" cases the panel turns into a re-auth banner.</summary>
    public bool NeedsReauthentication => Kind is CloudErrorKind.Unauthorized or CloudErrorKind.NotAuthenticated;

    /// <summary>
    /// Whether signing in again might be the way out of a failed listing although the service
    /// didn't say so (macOS <c>mayBeSignInProblem</c>). Some answer an expired sign-in with a
    /// plain server error (Drime: HTTP 500), so the panel offers the sign-in beside Try Again,
    /// without claiming that it is the cause. False where it can't be: no network, a missing
    /// folder, a service that is down or asks to slow down.
    /// </summary>
    public bool MayBeSignInProblem => Kind switch
    {
        CloudErrorKind.NotAuthenticated or CloudErrorKind.Unauthorized or CloudErrorKind.InvalidCredentials
            or CloudErrorKind.TwoFactorRequired or CloudErrorKind.CommandFailed or CloudErrorKind.InvalidResponse => true,

        // Bad gateway, unavailable, timed out, and Cloudflare's versions of them: the request
        // never reached the service.
        CloudErrorKind.ServerError => StatusCode is not (502 or 503 or 504 or (>= 520 and <= 530)),
        _ => false,
    };

    public static CloudProviderException NotAuthenticated()
        => new(CloudErrorKind.NotAuthenticated, Localization.L("Not authenticated. Please sign in."));

    public static CloudProviderException NotImplemented()
        => new(CloudErrorKind.NotImplemented, Localization.L("This feature is not yet implemented."));

    /// <summary>
    /// A transport failure. A self-signed certificate that differs from the one trusted before
    /// (<see cref="Net.CertificateChangedException"/>, thrown by the TLS check) gets its own
    /// message instead: "network error" would hide that the connection was refused on purpose.
    /// </summary>
    public static CloudProviderException Network(Exception inner)
        => FindCertificateChange(inner) is { } changed
            ? CertificateChanged(changed)
            : new(CloudErrorKind.NetworkError, Localization.L("Network error: {0}", inner.Message), inner);

    /// <summary>The server's untrusted certificate isn't the one pinned for the account.</summary>
    public static CloudProviderException CertificateChanged(Exception? inner = null)
        => new(CloudErrorKind.CommandFailed, Localization.L("Certificate verification failed — the server's certificate changed. If you expected this, edit the account and connect again to accept the new certificate."), inner);

    /// <summary>The certificate change somewhere in <paramref name="error"/>'s chain, if any.</summary>
    public static Net.CertificateChangedException? FindCertificateChange(Exception? error)
    {
        for (var e = error; e is not null; e = e.InnerException)
        {
            if (e is Net.CertificateChangedException changed)
            {
                return changed;
            }

            if (e is AggregateException aggregate)
            {
                foreach (var inner in aggregate.InnerExceptions)
                {
                    if (FindCertificateChange(inner) is { } found)
                    {
                        return found;
                    }
                }
            }
        }

        return null;
    }

    public static CloudProviderException Unauthorized()
        => new(CloudErrorKind.Unauthorized, Localization.L("Authorization expired. Please sign in again."));

    public static CloudProviderException TwoFactorRequired()
        => new(CloudErrorKind.TwoFactorRequired, Localization.L("Two-factor authentication required. Enter your 6-digit code and try again."));

    public static CloudProviderException NotFound(string path)
        => new(CloudErrorKind.NotFound, Localization.L("Item not found: {0}", path)) { ItemPath = path };

    public static CloudProviderException QuotaExceeded()
        => new(CloudErrorKind.QuotaExceeded, Localization.L("Storage quota exceeded."));

    public static CloudProviderException RateLimited()
        => new(CloudErrorKind.RateLimited, Localization.L("Rate limited. Please try again later."));

    /// <summary>
    /// A failed OAuth token refresh. Only the server rejecting the grant (400 invalid_grant,
    /// 401, 403) means "sign in again"; a 429 or a 5xx during an outage is passing, and turning
    /// it into the re-auth banner would send the user through a sign-in that fixes nothing.
    /// </summary>
    public static CloudProviderException TokenRefreshFailed(int statusCode) => statusCode switch
    {
        400 or 401 or 403 => NotAuthenticated(),
        429 => RateLimited(),
        _ => ServerError(statusCode),
    };

    public static CloudProviderException ServerError(int statusCode)
        => new(CloudErrorKind.ServerError, Localization.L("Server error (HTTP {0}).", statusCode)) { StatusCode = statusCode };

    /// <summary>A failure with a message of its own — the server's explanation, or an SFTP status line.</summary>
    public static CloudProviderException CommandFailed(string message, Exception? inner = null)
        => new(CloudErrorKind.CommandFailed, message, inner);

    public static CloudProviderException InvalidResponse()
        => new(CloudErrorKind.InvalidResponse, Localization.L("Invalid response from server."));

    public static CloudProviderException InvalidCredentials()
        => new(CloudErrorKind.InvalidCredentials, Localization.L("Invalid email or password."));

    public static CloudProviderException Cancelled()
        => new(CloudErrorKind.Cancelled, Localization.L("Cancelled"));

    public static CloudProviderException FileTooLarge(long fileBytes, long? providerLimitBytes)
    {
        var size = ByteFormatter.Format(fileBytes);
        var message = providerLimitBytes is { } limit
            ? Localization.L("File is too large to upload ({0}). This provider's limit is {1}.", size, ByteFormatter.Format(limit))
            : Localization.L("File is too large to upload ({0}). The provider rejected it. Try splitting the file or using a different cloud.", size);
        return new(CloudErrorKind.FileTooLarge, message) { FileBytes = fileBytes, ProviderLimitBytes = providerLimitBytes };
    }

    /// <summary>
    /// Pre-flight: throws <see cref="CloudErrorKind.FileTooLarge"/> when the local file exceeds
    /// the provider's documented per-file limit, saving a wasted upload.
    /// </summary>
    public static void EnforceUploadSizeLimit(string localFile, long? limitBytes)
    {
        if (limitBytes is not { } limit)
        {
            return;
        }

        var size = new FileInfo(localFile).Length;
        if (size > limit)
        {
            throw FileTooLarge(size, limit);
        }
    }

    /// <summary>
    /// Maps an upload response status that usually means "too big" (413 always; 422 only for a
    /// suspiciously large file, since WebDAV servers reuse it) to <see cref="CloudErrorKind.FileTooLarge"/>.
    /// Returns null when the status is unrelated to size.
    /// </summary>
    public static CloudProviderException? SizeLimitError(int status, string localFile)
    {
        long size = 0;
        try
        {
            size = new FileInfo(localFile).Length;
        }
        catch (IOException)
        {
        }

        return status switch
        {
            413 => FileTooLarge(size, null),
            422 when size > 2_000_000_000 => FileTooLarge(size, null),
            _ => null,
        };
    }
}
