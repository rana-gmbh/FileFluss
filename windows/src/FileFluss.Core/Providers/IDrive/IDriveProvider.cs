// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using FileFluss.Core.Diagnostics;
using FileFluss.Core.Models;
using FileFluss.Core.Net;
using FileFluss.Core.Security;

namespace FileFluss.Core.Providers.IDrive;

/// <summary>
/// IDrive (idrive.com) Cloud Drive — port of the macOS <c>IDriveProvider</c>. Signs in on
/// IDrive's own login page in a FileFluss window (<see cref="IConnectPrompt.SignInOnWebPageAsync"/>)
/// and keeps the account token it leaves behind. See <see cref="IDriveApiClient"/>.
/// </summary>
[CloudProvider(CloudProviderType.IDrive)]
public sealed class IDriveProvider : CloudProvider
{
    /// <summary>Reads the account token IDrive's web app stores once it has opened.</summary>
    internal const string TokenScript = "window.localStorage.getItem('Token')";

    private readonly HttpClient _http;
    private volatile IDriveApiClient? _client;

    public IDriveProvider(Guid accountId, ICredentialStore credentials)
        : this(accountId, credentials, null)
    {
    }

    internal IDriveProvider(Guid accountId, ICredentialStore credentials, HttpMessageHandler? handler)
        : base(accountId, credentials)
    {
        _http = handler is null
            ? CloudHttp.Create()
            : new HttpClient(handler, disposeHandler: false) { Timeout = Timeout.InfiniteTimeSpan };
        if (credentials.Load<IDriveCredentials>(CredentialKey) is { } stored)
        {
            _client = CreateClient(stored);
        }
    }

    /// <summary>Waits between retries; tests make it instant.</summary>
    internal Func<TimeSpan, CancellationToken, Task> Delay { get; set; } = Task.Delay;

    public override CloudProviderType ProviderType => CloudProviderType.IDrive;

    protected override string CredentialKeyPrefix => "idrive";

    public override bool IsAuthenticated => _client is not null;

    internal IDriveApiClient? Client => _client;

    // MARK: - Connecting

    public override ConnectSpec ConnectSpec { get; } = new(
        ConnectField.Info("IDrive signs in on its own website: click Connect, then sign in to IDrive in the window that opens. FileFluss works with your IDrive Cloud Drive."));

    /// <summary>The page IDrive's sign-in window shows, and how it knows the sign-in is done.</summary>
    internal static WebSignInRequest SignInRequest() => new(
        Localization.L("Sign in to IDrive"),
        IDriveApiClient.LoginUrl,
        url => string.Equals(url.Host, "www.idrive.com", StringComparison.OrdinalIgnoreCase)
            && url.AbsolutePath.StartsWith(IDriveApiClient.WebAppPathPrefix, StringComparison.Ordinal),
        TokenScript);

    /// <summary>
    /// Opens IDrive's login page through <see cref="IConnectPrompt.SignInOnWebPageAsync"/>; the
    /// user signs in there (captcha and all), and the account is checked and kept from the
    /// sign-in the page leaves behind. Closing the window cancels.
    /// </summary>
    public override async Task<ConnectResult> ConnectAsync(ConnectValues values, IConnectPrompt prompt, CancellationToken cancellationToken = default)
    {
        prompt.ShowStatus(Localization.L("Sign in to IDrive in the window that opened. FileFluss continues once you're signed in."));
        string? token;
        try
        {
            token = await prompt.SignInOnWebPageAsync(SignInRequest(), cancellationToken).ConfigureAwait(false);
        }
        finally
        {
            prompt.ShowStatus(null);
        }

        cancellationToken.ThrowIfCancellationRequested();
        if (string.IsNullOrWhiteSpace(token))
        {
            throw CloudProviderException.Cancelled();
        }

        var credentials = IDriveApiClient.CredentialsFromAccountToken(token);
        var client = CreateClient(credentials);
        await client.ListFolderAsync("/", cancellationToken).ConfigureAwait(false);

        // The checking calls may already have renewed the token.
        var current = client.Credentials;
        Credentials.Save(CredentialKey, current);
        _client = client;
        var expiry = IDriveApiClient.ExpiryOfAccountToken(current.AccountToken);
        SupportLogger.Shared.Log(expiry is { } until ? $"[IDrive] Connected; account token runs until {until:u}" : "[IDrive] Connected", "idrive");
        return new ConnectResult(current.UserName.Length > 0 ? current.UserName : null);
    }

    public override Task DisconnectAsync()
    {
        _client = null;
        return base.DisconnectAsync();
    }

    private IDriveApiClient Require() => _client ?? throw CloudProviderException.NotAuthenticated();

    /// <summary>IDrive renews the account token in its answers; the new one is saved at once, so a restart doesn't fall back to an old one.</summary>
    private IDriveApiClient CreateClient(IDriveCredentials credentials)
    {
        // Saved only while the client is still this provider's: a renewal that lands after the
        // account was removed must not write its sign-in back (as Dropbox and Box already do).
        IDriveApiClient? client = null;
        client = new IDriveApiClient(_http, credentials, renewed =>
        {
            if (ReferenceEquals(_client, client))
            {
                Credentials.Save(CredentialKey, renewed);
            }
        }) { Delay = (wait, token) => Delay(wait, token) };
        return client;
    }

    // MARK: - File operations

    public override Task<IReadOnlyList<CloudFileItem>> ListDirectoryAsync(string path, CancellationToken cancellationToken = default)
        => Require().ListFolderAsync(path, cancellationToken);

    public override Task DownloadFileAsync(string remotePath, string localPath, ByteProgress? onBytes = null, CancellationToken cancellationToken = default)
        => Require().DownloadAsync(remotePath, localPath, onBytes, cancellationToken);

    public override Task UploadFileAsync(string localPath, string remotePath, ByteProgress? onBytes = null, CancellationToken cancellationToken = default)
        => Require().UploadAsync(localPath, remotePath, onBytes, cancellationToken);

    public override Task DeleteItemAsync(string path, CancellationToken cancellationToken = default)
        => Require().DeleteAsync(path, cancellationToken);

    public override Task CreateDirectoryAsync(string path, CancellationToken cancellationToken = default)
        => Require().CreateFolderAsync(path, cancellationToken);

    public override Task RenameItemAsync(string path, string newName, CancellationToken cancellationToken = default)
        => Require().RenameAsync(path, newName, cancellationToken);

    public override Task MoveItemAsync(string path, string newPath, CancellationToken cancellationToken = default)
        => Require().MoveAsync(path, newPath, cancellationToken);

    public override Task CopyItemAsync(string path, string newPath, CancellationToken cancellationToken = default)
        => Require().CopyAsync(path, newPath, cancellationToken);

    public override Task<CloudFileItem> GetFileMetadataAsync(string path, CancellationToken cancellationToken = default)
        => Require().GetFileMetadataAsync(path, cancellationToken);

    public override Task<long> FolderSizeAsync(string path, CancellationToken cancellationToken = default)
        => Require().FolderSizeAsync(path, cancellationToken);

    public override Task<CloudStorageQuota?> StorageQuotaAsync(CancellationToken cancellationToken = default)
        => _client is { } client ? client.StorageQuotaAsync(cancellationToken) : Task.FromResult<CloudStorageQuota?>(null);

    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            _http.Dispose();
        }

        base.Dispose(disposing);
    }
}
