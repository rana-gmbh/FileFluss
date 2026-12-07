// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Globalization;
using FileFluss.Core.Diagnostics;
using FileFluss.Core.Models;
using FileFluss.Core.Security;

namespace FileFluss.Core.Providers.Telegram;

/// <summary>
/// Telegram as cloud storage — port of the macOS <c>TelegramProvider</c>. Talks Telegram's own
/// protocol (MTProto) with the user's api_id/api_hash from my.telegram.org, and signs in with
/// the phone number, the login code Telegram sends and, if set, the cloud password. See
/// <see cref="TelegramChatIndex"/> for how chats and captions become folders.
/// </summary>
[CloudProvider(CloudProviderType.Telegram)]
public sealed class TelegramProvider : CloudProvider
{
    /// <summary>4000 parts of 512 KB: Telegram's limit without Premium.</summary>
    public const long UploadLimit = 4000L * 512 * 1024;

    /// <summary>8000 parts of 512 KB with Premium.</summary>
    public const long PremiumUploadLimit = 8000L * 512 * 1024;

    public const string ApiDevelopmentUrl = "https://my.telegram.org/apps";

    internal const string ApiIdKey = "apiId";
    internal const string ApiHashKey = "apiHash";
    internal const string PhoneKey = "phone";

    private volatile TelegramApiClient? _client;

    public TelegramProvider(Guid accountId, ICredentialStore credentials)
        : base(accountId, credentials)
    {
        if (credentials.Load<TelegramCredentials>(CredentialKey) is { IsSignedIn: true } stored)
        {
            _client = CreateClient(stored);
        }
    }

    public override CloudProviderType ProviderType => CloudProviderType.Telegram;

    protected override string CredentialKeyPrefix => "telegram";

    public override bool IsAuthenticated => _client is not null;

    /// <summary>Opens a connection to a data center; tests swap in a fake.</summary>
    internal Func<string, int, CancellationToken, Task<ITelegramTransport>>? Connect { get; set; }

    /// <summary>Waits out flood waits and pauses before an upload part is saved again; tests make it instant.</summary>
    internal Func<TimeSpan, CancellationToken, Task>? Delay { get; set; }

    /// <summary>Authorization keys a new sign-in starts with; tests use them to skip the key exchange with their fake server.</summary>
    internal Dictionary<int, byte[]>? InitialAuthKeys { get; set; }

    // MARK: - Connecting

    public override ConnectSpec ConnectSpec { get; } = new(
        ConnectField.Info("Telegram needs an api_id and api_hash of your own: sign in at my.telegram.org, open “API development tools”, create an app and copy both values here."),
        ConnectField.Link("Open my.telegram.org", ApiDevelopmentUrl),
        new ConnectField(ApiIdKey, ConnectFieldKind.Text, "api_id") { Placeholder = "api_id" },
        new ConnectField(ApiHashKey, ConnectFieldKind.Password, "api_hash") { Placeholder = "api_hash" },
        new ConnectField(PhoneKey, ConnectFieldKind.Text, "Phone number (e.g. +49 170 1234567)") { Placeholder = "Phone number (e.g. +49 170 1234567)" },
        ConnectField.Info("Files are kept in Saved Messages and in channels you create. Up to 2 GB per file, 4 GB with Telegram Premium."));

    /// <summary>Telegram wants the number in international form without "+" or spaces.</summary>
    public static string NormalizedPhoneNumber(string text)
    {
        var digits = new string([.. text.Where(char.IsAsciiDigit)]);
        if (text.TrimStart().StartsWith("00", StringComparison.Ordinal) && digits.StartsWith("00", StringComparison.Ordinal))
        {
            digits = digits[2..];
        }

        return digits;
    }

