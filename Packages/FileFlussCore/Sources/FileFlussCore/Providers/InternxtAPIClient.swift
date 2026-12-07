import Foundation
import CryptoKit
import os

private let internxtLog = Logger(subsystem: "com.rana.FileFluss", category: "internxt")

/// Persisted, post-login secrets. The mnemonic is the master secret for file
/// content; we store it (like Filen's master keys) because every download must
/// re-derive per-file keys from it. `userId` is the network basic-auth password.
public struct InternxtCredentials: Codable, Sendable {
    public let email: String
    /// `newToken` JWT — bearer for every Drive (gateway) API call.
    public let token: String
    /// Decrypted BIP39 mnemonic — root of all file-content key derivation.
    public let mnemonic: String
    /// User's root storage bucket (hex). All file content lives here.
    public let bucket: String
    /// UUID of the user's Drive root folder — listings start here.
    public let rootFolderUuid: String
    /// Network basic-auth username.
    public let bridgeUser: String
    /// Network basic-auth password (hashed with SHA-256 per request).
    public let userId: String
}

// MARK: - Internxt API client
//
// Endpoints, transliterated from @internxt/cli + @internxt/sdk.
//   Drive (gateway, base = https://gateway.internxt.com/drive, Bearer token):
//     POST /auth/login                         { email } → { sKey, tfa }
//     POST /auth/login/access                  { email, password, tfa } → { newToken, user }
//     GET  /folders/content/{uuid}/folders/    ?offset&limit → { folders: [...] }
//     GET  /folders/content/{uuid}/files/      ?offset&limit → { files: [...] }
//     POST /folders                            { plainName, parentFolderUuid }
//     DELETE /folders/{uuid}  •  /files/{uuid}
//     PUT  /folders/{uuid}/meta  •  /files/{uuid}/meta   { plainName }
//     PATCH /folders/{uuid}  •  /files/{uuid}            { destinationFolder }
//     GET  /users/usage  (storage quota)
//   Network (base = https://gateway.internxt.com/network, Basic auth):
//     GET  /buckets/{bucket}/files/{fileId}/info   (x-api-version: 2) → download links
public actor InternxtAPIClient {
    private let driveAPI = "https://gateway.internxt.com/drive"
    private let networkAPI = "https://gateway.internxt.com/network"
    private let clientName = "drive-web"
    private let clientVersion = "1.0.0"

    public private(set) var credentials: InternxtCredentials
    private let session: URLSession

    /// Internxt is UUID-addressed, not path-addressed. Cache resolved nodes so
    /// repeat navigations don't re-walk the tree.
    private var nodeCache: [String: Node]

    struct Node {
        let uuid: String
        let isFolder: Bool
        let fileId: String?   // network file id (files only)
        let bucket: String?
        let size: Int64
        let type: String?     // extension (files only)
    }

    /// The pause unit between retries (0.6 s, 1.2 s, …). Tests shorten it.
    private let retryDelayNanos: UInt64

    public init(credentials: InternxtCredentials) {
        self.init(credentials: credentials, session: URLSession(configuration: .fileTransfer()))
    }

    /// Tests hand in a session whose requests they answer themselves.
    init(credentials: InternxtCredentials, session: URLSession, retryDelayNanos: UInt64 = 600_000_000) {
        self.credentials = credentials
        self.session = session
        self.retryDelayNanos = retryDelayNanos
        self.nodeCache = ["/": Node(uuid: credentials.rootFolderUuid, isFolder: true, fileId: nil, bucket: nil, size: 0, type: nil)]
    }

    // MARK: - Authentication

    /// Two-step login: fetch the encrypted salt, hash the password against it,
    /// exchange for tokens, then locally decrypt the mnemonic with the password.
    public static func login(email: String, password: String, twoFactorCode: String) async throws -> InternxtCredentials {
        let driveAPI = "https://gateway.internxt.com/drive"
        let session = URLSession(configuration: .default)

        // 1. securityDetails → encrypted salt.
        let saltBody = try JSONSerialization.data(withJSONObject: ["email": email])
        let (saltData, saltResp) = try await Self.send(session, "\(driveAPI)/auth/login", method: "POST", body: saltBody, bearer: nil)
        guard (saltResp as? HTTPURLResponse).map({ (200...299).contains($0.statusCode) }) == true else {
            throw CloudProviderError.invalidCredentials
        }
        struct SecurityDetails: Decodable { let sKey: String; let tfa: Bool? }
        let security = try JSONDecoder().decode(SecurityDetails.self, from: saltData)

        // 2. Derive the wrapped password hash.
        guard let passwordHash = InternxtCrypto.encryptPasswordHash(password: password, encryptedSalt: security.sKey) else {
            throw CloudProviderError.invalidCredentials
        }

        // 3. login/access → tokens + user. 2FA required iff securityDetails said so.
        var accessPayload: [String: Any] = ["email": email, "password": passwordHash]
        let code = twoFactorCode.trimmingCharacters(in: .whitespacesAndNewlines)
        if security.tfa == true {
            guard !code.isEmpty else { throw CloudProviderError.twoFactorRequired }
            accessPayload["tfa"] = code
        } else if !code.isEmpty {
            accessPayload["tfa"] = code
        }
        let accessBody = try JSONSerialization.data(withJSONObject: accessPayload)
        let (accessData, accessResp) = try await Self.send(session, "\(driveAPI)/auth/login/access", method: "POST", body: accessBody, bearer: nil)
        guard let http = accessResp as? HTTPURLResponse else { throw CloudProviderError.invalidResponse }
        guard (200...299).contains(http.statusCode) else {
            if http.statusCode == 401 { throw CloudProviderError.twoFactorRequired }
            internxtLog.error("[Internxt] login/access HTTP \(http.statusCode)")
            throw CloudProviderError.invalidCredentials
        }

        struct AccessResponse: Decodable {
            let newToken: String
            let user: User
            struct User: Decodable {
                let email: String
                let mnemonic: String
                let bucket: String
                let bridgeUser: String
                let userId: String
                let rootFolderId: String
            }
        }
        let access = try JSONDecoder().decode(AccessResponse.self, from: accessData)

        // 4. Decrypt the mnemonic with the plaintext password.
        guard let mnemonic = InternxtCrypto.decryptMnemonic(access.user.mnemonic, password: password) else {
            internxtLog.error("[Internxt] mnemonic decrypt failed")
            throw CloudProviderError.invalidCredentials
        }

        internxtLog.info("[Internxt] Authenticated as \(access.user.email, privacy: .public)")
        return InternxtCredentials(
            email: access.user.email,
            token: access.newToken,
            mnemonic: mnemonic,
            bucket: access.user.bucket,
            rootFolderUuid: access.user.rootFolderId,
            bridgeUser: access.user.bridgeUser,
            userId: access.user.userId
        )
    }

    public func userDisplayName() -> String { credentials.email }

    // MARK: - Listing

    public func listFolder(path: String) async throws -> [CloudFileItem] {
        let node = try await resolve(path)
        guard node.isFolder else { throw CloudProviderError.notFound(path) }

        var items: [CloudFileItem] = []
        // Names seen in this listing, used at the end to drop cached
        // children that have since gone.
        var listedNames: Set<String> = []

        // Subfolders (paginated).
        struct FolderPage: Decodable {
            let folders: [Entry]
            struct Entry: Decodable { let uuid: String; let plainName: String?; let name: String?; let updatedAt: String? }
        }
        var offset = 0
        while true {
            let data = try await driveGet("/folders/content/\(node.uuid)/folders/?offset=\(offset)&limit=50")
            let page = try JSONDecoder().decode(FolderPage.self, from: data)
            for f in page.folders {
                let name = f.plainName ?? f.name ?? "Untitled"
                let childPath = path == "/" ? "/\(name)" : "\(path)/\(name)"
                listedNames.insert(name)
                nodeCache[childPath] = Node(uuid: f.uuid, isFolder: true, fileId: nil, bucket: nil, size: 0, type: nil)
                items.append(CloudFileItem(id: "d\(f.uuid)", name: name, path: childPath, isDirectory: true,
                                           size: 0, modificationDate: Self.parseDate(f.updatedAt), checksum: nil))
            }
            if page.folders.count < 50 { break }
            offset += 50
        }

        // Files (paginated).
        struct FilePage: Decodable {
            let files: [Entry]
            struct Entry: Decodable {
                let uuid: String
                let fileId: String?
                let bucket: String?
                let plainName: String?
                let name: String?
                let type: String?
                let size: StringOrInt?
                let updatedAt: String?
            }
        }
        offset = 0
        while true {
            let data = try await driveGet("/folders/content/\(node.uuid)/files/?offset=\(offset)&limit=50")
            let page = try JSONDecoder().decode(FilePage.self, from: data)
            for f in page.files {
                let base = f.plainName ?? f.name ?? "Untitled"
                let ext = f.type ?? ""
                let name = ext.isEmpty ? base : "\(base).\(ext)"
                let childPath = path == "/" ? "/\(name)" : "\(path)/\(name)"
                listedNames.insert(name)
                let size = f.size?.int64Value ?? 0
                nodeCache[childPath] = Node(uuid: f.uuid, isFolder: false, fileId: f.fileId, bucket: f.bucket, size: size, type: ext)
                items.append(CloudFileItem(id: "f\(f.uuid)", name: name, path: childPath, isDirectory: false,
                                           size: size, modificationDate: Self.parseDate(f.updatedAt), checksum: nil))
            }
            if page.files.count < 50 { break }
            offset += 50
        }

        // Both pages are in, so this listing is complete and authoritative
        // for this level: whatever is still cached here and wasn't listed
        // no longer exists.
        nodeCache.retainPathChildren(of: path, named: listedNames)

        return items
    }

    // MARK: - Download

    public func downloadFile(remotePath: String, to localURL: URL, onBytes: ByteProgressHandler?) async throws {
        let node = try await resolve(remotePath)
        guard !node.isFolder, let fileId = node.fileId, let bucket = node.bucket else {
            throw CloudProviderError.notFound(remotePath)
        }

        // 1. Network download links.
        struct DownloadInfo: Decodable {
            let index: String
            let shards: [Shard]
            let size: Int64?
            struct Shard: Decodable { let index: Int; let url: String }
        }
        let infoData = try await networkRequest("/buckets/\(bucket)/files/\(fileId)/info", method: "GET", body: nil, apiVersion2: true)
        let info = try JSONDecoder().decode(DownloadInfo.self, from: infoData)

        guard let index = InternxtCrypto.hexDecode(info.index), index.count >= 16,
              let key = InternxtCrypto.generateFileKey(mnemonic: credentials.mnemonic, bucketIdHex: bucket, index: index) else {
            throw CloudProviderError.invalidResponse
        }
        let iv = index.prefix(16)

        // 2. Pull every shard (in order) to disk and decrypt it (AES-256-CTR,
        // one keystream across all shards) a piece at a time onto the end
        // of a staging file. The ciphertext used to be collected whole and
        // then decrypted whole: about twice the file's size in memory.
        var shardURLs: [URL] = []
        let plainURL = StagingLocation.downloadStagingFile()
        defer { for url in shardURLs { try? FileManager.default.removeItem(at: url) } }
        do {
            for shard in info.shards.sorted(by: { $0.index < $1.index }) {
                guard let url = URL(string: shard.url) else { throw CloudProviderError.invalidResponse }
                let (shardURL, resp) = try await session.downloadReportingProgress(for: URLRequest(url: url), onBytes: onBytes)
                shardURLs.append(shardURL)
                guard (resp as? HTTPURLResponse).map({ (200...299).contains($0.statusCode) }) == true else {
                    throw CloudProviderError.serverError((resp as? HTTPURLResponse)?.statusCode ?? 0)
                }
            }
            try await Self.decryptShards(shardURLs, to: plainURL, key: Data(key), iv: Data(iv))
            // 3. Move it into place.
            try FileSystemService.placeDownload(from: plainURL, at: localURL)
        } catch {
            try? FileManager.default.removeItem(at: plainURL)
            throw error
        }
    }

    /// Decrypts the shards, in order and as one keystream, a piece at a
    /// time into `destination`. Runs on a thread of its own.
    static func decryptShards(_ shards: [URL], to destination: URL, key: Data, iv: Data) async throws {
        try await FilePieces.runBlocking { cancel in
            let ctr = try AESCTRStream(key: [UInt8](key), counter: [UInt8](iv))
            guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let output = try FileHandle(forWritingTo: destination)
            defer { try? output.close() }
            for shard in shards {
                try FilePieces.read(shard, cancel: cancel) { piece in
                    try output.write(contentsOf: ctr.process(piece))
                }
            }
        }
    }

    // MARK: - Upload

    /// Encrypt locally (AES-256-CTR) and push through the 3-step network flow,
    /// then register the file in Drive. Replaces any existing file at the path.
    public func uploadFile(from localURL: URL, to remotePath: String, onBytes: ByteProgressHandler?) async throws {
        let fileSize = try FileChunkReader.size(of: localURL)
        let parentPath = (remotePath as NSString).deletingLastPathComponent
        let fileName = (remotePath as NSString).lastPathComponent
        let parent = try await resolve(parentPath.isEmpty ? "/" : parentPath)
        guard parent.isFolder else { throw CloudProviderError.notFound(parentPath) }
        let bucket = credentials.bucket

        // A pre-existing file at this path is replaced once the new one lands.
        // Only "not there" means no file: a listing that failed must not
        // pass for an empty folder, or the replacement would skip the safe
        // path below and end in the 409 branch, which deletes first.
        let existing: Node?
        do {
            existing = try await resolve(remotePath)
        } catch CloudProviderError.notFound {
            existing = nil
        }

        // 1. Per-file key material.
        var index = Data(count: 32)
        index.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        let iv = index.prefix(16)
        guard let key = InternxtCrypto.generateFileKey(mnemonic: credentials.mnemonic, bucketIdHex: bucket, index: index) else {
            throw CloudProviderError.invalidResponse
        }
        // Encrypted a piece at a time into a staging file, hashing as it
        // goes: the upload holds one piece in memory, not the file and its
        // ciphertext.
        let staged = try await Self.stageEncryptedUpload(localURL, expectedSize: fileSize, key: Data(key), iv: Data(iv))
        defer { StagingLocation.removeInBackground(staged.url) }

        // 2. Reserve an upload slot (CTR ciphertext is the same length as plaintext).
        // These transfer steps are idempotent (re-reserving a slot / re-PUTting
        // the same bytes / finishing the same shard hash is safe), so retry
        // through Internxt's occasional transient gateway errors (HTTP 502/503).
        struct StartResp: Decodable { let uploads: [Upload]; struct Upload: Decodable { let url: String?; let uuid: String } }
        let startBody = try JSONSerialization.data(withJSONObject: ["uploads": [["index": 0, "size": fileSize]]])
        let startData = try await retryingTransient {
            try await self.networkRequest("/v2/buckets/\(bucket)/files/start?multiparts=1", method: "POST", body: startBody)
        }
        let start = try JSONDecoder().decode(StartResp.self, from: startData)
        guard let upload = start.uploads.first, let url = upload.url else { throw CloudProviderError.invalidResponse }

        // 3. PUT the ciphertext to the presigned URL; the shard hash is hash160 of it.
        try await put(fileAt: staged.url, to: url, onBytes: onBytes)
        let hash = staged.shardHash

        // 4. Finish → network file id.
        struct FinishResp: Decodable { let id: String }
        let finishBody = try JSONSerialization.data(withJSONObject: [
            "index": InternxtCrypto.hexEncode(index),
            "shards": [["hash": hash, "uuid": upload.uuid]],
        ])
        let finishData = try await retryingTransient {
            try await self.networkRequest("/v2/buckets/\(bucket)/files/finish", method: "POST", body: finishBody)
        }
        let finish = try JSONDecoder().decode(FinishResp.self, from: finishData)

        // 5. Register the file in Drive. Drive rejects a plainName+type that
        // already exists in the folder (409), so a replacement is registered
        // under a temporary name first; only once it exists does the old
        // entry go, and the new one takes the name. Deleting first (as
        // before) lost the old file whenever the registration then failed.
        let base = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        let replacing = existing.map { !$0.isFolder } ?? false
        let registeredBase = replacing ? "\(base).fileflusspart-\(Self.temporaryToken())" : base
        let registeredName = ext.isEmpty ? registeredBase : "\(registeredBase).\(ext)"
        let registeredPath = Self.childPath(registeredName, in: parentPath)
        var entry: [String: Any] = [
            "plainName": registeredBase, "type": ext, "size": fileSize,
            "folderUuid": parent.uuid, "fileId": finish.id, "bucket": bucket,
            "encryptVersion": "03-aes",
        ]
        if let attrs = try? FileManager.default.attributesOfItem(atPath: localURL.path) {
            let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]
            if let m = attrs[.modificationDate] as? Date { entry["modificationTime"] = f.string(from: m) }
            if let c = attrs[.creationDate] as? Date { entry["creationTime"] = f.string(from: c) }
        }
        let entryBody = try JSONSerialization.data(withJSONObject: entry)
        // Worth retrying like the transfer steps above, and for a sharper
        // reason: by this point the ciphertext is already in the bucket, so
        // a gateway failure here loses a file that was fully uploaded. A
        // retry that turns out to be a duplicate lands in the 409 branch
        // below, which resolves it against the live listing.
        let createData: Data = try await retryingTransient {
            try await self.registerDriveEntry(
                body: entryBody, remotePath: registeredPath, parentPath: parentPath
            )
        }

        struct Created: Decodable { let uuid: String }
        let createdUuid = (try? JSONDecoder().decode(Created.self, from: createData))?.uuid

        if replacing, let existing {
            // Without the new entry's uuid it can't take the name; the old
            // file stays as it was.
            guard let newUuid = createdUuid else { throw CloudProviderError.invalidResponse }
            do {
                try await deleteRetryingTransient("/files/\(existing.uuid)")
            } catch CloudProviderError.notFound {
                // Already gone (deleted elsewhere, or a stale cached node):
                // the name is free.
            } catch {
                // The old file can't be removed (no permission, a lasting
                // server error). Going on would spin on 409 for the taken
                // name, with the old file and a ".fileflusspart-…" copy side
                // by side. Put the folder back as it was — the old file
                // stays — and report why. Detached, so a cancelled upload
                // still cleans up after itself.
                let cleanup = Task.detached { [self] in
                    try await self.driveSend("/files/\(newUuid)", method: "DELETE", body: nil)
                }
                do {
                    _ = try await cleanup.value
                } catch let cleanupError {
                    internxtLog.error("[Internxt] Removing the replacement left as \(registeredName, privacy: .public) failed: \(cleanupError.localizedDescription, privacy: .public)")
                }
                throw error
            }
            nodeCache.removeValue(forKey: remotePath)
            try await takeName(uuid: newUuid, plainName: base)
        }

        if let createdUuid {
            nodeCache[remotePath] = Node(uuid: createdUuid, isFolder: false, fileId: finish.id, bucket: bucket, size: Int64(fileSize), type: ext)
        }
    }

    /// Renames the freshly registered replacement to its real name. Drive is
    /// only eventually consistent, both ways round: the old entry's delete
    /// can take a moment to propagate (409 meanwhile), and the entry created
    /// a second ago can still be unknown to the rename endpoint (404). Both
    /// settle within seconds, so both are retried with a growing pause
    /// (about 9 s in all); if it never works the file is still there under
    /// its temporary name and the error says the upload didn't finish.
    private func takeName(uuid: String, plainName: String) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["plainName": plainName])
        var attempt = 1
        while true {
            do {
                try await driveSend("/files/\(uuid)/meta", method: "PUT", body: body)
                return
            } catch where attempt < 6 && Self.isSettling(error) {
                try await Task.sleep(nanoseconds: retryDelayNanos * UInt64(attempt))
                attempt += 1
            }
        }
    }

    /// The failures `takeName` waits out: server errors (409 included),
    /// rate limits, a dropped connection, and the 404 of an entry Drive
    /// doesn't know yet.
    private static func isSettling(_ error: Error) -> Bool {
        switch error {
        case CloudProviderError.serverError, CloudProviderError.rateLimited,
             CloudProviderError.notFound, CloudProviderError.networkError:
            return true
        case let urlError as URLError:
            return urlError.code != .cancelled
        default:
            return false
        }
    }

    /// Eight hex digits for a replacement's temporary name.
    private static func temporaryToken() -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
    }

    private static func childPath(_ name: String, in parentPath: String) -> String {
        parentPath.isEmpty || parentPath == "/" ? "/\(name)" : "\(parentPath)/\(name)"
    }

    /// Registers the uploaded file in Drive, resolving the one conflict the
    /// API raises: a file whose plainName+type already exists in the folder
    /// is rejected with 409, either because the step-5 delete hasn't
    /// propagated or because `existing` was a stale cache entry pointing at
    /// an already-gone uuid. Re-list the parent for the *live* entry, delete
    /// it, and create once more.
    private func registerDriveEntry(body: Data, remotePath: String, parentPath: String) async throws -> Data {
        do {
            return try await driveSend("/files", method: "POST", body: body)
        } catch CloudProviderError.serverError(409) {
            // Neither step is fatal on its own — the create below answers
            // 409 again if the name is still taken — but a failure here is
            // why, so it goes to the log rather than nowhere.
            do {
                _ = try await listFolder(path: parentPath.isEmpty ? "/" : parentPath)
            } catch {
                internxtLog.error("[Internxt] Re-listing after a 409 failed: \(error.localizedDescription, privacy: .public)")
            }
            if let conflict = nodeCache[remotePath], !conflict.isFolder {
                do {
                    try await driveSend("/files/\(conflict.uuid)", method: "DELETE", body: nil)
                } catch {
                    internxtLog.error("[Internxt] Removing the entry in the way after a 409 failed: \(error.localizedDescription, privacy: .public)")
                }
                nodeCache.removeValue(forKey: remotePath)
            }
            return try await driveSend("/files", method: "POST", body: body)
        }
    }

    /// Retries `op` through Internxt's occasional transient gateway failures
    /// (HTTP 500/502/503/504 and rate-limits) with a short backoff. Only wrap
    /// idempotent operations — re-running must be safe.
    private func retryingTransient<T>(_ attempts: Int = 3, _ op: () async throws -> T) async throws -> T {
        var lastError: Error = CloudProviderError.invalidResponse
        for attempt in 0..<attempts {
            do {
                return try await op()
            } catch let error as CloudProviderError where Self.isTransient(error) {
                lastError = error
                if attempt < attempts - 1 {
                    try? await Task.sleep(nanoseconds: UInt64(attempt + 1) * retryDelayNanos) // 0.6s, 1.2s
                }
            }
        }
        throw lastError
    }

    /// A delete through the same transient failures. Retrying one is safe
    /// in a way a create isn't: if the first attempt landed and only its
    /// answer was lost, the retry finds the item already gone — which is the
    /// outcome that was asked for. A `notFound` is only swallowed after a
    /// transient failure, so a delete of something that genuinely isn't
    /// there still says so.
    private func deleteRetryingTransient(_ endpoint: String, attempts: Int = 3) async throws {
        var sawTransient = false
        var lastError: Error = CloudProviderError.invalidResponse
        for attempt in 0..<attempts {
            do {
                _ = try await driveSend(endpoint, method: "DELETE", body: nil)
                return
            } catch CloudProviderError.notFound where sawTransient {
                return
            } catch let error as CloudProviderError where Self.isTransient(error) {
                sawTransient = true
                lastError = error
                if attempt < attempts - 1 {
                    try? await Task.sleep(nanoseconds: UInt64(attempt + 1) * retryDelayNanos)
                }
            }
        }
        throw lastError
    }

    private static func isTransient(_ error: CloudProviderError) -> Bool {
        switch error {
        case .serverError(let code): return code == 500 || code == 502 || code == 503 || code == 504
        case .rateLimited: return true
        default: return false
        }
    }

    /// PUTs a staged file, streamed from disk. Re-PUTting the same bytes to
    /// the same slot is safe, so a dropped connection, a 5xx or a 429 sends
    /// it again; progress counts each byte once however often it goes.
    private func put(fileAt fileURL: URL, to urlString: String, onBytes: ByteProgressHandler?) async throws {
        guard let url = URL(string: urlString) else { throw CloudProviderError.invalidResponse }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let progress = HighWaterProgress(onBytes)
        let session = self.session
        let (_, http) = try await ChunkRetry.send { _ in
            let (data, response) = try await session.uploadReportingProgress(for: request, fromFile: fileURL, onBytes: progress.nextAttempt())
            guard let http = response as? HTTPURLResponse else { throw CloudProviderError.invalidResponse }
            return (data, http)
        }
        guard (200...299).contains(http.statusCode) else {
            throw CloudProviderError.serverError(http.statusCode)
        }
    }

    /// Encrypts `source` (AES-256-CTR) into a staging file a piece at a
    /// time and works out the shard hash — hash160 of the ciphertext — on
    /// the way, exactly as `aesCTR` and `shardHashHex` over the whole file
    /// did. The file must hold `expectedSize` bytes, the size the upload
    /// slot was asked for. Runs on a thread of its own.
    static func stageEncryptedUpload(_ source: URL, expectedSize: Int, key: Data, iv: Data,
                                     stagingFile staged: URL = FilePieces.uploadStagingFile()) async throws -> (url: URL, shardHash: String) {
        try await FilePieces.runBlocking { cancel in
            let ctr = try AESCTRStream(key: [UInt8](key), counter: [UInt8](iv))
            var sha = SHA256()
            let read = try FilePieces.transform(from: source, to: staged, cancel: cancel) { piece in
                let encrypted = try ctr.process(piece)
                sha.update(data: encrypted)
                return encrypted
            }
            guard read == Int64(expectedSize) else {
                try? FileManager.default.removeItem(at: staged)
                throw CloudProviderError.commandFailed(L10n.text("The file changed while it was being uploaded."))
            }
            let hash = InternxtCrypto.hexEncode(InternxtCrypto.ripemd160(Data(sha.finalize())))
            return (staged, hash)
        }
    }

    // MARK: - Mutations

    public func createFolder(at path: String) async throws {
        if (try? await resolve(path)) != nil { return } // idempotent
        let parentPath = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        let parent = try await resolve(parentPath.isEmpty ? "/" : parentPath)
        let body = try JSONSerialization.data(withJSONObject: ["plainName": name, "parentFolderUuid": parent.uuid])
        let data = try await driveSend("/folders", method: "POST", body: body)
        struct Created: Decodable { let uuid: String }
        if let created = try? JSONDecoder().decode(Created.self, from: data) {
            nodeCache[path] = Node(uuid: created.uuid, isFolder: true, fileId: nil, bucket: nil, size: 0, type: nil)
        }
    }

    public func deleteItem(at path: String) async throws {
        let node = try await resolve(path)
        let endpoint = node.isFolder ? "/folders/\(node.uuid)" : "/files/\(node.uuid)"
        try await deleteRetryingTransient(endpoint)
        // Its children went with it — see `removePathSubtree`. Without
        // this, `createFolder` is answered from the cache for a folder
        // that no longer exists and silently creates nothing.
        nodeCache.removePathSubtree(path)
    }

    public func renameItem(at path: String, to newName: String) async throws {
        let node = try await resolve(path)
        // Rename uses the bare name; the gateway keeps `type` (extension) for files.
        let base = node.isFolder ? newName : (newName as NSString).deletingPathExtension
        let endpoint = node.isFolder ? "/folders/\(node.uuid)/meta" : "/files/\(node.uuid)/meta"
        let body = try JSONSerialization.data(withJSONObject: ["plainName": base])
        _ = try await driveSend(endpoint, method: "PUT", body: body)
        nodeCache.removePathSubtree(path)
        let parent = (path as NSString).deletingLastPathComponent
        let newPath = parent == "/" ? "/\(newName)" : "\(parent)/\(newName)"
        nodeCache[newPath] = node
    }

    public func moveItem(at path: String, toPath newPath: String) async throws {
        let node = try await resolve(path)
        let destParent = try await resolve((newPath as NSString).deletingLastPathComponent)
        let endpoint = node.isFolder ? "/folders/\(node.uuid)" : "/files/\(node.uuid)"
        let body = try JSONSerialization.data(withJSONObject: ["destinationFolder": destParent.uuid])
        _ = try await driveSend(endpoint, method: "PATCH", body: body)
        nodeCache.removePathSubtree(path)
    }

    // MARK: - Quota

    public func storageQuota() async throws -> CloudStorageQuota? {
        struct Usage: Decodable { let drive: Int64?; let total: Int64?; let used: Int64? }
        // /users/usage → { drive, ... }; /users/limit → { maxSpaceBytes }
        guard let usageData = try? await driveGet("/users/usage"),
              let usage = try? JSONDecoder().decode(Usage.self, from: usageData) else { return nil }
        let used = usage.used ?? usage.drive ?? 0
        struct Limit: Decodable { let maxSpaceBytes: StringOrInt? }
        var total: Int64? = usage.total
        if total == nil, let limitData = try? await driveGet("/users/limit"),
           let limit = try? JSONDecoder().decode(Limit.self, from: limitData) {
            total = limit.maxSpaceBytes?.int64Value
        }
        return CloudStorageQuota(usedBytes: used, totalBytes: total)
    }

    // MARK: - Path resolution

    private func resolve(_ path: String) async throws -> Node {
        let normalized = path.isEmpty ? "/" : path
        if let cached = nodeCache[normalized] { return cached }

        // Walk from the deepest cached ancestor by listing each missing level.
        let components = normalized.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var currentPath = "/"
        for component in components {
            _ = try await listFolder(path: currentPath) // populates nodeCache for children
            currentPath = currentPath == "/" ? "/\(component)" : "\(currentPath)/\(component)"
            guard nodeCache[currentPath] != nil else { throw CloudProviderError.notFound(currentPath) }
        }
        guard let node = nodeCache[normalized] else { throw CloudProviderError.notFound(normalized) }
        return node
    }

    // MARK: - HTTP

    private func driveGet(_ endpoint: String) async throws -> Data {
        let (data, resp) = try await Self.send(session, "\(driveAPI)\(endpoint)", method: "GET", body: nil,
                                               bearer: credentials.token, clientName: clientName, clientVersion: clientVersion)
        try Self.check(resp, data)
        return data
    }

    @discardableResult
    private func driveSend(_ endpoint: String, method: String, body: Data?) async throws -> Data {
        let (data, resp) = try await Self.send(session, "\(driveAPI)\(endpoint)", method: method, body: body,
                                               bearer: credentials.token, clientName: clientName, clientVersion: clientVersion)
        try Self.check(resp, data)
        return data
    }

    /// Network service calls authenticate with HTTP Basic — username is the
    /// bridge user, password is the SHA-256 of the userId (hex).
    private func networkRequest(_ endpoint: String, method: String, body: Data?, apiVersion2: Bool = false) async throws -> Data {
        let pass = InternxtCrypto.hexEncode(InternxtCrypto.sha256(Data(credentials.userId.utf8)))
        let basic = Data("\(credentials.bridgeUser):\(pass)".utf8).base64EncodedString()
        var headers = ["Authorization": "Basic \(basic)"]
        if apiVersion2 { headers["x-api-version"] = "2" }
        let (data, resp) = try await Self.send(session, "\(networkAPI)\(endpoint)", method: method, body: body,
                                               bearer: nil, clientName: clientName, clientVersion: clientVersion, extraHeaders: headers)
        try Self.check(resp, data)
        return data
    }

    private static func send(_ session: URLSession, _ urlString: String, method: String, body: Data?,
                             bearer: String?, clientName: String = "drive-web", clientVersion: String = "1.0.0",
                             extraHeaders: [String: String] = [:]) async throws -> (Data, URLResponse) {
        guard let url = URL(string: urlString) else { throw CloudProviderError.invalidResponse }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(clientVersion, forHTTPHeaderField: "internxt-version")
        request.setValue(clientName, forHTTPHeaderField: "internxt-client")
        if let bearer { request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
        for (k, v) in extraHeaders { request.setValue(v, forHTTPHeaderField: k) }
        request.httpBody = body
        return try await session.data(for: request)
    }

    private static func check(_ resp: URLResponse, _ data: Data) throws {
        guard let http = resp as? HTTPURLResponse else { throw CloudProviderError.invalidResponse }
        guard (200...299).contains(http.statusCode) else {
            internxtLog.error("[Internxt] HTTP \(http.statusCode): \(String(data: data, encoding: .utf8)?.prefix(300) ?? "")")
            switch http.statusCode {
            case 401, 403: throw CloudProviderError.notAuthenticated
            case 404: throw CloudProviderError.notFound(L10n.text("Resource not found"))
            case 429: throw CloudProviderError.rateLimited
            default: throw CloudProviderError.serverError(http.statusCode)
            }
        }
    }

    private static func parseDate(_ s: String?) -> Date {
        guard let s else { return .distantPast }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: s) ?? ISO8601DateFormatter().date(from: s) ?? .distantPast
    }
}

/// Internxt's API is inconsistent about whether numeric fields arrive as JSON
/// numbers or strings (sizes especially). Decode either.
struct StringOrInt: Decodable {
    let int64Value: Int64?
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let i = try? c.decode(Int64.self) { int64Value = i }
        else if let s = try? c.decode(String.self) { int64Value = Int64(s) }
        else { int64Value = nil }
    }
}
