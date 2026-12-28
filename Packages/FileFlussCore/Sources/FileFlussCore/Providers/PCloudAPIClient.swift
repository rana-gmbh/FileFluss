import Foundation

public struct PCloudCredentials: Codable, Sendable {
    let accessToken: String
    let hostname: String
    let userId: UInt64
    /// True for a token from the browser sign-in (OAuth), which pCloud
    /// expects as `access_token`. Accounts added before, with a password
    /// login or a pasted `pcauth` cookie, hold an `auth` token instead and
    /// keep sending it that way.
    var isOAuth: Bool? = nil

    var authQueryItem: URLQueryItem {
        URLQueryItem(name: isOAuth == true ? "access_token" : "auth", value: accessToken)
    }
}

/// The app FileFluss is registered as with pCloud. Ships in the binary, as
/// it must for a desktop app; pCloud's code flow needs the secret for the
/// token exchange.
enum PCloudAppCredentials {
    static let clientId = "vKBvKTqCvbF"
    static let clientSecret = "YsF6bz4dFjHz4hdGxVkf7L4PAHEk"
    static let authorizeURL = "https://my.pcloud.com/oauth2/authorize"
    /// Where an account's data lives decides which host serves it. The
    /// browser sign-in names it, and only these two are accepted.
    static let apiHosts: Set<String> = ["api.pcloud.com", "eapi.pcloud.com"]
    /// pCloud matches the redirect address exactly, port included, so each
    /// of these is registered in the app's settings at docs.pcloud.com:
    /// `http://localhost`, `http://localhost:53682`, `http://localhost:53683`.
    /// Port 80 comes first because it needs no port in the address, and
    /// macOS lets any app listen on it; the others cover a Mac where a
    /// local web server already has it.
    static let redirectPorts: [UInt16] = [80, 53682, 53683]
}

