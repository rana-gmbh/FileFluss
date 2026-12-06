import Foundation
import os

private let telegramProviderLog = Logger(subsystem: "com.rana.FileFluss", category: "telegramProvider")

/// Telegram as cloud storage, over Telegram's own protocol (MTProto) with
/// the user's api_id/api_hash from my.telegram.org. Signs in with the phone
/// number, the login code Telegram sends and, if set, the cloud password.
/// See `TelegramIndex.swift` for how chats and captions become folders.
public final class TelegramProvider: CloudProvider, @unchecked Sendable {
    public let providerType: CloudProviderType = .telegram

    /// 4000 parts of 512 KB: Telegram's limit without Premium.
    public static let uploadLimit: Int64 = 4000 * 512 * 1024
    /// 8000 parts of 512 KB with Premium.
    public static let premiumUploadLimit: Int64 = 8000 * 512 * 1024
    public static let apiDevelopmentURL = URL(string: "https://my.telegram.org/apps")!

    private var apiClient: TelegramAPIClient?
    /// The sign-in in progress, until the code (and password) went through.
    private var pendingClient: TelegramAPIClient?
    private let keychainKey: String

    public var isAuthenticated: Bool {
        get async { apiClient != nil }
    }

    public init(accountId: UUID = UUID()) {
        self.keychainKey = Self.keychainKey(accountId: accountId)
        restoreCredentials()
    }

    public static func keychainKey(accountId: UUID) -> String { "telegram.\(accountId.uuidString)" }

    /// The api_id, api_hash and phone number an account signed in with, for its edit sheet.
    public static func savedSignIn(accountId: UUID) -> (apiID: String, apiHash: String, phoneNumber: String)? {
        guard let creds = KeychainService.load(key: keychainKey(accountId: accountId), as: TelegramCredentials.self) else { return nil }
        return (String(creds.apiID), creds.apiHash, "+" + creds.phoneNumber)
    }

    // MARK: - Sign-in

    /// Telegram wants the number in international form without "+" or spaces.
    public static func normalizedPhoneNumber(_ text: String) -> String {
        var digits = text.filter(\.isNumber)
        if text.trimmingCharacters(in: .whitespaces).hasPrefix("00"), digits.hasPrefix("00") { digits.removeFirst(2) }
        return digits
    }

    /// Checks the api_id/api_hash pair's shape before anything is sent.
    public static func validateAPICredentials(apiID: String, apiHash: String) -> Int32? {
        let hash = apiHash.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let id = Int32(apiID.trimmingCharacters(in: .whitespacesAndNewlines)), id > 0,
              hash.count == 32, hash.allSatisfy(\.isHexDigit) else { return nil }
        return id
    }

    /// Step 1: asks Telegram for a login code. Numbers starting with 99966
    /// are Telegram's test numbers and go to its test servers.
    public func beginSignIn(apiID: Int32, apiHash: String, phoneNumber: String) async throws -> TelegramCodeDelivery {
        let phone = Self.normalizedPhoneNumber(phoneNumber)
        guard phone.count >= 5 else { throw TelegramError.rpc(code: 400, message: "PHONE_NUMBER_INVALID") }
        if let old = pendingClient { await old.close() }
        let credentials = TelegramCredentials(apiID: apiID, apiHash: apiHash.trimmingCharacters(in: .whitespacesAndNewlines),
                                              phoneNumber: phone, testMode: phone.hasPrefix("99966"))
        let client = TelegramAPIClient(credentials: credentials)
        pendingClient = client
        let delivery = try await client.sendCode()
        if delivery == .signedIn { try await adopt(client) }
        return delivery
    }

    /// Step 2: the login code.
    public func submitCode(_ code: String) async throws -> TelegramSignInStep {
        guard let client = pendingClient else { throw CloudProviderError.notAuthenticated }
        let step = try await client.signIn(code: code.filter(\.isNumber))
        if step == .done { try await adopt(client) }
        return step
    }