    /// <summary>Checks the api_id/api_hash pair's shape before anything is sent.</summary>
    public static int? ValidateApiCredentials(string apiId, string apiHash)
    {
        var hash = apiHash.Trim();
        return int.TryParse(apiId.Trim(), NumberStyles.None, CultureInfo.InvariantCulture, out var id) && id > 0 &&
               hash.Length == 32 && hash.All(char.IsAsciiHexDigit)
            ? id
            : null;
    }

    /// <summary>
    /// Asks Telegram for a login code, then for the code itself and, for accounts with two-step
    /// verification, the cloud password — both through <paramref name="prompt"/>. Numbers
    /// starting with 99966 are Telegram's test numbers and go to its test servers.
    /// </summary>
    public override async Task<ConnectResult> ConnectAsync(ConnectValues values, IConnectPrompt prompt, CancellationToken cancellationToken = default)
    {
        if (ValidateApiCredentials(values[ApiIdKey], values[ApiHashKey]) is not { } apiId)
        {
            throw CloudProviderException.CommandFailed(Localization.L("Enter the api_id (a number) and the api_hash (32 characters) from my.telegram.org."));
        }

        var phone = NormalizedPhoneNumber(values[PhoneKey]);
        if (phone.Length < 5)
        {
            throw CloudProviderException.CommandFailed(TelegramException.UserMessage("PHONE_NUMBER_INVALID"));
        }

        var client = CreateClient(new TelegramCredentials
        {
            ApiId = apiId,
            ApiHash = values[ApiHashKey].Trim(),
            PhoneNumber = phone,
            TestMode = phone.StartsWith("99966", StringComparison.Ordinal),
            AuthKeys = InitialAuthKeys is { } keys ? new Dictionary<int, byte[]>(keys) : [],
        }, persist: false);
        try
        {
            await Run(async () =>
            {
                var delivery = await client.SendCodeAsync(cancellationToken).ConfigureAwait(false);
                if (delivery == TelegramCodeDelivery.SignedIn)
                {
                    return;
                }

                var codeMessage = delivery == TelegramCodeDelivery.App
                    ? Localization.L("Telegram sent a login code to your Telegram app for {0}.", "+" + phone)
                    : Localization.L("Telegram sent a login code to {0}.", "+" + phone);
                string? hint;
                while (true)
                {
                    var code = await prompt.RequestCodeAsync(Localization.L("Login code"), codeMessage, cancellationToken).ConfigureAwait(false)
                        ?? throw CloudProviderException.Cancelled();
                    try
                    {
                        hint = await client.SignInAsync(new string([.. code.Where(char.IsAsciiDigit)]), cancellationToken).ConfigureAwait(false);
                        break;
                    }
                    catch (TelegramException e) when (e.RpcMessage is "PHONE_CODE_INVALID" or "PHONE_CODE_EMPTY")
                    {
                        codeMessage = e.Message;
                    }
                }

                if (hint is null)
                {
                    return;
                }

                var passwordMessage = Localization.L("This Telegram account has two-step verification. Enter its password.");
                if (hint.Length > 0)
                {
                    passwordMessage += "\n" + Localization.L("Hint: {0}", hint);
                }

                while (true)
                {
                    var password = await prompt.RequestPasswordAsync(Localization.L("Telegram password"), passwordMessage, cancellationToken).ConfigureAwait(false)
                        ?? throw CloudProviderException.Cancelled();
                    try
                    {
                        await client.CheckPasswordAsync(password, cancellationToken).ConfigureAwait(false);
                        return;
                    }
                    catch (TelegramException e) when (e.RpcMessage == "PASSWORD_HASH_INVALID")
                    {
                        passwordMessage = e.Message;
                    }
                }
            }).ConfigureAwait(false);
        }
        catch
        {
            client.Dispose();
            throw;
        }

        var credentials = client.Credentials;
        Credentials.Save(CredentialKey, credentials);
        client.CredentialsChanged = changed => Persist(client, changed);
        var old = _client;
        _client = client;
        if (old is not null && !ReferenceEquals(old, client))
        {
            old.Dispose();
        }

        SupportLogger.Shared.Log($"[Telegram] Signed in (DC{credentials.HomeDc})", "telegram");
        return new ConnectResult(credentials.UserName.Length > 0 ? credentials.UserName : null);
    }

