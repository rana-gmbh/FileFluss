import Foundation
import os
import CryptoKit
import CoreImage
import ImageIO
import UniformTypeIdentifiers

private let cloud115Log = Logger(subsystem: "com.rana.FileFluss", category: "cloud115")

/// What an account keeps of its 115 sign-in.
public struct Cloud115Credentials: Codable, Sendable {
    /// How the account signed in, which decides the API it talks to.
    public enum Kind: String, Codable, Sendable {
        /// 115's Open Platform, with the user's own AppID: documented,
        /// OAuth tokens that refresh themselves.
        case openPlatform
        /// The session 115's own apps get from a QR sign-in: the web API,
        /// with cookies that last until 115 ends the session.
        case cookie
    }

    public var kind: Kind
    /// The Open Platform AppID the tokens belong to. Empty for `.cookie`.
    public var appID: String
    public var accessToken: String
    public var refreshToken: String
    public var expiresAt: Date
    /// `UID=…; CID=…; SEID=…; KID=…` for `.cookie`, empty otherwise.
    public var cookie: String
    public var userID: String
    public var userName: String

    public init(
        kind: Kind,
        appID: String = "",
        accessToken: String = "",
        refreshToken: String = "",
        expiresAt: Date = .distantFuture,
        cookie: String = "",
        userID: String,
        userName: String
    ) {
        self.kind = kind
        self.appID = appID
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.cookie = cookie
        self.userID = userID
        self.userName = userName
    }
}

/// A QR sign-in in progress: show `imageData`, then wait with
/// `Cloud115APIClient.completeQRLogin`.
public struct Cloud115QRCode: Sendable {
    public let uid: String
    public let time: String
    public let sign: String
    /// What the QR code holds (a `https://115.com/scan/…` link).
    public let content: String
    /// The code as a PNG.
    public let imageData: Data?
    /// The AppID for an Open Platform sign-in, nil for 115's own.
    let appID: String?
    let codeVerifier: String?
}

/// One item of a 115 folder.
struct Cloud115Entry: Sendable, Equatable {
    var id: String
    var name: String
    var isFolder: Bool
    var size: Int64
    var pickCode: String
    var sha1: String
    var modified: Date?

    static let root = Cloud115Entry(id: "0", name: "", isFolder: true, size: 0, pickCode: "", sha1: "", modified: nil)

    func cloudFileItem(parentPath: String) -> CloudFileItem {
        CloudFileItem(
            id: id,
            name: name,
            path: Cloud115APIClient.join(parentPath, name),
            isDirectory: isFolder,
            size: isFolder ? 0 : size,
            modificationDate: modified ?? .distantPast,
            checksum: sha1.isEmpty ? nil : sha1.lowercased()
        )
    }
}

