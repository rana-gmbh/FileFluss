import Testing
import Foundation
@testable import FileFlussCore

@Suite("IDrive")
struct IDriveTests {
    static func jwt(_ claims: [String: Any]) -> String {
        let payload = try! JSONSerialization.data(withJSONObject: claims)
        func b64(_ data: Data) -> String {
            data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        return "\(b64(Data("{\"alg\":\"HS256\"}".utf8))).\(b64(payload)).signature"
    }

    @Test("The sign-in token names the account and its Cloud Drive server")
    func credentialsFromToken() throws {
        let token = Self.jwt(["username": "someone@example.com", "driveServerAddress": "evsweb64.idrivesync.com", "exp": 1_900_000_000])
        let credentials = try IDriveAPIClient.credentials(fromAccountToken: "\"\(token)\"")
        #expect(credentials.accountToken == token)
        #expect(credentials.userName == "someone@example.com")
        #expect(credentials.driveServer == "evsweb64.idrivesync.com")
        #expect(IDriveAPIClient.expiry(ofAccountToken: token) == Date(timeIntervalSince1970: 1_900_000_000))
    }

    @Test("A token without a drive server is refused")
    func tokenWithoutServer() {
        #expect(throws: CloudProviderError.self) {
            try IDriveAPIClient.credentials(fromAccountToken: Self.jwt(["username": "x"]))
        }
        #expect(throws: CloudProviderError.self) {
            try IDriveAPIClient.credentials(fromAccountToken: "not a token")
        }
    }

    @Test("Listings become items with full paths, sizes and dates")
    func listing() throws {
        let json: [String: Any] = [
            "message": "SUCCESS",
            "path": "/FileFluss Test",
            "contents": [
                ["name": "Docs", "is_dir": true, "size": "0", "lmd_web": "1700000000"],
                ["name": "a.txt", "is_dir": false, "size": "1234", "lmd_web": 1_700_000_000_000 as Int64],
                ["name": "link", "is_dir": false, "url": "https://example.com"],
            ],
        ]
        let items = try IDriveAPIClient.listing(json, folder: "/FileFluss Test")
        #expect(items.count == 2)
        #expect(items[0].path == "/FileFluss Test/Docs")
        #expect(items[0].isDirectory)
        #expect(items[1].path == "/FileFluss Test/a.txt")
        #expect(items[1].size == 1234)
        #expect(items[1].modificationDate == Date(timeIntervalSince1970: 1_700_000_000))
    }

    @Test("An unreadable listing is an error, not an empty folder")
    func unreadableListing() throws {
        #expect(throws: CloudProviderError.self) { try IDriveAPIClient.listing(["message": "ERROR"], folder: "/") }
        #expect(throws: CloudProviderError.self) {
            try IDriveAPIClient.listing(["message": "SUCCESS", "contents": [["size": "1"]]], folder: "/")
        }
        #expect(try IDriveAPIClient.listing(["message": "SUCCESS"], folder: "/").isEmpty)
    }

    @Test("Errors map to what they mean")
    func errors() {
        #expect(IDriveAPIClient.evsError(["message": "SUCCESS"], path: nil) == nil)
        if case .quotaExceeded = IDriveAPIClient.evsError(["message": "ERROR", "desc": "OVER LIMIT"], path: nil) {} else { Issue.record("quota") }
        if case .notFound = IDriveAPIClient.evsError(["message": "ERROR", "desc": "No such file or directory"], path: "/x") {} else { Issue.record("not found") }
        if case .commandFailed(let text) = IDriveAPIClient.evsError(["message": "ERROR", "desc": "Something odd"], path: nil) {
            #expect(text == "Something odd")
        } else { Issue.record("other") }
        #expect(IDriveAPIClient.isInvalidToken(["message": "ERROR", "desc": " invalid token "]))
    }

    @Test("Paths: parents, names and the web app's delete form")
    func paths() {
        #expect(IDriveAPIClient.normalize("") == "/")
        #expect(IDriveAPIClient.normalize("A/b/") == "/A/b")
        #expect(IDriveAPIClient.parent(of: "/A/b.txt") == "/A")
        #expect(IDriveAPIClient.parent(of: "/b.txt") == "/")
        #expect(IDriveAPIClient.name(of: "/A/b.txt") == "b.txt")
        #expect(IDriveAPIClient.join("/", "b") == "/b")
        #expect(IDriveAPIClient.deletePath("/A/B/c.txt") == "A/B/c.txt")
        #expect(IDriveAPIClient.deletePath("/c.txt") == "/c.txt")
    }

    @Test("Chunk sizes follow the web app")
    func chunks() {
        #expect(IDriveAPIClient.chunkSize(for: 2 * 1024 * 1024) == 1024 * 1024)
        #expect(IDriveAPIClient.chunkSize(for: 17 * 1024 * 1024) == 4 * 1024 * 1024)
        #expect(IDriveAPIClient.chunkSize(for: 200 * 1024 * 1024) == 16 * 1024 * 1024)
    }

    @Test("Upload requests carry the fields in the web app's order")
    func multipart() {
        let body = IDriveAPIClient.multipartBody(boundary: "B", before: [("chunk", "0")], file: Data("hi".utf8),
                                                 fileName: "a\"b.txt", after: [("p", "/")])
        let text = String(decoding: body, as: UTF8.self)
        #expect(text == "--B\r\nContent-Disposition: form-data; name=\"chunk\"\r\n\r\n0\r\n"
            + "--B\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a%22b.txt\"\r\nContent-Type: application/octet-stream\r\n\r\nhi\r\n"
            + "--B\r\nContent-Disposition: form-data; name=\"p\"\r\n\r\n/\r\n--B--\r\n")
        let closing = String(decoding: IDriveAPIClient.multipartBody(boundary: "B", before: [], file: nil, fileName: "x", after: []), as: UTF8.self)
        #expect(closing.contains("name=\"file\"\r\n\r\nnull\r\n"))
    }

    @Test("A newer token in a response header replaces the stored one")
    func renewedToken() {
        let url = URL(string: "https://www.idrive.com/x")!
        let renewed = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["x-reverse-access-tkn": "abc.def.ghi"])!
        #expect(IDriveAPIClient.renewedToken(in: renewed) == "abc.def.ghi")
        let bearer = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Authorization": "Bearer abc.def.ghi"])!
        #expect(IDriveAPIClient.renewedToken(in: bearer) == "abc.def.ghi")
        let none = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: [:])!
        #expect(IDriveAPIClient.renewedToken(in: none) == nil)
    }

    @Test("A JSON file of any size is saved; only a small answer is looked at, and an error answer is not saved")
    func jsonDownloads() async throws {
        let server = StubHTTP.uniqueHost("idrive-evs")
        let bigJSON = "[" + (0..<5000).map(String.init).joined(separator: ",") + "]"
        let calls = CallCounter()
        let session = StubHTTP.session(host: server) { request in
            switch calls.next() {
            case 1: return .json(bigJSON)
            case 2: return .json(#"{"a":1}"#)
            default: return .json(#"{"message":"ERROR","desc":"No such file or directory"}"#)
            }
        }
        StubHTTP.register(host: "www.idrive.com") { _ in .json(#"{"driveToken":"drive-1"}"#) }
        let client = IDriveAPIClient(
            credentials: IDriveCredentials(accountToken: Self.jwt(["username": "u"]), userName: "u", driveServer: server),
            session: session
        )
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("idrive-dl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let big = folder.appendingPathComponent("big.json")
        try await client.downloadFile(remotePath: "/big.json", to: big, onBytes: nil)
        #expect(try String(contentsOf: big, encoding: .utf8) == bigJSON)

        let small = folder.appendingPathComponent("small.json")
        try await client.downloadFile(remotePath: "/small.json", to: small, onBytes: nil)
        #expect(try String(contentsOf: small, encoding: .utf8) == #"{"a":1}"#)

        let missing = folder.appendingPathComponent("missing.json")
        await #expect(throws: CloudProviderError.self) {
            try await client.downloadFile(remotePath: "/missing.json", to: missing, onBytes: nil)
        }
        #expect(!FileManager.default.fileExists(atPath: missing.path))
    }
}