    /// <summary>The api_id, api_hash and phone number the account signed in with, for its edit form.</summary>
    public override IReadOnlyDictionary<string, string> GetEditableConnectValues()
        => Credentials.Load<TelegramCredentials>(CredentialKey) is { } stored
            ? new Dictionary<string, string>
            {
                [ApiIdKey] = stored.ApiId.ToString(CultureInfo.InvariantCulture),
                [ApiHashKey] = stored.ApiHash,
                [PhoneKey] = "+" + stored.PhoneNumber,
            }
            : new Dictionary<string, string>();

    /// <summary>A second Telegram account usually signs in with the same app.</summary>
    public override IReadOnlyList<string> ReusableConnectValueKeys => [ApiIdKey, ApiHashKey];

    public override async Task DisconnectAsync()
    {
        var client = _client;
        _client = null;
        try
        {
            if (client is not null)
            {
                await client.LogOutAsync().ConfigureAwait(false);
            }
        }
        finally
        {
            // The local session goes even if logging out on Telegram's side failed.
            await base.DisconnectAsync().ConfigureAwait(false);
        }
    }

    public override async Task<string?> RefreshAccountLabelAsync(CancellationToken cancellationToken = default)
    {
        if (_client is not { } client)
        {
            return null;
        }

        try
        {
            var before = client.Credentials.UserName;
            await client.RefreshAccountAsync(cancellationToken).ConfigureAwait(false);
            var after = client.Credentials.UserName;
            return after.Length > 0 && after != before ? after : null;
        }
        catch (Exception e) when (e is TelegramException or CloudProviderException)
        {
            return null;
        }
    }

    public override long? MaxUploadFileSize => _client?.Credentials.IsPremium == true ? PremiumUploadLimit : UploadLimit;

    private TelegramApiClient CreateClient(TelegramCredentials credentials, bool persist = true)
    {
        var client = new TelegramApiClient(credentials);
        var connectDefault = client.Connect;
        client.Connect = (host, port, token) => (Connect ?? connectDefault)(host, port, token);
        var delayDefault = client.Delay;
        client.Delay = (wait, token) => (Delay ?? delayDefault)(wait, token);

        if (persist)
        {
            client.CredentialsChanged = changed => Persist(client, changed);
        }

        return client;
    }

    /// <summary>New keys, data centers and channels are saved at once, so a restart doesn't lose them.</summary>
    /// <remarks>Only while <paramref name="client"/> is still this provider's, so a change that lands after the account was removed doesn't write its session back.</remarks>
    private void Persist(TelegramApiClient client, TelegramCredentials changed)
    {
        if (changed.IsSignedIn && ReferenceEquals(_client, client))
        {
            Credentials.Save(CredentialKey, changed);
        }
    }

    private TelegramApiClient Require() => _client ?? throw CloudProviderException.NotAuthenticated();

    /// <summary>Telegram's own errors reach the app as <see cref="CloudProviderException"/>s with the same message.</summary>
    private static async Task<T> Run<T>(Func<Task<T>> body)
    {
        try
        {
            return await body().ConfigureAwait(false);
        }
        catch (TelegramException e)
        {
            throw e.IsUnauthorized ? CloudProviderException.Unauthorized() : CloudProviderException.CommandFailed(e.Message, e);
        }
    }

    private static Task Run(Func<Task> body) => Run(async () =>
    {
        await body().ConfigureAwait(false);
        return true;
    });

    // MARK: - Paths

    private abstract record Resolved;

    private sealed record RootItem : Resolved;

    private sealed record FolderItem(TelegramChat Chat, string ChatName, string Relative, TelegramChatIndex Index) : Resolved;