/// 115 (115.com), China's large personal cloud drive.
///
/// Two ways in, one client. With an Open Platform AppID the account uses
/// 115's documented API (proapi.115.com/open/…) and OAuth tokens. Without
/// one, it signs in the way 115's own apps do — a QR code scanned in the 115
/// app — and uses the web API those apps use (webapi.115.com). Both address
/// everything by numeric id, the root being "0"; FileFluss addresses by
/// path, so the client keeps a path → entry cache filled from listings.
///
/// 115 limits how fast one client may call it and answers a burst with an
/// HTML page and HTTP 405, so calls are spaced out.
public actor Cloud115APIClient {
    // MARK: - Hosts

    static let openAPI = "https://proapi.115.com"
    static let passportAPI = "https://passportapi.115.com"
    static let qrAPI = "https://qrcodeapi.115.com"
    static let webAPI = "https://webapi.115.com"

    /// Where to create an Open Platform app and find its AppID.
    public static let openPlatformURL = URL(string: "https://open.115.com")!

    /// 115 hands out download links only to clients that look like its own,
    /// and binds each link to the User-Agent that asked for it.
    static let userAgent = "Mozilla/5.0 115Browser/\(Cloud115Crypto.uploadAppVersion)"
    /// What 115's own clients send when they start an upload.
    static let uploadUserAgent = {
        let version = Cloud115Crypto.uploadAppVersion
        return "Mozilla/5.0 115disk/\(version) 115Browser/\(version) 115wangpan_android/\(version)"
    }()

    /// Which of 115's own app sessions the QR sign-in takes over. A sign-in
    /// ends that app's earlier session on the same account, so it's one
    /// people rarely use: the Alipay mini program.
    static let cookieLoginApp = "alipaymini"

    /// The Open Platform serves at most this many entries per page.
    static let pageSize = 1150
    /// Minimum time between two API calls.
    static let requestSpacing: TimeInterval = 0.4
    /// Files from this size up go to OSS in parts.
    static let multipartThreshold: Int64 = 256 * 1024 * 1024
    static let minimumPartSize: Int64 = 20 * 1024 * 1024

    // MARK: - State

    public private(set) var credentials: Cloud115Credentials
    private var credentialsDidChange: (@Sendable (Cloud115Credentials) -> Void)?
    private var inflightRefresh: Task<Cloud115Credentials, Error>?
    private let session: URLSession
    private var nextRequestSlot = Date.distantPast
    /// Path → entry. "/" is the root.
    private var pathCache: [String: Cloud115Entry] = ["/": .root]
    /// `user_id` and `userkey` for the cookie upload, fetched once.
    private var uploadIdentity: (userID: String, userKey: String)?

    public init(credentials: Cloud115Credentials, session: URLSession? = nil) {
        self.credentials = credentials
        self.session = session ?? URLSession(configuration: Self.sessionConfiguration())
    }

    /// No cookie jar: the cookie sign-in sends its cookies by hand, so one
    /// account's session can't leak into another's.
    static func sessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.fileTransfer()
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        return configuration
    }

    public func setCredentialsDidChange(_ handler: @escaping @Sendable (Cloud115Credentials) -> Void) {
        credentialsDidChange = handler
    }

    public func userDisplayName() -> String {
        credentials.userName.isEmpty ? credentials.userID : credentials.userName
    }

    // MARK: - QR sign-in

    /// Starts a sign-in. With an AppID it's the Open Platform's device-code
    /// flow (PKCE, no secret); without, 115's own QR sign-in.
    public static func beginQRLogin(appID: String?, session: URLSession = .shared) async throws -> Cloud115QRCode {
        let appID = appID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let appID, !appID.isEmpty {
            let verifier = randomVerifier()
            let challenge = base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
            let json = try await postForm(
                session: session,
                url: URL(string: "\(passportAPI)/open/authDeviceCode")!,
                fields: [("client_id", appID), ("code_challenge", challenge), ("code_challenge_method", "sha256")]
            )
            let data = try passportData(json)
            return try qrCode(from: data, appID: appID, verifier: verifier)
        }
        let json = try await getJSON(session: session, url: URL(string: "\(qrAPI)/api/1.0/web/1.0/token/")!)
        let data = try passportData(json)
        return try qrCode(from: data, appID: nil, verifier: nil)
    }

    private static func qrCode(from data: [String: Any], appID: String?, verifier: String?) throws -> Cloud115QRCode {
        guard let uid = string(data["uid"]), let time = string(data["time"]), let sign = string(data["sign"]),
              let content = string(data["qrcode"]), !uid.isEmpty else {
            throw CloudProviderError.invalidResponse
        }
        return Cloud115QRCode(
            uid: uid, time: time, sign: sign, content: content,
            imageData: qrImage(for: content),
            appID: appID, codeVerifier: verifier
        )
    }

    /// Waits until the code was scanned and confirmed in the 115 app, then
    /// signs in. Throws when the code expires or the sign-in is declined.
    public static func completeQRLogin(_ qr: Cloud115QRCode, session: URLSession = .shared) async throws -> Cloud115Credentials {
        let deadline = Date().addingTimeInterval(300)
        var confirmed = false
        while !confirmed {
            try Task.checkCancellation()
            guard Date() < deadline else { throw qrExpired }
            var components = URLComponents(string: "\(qrAPI)/get/status/")!
            components.queryItems = [
                URLQueryItem(name: "uid", value: qr.uid),
                URLQueryItem(name: "time", value: qr.time),
                URLQueryItem(name: "sign", value: qr.sign),
                URLQueryItem(name: "_", value: "\(Int(Date().timeIntervalSince1970))"),
            ]
            let json: [String: Any]
            do {
                // A long poll: 115 answers when the status changes or its
                // own timeout runs out.
                json = try await getJSON(session: session, url: components.url!, timeout: 45)
            } catch let error as URLError where error.code == .timedOut {
                continue
            }
            if let state = int64(json["state"]), state == 0 { throw qrExpired }
            let status = int64((json["data"] as? [String: Any])?["status"]) ?? 0
            switch status {
            case 2: confirmed = true
            case -1: throw qrExpired
            case -2: throw CloudProviderError.commandFailed(L10n.text("The sign-in was declined in the 115 app."))
            default:
                // Waiting or scanned; 115 may answer at once, so don't spin.
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }

        if let appID = qr.appID, let verifier = qr.codeVerifier {
            let json = try await postForm(
                session: session,
                url: URL(string: "\(passportAPI)/open/deviceCodeToToken")!,
                fields: [("uid", qr.uid), ("code_verifier", verifier)]
            )
            let data = try passportData(json)
            guard let access = string(data["access_token"]), let refresh = string(data["refresh_token"]) else {
                throw CloudProviderError.invalidResponse
            }
            var credentials = Cloud115Credentials(
                kind: .openPlatform, appID: appID,
                accessToken: access, refreshToken: refresh,
                expiresAt: Date().addingTimeInterval(TimeInterval(int64(data["expires_in"]) ?? 7200)),
                userID: "", userName: ""
            )
            let client = Cloud115APIClient(credentials: credentials, session: session)
            if let user = try? await client.openUserIdentity() {
                credentials.userID = user.id
                credentials.userName = user.name
            }
            return credentials
        }

        let json = try await postForm(
            session: session,
            url: URL(string: "\(passportAPI)/app/1.0/\(cookieLoginApp)/1.0/login/qrcode")!,
            fields: [("account", qr.uid), ("app", cookieLoginApp)]
        )
        let data = try passportData(json)
        guard let cookie = data["cookie"] as? [String: Any],
              let uid = string(cookie["UID"]), let cid = string(cookie["CID"]), let seid = string(cookie["SEID"]) else {
            throw CloudProviderError.invalidResponse
        }
        let kid = string(cookie["KID"]) ?? ""
        return Cloud115Credentials(
            kind: .cookie,
            cookie: "UID=\(uid); CID=\(cid); SEID=\(seid); KID=\(kid)",
            userID: string(data["user_id"]) ?? "",
            userName: string(data["user_name"]) ?? ""
        )
    }

    private static var qrExpired: CloudProviderError {
        .commandFailed(L10n.text("The QR code expired before it was confirmed. Try again for a new one."))
    }

    /// Passport and QR endpoints: `state` 1 and `code` 0 when it worked.
    private static func passportData(_ json: [String: Any]) throws -> [String: Any] {
        let code = int64(json["code"]) ?? 0
        let state = json["state"].map(bool) ?? true
        if code != 0 || !state {
            let message = string(json["message"]) ?? string(json["error"]) ?? ""
            cloud115Log.error("[115] passport error \(code): \(message, privacy: .public)")
            if isAuthCode(code) { throw CloudProviderError.notAuthenticated }
            throw CloudProviderError.commandFailed(message.isEmpty ? L10n.format("115 reported error %@.", "\(code)") : message)
        }
        guard let data = json["data"] as? [String: Any] else { throw CloudProviderError.invalidResponse }
        return data
    }

    /// A QR code holding `content`, as a PNG.
    static func qrImage(for content: String) -> Data? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(content.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let image = output.samplingNearest().transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        guard let cgImage = CIContext().createCGImage(image, from: image.extent) else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    // MARK: - Token refresh (Open Platform)

    private func refreshIfNeeded() async throws {
        guard credentials.kind == .openPlatform else { return }
        if let inflightRefresh { _ = try await inflightRefresh.value; return }
        guard Date() >= credentials.expiresAt.addingTimeInterval(-300) else { return }
        _ = try await startRefresh()
    }

    private func forceRefresh() async throws {
        if let inflightRefresh { _ = try await inflightRefresh.value; return }
        _ = try await startRefresh()
    }

    /// One refresh at a time: 115's refresh tokens are single-use, and a
    /// second refresh with the same one would end the sign-in.
    private func startRefresh() async throws -> Cloud115Credentials {
        let task = Task<Cloud115Credentials, Error> { [self] in try await self.performRefresh() }
        inflightRefresh = task
        defer { inflightRefresh = nil }
        return try await task.value
    }

    private func performRefresh() async throws -> Cloud115Credentials {
        guard !credentials.refreshToken.isEmpty else { throw CloudProviderError.notAuthenticated }
        let json = try await Self.postForm(
            session: session,
            url: URL(string: "\(Self.passportAPI)/open/refreshToken")!,
            fields: [("refresh_token", credentials.refreshToken)]
        )
        let data = try Self.passportData(json)
        guard let access = Self.string(data["access_token"]), let refresh = Self.string(data["refresh_token"]) else {
            throw CloudProviderError.invalidResponse
        }
        credentials.accessToken = access
        credentials.refreshToken = refresh
        credentials.expiresAt = Date().addingTimeInterval(TimeInterval(Self.int64(data["expires_in"]) ?? 7200))
        // To the keychain before anything else uses the new pair: the old
        // refresh token is spent.
        credentialsDidChange?(credentials)
        return credentials
    }

    // MARK: - Account

    func openUserIdentity() async throws -> (id: String, name: String) {
        let user = try await openUserInfo()
        return (Self.string(user["user_id"]) ?? "", Self.string(user["user_name"]) ?? "")
    }

    func openUserInfo() async throws -> [String: Any] {
        guard let data = try await openCall("GET", "/open/user/info") as? [String: Any] else {
            throw CloudProviderError.invalidResponse
        }
        return data
    }

    public func storageQuota() async throws -> CloudStorageQuota? {
        let space: [String: Any]?
        switch credentials.kind {
        case .openPlatform:
            space = try await openUserInfo()["rt_space_info"] as? [String: Any]
        case .cookie:
            let json = try await cookieCall("GET", "\(Self.webAPI)/files/index_info")
            space = (json["data"] as? [String: Any])?["space_info"] as? [String: Any]
        }
        guard let space else { return nil }
        func size(_ key: String) -> Int64? { Self.int64((space[key] as? [String: Any])?["size"]) }
        guard let used = size("all_use") else { return nil }
        let total = size("all_total").flatMap { $0 > 0 ? $0 : nil }
        return CloudStorageQuota(usedBytes: used, totalBytes: total)
    }

    // MARK: - Listing

    public func listFolder(path: String) async throws -> [CloudFileItem] {
        let normalized = Self.normalize(path)
        let folder = try await resolveFolder(normalized)
        let entries = try await listEntries(folderID: folder.id)
        for entry in entries { pathCache[Self.join(normalized, entry.name)] = entry }
        pathCache.retainPathChildren(of: normalized, named: Set(entries.map(\.name)))
        return entries.map { $0.cloudFileItem(parentPath: normalized) }
    }

    /// Every entry directly inside the folder `folderID`, all pages.
    private func listEntries(folderID: String) async throws -> [Cloud115Entry] {
        var all: [Cloud115Entry] = []
        var offset = 0
        while true {
            try Task.checkCancellation()
            let page: (entries: [Cloud115Entry], total: Int, consumed: Int)
            switch credentials.kind {
            case .openPlatform:
                let json = try await openEnvelope("GET", "/open/ufile/files", query: [
                    ("cid", folderID), ("limit", "\(Self.pageSize)"), ("offset", "\(offset)"),
                    ("show_dir", "1"), ("cur", "1"), ("asc", "1"), ("o", "file_name"),
                ])
                page = try Self.openListingPage(json, folderID: folderID)
            case .cookie:
                let json = try await cookieCall("GET", "\(Self.webAPI)/files", query: [
                    ("aid", "1"), ("cid", folderID), ("o", "file_name"), ("asc", "1"),
                    ("offset", "\(offset)"), ("show_dir", "1"), ("limit", "\(Self.pageSize)"),
                    ("snap", "0"), ("natsort", "0"), ("record_open_time", "1"), ("format", "json"), ("fc_mix", "0"),
                ])
                page = try Self.cookieListingPage(json, folderID: folderID)
            }
            all += page.entries
            offset += page.consumed
            if page.consumed == 0 || offset >= page.total { break }
        }
        return all
    }

    /// One page of `/open/ufile/files`. 115 answers a folder id it doesn't
    /// know with the root instead, which would make a deleted folder look
    /// like it holds the whole drive — so the answer's `cid` must match.
    static func openListingPage(_ json: [String: Any], folderID: String) throws -> (entries: [Cloud115Entry], total: Int, consumed: Int) {
        if let cid = string(json["cid"]), cid != folderID { throw CloudProviderError.notFound(folderID) }
        guard let items = json["data"] as? [[String: Any]] else {
            if let empty = json["data"] as? [Any], empty.isEmpty { return ([], 0, 0) }
            throw CloudProviderError.unreadableListing
        }
        var entries: [Cloud115Entry] = []
        for item in items {
            // In the recycle bin or deleted: not part of the folder.
            if let aid = string(item["aid"]), aid != "1" { continue }
            guard let id = string(item["fid"]), let name = string(item["fn"]) else {
                throw CloudProviderError.unreadableListing
            }
            let modified = (int64(item["upt"]) ?? int64(item["uet"])).map { Date(timeIntervalSince1970: TimeInterval($0)) }
            entries.append(Cloud115Entry(
                id: id, name: name, isFolder: string(item["fc"]) == "0",
                size: int64(item["fs"]) ?? 0,
                pickCode: string(item["pc"]) ?? "",
                sha1: string(item["sha1"]) ?? "",
                modified: modified
            ))
        }
        return (entries, Int(int64(json["count"]) ?? Int64(items.count)), items.count)
    }

    /// One page of `webapi.115.com/files`. A folder carries its own id in
    /// `cid` and no `fid`; a file has a `fid`, and `cid` is its folder.
    static func cookieListingPage(_ json: [String: Any], folderID: String) throws -> (entries: [Cloud115Entry], total: Int, consumed: Int) {
        if let cid = string(json["cid"]), cid != folderID { throw CloudProviderError.notFound(folderID) }
        guard let items = json["data"] as? [[String: Any]] else {
            if let empty = json["data"] as? [Any], empty.isEmpty { return ([], 0, 0) }
            throw CloudProviderError.unreadableListing
        }
        let entries = try items.map { item -> Cloud115Entry in
            guard let name = string(item["n"]) else { throw CloudProviderError.unreadableListing }
            let fileID = string(item["fid"]) ?? ""
            let isFolder = fileID.isEmpty
            guard let id = isFolder ? string(item["cid"]) : fileID else { throw CloudProviderError.unreadableListing }
            return Cloud115Entry(
                id: id, name: name, isFolder: isFolder,
                size: int64(item["s"]) ?? 0,
                pickCode: string(item["pc"]) ?? "",
                sha1: string(item["sha"]) ?? "",
                modified: cookieDate(item)
            )
        }
        return (entries, Int(int64(json["count"]) ?? Int64(entries.count)), items.count)
    }

    /// `te` (seconds) when present; otherwise `t`, which is seconds for a
    /// folder but "yyyy-MM-dd HH:mm" in China's time for a file.
    static func cookieDate(_ item: [String: Any]) -> Date? {
        for key in ["te", "t", "tp"] {
            guard let raw = string(item[key]), !raw.isEmpty else { continue }
            if let seconds = Int64(raw) { return Date(timeIntervalSince1970: TimeInterval(seconds)) }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
            formatter.dateFormat = "yyyy-MM-dd HH:mm"
            if let date = formatter.date(from: raw) { return date }
        }
        return nil
    }

    public func getFileMetadata(at path: String) async throws -> CloudFileItem {
        let normalized = Self.normalize(path)
        let entry = try await resolveEntry(normalized)
        return entry.cloudFileItem(parentPath: Self.parent(of: normalized))
    }

    public func folderSize(at path: String) async throws -> Int64 {
        var total: Int64 = 0
        for item in try await listFolder(path: path) {
            try Task.checkCancellation()
            total += item.isDirectory ? try await folderSize(at: item.path) : item.size
        }
        return total
    }

    // MARK: - Download

    public func downloadFile(remotePath: String, to localURL: URL, onBytes: ByteProgressHandler?) async throws {
        let entry = try await resolveEntry(Self.normalize(remotePath))
        guard !entry.isFolder, !entry.pickCode.isEmpty else { throw CloudProviderError.notFound(remotePath) }
        let (url, cookies) = try await downloadURL(pickCode: entry.pickCode)

        var request = URLRequest(url: url)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        if let cookies { request.setValue(cookies, forHTTPHeaderField: "Cookie") }
        let (tempURL, response) = try await session.downloadReportingProgress(for: request, onBytes: onBytes)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else {
            try? FileManager.default.removeItem(at: tempURL)
            cloud115Log.error("[115] download HTTP \(status)")
            throw CloudProviderError.serverError(status)
        }
        try FileSystemService.placeDownload(from: tempURL, at: localURL)
    }

    /// A link for one file, and the cookies to fetch it with (cookie
    /// sign-in only). The link only works with `userAgent`.
    private func downloadURL(pickCode: String) async throws -> (URL, String?) {
        switch credentials.kind {
        case .openPlatform:
            let data = try await openCall("POST", "/open/ufile/downurl", form: [("pick_code", pickCode)])
            guard let link = Self.firstDownloadLink(data), let url = URL(string: link) else {
                throw CloudProviderError.commandFailed(L10n.text("115 didn't give a download link for this file."))
            }
            return (url, nil)
        case .cookie:
            let key = Cloud115Crypto.m115Key()
            let payload = try JSONSerialization.data(withJSONObject: ["pickcode": pickCode])
            let encoded = try Cloud115Crypto.m115Encode([UInt8](payload), key: key)
            let (json, response) = try await cookieCallWithResponse(
                "POST", "\(Self.openAPI)/app/chrome/downurl",
                query: [("t", "\(Int(Date().timeIntervalSince1970))")],
                form: [("data", encoded)]
            )
            guard let wrapped = Self.string(json["data"]) else { throw CloudProviderError.invalidResponse }
            let decoded = try Cloud115Crypto.m115Decode(wrapped, key: key)
            let object = try JSONSerialization.jsonObject(with: Data(decoded))
            guard let link = Self.firstDownloadLink(object), let url = URL(string: link) else {
                throw CloudProviderError.commandFailed(L10n.text("115 didn't give a download link for this file."))
            }
            var cookies = credentials.cookie
            if let headers = response.allHeaderFields as? [String: String],
               let responseURL = response.url {
                for cookie in HTTPCookie.cookies(withResponseHeaderFields: headers, for: responseURL) {
                    cookies += "; \(cookie.name)=\(cookie.value)"
                }
            }
            return (url, cookies)
        }
    }

    /// `{ "<file id>": { "url": { "url": "…" } } }`, the same in both APIs.
    static func firstDownloadLink(_ data: Any?) -> String? {
        guard let byID = data as? [String: Any] else { return nil }
        for value in byID.values {
            guard let info = value as? [String: Any] else { continue }
            if let url = info["url"] as? [String: Any], let link = string(url["url"]), !link.isEmpty { return link }
            if let link = string(info["url"]), link.hasPrefix("http") { return link }
        }
        return nil
    }

    // MARK: - Upload

    /// 115 keeps two files of the same name side by side, so a replacement
    /// uploads first and removes the old file only once the new one is
    /// stored. Uploading starts by sending the file's SHA-1: when 115
    /// already holds those bytes, that is the whole upload.
    public func uploadFile(from localURL: URL, to remotePath: String, onBytes: ByteProgressHandler?) async throws {
        let path = Self.normalize(remotePath)
        let name = (path as NSString).lastPathComponent
        let parentPath = Self.parent(of: path)
        let parent = try await resolveFolder(parentPath)
        let before = try await listEntries(folderID: parent.id)
        let existing = before.first { $0.name == name }
        if let existing, existing.isFolder {
            throw CloudProviderError.commandFailed(L10n.format("A folder named “%@” is already there.", name))
        }

        let digest = try await Self.offActor { try Self.digest(of: localURL) }
        let target = "U_1_\(parent.id)"
        var signKey = ""
        var signValue = ""
        var initResult: [String: Any] = [:]
        for _ in 0..<4 {
            initResult = try await initUpload(name: name, digest: digest, target: target, signKey: signKey, signValue: signValue)
            let status = Self.int64(initResult["status"]) ?? 0
            guard [6, 7, 8].contains(status),
                  let key = Self.string(initResult["sign_key"]),
                  let range = Self.string(initResult["sign_check"]) else { break }
            signKey = key
            signValue = try await Self.offActor { try Self.sha1(of: localURL, range: range) }
        }

        let status = Self.int64(initResult["status"]) ?? 0
        var newID = Self.string(initResult["file_id"]) ?? Self.string(initResult["fileid"])
        if status == 2 {
            onBytes?(digest.size)
        } else {
            guard let bucket = Self.string(initResult["bucket"]), let object = Self.string(initResult["object"]) else {
                let message = Self.string(initResult["statusmsg"]) ?? Self.string(initResult["message"]) ?? ""
                throw CloudProviderError.commandFailed(message.isEmpty ? L10n.text("115 didn't accept the upload.") : message)
            }
            let callback = Self.firstObject(initResult["callback"])
            let result = try await ossUpload(
                localURL, size: digest.size, bucket: bucket, object: object,
                callback: Self.string(callback?["callback"]) ?? "",
                callbackVar: Self.string(callback?["callback_var"]) ?? "",
                onBytes: onBytes
            )
            newID = Self.string((result["data"] as? [String: Any])?["file_id"]) ?? newID
        }

        // Find what was stored and give it the place of the old file.
        let after = try await listEntries(folderID: parent.id)
        let previous = Set(before.map(\.id))
        let uploaded = after.first { $0.id == newID && !(newID ?? "").isEmpty && $0.id != existing?.id }
            ?? after.first { !previous.contains($0.id) && $0.name == name }
            ?? after.first { !previous.contains($0.id) && $0.sha1.uppercased() == digest.sha1 }
        if let existing, let uploaded, uploaded.id != existing.id {
            try await deleteIDs([existing.id], parentID: parent.id)
        }
        if let uploaded, uploaded.name != name {
            try await rename(id: uploaded.id, to: name)
        }
        pathCache.removePathSubtree(path)
        if var uploaded {
            uploaded.name = name
            pathCache[path] = uploaded
        }
    }

    struct Digest: Sendable {
        var size: Int64
        /// Uppercase SHA-1 of the whole file.
        var sha1: String
        /// Uppercase SHA-1 of the first 128 KiB.
        var preID: String
    }

    /// Hashing a file runs detached, off the actor; cancelling the upload
    /// cancels it, so a multi-GB file isn't read to the end for nothing.
    private static func offActor<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        let task = Task.detached { try work() }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    static func digest(of url: URL) throws -> Digest {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var whole = Insecure.SHA1()
        var head = Insecure.SHA1()
        var size: Int64 = 0
        let headLength = 128 * 1024
        while let chunk = try handle.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            whole.update(data: chunk)
            if size < Int64(headLength) {
                head.update(data: chunk.prefix(headLength - Int(size)))
            }
            size += Int64(chunk.count)
        }
        func hex(_ digest: Insecure.SHA1.Digest) -> String { digest.map { String(format: "%02X", $0) }.joined() }
        return Digest(size: size, sha1: hex(whole.finalize()), preID: hex(head.finalize()))
    }

    /// SHA-1 of the bytes `a` to `b`, both included, for 115's second check
    /// — of the part of that range the file has. Hashed through a buffer of
    /// at most 1 MB: the range comes from the server, and reading whatever it
    /// names in one piece could ask for gigabytes.
    static func sha1(of url: URL, range: String) throws -> String {
        let bounds = range.split(separator: "-", omittingEmptySubsequences: false).map { Int64($0) }
        guard bounds.count == 2, let start = bounds[0], let end = bounds[1], start >= 0, end >= start else {
            throw CloudProviderError.invalidResponse
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let fileSize = Int64(clamping: try handle.seekToEnd())
        var hash = Insecure.SHA1()
        var remaining = max(0, min(end, fileSize - 1) - start + 1)
        if remaining > 0 {
            try handle.seek(toOffset: UInt64(start))
            while remaining > 0 {
                try Task.checkCancellation()
                guard let chunk = try handle.read(upToCount: Int(min(remaining, 1024 * 1024))), !chunk.isEmpty else { break }
                hash.update(data: chunk)
                remaining -= Int64(chunk.count)
            }
        }
        return hash.finalize().map { String(format: "%02X", $0) }.joined()
    }

    private func initUpload(name: String, digest: Digest, target: String, signKey: String, signValue: String) async throws -> [String: Any] {
        switch credentials.kind {
        case .openPlatform:
            var form = [
                ("file_name", name), ("file_size", "\(digest.size)"), ("target", target),
                ("fileid", digest.sha1), ("preid", digest.preID), ("topupload", "0"),
            ]
            if !signKey.isEmpty { form += [("sign_key", signKey), ("sign_val", signValue)] }
            // A second check arrives as an error envelope with its data.
            let json = try await openEnvelope("POST", "/open/upload/init", form: form, acceptCodes: [700, 701, 702])
            guard let data = Self.firstObject(json["data"]) else {
                throw CloudProviderError.commandFailed(Self.string(json["message"]) ?? L10n.text("115 didn't accept the upload."))
            }
            return data
        case .cookie:
            let identity = try await cookieUploadIdentity()
            let appVersion = Cloud115Crypto.uploadAppVersion
            // In seconds: k_ec holds it in four bytes, and 115 checks it.
            let timestamp = "\(Int64(Date().timeIntervalSince1970))"
            let form = Self.cookieInitForm(
                userID: identity.userID, userKey: identity.userKey, name: name, size: digest.size,
                fileID: digest.sha1, target: target, signKey: signKey, signValue: signValue, timestamp: timestamp)
            let body = try Cloud115Crypto.ecEncrypt([UInt8](Self.formEncode(form)))
            var components = URLComponents(string: "https://uplb.115.com/4.0/initupload.php")!
            components.percentEncodedQueryItems = [
                URLQueryItem(name: "k_ec", value: Self.percentEncode(Cloud115Crypto.ecToken(timestamp: Int64(timestamp) ?? 0))),
            ]
            var request = URLRequest(url: components.url!)
            request.httpMethod = "POST"
            request.httpBody = Data(body)
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.setValue(Self.uploadUserAgent, forHTTPHeaderField: "User-Agent")
            request.setValue(credentials.cookie, forHTTPHeaderField: "Cookie")
            try await pace()
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(status) else { throw Self.mapHTTPStatus(status) }
            let plain = try Cloud115Crypto.ecDecrypt([UInt8](data))
            guard let json = try JSONSerialization.jsonObject(with: Data(plain)) as? [String: Any] else {
                throw CloudProviderError.invalidResponse
            }
            let code = Self.int64(json["statuscode"]) ?? 0
            let round = signKey.isEmpty ? "first" : "range check"
            let answerStatus = Self.int64(json["status"]) ?? -1
            cloud115Log.info("[115] initupload \(round, privacy: .public) as \(appVersion, privacy: .public): status \(answerStatus), code \(code), fields \(json.keys.sorted().joined(separator: ","), privacy: .public)")
            if code != 0 && code != 701 {
                let message = Self.string(json["statusmsg"]) ?? ""
                cloud115Log.error("[115] initupload \(code): \(message, privacy: .public)")
                throw CloudProviderError.commandFailed(message.isEmpty ? L10n.format("115 reported error %@.", "\(code)") : message)
            }
            return json
        }
    }

    /// The cookie sign-in's upload start, laid out as 115's own clients send
    /// it: no appid, the userkey along, the fields sorted by name. Laid out
    /// otherwise, 115 answers "token invalid".
    static func cookieInitForm(
        userID: String, userKey: String, name: String, size: Int64, fileID: String, target: String,
        signKey: String, signValue: String, timestamp: String
    ) -> [(String, String)] {
        let appVersion = Cloud115Crypto.uploadAppVersion
        var form = [
            ("appversion", appVersion), ("userid", userID), ("userkey", userKey),
            ("filename", name), ("filesize", "\(size)"), ("fileid", fileID), ("target", target),
            ("sig", Cloud115Crypto.uploadSignature(userID: userID, userKey: userKey, fileID: fileID, target: target)),
            ("topupload", "true"), ("t", timestamp),
            ("token", Cloud115Crypto.uploadToken(
                userID: userID, fileID: fileID, fileSize: "\(size)",
                signKey: signKey, signValue: signValue, timestamp: timestamp, appVersion: appVersion)),
        ]
        if !signKey.isEmpty { form += [("sign_key", signKey), ("sign_val", signValue)] }
        return form.sorted { $0.0 < $1.0 }
    }

    private func cookieUploadIdentity() async throws -> (userID: String, userKey: String) {
        if let uploadIdentity { return uploadIdentity }
        let json = try await cookieCall("GET", "\(Self.webAPI)/files/uploadinfo")
        guard let userID = Self.string(json["user_id"]), let userKey = Self.string(json["userkey"]), !userKey.isEmpty else {
            throw CloudProviderError.invalidResponse
        }
        uploadIdentity = (userID, userKey)
        return (userID, userKey)
    }

    struct OSSToken: Sendable {
        var endpointHost: String
        var accessKeyID: String
        var accessKeySecret: String
        var securityToken: String
        var fetchedAt: Date
    }

    private func ossToken() async throws -> OSSToken {
        let object: [String: Any]
        switch credentials.kind {
        case .openPlatform:
            guard let data = Self.firstObject(try await openCall("GET", "/open/upload/get_token")) else {
                throw CloudProviderError.invalidResponse
            }
            object = data
        case .cookie:
            object = try await cookieCall("GET", "https://uplb.115.com/3.0/gettoken.php", checkState: false)
        }
        func value(_ key: String) -> String? {
            object.first { $0.key.caseInsensitiveCompare(key) == .orderedSame }.flatMap { Self.string($0.value) }
        }
        guard let id = value("AccessKeyId"), let secret = value("AccessKeySecret") ?? value("AccessKeySecrett"),
              let token = value("SecurityToken") else {
            throw CloudProviderError.commandFailed(L10n.text("115 didn't give upload credentials."))
        }
        var host = value("endpoint") ?? "oss-cn-shenzhen.aliyuncs.com"
        host = host.replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: "")
        if host.hasSuffix("/") { host.removeLast() }
        return OSSToken(endpointHost: host, accessKeyID: id, accessKeySecret: secret, securityToken: token, fetchedAt: Date())
    }

    /// Puts the file into 115's Aliyun OSS bucket. 115 learns of it through
    /// the callback OSS makes when the object is complete; its answer is
    /// what OSS returns, and is returned here.
    private func ossUpload(
        _ localURL: URL, size: Int64, bucket: String, object: String,
        callback: String, callbackVar: String, onBytes: ByteProgressHandler?
    ) async throws -> [String: Any] {
        var token = try await ossToken()
        let callbackHeaders = [
            "x-oss-callback": Data(callback.utf8).base64EncodedString(),
            "x-oss-callback-var": Data(callbackVar.utf8).base64EncodedString(),
        ]

        if size < Self.multipartThreshold {
            var request = ossRequest("PUT", bucket: bucket, object: object, subresource: nil,
                                     contentType: "application/octet-stream", extraOSSHeaders: callbackHeaders, token: token)
            var (data, response) = try await session.uploadReportingProgress(for: request, fromFile: localURL, onBytes: onBytes)
            if Self.ossTokenExpired(response, data) {
                token = try await ossToken()
                request = ossRequest("PUT", bucket: bucket, object: object, subresource: nil,
                                     contentType: "application/octet-stream", extraOSSHeaders: callbackHeaders, token: token)
                (data, response) = try await session.uploadReportingProgress(for: request, fromFile: localURL, onBytes: nil)
            }
            return try Self.callbackResult(data, response)
        }

        // Multipart, in order.
        let start = ossRequest("POST", bucket: bucket, object: object, subresource: "uploads",
                               contentType: "", extraOSSHeaders: [:], token: token)
        let (startData, startResponse) = try await session.data(for: start)
        try Self.checkOSS(startData, startResponse)
        guard let uploadID = Self.xmlValue("UploadId", in: startData) else { throw CloudProviderError.invalidResponse }

        let partSize = max(Self.minimumPartSize, (size + 9_999) / 10_000)
        var etags: [String] = []
        let progress = HighWaterProgress(onBytes)
        do {
            let handle = try FileHandle(forReadingFrom: localURL)
            defer { try? handle.close() }
            var number = 1
            while true {
                try Task.checkCancellation()
                guard let chunk = try handle.read(upToCount: Int(partSize)), !chunk.isEmpty else { break }
                // STS credentials last an hour.
                if Date().timeIntervalSince(token.fetchedAt) > 45 * 60 { token = try await ossToken() }
                let subresource = "partNumber=\(number)&uploadId=\(uploadID)"
                let partOffset = Int64(number - 1) * partSize
                // A part PUT again replaces the earlier one, so a passing failure is retried.
                let (data, response) = try await ChunkRetry.send { _ in
                    var request = ossRequest("PUT", bucket: bucket, object: object, subresource: subresource,
                                             contentType: "application/octet-stream", extraOSSHeaders: [:], token: token)
                    var (data, response) = try await session.uploadReportingProgress(
                        for: request, body: chunk, onBytes: progress.nextAttempt(from: partOffset))
                    if Self.ossTokenExpired(response, data) {
                        token = try await ossToken()
                        request = ossRequest("PUT", bucket: bucket, object: object, subresource: subresource,
                                             contentType: "application/octet-stream", extraOSSHeaders: [:], token: token)
                        (data, response) = try await session.uploadReportingProgress(
                            for: request, body: chunk, onBytes: progress.nextAttempt(from: partOffset))
                    }
                    guard let http = response as? HTTPURLResponse else { throw CloudProviderError.invalidResponse }
                    return (data, http)
                }
                try Self.checkOSS(data, response)
                guard let etag = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag") else {
                    throw CloudProviderError.invalidResponse
                }
                etags.append(etag)
                number += 1
            }
            var xml = "<CompleteMultipartUpload>"
            for (index, etag) in etags.enumerated() {
                xml += "<Part><PartNumber>\(index + 1)</PartNumber><ETag>\(etag)</ETag></Part>"
            }
            xml += "</CompleteMultipartUpload>"
            var complete = ossRequest("POST", bucket: bucket, object: object, subresource: "uploadId=\(uploadID)",
                                      contentType: "application/xml", extraOSSHeaders: callbackHeaders, token: token)
            complete.httpBody = Data(xml.utf8)
            let (data, response) = try await session.data(for: complete)
            return try Self.callbackResult(data, response)
        } catch {
            let abort = ossRequest("DELETE", bucket: bucket, object: object, subresource: "uploadId=\(uploadID)",
                                   contentType: "", extraOSSHeaders: [:], token: token)
            _ = try? await session.data(for: abort)
            throw error
        }
    }

    private func ossRequest(
        _ method: String, bucket: String, object: String, subresource: String?,
        contentType: String, extraOSSHeaders: [String: String], token: OSSToken
    ) -> URLRequest {
        let encodedObject = object.addingPercentEncoding(withAllowedCharacters: Self.unreserved.union(CharacterSet(charactersIn: "/"))) ?? object
        let query = subresource.map { "?\($0)" } ?? ""
        var request = URLRequest(url: URL(string: "https://\(bucket).\(token.endpointHost)/\(encodedObject)\(query)")!)
        request.httpMethod = method
        let date = Cloud115Crypto.httpDate()
        var ossHeaders = extraOSSHeaders
        ossHeaders["x-oss-security-token"] = token.securityToken
        for (name, value) in ossHeaders { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue(date, forHTTPHeaderField: "Date")
        if !contentType.isEmpty { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        request.setValue(Cloud115Crypto.ossAuthorization(
            method: method, contentType: contentType, date: date, ossHeaders: ossHeaders,
            resource: "/\(bucket)/\(object)\(query)",
            accessKeyID: token.accessKeyID, accessKeySecret: token.accessKeySecret
        ), forHTTPHeaderField: "Authorization")
        return request
    }

    static func ossTokenExpired(_ response: URLResponse, _ data: Data) -> Bool {
        guard (response as? HTTPURLResponse)?.statusCode == 403 else { return false }
        let code = xmlValue("Code", in: data) ?? ""
        return code == "SecurityTokenExpired" || code == "InvalidAccessKeyId"
    }

    private static func checkOSS(_ data: Data, _ response: URLResponse) throws {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else {
            let message = xmlValue("Message", in: data) ?? xmlValue("Code", in: data) ?? ""
            cloud115Log.error("[115] OSS HTTP \(status): \(message, privacy: .public)")
            if status == 413 { throw CloudProviderError.fileTooLarge(fileBytes: 0, providerLimitBytes: nil) }
            throw message.isEmpty ? CloudProviderError.serverError(status) : CloudProviderError.commandFailed(message)
        }
    }

    /// 115's answer to OSS's callback: `{"state": true, "data": {…}}`.
    static func callbackResult(_ data: Data, _ response: URLResponse) throws -> [String: Any] {
        try checkOSS(data, response)
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [:] }
        if let state = json["state"], !bool(state) {
            let message = string(json["message"]) ?? string(json["error"]) ?? ""
            throw CloudProviderError.commandFailed(message.isEmpty ? L10n.text("115 didn't accept the upload.") : message)
        }
        return json
    }

    static func xmlValue(_ tag: String, in data: Data) -> String? {
        let text = String(decoding: data, as: UTF8.self)
        guard let open = text.range(of: "<\(tag)>"), let close = text.range(of: "</\(tag)>", range: open.upperBound..<text.endIndex) else {
            return nil
        }
        return String(text[open.upperBound..<close.lowerBound])
    }

    // MARK: - Changes

    public func createFolder(at path: String) async throws {
        let path = Self.normalize(path)
        if (try? await resolveEntry(path))?.isFolder == true { return }
        let parent = try await resolveFolder(Self.parent(of: path))
        let name = (path as NSString).lastPathComponent
        let newID: String?
        switch credentials.kind {
        case .openPlatform:
            let data = try await openCall("POST", "/open/folder/add", form: [("pid", parent.id), ("file_name", name)])
            newID = Self.string((data as? [String: Any])?["file_id"])
        case .cookie:
            let json = try await cookieCall("POST", "\(Self.webAPI)/files/add", form: [("pid", parent.id), ("cname", name)])
            newID = Self.string(json["cid"]) ?? Self.string(json["file_id"])
        }
        if let newID, !newID.isEmpty {
            pathCache[path] = Cloud115Entry(id: newID, name: name, isFolder: true, size: 0, pickCode: "", sha1: "", modified: Date())
        }
    }

    /// To 115's recycle bin, where the user can restore it.
    public func deleteItem(at path: String) async throws {
        let path = Self.normalize(path)
        guard path != "/" else { throw CloudProviderError.commandFailed(L10n.text("The root folder can't be deleted.")) }
        let entry = try await resolveEntry(path)
        let parent = try await resolveFolder(Self.parent(of: path))
        try await deleteIDs([entry.id], parentID: parent.id)
        pathCache.removePathSubtree(path)
    }

    private func deleteIDs(_ ids: [String], parentID: String) async throws {
        switch credentials.kind {
        case .openPlatform:
            _ = try await openCall("POST", "/open/ufile/delete", form: [("file_ids", ids.joined(separator: ",")), ("parent_id", parentID)])
        case .cookie:
            var form = [("pid", parentID)]
            for (index, id) in ids.enumerated() { form.append(("fid[\(index)]", id)) }
            _ = try await cookieCall("POST", "\(Self.webAPI)/rb/delete", form: form)
        }
    }

    public func renameItem(at path: String, to newName: String) async throws {
        let path = Self.normalize(path)
        var entry = try await resolveEntry(path)
        try await rename(id: entry.id, to: newName)
        pathCache.removePathSubtree(path)
        entry.name = newName
        pathCache[Self.join(Self.parent(of: path), newName)] = entry
    }

    private func rename(id: String, to newName: String) async throws {
        switch credentials.kind {
        case .openPlatform:
            _ = try await openCall("POST", "/open/ufile/update", form: [("file_id", id), ("file_name", newName)])
        case .cookie:
            _ = try await cookieCall("POST", "\(Self.webAPI)/files/batch_rename", form: [("files_new_name[\(id)]", newName)])
        }
    }

    public func moveItem(at path: String, toPath newPath: String) async throws {
        let source = Self.normalize(path)
        let destination = Self.normalize(newPath)
        var entry = try await resolveEntry(source)
        let newName = (destination as NSString).lastPathComponent
        let targetParentPath = Self.parent(of: destination)
        if Self.parent(of: source) != targetParentPath {
            let target = try await resolveFolder(targetParentPath)
            switch credentials.kind {
            case .openPlatform:
                _ = try await openCall("POST", "/open/ufile/move", form: [("file_ids", entry.id), ("to_cid", target.id)])
            case .cookie:
                _ = try await cookieCall("POST", "\(Self.webAPI)/files/move", form: [("pid", target.id), ("fid[0]", entry.id)])
            }
        }
        if entry.name != newName { try await rename(id: entry.id, to: newName) }
        pathCache.removePathSubtree(source)
        entry.name = newName
        pathCache[destination] = entry
    }

    /// 115's copy names no new id, so the copy is whatever appears in the
    /// target folder that wasn't there before.
    public func copyItem(at path: String, toPath newPath: String) async throws {
        let source = Self.normalize(path)
        let destination = Self.normalize(newPath)
        let entry = try await resolveEntry(source)
        let target = try await resolveFolder(Self.parent(of: destination))
        let before = Set(try await listEntries(folderID: target.id).map(\.id))
        switch credentials.kind {
        case .openPlatform:
            _ = try await openCall("POST", "/open/ufile/copy", form: [("pid", target.id), ("file_id", entry.id), ("nodupli", "0")])
        case .cookie:
            _ = try await cookieCall("POST", "\(Self.webAPI)/files/copy", form: [("pid", target.id), ("fid[0]", entry.id)])
        }
        let after = try await listEntries(folderID: target.id)
        let added = after.filter { !before.contains($0.id) && $0.isFolder == entry.isFolder }
        guard var copy = added.first(where: { $0.name == entry.name }) ?? added.first else {
            throw CloudProviderError.commandFailed(L10n.text("115 reported the copy as done, but it isn't in the target folder."))
        }
        let newName = (destination as NSString).lastPathComponent
        if copy.name != newName {
            try await rename(id: copy.id, to: newName)
            copy.name = newName
        }
        pathCache.removePathSubtree(destination)
        pathCache[destination] = copy
    }

    // MARK: - Path resolution

    private func resolveFolder(_ path: String) async throws -> Cloud115Entry {
        let entry = try await resolveEntry(path)
        guard entry.isFolder else { throw CloudProviderError.notFound(path) }
        return entry
    }

    /// Walks the path from the root, listing each parent once and caching
    /// every child it sees on the way.
    private func resolveEntry(_ path: String) async throws -> Cloud115Entry {
        let path = Self.normalize(path)
        if let cached = pathCache[path] { return cached }
        let parentPath = Self.parent(of: path)
        let parent = try await resolveFolder(parentPath)
        let name = (path as NSString).lastPathComponent
        let children = try await listEntries(folderID: parent.id)
        for child in children { pathCache[Self.join(parentPath, child.name)] = child }
        guard let match = children.first(where: { $0.name == name }) else {
            pathCache.removePathSubtree(path)
            throw CloudProviderError.notFound(path)
        }
        return match
    }

    static func normalize(_ path: String) -> String {
        "/" + path.split(separator: "/", omittingEmptySubsequences: true).joined(separator: "/")
    }

    static func parent(of path: String) -> String {
        let parent = (path as NSString).deletingLastPathComponent
        return parent.isEmpty ? "/" : parent
    }

    static func join(_ parent: String, _ name: String) -> String {
        parent == "/" ? "/\(name)" : "\(parent)/\(name)"
    }

    // MARK: - HTTP: Open Platform

    /// `data` of an Open Platform call that has to succeed.
    private func openCall(_ method: String, _ path: String, query: [(String, String)] = [], form: [(String, String)]? = nil) async throws -> Any? {
        try await openEnvelope(method, path, query: query, form: form)["data"]
    }

    /// The whole answer of an Open Platform call. Refreshes ahead of expiry,
    /// and once more when 115 says the token has lapsed (code 99 or 401…).
    private func openEnvelope(
        _ method: String, _ path: String,
        query: [(String, String)] = [], form: [(String, String)]? = nil,
        acceptCodes: Set<Int64> = []
    ) async throws -> [String: Any] {
        var components = URLComponents(string: "\(Self.openAPI)\(path)")!
        if !query.isEmpty {
            components.percentEncodedQueryItems = query.map { URLQueryItem(name: $0.0, value: Self.percentEncode($0.1)) }
        }
        let url = components.url!
        var refreshed = false
        while true {
            try await refreshIfNeeded()
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.setValue("Bearer \(credentials.accessToken)", forHTTPHeaderField: "Authorization")
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            if let form {
                request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                request.httpBody = Self.formEncode(form)
            }
            let data = try await send(request, idempotent: method == "GET")
            guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                throw CloudProviderError.invalidResponse
            }
            if Self.bool(json["state"] ?? false) { return json }
            let code = Self.int64(json["code"]) ?? Self.int64(json["errno"]) ?? 0
            if acceptCodes.contains(code) { return json }
            if Self.isAuthCode(code), !refreshed {
                refreshed = true
                cloud115Log.info("[115] \(path, privacy: .public) → code \(code), refreshing")
                try await forceRefresh()
                continue
            }
            throw Self.apiError(code: code, message: Self.string(json["message"]) ?? Self.string(json["error"]))
        }
    }

    // MARK: - HTTP: cookie sign-in

    private func cookieCall(
        _ method: String, _ url: String,
        query: [(String, String)] = [], form: [(String, String)]? = nil,
        checkState: Bool = true
    ) async throws -> [String: Any] {
        try await cookieCallWithResponse(method, url, query: query, form: form, checkState: checkState).0
    }

    private func cookieCallWithResponse(
        _ method: String, _ url: String,
        query: [(String, String)] = [], form: [(String, String)]? = nil,
        checkState: Bool = true
    ) async throws -> ([String: Any], HTTPURLResponse) {
        var components = URLComponents(string: url)!
        if !query.isEmpty {
            components.percentEncodedQueryItems = query.map { URLQueryItem(name: $0.0, value: Self.percentEncode($0.1)) }
        }
        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        request.setValue(credentials.cookie, forHTTPHeaderField: "Cookie")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        if let form {
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = Self.formEncode(form)
        }
        let (data, response) = try await sendWithResponse(request, idempotent: method == "GET")
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw CloudProviderError.invalidResponse
        }
        if checkState, !Self.bool(json["state"] ?? false) {
            let code = Self.int64(json["errno"]) ?? Self.int64(json["errNo"]) ?? Self.int64(json["code"]) ?? 0
            let message = Self.string(json["error"]) ?? Self.string(json["msg"]) ?? Self.string(json["message"])
            throw Self.apiError(code: code, message: message)
        }
        return (json, response)
    }

    // MARK: - HTTP: shared

    private func send(_ request: URLRequest, idempotent: Bool) async throws -> Data {
        try await sendWithResponse(request, idempotent: idempotent).0
    }

    /// Spaced out, and retried after a pause when 115's firewall turns the
    /// call away (HTTP 405 with a web page) or it's busy.
    private func sendWithResponse(_ request: URLRequest, idempotent: Bool) async throws -> (Data, HTTPURLResponse) {
        var delay: UInt64 = 2_000_000_000
        for attempt in 1... {
            try await pace()
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw CloudProviderError.invalidResponse }
            if (200...299).contains(http.statusCode) { return (data, http) }
            let busy = http.statusCode == 405 || http.statusCode == 429 || (idempotent && [500, 502, 503, 504].contains(http.statusCode))
            if busy, attempt < 4 {
                cloud115Log.info("[115] HTTP \(http.statusCode), waiting before retry \(attempt)")
                try await Task.sleep(nanoseconds: delay)
                delay *= 2
                continue
            }
            cloud115Log.error("[115] HTTP \(http.statusCode) for \(request.url?.path ?? "", privacy: .public)")
            throw Self.mapHTTPStatus(http.statusCode)
        }
        throw CloudProviderError.invalidResponse
    }

    private func pace() async throws {
        let now = Date()
        let slot = max(now, nextRequestSlot)
        nextRequestSlot = slot.addingTimeInterval(Self.requestSpacing)
        let wait = slot.timeIntervalSince(now)
        if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
    }

    static func mapHTTPStatus(_ status: Int) -> CloudProviderError {
        switch status {
        case 401: return .notAuthenticated
        case 403: return .unauthorized
        case 404: return .notFound(L10n.text("Resource not found"))
        case 405, 429: return .rateLimited
        default: return .serverError(status)
        }
    }

    /// Codes that mean the sign-in no longer holds: 99 and 401… on the Open
    /// Platform, 990001 ("login timed out") on the web API.
    static func isAuthCode(_ code: Int64) -> Bool {
        code == 99 || code == 990001 || String(code).hasPrefix("401")
    }

    static func apiError(code: Int64, message: String?) -> CloudProviderError {
        if isAuthCode(code) { return .notAuthenticated }
        let message = message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        cloud115Log.error("[115] API error \(code): \(message, privacy: .public)")
        if !message.isEmpty { return .commandFailed(message) }
        return .commandFailed(L10n.format("115 reported error %@.", "\(code)"))
    }

    private static func getJSON(session: URLSession, url: URL, timeout: TimeInterval = 30) async throws -> [String: Any] {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else { throw mapHTTPStatus(status) }
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw CloudProviderError.invalidResponse
        }
        return json
    }

    private static func postForm(session: URLSession, url: URL, fields: [(String, String)]) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = formEncode(fields)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else { throw mapHTTPStatus(status) }
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw CloudProviderError.invalidResponse
        }
        return json
    }

    // MARK: - Encoding

    /// RFC 3986's unreserved characters. Not `.alphanumerics`, which counts
    /// "ü" as a letter and would leave it unescaped.
    static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    static func percentEncode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? value
    }

    static func formEncode(_ fields: [(String, String)]) -> Data {
        Data(fields.map { "\(percentEncode($0.0))=\(percentEncode($0.1))" }.joined(separator: "&").utf8)
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func randomVerifier() -> String {
        var bytes = [UInt8](repeating: 0, count: 48)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return base64URL(Data(bytes))
    }

    /// An object, or the first object of an array: 115 documents several
    /// answers as arrays that arrive as objects, and the other way round.
    static func firstObject(_ value: Any?) -> [String: Any]? {
        if let object = value as? [String: Any] { return object }
        return (value as? [Any])?.first as? [String: Any]
    }

    static func string(_ value: Any?) -> String? {
        if let text = value as? String { return text }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    static func int64(_ value: Any?) -> Int64? {
        if let number = value as? NSNumber { return number.int64Value }
        if let text = value as? String { return Int64(text.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    static func bool(_ value: Any) -> Bool {
        if let number = value as? NSNumber { return number.boolValue }
        if let text = value as? String { return text == "1" || text.lowercased() == "true" }
        return false
    }
}