public actor PCloudAPIClient {
    let credentials: PCloudCredentials
    private let session: URLSession

    public init(credentials: PCloudCredentials) {
        self.init(credentials: credentials, session: URLSession(configuration: URLSessionConfiguration.fileTransfer()))
    }

    /// The seam tests use to answer requests themselves.
    init(credentials: PCloudCredentials, session: URLSession) {
        self.credentials = credentials
        self.session = session
    }

    private var baseURL: String { "https://\(credentials.hostname)" }

    // MARK: - Browser sign-in

    /// pCloud's OAuth 2.0 code flow: the user signs in and approves
    /// FileFluss on pCloud's page, which redirects back with a code and the
    /// API host of the account's region; the code is then exchanged on that
    /// host for a token. pCloud's tokens don't expire, so there is no
    /// refresh step.
    public static func startOAuthFlow() async throws -> PCloudCredentials {
        let state = UUID().uuidString
        let result = try await OAuthSession.authenticate(
            callbackURLScheme: "filefluss-oauth",
            loopback: .fixedLocalhost(ports: PCloudAppCredentials.redirectPorts)
        ) { redirectURI in
            var components = URLComponents(string: PCloudAppCredentials.authorizeURL)!
            components.queryItems = [
                URLQueryItem(name: "client_id", value: PCloudAppCredentials.clientId),
                URLQueryItem(name: "response_type", value: "code"),
                URLQueryItem(name: "redirect_uri", value: redirectURI),
                URLQueryItem(name: "state", value: state),
            ]
            return components.url!
        }

        let params = URLComponents(url: result.callbackURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { params.first { $0.name == name }?.value }
        guard value("state") == state else { throw CloudProviderError.unauthorized }
        guard let code = value("code"), !code.isEmpty else { throw CloudProviderError.unauthorized }
        let hostname = try oauthHost(from: value("hostname"))

        var components = URLComponents(string: "https://\(hostname)/oauth2_token")!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: PCloudAppCredentials.clientId),
            URLQueryItem(name: "client_secret", value: PCloudAppCredentials.clientSecret),
            URLQueryItem(name: "code", value: code),
        ]
        guard let url = components.url else { throw CloudProviderError.invalidResponse }
        let (data, _) = try await URLSession.shared.data(from: url)
        let response = try parseTokenResponse(data)
        let accessToken = response.accessToken
        let userId: UInt64
        if let uid = response.userId {
            userId = uid
        } else {
            // Not every answer names the user; userinfo always does.
            let probe = PCloudAPIClient(credentials: PCloudCredentials(
                accessToken: accessToken, hostname: hostname, userId: 0, isOAuth: true))
            userId = try await probe.userInfo().userId
        }
        return PCloudCredentials(accessToken: accessToken, hostname: hostname, userId: userId, isOAuth: true)
    }

    /// Reads oauth2_token's answer. The documentation promises
    /// `access_token` and `uid`, but pCloud actually sends `userid` (seen
    /// 2026-11: access_token, locationid, result, token_type, userid), so
    /// both spellings are read, and `auth` too. The support log records
    /// which fields came back, never their values.
    static func parseTokenResponse(_ data: Data) throws -> (accessToken: String, userId: UInt64?) {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CloudProviderError.invalidResponse
        }
        let result = (object["result"] as? NSNumber)?.intValue ?? -1
        SupportLogger.shared.log(
            "pCloud oauth2_token: result \(result), fields \(object.keys.sorted().joined(separator: ", "))",
            category: "pcloud")
        if result != 0 {
            throw CloudProviderError.commandFailed((object["error"] as? String) ?? L10n.text("pCloud didn't issue a token."))
        }
        guard let token = (object["access_token"] ?? object["auth"]) as? String, !token.isEmpty else {
            throw CloudProviderError.commandFailed(L10n.text("pCloud didn't issue a token."))
        }
        func number(_ key: String) -> UInt64? {
            if let n = object[key] as? NSNumber { return n.uint64Value }
            if let s = object[key] as? String { return UInt64(s) }
            return nil
        }
        return (token, number("uid") ?? number("userid"))
    }

    /// The API host named in the redirect, if it is one of pCloud's own.
    /// Anything else is refused: the app secret and the code go there next.
    static func oauthHost(from hostname: String?) throws -> String {
        guard let hostname = hostname?.lowercased(), PCloudAppCredentials.apiHosts.contains(hostname) else {
            throw CloudProviderError.invalidResponse
        }
        return hostname
    }

    // MARK: - Folder Operations

    public func listFolder(path: String) async throws -> [CloudFileItem] {
        let params = [
            "path": path,
            "timeformat": "timestamp",
        ]
        let response: PCloudListFolderResponse = try await request("listfolder", params: params)
        return response.metadata.contents?.map { $0.toCloudFileItem(parentPath: path) } ?? []
    }

    public func folderSize(path: String) async throws -> Int64 {
        let params = [
            "path": path,
            "recursive": "1",
            "timeformat": "timestamp",
        ]
        let response: PCloudListFolderResponse = try await request("listfolder", params: params)
        return sumSize(of: response.metadata)
    }

    private func sumSize(of folder: PCloudFolderMetadata) -> Int64 {
        var total: Int64 = 0
        for item in folder.contents ?? [] {
            if item.isfolder {
                if let subContents = item.folderContents {
                    total += sumSize(of: subContents)
                }
            } else {
                total += item.size ?? 0
            }
        }
        return total
    }

    public func createFolder(path: String) async throws {
        let params = ["path": path]
        let _: PCloudBasicResponse = try await request("createfolderifnotexists", params: params)
    }

    public func deleteFolder(path: String) async throws {
        let params = ["path": path]
        let _: PCloudBasicResponse = try await request("deletefolderrecursive", params: params)
    }

    public func renameFile(path: String, toName newName: String) async throws {
        let toPath = ((path as NSString).deletingLastPathComponent as NSString).appendingPathComponent(newName)
        try await renameFile(path: path, toPath: toPath)
    }

    public func renameFolder(path: String, toName newName: String) async throws {
        let toPath = ((path as NSString).deletingLastPathComponent as NSString).appendingPathComponent(newName)
        try await renameFolder(path: path, toPath: toPath)
    }

    /// pCloud's `renamefile` accepts an arbitrary destination path, so it
    /// doubles as a server-side cross-folder move. The same is true of
    /// `renamefolder` for directories.
    public func renameFile(path: String, toPath: String) async throws {
        let params = ["path": path, "topath": toPath]
        let _: PCloudBasicResponse = try await request("renamefile", params: params)
    }

    public func renameFolder(path: String, toPath: String) async throws {
        let params = ["path": path, "topath": toPath]
        let _: PCloudBasicResponse = try await request("renamefolder", params: params)
    }

    public func copyFile(path: String, toPath: String) async throws {
        let params = ["path": path, "topath": toPath]
        let _: PCloudBasicResponse = try await request("copyfile", params: params)
    }

    /// Copies a folder so that the copy is `toPath` itself.
    ///
    /// Unlike `copyfile` and `renamefolder`, `copyfolder` takes the folder to
    /// copy *into*, which has to exist: naming the copy there fails with 2208
    /// ("Target folder does not exist"). So the new folder is made first and
    /// only the contents are copied into it, which also lets the copy have a
    /// name of its own ("Keep Both").
    public func copyFolder(path: String, toPath: String) async throws {
        do {
            // Not `createfolderifnotexists`: a folder that is already there
            // must not be mixed with the copy, or removed when that fails.
            let _: PCloudBasicResponse = try await request("createfolder", params: ["path": toPath])
        } catch CloudProviderError.serverError(2004) {
            throw CloudProviderError.commandFailed(
                L10n.format("\"%@\" already exists.", (toPath as NSString).lastPathComponent))
        }
        do {
            let params = ["path": path, "topath": toPath, "copycontentonly": "1"]
            let _: PCloudBasicResponse = try await request("copyfolder", params: params)
        } catch {
            // Half a copy must not pass for a whole one. In a task of its
            // own, so that it also happens when this one was cancelled.
            await Task { try? await self.deleteFolder(path: toPath) }.value
            throw error
        }
    }

    // MARK: - File Operations

    public func stat(path: String) async throws -> CloudFileItem {
        let params = [
            "path": path,
            "timeformat": "timestamp",
        ]
        let response: PCloudStatResponse = try await request("stat", params: params)
        let parentPath = (path as NSString).deletingLastPathComponent
        return response.metadata.toCloudFileItem(parentPath: parentPath)
    }

    public func deleteFile(path: String) async throws {
        // pCloud quirks this handles:
        //   * Error 2055 on the first deletes after a bulk upload — the
        //     file's metadata is briefly locked while pCloud processes the
        //     upload. Transient; retry with backoff.
        //   * notFound on attempt 0 when the path is actually a folder —
        //     must propagate so PCloudProvider.deleteItem can fall through
        //     to deleteFolder.
        //   * Shadow duplicates occasionally left after rapid upload+replace
        //     cycles — loop the path-based delete until notFound.
        var deletedOnce = false
        for attempt in 0..<6 {
            do {
                let _: PCloudBasicResponse = try await request("deletefile", params: ["path": path])
                deletedOnce = true
            } catch CloudProviderError.notFound {
                if !deletedOnce && attempt == 0 {
                    throw CloudProviderError.notFound(L10n.format("File not found: %@", path))
                }
                return
            } catch CloudProviderError.serverError(let code) where code == 2055 {
                // Metadata locked — back off and retry (250ms, 500ms, … up to ~3.75s).
                try? await Task.sleep(nanoseconds: UInt64(250_000_000) * UInt64(attempt + 1))
                continue
            } catch {
                if !deletedOnce { throw error }
                break
            }
        }
        do {
            // Same `timeformat` requirement as above: a decode failure here
            // would masquerade as "the file is still there".
            let _: PCloudStatResponse = try await request(
                "stat",
                params: ["path": path, "timeformat": "timestamp"]
            )
            throw CloudProviderError.serverError(0)
        } catch CloudProviderError.notFound {
            return
        }
    }

    public func getFileLink(path: String) async throws -> URL {
        let params = ["path": path]
        let response: PCloudFileLinkResponse = try await request("getfilelink", params: params)
        guard let host = response.hosts?.first, let filePath = response.path else {
            throw CloudProviderError.invalidResponse
        }
        guard let url = URL(string: "https://\(host)\(filePath)") else {
            throw CloudProviderError.invalidResponse
        }
        return url
    }

    public func downloadFile(remotePath: String, to localURL: URL) async throws {
        try await downloadFile(remotePath: remotePath, to: localURL, onBytes: nil)
    }

    public func downloadFile(remotePath: String, to localURL: URL, onBytes: ByteProgressHandler?) async throws {
        let downloadURL = try await getFileLink(path: remotePath)
        let request = URLRequest(url: downloadURL)
        let (tempURL, response) = try await session.downloadReportingProgress(for: request, onBytes: onBytes)
        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            try? FileManager.default.removeItem(at: tempURL)
            throw CloudProviderError.invalidResponse
        }
        try FileSystemService.placeDownload(from: tempURL, at: localURL)
    }

    // MARK: - Thumbnails

    /// The edge of the square box asked of `getthumb`: the first value from
    /// `maxPixelSize` up that pCloud accepts — divisible by 4 or 5, 16 to
    /// 1024 (the height's limit, the lower of the two). Without `crop` the
    /// picture keeps its proportions inside the box, so its longer edge is
    /// this one.
    static func thumbnailEdge(forMaxPixelSize maxPixelSize: Int) -> Int {
        var edge = min(max(maxPixelSize, 16), 1024)
        while edge % 4 != 0 && edge % 5 != 0 { edge += 1 }
        return edge
    }

    /// The file id inside a listed item's id ("f123"), or nil for anything
    /// else, which is then looked up by path instead.
    static func fileId(fromItemId id: String) -> UInt64? {
        guard id.hasPrefix("f"), let value = UInt64(id.dropFirst()), value != 0 else { return nil }
        return value
    }

    /// The `getthumb` parameters, without the token.
    static func thumbnailParameters(fileId: UInt64?, path: String, maxPixelSize: Int) -> [URLQueryItem] {
        let edge = thumbnailEdge(forMaxPixelSize: maxPixelSize)
        let file = fileId.map { URLQueryItem(name: "fileid", value: String($0)) }
            ?? URLQueryItem(name: "path", value: path)
        return [file, URLQueryItem(name: "size", value: "\(edge)x\(edge)")]
    }

    /// A form body, every value escaped except unreserved characters — a
    /// "+" or "&" in a file name must reach pCloud as itself.
    static func formEncoded(_ items: [URLQueryItem]) -> Data {
        Data(queryString(items).utf8)
    }

    /// The same strict encoding for a URL query. `URLQueryItem` leaves "+"
    /// raw, which pCloud reads as a space, so `a+b.txt` named `a b.txt`.
    static func queryString(_ items: [URLQueryItem]) -> String {
        StrictQueryEncoding.query(items.map { ($0.name, $0.value ?? "") })
    }

    /// The `uploadfile` query. pCloud names the upload from `path` and
    /// `filename`, so both must arrive whole: escaped with `.urlQueryAllowed`,
    /// `a&b.txt` was written as `a` (overwriting it) and a folder
    /// `/Rock&Roll` sent the file to `/Rock`.
    static func uploadQuery(auth: URLQueryItem, folderPath: String, fileName: String, mtime: Int64?, ctime: Int64?) -> String {
        var items = [
            auth,
            URLQueryItem(name: "path", value: folderPath),
            URLQueryItem(name: "filename", value: fileName),
            URLQueryItem(name: "nopartial", value: "1"),
        ]
        if let mtime { items.append(URLQueryItem(name: "mtime", value: String(mtime))) }
        if let ctime { items.append(URLQueryItem(name: "ctime", value: String(ctime))) }
        return queryString(items)
    }

    /// An API call's URL, token first, then the parameters (sorted, so the
    /// URL is stable), every value strictly encoded.
    static func apiURL(baseURL: String, method: String, auth: URLQueryItem, params: [String: String]) -> URL? {
        let items = [auth] + params.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        return URL(string: "\(baseURL)/\(method)?\(queryString(items))")
    }

    /// pCloud's answers that mean "no preview for this file": 1014, a type
    /// it can't draw, and 3001, a file it failed to draw.
    static func isThumbnailRefusal(code: Int) -> Bool {
        code == 1014 || code == 3001
    }

    /// A preview made by pCloud, or nil where pCloud has none for the file.
    ///
    /// Sent as a POST so the token travels in the body rather than in the
    /// address, on the account's own API host like every other call. The
    /// answer is the picture itself; a refusal comes back as the usual
    /// JSON with a non-zero `result`.
    public func thumbnail(fileId: UInt64?, path: String, maxPixelSize: Int) async throws -> Data? {
        guard let url = URL(string: "\(baseURL)/getthumb") else { throw CloudProviderError.invalidResponse }
        let parameters = [credentials.authQueryItem]
            + Self.thumbnailParameters(fileId: fileId, path: path, maxPixelSize: maxPixelSize)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.formEncoded(parameters)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw CloudProviderError.invalidResponse }
        guard (200...299).contains(http.statusCode) else {
            throw CloudProviderError.serverError(http.statusCode)
        }

        let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        if http.value(forHTTPHeaderField: "X-Error") != nil || contentType.contains("json") {
            guard let envelope = try? JSONDecoder().decode(PCloudErrorEnvelope.self, from: data) else {
                throw CloudProviderError.invalidResponse
            }
            if envelope.result == 0 { throw CloudProviderError.invalidResponse }
            if Self.isThumbnailRefusal(code: envelope.result) { return nil }
            throw Self.mapError(code: envelope.result)
        }
        return data.isEmpty ? nil : data
    }

    public func uploadFile(from localURL: URL, toFolder folderPath: String, fileName: String) async throws {
        try await uploadFile(from: localURL, toFolder: folderPath, fileName: fileName, onBytes: nil)
    }

    public func uploadFile(from localURL: URL, toFolder folderPath: String, fileName: String, onBytes: ByteProgressHandler?) async throws {
        let attributes = try? FileManager.default.attributesOfItem(atPath: localURL.path)
        let query = Self.uploadQuery(
            auth: credentials.authQueryItem,
            folderPath: folderPath,
            fileName: fileName,
            mtime: (attributes?[.modificationDate] as? Date).map { Int64($0.timeIntervalSince1970) },
            ctime: (attributes?[.creationDate] as? Date).map { Int64($0.timeIntervalSince1970) }
        )

        guard let url = URL(string: "\(baseURL)/uploadfile?\(query)") else {
            throw CloudProviderError.invalidResponse
        }

        let boundary = UUID().uuidString
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        // Streamed from a staging file, so a large upload doesn't sit in memory.
        let body = try MultipartFileBody.write(boundary: boundary, fileName: fileName, from: localURL)
        defer { try? FileManager.default.removeItem(at: body) }

        let (responseData, httpResponse) = try await session.uploadReportingProgress(for: request, fromFile: body, onBytes: onBytes)
        guard let http = httpResponse as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw CloudProviderError.invalidResponse
        }

        let result = try JSONDecoder().decode(PCloudBasicResponse.self, from: responseData)
        if result.result != 0 {
            throw Self.mapError(code: result.result)
        }
    }

    /// Updates a file's mtime via pCloud's `setfilemtime` endpoint so
    /// cross-source copies preserve the original "Date Modified".
    public func setModificationDate(at remotePath: String, to date: Date) async throws {
        // The raw path: `fetch` encodes it. Encoding it here as well sent
        // "%2520" for a space, so dates on such names were silently not set.
        let params: [String: String] = [
            "path": remotePath,
            "newtime": "\(Int64(date.timeIntervalSince1970))"
        ]
        let _: PCloudBasicResponse = try await request("setfilemtime", params: params)
    }

    // MARK: - User Info

    public func userInfo() async throws -> PCloudUserInfo {
        let response: PCloudUserInfoResponse = try await request("userinfo", params: [:])
        return PCloudUserInfo(
            email: response.email ?? "",
            userId: response.userid ?? 0,
            quota: response.quota ?? 0,
            usedQuota: response.usedquota ?? 0
        )
    }

    // MARK: - Share links

    /// `getfilepublink` reply. `code` is the short public-link code that
    /// `getpublinkdownload` needs to resolve the CDN URL.
    private struct PCloudPubLinkResponse: Decodable {
        let result: Int
        let error: String?
        let link: String?
        let linkid: UInt64?
        let code: String?
    }

    /// Creates a public download link for `path`.
    ///
    /// Password (`linkpassword`) and expiry (`expire`) are Premium-only
    /// features: a free account gets a non-zero `result` with pCloud's own
    /// wording, which we pass through verbatim rather than flattening to a
    /// code the user can't act on.
    public func createShareLink(at path: String, options: ShareLinkOptions) async throws -> CloudShareLink {
        // Every other call in this client addresses files by `path`, so use
        // that rather than `fileid` — no extra stat round-trip needed.
        var params: [String: String] = ["path": path]
        if let password = options.password, !password.isEmpty {
            params["linkpassword"] = password
        }
        if let expiry = options.expiry {
            params["expire"] = Self.expiryParameter(expiry)
        }

        let response: PCloudPubLinkResponse = try await requestSurfacingServerMessage("getfilepublink", params: params)
        guard let link = response.link, let shareURL = URL(string: link) else {
            throw CloudProviderError.invalidResponse
        }

        // Second hop resolves the landing page to a host we can stream the
        // bytes from. Best effort: a landing-page-only link is still useful,
        // so a failure here must not sink the whole operation.
        var direct: URL?
        if let code = response.code {
            direct = try? await publicLinkDownloadURL(code: code)
        }

        return CloudShareLink(
            url: shareURL,
            directDownloadURL: direct,
            // `getfilepublink` doesn't echo the effective expiry back, so
            // report what we asked for.
            expiresAt: options.expiry,
            hasPassword: !(options.password ?? "").isEmpty
        )
    }

    /// One entry of `listpublinks`.
    ///
    /// pCloud has moved these fields around between API revisions and doesn't
    /// return the same set for file and folder links, so every identifying
    /// value is optional and read from wherever it turns up — the link object
    /// itself or its `metadata`.
    private struct PCloudPublink: Decodable {
        let linkid: UInt64?
        let code: String?
        let link: String?
        let fileid: UInt64?
        let folderid: UInt64?
        let path: String?
        let haspassword: Bool?
        let expire: PCloudLinkDate?
        let expires: PCloudLinkDate?
        let metadata: Metadata?

        struct Metadata: Decodable {
            let fileid: UInt64?
            let folderid: UInt64?
            let path: String?
            let isfolder: Bool?
        }

        var resolvedFileId: UInt64? { fileid ?? metadata?.fileid }
        var resolvedPath: String? { path ?? metadata?.path }
        var expiryDate: Date? { (expire ?? expires)?.date }
    }

    /// pCloud reports dates as RFC 2822 text by default and as a Unix
    /// timestamp when the call passes `timeformat=timestamp`. Accept both, so
    /// an endpoint that ignores the parameter doesn't fail the whole decode.
    private enum PCloudLinkDate: Decodable {
        case timestamp(TimeInterval)
        case text(String)

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let seconds = try? container.decode(TimeInterval.self) {
                self = .timestamp(seconds)
                return
            }
            self = .text(try container.decode(String.self))
        }

        var date: Date? {
            switch self {
            case .timestamp(let seconds):
                // 0 is pCloud's "never expires".
                return seconds > 0 ? Date(timeIntervalSince1970: seconds) : nil
            case .text(let raw):
                guard !raw.isEmpty, raw != "0" else { return nil }
                let rfc2822 = DateFormatter()
                rfc2822.locale = Locale(identifier: "en_US_POSIX")
                rfc2822.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
                if let date = rfc2822.date(from: raw) { return date }
                return ISO8601DateFormatter().date(from: raw)
            }
        }
    }

    private struct PCloudPublinksResponse: Decodable {
        let result: Int
        let error: String?
        let publinks: [PCloudPublink]?
    }

    /// Returns the public link the file already has, or nil when it has none.
    ///
    /// pCloud has no "is this file shared?" call, so this lists the account's
    /// public links and looks for this file among them. An empty match is the
    /// "not shared" answer; a non-zero `result` (expired token, rate limit) is
    /// a real error and propagates with pCloud's own wording.
    public func existingShareLink(at path: String) async throws -> CloudShareLink? {
        guard let publink = try await findPublink(at: path) else { return nil }
        return try await shareLink(from: publink, requestedPassword: nil)
    }

    /// Rewrites an existing link's password and expiry via `changepublink`.
    /// The link (and its `code`) survives, so the URL the recipient has keeps
    /// working.
    ///
    /// `deletepassword` / `deleteexpire` are what pCloud wants for *clearing*
    /// a setting — omitting `linkpassword` simply leaves the old password in
    /// place, so an options object asking for none has to say so explicitly.
    public func updateShareLink(at path: String, options: ShareLinkOptions) async throws -> CloudShareLink {
        guard let existing = try await findPublink(at: path), let linkId = existing.linkid else {
            throw CloudProviderError.commandFailed(L10n.text("This file doesn't have a public link."))
        }

        var params: [String: String] = ["linkid": String(linkId)]
        if let password = options.password, !password.isEmpty {
            params["linkpassword"] = password
        } else {
            params["deletepassword"] = "1"
        }
        if let expiry = options.expiry {
            params["expire"] = Self.expiryParameter(expiry)
        } else {
            params["deleteexpire"] = "1"
        }

        // Premium-only settings fail here exactly as they do on create, with
        // pCloud's own explanation.
        let _: PCloudBasicResponse = try await requestSurfacingServerMessage("changepublink", params: params)

        // `changepublink` answers with the bare result envelope, so read the
        // link back rather than assuming pCloud applied what we asked for.
        if let updated = try await findPublink(at: path) {
            return try await shareLink(from: updated, requestedPassword: options.password)
        }
        return try await shareLink(from: existing, requestedPassword: options.password)
    }

    /// Withdraws the link with `deletepublink`.
    public func removeShareLink(at path: String) async throws {
        guard let linkId = try await findPublink(at: path)?.linkid else {
            throw CloudProviderError.commandFailed(L10n.text("This file doesn't have a public link."))
        }
        let _: PCloudBasicResponse = try await requestSurfacingServerMessage(
            "deletepublink",
            params: ["linkid": String(linkId)]
        )
    }

    /// Finds `path` among the account's public links.
    ///
    /// Matching on `fileid` is exact, so that comes first: pCloud echoes the
    /// stored path inconsistently (and omits it entirely for some links), and
    /// a path match would also confuse two files whose links were made before
    /// a rename. The path comparison stays as a fallback for links that carry
    /// no id. A `stat` that fails (file gone) leaves only that fallback.
    private func findPublink(at path: String) async throws -> PCloudPublink? {
        var fileId: UInt64?
        do {
            fileId = try await self.fileId(at: path)
        } catch {
            SupportLogger.shared.log(
                "pCloud: couldn't resolve a file id for \(path) — \(error.localizedDescription)",
                category: "sharing",
                level: .error
            )
        }
        let response: PCloudPublinksResponse = try await requestSurfacingServerMessage(
            "listpublinks",
            params: ["timeformat": "timestamp"]
        )
        let links = response.publinks ?? []

        if let fileId, let hit = links.first(where: { $0.resolvedFileId == fileId }) {
            return hit
        }
        if let hit = links.first(where: { $0.resolvedPath == path }) {
            return hit
        }
        // pCloud reports a link's path inconsistently (with or without the
        // leading slash, sometimes only the file name via metadata), so fall
        // back to comparing the last component before giving up.
        let fileName = (path as NSString).lastPathComponent
        if !fileName.isEmpty,
           let hit = links.first(where: { link in
               guard let candidate = link.resolvedPath else { return false }
               return (candidate as NSString).lastPathComponent == fileName
           }) {
            return hit
        }

        // Nothing matched: record what came back, because "this file has no
        // public link" is indistinguishable from "the matching failed"
        // without seeing the payload.
        SupportLogger.shared.log(
            "pCloud listpublinks: no match for \(path) (fileid \(fileId.map(String.init) ?? "unknown")) among \(links.count) link(s): "
                + links.map { "[id=\($0.linkid.map(String.init) ?? "?") fileid=\($0.resolvedFileId.map(String.init) ?? "?") path=\($0.resolvedPath ?? "?")]" }
                    .joined(separator: " "),
            category: "sharing",
            level: .error
        )
        return nil
    }

    private func fileId(at path: String) async throws -> UInt64? {
        // `timeformat=timestamp` is required, not decoration: without it
        // pCloud returns RFC 2822 date *strings* where the metadata model
        // expects numbers, the decode fails, and the caller silently ends up
        // with no file id — which is exactly how "stop sharing" came to
        // claim a shared file had no link.
        let response: PCloudStatResponse = try await request(
            "stat",
            params: ["path": path, "timeformat": "timestamp"]
        )
        return response.metadata.fileid
    }

    /// Maps a `listpublinks` entry onto our own type, resolving the CDN URL
    /// the same best-effort way `createShareLink` does.
    private func shareLink(from publink: PCloudPublink, requestedPassword: String?) async throws -> CloudShareLink {
        let landingURL: URL
        if let raw = publink.link, let url = URL(string: raw) {
            landingURL = url
        } else if let code = publink.code,
                  let url = URL(string: "https://my.pcloud.com/publink/show?code=\(code)") {
            // `listpublinks` doesn't always echo the full link; the landing
            // page is the documented `code` form.
            landingURL = url
        } else {
            throw CloudProviderError.invalidResponse
        }

        var direct: URL?
        if let code = publink.code {
            direct = try? await publicLinkDownloadURL(code: code)
        }

        return CloudShareLink(
            url: landingURL,
            directDownloadURL: direct,
            expiresAt: publink.expiryDate,
            hasPassword: publink.haspassword ?? !(requestedPassword ?? "").isEmpty
        )
    }

    /// pCloud's `expire` parameter: UTC, seconds precision.
    private static func expiryParameter(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        return fmt.string(from: date)
    }

    /// Resolves a public-link `code` to the CDN URL serving the file bytes —
    /// same `hosts` + `path` shape as `getfilelink`.
    private func publicLinkDownloadURL(code: String) async throws -> URL {
        let response: PCloudFileLinkResponse = try await request("getpublinkdownload", params: ["code": code])
        guard let host = response.hosts?.first, let filePath = response.path,
              let url = URL(string: "https://\(host)\(filePath)") else {
            throw CloudProviderError.invalidResponse
        }
        return url
    }

    // MARK: - HTTP

    private func request<T: Decodable>(_ method: String, params: [String: String]) async throws -> T {
        let data = try await fetch(method, params: params)

        // Check pCloud result code
        if let basicResult = try? JSONDecoder().decode(PCloudBasicResponse.self, from: data),
           basicResult.result != 0 {
            throw Self.mapError(code: basicResult.result)
        }

        return try JSONDecoder().decode(T.self, from: data)
    }

    /// Variant of `request` that surfaces pCloud's own `error` text.
    ///
    /// The plain helper collapses a non-zero `result` to a mapped code so
    /// callers like `deleteFile` can pattern-match on `.notFound` /
    /// `.serverError(2055)`. Share-link creation wants the opposite: its
    /// interesting failures (password and expiry need Premium) are only
    /// explicable in pCloud's own words.
    private func requestSurfacingServerMessage<T: Decodable>(_ method: String, params: [String: String]) async throws -> T {
        let data = try await fetch(method, params: params)

        if let envelope = try? JSONDecoder().decode(PCloudErrorEnvelope.self, from: data), envelope.result != 0 {
            if let message = envelope.error, !message.isEmpty {
                throw CloudProviderError.commandFailed(message)
            }
            throw Self.mapError(code: envelope.result)
        }

        return try JSONDecoder().decode(T.self, from: data)
    }

    /// Shared plumbing: auth-stamped GET against the account's own API host
    /// (`api.pcloud.com` for US accounts, `eapi.pcloud.com` for EU ones —
    /// `credentials.hostname` records which one logged in).
    private func fetch(_ method: String, params: [String: String]) async throws -> Data {
        guard let url = Self.apiURL(baseURL: baseURL, method: method, auth: credentials.authQueryItem, params: params) else {
            throw CloudProviderError.invalidResponse
        }

        let (data, response) = try await session.data(from: url)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw CloudProviderError.invalidResponse
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            throw CloudProviderError.serverError(httpResponse.statusCode)
        }

        return data
    }

    private static func mapError(code: Int) -> CloudProviderError {
        switch code {
        case 1000: return .notAuthenticated
        case 2000: return .unauthorized
        case 2003: return .unauthorized
        case 2005, 2208: return .notFound(L10n.text("Directory not found"))
        case 2009: return .notFound(L10n.text("File not found"))
        case 2008: return .quotaExceeded
        case 4000: return .rateLimited
        default: return .serverError(code)
        }
    }
}