    private sealed record FileEntry(TelegramChat Chat, string ChatName, TelegramIndexEntry Entry, TelegramChatIndex Index) : Resolved;

    private async Task<TelegramChat> ChatAsync(string name, string path, CancellationToken cancellationToken)
        => await Require().ChatNamedAsync(name, cancellationToken).ConfigureAwait(false) ?? throw CloudProviderException.NotFound(path);

    private async Task<Resolved> ResolveAsync(string path, CancellationToken cancellationToken)
    {
        if (TelegramPaths.Split(path) is not (var chatName, var relative))
        {
            return new RootItem();
        }

        var chat = await ChatAsync(chatName, path, cancellationToken).ConfigureAwait(false);
        var index = await Require().IndexAsync(chat, cancellationToken).ConfigureAwait(false);
        if (index.Files.TryGetValue(relative, out var entry))
        {
            return new FileEntry(chat, chatName, entry, index);
        }

        return index.Folders.Contains(relative) ? new FolderItem(chat, chatName, relative, index) : throw CloudProviderException.NotFound(path);
    }

    private static string FullPath(string chatName, string relative) => relative == "/" ? "/" + chatName : "/" + chatName + relative;

    private static CloudFileItem MakeFolderItem(TelegramChat chat, string chatName, string relative, DateTimeOffset? date)
    {
        var isChat = relative == "/";
        var isSaved = isChat && chat.IsSaved;
        return new CloudFileItem(
            $"telegram:{chat.Key}:{relative}",
            isChat ? chatName : TelegramPaths.LastComponent(relative),
            FullPath(chatName, relative),
            isDirectory: true,
            size: 0,
            date ?? DateTimeOffset.UnixEpoch)
        {
            IconOverride = isSaved ? "drive" : null,
            Role = isSaved ? CloudItemRole.DriveRoot : CloudItemRole.Normal,
        };
    }

    private static CloudFileItem MakeFileItem(TelegramChat chat, string chatName, TelegramIndexEntry entry)
        => new(
            $"telegram:{chat.Key}#{entry.File.MessageId}",
            entry.Name,
            FullPath(chatName, entry.RelativePath),
            isDirectory: false,
            entry.File.Size,
            entry.File.Date);

    // MARK: - Listing

    public override Task<IReadOnlyList<CloudFileItem>> ListDirectoryAsync(string path, CancellationToken cancellationToken = default) => Run<IReadOnlyList<CloudFileItem>>(async () =>
    {
        switch (await ResolveAsync(path, cancellationToken).ConfigureAwait(false))
        {
            case RootItem:
                var client = Require();
                return [.. (await client.ChatsAsync(cancellationToken).ConfigureAwait(false)).Select(c => MakeFolderItem(c.Chat, c.Name, "/", client.LastActivity(c.Chat)))];
            case FolderItem folder:
                var (folders, files) = folder.Index.Children(folder.Relative);
                var items = folders.Select(name =>
                {
                    var relative = TelegramPaths.Join(folder.Relative, name);
                    return MakeFolderItem(folder.Chat, folder.ChatName, relative, folder.Index.FolderDates.TryGetValue(relative, out var date) ? date : null);
                }).ToList();
                items.AddRange(files.Select(e => MakeFileItem(folder.Chat, folder.ChatName, e)));
                return items;
            default:
                throw CloudProviderException.NotFound(path);
        }
    });

    public override Task<CloudFileItem> GetFileMetadataAsync(string path, CancellationToken cancellationToken = default) => Run(async () =>
        await ResolveAsync(path, cancellationToken).ConfigureAwait(false) switch
        {
            FolderItem folder => MakeFolderItem(folder.Chat, folder.ChatName, folder.Relative,
                folder.Index.FolderDates.TryGetValue(folder.Relative, out var date) ? date
                    : folder.Relative == "/" ? Require().LastActivity(folder.Chat) : null),
            FileEntry file => MakeFileItem(file.Chat, file.ChatName, file.Entry),
            _ => new CloudFileItem("telegram:root", "/", "/", isDirectory: true, 0, DateTimeOffset.UnixEpoch),
        });