    /// Step 3, for accounts with two-step verification: the cloud password.
    public func submitPassword(_ password: String) async throws {
        guard let client = pendingClient else { throw CloudProviderError.notAuthenticated }
        try await client.checkPassword(password)
        try await adopt(client)
    }

    /// Ends a sign-in that wasn't finished.
    public func cancelSignIn() async {
        if let client = pendingClient { await client.close() }
        pendingClient = nil
    }

    private func adopt(_ client: TelegramAPIClient) async throws {
        let credentials = await client.credentials
        try KeychainService.save(key: keychainKey, value: credentials)
        if let old = apiClient, old !== client { await old.close() }
        apiClient = client
        pendingClient = nil
        persistCredentialChanges(from: client)
        telegramProviderLog.info("[Telegram] Signed in (DC\(credentials.homeDC))")
    }

    /// The account's name, for the account list.
    public func accountName() async -> String {
        guard let apiClient else { return "" }
        return await apiClient.credentials.userName
    }

    public func authenticate() async throws {
        throw CloudProviderError.notAuthenticated
    }

    public func disconnect() async throws {
        if let apiClient { await apiClient.logOut() }
        apiClient = nil
        try KeychainService.delete(key: keychainKey)
    }

    public var maxUploadFileSize: Int64? {
        get async {
            guard let apiClient else { return Self.uploadLimit }
            return await apiClient.credentials.isPremium ? Self.premiumUploadLimit : Self.uploadLimit
        }
    }

    // MARK: - Paths

    private enum Resolved {
        case root
        case folder(TelegramChat, chatName: String, relative: String, index: TelegramChatIndex)
        case file(TelegramChat, chatName: String, entry: TelegramIndexEntry, index: TelegramChatIndex)
    }

    private func client() throws -> TelegramAPIClient {
        guard let apiClient else { throw CloudProviderError.notAuthenticated }
        return apiClient
    }

    private func chat(named name: String, path: String) async throws -> TelegramChat {
        guard let chat = try await client().chat(named: name) else { throw CloudProviderError.notFound(path) }
        return chat
    }

    private func resolve(_ path: String) async throws -> Resolved {
        guard let (chatName, relative) = TelegramPaths.split(path) else { return .root }
        let chat = try await chat(named: chatName, path: path)
        let index = try await client().index(of: chat)
        if let entry = index.files[relative] { return .file(chat, chatName: chatName, entry: entry, index: index) }
        if index.folders.contains(relative) { return .folder(chat, chatName: chatName, relative: relative, index: index) }
        throw CloudProviderError.notFound(path)
    }

    private func fullPath(_ chatName: String, _ relative: String) -> String {
        relative == "/" ? "/" + chatName : "/" + chatName + relative
    }

    private func folderItem(chat: TelegramChat, chatName: String, relative: String, date: Date?) -> CloudFileItem {
        let isChat = relative == "/"
        let isSaved = isChat && chat.kind == .saved
        return CloudFileItem(
            id: "telegram:\(chat.key):\(relative)",
            name: isChat ? chatName : TelegramPaths.lastComponent(relative),
            path: fullPath(chatName, relative),
            isDirectory: true,
            size: 0,
            modificationDate: date ?? Date(timeIntervalSince1970: 0),
            checksum: nil,
            symbolIconOverride: isSaved ? "bookmark.fill" : nil,
            role: isSaved ? .driveRoot : .normal
        )
    }

    private func fileItem(chat: TelegramChat, chatName: String, entry: TelegramIndexEntry) -> CloudFileItem {
        CloudFileItem(
            id: "telegram:\(chat.key)#\(entry.file.messageID)",
            name: entry.name,
            path: fullPath(chatName, entry.relativePath),
            isDirectory: false,
            size: entry.file.size,
            modificationDate: entry.file.date,
            checksum: nil
        )
    }

