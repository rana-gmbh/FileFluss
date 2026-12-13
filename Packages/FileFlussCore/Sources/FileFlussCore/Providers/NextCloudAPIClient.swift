import Foundation
import os

private let nextCloudLog = Logger(subsystem: "com.rana.FileFluss", category: "nextCloud")

public struct NextCloudCredentials: Codable, Sendable {
    public let serverURL: String
    public let username: String
    public let appPassword: String
    public let displayName: String
}

public actor NextCloudAPIClient {
    let credentials: NextCloudCredentials
    private let session: URLSession
    private let davBaseURL: String

    public init(credentials: NextCloudCredentials) {
        self.credentials = credentials
        let config = URLSessionConfiguration.fileTransfer()
        // Basic auth is set by hand; it mustn't follow a redirect elsewhere.
        self.session = .credentialSafe(configuration: config)

        let base = credentials.serverURL.hasSuffix("/")
            ? String(credentials.serverURL.dropLast())
            : credentials.serverURL
        self.davBaseURL = "\(base)/remote.php/dav/files/\(credentials.username)"
    }

    private var authHeader: String {
        let cred = "\(credentials.username):\(credentials.appPassword)"
        let encoded = Data(cred.utf8).base64EncodedString()
        return "Basic \(encoded)"
    }

    // MARK: - Authentication & User Info

    // MARK: - Login Flow v2 (Browser-based)

    /// Result of `prepareLoginFlowV2(serverURL:)`: the login URL the host
    /// must open in a browser (macOS: NSWorkspace; iOS: SFSafariViewController)
    /// and a closure that polls the server-side handshake until the user
    /// finishes signing in. Splitting prepare from open-and-poll lets each
    /// platform drive its own browser surface without a BrowserOpener shim
    /// — iOS needs a UIKit sheet, not a fire-and-forget URL open.
    public struct NextCloudLoginFlowV2: Sendable {
        public let loginURL: URL
        public let poll: @Sendable () async throws -> NextCloudCredentials
    }

    /// Kicks off NextCloud's "Login Flow v2" — the server-side standard
    /// for getting an app-password without making the user manually
    /// create one in the web UI. POSTs to `/index.php/login/v2` and
    /// returns the user-facing login URL plus a poll closure. The poll
    /// closure hits the `poll.endpoint` every 3 s until the user finishes
    /// signing in (server hands back a freshly-minted app-password) or
    /// the 5-minute deadline expires. We never see the user's real
    /// password; 2FA is handled entirely by the browser.
    /// See https://docs.nextcloud.com/server/latest/developer_manual/client_apis/LoginFlow/index.html
    public static func prepareLoginFlowV2(serverURL: String) async throws -> NextCloudLoginFlowV2 {
        let normalized = normalizeServerURL(serverURL)
        guard let initURL = URL(string: "\(normalized)/index.php/login/v2") else {
            throw CloudProviderError.invalidResponse
        }

        var initRequest = URLRequest(url: initURL)
        initRequest.httpMethod = "POST"
        initRequest.setValue("FileFluss", forHTTPHeaderField: "User-Agent")
        initRequest.setValue("application/json", forHTTPHeaderField: "Accept")

        let (initData, initResponse) = try await URLSession.credentialSafe.data(for: initRequest)
        guard let initHTTP = initResponse as? HTTPURLResponse else { throw CloudProviderError.invalidResponse }
        guard (200...299).contains(initHTTP.statusCode) else {
            let body = String(data: initData, encoding: .utf8) ?? ""
            nextCloudLog.error("[NextCloud] Login flow init failed: HTTP \(initHTTP.statusCode) body=\(body.prefix(300))")
            if initHTTP.statusCode == 404 {
                throw CloudProviderError.commandFailed(L10n.text("This Nextcloud server doesn't expose Login Flow v2. Use the App Password sign-in option instead."))
            }
            throw Self.mapHTTPError(statusCode: initHTTP.statusCode)
        }

        let flow = try JSONDecoder().decode(NextCloudLoginFlowInit.self, from: initData)
        guard let loginURL = URL(string: flow.login),
              let pollURL = URL(string: flow.poll.endpoint) else {
            throw CloudProviderError.invalidResponse
        }

        let token = flow.poll.token
        let pollClosure: @Sendable () async throws -> NextCloudCredentials = {
            // Poll every 3 seconds. NextCloud's docs recommend ≥ 5 s but
            // 3 s gives the snappiest UX without hammering the server.
            // Cap at 5 minutes — beyond that the user has wandered off.
            let pollInterval: UInt64 = 3 * 1_000_000_000
            let deadline = Date().addingTimeInterval(5 * 60)

            while Date() < deadline {
                if Task.isCancelled { throw CancellationError() }
                try await Task.sleep(nanoseconds: pollInterval)

                var pollRequest = URLRequest(url: pollURL)
                pollRequest.httpMethod = "POST"
                pollRequest.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                pollRequest.setValue("application/json", forHTTPHeaderField: "Accept")
                pollRequest.setValue("FileFluss", forHTTPHeaderField: "User-Agent")
                let bodyStr = "token=\(token)"
                pollRequest.httpBody = bodyStr.data(using: .utf8)

                let (pollData, pollResponse) = try await URLSession.credentialSafe.data(for: pollRequest)
                guard let pollHTTP = pollResponse as? HTTPURLResponse else { continue }

                if pollHTTP.statusCode == 200 {
                    let result = try JSONDecoder().decode(NextCloudLoginFlowResult.self, from: pollData)
                    let displayName = (try? await fetchDisplayName(
                        serverURL: result.server,
                        username: result.loginName,
                        appPassword: result.appPassword
                    )) ?? result.loginName
                    nextCloudLog.info("[NextCloud] Login Flow v2 succeeded for \(displayName)")
                    return NextCloudCredentials(
                        serverURL: normalizeServerURL(result.server),
                        username: result.loginName,
                        appPassword: result.appPassword,
                        displayName: displayName
                    )
                }
                if pollHTTP.statusCode == 404 {
                    // Still pending — user hasn't finished the browser flow.
                    continue
                }
                nextCloudLog.error("[NextCloud] Login Flow v2 poll failed: HTTP \(pollHTTP.statusCode)")
                throw Self.mapHTTPError(statusCode: pollHTTP.statusCode)
            }

            throw CloudProviderError.commandFailed(L10n.text("Timed out waiting for browser sign-in."))
        }

        return NextCloudLoginFlowV2(loginURL: loginURL, poll: pollClosure)
    }

    /// Thin wrapper for macOS callers that don't want to drive the
    /// browser surface themselves: prepare → BrowserOpener.open → poll.
    public static func startLoginFlowV2(serverURL: String) async throws -> NextCloudCredentials {
        let flow = try await prepareLoginFlowV2(serverURL: serverURL)
        await MainActor.run { BrowserOpener.open(flow.loginURL) }
        return try await flow.poll()
    }

    /// One-shot user-info fetch used by Login Flow v2 to pull a real
    /// display name. Mirrors the legacy `authenticate` path but takes
    /// already-known credentials and just reads the OCS user endpoint.
    private static func fetchDisplayName(serverURL: String, username: String, appPassword: String) async throws -> String {
        let base = normalizeServerURL(serverURL)
        guard let url = URL(string: "\(base)/ocs/v1.php/cloud/user") else { return username }
        var request = URLRequest(url: url)
        let cred = "\(username):\(appPassword)"
        let encoded = Data(cred.utf8).base64EncodedString()
        request.setValue("Basic \(encoded)", forHTTPHeaderField: "Authorization")
        request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.credentialSafe.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            return username
        }
        return parseDisplayName(from: data) ?? username
    }

    private static func normalizeServerURL(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasSuffix("/") { s.removeLast() }
        if !s.lowercased().hasPrefix("http://") && !s.lowercased().hasPrefix("https://") {
            s = "https://\(s)"
        }
        return s
    }

    public static func authenticate(serverURL: String, username: String, appPassword: String) async throws -> NextCloudCredentials {
        let base = serverURL.hasSuffix("/") ? String(serverURL.dropLast()) : serverURL
        let ocsURL = URL(string: "\(base)/ocs/v1.php/cloud/user")!

        var request = URLRequest(url: ocsURL)
        let cred = "\(username):\(appPassword)"
        let encoded = Data(cred.utf8).base64EncodedString()
        request.setValue("Basic \(encoded)", forHTTPHeaderField: "Authorization")
        request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await URLSession.credentialSafe.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CloudProviderError.invalidResponse
        }

        if http.statusCode == 401 {
            throw CloudProviderError.invalidCredentials
        }
        guard (200...299).contains(http.statusCode) else {
            nextCloudLog.error("[NextCloud] User info failed: HTTP \(http.statusCode)")
            throw CloudProviderError.serverError(http.statusCode)
        }

        let displayName = parseDisplayName(from: data) ?? username
        nextCloudLog.info("[NextCloud] Authenticated as \(displayName)")

        return NextCloudCredentials(
            serverURL: base,
            username: username,
            appPassword: appPassword,
            displayName: displayName
        )
    }

    public func userDisplayName() -> String {
        credentials.displayName
    }

    /// NextCloud's `/ocs/v1.php/cloud/user` OCS endpoint returns the
    /// signed-in user's quota in the same XML response we already use
    /// for the display name. The `<quota>` block contains `<used>`,
    /// `<total>`, and `<quota>` (configured limit: -3 means "default",
    /// > 0 means a hard bytes cap). When `total <= 0` (admin
    /// unlimited quotas) we surface used-only.
    public func storageQuota() async throws -> CloudStorageQuota? {
        let url = URL(string: "\(credentials.serverURL)/ocs/v1.php/cloud/user")!
        var request = URLRequest(url: url)
        let cred = "\(credentials.username):\(credentials.appPassword)"
        let encoded = Data(cred.utf8).base64EncodedString()
        request.setValue("Basic \(encoded)", forHTTPHeaderField: "Authorization")
        request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        request.setValue("application/xml", forHTTPHeaderField: "Accept")

        let (data, response) = try await URLSession.credentialSafe.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            return nil
        }
        return Self.parseQuota(from: data)
    }

    private static func parseQuota(from data: Data) -> CloudStorageQuota? {
        let parser = OCSQuotaParser()
        let xmlParser = XMLParser(data: data)
        xmlParser.delegate = parser
        xmlParser.parse()
        guard let used = parser.used else { return nil }
        let total = (parser.total ?? 0) > 0 ? parser.total : nil
        return CloudStorageQuota(usedBytes: used, totalBytes: total)
    }

    // MARK: - Share links

    /// OCS share API response. We ask for `?format=json` so this stays a
    /// small Decodable instead of another XMLParser delegate.
    private struct OCSShareEnvelope: Decodable {
        struct OCS: Decodable {
            struct Meta: Decodable {
                let statuscode: Int
                let message: String?
            }
            struct ShareData: Decodable {
                let url: String?
                let token: String?
                /// Nextcloud returns "" for no expiry, "YYYY-MM-DD HH:MM:SS" otherwise.
                let expiration: String?
            }
            let meta: Meta
            let data: ShareData?
        }
        let ocs: OCS
    }

    /// Creates a public link share (`shareType=3`).
    ///
    /// Admins can disable link shares entirely, and can *enforce* a
    /// password or an expiry date — in which case the server rejects a
    /// request that omits them. We surface the OCS `message` verbatim so
    /// the user sees the server's own reason rather than a generic error.
    public func createShareLink(at path: String, options: ShareLinkOptions) async throws -> CloudShareLink {
        guard let url = URL(string: "\(credentials.serverURL)/ocs/v2.php/apps/files_sharing/api/v1/shares?format=json") else {
            throw CloudProviderError.invalidResponse
        }

        var form: [(String, String)] = [
            ("path", path),
            ("shareType", "3"),
        ]
        if let password = options.password, !password.isEmpty {
            form.append(("password", password))
        }
        if let expiry = options.expiry {
            let fmt = DateFormatter()
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.timeZone = TimeZone(secondsFromGMT: 0)
            fmt.dateFormat = "yyyy-MM-dd"
            form.append(("expireDate", fmt.string(from: expiry)))
        }
        if !options.allowDownload {
            // Share attribute added in NC 26: hides the download button.
            form.append(("attributes", #"[{"scope":"permissions","key":"download","value":false}]"#))
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        // Mandatory for every OCS call — without it the server answers 401.
        request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = Data(Self.formEncode(form).utf8)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw CloudProviderError.invalidResponse }

        let envelope = try? JSONDecoder().decode(OCSShareEnvelope.self, from: data)
        // OCS reports failures inside the body with HTTP 200 as often as not,
        // so check the OCS status code, not just the HTTP one.
        let ocsStatus = envelope?.ocs.meta.statuscode
        guard let envelope, ocsStatus == 100 || ocsStatus == 200 else {
            if let message = envelope?.ocs.meta.message, !message.isEmpty {
                throw CloudProviderError.commandFailed(message)
            }
            throw Self.mapHTTPError(statusCode: http.statusCode)
        }
        guard let link = envelope.ocs.data?.url, let shareURL = URL(string: link) else {
            throw CloudProviderError.invalidResponse
        }

        // `/s/<token>/download` streams the file itself.
        let direct = options.allowDownload ? URL(string: link + "/download") : nil

        return CloudShareLink(
            url: shareURL,
            directDownloadURL: direct,
            expiresAt: Self.parseShareExpiry(envelope.ocs.data?.expiration),
            hasPassword: !(options.password ?? "").isEmpty
        )
    }

    /// One entry of the OCS share list. `id` comes back as a JSON string on
    /// most releases and as a number on a few, and `share_type` the other way
    /// round, so both are decoded leniently — a type mismatch here would
    /// otherwise sink the whole lookup.
    private struct OCSShareEntry: Decodable {
        let id: String
        /// 3 is the public link share; 0/1/… are user and group shares, which
        /// the same endpoint returns for the same path.
        let shareType: Int
        let url: String?
        let token: String?
        /// "" or null when the link never expires.
        let expiration: String?
        /// Non-empty (a hash on current releases) while the link is password
        /// protected, null once the password is cleared.
        let password: String?
        /// Permission bitmask. Echoed back unchanged on update so a folder
        /// link that allows uploads isn't quietly downgraded to read-only.
        let permissions: Int?
        /// A JSON *string* carrying the share attributes, e.g.
        /// `[{"scope":"permissions","key":"download","value":false}]`.
        let attributes: String?

        private enum CodingKeys: String, CodingKey {
            case id, url, token, expiration, password, permissions, attributes
            case shareType = "share_type"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            if let raw = try? c.decode(String.self, forKey: .id) {
                id = raw
            } else {
                id = String(try c.decode(Int.self, forKey: .id))
            }
            if let raw = try? c.decode(Int.self, forKey: .shareType) {
                shareType = raw
            } else {
                shareType = Int((try? c.decode(String.self, forKey: .shareType)) ?? "") ?? -1
            }
            url = try? c.decode(String.self, forKey: .url)
            token = try? c.decode(String.self, forKey: .token)
            expiration = try? c.decode(String.self, forKey: .expiration)
            password = try? c.decode(String.self, forKey: .password)
            permissions = (try? c.decode(Int.self, forKey: .permissions))
                ?? (try? c.decode(String.self, forKey: .permissions)).flatMap { Int($0) }
            attributes = try? c.decode(String.self, forKey: .attributes)
        }
    }

    /// OCS wraps every answer in `{"ocs":{"meta":…,"data":…}}`. `data` is an
    /// array for the share *list* and a bare object for a single share (what
    /// PUT answers with), so both shapes are accepted and flattened to
    /// `shares`.
    private struct OCSShareListEnvelope: Decodable {
        let statuscode: Int
        let message: String?
        let shares: [OCSShareEntry]

        private enum Root: String, CodingKey { case ocs }
        private enum OCSKeys: String, CodingKey { case meta, data }
        private enum MetaKeys: String, CodingKey { case statuscode, message }

        init(from decoder: Decoder) throws {
            let root = try decoder.container(keyedBy: Root.self)
            let ocs = try root.nestedContainer(keyedBy: OCSKeys.self, forKey: .ocs)
            let meta = try ocs.nestedContainer(keyedBy: MetaKeys.self, forKey: .meta)
            if let raw = try? meta.decode(Int.self, forKey: .statuscode) {
                statuscode = raw
            } else {
                statuscode = Int((try? meta.decode(String.self, forKey: .statuscode)) ?? "") ?? -1
            }
            message = try? meta.decode(String.self, forKey: .message)
            if let list = try? ocs.decode([OCSShareEntry].self, forKey: .data) {
                shares = list
            } else if let single = try? ocs.decode(OCSShareEntry.self, forKey: .data) {
                shares = [single]
            } else {
                shares = []
            }
        }
    }

    /// The public link this path already has, or nil when it has none.
    public func existingShareLink(at path: String) async throws -> CloudShareLink? {
        guard let share = try await publicLinkShare(at: path) else { return nil }
        return try Self.shareLink(from: share)
    }

    /// Changes an existing link's password, expiry and download permission in
    /// place. The URL is preserved — Nextcloud keeps the share's token.
    public func updateShareLink(at path: String, options: ShareLinkOptions) async throws -> CloudShareLink {
        guard let share = try await publicLinkShare(at: path) else {
            throw CloudProviderError.commandFailed(
                L10n.text("This file has no public link to update. Create one first.")
            )
        }
        guard let url = URL(string: "\(credentials.serverURL)/ocs/v2.php/apps/files_sharing/api/v1/shares/\(share.id)?format=json") else {
            throw CloudProviderError.invalidResponse
        }

        // An *empty* value is how OCS clears a field, so both are always sent:
        // leaving `password` out would keep the existing password, which is the
        // opposite of what "remove the password" has to do. Same for expiry.
        var form: [(String, String)] = [
            ("password", options.password ?? ""),
            ("expireDate", options.expiry.map(Self.ocsExpireDate) ?? ""),
            // The share's own bitmask rather than a constant: updating a folder
            // link's password must not strip its upload permission.
            ("permissions", String(share.permissions ?? 1)),
        ]
        if !options.allowDownload {
            form.append(("attributes", #"[{"scope":"permissions","key":"download","value":false}]"#))
        } else if Self.downloadDisabled(attributes: share.attributes) {
            // Re-enabling download only needs saying when the link currently
            // has the attribute — and its presence proves the server
            // understands it (NC 26+), so nothing older gets an unknown field.
            form.append(("attributes", #"[{"scope":"permissions","key":"download","value":true}]"#))
        }

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = Data(Self.formEncode(form).utf8)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw CloudProviderError.invalidResponse }

        let envelope = try? JSONDecoder().decode(OCSShareListEnvelope.self, from: data)
        let ocsStatus = envelope?.statuscode
        guard let envelope, ocsStatus == 100 || ocsStatus == 200 else {
            nextCloudLog.error("[NextCloud] share update failed: HTTP \(http.statusCode), OCS \(ocsStatus ?? -1)")
            if let message = envelope?.message, !message.isEmpty {
                throw CloudProviderError.commandFailed(message)
            }
            throw Self.mapHTTPError(statusCode: http.statusCode)
        }

        if let updated = envelope.shares.first, updated.url != nil {
            return try Self.shareLink(from: updated)
        }
        // A few releases answer PUT with an empty `data`. Re-read the share
        // rather than guessing what the server actually applied.
        guard let fresh = try await publicLinkShare(at: path) else {
            throw CloudProviderError.invalidResponse
        }
        return try Self.shareLink(from: fresh)
    }

    /// Withdraws the public link. Deliberately not an error when the path has
    /// no link: the caller's goal — "this file is not shared" — already holds.
    public func removeShareLink(at path: String) async throws {
        guard let share = try await publicLinkShare(at: path) else {
            nextCloudLog.info("[NextCloud] removeShareLink: no public link on that path, nothing to withdraw")
            return
        }
        guard let url = URL(string: "\(credentials.serverURL)/ocs/v2.php/apps/files_sharing/api/v1/shares/\(share.id)?format=json") else {
            throw CloudProviderError.invalidResponse
        }

        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw CloudProviderError.invalidResponse }

        let envelope = try? JSONDecoder().decode(OCSShareListEnvelope.self, from: data)
        let ocsStatus = envelope?.statuscode
        guard ocsStatus == 100 || ocsStatus == 200 else {
            nextCloudLog.error("[NextCloud] share delete failed: HTTP \(http.statusCode), OCS \(ocsStatus ?? -1)")
            if let message = envelope?.message, !message.isEmpty {
                throw CloudProviderError.commandFailed(message)
            }
            throw Self.mapHTTPError(statusCode: http.statusCode)
        }
    }

    /// The `share_type == 3` (public link) share for `path`, or nil when the
    /// file has none. A path can carry several shares — user, group, link —
    /// and only the link one is ours. An unshared file is a *success* with an
    /// empty `data` array; a 404 means the file itself is unknown, which stays
    /// an error.
    private func publicLinkShare(at path: String) async throws -> OCSShareEntry? {
        let query = Self.formEncode([("path", path), ("reshares", "false"), ("format", "json")])
        guard let url = URL(string: "\(credentials.serverURL)/ocs/v2.php/apps/files_sharing/api/v1/shares?\(query)") else {
            throw CloudProviderError.invalidResponse
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        // Mandatory for every OCS call — without it the server answers 401.
        request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw CloudProviderError.invalidResponse }

        let envelope = try? JSONDecoder().decode(OCSShareListEnvelope.self, from: data)
        let ocsStatus = envelope?.statuscode
        guard let envelope, ocsStatus == 100 || ocsStatus == 200 else {
            nextCloudLog.error("[NextCloud] share lookup failed: HTTP \(http.statusCode), OCS \(ocsStatus ?? -1)")
            if let message = envelope?.message, !message.isEmpty {
                throw CloudProviderError.commandFailed(message)
            }
            throw Self.mapHTTPError(statusCode: http.statusCode)
        }
        return envelope.shares.first { $0.shareType == 3 }
    }

    private static func shareLink(from share: OCSShareEntry, note: String? = nil) throws -> CloudShareLink {
        guard let link = share.url, let shareURL = URL(string: link) else {
            throw CloudProviderError.invalidResponse
        }
        // `/s/<token>/download` streams the file itself, and is pointless on a
        // link whose download button the share attributes switched off.
        let allowsDownload = !downloadDisabled(attributes: share.attributes)
        return CloudShareLink(
            url: shareURL,
            directDownloadURL: allowsDownload ? URL(string: link + "/download") : nil,
            expiresAt: parseShareExpiry(share.expiration),
            hasPassword: !(share.password ?? "").isEmpty,
            note: note
        )
    }

    /// True when the share carries the NC 26+ attribute that hides the
    /// download button. The attribute list is a JSON string inside the JSON
    /// body, so it's matched textually rather than decoded twice.
    private static func downloadDisabled(attributes raw: String?) -> Bool {
        guard let raw, !raw.isEmpty else { return false }
        let compact = raw.replacingOccurrences(of: " ", with: "")
        return compact.contains(#""key":"download""#) && compact.contains(#""value":false"#)
    }

    /// Nextcloud takes a plain `yyyy-MM-dd` for `expireDate`, in UTC.
    private static func ocsExpireDate(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "yyyy-MM-dd"
        return fmt.string(from: date)
    }

    private static func parseShareExpiry(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return fmt.date(from: raw)
    }

    private static func formEncode(_ pairs: [(String, String)]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return pairs.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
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
        request.httpBody = propfindBody.data(using: .utf8)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CloudProviderError.invalidResponse
        }

        guard http.statusCode == 207 else {
            nextCloudLog.error("[NextCloud] PROPFIND \(path) → HTTP \(http.statusCode)")
            throw Self.mapHTTPError(statusCode: http.statusCode)
        }

        // Same as the generic WebDAV client: the folder's own entry goes by
        // path, not by position (#64). Nextcloud happens to send it first
        // and with a displayname, so this was safe here — but it is the
        // same latent bug, one server-side change away.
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

        let (tempURL, response) = try await session.downloadReportingProgress(for: request, onBytes: onBytes)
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
        try Self.checkName(remotePath)
        let davPath = buildDAVPath(remotePath)
        guard let url = URL(string: davPath) else {
            throw CloudProviderError.invalidResponse
        }

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")

        // Nextcloud honors X-OC-Mtime to preserve the client's modification
        // time. Unix epoch seconds.
        if let modDate = (try? FileManager.default.attributesOfItem(atPath: localURL.path)[.modificationDate]) as? Date {
            request.setValue("\(Int64(modDate.timeIntervalSince1970))", forHTTPHeaderField: "X-OC-Mtime")
        }

        // Streamed from disk rather than read into memory first: a 1.5 GB
        // video was a 1.5 GB allocation before a byte went out.
        let (data, response) = try await session.uploadReportingProgress(for: request, fromFile: localURL, onBytes: onBytes)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            let bodyStr = String(data: data, encoding: .utf8) ?? ""
            nextCloudLog.error("[NextCloud] Upload failed: HTTP \(status): \(bodyStr.prefix(500))")
            if let sizeError = CloudProviderError.sizeLimitError(forStatus: status, localFile: localURL) {
                throw sizeError
            }
            throw Self.mapHTTPError(statusCode: status)
        }
    }

    public func setModificationDate(at remotePath: String, to date: Date) async throws {
        // NextCloud / ownCloud support setting mtime via the proprietary
        // PROPPATCH on the `getlastmodified` property. Provides Finder-
        // style mtime preservation when the file came from outside the
        // X-OC-Mtime upload path (e.g. cross-cloud server-side copies).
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
        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            // Don't throw — the operation that called us only uses `try?`
            // and the file is otherwise fine. Silently succeed.
            return
        }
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

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) || http.statusCode == 204 else {
            let http = response as? HTTPURLResponse
            let bodyStr = String(data: data, encoding: .utf8) ?? ""
            nextCloudLog.error("[NextCloud] DELETE \(path) → HTTP \(http?.statusCode ?? 0): \(bodyStr.prefix(500))")
            throw Self.mapHTTPError(statusCode: http?.statusCode ?? 0)
        }
    }

    public func createFolder(at path: String) async throws {
        try Self.checkName(path)
        let davPath = buildDAVPath(path)
        guard let url = URL(string: davPath) else {
            throw CloudProviderError.invalidResponse
        }

        var request = URLRequest(url: url)
        request.httpMethod = "MKCOL"
        request.setValue(authHeader, forHTTPHeaderField: "Authorization")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CloudProviderError.invalidResponse
        }
        if (200...299).contains(http.statusCode) || http.statusCode == 201 {
            return
        }
        // 405 Method Not Allowed typically means the collection already exists.
        // WebDAV MKCOL is spec'd to return 405 when the resource is already present,
        // so treat it as idempotent success (matches WebDAV/MEGA/Google Drive behaviour).
        if http.statusCode == 405 {
            nextCloudLog.info("[NextCloud] MKCOL \(path) → HTTP 405 (folder already exists, treating as success)")
            return
        }
        let bodyStr = String(data: data, encoding: .utf8) ?? ""
        nextCloudLog.error("[NextCloud] MKCOL \(path) → HTTP \(http.statusCode): \(bodyStr.prefix(500))")
        throw Self.mapHTTPError(statusCode: http.statusCode)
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

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) || http.statusCode == 201 else {
            let http = response as? HTTPURLResponse
            let bodyStr = String(data: data, encoding: .utf8) ?? ""
            nextCloudLog.error("[NextCloud] \(method) \(path) → \(newPath) → HTTP \(http?.statusCode ?? 0): \(bodyStr.prefix(500))")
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
        request.httpBody = propfindBody.data(using: .utf8)

        let (data, response) = try await session.data(for: request)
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

    // MARK: - Search

    public func searchFiles(query: String, path: String?) async throws -> [CloudFileItem] {
        let searchPath = path ?? "/"
        let davPath = buildDAVPath(searchPath)
        guard let url = URL(string: davPath) else {
            throw CloudProviderError.invalidResponse
        }

        let searchBody = """
        <?xml version="1.0" encoding="UTF-8"?>
        <d:searchrequest xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:nc="http://nextcloud.org/ns">
            <d:basicsearch>
                <d:select>
                    <d:prop>
                        <d:getlastmodified/>
                        <d:getcontentlength/>
                        <d:getcontenttype/>
                        <d:resourcetype/>
                        <d:displayname/>
                        <oc:checksums/>
                        <oc:size/>
                    </d:prop>
                </d:select>
                <d:from>
                    <d:scope>
                        <d:href>\(davPath)</d:href>
                        <d:depth>infinity</d:depth>
                    </d:scope>
                </d:from>
                <d:where>
                    <d:like>
                        <d:prop><d:displayname/></d:prop>
                        <d:literal>%\(query)%</d:literal>
                    </d:like>
                </d:where>
                <d:limit>
                    <d:nresults>100</d:nresults>
                </d:limit>
            </d:basicsearch>
        </d:searchrequest>
        """

        var request = URLRequest(url: url)
        request.httpMethod = "SEARCH"
        request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        request.setValue("application/xml", forHTTPHeaderField: "Content-Type")
        request.httpBody = searchBody.data(using: .utf8)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CloudProviderError.invalidResponse
        }

        guard http.statusCode == 207 else {
            nextCloudLog.error("[NextCloud] SEARCH \(searchPath) → HTTP \(http.statusCode)")
            throw Self.mapHTTPError(statusCode: http.statusCode)
        }

        return try WebDAVResponseParser.parse(data: data, basePath: davBaseURL, requestPath: searchPath)
    }

    // MARK: - Previews

    /// A preview the server renders itself, through the same endpoint the
    /// Nextcloud web UI uses (`core/Controller/PreviewController.php`,
    /// `GET /index.php/core/preview.png`). It takes the path relative to the
    /// user's folder, which is exactly what our items carry, so no extra
    /// PROPFIND for a file id is needed. Nil when the server has no preview
    /// for the file: it answers 404 for a type no preview provider handles
    /// (videos without ffmpeg, say), 400 for arguments it rejects, and 403
    /// for a share that doesn't allow viewing the content.
    public func thumbnail(path: String, maxPixelSize: Int) async throws -> Data? {
        let edge = Self.previewEdge(forMaxPixelSize: maxPixelSize)
        guard let url = Self.previewURL(serverURL: credentials.serverURL, path: path, edge: edge) else {
            throw CloudProviderError.invalidResponse
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        // index.php routes open a login session for a Basic-auth request and
        // hand back its cookies. Keeping them would make every later WebDAV
        // call ride on that session as well as on the app password, so the
        // preview calls stay cookie-free like the rest of the client.
        request.httpShouldHandleCookies = false

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CloudProviderError.invalidResponse
        }
        switch http.statusCode {
        case 200:
            // A server that bounced us to its login page would answer 200
            // with HTML; that is no preview either.
            guard !data.isEmpty, http.mimeType?.hasPrefix("image/") ?? false else { return nil }
            return data
        case 400, 403, 404:
            return nil
        default:
            throw Self.mapHTTPError(statusCode: http.statusCode)
        }
    }

    /// Nextcloud keeps every preview it renders, one file per requested
    /// size, so asking for a few fixed sizes lets all gallery tile sizes
    /// share them instead of filling the server's preview folder with one
    /// copy per pixel count. The caller scales the result down.
    static func previewEdge(forMaxPixelSize maxPixelSize: Int) -> Int {
        switch maxPixelSize {
        case ...256: return 256
        case ...512: return 512
        default: return 1024
        }
    }

    /// `a=1` keeps the aspect ratio (the server crops to the box otherwise),
    /// and `forceIcon=0` makes the server check up front whether it can
    /// preview the type at all and say 404 rather than try.
    static func previewURL(serverURL: String, path: String, edge: Int) -> URL? {
        let base = serverURL.hasSuffix("/") ? String(serverURL.dropLast()) : serverURL
        guard var components = URLComponents(string: "\(base)/index.php/core/preview.png") else { return nil }
        let file = path.hasPrefix("/") ? path : "/" + path
        components.queryItems = [
            URLQueryItem(name: "file", value: file),
            URLQueryItem(name: "x", value: String(edge)),
            URLQueryItem(name: "y", value: String(edge)),
            URLQueryItem(name: "a", value: "1"),
            URLQueryItem(name: "forceIcon", value: "0"),
        ]
        // URLComponents leaves `+` alone, and PHP reads a bare `+` in a query
        // as a space, so "a+b.jpg" would name a file that isn't there.
        components.percentEncodedQuery = components.percentEncodedQuery?
            .replacingOccurrences(of: "+", with: "%2B")
        return components.url
    }

    // MARK: - Private

    /// Nextcloud refuses names with a line break or another control
    /// character, and depending on the web server says so with a bare 404,
    /// which read as "Item not found". Said plainly, before sending a byte.
    public static func checkName(_ path: String) throws {
        let name = (path as NSString).lastPathComponent
        if name.unicodeScalars.contains(where: isControl) {
            throw CloudProviderError.commandFailed(L10n.text("NextCloud doesn't accept line breaks or other control characters in names."))
        }
    }

    /// `name` as NextCloud accepts it: each run of line breaks and other
    /// control characters becomes one space, and the ends are trimmed.
    /// "Report\n.docx" goes up as "Report .docx". A copy uses this so the
    /// file still arrives; a sync doesn't, because the two names would then
    /// never match and it would upload the file again every time.
    public static func acceptableName(_ name: String) -> String {
        guard name.unicodeScalars.contains(where: isControl) else { return name }
        var scalars = String.UnicodeScalarView()
        // True right after a space that stands in for control characters:
        // spaces around it merge into it, spaces elsewhere stay as they are.
        var inGap = false
        for scalar in name.unicodeScalars {
            if isControl(scalar) {
                if !inGap {
                    if scalars.last != " " { scalars.append(" ") }
                    inGap = true
                }
            } else if scalar == " ", inGap {
                continue
            } else {
                scalars.append(scalar)
                inGap = false
            }
        }
        let cleaned = String(scalars).trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? "_" : cleaned
    }

    private static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value < 0x20 || scalar.value == 0x7F
    }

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

    private var propfindBody: String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:nc="http://nextcloud.org/ns">
            <d:prop>
                <d:getlastmodified/>
                <d:getcontentlength/>
                <d:getcontenttype/>
                <d:resourcetype/>
                <d:displayname/>
                <oc:checksums/>
                <oc:size/>
            </d:prop>
        </d:propfind>
        """
    }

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

    /// Parse display name from NextCloud OCS XML response.
    private static func parseDisplayName(from data: Data) -> String? {
        let parser = OCSDisplayNameParser()
        let xmlParser = XMLParser(data: data)
        xmlParser.delegate = parser
        xmlParser.parse()
        let name = parser.displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let name, !name.isEmpty { return name }
        return nil
    }
}

// MARK: - OCS Display Name Parser

private final class OCSDisplayNameParser: NSObject, XMLParserDelegate, @unchecked Sendable {
    var displayName: String?
    private var currentElement = ""
    private var currentText = ""

    public func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        currentElement = elementName
        currentText = ""
    }

    public func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    public func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        if elementName == "displayname" {
            displayName = currentText
        }
    }
}

/// Pulls `<used>` and `<total>` out of the `<quota>` block returned by
/// `ocs/v1.php/cloud/user`. We only capture elements nested under
/// `<quota>` so a stray `<total>` somewhere else in the document can't
/// confuse the parser.
private final class OCSQuotaParser: NSObject, XMLParserDelegate, @unchecked Sendable {
    var used: Int64?
    var total: Int64?
    private var inQuota = false
    private var currentElement = ""
    private var currentText = ""

    public func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        if elementName == "quota" { inQuota = true }
        currentElement = elementName
        currentText = ""
    }

    public func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    public func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        if inQuota {
            let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            switch elementName {
            case "used": used = Int64(trimmed)
            case "total": total = Int64(trimmed)
            case "quota":
                // Closing the outer wrapper — stop capturing.
                inQuota = false
            default: break
            }
        }
    }
}

// MARK: - Login Flow v2 response types

private struct NextCloudLoginFlowInit: Decodable {
    struct Poll: Decodable {
        let token: String
        let endpoint: String
    }
    let poll: Poll
    let login: String
}

private struct NextCloudLoginFlowResult: Decodable {
    let server: String
    let loginName: String
    let appPassword: String
}