    public override Task<long> FolderSizeAsync(string path, CancellationToken cancellationToken = default) => Run(async () =>
    {
        switch (await ResolveAsync(path, cancellationToken).ConfigureAwait(false))
        {
            case FolderItem folder:
                return folder.Index.EntriesUnder(folder.Relative).Sum(e => e.File.Size);
            case FileEntry file:
                return file.Entry.File.Size;
            default:
                long total = 0;
                foreach (var (_, chat) in await Require().ChatsAsync(cancellationToken).ConfigureAwait(false))
                {
                    total += (await Require().IndexAsync(chat, cancellationToken).ConfigureAwait(false)).EntriesUnder("/").Sum(e => e.File.Size);
                }

                return total;
        }
    });

    // MARK: - Transfers

    public override Task DownloadFileAsync(string remotePath, string localPath, ByteProgress? onBytes = null, CancellationToken cancellationToken = default) => Run(async () =>
    {
        if (await ResolveAsync(remotePath, cancellationToken).ConfigureAwait(false) is not FileEntry file)
        {
            throw CloudProviderException.NotFound(remotePath);
        }

        await Require().DownloadAsync(file.Entry.File, file.Chat, localPath, onBytes, cancellationToken).ConfigureAwait(false);
    });

    public override Task UploadFileAsync(string localPath, string remotePath, ByteProgress? onBytes = null, CancellationToken cancellationToken = default) => Run(async () =>
    {
        if (TelegramPaths.Split(remotePath) is not (var chatName, var relative) || relative == "/")
        {
            throw CloudProviderException.CommandFailed(Localization.L("On Telegram, files go into Saved Messages or a channel, not the top level."));
        }

        CloudProviderException.EnforceUploadSizeLimit(localPath, MaxUploadFileSize);
        var client = Require();
        var chat = await ChatAsync(chatName, remotePath, cancellationToken).ConfigureAwait(false);
        var index = await client.IndexAsync(chat, cancellationToken).ConfigureAwait(false);
        if (index.Folders.Contains(relative))
        {
            throw CloudProviderException.CommandFailed(Localization.L("A folder named “{0}” already exists.", TelegramPaths.LastComponent(relative)));
        }

        index.Files.TryGetValue(relative, out var existing);
        var file = await client.UploadAsync(localPath, TelegramPaths.LastComponent(relative), relative, chat, onBytes, cancellationToken).ConfigureAwait(false);

        // Replacing a file: the old message goes once the new one is there.
        if (existing is not null && existing.File.MessageId != file.MessageId)
        {
            await client.DeleteMessagesAsync([existing.File.MessageId], chat, cancellationToken).ConfigureAwait(false);
        }
    });

    // MARK: - Changes

    public override Task CreateDirectoryAsync(string path, CancellationToken cancellationToken = default) => Run(async () =>
    {
        if (TelegramPaths.Split(path) is not (var chatName, var relative))
        {
            return;
        }

        var client = Require();
        if (relative == "/")
        {
            if (await client.ChatNamedAsync(chatName, cancellationToken).ConfigureAwait(false) is null)
            {
                await client.CreateChannelAsync(chatName, cancellationToken).ConfigureAwait(false);
            }

            return;
        }

        var chat = await ChatAsync(chatName, path, cancellationToken).ConfigureAwait(false);
        var index = await client.IndexAsync(chat, cancellationToken).ConfigureAwait(false);
        if (index.Folders.Contains(relative))
        {
            return;
        }

        if (index.Files.ContainsKey(relative))
        {
            throw CloudProviderException.CommandFailed(Localization.L("A file named “{0}” already exists.", TelegramPaths.LastComponent(relative)));
        }

        var marker = Path.Combine(Path.GetTempPath(), $"filefluss-telegram-{Guid.NewGuid()}");
        await File.WriteAllBytesAsync(marker, TelegramPaths.FolderMarkerContent, cancellationToken).ConfigureAwait(false);
        try
        {
            await client.UploadAsync(marker, TelegramPaths.FolderMarkerName, relative + "/", chat, null, cancellationToken).ConfigureAwait(false);
        }
        finally
        {
            File.Delete(marker);
        }
    });