// MARK: - pCloud API Response Types

struct PCloudBasicResponse: Decodable {
    let result: Int
}

/// Non-zero `result` plus pCloud's own human-readable reason. Used where a
/// caller wants to show the server's wording instead of a mapped code.
struct PCloudErrorEnvelope: Decodable {
    let result: Int
    let error: String?
}

struct PCloudListFolderResponse: Decodable {
    let result: Int
    let metadata: PCloudFolderMetadata
}

struct PCloudStatResponse: Decodable {
    let result: Int
    let metadata: PCloudItemMetadata
}

struct PCloudFileLinkResponse: Decodable {
    let result: Int
    let path: String?
    let hosts: [String]?
}

struct PCloudUserInfoResponse: Decodable {
    let result: Int
    let email: String?
    let userid: UInt64?
    let quota: Int64?
    let usedquota: Int64?
}

struct PCloudFolderMetadata: Decodable {
    let name: String?
    let folderid: UInt64?
    let contents: [PCloudItemMetadata]?
}

struct PCloudItemMetadata: Decodable {
    let name: String
    let isfolder: Bool
    let fileid: UInt64?
    let folderid: UInt64?
    let size: Int64?
    let modified: TimeInterval?
    let created: TimeInterval?
    let contenttype: String?
    let hash: UInt64?
    let icon: String?
    let contents: [PCloudItemMetadata]?

    var folderContents: PCloudFolderMetadata? {
        guard isfolder else { return nil }
        return PCloudFolderMetadata(name: name, folderid: folderid, contents: contents)
    }

    public func toCloudFileItem(parentPath: String) -> CloudFileItem {
        let itemPath: String
        if parentPath == "/" {
            itemPath = "/\(name)"
        } else {
            itemPath = "\(parentPath)/\(name)"
        }

        let modDate: Date
        if let ts = modified {
            modDate = Date(timeIntervalSince1970: ts)
        } else {
            modDate = Date.distantPast
        }

        return CloudFileItem(
            id: isfolder ? "d\(folderid ?? 0)" : "f\(fileid ?? 0)",
            name: name,
            path: itemPath,
            isDirectory: isfolder,
            size: size ?? 0,
            modificationDate: modDate,
            checksum: hash.map { String($0) }
        )
    }
}

public struct PCloudUserInfo: Sendable {
    public let email: String
    public let userId: UInt64
    public let quota: Int64
    public let usedQuota: Int64

    public init(email: String, userId: UInt64, quota: Int64, usedQuota: Int64) {
        self.email = email
        self.userId = userId
        self.quota = quota
        self.usedQuota = usedQuota
    }
}
