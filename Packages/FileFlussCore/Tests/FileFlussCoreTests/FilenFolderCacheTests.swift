import Testing
import Foundation
@testable import FileFlussCore

/// Filen addresses folders by UUID only, so every path used to be resolved
/// by listing and decrypting each folder above it. Folder UUIDs learnt from
/// listings are now kept by path.
///
/// Filen's gateway host is fixed, so these run one at a time.
@Suite("Filen folder cache", .serialized)
struct FilenFolderCacheTests {
    private static let host = "gateway.filen.io"
    private static let masterKey = String(repeating: "ab", count: 32)

    /// A Filen account as the gateway serves it: folders by UUID, each with
    /// its subfolders and files. A folder that isn't there answers as Filen
    /// does, with `status: false`.
    final class Server: @unchecked Sendable {
        struct Folder {
            var folders: [(uuid: String, name: String)] = []
            var files: [String] = []
        }
        private let lock = NSLock()
        private var tree: [String: Folder]
        /// Set to answer dir/create with a folder Filen already keeps under
        /// that name, one the listing before it didn't show yet.
        var keptFolder: String?

        init(_ tree: [String: Folder]) { self.tree = tree }

        func update(_ change: (inout [String: Folder]) -> Void) { lock.withLock { change(&tree) } }

        func reply(to request: StubHTTP.Recorded) -> StubHTTP.Reply {
            let body = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any] ?? [:]
            switch request.url.path {
            case "/v3/dir/content":
                guard let uuid = body["uuid"] as? String, let folder = lock.withLock({ tree[uuid] }) else {
                    return .json(#"{"status": false, "message": "Folder not found.", "code": "folder_not_found"}"#)
                }
                let folders = folder.folders.map { child in
                    let name = try! FilenCrypto.encryptMetadata(#"{"name":"\#(child.name)"}"#, aesKey: FilenCrypto.aesKeyFromV2MasterKey(FilenFolderCacheTests.masterKey))
                    return #"{"uuid": "\#(child.uuid)", "name": "\#(name)", "timestamp": 1700000000}"#
                }
                let files = folder.files.map { name in
                    let meta = #"{"name":"\#(name)","size":5,"mime":"text/plain","key":"abcdefghijklmnopqrstuvwxyzABCDEF","lastModified":1700000500}"#
                    let encrypted = try! FilenCrypto.encryptMetadata(meta, aesKey: FilenCrypto.aesKeyFromV2MasterKey(FilenFolderCacheTests.masterKey))
                    return #"{"uuid": "file-\#(name)", "metadata": "\#(encrypted)", "chunks": 1, "region": "de-1", "bucket": "b"}"#
                }
                return .json(#"{"status": true, "data": {"folders": [\#(folders.joined(separator: ","))], "uploads": [\#(files.joined(separator: ","))]}}"#)
            case "/v3/dir/create":
                if let kept = keptFolder {
                    return .json(#"{"status": true, "data": {"uuid": "\#(kept)"}}"#)
                }
                if let uuid = body["uuid"] as? String, let parent = body["parent"] as? String,
                   let sealed = body["name"] as? String,
                   let meta = try? FilenCrypto.decryptMetadata(sealed, aesKey: FilenCrypto.aesKeyFromV2MasterKey(FilenFolderCacheTests.masterKey)),
                   let name = (try? JSONSerialization.jsonObject(with: Data(meta.utf8)) as? [String: Any])?["name"] as? String {
                    update { tree in
                        tree[parent]?.folders.append((uuid: uuid, name: name))
                        tree[uuid] = Folder()
                    }
                }
                return .json(#"{"status": true, "data": {}}"#)
            default:
                return .json(#"{"status": true, "data": {}}"#)
            }
        }
    }

    private func makeClient(_ server: Server) -> FilenAPIClient {
        let session = StubHTTP.session(host: Self.host) { server.reply(to: $0) }
        let credentials = FilenCredentials(email: "user@example.test", apiKey: "key", masterKeys: [Self.masterKey], rootFolderUuid: "root-uuid")
        return FilenAPIClient(credentials: credentials, session: session)
    }

    private func standardTree() -> Server {
        Server([
            "root-uuid": .init(folders: [(uuid: "photos-uuid", name: "Photos")], files: ["report.pdf"]),
            "photos-uuid": .init(folders: [(uuid: "trip-uuid", name: "Trip")], files: ["a.jpg"]),
            "trip-uuid": .init(files: ["b.jpg"]),
        ])
    }

    /// The UUIDs of the folders listed so far, in order.
    private func listed() -> [String] {
        StubHTTP.requests(host: Self.host)
            .filter { $0.url.path == "/v3/dir/content" }
            .compactMap { ((try? JSONSerialization.jsonObject(with: $0.body)) as? [String: Any])?["uuid"] as? String }
    }

    @Test("A folder already seen is listed directly, without walking down to it again")
    func knownFoldersAreNotResolvedAgain() async throws {
        let client = makeClient(standardTree())

        #expect(try await client.listFolder(path: "/Photos").map(\.name) == ["Trip", "a.jpg"])
        #expect(try await client.listFolder(path: "/Photos/").map(\.name) == ["Trip", "a.jpg"])
        #expect(try await client.listFolder(path: "/Photos/Trip").map(\.path) == ["/Photos/Trip/b.jpg"])
        #expect(listed() == ["root-uuid", "photos-uuid", "photos-uuid", "trip-uuid"])

        // A folder this app creates is known at once. (Its parent is listed
        // first, to see whether it's already there.)
        try await client.createFolder(at: "/Photos/New")
        #expect(try await client.listFolder(path: "/Photos/New").isEmpty)
        let created = try #require(await client.folderUuids["/Photos/New"])
        #expect(listed() == ["root-uuid", "photos-uuid", "photos-uuid", "trip-uuid", "photos-uuid", created])
    }

    private func creates() -> Int {
        StubHTTP.requests(host: Self.host).filter { $0.url.path == "/v3/dir/create" }.count
    }

    @Test("Asking for a folder that's already there changes nothing, so uploads into it go to the real folder")
    func existingFolderIsKept() async throws {
        let server = standardTree()
        let client = makeClient(server)

        try await client.createFolder(at: "/Photos")
        #expect(creates() == 0)
        #expect(await client.folderUuids["/Photos"] == "photos-uuid")

        // The version test asks for a file's folder before each upload into it.
        try await client.createFolder(at: "/Photos/New")
        let created = try #require(await client.folderUuids["/Photos/New"])
        try await client.createFolder(at: "/Photos/New")
        try await client.createFolder(at: "/Photos/New")
        #expect(creates() == 1)
        #expect(await client.folderUuids["/Photos/New"] == created)
        #expect(try await client.listFolder(path: "/Photos").filter { $0.name == "New" }.count == 1)
    }

    @Test("When Filen answers with the folder it already keeps under the name, that one is used")
    func serverUuidWins() async throws {
        let server = standardTree()
        server.keptFolder = "trip-uuid"
        let client = makeClient(server)

        try await client.createFolder(at: "/Photos/Late")
        #expect(await client.folderUuids["/Photos/Late"] == "trip-uuid")
    }

    @Test("A lookup walks down from the deepest cached folder above it")
    func lookupsStartFromTheDeepestKnownFolder() async throws {
        let client = makeClient(standardTree())
        _ = try await client.listFolder(path: "/")
        #expect(try await client.listFolder(path: "/Photos/Trip").map(\.name) == ["b.jpg"])
        // Root once for "/", then Photos (cached from the root listing) to
        // find Trip, then Trip: the root isn't listed again.
        #expect(listed() == ["root-uuid", "photos-uuid", "trip-uuid"])
        await #expect(throws: CloudProviderError.self) { try await client.listFolder(path: "/Photos/Missing") }
        #expect(listed() == ["root-uuid", "photos-uuid", "trip-uuid", "photos-uuid"])
    }

    @Test("Renaming or trashing a folder updates what is known; a listing drops what it no longer shows")
    func renameTrashAndListingsUpdateTheCache() async throws {
        let client = makeClient(standardTree())
        _ = try await client.listFolder(path: "/Photos/Trip")

        try await client.renameItem(at: "/Photos", to: "Pictures")
        #expect(await client.folderUuids["/Pictures"] == "photos-uuid")
        #expect(await client.folderUuids["/Photos"] == nil)
        #expect(await client.folderUuids["/Photos/Trip"] == nil)
        let before = listed().count
        _ = try await client.listFolder(path: "/Pictures")
        #expect(Array(listed().dropFirst(before)) == ["photos-uuid"])

        // The listing is the truth for its level: the (unchanged) server
        // still says "Photos".
        _ = try await client.listFolder(path: "/")
        #expect(await client.folderUuids["/Pictures"] == nil)
        await #expect(throws: CloudProviderError.self) { try await client.listFolder(path: "/Pictures") }

        // A trashed folder is forgotten: its path is resolved afresh.
        _ = try await client.listFolder(path: "/Photos")
        try await client.trashItem(at: "/Photos")
        #expect(await client.folderUuids["/Photos"] == nil)
        let afterTrash = listed().count
        _ = try await client.listFolder(path: "/Photos")
        #expect(Array(listed().dropFirst(afterTrash)) == ["root-uuid", "photos-uuid"])
    }

    @Test("A cached folder that is gone is forgotten and its path resolved again")
    func goneFolderIsResolvedAgain() async throws {
        let server = standardTree()
        let client = makeClient(server)
        _ = try await client.listFolder(path: "/Photos/Trip")

        // Deleted and made again on another device: same path, new UUIDs.
        server.update { tree in
            tree["photos-uuid"] = nil
            tree["trip-uuid"] = nil
            tree["root-uuid"]?.folders = [(uuid: "photos2-uuid", name: "Photos")]
            tree["photos2-uuid"] = .init(folders: [(uuid: "trip2-uuid", name: "Trip")], files: ["new.jpg"])
            tree["trip2-uuid"] = .init(files: ["c.jpg"])
        }

        let before = listed().count
        #expect(try await client.listFolder(path: "/Photos").map(\.name) == ["Trip", "new.jpg"])
        #expect(Array(listed().dropFirst(before)) == ["photos-uuid", "root-uuid", "photos2-uuid"])

        // The stale /Photos/Trip went with /Photos; the listing of the new
        // /Photos cached the new one.
        #expect(try await client.listFolder(path: "/Photos/Trip").map(\.name) == ["c.jpg"])
        #expect(await client.folderUuids["/Photos/Trip"] == "trip2-uuid")
    }

    @Test("A walk that starts from a cached folder that is gone starts again further up")
    func goneAncestorIsResolvedAgain() async throws {
        let server = standardTree()
        let client = makeClient(server)
        _ = try await client.listFolder(path: "/Photos")

        server.update { tree in
            tree["photos-uuid"] = nil
            tree["trip-uuid"] = nil
            tree["root-uuid"]?.folders = [(uuid: "photos2-uuid", name: "Photos")]
            tree["photos2-uuid"] = .init(folders: [(uuid: "trip2-uuid", name: "Trip")])
            tree["trip2-uuid"] = .init(files: ["c.jpg"])
        }
        let before = listed().count
        #expect(try await client.listFolder(path: "/Photos/Trip").map(\.name) == ["c.jpg"])
        // /Photos/Trip was cached by the first listing: it fails and is
        // forgotten; the walk then starts from /Photos, which fails too and
        // is forgotten; then from the root.
        #expect(Array(listed().dropFirst(before)) == ["trip-uuid", "photos-uuid", "root-uuid", "photos2-uuid", "trip2-uuid"])
        #expect(await client.folderUuids["/Photos"] == "photos2-uuid")
    }
}
