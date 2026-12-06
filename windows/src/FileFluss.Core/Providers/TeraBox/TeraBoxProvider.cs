// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Text.Json;
using FileFluss.Core.Diagnostics;
using FileFluss.Core.Models;
using FileFluss.Core.Net;
using FileFluss.Core.Security;

namespace FileFluss.Core.Providers.TeraBox;

/// <summary>
/// TeraBox — port of the macOS <c>TeraBoxProvider</c>. Signs in on TeraBox's own website in a
/// FileFluss window (<see cref="IConnectPrompt.SignInOnWebPageAsync"/>) and keeps the cookies it
/// leaves behind; reaches the whole drive through the website's interface. See
/// <see cref="TeraBoxApiClient"/>.
/// </summary>
[CloudProvider(CloudProviderType.TeraBox)]
public sealed class TeraBoxProvider : CloudProvider
{
    private readonly HttpClient _http;
    private volatile TeraBoxApiClient? _client;

    public TeraBoxProvider(Guid accountId, ICredentialStore credentials)
        : this(accountId, credentials, null)
    {
    }

    internal TeraBoxProvider(Guid accountId, ICredentialStore credentials, HttpMessageHandler? handler)
        : base(accountId, credentials)
    {
        _http = handler is null
            ? CloudHttp.Create()
            : new HttpClient(handler, disposeHandler: false) { Timeout = Timeout.InfiniteTimeSpan };
        if (credentials.Load<TeraBoxCredentials>(CredentialKey) is { IsSignedIn: true } stored)
        {
            _client = CreateClient(stored);
        }
    }

    /// <summary>Waits between retries; tests make it instant.</summary>
    internal Func<TimeSpan, CancellationToken, Task> Delay { get; set; } = Task.Delay;

    public override CloudProviderType ProviderType => CloudProviderType.TeraBox;

    protected override string CredentialKeyPrefix => "terabox";

    public override bool IsAuthenticated => _client is not null;

    internal TeraBoxApiClient? Client => _client;

    // MARK: - Connecting

    public override ConnectSpec ConnectSpec { get; } = new(
        ConnectField.Info("TeraBox signs in on its own website: click Connect, then sign in to TeraBox in the window that opens. FileFluss reaches your whole TeraBox drive through TeraBox's website, which isn't an official interface, so it may stop working when TeraBox changes its website."));

    /// <summary>
    /// The page TeraBox's sign-in window shows, and how it knows the sign-in is done. TeraBox
    /// opens its AI start page after a sign-in, not the drive, so any of its pages but the login
    /// page counts once the sign-in cookie is there.
    /// </summary>
    internal static WebSignInRequest SignInRequest() => new(
        Localization.L("Sign in to TeraBox"),
        TeraBoxApiClient.LoginUrl,
        url => !url.AbsolutePath.StartsWith("/login", StringComparison.Ordinal))
    {
        ReadCookies = (cookies, page) => TeraBoxApiClient.CredentialsFromCookies(cookies, page) is { } found
            ? JsonSerializer.Serialize(found, CloudHttp.Json)
            : null,
    };

    /// <summary>
    /// Opens TeraBox's login page through <see cref="IConnectPrompt.SignInOnWebPageAsync"/>; the
    /// user signs in there (captcha and all), and the account is checked and kept from the
    /// cookies the page leaves behind. Closing the window cancels.
    /// </summary>
    public override async Task<ConnectResult> ConnectAsync(ConnectValues values, IConnectPrompt prompt, CancellationToken cancellationToken = default)
    {
        prompt.ShowStatus(Localization.L("Sign in to TeraBox in the window that opened. FileFluss continues once you're signed in."));
        string? signIn;
        try
        {
            signIn = await prompt.SignInOnWebPageAsync(SignInRequest(), cancellationToken).ConfigureAwait(false);
        }
        finally
        {
            prompt.ShowStatus(null);
        }

        cancellationToken.ThrowIfCancellationRequested();
        if (string.IsNullOrWhiteSpace(signIn) || JsonSerializer.Deserialize<TeraBoxCredentials>(signIn, CloudHttp.Json) is not { IsSignedIn: true } credentials)
        {
            throw CloudProviderException.Cancelled();
        }

        var client = CreateClient(credentials);
        await client.CompleteSignInAsync(cancellationToken).ConfigureAwait(false);
        await client.ListFolderAsync("/", cancellationToken).ConfigureAwait(false);

        // The checking calls may already have renewed cookies.
        var current = client.Credentials;
        Credentials.Save(CredentialKey, current);
        _client = client;
        SupportLogger.Shared.Log("[TeraBox] Connected", "terabox");
        return new ConnectResult(current.UserName.Length > 0 ? current.UserName : null);
    }

    public override Task DisconnectAsync()
    {
        _client = null;
        return base.DisconnectAsync();
    }

    private TeraBoxApiClient Require() => _client ?? throw CloudProviderException.NotAuthenticated();

    /// <summary>TeraBox renews cookies in its answers; the new ones are saved at once, so a restart doesn't fall back to old ones.</summary>
    private TeraBoxApiClient CreateClient(TeraBoxCredentials credentials)
    {
        // Saved only while the client is still this provider's: a renewal that lands after the
        // account was removed must not write its sign-in back (as Dropbox and Box already do).
        TeraBoxApiClient? client = null;
        client = new TeraBoxApiClient(_http, credentials, renewed =>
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
