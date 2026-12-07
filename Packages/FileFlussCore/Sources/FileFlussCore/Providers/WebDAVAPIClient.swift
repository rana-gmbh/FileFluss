import Foundation
import os

private let webDAVLog = Logger(subsystem: "com.rana.FileFluss", category: "webDAV")

public struct WebDAVCredentials: Codable, Sendable {
    let serverURL: String
    let username: String
    let password: String
    let displayName: String
    /// Trust the server's certificate even when it doesn't chain to a
    /// system CA — NAS boxes ship with self-signed ones. Optional so
    /// credentials saved before the option existed still decode.
    var allowSelfSignedCertificate: Bool? = nil
}

/// URLSession delegate that preserves the Authorization header on same-host redirects.
/// WebDAV servers often redirect (e.g. /path → /path/) and URLSession strips auth headers by default.
///
/// With a `trust` it also accepts that one host's certificate when it
/// doesn't chain to a system CA, for servers the user said use a
/// self-signed certificate — the certificate pinned for it, or the first one
/// seen. Every other host is evaluated normally.
private final class WebDAVSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let trust: SelfSignedTrust?

    init(trust: SelfSignedTrust? = nil) {
        self.trust = trust
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard let trust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        let (disposition, credential) = trust.disposition(for: challenge)
        completionHandler(disposition, credential)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        var redirected = request
        if CredentialScope.allows(request.url, for: task.originalRequest?.url) {
            if let auth = task.originalRequest?.value(forHTTPHeaderField: "Authorization") {
                redirected.setValue(auth, forHTTPHeaderField: "Authorization")
            }
        } else {
            redirected.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        completionHandler(redirected)
    }
}