    // MARK: - Listing

    public func listDirectory(at path: String) async throws -> [CloudFileItem] {
        switch try await resolve(path) {
        case .root:
            let client = try client()
            var items: [CloudFileItem] = []
            for (name, chat) in try await client.chats() {
                items.append(folderItem(chat: chat, chatName: name, relative: "/", date: await client.lastActivity(chat)))
            }
            return items
        case .folder(let chat, let chatName, let relative, let index):
            let children = index.children(of: relative)
            let folders = children.folders.map { name -> CloudFileItem in
                let path = TelegramPaths.join(relative, name)
                return folderItem(chat: chat, chatName: chatName, relative: path, date: index.folderDates[path])
            }
            return folders + children.files.map { fileItem(chat: chat, chatName: chatName, entry: $0) }
        case .file:
            throw CloudProviderError.notFound(path)
        }
    }

    public func getFileMetadata(at path: String) async throws -> CloudFileItem {
        switch try await resolve(path) {
        case .root:
            return CloudFileItem(id: "telegram:root", name: "/", path: "/", isDirectory: true, size: 0,
                                 modificationDate: Date(timeIntervalSince1970: 0), checksum: nil)
        case .folder(let chat, let chatName, let relative, let index):
            var date = index.folderDates[relative]
            if date == nil, relative == "/" { date = await (try? client())?.lastActivity(chat) }
            return folderItem(chat: chat, chatName: chatName, relative: relative, date: date)
        case .file(let chat, let chatName, let entry, _):
            return fileItem(chat: chat, chatName: chatName, entry: entry)
        }
    }

    public func folderSize(at path: String) async throws -> Int64 {
        switch try await resolve(path) {
        case .root:
            var total: Int64 = 0
            for (_, chat) in try await client().chats() {
                total += try await client().index(of: chat).entries(under: "/").reduce(0) { $0 + $1.file.size }
            }
            return total
        case .folder(_, _, let relative, let index):
            return index.entries(under: relative).reduce(0) { $0 + $1.file.size }
        case .file(_, _, let entry, _):
            return entry.file.size
        }
    }

    // MARK: - Transfers

    public func downloadFile(remotePath: String, to localURL: URL) async throws {
        try await downloadFile(remotePath: remotePath, to: localURL, onBytes: nil)
    }