    public override Task DeleteItemAsync(string path, CancellationToken cancellationToken = default) => Run(async () =>
    {
        var client = Require();
        switch (await ResolveAsync(path, cancellationToken).ConfigureAwait(false))
        {
            case FolderItem { Relative: "/" } chat:
                if (chat.Chat.IsSaved)
                {
                    throw CloudProviderException.CommandFailed(Localization.L("Saved Messages can't be deleted or renamed."));
                }

                await client.DeleteChannelAsync(chat.Chat, cancellationToken).ConfigureAwait(false);
                break;
            case FolderItem folder:
                var ids = folder.Index.EntriesUnder(folder.Relative).Select(e => e.File.MessageId)
                    .Concat(folder.Index.MarkerIdsUnder(folder.Relative).Select(m => m.Id)).ToList();
                await client.DeleteMessagesAsync(ids, folder.Chat, cancellationToken).ConfigureAwait(false);
                break;
            case FileEntry file:
                await client.DeleteMessagesAsync([file.Entry.File.MessageId], file.Chat, cancellationToken).ConfigureAwait(false);
                break;
            default:
                throw CloudProviderException.CommandFailed(Localization.L("This item can't be deleted."));
        }
    });

    public override Task RenameItemAsync(string path, string newName, CancellationToken cancellationToken = default) => Run(async () =>
    {
        if (newName.Length == 0 || newName.Contains('/', StringComparison.Ordinal))
        {
            throw CloudProviderException.CommandFailed(Localization.L("Names can't contain “/”."));
        }

        switch (await ResolveAsync(path, cancellationToken).ConfigureAwait(false))
        {
            case FolderItem { Relative: "/" } chat:
                if (chat.Chat.IsSaved)
                {
                    throw CloudProviderException.CommandFailed(Localization.L("Saved Messages can't be deleted or renamed."));
                }

                await Require().RenameChannelAsync(chat.Chat, newName, cancellationToken).ConfigureAwait(false);
                break;
            case FolderItem folder:
                await MoveInsideChatAsync(folder.Chat, folder.Index, folder.Relative, TelegramPaths.Join(TelegramPaths.Parent(folder.Relative), newName), cancellationToken).ConfigureAwait(false);
                break;
            case FileEntry file:
                await MoveInsideChatAsync(file.Chat, file.Index, file.Entry.RelativePath, TelegramPaths.Join(TelegramPaths.Parent(file.Entry.RelativePath), newName), cancellationToken).ConfigureAwait(false);
                break;
            default:
                throw CloudProviderException.CommandFailed(Localization.L("This item can't be renamed."));
        }
    });

    public override Task MoveItemAsync(string path, string newPath, CancellationToken cancellationToken = default)
        => Run(() => TransferAsync(path, newPath, keepSource: false, cancellationToken));

    public override Task CopyItemAsync(string path, string newPath, CancellationToken cancellationToken = default)
        => Run(() => TransferAsync(path, newPath, keepSource: true, cancellationToken));

    /// <summary>Telegram has no storage quota, only a per-file limit.</summary>
    public override Task<CloudStorageQuota?> StorageQuotaAsync(CancellationToken cancellationToken = default) => Task.FromResult<CloudStorageQuota?>(null);

    // MARK: - Moving and copying