public actor WebDAVAPIClient {
    let credentials: WebDAVCredentials
    private let session: URLSession
    private let sessionDelegate: WebDAVSessionDelegate
    /// The certificate pin for "Allow self-signed certificate"; nil without it.
    private let trust: SelfSignedTrust?
    let davBaseURL: String

    /// `trust` pins the server's certificate when the account allows a
    /// self-signed one. Without it such an account trusts the first
    /// certificate this client sees, and remembers it for no longer.
    public init(credentials: WebDAVCredentials, trust: SelfSignedTrust? = nil) {
        self.credentials = credentials
        var trust = trust
        if trust == nil, credentials.allowSelfSignedCertificate == true, let host = URL(string: credentials.serverURL)?.host {
            trust = SelfSignedTrust(host: host, pin: nil)
        }
        self.trust = trust
        self.sessionDelegate = WebDAVSessionDelegate(trust: trust)
        let config = URLSessionConfiguration.fileTransfer()
        self.session = URLSession(configuration: config, delegate: sessionDelegate, delegateQueue: nil)

        var base = credentials.serverURL
        if base.hasSuffix("/") { base = String(base.dropLast()) }
        self.davBaseURL = base
    }

    /// Names a refused certificate change in a request's failure.
    private func checked<T>(_ body: () async throws -> T) async throws -> T {
        try await withCertificateCheck(trust, body)
    }

    private var authHeader: String {
        let cred = "\(credentials.username):\(credentials.password)"
        let encoded = Data(cred.utf8).base64EncodedString()
        return "Basic \(encoded)"
    }

    // MARK: - Authentication

    public static func authenticate(
        serverURL: String,
        username: String,
        password: String,
        allowSelfSignedCertificate: Bool = false,
        trust: SelfSignedTrust? = nil
    ) async throws -> WebDAVCredentials {
        var base = serverURL
        if base.hasSuffix("/") { base = String(base.dropLast()) }

        let cred = "\(username):\(password)"
        let encoded = Data(cred.utf8).base64EncodedString()
        var trust = trust
        if trust == nil, allowSelfSignedCertificate, let host = URL(string: base)?.host {
            trust = SelfSignedTrust(host: host, pin: nil)
        }
        let authDelegate = WebDAVSessionDelegate(trust: trust)
        let authSession = URLSession(configuration: .default, delegate: authDelegate, delegateQueue: nil)

        // Try the user-provided URL first, then common WebDAV sub-paths
        let candidates = [base, "\(base)/webdav", "\(base)/remote.php/dav/files/\(username)", "\(base)/dav"]

        var workingBase: String?
        var lastStatusCode = 0

        for candidate in candidates {
            guard let url = URL(string: "\(candidate)/") else { continue }

            var request = URLRequest(url: url)
            request.httpMethod = "PROPFIND"
            request.setValue("Basic \(encoded)", forHTTPHeaderField: "Authorization")
            request.setValue("0", forHTTPHeaderField: "Depth")
            request.setValue("application/xml", forHTTPHeaderField: "Content-Type")
            request.httpBody = propfindBodyXML.data(using: .utf8)

            do {
                let (_, response) = try await authSession.data(for: request)
                guard let http = response as? HTTPURLResponse else { continue }
                lastStatusCode = http.statusCode

                if http.statusCode == 401 {
                    throw CloudProviderError.invalidCredentials
                }

                if http.statusCode == 207 {
                    // Verify this endpoint supports write operations via OPTIONS
                    var optionsReq = URLRequest(url: url)
                    optionsReq.httpMethod = "OPTIONS"
                    optionsReq.setValue("Basic \(encoded)", forHTTPHeaderField: "Authorization")
                    if let (_, optResp) = try? await authSession.data(for: optionsReq),
                       let optHTTP = optResp as? HTTPURLResponse,
                       let allow = optHTTP.value(forHTTPHeaderField: "Allow") ?? optHTTP.value(forHTTPHeaderField: "allow"),
                       allow.contains("MKCOL") {
                        workingBase = candidate
                        break
                    }
                    // If OPTIONS didn't confirm MKCOL, still record as fallback
                    if workingBase == nil {
                        workingBase = candidate
                    }
                }
            } catch let error as CloudProviderError {
                throw error
            } catch {
                continue
            }
        }

        guard let resolvedBase = workingBase else {
            if lastStatusCode == 401 {
                throw CloudProviderError.invalidCredentials
            }
            throw CloudProviderError.serverError(lastStatusCode)
        }
        base = resolvedBase

        webDAVLog.info("[WebDAV] Authenticated as \(username)")
        return WebDAVCredentials(
            serverURL: base,
            username: username,
            password: password,
            displayName: username,
            allowSelfSignedCertificate: allowSelfSignedCertificate ? true : nil
        )
    }

    public func userDisplayName() -> String {
        credentials.displayName
    }

    /// RFC 4331 quota properties on the root collection. Servers that
    /// don't implement RFC 4331 (some legacy WebDAV, certain
    /// appliances) return PROPFIND without these properties; we
    /// surface nil so the status bar simply omits the quota line.
    /// `quota-available-bytes` is FREE space, not the total — total =
    /// used + available.
    public func storageQuota() async throws -> CloudStorageQuota? {
        guard let url = URL(string: davBaseURL) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "PROPFIND"
        request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        request.setValue("0", forHTTPHeaderField: "Depth")
        request.setValue("application/xml", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.quotaPropfindBodyXML.data(using: .utf8)

        let (data, response) = try await checked { try await session.data(for: request) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 207 else {
            return nil
        }
        guard let parsed = Self.parseQuotaXML(data) else { return nil }
        return parsed
    }

    private static let quotaPropfindBodyXML = """
    <?xml version="1.0" encoding="utf-8"?>
    <D:propfind xmlns:D="DAV:">
      <D:prop>
        <D:quota-available-bytes/>
        <D:quota-used-bytes/>
      </D:prop>
    </D:propfind>
    """

    /// Pulls `<D:quota-used-bytes>` and `<D:quota-available-bytes>` from
    /// the response. Returns nil when neither property is present
    /// (RFC 4331 unsupported by this server) so the caller can skip the
    /// quota line entirely.
    private static func parseQuotaXML(_ data: Data) -> CloudStorageQuota? {
        let parser = WebDAVQuotaParser()
        let xmlParser = XMLParser(data: data)
        xmlParser.delegate = parser
        xmlParser.parse()
        guard let used = parser.used else { return nil }
        let total: Int64?
        if let avail = parser.available {
            total = used + avail
        } else {
            total = nil
        }
        return CloudStorageQuota(usedBytes: used, totalBytes: total)
    }

    // MARK: - File Operations

    public func listFolder(path: String) async throws -> [CloudFileItem] {
        let davPath = buildDAVPath(path)
        guard let url = URL(string: davPath) else {
            throw CloudProviderError.invalidResponse
        }

        var request = URLRequest(url: url)
        request.httpMethod = "PROPFIND"
        request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        request.setValue("1", forHTTPHeaderField: "Depth")
        request.setValue("application/xml", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.propfindBodyXML.data(using: .utf8)

        let (data, response) = try await checked { try await session.data(for: request) }
        guard let http = response as? HTTPURLResponse else {
            throw CloudProviderError.invalidResponse
        }

        guard http.statusCode == 207 else {
            webDAVLog.error("[WebDAV] PROPFIND \(path) → HTTP \(http.statusCode)")
            throw Self.mapHTTPError(statusCode: http.statusCode)
        }

        // The folder's own entry is removed by path, not by position: it
        // is not always first, and is sometimes not there at all (#64).
        return try WebDAVResponseParser.children(data: data, basePath: davBaseURL, requestPath: path)
    }

    public func downloadFile(remotePath: String, to localURL: URL) async throws {
        try await downloadFile(remotePath: remotePath, to: localURL, onBytes: nil)
    }

    public func downloadFile(remotePath: String, to localURL: URL, onBytes: ByteProgressHandler?) async throws {
        let davPath = buildDAVPath(remotePath)
        guard let url = URL(string: davPath) else {
            throw CloudProviderError.invalidResponse
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(authHeader, forHTTPHeaderField: "Authorization")

        let (tempURL, response) = try await checked { try await session.downloadReportingProgress(for: request, onBytes: onBytes) }
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            try? FileManager.default.removeItem(at: tempURL)
            let http = response as? HTTPURLResponse
            throw Self.mapHTTPError(statusCode: http?.statusCode ?? 0)
        }
        try FileSystemService.placeDownload(from: tempURL, at: localURL)
    }

    public func uploadFile(from localURL: URL, to remotePath: String) async throws {
        try await uploadFile(from: localURL, to: remotePath, onBytes: nil)
    }

    public func uploadFile(from localURL: URL, to remotePath: String, onBytes: ByteProgressHandler?) async throws {
        let davPath = buildDAVPath(remotePath)
        guard let url = URL(string: davPath) else {
            throw CloudProviderError.invalidResponse
        }

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")

        // Many WebDAV servers (Nextcloud, ownCloud, Seafile, …) honor the
        // X-OC-Mtime header to preserve the client's modification time.
        // Servers that don't support it simply ignore it.
        if let modDate = (try? FileManager.default.attributesOfItem(atPath: localURL.path)[.modificationDate]) as? Date {
            request.setValue("\(Int64(modDate.timeIntervalSince1970))", forHTTPHeaderField: "X-OC-Mtime")
        }

        // Streamed from disk; see the Nextcloud client for why.
        let (data, response) = try await checked { try await session.uploadReportingProgress(for: request, fromFile: localURL, onBytes: onBytes) }
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            let bodyStr = String(data: data, encoding: .utf8) ?? ""
            webDAVLog.error("[WebDAV] Upload failed: HTTP \(status): \(bodyStr.prefix(500))")
            if let sizeError = CloudProviderError.sizeLimitError(forStatus: status, localFile: localURL) {
                throw sizeError
            }
            throw Self.mapHTTPError(statusCode: status)
        }
    }

    /// Sets the modification date via WebDAV PROPPATCH. Falls back silently
    /// if the server rejects the request — many WebDAV implementations
    /// don't permit setting `getlastmodified` (it's read-only in RFC 4918),
    /// but Nextcloud/ownCloud and a few others honor it as an extension.
    public func setModificationDate(at remotePath: String, to date: Date) async throws {
        let davPath = buildDAVPath(remotePath)
        guard let url = URL(string: davPath) else {
            throw CloudProviderError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "PROPPATCH"
        request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        request.setValue("application/xml", forHTTPHeaderField: "Content-Type")
        let httpDate = Self.rfc1123Formatter.string(from: date)
        let body = """
        <?xml version="1.0" encoding="utf-8" ?>
        <d:propertyupdate xmlns:d="DAV:">
          <d:set>
            <d:prop>
              <d:getlastmodified>\(httpDate)</d:getlastmodified>
            </d:prop>
          </d:set>
        </d:propertyupdate>
        """
        request.httpBody = body.data(using: .utf8)
        let (_, _) = try await checked { try await session.data(for: request) }
        // Best-effort: don't surface HTTP errors. Callers use `try?`.
    }

    private static let rfc1123Formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return f
    }()

    public func deleteItem(at path: String) async throws {
        let davPath = buildDAVPath(path)
        guard let url = URL(string: davPath) else {
            throw CloudProviderError.invalidResponse
        }

        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.setValue(authHeader, forHTTPHeaderField: "Authorization")

        let (data, response) = try await checked { try await session.data(for: request) }
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) || http.statusCode == 204 else {
            let http = response as? HTTPURLResponse
            let bodyStr = String(data: data, encoding: .utf8) ?? ""
            webDAVLog.error("[WebDAV] DELETE \(path) → HTTP \(http?.statusCode ?? 0): \(bodyStr.prefix(500))")
            throw Self.mapHTTPError(statusCode: http?.statusCode ?? 0)
        }
    }

    public func createFolder(at path: String) async throws {
        let davPath = buildDAVPath(path)

        // Try MKCOL with and without trailing slash — some servers require one or the other
        for candidate in [davPath, davPath + "/"] {
            guard let url = URL(string: candidate) else { continue }

            var request = URLRequest(url: url)
            request.httpMethod = "MKCOL"
            request.setValue(authHeader, forHTTPHeaderField: "Authorization")
            request.setValue("0", forHTTPHeaderField: "Content-Length")

            let (data, response) = try await checked { try await session.data(for: request) }
            guard let http = response as? HTTPURLResponse else {
                throw CloudProviderError.invalidResponse
            }
            if (200...299).contains(http.statusCode) {
                return
            }
            if http.statusCode == 405 || http.statusCode == 301 {
                continue
            }
            let bodyStr = String(data: data, encoding: .utf8) ?? ""
            webDAVLog.error("[WebDAV] MKCOL \(path) → HTTP \(http.statusCode): \(bodyStr.prefix(500))")
            throw Self.mapHTTPError(statusCode: http.statusCode)
        }
        // If both variants returned 405, the folder likely already exists
    }

    public func renameItem(at path: String, to newName: String) async throws {
        let parentPath = (path as NSString).deletingLastPathComponent
        let destinationPath = parentPath == "/" ? "/\(newName)" : "\(parentPath)/\(newName)"
        try await moveItem(at: path, toPath: destinationPath)
    }

    public func moveItem(at path: String, toPath newPath: String) async throws {
        try await davMoveOrCopy(method: "MOVE", from: path, toPath: newPath)
    }

    public func copyItem(at path: String, toPath newPath: String) async throws {
        try await davMoveOrCopy(method: "COPY", from: path, toPath: newPath)
    }

    private func davMoveOrCopy(method: String, from path: String, toPath newPath: String) async throws {
        let sourceDavPath = buildDAVPath(path)
        let destDavPath = buildDAVPath(newPath)

        guard let url = URL(string: sourceDavPath) else {
            throw CloudProviderError.invalidResponse
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        request.setValue(destDavPath, forHTTPHeaderField: "Destination")
        request.setValue("F", forHTTPHeaderField: "Overwrite")

        let (data, response) = try await checked { try await session.data(for: request) }
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) || http.statusCode == 201 else {
            let http = response as? HTTPURLResponse
            let bodyStr = String(data: data, encoding: .utf8) ?? ""
            webDAVLog.error("[WebDAV] \(method) \(path) → \(newPath) → HTTP \(http?.statusCode ?? 0): \(bodyStr.prefix(500))")
            throw Self.mapHTTPError(statusCode: http?.statusCode ?? 0)
        }
    }

    public func getFileInfo(at path: String) async throws -> CloudFileItem {
        let davPath = buildDAVPath(path)
        guard let url = URL(string: davPath) else {
            throw CloudProviderError.invalidResponse
        }

        var request = URLRequest(url: url)
        request.httpMethod = "PROPFIND"
        request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        request.setValue("0", forHTTPHeaderField: "Depth")
        request.setValue("application/xml", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.propfindBodyXML.data(using: .utf8)

        let (data, response) = try await checked { try await session.data(for: request) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 207 else {
            let http = response as? HTTPURLResponse
            throw Self.mapHTTPError(statusCode: http?.statusCode ?? 0)
        }

        let items = try WebDAVResponseParser.parse(data: data, basePath: davBaseURL, requestPath: path)
        guard let item = items.first else {
            throw CloudProviderError.notFound(path)
        }
        return item
    }

    public func folderSize(path: String) async throws -> Int64 {
        return try await calculateFolderSizeRecursively(path: path)
    }

    private func calculateFolderSizeRecursively(path: String) async throws -> Int64 {
        let items = try await listFolder(path: path)
        var total: Int64 = 0
        for item in items {
            if item.isDirectory {
                total += try await calculateFolderSizeRecursively(path: item.path)
            } else {
                total += item.size
            }
        }
        return total
    }

    // MARK: - Search (client-side filtering via recursive PROPFIND)

    public func searchFiles(query: String, path: String?) async throws -> [CloudFileItem] {
        let searchPath = path ?? "/"
        let allItems = try await listAllRecursively(path: searchPath)
        let lowered = query.lowercased()
        return allItems.filter { $0.name.lowercased().contains(lowered) }
    }

    private func listAllRecursively(path: String) async throws -> [CloudFileItem] {
        let items = try await listFolder(path: path)
        var result = items
        for item in items where item.isDirectory {
            let children = try await listAllRecursively(path: item.path)
            result.append(contentsOf: children)
        }
        return result
    }

    // MARK: - Private

    private func buildDAVPath(_ path: String) -> String {
        let cleanPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let encoded = cleanPath
            .split(separator: "/", omittingEmptySubsequences: true)
            .map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }
            .joined(separator: "/")
        if encoded.isEmpty {
            return "\(davBaseURL)/"
        }
        return "\(davBaseURL)/\(encoded)"
    }

    private static let propfindBodyXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <d:propfind xmlns:d="DAV:">
            <d:prop>
                <d:getlastmodified/>
                <d:getcontentlength/>
                <d:getcontenttype/>
                <d:resourcetype/>
                <d:displayname/>
            </d:prop>
        </d:propfind>
        """

    private static func mapHTTPError(statusCode: Int) -> CloudProviderError {
        switch statusCode {
        case 401: return .invalidCredentials
        case 403: return .unauthorized
        case 404: return .notFound(L10n.text("Resource not found"))
        case 409: return .serverError(409)
        case 429: return .rateLimited
        case 507: return .quotaExceeded
        default: return .serverError(statusCode)
        }
    }
}

/// RFC 4331 `quota-used-bytes` / `quota-available-bytes` parser. Matches
/// on the local element name only so any DAV namespace prefix the
/// server emits (`D:`, `d:`, `dav:`, none) parses correctly.
private final class WebDAVQuotaParser: NSObject, XMLParserDelegate, @unchecked Sendable {
    var used: Int64?
    var available: Int64?
    private var currentText = ""
    private var currentLocalName = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        currentLocalName = Self.localName(elementName)
        currentText = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        let local = Self.localName(elementName)
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        if local == "quota-used-bytes", let v = Int64(trimmed) {
            used = v
        } else if local == "quota-available-bytes", let v = Int64(trimmed) {
            available = v
        }
        _ = currentLocalName
    }

    private static func localName(_ qualified: String) -> String {
        if let colon = qualified.lastIndex(of: ":") {
            return String(qualified[qualified.index(after: colon)...])
        }
        return qualified
    }
}