    public func downloadFile(remotePath: String, to localURL: URL, onBytes: ByteProgressHandler?) async throws {
        guard case .file(let chat, _, let entry, _) = try await resolve(remotePath) else {
            throw CloudProviderError.notFound(remotePath)
        }
        // Into a temporary file first, like every URLSession download: the
        // client writes in place, and a failed or cancelled download straight
        // onto `localURL` would leave a cut-off file where the user's own
        // copy was.
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileFluss-telegram-\(UUID().uuidString)")
        do {
            try await client().download(entry.file, in: chat, to: temporary, onBytes: onBytes)
            try FileSystemService.placeDownload(from: temporary, at: localURL)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    public func uploadFile(from localURL: URL, to remotePath: String) async throws {
        try await uploadFile(from: localURL, to: remotePath, onBytes: nil)
    }

    public func uploadFile(from localURL: URL, to remotePath: String, onBytes: ByteProgressHandler?) async throws {
        guard let (chatName, relative) = TelegramPaths.split(remotePath), relative != "/" else {
            throw CloudProviderError.commandFailed(L10n.text("On Telegram, files go into Saved Messages or a channel, not the top level."))
        }
        try await CloudProviderError.enforceUploadSizeLimit(localURL, provider: self)
        let chat = try await chat(named: chatName, path: remotePath)
        let client = try client()
        let index = try await client.index(of: chat)
        guard !index.folders.contains(relative) else {
            throw CloudProviderError.commandFailed(L10n.format("A folder named “%@” already exists.", TelegramPaths.lastComponent(relative)))
        }
        let existing = index.files[relative]
        let file = try await client.upload(from: localURL, fileName: TelegramPaths.lastComponent(relative),
                                           caption: relative, to: chat, onBytes: onBytes)
        // Replacing a file: the old message goes once the new one is there.
        if let existing, existing.file.messageID != file.messageID {
            try await client.deleteMessages([existing.file.messageID], in: chat)
        }
    }

    // MARK: - Changes

    public func createDirectory(at path: String) async throws {
        guard let (chatName, relative) = TelegramPaths.split(path) else { return }
        let client = try client()
        if relative == "/" {
            if try await client.chat(named: chatName) != nil { return }
            _ = try await client.createChannel(title: chatName)
            return
        }
        let chat = try await chat(named: chatName, path: path)
        let index = try await client.index(of: chat)
        if index.folders.contains(relative) { return }
        if index.files[relative] != nil {
            throw CloudProviderError.commandFailed(L10n.format("A file named “%@” already exists.", TelegramPaths.lastComponent(relative)))
        }
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("filefluss-telegram-\(UUID().uuidString)")
        try TelegramPaths.folderMarkerContent.write(to: marker)
        defer { try? FileManager.default.removeItem(at: marker) }
        try await client.upload(from: marker, fileName: TelegramPaths.folderMarkerName, caption: relative + "/", to: chat, onBytes: nil)
    }

    public func deleteItem(at path: String) async throws {
        let client = try client()
        switch try await resolve(path) {
        case .root:
            throw CloudProviderError.commandFailed(L10n.text("This item can't be deleted."))
        case .folder(let chat, _, let relative, let index):
            if relative == "/" {
                guard chat.kind != .saved else {
                    throw CloudProviderError.commandFailed(L10n.text("Saved Messages can't be deleted or renamed."))
                }
                try await client.deleteChannel(chat)
                return
            }
            let ids = index.entries(under: relative).map(\.file.messageID) + index.markerIDs(under: relative).map(\.id)
            try await client.deleteMessages(ids, in: chat)
        case .file(let chat, _, let entry, _):
            try await client.deleteMessages([entry.file.messageID], in: chat)
        }
    }

    public func renameItem(at path: String, to newName: String) async throws {
        guard !newName.isEmpty, !newName.contains("/") else {
            throw CloudProviderError.commandFailed(L10n.text("Names can't contain “/”."))
        }
        let client = try client()
        switch try await resolve(path) {
        case .root:
            throw CloudProviderError.commandFailed(L10n.text("This item can't be renamed."))
        case .folder(let chat, _, let relative, let index):
            if relative == "/" {
                guard chat.kind != .saved else {
                    throw CloudProviderError.commandFailed(L10n.text("Saved Messages can't be deleted or renamed."))
                }
                try await client.renameChannel(chat, to: newName)
                return
            }
            try await moveInsideChat(chat, index: index, from: relative,
                                     to: TelegramPaths.join(TelegramPaths.parent(relative), newName))
        case .file(let chat, _, let entry, let index):
            try await moveInsideChat(chat, index: index, from: entry.relativePath,
                                     to: TelegramPaths.join(TelegramPaths.parent(entry.relativePath), newName))
        }
    }

    public func moveItem(at path: String, toPath newPath: String) async throws {
        try await transfer(from: path, to: newPath, keepSource: false)
    }

    public func copyItem(at path: String, toPath newPath: String) async throws {
        try await transfer(from: path, to: newPath, keepSource: true)
    }

    public var canCopyDirectoriesServerSide: Bool {
        get async { true }
    }

    public func storageQuota() async throws -> CloudStorageQuota? {
        nil  // Telegram has no storage quota, only a per-file limit.
    }

    // MARK: - Moving and copying

    /// Moves inside one chat by rewriting captions; nothing is uploaded again.
    private func moveInsideChat(_ chat: TelegramChat, index: TelegramChatIndex, from: String, to: String) async throws {
        guard from != to else { return }
        guard index.files[to] == nil, !index.folders.contains(to) else {
            throw CloudProviderError.commandFailed(L10n.format("An item named “%@” already exists.", TelegramPaths.lastComponent(to)))
        }
        guard !to.hasPrefix(from + "/") else {
            throw CloudProviderError.commandFailed(L10n.text("A folder can't be moved into itself."))
        }
        let client = try client()
        let edits = captionEdits(index: index, from: from, to: to)
        try await withThrowingTaskGroup(of: Void.self) { group in
            var inFlight = 0
            for edit in edits {
                if inFlight >= 4 { try await group.next(); inFlight -= 1 }
                group.addTask { try await client.setCaption(edit.caption, messageID: edit.id, in: chat) }
                inFlight += 1
            }
            try await group.waitForAll()
        }
    }

    /// The new caption of every message under `from` when it becomes `to`.
    private func captionEdits(index: TelegramChatIndex, from: String, to: String) -> [(id: Int32, caption: String)] {
        if let file = index.files[from] { return [(file.file.messageID, to)] }
        var edits = index.entries(under: from).map { entry in
            (entry.file.messageID, to + entry.relativePath.dropFirst(from.count))
        }
        edits += index.markerIDs(under: from).map { marker in
            (marker.id, to + marker.folder.dropFirst(from.count) + "/")
        }
        return edits
    }

    private func transfer(from path: String, to newPath: String, keepSource: Bool) async throws {
        guard let (sourceChatName, sourceRelative) = TelegramPaths.split(path),
              let (targetChatName, targetRelative) = TelegramPaths.split(newPath),
              sourceRelative != "/", targetRelative != "/" else {
            throw CloudProviderError.notImplemented
        }
        let client = try client()
        let source = try await chat(named: sourceChatName, path: path)
        let target = try await chat(named: targetChatName, path: newPath)
        let sourceIndex = try await client.index(of: source)
        guard sourceIndex.files[sourceRelative] != nil || sourceIndex.folders.contains(sourceRelative) else {
            throw CloudProviderError.notFound(path)
        }
        if !keepSource && source.key == target.key {
            try await moveInsideChat(source, index: sourceIndex, from: sourceRelative, to: targetRelative)
            return
        }
        let targetIndex = source.key == target.key ? sourceIndex : try await client.index(of: target)
        guard targetIndex.files[targetRelative] == nil, !targetIndex.folders.contains(targetRelative) else {
            throw CloudProviderError.commandFailed(L10n.format("An item named “%@” already exists.", TelegramPaths.lastComponent(targetRelative)))
        }
        let edits = captionEdits(index: sourceIndex, from: sourceRelative, to: targetRelative)
        let newIDs = try await client.forward(edits.map(\.id), from: source, to: target)
        try await withThrowingTaskGroup(of: Void.self) { group in
            var inFlight = 0
            for (newID, edit) in zip(newIDs, edits) {
                if inFlight >= 4 { try await group.next(); inFlight -= 1 }
                group.addTask { try await client.setCaption(edit.caption, messageID: newID, in: target) }
                inFlight += 1
            }
            try await group.waitForAll()
        }
        if !keepSource {
            try await client.deleteMessages(edits.map(\.id), in: source)
        }
    }

    // MARK: - Credentials

    private func persistCredentialChanges(from client: TelegramAPIClient) {
        let key = keychainKey
        Task {
            await client.setCredentialsDidChange { creds in
                guard creds.isSignedIn else { return }
                try? KeychainService.update(key: key, value: creds)
            }
        }
    }

    private func restoreCredentials() {
        guard let creds = KeychainService.load(key: keychainKey, as: TelegramCredentials.self), creds.isSignedIn else { return }
        let client = TelegramAPIClient(credentials: creds)
        apiClient = client
        persistCredentialChanges(from: client)
    }
}