    /// <summary>Moves inside one chat by rewriting captions; nothing is uploaded again.</summary>
    private async Task MoveInsideChatAsync(TelegramChat chat, TelegramChatIndex index, string from, string to, CancellationToken cancellationToken)
    {
        if (from == to)
        {
            return;
        }

        if (index.Files.ContainsKey(to) || index.Folders.Contains(to))
        {
            throw CloudProviderException.CommandFailed(Localization.L("An item named “{0}” already exists.", TelegramPaths.LastComponent(to)));
        }

        if (to.StartsWith(from + "/", StringComparison.Ordinal))
        {
            throw CloudProviderException.CommandFailed(Localization.L("A folder can't be moved into itself."));
        }

        var client = Require();
        await Parallel.ForEachAsync(
            CaptionEdits(index, from, to),
            new ParallelOptions { MaxDegreeOfParallelism = 4, CancellationToken = cancellationToken },
            async (edit, token) => await client.SetCaptionAsync(edit.Caption, edit.Id, chat, token).ConfigureAwait(false)).ConfigureAwait(false);
    }

    /// <summary>The new caption of every message under <paramref name="from"/> when it becomes <paramref name="to"/>.</summary>
    private static List<(int Id, string Caption)> CaptionEdits(TelegramChatIndex index, string from, string to)
    {
        if (index.Files.TryGetValue(from, out var file))
        {
            return [(file.File.MessageId, to)];
        }

        var edits = index.EntriesUnder(from).Select(e => (e.File.MessageId, to + e.RelativePath[from.Length..])).ToList();
        edits.AddRange(index.MarkerIdsUnder(from).Select(m => (m.Id, to + m.Folder[from.Length..] + "/")));
        return edits;
    }

    private async Task TransferAsync(string path, string newPath, bool keepSource, CancellationToken cancellationToken)
    {
        if (TelegramPaths.Split(path) is not (var sourceChatName, var sourceRelative) ||
            TelegramPaths.Split(newPath) is not (var targetChatName, var targetRelative) ||
            sourceRelative == "/" || targetRelative == "/")
        {
            throw CloudProviderException.NotImplemented();
        }

        var client = Require();
        var source = await ChatAsync(sourceChatName, path, cancellationToken).ConfigureAwait(false);
        var target = await ChatAsync(targetChatName, newPath, cancellationToken).ConfigureAwait(false);
        var sourceIndex = await client.IndexAsync(source, cancellationToken).ConfigureAwait(false);
        if (!sourceIndex.Files.ContainsKey(sourceRelative) && !sourceIndex.Folders.Contains(sourceRelative))
        {
            throw CloudProviderException.NotFound(path);
        }

        if (!keepSource && source.Key == target.Key)
        {
            await MoveInsideChatAsync(source, sourceIndex, sourceRelative, targetRelative, cancellationToken).ConfigureAwait(false);
            return;
        }

        var targetIndex = source.Key == target.Key ? sourceIndex : await client.IndexAsync(target, cancellationToken).ConfigureAwait(false);
        if (targetIndex.Files.ContainsKey(targetRelative) || targetIndex.Folders.Contains(targetRelative))
        {
            throw CloudProviderException.CommandFailed(Localization.L("An item named “{0}” already exists.", TelegramPaths.LastComponent(targetRelative)));
        }

        var edits = CaptionEdits(sourceIndex, sourceRelative, targetRelative);
        var newIds = await client.ForwardAsync([.. edits.Select(e => e.Id)], source, target, cancellationToken).ConfigureAwait(false);
        await Parallel.ForEachAsync(
            newIds.Zip(edits),
            new ParallelOptions { MaxDegreeOfParallelism = 4, CancellationToken = cancellationToken },
            async (pair, token) => await client.SetCaptionAsync(pair.Second.Caption, pair.First, target, token).ConfigureAwait(false)).ConfigureAwait(false);
        if (!keepSource)
        {
            await client.DeleteMessagesAsync([.. edits.Select(e => e.Id)], source, cancellationToken).ConfigureAwait(false);
        }
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            _client?.Dispose();
        }

        base.Dispose(disposing);
    }
}
