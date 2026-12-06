// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using FileFluss.Core.Diagnostics;
using FileFluss.Core.IO;
using FileFluss.Core.Models;
using FileFluss.Core.Net;
using FileFluss.Core.Security;

namespace FileFluss.Core.Providers.Cloud115;

/// <summary>
/// 115 (115.com) — port of the macOS <c>Cloud115Provider</c>. Signs in with a QR code scanned
/// in the 115 app: through the Open Platform when the user enters an AppID, otherwise the way
/// 115's own apps do. See <see cref="Cloud115ApiClient"/>.
/// </summary>
[CloudProvider(CloudProviderType.Cloud115)]
public sealed class Cloud115Provider : CloudProvider
{
    internal const string AppIdKey = "appId";

    private readonly HttpClient _http;
    private volatile Cloud115ApiClient? _client;

    public Cloud115Provider(Guid accountId, ICredentialStore credentials)
        : this(accountId, credentials, null)
    {
    }

    internal Cloud115Provider(Guid accountId, ICredentialStore credentials, HttpMessageHandler? handler)
        : base(accountId, credentials)
    {
        _http = handler is null
            ? CloudHttp.Create()
            : new HttpClient(handler, disposeHandler: false) { Timeout = Timeout.InfiniteTimeSpan };
        if (credentials.Load<Cloud115Credentials>(CredentialKey) is { } stored)
        {
            _client = CreateClient(stored);
        }
    }

    /// <summary>Waits between status polls and calls; tests make it instant.</summary>
    internal Func<TimeSpan, CancellationToken, Task> Delay { get; set; } = Task.Delay;

    public override CloudProviderType ProviderType => CloudProviderType.Cloud115;

    protected override string CredentialKeyPrefix => "cloud115";

    public override bool IsAuthenticated => _client is not null;

    internal Cloud115ApiClient? Client => _client;

    // MARK: - Connecting

    public override ConnectSpec ConnectSpec { get; } = new(
        ConnectField.Info("115 signs in with a QR code: click Connect, then scan the code with the 115 app on your phone and confirm."),
        new ConnectField(AppIdKey, ConnectFieldKind.Text, "Open Platform AppID (optional)") { Required = false },
        ConnectField.Info("With an AppID from 115's Open Platform, FileFluss uses 115's official interface. Leave it empty to sign in the way 115's own apps do."),
        ConnectField.Link("Open 115 Open Platform", Cloud115ApiClient.OpenPlatformUrl));

    /// <summary>The AppID the account signed in with, so editing it signs in the same way again.</summary>
    public override IReadOnlyDictionary<string, string> GetEditableConnectValues()
        => Credentials.Load<Cloud115Credentials>(CredentialKey) is { Kind: Cloud115Kind.OpenPlatform } stored
            ? new Dictionary<string, string> { [AppIdKey] = stored.AppId }
            : new Dictionary<string, string>();

    /// <summary>
    /// Shows the QR through <see cref="IConnectPrompt.ShowImageAsync"/> while waiting for the
    /// 115 app to confirm, then keeps the sign-in.
    /// </summary>
    public override async Task<ConnectResult> ConnectAsync(ConnectValues values, IConnectPrompt prompt, CancellationToken cancellationToken = default)
    {
        var qr = await Cloud115ApiClient.BeginQrLoginAsync(_http, values.GetTrimmed(AppIdKey), cancellationToken).ConfigureAwait(false);

        using var pollCancellation = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        var poll = Cloud115ApiClient.CompleteQrLoginAsync(_http, qr, Delay, pollCancellation.Token);
        var caption = Localization.L("Open the 115 app, scan this QR code and confirm the sign-in there.");
        Task shown;
        if (qr.Png is { } png)
        {
            shown = prompt.ShowImageAsync(png, caption, poll, cancellationToken);
        }
        else
        {
            prompt.ShowStatus(caption);
            shown = poll;
        }

        await Task.WhenAny(poll, shown).ConfigureAwait(false);
        if (!poll.IsCompleted)
        {
            // The QR was dismissed before the sign-in was confirmed: stop waiting.
            await pollCancellation.CancelAsync().ConfigureAwait(false);
            await Observe(poll).ConfigureAwait(false);
            await shown.ConfigureAwait(false);
            cancellationToken.ThrowIfCancellationRequested();
            throw CloudProviderException.Cancelled();
        }

        Cloud115Credentials credentials;
        try
        {
            credentials = await poll.ConfigureAwait(false);
        }
        finally
        {
            await Observe(shown).ConfigureAwait(false);
            if (qr.Png is null)
            {
                prompt.ShowStatus(null);
            }
        }

        Credentials.Save(CredentialKey, credentials);
        _client = CreateClient(credentials);
        SupportLogger.Shared.Log($"[115] Connected ({credentials.Kind})", "115");
        var label = credentials.UserName.Length > 0 ? credentials.UserName : credentials.UserId;
        return new ConnectResult(label.Length > 0 ? label : null);
    }

    public override Task DisconnectAsync()
    {
        _client = null;
        return base.DisconnectAsync();
    }

    private Cloud115ApiClient Require() => _client ?? throw CloudProviderException.NotAuthenticated();

    private Cloud115ApiClient CreateClient(Cloud115Credentials credentials)
    {
        // Saved only while the client is still this provider's: a renewal that lands after the
        // account was removed must not write its sign-in back (as Dropbox and Box already do).
        Cloud115ApiClient? client = null;
        client = new Cloud115ApiClient(_http, credentials, refreshed =>
        {
            if (ReferenceEquals(_client, client))
            {
                Credentials.Save(CredentialKey, refreshed);
            }
        }) { Delay = (wait, token) => Delay(wait, token) };
        return client;
    }

    private static async Task Observe(Task task)
    {
        try
        {
            await task.ConfigureAwait(false);
        }
        catch (Exception e) when (e is OperationCanceledException or CloudProviderException)
        {
        }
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
