import Foundation
import UniformTypeIdentifiers
import os

/// What a Telegram account keeps between launches. The authorization keys
/// are the sign-in itself: whoever holds them is signed in as the user.
public struct TelegramCredentials: Codable, Sendable {
    public var apiID: Int32
    public var apiHash: String
    public var phoneNumber: String
    public var homeDC: Int
    public var testMode: Bool
    /// Authorization keys by data center.
    public var authKeys: [Int: Data]
    /// Data centers whose key has been signed in (export/import authorization).
    public var authorizedDCs: Set<Int>
    public var userID: Int64?
    public var userName: String
    public var isPremium: Bool
    /// Data center addresses from `help.getConfig`.
    public var dcAddresses: [Int: String]
    /// Channels FileFluss created, so they're found even if the chat list skips them.
    public var knownChannels: [TelegramChat]

    public init(apiID: Int32, apiHash: String, phoneNumber: String, testMode: Bool) {
        self.apiID = apiID
        self.apiHash = apiHash
        self.phoneNumber = phoneNumber
        self.homeDC = 2
        self.testMode = testMode
        self.authKeys = [:]
        self.authorizedDCs = []
        self.userID = nil
        self.userName = ""
        self.isPremium = false
        self.dcAddresses = [:]
        self.knownChannels = []
    }

    public var isSignedIn: Bool { userID != nil }
}

public enum TelegramCodeDelivery: Sendable, Equatable {
    /// The code went to the user's other Telegram apps.
    case app
    /// By SMS, call or e-mail.
    case other
    /// Telegram signed the user in without a code.
    case signedIn
}

public enum TelegramSignInStep: Sendable, Equatable {
    case done
    case passwordRequired(hint: String?)
}

