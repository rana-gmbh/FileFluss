import Foundation
import CryptoKit
import os

private let teraboxLog = Logger(subsystem: "com.rana.FileFluss", category: "terabox")

/// What an account keeps of its TeraBox sign-in: the cookies TeraBox's
/// website sets once you've signed in on it.
public struct TeraBoxCredentials: Codable, Sendable, Equatable {
    /// Where the account signed in, e.g. `https://www.terabox.com`.
    public var origin: String
    /// The website's cookies, by name. `ndus` is the sign-in itself.
    public var cookies: [String: String]
    /// The account's name, as TeraBox shows it.
    public var userName: String

    public init(origin: String, cookies: [String: String], userName: String) {
        self.origin = origin
        self.cookies = cookies
        self.userName = userName
    }

    /// Whether these cookies hold a sign-in at all.
    public var isSignedIn: Bool { !(cookies[TeraBoxAPIClient.sessionCookie] ?? "").isEmpty }
}

/// A cookie as a browser keeps it, for picking TeraBox's out of a sign-in window.
public struct TeraBoxBrowserCookie: Sendable {
    public let name: String
    public let value: String
    public let domain: String

    public init(name: String, value: String, domain: String) {
        self.name = name
        self.value = value
        self.domain = domain
    }
}

/// TeraBox (terabox.com) — the whole drive of a TeraBox account.
///
/// TeraBox's public Open Platform needs keys TeraBox hands out at its
/// discretion, and even then only reaches a folder of the app's own. So this
/// speaks the interface of TeraBox's own website instead: the user signs in
/// there (in a FileFluss window), and the client sends the website's cookies
/// along, together with the page token (`jsToken`) and `bdstoken` the
/// website embeds in its pages. Both are read again from the page when
/// TeraBox says they've gone stale.
///
/// This is not an official interface. TeraBox may change it at any time.
public actor TeraBoxAPIClient {
    // MARK: - Constants

    /// TeraBox's sign-in page, shown in FileFluss's sign-in window.
    public static let loginURL = URL(string: "https://www.terabox.com/login")!
    /// The cookie that is the sign-in.
    public static let sessionCookie = "ndus"
    /// The website's drive; reaching it means the sign-in is done.
    public static let drivePathPrefix = "/main"

    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
    /// The website's own app id, sent with every call as the website does.
    static let webAppID = "250528"
    static let pageSize = 100
    /// Upload blocks are 4 MB; above 4 GB they double, and again above 8 GB…
    static let blockSize: Int64 = 4 * 1024 * 1024

    // MARK: - State

    public private(set) var credentials: TeraBoxCredentials
    private var credentialsDidChange: (@Sendable (TeraBoxCredentials) -> Void)?
    private let session: URLSession

    /// Read from the website's page; renewed when TeraBox asks for it.
    private var page: PageTokens?
    private var inflightPage: Task<PageTokens, Error>?
    private var uploadHost: String?

    struct PageTokens: Sendable, Equatable {
        var jsToken: String
        var bdstoken: String
        /// The origin the website itself talks to, e.g. `https://dm.terabox.com`.
        var apiOrigin: String
        /// The region prefix of that host (`dm`, `jp`, `www`…), for the upload host.
        var domainPrefix: String
    }

    public init(credentials: TeraBoxCredentials, session: URLSession? = nil) {
        self.credentials = credentials
        self.session = session ?? URLSession(configuration: Self.sessionConfiguration())
    }

    static func sessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.fileTransfer()
        // The cookies are the account's own and go along by hand; a shared
        // store would mix accounts.
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        return configuration
    }

    public func setCredentialsDidChange(_ handler: @escaping @Sendable (TeraBoxCredentials) -> Void) {
        credentialsDidChange = handler
    }

    public func userDisplayName() -> String { credentials.userName }

    // MARK: - Sign-in

    /// Credentials from the cookies a sign-in window holds, for the page it
    /// ended on: the ones of TeraBox's domain, or nil while there's no sign-in.
    public static func credentials(fromCookies cookies: [TeraBoxBrowserCookie], pageURL: URL) -> TeraBoxCredentials? {
        guard let host = pageURL.host?.lowercased(), let scheme = pageURL.scheme else { return nil }
        let domain = registrableDomain(of: host)
        var picked: [String: String] = [:]
        for cookie in cookies where !cookie.value.isEmpty {
            let cookieDomain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard cookieDomain == domain || cookieDomain.hasSuffix("." + domain) else { continue }
            // A cookie of the exact host wins over the domain-wide one.
            if picked[cookie.name] == nil || cookieDomain == host { picked[cookie.name] = cookie.value }
        }
        let credentials = TeraBoxCredentials(origin: "\(scheme)://\(host)", cookies: picked, userName: "")
        return credentials.isSignedIn ? credentials : nil
    }

    /// Checks the sign-in reaches the drive and learns the account's name.
    public func completeSignIn() async throws -> TeraBoxCredentials {
        _ = try await pageTokens()
        if let name = try? await accountName(), !name.isEmpty {
            credentials.userName = name
        }
        return credentials
    }

    private func accountName() async throws -> String? {
        let json = try await api("/passport/get_info")
        let info = json["data"] as? [String: Any] ?? json
        return ["display_name", "username", "email"].lazy.compactMap { Self.string(info[$0]) }.first { !$0.isEmpty }
    }

    // MARK: - Page tokens

    func pageTokens() async throws -> PageTokens {
        if let page { return page }
        if let inflightPage { return try await inflightPage.value }
        let task = Task { try await self.fetchPageTokens() }
        inflightPage = task
        defer { inflightPage = nil }
        let tokens = try await task.value
        page = tokens
        return tokens
    }

    private func invalidatePageTokens(_ stale: PageTokens) {
        if page == stale { page = nil }
    }

    /// Loads the website's drive page, which carries the tokens every call
    /// needs. A sign-in that has run out sends it to the login page instead.
    private func fetchPageTokens() async throws -> PageTokens {
        var request = URLRequest(url: URL(string: credentials.origin + Self.drivePathPrefix)!)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(cookieHeader(), forHTTPHeaderField: "Cookie")
        request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw CloudProviderError.invalidResponse }
        adoptCookies(from: http)
        if http.url?.path.hasPrefix("/login") == true {
            teraboxLog.info("[TeraBox] the drive page sent us to the login page: signed out")
            throw CloudProviderError.notAuthenticated
        }
        guard (200...299).contains(http.statusCode) else { throw Self.mapHTTPStatus(http.statusCode) }
        let html = String(decoding: data, as: UTF8.self)
        guard let tokens = Self.pageTokens(inPage: html, fallbackOrigin: credentials.origin) else {
            teraboxLog.error("[TeraBox] no page token in the drive page (\(data.count) bytes)")
            throw CloudProviderError.commandFailed(L10n.text("TeraBox's website has changed, and FileFluss can't read it anymore."))
        }
        if tokens.bdstoken.isEmpty {
            // The page of someone signed out has an empty bdstoken.
            teraboxLog.info("[TeraBox] the drive page has no bdstoken: signed out")
            throw CloudProviderError.notAuthenticated
        }
        return tokens
    }

    static func pageTokens(inPage html: String, fallbackOrigin: String) -> PageTokens? {
        guard let jsToken = firstMatch(#"fn%28%22([0-9A-Za-z]+)%22%29"#, in: html) else { return nil }
        let bdstoken = firstMatch(#""bdstoken":"([^"]*)""#, in: html) ?? ""
        var apiOrigin = firstMatch(#""newDomain":\{"origin":"(https:[^"]+)""#, in: html) ?? fallbackOrigin
        apiOrigin = apiOrigin.replacingOccurrences(of: "\\/", with: "/")
        let host = URL(string: apiOrigin)?.host ?? ""
        let prefix = firstMatch(#""urlDomainPrefix":"([^"]*)""#, in: html)
            ?? host.split(separator: ".").first.map(String.init) ?? "www"
        return PageTokens(jsToken: jsToken, bdstoken: bdstoken, apiOrigin: apiOrigin, domainPrefix: prefix)
    }

    // MARK: - Calls

    /// A call to the website's API, made the way the website makes it. A
    /// stale page token is fetched again; a move to another region host is
    /// followed; "not signed in" means signing in again.
    func api(_ path: String, query: [(String, String)] = [], form: [(String, String)]? = nil) async throws -> [String: Any] {
        var attempt = 0
        while true {
            attempt += 1
            let tokens = try await pageTokens()
            var components = URLComponents(string: tokens.apiOrigin + path)!
            let common: [(String, String)] = [
                ("app_id", Self.webAppID), ("web", "1"), ("channel", "dubox"), ("clienttype", "0"),
                ("jsToken", tokens.jsToken), ("bdstoken", tokens.bdstoken),
            ]
            components.percentEncodedQuery = (common + query)
                .map { "\(Self.percentEncode($0.0))=\(Self.percentEncode($0.1))" }
                .joined(separator: "&")
            var request = URLRequest(url: components.url!)
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue(cookieHeader(), forHTTPHeaderField: "Cookie")
            request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
            request.setValue(tokens.apiOrigin + "/main", forHTTPHeaderField: "Referer")
            request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
            if let form {
                request.httpMethod = "POST"
                request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                request.httpBody = Self.formEncode(form)
            }

            let data: Data
            let http: HTTPURLResponse
            do {
                let (responseData, response) = try await session.data(for: request)
                guard let httpResponse = response as? HTTPURLResponse else { throw CloudProviderError.invalidResponse }
                (data, http) = (responseData, httpResponse)
            } catch let error as URLError where attempt < 3 && form == nil && Self.isTransient(error) {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                continue
            }
            adoptCookies(from: http)
            guard (200...299).contains(http.statusCode) else {
                if [500, 502, 503, 504].contains(http.statusCode), attempt < 3, form == nil {
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                    continue
                }
                throw Self.mapHTTPStatus(http.statusCode)
            }
            guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                teraboxLog.error("[TeraBox] \(path, privacy: .public) answered without JSON (\(data.count) bytes)")
                throw CloudProviderError.invalidResponse
            }
            let errno = Self.int64(json["errno"]) ?? 0
            if Self.staleTokenErrnos.contains(errno), attempt < 3 {
                teraboxLog.info("[TeraBox] page token stale (errno \(errno)); reading the page again")
                invalidatePageTokens(tokens)
                continue
            }
            if errno == -6 {
                if let prefix = http.value(forHTTPHeaderField: "Url-Domain-Prefix"), !prefix.isEmpty, attempt < 3,
                   let moved = Self.origin(tokens.apiOrigin, withPrefix: prefix), moved != tokens.apiOrigin {
                    teraboxLog.info("[TeraBox] the account lives on the \(prefix, privacy: .public) host")
                    var next = tokens
                    next.apiOrigin = moved
                    next.domainPrefix = prefix
                    page = next
                    continue
                }
                throw CloudProviderError.notAuthenticated
            }
            if errno == 9000 {
                throw CloudProviderError.commandFailed(L10n.text("TeraBox isn't available in your region."))
            }
            return json
        }
    }

    /// TeraBox's answers for "page token missing or out of date".
    static let staleTokenErrnos: Set<Int64> = [4000023, 450016]

    private func cookieHeader() -> String {
        credentials.cookies.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
    }

    /// TeraBox sets fresh cookies in its answers now and then; they replace
    /// the stored ones, so a restart doesn't fall back to old ones.
    private func adoptCookies(from response: HTTPURLResponse) {
        guard let url = response.url,
              let fields = response.allHeaderFields as? [String: String],
              fields.keys.contains(where: { $0.caseInsensitiveCompare("Set-Cookie") == .orderedSame }) else { return }
        var cookies = credentials.cookies
        for cookie in HTTPCookie.cookies(withResponseHeaderFields: fields, for: url) {
            if let expires = cookie.expiresDate, expires < Date() {
                // Expiring the sign-in cookie would sign us out; leave that
                // to TeraBox's next answer rather than trusting one header.
                if cookie.name != Self.sessionCookie { cookies.removeValue(forKey: cookie.name) }
            } else if !cookie.value.isEmpty {
                cookies[cookie.name] = cookie.value
            }
        }
        guard cookies != credentials.cookies else { return }
        credentials.cookies = cookies
        credentialsDidChange?(credentials)
    }

    // MARK: - Listing

    public func listFolder(path: String) async throws -> [CloudFileItem] {
        let dir = Self.normalize(path)
        var items: [CloudFileItem] = []
        var page = 1
        // A server that ignores "page" would answer the first page for ever:
        // a page is followed by the first entry it starts with, which no
        // later page of a real listing repeats.
        var firstEntries: Set<String> = []
        while true {
            let json = try await api("/api/list", query: [
                ("dir", dir), ("page", String(page)), ("num", String(Self.pageSize)), ("order", "name"), ("desc", "0"),
            ])
            try Self.check(json, path: dir)
            let entries = json["list"] as? [[String: Any]] ?? []
            items.append(contentsOf: entries.compactMap { Self.item($0, folder: dir) })
            if entries.count < Self.pageSize { break }
            let first = Self.string(entries[0]["path"]) ?? Self.string(entries[0]["fs_id"]) ?? String(describing: entries[0])
            guard firstEntries.insert(first).inserted, page < Self.maxListingPages else {
                teraboxLog.error("[TeraBox] Listing stopped after \(page) pages: the server repeated a page or never ended")
                throw CloudProviderError.invalidResponse
            }
            page += 1
        }
        return items
    }

    /// Far beyond any real folder (10 million entries at 100 per page).
    static let maxListingPages = 100_000

    static func item(_ entry: [String: Any], folder: String) -> CloudFileItem? {
        guard let name = string(entry["server_filename"]), !name.isEmpty else { return nil }
        let path = string(entry["path"]).map(normalize) ?? join(folder, name)
        let isDirectory = (int64(entry["isdir"]) ?? 0) == 1
        // The time the file had where it came from, when TeraBox kept it.
        let local = int64(entry["local_mtime"]) ?? 0
        let server = int64(entry["server_mtime"]) ?? 0
        let seconds = local > 0 ? local : server
        return CloudFileItem(
            id: string(entry["fs_id"]) ?? path,
            name: name,
            path: path,
            isDirectory: isDirectory,
            size: isDirectory ? 0 : (int64(entry["size"]) ?? 0),
            modificationDate: seconds > 0 ? Date(timeIntervalSince1970: TimeInterval(seconds)) : .distantPast,
            // The website's md5 isn't the file's plain MD5, so it can't be
            // compared with one computed here.
            checksum: nil
        )
    }

    public func getFileMetadata(at path: String) async throws -> CloudFileItem {
        let path = Self.normalize(path)
        let json = try await api("/api/filemetas", query: [("target", Self.jsonString([path]))])
        try Self.checkMetas(json, path: path)
        if let entry = (json["info"] as? [[String: Any]])?.first, let item = Self.item(entry, folder: Self.parent(of: path)) {
            return item
        }
        throw CloudProviderError.notFound(path)
    }

    /// The details call answers a missing file with errno 12 ("not all
    /// done") and the reason in the file's own entry, or no entry at all.
    static func checkMetas(_ json: [String: Any], path: String) throws {
        if let entry = (json["info"] as? [[String: Any]])?.first, (int64(entry["errno"]) ?? 0) != 0 {
            try check(entry, path: path)
        }
        if int64(json["errno"]) == 12 { throw CloudProviderError.notFound(path) }
        try check(json, path: path)
    }

    public func folderSize(at path: String) async throws -> Int64 {
        var total: Int64 = 0
        for entry in try await listFolder(path: path) {
            total += entry.isDirectory ? try await folderSize(at: entry.path) : entry.size
        }
        return total
    }

    public func storageQuota() async throws -> CloudStorageQuota? {
        let json = try await api("/api/quota", query: [("checkexpire", "1"), ("checkfree", "1")])
        guard (Self.int64(json["errno"]) ?? 0) == 0, let used = Self.int64(json["used"]) else { return nil }
        return CloudStorageQuota(usedBytes: used, totalBytes: Self.int64(json["total"]))
    }

    // MARK: - Download

    /// The file's download link, then the file. The link comes from the
    /// file's details; when TeraBox doesn't give one there, from the
    /// website's own download call.
    public func downloadFile(remotePath: String, to localURL: URL, onBytes: ByteProgressHandler?) async throws {
        let path = Self.normalize(remotePath)
        let link = try await downloadLink(for: path)
        var request = URLRequest(url: link)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(cookieHeader(), forHTTPHeaderField: "Cookie")
        let (tempURL, response) = try await session.downloadReportingProgress(for: request, onBytes: onBytes)
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        let type = http?.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        if !(200...299).contains(status) || type.contains("text/html") {
            try? FileManager.default.removeItem(at: tempURL)
            teraboxLog.error("[TeraBox] download HTTP \(status), \(type, privacy: .public)")
            throw (200...299).contains(status) ? CloudProviderError.invalidResponse : Self.mapHTTPStatus(status)
        }
        try FileSystemService.placeDownload(from: tempURL, at: localURL)
    }

    func downloadLink(for path: String) async throws -> URL {
        let meta = try await api("/api/filemetas", query: [("target", Self.jsonString([path])), ("dlink", "1"), ("origin", "dlna")])
        try Self.checkMetas(meta, path: path)
        let entry = (meta["info"] as? [[String: Any]])?.first
        if let link = Self.string(entry?["dlink"]), let url = URL(string: link) { return url }
        guard let fsID = Self.string(entry?["fs_id"]) else { throw CloudProviderError.notFound(path) }

        teraboxLog.info("[TeraBox] no link in the file's details; asking the download call")
        return try await signedDownloadLink(fsID: fsID, path: path)
    }

    /// The website's own download call, signed the way the website signs it.
    func signedDownloadLink(fsID: String, path: String) async throws -> URL {
        let home = try await api("/api/home/info")
        let info = home["data"] as? [String: Any] ?? [:]
        guard let key = Self.string(info["sign3"]), let text = Self.string(info["sign1"]) else {
            throw CloudProviderError.commandFailed(L10n.text("TeraBox didn't give a download link."))
        }
        let timestamp = Self.string(info["timestamp"]) ?? String(Int(Date().timeIntervalSince1970))
        let json = try await api("/api/download", query: [
            ("type", "dlink"), ("vip", "2"), ("fidlist", "[\(fsID)]"),
            ("sign", Self.downloadSign(key: key, text: text)), ("timestamp", timestamp), ("need_speed", "0"),
        ])
        try Self.check(json, path: path)
        guard let link = ((json["dlink"] as? [[String: Any]])?.first).flatMap({ Self.string($0["dlink"]) }),
              let url = URL(string: link) else {
            throw CloudProviderError.commandFailed(L10n.text("TeraBox didn't give a download link."))
        }
        return url
    }

    /// The download call's `sign`: `sign1` enciphered with RC4 under the key
    /// `sign3`, in Base64 — what the function TeraBox sends along computes.
    static func downloadSign(key: String, text: String) -> String {
        let keyBytes = Array(key.utf8)
        guard !keyBytes.isEmpty else { return "" }
        var state = Array(0...255).map(UInt8.init)
        var j = 0
        for i in 0..<256 {
            j = (j + Int(state[i]) + Int(keyBytes[i % keyBytes.count])) & 0xFF
            state.swapAt(i, j)
        }
        var i = 0
        j = 0
        let output = text.utf8.map { byte -> UInt8 in
            i = (i + 1) & 0xFF
            j = (j + Int(state[i])) & 0xFF
            state.swapAt(i, j)
            return byte ^ state[(Int(state[i]) + Int(state[j])) & 0xFF]
        }
        return Data(output).base64EncodedString()
    }

    // MARK: - Upload

    /// The website's upload: announce the file with the MD5 of each block,
    /// send the blocks TeraBox asks for to its upload host, then create the
    /// file from them. A file TeraBox already has is created at once,
    /// without sending anything. An existing file is replaced.
    public func uploadFile(from localURL: URL, to remotePath: String, onBytes: ByteProgressHandler?) async throws {
        let path = Self.normalize(remotePath)
        try Self.checkName(of: path)
        let folder = Self.parent(of: path)
        let attributes = try FileManager.default.attributesOfItem(atPath: localURL.path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let modified = (attributes[.modificationDate] as? Date) ?? Date()
        let mtime = String(Int64(modified.timeIntervalSince1970))
        let blockSize = Self.blockSize(for: size)
        let blocks = try Self.blockMD5s(of: localURL, blockSize: blockSize)
        let blockList = Self.jsonString(blocks)

        let pre = try await api("/api/precreate", form: [
            ("path", path), ("size", String(size)), ("isdir", "0"), ("autoinit", "1"), ("rtype", "3"),
            ("target_path", folder), ("block_list", blockList), ("local_mtime", mtime),
            ("file_limit_switch_v34", "true"),
        ])
        try Self.check(pre, path: path)
        if Self.int64(pre["return_type"]) == 2 {
            // TeraBox has the file already.
            onBytes?(size)
            return
        }
        guard let uploadID = Self.string(pre["uploadid"]), !uploadID.isEmpty else {
            teraboxLog.error("[TeraBox] precreate without an upload id")
            throw CloudProviderError.invalidResponse
        }
        let wanted = (pre["block_list"] as? [Any])?.compactMap { Self.int64($0) }.map(Int.init)
        let needed = Set(wanted?.isEmpty == false ? wanted! : Array(blocks.indices))

        let host = try await uploadHostName()
        let handle = try FileHandle(forReadingFrom: localURL)
        defer { try? handle.close() }
        for index in blocks.indices {
            try Task.checkCancellation()
            let length = Int(min(blockSize, size - Int64(index) * blockSize))
            guard needed.contains(index) else {
                onBytes?(Int64(length))
                continue
            }
            try handle.seek(toOffset: UInt64(Int64(index) * blockSize))
            let data = try handle.read(upToCount: length) ?? Data()
            try await uploadBlock(data, index: index, md5: blocks[index], path: path, uploadID: uploadID, host: host)
            onBytes?(Int64(data.count))
        }

        let created = try await api("/api/create", form: [
            ("path", path), ("size", String(size)), ("isdir", "0"), ("rtype", "3"), ("uploadid", uploadID),
            ("target_path", folder), ("block_list", blockList), ("local_mtime", mtime),
        ])
        try Self.check(created, path: path)
    }

    /// Blocks of 4 MB; the size doubles for each 4 GB the file is larger.
    static func blockSize(for size: Int64) -> Int64 {
        var block = blockSize
        var threshold: Int64 = 4 * 1024 * 1024 * 1024
        while size > threshold {
            block *= 2
            threshold *= 2
        }
        return block
    }

    static func blockMD5s(of url: URL, blockSize: Int64) throws -> [String] {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var sums: [String] = []
        while let data = try handle.read(upToCount: Int(blockSize)), !data.isEmpty {
            sums.append(md5Hex(data))
        }
        // An empty file is one empty block.
        return sums.isEmpty ? [md5Hex(Data())] : sums
    }

    /// The host blocks go to, as TeraBox names it for the account's region.
    /// The region's own lookup host comes first where there is one; `d.`
    /// answers for every account.
    private func uploadHostName() async throws -> String {
        if let uploadHost { return uploadHost }
        let tokens = try await pageTokens()
        for lookup in Self.uploadLookupHosts(apiOrigin: tokens.apiOrigin, prefix: tokens.domainPrefix) {
            var request = URLRequest(url: URL(string: "https://\(lookup)/rest/2.0/pcs/file?method=locateupload")!)
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue(cookieHeader(), forHTTPHeaderField: "Cookie")
            guard let (data, _) = try? await session.data(for: request),
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let host = Self.string(json["host"]), !host.isEmpty else {
                teraboxLog.info("[TeraBox] no upload host from \(lookup, privacy: .public)")
                continue
            }
            uploadHost = host
            return host
        }
        teraboxLog.error("[TeraBox] locateupload without a host")
        throw CloudProviderError.commandFailed(L10n.text("TeraBox didn't say where to upload."))
    }

    static func uploadLookupHosts(apiOrigin: String, prefix: String) -> [String] {
        let domain = registrableDomain(of: URL(string: apiOrigin)?.host ?? "terabox.com")
        var hosts: [String] = []
        if !prefix.isEmpty, prefix != "www" { hosts.append("\(prefix)-data.\(domain)") }
        hosts.append("d.\(domain)")
        hosts.append("jp-data.\(domain)")
        return hosts
    }

    private func uploadBlock(_ data: Data, index: Int, md5: String, path: String, uploadID: String, host: String) async throws {
        for attempt in 1...3 {
            let tokens = try await pageTokens()
            var components = URLComponents(string: "https://\(host)/rest/2.0/pcs/superfile2")!
            components.percentEncodedQuery = [
                ("method", "upload"), ("app_id", Self.webAppID), ("web", "1"), ("channel", "dubox"), ("clienttype", "0"),
                ("jsToken", tokens.jsToken), ("path", path), ("uploadid", uploadID), ("partseq", String(index)),
            ].map { "\(Self.percentEncode($0.0))=\(Self.percentEncode($0.1))" }.joined(separator: "&")
            let boundary = "FileFluss-\(UUID().uuidString)"
            var request = URLRequest(url: components.url!)
            request.httpMethod = "POST"
            request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue(cookieHeader(), forHTTPHeaderField: "Cookie")
            request.setValue(tokens.apiOrigin, forHTTPHeaderField: "Origin")
            request.timeoutInterval = 300
            var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"blob\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8)
            body.append(data)
            body.append(Data("\r\n--\(boundary)--\r\n".utf8))
            do {
                let (responseData, response) = try await session.uploadReportingProgress(for: request, body: body, onBytes: nil)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                let json = (try? JSONSerialization.jsonObject(with: responseData)) as? [String: Any]
                if (200...299).contains(status), let json, Self.string(json["md5"]) == md5 { return }
                let code = Self.int64(json?["error_code"]) ?? Self.int64(json?["errno"]) ?? 0
                teraboxLog.error("[TeraBox] block \(index) not taken: HTTP \(status), code \(code)")
                if attempt == 3 {
                    throw (200...299).contains(status)
                        ? CloudProviderError.commandFailed(L10n.text("TeraBox didn't accept the upload."))
                        : Self.mapHTTPStatus(status)
                }
            } catch let error as URLError where attempt < 3 && Self.isTransient(error) {
                teraboxLog.info("[TeraBox] block \(index): \(error.code.rawValue); trying again")
            }
            try await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }

    // MARK: - Changes

    public func createFolder(at path: String) async throws {
        let path = Self.normalize(path)
        guard path != "/" else { return }
        try Self.checkName(of: path)
        let json = try await api("/api/create", query: [("a", "commit")], form: [
            ("path", path), ("isdir", "1"), ("rtype", "0"), ("block_list", "[]"),
        ])
        // A folder that's there already is what was asked for.
        if Self.int64(json["errno"]) == -8 { return }
        try Self.check(json, path: path)
    }

    public func deleteItem(at path: String) async throws {
        let path = Self.normalize(path)
        try await manage("delete", list: [path], path: path)
    }

    public func renameItem(at path: String, to newName: String) async throws {
        let path = Self.normalize(path)
        try Self.checkName(of: newName)
        try await manage("rename", list: [["path": path, "newname": newName]], path: path)
    }

    public func moveItem(at path: String, toPath newPath: String) async throws {
        let path = Self.normalize(path)
        let target = Self.normalize(newPath)
        try Self.checkName(of: target)
        try await manage("move", list: [["path": path, "dest": Self.parent(of: target), "newname": Self.name(of: target)]], path: path)
    }

    public func copyItem(at path: String, toPath newPath: String) async throws {
        let path = Self.normalize(path)
        let target = Self.normalize(newPath)
        try Self.checkName(of: target)
        try await manage("copy", list: [["path": path, "dest": Self.parent(of: target), "newname": Self.name(of: target)]], path: path)
    }

    private func manage(_ operation: String, list: [Any], path: String) async throws {
        let json = try await api("/api/filemanager", query: [("opera", operation), ("async", "0"), ("onnest", "fail")], form: [
            ("filelist", Self.jsonString(list)), ("ondup", "fail"),
        ])
        if let results = json["info"] as? [[String: Any]],
           let failed = results.first(where: { (Self.int64($0["errno"]) ?? 0) != 0 }) {
            try Self.check(failed, path: path)
        }
        try Self.check(json, path: path)
    }

    // MARK: - Names

    /// Whether TeraBox takes `name`. It refuses `: ? | " < > *`, characters
    /// beyond the Basic Multilingual Plane (most emoji) and control
    /// characters other than CR, which macOS's "Icon\r" files carry.
    static func acceptsName(_ name: String) -> Bool {
        !name.unicodeScalars.contains { scalar in
            ":?|\"<>*".unicodeScalars.contains(scalar)
                || scalar.value > 0xFFFF
                || (scalar.value < 0x20 && scalar.value != 0x0D)
                || scalar.value == 0x7F
        }
    }

    /// Refuses a name TeraBox would refuse, before anything is sent, and says
    /// which: TeraBox itself answers only "invalid file name".
    static func checkName(of path: String) throws {
        let name = Self.name(of: path)
        guard !acceptsName(name) else { return }
        throw CloudProviderError.commandFailed(L10n.format("TeraBox doesn't accept the name “%@”: names there can't contain : ? | \" < > *, most emoji or control characters. Rename it, then try again.", name))
    }

    // MARK: - Answers

    /// TeraBox answers with an `errno`; 0 is success.
    static func check(_ json: [String: Any], path: String) throws {
        let errno = int64(json["errno"]) ?? 0
        guard errno != 0 else { return }
        teraboxLog.error("[TeraBox] errno \(errno)")
        switch errno {
        case -6: throw CloudProviderError.notAuthenticated
        case -7: throw CloudProviderError.commandFailed(L10n.text("Invalid file name."))
        case -8, 12, 31061: throw CloudProviderError.commandFailed(L10n.text("A file with that name already exists."))
        case -9, 31066: throw CloudProviderError.notFound(path)
        case -10: throw CloudProviderError.quotaExceeded
        case 58: throw CloudProviderError.fileTooLarge(fileBytes: 0, providerLimitBytes: nil)
        default:
            if let message = string(json["show_msg"]) ?? string(json["errmsg"]), !message.isEmpty {
                throw CloudProviderError.commandFailed(message)
            }
            throw CloudProviderError.serverError(Int(errno))
        }
    }

    static func mapHTTPStatus(_ status: Int) -> CloudProviderError {
        switch status {
        case 401, 403: return .notAuthenticated
        case 404: return .notFound("")
        case 429: return .rateLimited
        default: return .serverError(status)
        }
    }

    static func isTransient(_ error: URLError) -> Bool {
        [.timedOut, .networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed, .notConnectedToInternet].contains(error.code)
    }

    // MARK: - Helpers

    /// `www.terabox.com` → `terabox.com`.
    static func registrableDomain(of host: String) -> String {
        let labels = host.lowercased().split(separator: ".")
        return labels.suffix(2).joined(separator: ".")
    }

    /// The origin on another region host: `https://www.terabox.com` with `dm` → `https://dm.terabox.com`.
    static func origin(_ origin: String, withPrefix prefix: String) -> String? {
        guard let url = URL(string: origin), let host = url.host else { return nil }
        return "https://\(prefix).\(registrableDomain(of: host))"
    }

    static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    static func normalize(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return trimmed.isEmpty ? "/" : "/" + trimmed
    }

    static func parent(of path: String) -> String {
        let path = normalize(path)
        guard let slash = path.lastIndex(of: "/"), slash != path.startIndex else { return "/" }
        return String(path[..<slash])
    }

    static func name(of path: String) -> String {
        String(normalize(path).split(separator: "/").last ?? "")
    }

    static func join(_ parent: String, _ name: String) -> String {
        let parent = normalize(parent)
        return parent == "/" ? "/" + name : parent + "/" + name
    }

    static func jsonString(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes]) else { return "[]" }
        return String(decoding: data, as: UTF8.self)
    }

    static func md5Hex(_ data: Data) -> String {
        Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.~")

    static func percentEncode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? value
    }

    static func formEncode(_ fields: [(String, String)]) -> Data {
        Data(fields.map { "\(percentEncode($0.0))=\(percentEncode($0.1))" }.joined(separator: "&").utf8)
    }

    static func string(_ value: Any?) -> String? {
        switch value {
        case let string as String: return string
        case let number as NSNumber: return number.stringValue
        default: return nil
        }
    }

    static func int64(_ value: Any?) -> Int64? {
        switch value {
        case let number as NSNumber: return number.int64Value
        case let string as String: return Int64(string)
        default: return nil
        }
    }
}
