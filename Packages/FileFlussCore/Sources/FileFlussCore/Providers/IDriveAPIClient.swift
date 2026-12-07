import Foundation
import os
import CryptoKit

private let idriveLog = Logger(subsystem: "com.rana.FileFluss", category: "idrive")

/// What an account keeps of its IDrive sign-in.
public struct IDriveCredentials: Codable, Sendable, Equatable {
    /// The account token IDrive's web app keeps after a sign-in: a JWT that
    /// IDrive swaps for a newer one now and then, in a response header.
    public var accountToken: String
    /// The sign-in name (IDrive's usernames are email addresses).
    public var userName: String
    /// The EVS server holding the account's Cloud Drive, from the token.
    public var driveServer: String

    public init(accountToken: String, userName: String, driveServer: String) {
        self.accountToken = accountToken
        self.userName = userName
        self.driveServer = driveServer
    }
}

/// IDrive (idrive.com) — the Cloud Drive of a personal IDrive account, not
/// IDrive e2.
///
/// IDrive has no public API for it, so this speaks the interface of IDrive's
/// own web app. Sign-in happens on IDrive's login page (it has a captcha),
/// which leaves an account token behind; with it the client asks IDrive's
/// gateway for a Cloud Drive token and then talks to the account's EVS
/// server (`https://<server>/evs/v2/…`), which addresses everything by path.
///
/// The account token is renewed by IDrive itself: any gateway answer may
/// carry a newer one in its `authorization` or `x-reverse-access-tkn`
/// header, which then replaces the stored one.
public actor IDriveAPIClient {
    // MARK: - Hosts

    static let gateway = "https://www.idrive.com"
    /// IDrive's own login page, shown in FileFluss's sign-in window.
    public static let loginURL = URL(string: "https://www.idrive.com/idrive/login/loginForm")!
    /// Where the web app lives; reaching it means the sign-in is done.
    public static let webAppPathPrefix = "/app"

    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    /// Files up to this size go up in one request, the way the web app sends them.
    static let singleRequestLimit: Int64 = 1024 * 1024

    // MARK: - State

    public private(set) var credentials: IDriveCredentials
    private var credentialsDidChange: (@Sendable (IDriveCredentials) -> Void)?
    private var driveToken: String?
    private var inflightDriveToken: Task<String, Error>?
    private let session: URLSession

    public init(credentials: IDriveCredentials, session: URLSession? = nil) {
        self.credentials = credentials
        // The bearer token is set by hand; it mustn't follow a redirect elsewhere.
        self.session = session ?? .credentialSafe(configuration: Self.sessionConfiguration())
    }

    static func sessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.fileTransfer()
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        return configuration
    }

    public func setCredentialsDidChange(_ handler: @escaping @Sendable (IDriveCredentials) -> Void) {
        credentialsDidChange = handler
    }

    public func userDisplayName() -> String { credentials.userName }

    // MARK: - Sign-in

    /// Credentials from the token the login page left behind. The token
    /// names the account and its Cloud Drive server.
    public static func credentials(fromAccountToken token: String) throws -> IDriveCredentials {
        let token = bareToken(token)
        guard let claims = jwtClaims(token) else { throw CloudProviderError.invalidCredentials }
        guard let server = driveServer(in: claims) else {
            idriveLog.error("[IDrive] token has no drive server; claims: \(claims.keys.sorted().joined(separator: ","), privacy: .public)")
            throw CloudProviderError.commandFailed(L10n.text("IDrive didn't say which server holds your Cloud Drive."))
        }
        let name = ["username", "userName", "email", "emailId", "sub", "uid"]
            .lazy.compactMap { string(claims[$0]) }.first { !$0.isEmpty } ?? ""
        return IDriveCredentials(accountToken: token, userName: name, driveServer: server)
    }

    static func driveServer(in claims: [String: Any]) -> String? {
        guard let server = string(claims["driveServerAddress"])?.trimmingCharacters(in: .whitespaces),
              !server.isEmpty else { return nil }
        // A bare host; tolerate a scheme or trailing slash all the same.
        return server
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    /// When the account token runs out, if it says.
    public nonisolated static func expiry(ofAccountToken token: String) -> Date? {
        guard let claims = jwtClaims(bareToken(token)), let exp = int64(claims["exp"]) else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(exp))
    }

    // MARK: - Gateway (account token)

    /// A call to IDrive's gateway with the account token, handled the way
    /// the web app handles it: a newer token in the answer replaces the old
    /// one; "refresh in progress" (425) and "stale token" (410) are waited
    /// out; a logout (451) or a lasting 401 means signing in again.
    func gatewayGET(_ path: String) async throws -> Data {
        var retries = 0
        while true {
            var request = URLRequest(url: URL(string: Self.gateway + path)!)
            request.setValue("Bearer \(credentials.accountToken)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw CloudProviderError.invalidResponse }

            var renewed = false
            if let fresh = Self.renewedToken(in: http), fresh != credentials.accountToken {
                adoptAccountToken(fresh)
                renewed = true
            }
            let status = http.statusCode
            if (200...299).contains(status) { return data }
            if renewed, retries < 5 {
                retries += 1
                continue
            }

            let activeStatus = http.value(forHTTPHeaderField: "x-active-status")?.lowercased()
            let refreshStatus = http.value(forHTTPHeaderField: "x-refresh-status")?.lowercased()
            if status == 451, activeStatus == "logout" {
                idriveLog.info("[IDrive] gateway: signed out")
                throw CloudProviderError.notAuthenticated
            }
            if (status == 425 && refreshStatus == "in-progress") || (status == 410 && activeStatus == "stale-token") {
                guard retries < 5 else { throw CloudProviderError.notAuthenticated }
                retries += 1
                try await Task.sleep(nanoseconds: UInt64(500_000_000) << UInt64(retries))
                continue
            }
            if status == 401 {
                guard retries < 3 else { throw CloudProviderError.notAuthenticated }
                retries += 1
                try await Task.sleep(nanoseconds: UInt64(500_000_000) << UInt64(retries))
                continue
            }
            if status == 403, http.value(forHTTPHeaderField: "x-account-status") == "C" {
                throw CloudProviderError.commandFailed(L10n.text("This IDrive account has been cancelled."))
            }
            idriveLog.error("[IDrive] gateway HTTP \(status) for \(path, privacy: .public)")
            throw Self.mapHTTPStatus(status)
        }
    }

    static func renewedToken(in response: HTTPURLResponse) -> String? {
        for name in ["authorization", "x-reverse-access-tkn"] {
            if let value = response.value(forHTTPHeaderField: name) {
                let token = bareToken(value)
                if !token.isEmpty { return token }
            }
        }
        return nil
    }

    private func adoptAccountToken(_ token: String) {
        credentials.accountToken = token
        if let claims = Self.jwtClaims(token), let server = Self.driveServer(in: claims) {
            credentials.driveServer = server
        }
        idriveLog.info("[IDrive] account token renewed by IDrive")
        credentialsDidChange?(credentials)
    }

    /// The Cloud Drive token the EVS server wants, fetched once and again
    /// whenever the server calls it invalid. Concurrent callers share one fetch.
    private func currentDriveToken() async throws -> String {
        if let driveToken { return driveToken }
        if let inflightDriveToken { return try await inflightDriveToken.value }
        let task = Task { try await self.fetchDriveToken() }
        inflightDriveToken = task
        defer { inflightDriveToken = nil }
        let token = try await task.value
        driveToken = token
        return token
    }

    private func fetchDriveToken() async throws -> String {
        let data = try await gatewayGET("/auth/authenticate/cloud/token/drive")
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw CloudProviderError.invalidResponse
        }
        guard let token = Self.string(json["driveToken"]) ?? Self.string(json["token"]), !token.isEmpty else {
            idriveLog.error("[IDrive] no driveToken; fields: \(json.keys.sorted().joined(separator: ","), privacy: .public)")
            throw CloudProviderError.invalidResponse
        }
        if let server = Self.driveServer(in: json), server != credentials.driveServer {
            credentials.driveServer = server
            credentialsDidChange?(credentials)
        }
        return token
    }

    private func invalidateDriveToken(_ token: String) {
        if driveToken == token { driveToken = nil }
    }

    // MARK: - EVS (Cloud Drive)

    func evsURL(_ operation: String) -> URL {
        URL(string: "https://\(credentials.driveServer)/evs/v2/\(operation)")!
    }

    /// A form POST to the EVS server. `json=yes` and `sync_acc=yes` (Cloud
    /// Drive rather than a backup device) go with every call. An "INVALID
    /// TOKEN" answer fetches a new drive token and tries once more.
    func evs(_ operation: String, _ fields: [(String, String)], idempotent: Bool = true) async throws -> [String: Any] {
        let form = fields + [("json", "yes"), ("sync_acc", "yes")]
        for attempt in 0..<2 {
            let token = try await currentDriveToken()
            var request = URLRequest(url: evsURL(operation))
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded;charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.setValue(token, forHTTPHeaderField: "x-auth-token")
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            request.httpBody = Self.formEncode(form)
            let (data, http) = try await send(request, idempotent: idempotent)
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if let json, Self.isInvalidToken(json) {
                invalidateDriveToken(token)
                if attempt == 0 { continue }
                throw CloudProviderError.notAuthenticated
            }
            guard (200...299).contains(http.statusCode) else {
                if let json, let error = Self.evsError(json, path: Self.firstPath(fields)) { throw error }
                idriveLog.error("[IDrive] \(operation, privacy: .public) HTTP \(http.statusCode)")
                throw Self.mapHTTPStatus(http.statusCode)
            }
            guard let json else { throw CloudProviderError.invalidResponse }
            if let error = Self.evsError(json, path: Self.firstPath(fields)) {
                idriveLog.error("[IDrive] \(operation, privacy: .public): \(Self.string(json["desc"]) ?? "", privacy: .public)")
                throw error
            }
            return json
        }
        throw CloudProviderError.notAuthenticated
    }

    /// Retries what the network or a busy server lost, for calls that may run twice.
    private func send(_ request: URLRequest, idempotent: Bool) async throws -> (Data, HTTPURLResponse) {
        var delay: UInt64 = 1_000_000_000
        for attempt in 1... {
            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { throw CloudProviderError.invalidResponse }
                let busy = http.statusCode == 429 || (idempotent && [500, 502, 503, 504].contains(http.statusCode))
                if busy, attempt < 4 {
                    try await Task.sleep(nanoseconds: delay)
                    delay *= 2
                    continue
                }
                return (data, http)
            } catch let error as URLError where idempotent && attempt < 3 && Self.isTransient(error) {
                try await Task.sleep(nanoseconds: delay)
                delay *= 2
            }
        }
        throw CloudProviderError.invalidResponse
    }

    static func isTransient(_ error: URLError) -> Bool {
        [.timedOut, .networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed, .notConnectedToInternet]
            .contains(error.code)
    }

    static func isInvalidToken(_ json: [String: Any]) -> Bool {
        string(json["desc"])?.trimmingCharacters(in: .whitespaces).uppercased() == "INVALID TOKEN"
    }

    /// The error an EVS answer reports, if it reports one.
    static func evsError(_ json: [String: Any], path: String?) -> CloudProviderError? {
        guard string(json["message"])?.uppercased() == "ERROR" else { return nil }
        let desc = string(json["desc"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let upper = desc.uppercased()
        if upper == "OVER LIMIT" || upper.contains("QUOTA") { return .quotaExceeded }
        if upper == "INVALID TOKEN" { return .notAuthenticated }
        if upper.contains("NO SUCH") || upper.contains("NOT FOUND") || upper.contains("DOES NOT EXIST") || upper.contains("NOT EXIST") {
            return .notFound(path ?? desc)
        }
        return .commandFailed(desc.isEmpty ? L10n.text("IDrive reported an error.") : desc)
    }

    private static func firstPath(_ fields: [(String, String)]) -> String? {
        fields.first { $0.0 == "p" || $0.0 == "oldpath" }?.1
    }

    // MARK: - Listing

    public func listFolder(path: String) async throws -> [CloudFileItem] {
        let folder = Self.normalize(path)
        let json = try await evs("browseFolder", [("p", folder)])
        return try Self.listing(json, folder: folder)
    }

    static func listing(_ json: [String: Any], folder: String) throws -> [CloudFileItem] {
        guard let contents = json["contents"] else {
            // An empty folder may come without a list, but only in a
            // successful answer: anything else must not look like an empty folder.
            if string(json["message"])?.uppercased() == "SUCCESS" { return [] }
            throw CloudProviderError.unreadableListing
        }
        guard let items = contents as? [Any] else { throw CloudProviderError.unreadableListing }
        var result: [CloudFileItem] = []
        result.reserveCapacity(items.count)
        for raw in items {
            guard let item = raw as? [String: Any], let name = string(item["name"]), !name.isEmpty else {
                throw CloudProviderError.unreadableListing
            }
            // Entries with a `url` are links, not files that can be fetched.
            if let url = string(item["url"]), !url.isEmpty { continue }
            let isFolder = bool(item["is_dir"] as Any)
            let itemPath = join(folder, name)
            result.append(CloudFileItem(
                id: itemPath,
                name: name,
                path: itemPath,
                isDirectory: isFolder,
                size: isFolder ? 0 : (int64(item["size"]) ?? 0),
                modificationDate: date(item["lmd_web"]) ?? .distantPast,
                checksum: nil
            ))
        }
        return result
    }

    /// `lmd_web` is Unix time, in seconds or (13 digits) milliseconds.
    static func date(_ value: Any?) -> Date? {
        guard let number = int64(value), number > 0 else { return nil }
        let seconds = String(number).count >= 13 ? Double(number) / 1000 : Double(number)
        return Date(timeIntervalSince1970: seconds)
    }

    public func getFileMetadata(at path: String) async throws -> CloudFileItem {
        let path = Self.normalize(path)
        if path == "/" {
            return CloudFileItem(id: "/", name: "", path: "/", isDirectory: true, size: 0, modificationDate: .distantPast, checksum: nil)
        }
        let siblings = try await listFolder(path: Self.parent(of: path))
        guard let item = siblings.first(where: { $0.name == Self.name(of: path) }) else {
            throw CloudProviderError.notFound(path)
        }
        return item
    }

    public func folderSize(at path: String) async throws -> Int64 {
        let json = try await evs("getProperties", [("p", Self.normalize(path)), ("trash", "no"), ("device_id", "")])
        guard let size = Self.int64(json["size"]) else { throw CloudProviderError.invalidResponse }
        return size
    }

    public func storageQuota() async throws -> CloudStorageQuota? {
        let data = try await gatewayGET("/user-srvc/users/info/quota?t=cd")
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let used = Self.int64(json["syncUsedQuota"]) ?? Self.int64(json["usedQuota"])
        let total = Self.int64(json["syncMaxQuota"]) ?? Self.int64(json["maxQuota"])
        guard let used else { return nil }
        return CloudStorageQuota(usedBytes: used, totalBytes: (total ?? 0) > 0 ? total : nil)
    }

    // MARK: - Download

    public func downloadFile(remotePath: String, to localURL: URL, onBytes: ByteProgressHandler?) async throws {
        let path = Self.normalize(remotePath)
        for attempt in 0..<2 {
            let token = try await currentDriveToken()
            var components = URLComponents(url: evsURL("downloadFile"), resolvingAgainstBaseURL: false)!
            components.percentEncodedQuery = [("version", "0"), ("p", path), ("x-auth-token", token)]
                .map { "\(Self.percentEncode($0.0))=\(Self.percentEncode($0.1))" }
                .joined(separator: "&")
            var request = URLRequest(url: components.url!)
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            let (tempURL, response) = try await session.downloadReportingProgress(for: request, onBytes: onBytes)
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            // Failures come back as a small JSON answer instead of the file.
            // Only a small body is read to look for one: a longer JSON body
            // is the file itself and is placed like any other download.
            let isJSON = http?.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("json") == true
            let succeeded = (200...299).contains(status)
            let size = (try? FileChunkReader.size(of: tempURL)) ?? 0
            if (isJSON && size <= Self.errorAnswerLimit) || !succeeded {
                let data = Self.readPrefix(of: tempURL, upTo: Self.errorAnswerLimit)
                let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                // Gone once placed; otherwise it was only an answer.
                defer { try? FileManager.default.removeItem(at: tempURL) }
                if let json, Self.isInvalidToken(json) {
                    invalidateDriveToken(token)
                    if attempt == 0 { continue }
                    throw CloudProviderError.notAuthenticated
                }
                if let json, let error = Self.evsError(json, path: path) { throw error }
                if !succeeded {
                    idriveLog.error("[IDrive] download HTTP \(status)")
                    throw Self.mapHTTPStatus(status)
                }
                // A JSON file that really is a JSON file.
                try FileSystemService.placeDownload(from: tempURL, at: localURL)
                return
            }
            try FileSystemService.placeDownload(from: tempURL, at: localURL)
            return
        }
        throw CloudProviderError.notAuthenticated
    }

    /// The most of a download's body read into memory to look for an error
    /// answer. IDrive's are a few hundred bytes.
    static let errorAnswerLimit = 4096

    private static func readPrefix(of url: URL, upTo limit: Int) -> Data {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return Data() }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: limit)) ?? Data()
    }

    // MARK: - Upload

    /// The web app's upload: a session, then the file in chunks to the
    /// target folder, then a closing call with the file's MD5. Files up to
    /// 1 MB go in a single request. Uploading over an existing file makes
    /// a new version of it.
    public func uploadFile(from localURL: URL, to remotePath: String, onBytes: ByteProgressHandler?) async throws {
        let path = Self.normalize(remotePath)
        let folder = Self.parent(of: path)
        let name = Self.name(of: path)
        let attributes = try FileManager.default.attributesOfItem(atPath: localURL.path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let modified = (attributes[.modificationDate] as? Date) ?? Date()
        let lmd = String(Int64(modified.timeIntervalSince1970 * 1000))
        let checksum = try Self.md5Hex(of: localURL)

        let sessionJSON = try await evsSession(name: name, size: size)
        let sessionID = Self.string(sessionJSON["upload_session_id"]) ?? ""

        let common: [(String, String)] = [("file_name", name), ("p", folder), ("json", "yes"), ("lmd", lmd), ("file_size", String(size))]
        if size <= Self.singleRequestLimit {
            let data = try Data(contentsOf: localURL)
            try await uploadChunk(fieldsBefore: [("chunk", "0"), ("totalChunks", "1")],
                                  file: data, fileName: name, fieldsAfter: common + [("total_checksum", checksum)])
            onBytes?(size)
            return
        }

        guard !sessionID.isEmpty else {
            idriveLog.error("[IDrive] upload_session without an id")
            throw CloudProviderError.invalidResponse
        }
        let chunkSize = Self.chunkSize(for: size)
        let chunks = Int((size + chunkSize - 1) / chunkSize)
        let handle = try FileHandle(forReadingFrom: localURL)
        defer { try? handle.close() }
        for index in 0..<chunks {
            try Task.checkCancellation()
            try handle.seek(toOffset: UInt64(Int64(index) * chunkSize))
            let data = try handle.read(upToCount: Int(chunkSize)) ?? Data()
            try await uploadChunk(
                fieldsBefore: [("chunk", String(index)), ("totalChunks", String(chunks)), ("upload_session_id", sessionID)],
                file: data, fileName: name, fieldsAfter: common
            )
            onBytes?(Int64(data.count))
        }
        try await uploadChunk(
            fieldsBefore: [("chunk", String(chunks)), ("totalChunks", String(chunks)), ("upload_session_id", sessionID)],
            file: nil, fileName: name,
            fieldsAfter: common + [("total_checksum", checksum), ("close_session", "true")]
        )
    }

    /// The web app's chunk sizes: 1 MB, 4 MB above 16 MB, 16 MB above 96 MB.
    static func chunkSize(for size: Int64) -> Int64 {
        if Double(size) / 6_291_456 > 16 { return 16 * 1024 * 1024 }
        if Double(size) / 4_194_304 > 4 { return 4 * 1024 * 1024 }
        return 1024 * 1024
    }

    private func evsSession(name: String, size: Int64) async throws -> [String: Any] {
        try await evs("upload_session", [("file_name", name), ("file_size", String(size))], idempotent: false)
    }

    /// The pause before a chunk is sent again, unless the server asks for
    /// another. Short under test.
    static var chunkRetryPause: TimeInterval { ChunkRetry.policy.baseDelay * 2 }

    /// One multipart request to `upload`. Without `file` the field still
    /// goes along, as the web app sends it on the closing call.
    private func uploadChunk(fieldsBefore: [(String, String)], file: Data?, fileName: String, fieldsAfter: [(String, String)]) async throws {
        for attempt in 0..<3 {
            let token = try await currentDriveToken()
            let boundary = "FileFluss-\(UUID().uuidString)"
            let body = Self.multipartBody(boundary: boundary, before: fieldsBefore, file: file, fileName: fileName, after: fieldsAfter)
            var request = URLRequest(url: evsURL("upload"))
            request.httpMethod = "POST"
            request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            request.setValue(token, forHTTPHeaderField: "x-auth-token")
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            request.timeoutInterval = 300
            let data: Data
            let http: HTTPURLResponse
            do {
                let (responseData, response) = try await session.uploadReportingProgress(for: request, body: body, onBytes: nil)
                guard let httpResponse = response as? HTTPURLResponse else { throw CloudProviderError.invalidResponse }
                (data, http) = (responseData, httpResponse)
            } catch let error as URLError where attempt < 2 && Self.isTransient(error) {
                try await ChunkRetry.pause(Self.chunkRetryPause)
                continue
            }
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if let json, Self.isInvalidToken(json) {
                invalidateDriveToken(token)
                if attempt < 2 { continue }
                throw CloudProviderError.notAuthenticated
            }
            // A 5xx, a 429 or a timeout answer: send the chunk again — after
            // the Retry-After a 429/503 asks for, if it says.
            if ChunkRetry.isTransient(status: http.statusCode), attempt < 2 {
                let asked = [429, 503].contains(http.statusCode)
                    ? http.value(forHTTPHeaderField: "Retry-After").flatMap { ChunkRetry.retryAfterSeconds($0) }
                    : nil
                try await ChunkRetry.pause(min(max(asked ?? Self.chunkRetryPause, 0), ChunkRetry.policy.maxDelay))
                continue
            }
            if http.statusCode == 413 { throw CloudProviderError.fileTooLarge(fileBytes: 0, providerLimitBytes: nil) }
            if let json, let error = Self.evsError(json, path: fileName) { throw error }
            guard (200...299).contains(http.statusCode) else { throw Self.mapHTTPStatus(http.statusCode) }
            guard let json, Self.string(json["message"])?.uppercased() == "SUCCESS" else {
                idriveLog.error("[IDrive] upload answered without SUCCESS")
                throw CloudProviderError.commandFailed(L10n.text("IDrive didn't accept the upload."))
            }
            return
        }
        throw CloudProviderError.commandFailed(L10n.text("IDrive didn't accept the upload."))
    }

    static func multipartBody(boundary: String, before: [(String, String)], file: Data?, fileName: String, after: [(String, String)]) -> Data {
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        before.forEach { field($0.0, $0.1) }
        if let file {
            let quoted = fileName.replacingOccurrences(of: "\"", with: "%22").replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(quoted)\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8))
            body.append(file)
            body.append(Data("\r\n".utf8))
        } else {
            field("file", "null")
        }
        after.forEach { field($0.0, $0.1) }
        body.append(Data("--\(boundary)--\r\n".utf8))
        return body
    }

    static func md5Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var md5 = Insecure.MD5()
        while let data = try handle.read(upToCount: 4 * 1024 * 1024), !data.isEmpty {
            md5.update(data: data)
        }
        return md5.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Changes

    public func createFolder(at path: String) async throws {
        let path = Self.normalize(path)
        guard path != "/" else { return }
        do {
            _ = try await evs("createFolder", [("p", Self.parent(of: path)), ("foldername", Self.name(of: path))], idempotent: false)
        } catch CloudProviderError.commandFailed(let message) where message.uppercased().contains("EXIST") {
            // Already there.
        }
    }

    public func deleteItem(at path: String) async throws {
        let path = Self.normalize(path)
        guard path != "/" else { throw CloudProviderError.commandFailed(L10n.text("The root folder can't be deleted.")) }
        // Goes to IDrive's trash.
        let json = try await evs("deleteFile", [("trash", "no"), ("p", Self.deletePath(path))], idempotent: false)
        try Self.checkItemResults(json, path: path)
    }

    /// The web app names what it deletes as its folder path plus "/" with
    /// the leading slash dropped, plus the name: "A/b.txt", but "/b.txt" at the top.
    static func deletePath(_ path: String) -> String {
        String((parent(of: path) + "/").dropFirst()) + name(of: path)
    }

    public func renameItem(at path: String, to newName: String) async throws {
        let path = Self.normalize(path)
        let target = Self.join(Self.parent(of: path), newName)
        guard target != path else { return }
        let json = try await evs("renameFileFolder", [("oldpath", path), ("newpath", target)], idempotent: false)
        try Self.checkItemResults(json, path: path)
    }

    public func moveItem(at path: String, toPath newPath: String) async throws {
        let source = Self.normalize(path)
        let target = Self.normalize(newPath)
        guard source != target else { return }
        let targetFolder = Self.parent(of: target)
        if targetFolder != Self.parent(of: source) {
            let json = try await evs("move", [("p", targetFolder), ("fileFolderPaths", source)], idempotent: false)
            try Self.checkItemResults(json, path: source)
        }
        if Self.name(of: target) != Self.name(of: source) {
            try await renameItem(at: Self.join(targetFolder, Self.name(of: source)), to: Self.name(of: target))
        }
    }

    public func copyItem(at path: String, toPath newPath: String) async throws {
        let source = Self.normalize(path)
        let target = Self.normalize(newPath)
        let targetFolder = Self.parent(of: target)
        guard targetFolder != Self.parent(of: source) || Self.name(of: target) != Self.name(of: source) else { return }
        if targetFolder == Self.parent(of: source) {
            // IDrive copies under the same name, which here is taken.
            throw CloudProviderError.notImplemented
        }
        let json = try await evs("copyPasteFileFolder", [("p", targetFolder), ("fileFolderPaths", source)], idempotent: false)
        try Self.checkItemResults(json, path: source)
        if Self.name(of: target) != Self.name(of: source) {
            try await renameItem(at: Self.join(targetFolder, Self.name(of: source)), to: Self.name(of: target))
        }
    }

    /// Calls on several items answer per item in `contents`.
    static func checkItemResults(_ json: [String: Any], path: String) throws {
        guard let items = json["contents"] as? [[String: Any]] else { return }
        for item in items where string(item["result"])?.uppercased() == "ERROR" {
            let desc = string(item["desc"]) ?? ""
            if let error = evsError(["message": "ERROR", "desc": desc], path: path) { throw error }
        }
    }

    // MARK: - Paths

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
        let path = normalize(path)
        guard let slash = path.lastIndex(of: "/") else { return path }
        return String(path[path.index(after: slash)...])
    }

    static func join(_ parent: String, _ name: String) -> String {
        let parent = normalize(parent)
        return parent == "/" ? "/" + name : parent + "/" + name
    }

    // MARK: - Helpers

    static func mapHTTPStatus(_ status: Int) -> CloudProviderError {
        switch status {
        case 401: return .notAuthenticated
        case 403: return .unauthorized
        case 404: return .notFound(L10n.text("Resource not found"))
        case 429: return .rateLimited
        default: return .serverError(status)
        }
    }

    static func bareToken(_ value: String) -> String {
        var token = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if token.lowercased().hasPrefix("bearer ") { token = String(token.dropFirst(7)) }
        // localStorage values sometimes arrive JSON-quoted.
        if token.hasPrefix("\""), token.hasSuffix("\""), token.count >= 2 { token = String(token.dropFirst().dropLast()) }
        return token.trimmingCharacters(in: .whitespaces)
    }

    static func jwtClaims(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 { payload += "=" }
        guard let data = Data(base64Encoded: payload) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// RFC 3986's unreserved characters.
    static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    static func percentEncode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? value
    }

    static func formEncode(_ fields: [(String, String)]) -> Data {
        Data(fields.map { "\(percentEncode($0.0))=\(percentEncode($0.1))" }.joined(separator: "&").utf8)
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
        if let text = value as? String { return ["1", "true", "yes"].contains(text.lowercased()) }
        return false
    }
}