/// Telegram's API over MTProto, for one account.
actor TelegramAPIClient {
    private(set) var credentials: TelegramCredentials
    private var credentialsDidChange: (@Sendable (TelegramCredentials) -> Void)?
    private let schema = TLSchema.shared

    private var sessions: [Int: TelegramSession] = [:]
    private var opening: [Int: Task<TelegramSession, Error>] = [:]
    private var timeOffset: Int64 = 0
    private var phoneCodeHash: String?

    private var chatList: (date: Date, chats: [(name: String, chat: TelegramChat)])?
    /// A chat's file messages, and the index built from exactly those
    /// (nil until first asked for, and again after any change to them).
    private var messageCache: [String: (date: Date, files: [TelegramMediaFile], index: TelegramChatIndex?)] = [:]
    /// Newest message per chat (or a channel's creation date), shown as the chat's date.
    private var chatDates: [String: Date] = [:]
    private static let listingLifetime: TimeInterval = 20

    static let partSize = 512 * 1024
    static let downloadChunk = 1024 * 1024
    static let parallelParts = 4

    init(credentials: TelegramCredentials) {
        self.credentials = credentials
    }

    func setCredentialsDidChange(_ handler: @escaping @Sendable (TelegramCredentials) -> Void) {
        credentialsDidChange = handler
    }

    private func credentialsChanged() {
        credentialsDidChange?(credentials)
    }

    func close() async {
        for task in opening.values { task.cancel() }
        opening.removeAll()
        for session in sessions.values { await session.close() }
        sessions.removeAll()
    }

    // MARK: - Calls

    /// Calls an API function and returns its decoded result. Waits out short
    /// flood waits, follows data center migrations and reconnects once after
    /// a lost connection.
    func call(_ object: TLObject, dc requestedDC: Int? = nil, timeout: TimeInterval = 60) async throws -> TLValue {
        let function = try schema.combinator(named: object.name)
        let body = try schema.encode(object)
        var dc = requestedDC ?? credentials.homeDC
        var reconnects = 0
        while true {
            let session = try await session(for: dc)
            do {
                let initialized = await session.isInitialized
                let data = try await session.invoke(initialized ? body : try wrapInitConnection(body), timeout: timeout)
                if !initialized { await session.markInitialized() }
                return try schema.decode(data, as: function.type)
            } catch let error as TelegramError {
                if let seconds = error.floodWaitSeconds {
                    guard seconds <= 60 else { throw error }
                    try await Task.sleep(nanoseconds: UInt64(seconds + 1) * 1_000_000_000)
                    continue
                }
                if let target = error.migrateDC, target != dc {
                    if error.rpcMessage?.hasPrefix("FILE_MIGRATE_") == true || credentials.isSignedIn {
                        dc = target
                    } else {
                        credentials.homeDC = target
                        dc = target
                    }
                    continue
                }
                switch error {
                case .connectionClosed, .timeout, .transport:
                    if case .transport(-404) = error {
                        // The server no longer knows this key.
                        credentials.authKeys[dc] = nil
                        credentials.authorizedDCs.remove(dc)
                        credentialsChanged()
                        if dc == credentials.homeDC && credentials.isSignedIn {
                            await drop(dc)
                            throw CloudProviderError.unauthorized
                        }
                    }
                    await drop(dc)
                    reconnects += 1
                    if reconnects > 2 { throw error }
                    continue
                default:
                    if error.isUnauthorized && credentials.isSignedIn { throw CloudProviderError.unauthorized }
                    throw error
                }
            } catch let error as CloudProviderError {
                if case .networkError = error, reconnects < 2 {
                    await drop(dc)
                    reconnects += 1
                    continue
                }
                throw error
            }
        }
    }

    private func wrapInitConnection(_ query: Data) throws -> Data {
        let info = ProcessInfo.processInfo
        let version = info.operatingSystemVersion
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let language = Locale.current.language.languageCode?.identifier ?? "en"
        return try schema.encode(TLObject("invokeWithLayer", [
            "layer": .int(TLSchema.layer),
            "query": .object(TLObject("initConnection", [
                "api_id": .int(credentials.apiID),
                "device_model": .string(Self.deviceModel),
                "system_version": .string("\(Self.systemName) \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"),
                "app_version": .string("FileFluss \(appVersion)"),
                "system_lang_code": .string(language),
                "lang_pack": .string(""),
                "lang_code": .string(language),
                "query": .serialized(query),
            ])),
        ]))
    }

    #if os(macOS)
    private static let deviceModel = "Mac"
    private static let systemName = "macOS"
    #else
    private static let deviceModel = "iPhone"
    private static let systemName = "iOS"
    #endif

    private func drop(_ dc: Int) async {
        opening[dc]?.cancel()
        opening[dc] = nil
        if let session = sessions.removeValue(forKey: dc) { await session.close() }
    }

    private func session(for dc: Int) async throws -> TelegramSession {
        if let session = sessions[dc], !(await session.isClosed) { return session }
        if let task = opening[dc] { return try await task.value }
        let task = Task { try await self.openSession(dc) }
        opening[dc] = task
        defer { opening[dc] = nil }
        let session = try await task.value
        sessions[dc] = session
        return session
    }

    private func openSession(_ dc: Int) async throws -> TelegramSession {
        let address = TelegramDataCenters.address(dc: dc, testMode: credentials.testMode, overrides: credentials.dcAddresses)
        let transport = try await TelegramTCPTransport.connect(host: address.host, port: address.port)
        let session: TelegramSession
        do {
            if let key = credentials.authKeys[dc] {
                session = TelegramSession(dcID: dc, transport: transport, authKey: key, serverSalt: 0, timeOffset: timeOffset)
            } else {
                let result = try await TelegramHandshake.run(over: transport, dcID: dc, testMode: credentials.testMode)
                timeOffset = result.timeOffset
                credentials.authKeys[dc] = result.authKey
                credentialsChanged()
                session = TelegramSession(dcID: dc, transport: transport, authKey: result.authKey,
                                          serverSalt: result.serverSalt, timeOffset: result.timeOffset)
            }
        } catch {
            transport.close()
            throw error
        }
        await session.start()

        // Another data center (where a file lives) has to be told who we are.
        if dc != credentials.homeDC, credentials.isSignedIn, !credentials.authorizedDCs.contains(dc) {
            do {
                let exported = try await call(TLObject("auth.exportAuthorization", ["dc_id": .int(Int32(dc))])).object
                guard let id = exported?["id"]?.long, let bytes = exported?["bytes"]?.data else { throw TelegramError.malformed }
                let importQuery = try schema.encode(TLObject("auth.importAuthorization", ["id": .long(id), "bytes": .bytes(bytes)]))
                _ = try await session.invoke(try wrapInitConnection(importQuery))
                await session.markInitialized()
                credentials.authorizedDCs.insert(dc)
                credentialsChanged()
            } catch {
                await session.close()
                throw error
            }
        }
        return session
    }

    // MARK: - Sign-in

    /// Step 1: Telegram sends a login code.
    func sendCode() async throws -> TelegramCodeDelivery {
        let result = try await call(TLObject("auth.sendCode", [
            "phone_number": .string(credentials.phoneNumber),
            "api_id": .int(credentials.apiID),
            "api_hash": .string(credentials.apiHash),
            "settings": .object(TLObject("codeSettings")),
        ])).object
        guard let result else { throw TelegramError.malformed }
        if result.name == "auth.sentCodeSuccess", let authorization = result["authorization"]?.object {
            try await finishSignIn(authorization)
            return .signedIn
        }
        guard let hash = result["phone_code_hash"]?.string else { throw TelegramError.malformed }
        phoneCodeHash = hash
        return result["type"]?.object?.name == "auth.sentCodeTypeApp" ? .app : .other
    }

    /// Step 2: the code. Accounts with a cloud password continue with step 3.
    func signIn(code: String) async throws -> TelegramSignInStep {
        guard let hash = phoneCodeHash else { throw CloudProviderError.notAuthenticated }
        do {
            let result = try await call(TLObject("auth.signIn", [
                "phone_number": .string(credentials.phoneNumber),
                "phone_code_hash": .string(hash),
                "phone_code": .string(code),
            ])).object
            guard let result else { throw TelegramError.malformed }
            try await finishSignIn(result)
            return .done
        } catch let error as TelegramError where error.rpcMessage == "SESSION_PASSWORD_NEEDED" {
            let password = try await call(TLObject("account.getPassword")).object
            return .passwordRequired(hint: password?["hint"]?.string.flatMap { $0.isEmpty ? nil : $0 })
        }
    }

    /// Step 3: the cloud password (two-step verification), proven with SRP.
    func checkPassword(_ password: String) async throws {
        guard let state = try await call(TLObject("account.getPassword")).object,
              let algo = state["current_algo"]?.object,
              algo.name == "passwordKdfAlgoSHA256SHA256PBKDF2HMACSHA512iter100000SHA256ModPow",
              let salt1 = algo["salt1"]?.data, let salt2 = algo["salt2"]?.data, let g = algo["g"]?.int,
              let p = algo["p"]?.data, let srpB = state["srp_B"]?.data, let srpID = state["srp_id"]?.long else {
            throw TelegramError.malformed
        }
        let answer = try TelegramCrypto.srpAnswer(password: password, salt1: salt1, salt2: salt2, g: g, p: p, srpB: srpB)
        let result = try await call(TLObject("auth.checkPassword", [
            "password": .object(TLObject("inputCheckPasswordSRP", ["srp_id": .long(srpID), "A": .bytes(answer.a), "M1": .bytes(answer.m1)])),
        ])).object
        guard let result else { throw TelegramError.malformed }
        try await finishSignIn(result)
    }

    private func finishSignIn(_ authorization: TLObject) async throws {
        if authorization.name == "auth.authorizationSignUpRequired" {
            throw TelegramError.rpc(code: 400, message: "PHONE_NUMBER_UNOCCUPIED")
        }
        guard let user = authorization["user"]?.object, let id = user["id"]?.long else { throw TelegramError.malformed }
        credentials.userID = id
        credentials.authorizedDCs.insert(credentials.homeDC)
        apply(user: user)
        phoneCodeHash = nil
        credentialsChanged()
        await refreshDataCenters()
    }

    private func apply(user: TLObject) {
        let first = user["first_name"]?.string ?? ""
        let last = user["last_name"]?.string ?? ""
        let full = [first, last].filter { !$0.isEmpty }.joined(separator: " ")
        credentials.userName = full.isEmpty ? (user["username"]?.string ?? credentials.phoneNumber) : full
        credentials.isPremium = user.flag("premium")
    }

    /// Learns the current data center addresses. Best effort.
    func refreshDataCenters() async {
        guard let config = try? await call(TLObject("help.getConfig")).object else { return }
        var addresses: [Int: String] = [:]
        for option in config["dc_options"]?.objects ?? [] {
            guard !option.flag("ipv6"), !option.flag("media_only"), !option.flag("cdn"), !option.flag("tcpo_only"),
                  option["secret"] == nil, let id = option["id"]?.int, let ip = option["ip_address"]?.string,
                  option["port"]?.int == 443 || addresses[Int(id)] == nil else { continue }
            if option["port"]?.int == 443 { addresses[Int(id)] = ip }
        }
        if !addresses.isEmpty {
            credentials.dcAddresses = addresses
            credentialsChanged()
        }
    }


    func logOut() async {
        _ = try? await call(TLObject("auth.logOut"), timeout: 10)
        await close()
    }

    // MARK: - Chats

    private func inputPeer(_ chat: TelegramChat) -> TLValue {
        switch chat.kind {
        case .saved: return .object(TLObject("inputPeerSelf"))
        case .channel(let id, let hash):
            return .object(TLObject("inputPeerChannel", ["channel_id": .long(id), "access_hash": .long(hash)]))
        }
    }

    private func inputChannel(_ chat: TelegramChat) throws -> TLValue {
        guard case .channel(let id, let hash) = chat.kind else { throw CloudProviderError.notImplemented }
        return .object(TLObject("inputChannel", ["channel_id": .long(id), "access_hash": .long(hash)]))
    }

    /// Saved Messages and the broadcast channels this account created.
    func chats() async throws -> [(name: String, chat: TelegramChat)] {
        if let chatList, Date().timeIntervalSince(chatList.date) < Self.listingLifetime { return chatList.chats }
        var channels: [Int64: TelegramChat] = [:]
        for folder in [nil, Int32(1)] {
            var offsetDate: Int32 = 0
            for _ in 0..<30 {
                var request: [String: TLValue] = [
                    "offset_date": .int(offsetDate), "offset_id": .int(0),
                    "offset_peer": .object(TLObject("inputPeerEmpty")), "limit": .int(100), "hash": .long(0),
                ]
                if let folder { request["folder_id"] = .int(folder) }
                guard let page = try await call(TLObject("messages.getDialogs", request)).object,
                      page.name != "messages.dialogsNotModified" else { break }
                for chat in page["chats"]?.objects ?? [] {
                    if let channel = Self.ownChannel(chat) {
                        channels[channel.id] = channel.chat
                        noteActivity(channel.chat, Self.date(chat["date"]?.int))
                    }
                }
                for message in page["messages"]?.objects ?? [] {
                    guard let peer = message["peer_id"]?.object else { continue }
                    let key: String? = switch peer.name {
                    case "peerChannel": peer["channel_id"]?.long.map { "c\($0)" }
                    case "peerUser" where peer["user_id"]?.long == credentials.userID: "saved"
                    default: nil
                    }
                    if let key { noteActivity(key, Self.date(message["date"]?.int)) }
                }
                let dialogs = page["dialogs"]?.objects ?? []
                let dates = (page["messages"]?.objects ?? []).compactMap { $0["date"]?.int }
                guard page.name == "messages.dialogsSlice", dialogs.count >= 100, let oldest = dates.min(),
                      oldest != offsetDate else { break }
                offsetDate = oldest
            }
        }
        // Channels FileFluss made that the chat list didn't show.
        let missing = credentials.knownChannels.filter { chat in
            if case .channel(let id, _) = chat.kind { return channels[id] == nil }
            return false
        }
        if !missing.isEmpty {
            var stillThere: [TelegramChat] = []
            for chat in missing {
                guard let input = try? inputChannel(chat),
                      let result = try? await call(TLObject("channels.getChannels", ["id": .vector([input])])).object else { continue }
                for raw in result["chats"]?.objects ?? [] {
                    if let channel = Self.ownChannel(raw) {
                        channels[channel.id] = channel.chat
                        stillThere.append(channel.chat)
                        noteActivity(channel.chat, Self.date(raw["date"]?.int))
                    }
                }
            }
            credentials.knownChannels.removeAll { known in
                missing.contains { $0.key == known.key } && !stillThere.contains { $0.key == known.key }
            }
            credentialsChanged()
        }
        let named = TelegramPaths.chatNames(Array(channels.values))
        chatList = (Date(), named)
        return named
    }

    /// The chat's newest message date, if the chat list showed one.
    func lastActivity(_ chat: TelegramChat) -> Date? { chatDates[chat.key] }

    private func noteActivity(_ chat: TelegramChat, _ date: Date?) { noteActivity(chat.key, date) }

    private func noteActivity(_ key: String, _ date: Date?) {
        guard let date, chatDates[key].map({ $0 < date }) ?? true else { return }
        chatDates[key] = date
    }

    private static func date(_ seconds: Int32?) -> Date? {
        guard let seconds, seconds > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(seconds))
    }

    static func ownChannel(_ chat: TLObject) -> (id: Int64, chat: TelegramChat)? {
        guard chat.name == "channel", chat.flag("creator"), chat.flag("broadcast"), !chat.flag("left"), !chat.flag("min"),
              let id = chat["id"]?.long, let hash = chat["access_hash"]?.long else { return nil }
        return (id, TelegramChat(kind: .channel(id: id, accessHash: hash), title: chat["title"]?.string ?? ""))
    }

    func chat(named name: String) async throws -> TelegramChat? {
        try await chats().first { $0.name == name }?.chat
    }

    func createChannel(title: String) async throws -> TelegramChat {
        let updates = try await call(TLObject("channels.createChannel", [
            "broadcast": .bool(true), "title": .string(title), "about": .string("FileFluss"),
        ])).object
        guard let raw = updates?["chats"]?.objects.first(where: { $0.name == "channel" }),
              let id = raw["id"]?.long, let hash = raw["access_hash"]?.long else { throw TelegramError.malformed }
        let chat = TelegramChat(kind: .channel(id: id, accessHash: hash), title: title)
        credentials.knownChannels.append(chat)
        credentialsChanged()
        chatList = nil
        return chat
    }

    func renameChannel(_ chat: TelegramChat, to title: String) async throws {
        do {
            _ = try await call(TLObject("channels.editTitle", ["channel": try inputChannel(chat), "title": .string(title)]))
        } catch let error as TelegramError where error.rpcMessage == "CHAT_NOT_MODIFIED" {}
        if let index = credentials.knownChannels.firstIndex(where: { $0.key == chat.key }) {
            credentials.knownChannels[index].title = title
            credentialsChanged()
        }
        chatList = nil
    }

    func deleteChannel(_ chat: TelegramChat) async throws {
        _ = try await call(TLObject("channels.deleteChannel", ["channel": try inputChannel(chat)]))
        credentials.knownChannels.removeAll { $0.key == chat.key }
        credentialsChanged()
        chatList = nil
        messageCache[chat.key] = nil
    }

    // MARK: - Listing

    /// The chat's index, built once per snapshot of its messages: a walk
    /// lists the chat folder by folder, and building the index again for
    /// every folder made that quadratic.
    func index(of chat: TelegramChat) async throws -> TelegramChatIndex {
        let files = try await files(in: chat)
        guard var cached = messageCache[chat.key] else { return TelegramChatIndex(messages: files) }
        if let index = cached.index { return index }
        // From what the cache holds now, so the index always matches it.
        let index = TelegramChatIndex(messages: cached.files)
        cached.index = index
        messageCache[chat.key] = cached
        return index
    }

    private func files(in chat: TelegramChat) async throws -> [TelegramMediaFile] {
        if let cached = messageCache[chat.key], Date().timeIntervalSince(cached.date) < Self.listingLifetime {
            return cached.files
        }
        async let documents = search(chat, filter: "inputMessagesFilterDocument")
        async let media = search(chat, filter: "inputMessagesFilterPhotoVideo")
        async let music = search(chat, filter: "inputMessagesFilterMusic")
        var byID: [Int32: TelegramMediaFile] = [:]
        for file in try await documents + media + music { byID[file.messageID] = file }
        let files = byID.values.sorted { $0.messageID < $1.messageID }
        messageCache[chat.key] = (Date(), files, nil)
        return files
    }

    private func search(_ chat: TelegramChat, filter: String) async throws -> [TelegramMediaFile] {
        var result: [TelegramMediaFile] = []
        var offsetID: Int32 = 0
        var seen = 0
        for _ in 0..<5000 {
            guard let page = try await call(TLObject("messages.search", [
                "peer": inputPeer(chat), "q": .string(""), "filter": .object(TLObject(filter)),
                "min_date": .int(0), "max_date": .int(0), "offset_id": .int(offsetID), "add_offset": .int(0),
                "limit": .int(100), "max_id": .int(0), "min_id": .int(0), "hash": .long(0),
            ])).object else { break }
            let messages = page["messages"]?.objects ?? []
            seen += messages.count
            result.append(contentsOf: messages.compactMap(Self.mediaFile))
            guard let oldest = messages.compactMap({ $0["id"]?.int }).min(), oldest != offsetID,
                  page.name != "messages.messages" else { break }
            if let total = page["count"]?.int, seen >= Int(total) { break }
            offsetID = oldest
        }
        return result
    }

    /// The file a message carries, if any.
    static func mediaFile(_ message: TLObject) -> TelegramMediaFile? {
        guard message.name == "message", let id = message["id"]?.int, let media = message["media"]?.object else { return nil }
        let date = Date(timeIntervalSince1970: TimeInterval(message["date"]?.int ?? 0))
        let caption = message["message"]?.string ?? ""
        if media.name == "messageMediaDocument", let doc = media["document"]?.object, doc.name == "document",
           let docID = doc["id"]?.long, let hash = doc["access_hash"]?.long, let reference = doc["file_reference"]?.data {
            let fileName = doc["attributes"]?.objects.first { $0.name == "documentAttributeFilename" }?["file_name"]?.string
            return TelegramMediaFile(
                messageID: id, date: date, caption: caption, fileName: fileName,
                mimeType: doc["mime_type"]?.string ?? "application/octet-stream",
                size: doc["size"]?.long ?? 0,
                location: .document(id: docID, accessHash: hash, fileReference: reference, dcID: Int(doc["dc_id"]?.int ?? 0)),
                isPhoto: false)
        }
        if media.name == "messageMediaPhoto", let photo = media["photo"]?.object, photo.name == "photo",
           let photoID = photo["id"]?.long, let hash = photo["access_hash"]?.long, let reference = photo["file_reference"]?.data {
            var best: (type: String, size: Int64)?
            for size in photo["sizes"]?.objects ?? [] {
                guard let type = size["type"]?.string else { continue }
                let bytes: Int64
                switch size.name {
                case "photoSize": bytes = Int64(size["size"]?.int ?? 0)
                case "photoSizeProgressive": bytes = Int64(size["sizes"]?.vector?.last?.int ?? 0)
                default: continue
                }
                if bytes > (best?.size ?? -1) { best = (type, bytes) }
            }
            guard let best else { return nil }
            return TelegramMediaFile(
                messageID: id, date: date, caption: caption, fileName: nil, mimeType: "image/jpeg", size: best.size,
                location: .photo(id: photoID, accessHash: hash, fileReference: reference,
                                 dcID: Int(photo["dc_id"]?.int ?? 0), sizeType: best.type),
                isPhoto: true)
        }
        return nil
    }



    private func updateCache(_ chat: TelegramChat, _ change: (inout [TelegramMediaFile]) -> Void) {
        guard var cached = messageCache[chat.key] else { return }
        change(&cached.files)
        cached.index = nil
        messageCache[chat.key] = cached
    }

    // MARK: - Messages

    private static func messages(in updates: TLObject?) -> [TLObject] {
        guard let updates else { return [] }
        var list = updates["updates"]?.objects ?? []
        if updates.name == "updateShort", let single = updates["update"]?.object { list = [single] }
        return list.compactMap { update -> TLObject? in
            switch update.name {
            case "updateNewMessage", "updateNewChannelMessage", "updateEditMessage", "updateEditChannelMessage":
                return update["message"]?.object
            default: return nil
            }
        }
    }

    /// Sets a message's caption: renames and moves inside a chat.
    func setCaption(_ caption: String, messageID: Int32, in chat: TelegramChat) async throws {
        guard caption.count <= TelegramPaths.captionLimit else {
            throw TelegramError.rpc(code: 400, message: "MEDIA_CAPTION_TOO_LONG")
        }
        do {
            _ = try await call(TLObject("messages.editMessage", [
                "peer": inputPeer(chat), "id": .int(messageID), "message": .string(caption),
            ]))
        } catch let error as TelegramError where error.rpcMessage == "MESSAGE_NOT_MODIFIED" {}
        updateCache(chat) { files in
            if let i = files.firstIndex(where: { $0.messageID == messageID }) { files[i].caption = caption }
        }
    }

    func deleteMessages(_ ids: [Int32], in chat: TelegramChat) async throws {
        guard !ids.isEmpty else { return }
        for start in stride(from: 0, to: ids.count, by: 100) {
            let batch = Array(ids[start..<min(start + 100, ids.count)])
            switch chat.kind {
            case .saved:
                _ = try await call(TLObject("messages.deleteMessages", ["revoke": .bool(true), "id": .vector(batch.map { .int($0) })]))
            case .channel:
                _ = try await call(TLObject("channels.deleteMessages", ["channel": try inputChannel(chat), "id": .vector(batch.map { .int($0) })]))
            }
        }
        let removed = Set(ids)
        updateCache(chat) { $0.removeAll { removed.contains($0.messageID) } }
    }

    /// Copies messages to another (or the same) chat without re-uploading.
    /// Returns the new message ids, in the order of `ids`.
    func forward(_ ids: [Int32], from source: TelegramChat, to target: TelegramChat) async throws -> [Int32] {
        var newIDs: [Int32] = []
        for start in stride(from: 0, to: ids.count, by: 100) {
            let batch = Array(ids[start..<min(start + 100, ids.count)])
            let randomIDs = batch.map { _ in TelegramCrypto.randomInt64() }
            let updates = try await call(TLObject("messages.forwardMessages", [
                "drop_author": .bool(true), "from_peer": inputPeer(source), "id": .vector(batch.map { .int($0) }),
                "random_id": .vector(randomIDs.map { .long($0) }), "to_peer": inputPeer(target),
            ])).object
            var byRandom: [Int64: Int32] = [:]
            for update in updates?["updates"]?.objects ?? [] where update.name == "updateMessageID" {
                if let random = update["random_id"]?.long, let id = update["id"]?.int { byRandom[random] = id }
            }
            let added = Self.messages(in: updates).compactMap(Self.mediaFile)
            for random in randomIDs {
                guard let id = byRandom[random] else { throw TelegramError.malformed }
                newIDs.append(id)
            }
            noteActivity(target, added.map(\.date).max())
            updateCache(target) { files in
                let known = Set(files.map(\.messageID))
                files.append(contentsOf: added.filter { !known.contains($0.messageID) })
            }
        }
        return newIDs
    }

    /// A message's file again, with a fresh file reference.
    func refreshedFile(messageID: Int32, in chat: TelegramChat) async throws -> TelegramMediaFile {
        let ids: TLValue = .vector([.object(TLObject("inputMessageID", ["id": .int(messageID)]))])
        let result: TLObject?
        switch chat.kind {
        case .saved: result = try await call(TLObject("messages.getMessages", ["id": ids])).object
        case .channel: result = try await call(TLObject("channels.getMessages", ["channel": try inputChannel(chat), "id": ids])).object
        }
        guard let file = (result?["messages"]?.objects ?? []).compactMap(Self.mediaFile).first else {
            throw CloudProviderError.notFound(String(messageID))
        }
        updateCache(chat) { files in
            if let i = files.firstIndex(where: { $0.messageID == messageID }) { files[i].location = file.location }
        }
        return file
    }

    // MARK: - Upload

    /// Uploads a local file as a document with `caption`; returns its message.
    @discardableResult
    func upload(from localURL: URL, fileName: String, caption: String, to chat: TelegramChat,
                onBytes: ByteProgressHandler?) async throws -> TelegramMediaFile {
        guard caption.count <= TelegramPaths.captionLimit else {
            throw TelegramError.rpc(code: 400, message: "MEDIA_CAPTION_TOO_LONG")
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: localURL.path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else {
            throw CloudProviderError.commandFailed(L10n.text("Telegram can't store empty files."))
        }
        let limit = credentials.isPremium ? TelegramProvider.premiumUploadLimit : TelegramProvider.uploadLimit
        guard size <= limit else { throw CloudProviderError.fileTooLarge(fileBytes: size, providerLimitBytes: limit) }

        let handle = try FileHandle(forReadingFrom: localURL)
        defer { try? handle.close() }
        let fileID = TelegramCrypto.randomInt64()
        let parts = Int((size + Int64(Self.partSize) - 1) / Int64(Self.partSize))
        let big = size > 10 * 1024 * 1024
        try await withThrowingTaskGroup(of: Int.self) { group in
            var inFlight = 0
            for part in 0..<parts {
                if inFlight >= Self.parallelParts, let done = try await group.next() {
                    inFlight -= 1
                    onBytes?(Int64(done))
                }
                try Task.checkCancellation()
                guard let data = try handle.read(upToCount: Self.partSize), !data.isEmpty else { throw TelegramError.malformed }
                let request: TLObject = big
                    ? TLObject("upload.saveBigFilePart", ["file_id": .long(fileID), "file_part": .int(Int32(part)),
                                                          "file_total_parts": .int(Int32(parts)), "bytes": .bytes(data)])
                    : TLObject("upload.saveFilePart", ["file_id": .long(fileID), "file_part": .int(Int32(part)), "bytes": .bytes(data)])
                let length = data.count
                group.addTask { try await self.savePart(request, length: length) }
                inFlight += 1
            }
            for try await done in group { onBytes?(Int64(done)) }
        }

        let inputFile: TLObject = big
            ? TLObject("inputFileBig", ["id": .long(fileID), "parts": .int(Int32(parts)), "name": .string(fileName)])
            : TLObject("inputFile", ["id": .long(fileID), "parts": .int(Int32(parts)), "name": .string(fileName), "md5_checksum": .string("")])
        let mime = UTType(filenameExtension: (fileName as NSString).pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        let updates = try await call(TLObject("messages.sendMedia", [
            "peer": inputPeer(chat),
            "media": .object(TLObject("inputMediaUploadedDocument", [
                "force_file": .bool(true), "file": .object(inputFile), "mime_type": .string(mime),
                "attributes": .vector([.object(TLObject("documentAttributeFilename", ["file_name": .string(fileName)]))]),
            ])),
            "message": .string(caption),
            "random_id": .long(TelegramCrypto.randomInt64()),
        ]), timeout: 120).object
        guard let file = Self.messages(in: updates).compactMap(Self.mediaFile).first else { throw TelegramError.malformed }
        noteActivity(chat, file.date)
        updateCache(chat) { files in
            files.removeAll { $0.messageID == file.messageID }
            files.append(file)
        }
        return file
    }

    /// Saves one part. `call` already waits out flood waits and reconnects
    /// after a lost connection; a server-side failure (RPC 500, or -503
    /// "Timeout") is retried here, since saving the same part again simply
    /// replaces it.
    private func savePart(_ request: TLObject, length: Int) async throws -> Int {
        let policy = ChunkRetry.policy
        var attempt = 1
        while true {
            try Task.checkCancellation()
            do {
                guard try await call(request).bool == true else { throw TelegramError.malformed }
                return length
            } catch let error as TelegramError where attempt < policy.attempts && error.isServerFailure {
                try await ChunkRetry.pause(ChunkRetry.delay(afterFailures: attempt, policy: policy))
                attempt += 1
            }
        }
    }

    // MARK: - Download

    func download(_ initial: TelegramMediaFile, in chat: TelegramChat, to localURL: URL, onBytes: ByteProgressHandler?) async throws {
        var file = initial
        FileManager.default.createFile(atPath: localURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: localURL)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)
        guard file.size > 0 else { return }
        let chunks = Int((file.size + Int64(Self.downloadChunk) - 1) / Int64(Self.downloadChunk))

        func location(_ file: TelegramMediaFile) -> TLObject {
            switch file.location {
            case .document(let id, let hash, let reference, _):
                return TLObject("inputDocumentFileLocation", ["id": .long(id), "access_hash": .long(hash),
                                                               "file_reference": .bytes(reference), "thumb_size": .string("")])
            case .photo(let id, let hash, let reference, _, let type):
                return TLObject("inputPhotoFileLocation", ["id": .long(id), "access_hash": .long(hash),
                                                            "file_reference": .bytes(reference), "thumb_size": .string(type)])
            }
        }

        var next = 0
        var refreshed = false
        // A batch fetched again after a refreshed file reference re-reads
        // chunks already written; each chunk counts towards progress once,
        // so the bar never passes 100%.
        var counted = Set<Int>()
        while next < chunks {
            let batchStart = next
            let batchEnd = min(chunks, next + Self.parallelParts * 2)
            let inputLocation = location(file)
            let dc = file.location.dcID
            do {
                try await withThrowingTaskGroup(of: (Int, Data).self) { group in
                    var inFlight = 0
                    var chunk = batchStart
                    while chunk < batchEnd || inFlight > 0 {
                        while inFlight < Self.parallelParts && chunk < batchEnd {
                            let index = chunk
                            group.addTask {
                                let result = try await self.call(TLObject("upload.getFile", [
                                    "location": .object(inputLocation),
                                    "offset": .long(Int64(index) * Int64(Self.downloadChunk)),
                                    "limit": .int(Int32(Self.downloadChunk)),
                                ]), dc: dc > 0 ? dc : nil, timeout: 120).object
                                guard result?.name == "upload.file", let bytes = result?["bytes"]?.data else {
                                    throw TelegramError.malformed
                                }
                                return (index, bytes)
                            }
                            chunk += 1
                            inFlight += 1
                        }
                        guard let (index, bytes) = try await group.next() else { break }
                        inFlight -= 1
                        try handle.seek(toOffset: UInt64(index) * UInt64(Self.downloadChunk))
                        try handle.write(contentsOf: bytes)
                        if counted.insert(index).inserted {
                            onBytes?(Int64(bytes.count))
                        }
                    }
                }
                next = batchEnd
            } catch let error as TelegramError where error.rpcMessage?.hasPrefix("FILE_REFERENCE_") == true && !refreshed {
                // File references expire; fetch the message again and go on
                // from the first chunk of this batch.
                refreshed = true
                file = try await refreshedFile(messageID: file.messageID, in: chat)
            }
        }
        try handle.truncate(atOffset: UInt64(file.size))
    }
}
