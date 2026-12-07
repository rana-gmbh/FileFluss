import Testing
import Foundation
@testable import FileFlussCore

@Suite("TeraBox")
struct TeraBoxTests {

    // MARK: - Fixtures

    /// The drive page as TeraBox serves it to someone signed in, cut to what the client reads.
    static func drivePage(jsToken: String = "ABC123", bdstoken: String = "bds", origin: String? = nil, prefix: String = "www") -> String {
        let domain = origin.map { #""newDomain":{"origin":"\#($0)","host":"x","urlDomainPrefix":"\#(prefix)"},"# } ?? #""urlDomainPrefix":"\#(prefix)","#
        return #"<script>var templateData = {"bdstoken":"\#(bdstoken)","pcftoken":"p",\#(domain)"jsToken":"function%20fn%28a%29%7Bwindow.jsToken%20%3D%20a%7D%3Bfn%28%22\#(jsToken)%22%29"};</script>"#
    }

    static func credentials(host: String) -> TeraBoxCredentials {
        TeraBoxCredentials(origin: "https://\(host)", cookies: ["ndus": "session", "browserid": "b"], userName: "")
    }

    static func entry(_ name: String, in folder: String = "/", isDir: Bool = false, size: Int64 = 10) -> String {
        let path = folder == "/" ? "/\(name)" : "\(folder)/\(name)"
        return #"{"server_filename":"\#(name)","path":"\#(path)","isdir":\#(isDir ? 1 : 0),"size":\#(size),"fs_id":1,"server_mtime":1700000000,"local_mtime":1600000000}"#
    }

    // MARK: - Sign-in

    @Test("The sign-in keeps TeraBox's cookies and waits for the session cookie")
    func cookiesFromSignIn() throws {
        let page = URL(string: "https://www.terabox.com/main?category=all")!
        let cookies = [
            TeraBoxBrowserCookie(name: "ndus", value: "s1", domain: ".terabox.com"),
            TeraBoxBrowserCookie(name: "csrfToken", value: "c", domain: "www.terabox.com"),
            TeraBoxBrowserCookie(name: "other", value: "x", domain: ".example.com"),
            TeraBoxBrowserCookie(name: "empty", value: "", domain: ".terabox.com"),
        ]
        let credentials = try #require(TeraBoxAPIClient.credentials(fromCookies: cookies, pageURL: page))
        #expect(credentials.origin == "https://www.terabox.com")
        #expect(credentials.cookies == ["ndus": "s1", "csrfToken": "c"])

        let notYet = cookies.filter { $0.name != "ndus" }
        #expect(TeraBoxAPIClient.credentials(fromCookies: notYet, pageURL: page) == nil)
    }

    @Test("The page tokens come out of the drive page")
    func pageTokens() throws {
        let tokens = try #require(TeraBoxAPIClient.pageTokens(
            inPage: Self.drivePage(origin: "https:\\/\\/dm.terabox.com", prefix: "dm"),
            fallbackOrigin: "https://www.terabox.com"))
        #expect(tokens.jsToken == "ABC123")
        #expect(tokens.bdstoken == "bds")
        #expect(tokens.apiOrigin == "https://dm.terabox.com")
        #expect(tokens.domainPrefix == "dm")

        let plain = try #require(TeraBoxAPIClient.pageTokens(inPage: Self.drivePage(), fallbackOrigin: "https://www.terabox.com"))
        #expect(plain.apiOrigin == "https://www.terabox.com")
        #expect(TeraBoxAPIClient.pageTokens(inPage: "<html></html>", fallbackOrigin: "https://www.terabox.com") == nil)
    }

    @Test("Region hosts and domains")
    func hosts() {
        #expect(TeraBoxAPIClient.registrableDomain(of: "www.terabox.com") == "terabox.com")
        #expect(TeraBoxAPIClient.origin("https://www.terabox.com", withPrefix: "jp") == "https://jp.terabox.com")
    }

    // MARK: - Download signature

    @Test("The download signature is RC4 in Base64")
    func downloadSign() {
        // RC4's published test vector: key "Key", "Plaintext" → BB F3 16 E8 D9 40 AF 0A D3.
        #expect(TeraBoxAPIClient.downloadSign(key: "Key", text: "Plaintext") == Data([0xBB, 0xF3, 0x16, 0xE8, 0xD9, 0x40, 0xAF, 0x0A, 0xD3]).base64EncodedString())
        #expect(TeraBoxAPIClient.downloadSign(key: "", text: "x") == "")
    }

    // MARK: - Listing

    @Test("Listings page through, keep the original time and send the page token")
    func listing() async throws {
        let host = StubHTTP.uniqueHost("terabox")
        let firstPage = (0..<100).map { Self.entry("f\($0).txt", in: "/Docs") }.joined(separator: ",")
        let session = StubHTTP.session(host: host) { request in
            switch request.url.path {
            case "/main": return StubHTTP.Reply(headers: ["Content-Type": "text/html"], body: Data(Self.drivePage().utf8))
            case "/api/list":
                let page = request.query("page")
                let list = page == "1" ? firstPage : Self.entry("Sub", in: "/Docs", isDir: true, size: 4096)
                return .json(#"{"errno":0,"list":[\#(list)]}"#)
            default: return .json(#"{"errno":-1}"#, status: 404)
            }
        }
        let client = TeraBoxAPIClient(credentials: Self.credentials(host: host), session: session)
        let items = try await client.listFolder(path: "Docs/")
        #expect(items.count == 101)
        let file = try #require(items.first)
        #expect(file.path == "/Docs/f0.txt")
        #expect(file.modificationDate == Date(timeIntervalSince1970: 1_600_000_000))
        #expect(file.checksum == nil)
        let folder = try #require(items.last)
        #expect(folder.isDirectory && folder.size == 0)

        let calls = StubHTTP.requests(host: host).filter { $0.url.path == "/api/list" }
        #expect(calls.count == 2)
        #expect(calls.allSatisfy { $0.query("jsToken") == "ABC123" && $0.query("bdstoken") == "bds" && $0.query("dir") == "/Docs" })
    }

    @Test("A server that ignores the page stops the listing instead of looping for ever")
    func pageIgnored() async throws {
        let host = StubHTTP.uniqueHost("terabox")
        let fullPage = (0..<100).map { Self.entry("f\($0).txt", in: "/Docs") }.joined(separator: ",")
        let session = StubHTTP.session(host: host) { request in
            switch request.url.path {
            case "/main": return StubHTTP.Reply(headers: ["Content-Type": "text/html"], body: Data(Self.drivePage().utf8))
            case "/api/list": return .json(#"{"errno":0,"list":[\#(fullPage)]}"#)
            default: return .json(#"{"errno":-1}"#, status: 404)
            }
        }
        let client = TeraBoxAPIClient(credentials: Self.credentials(host: host), session: session)

        await #expect {
            try await client.listFolder(path: "/Docs")
        } throws: { error in
            if case CloudProviderError.invalidResponse = error { return true }
            return false
        }
        #expect(StubHTTP.requests(host: host).filter { $0.url.path == "/api/list" }.count == 2)
    }

    @Test("A stale page token is read again from the page")
    func stalePageToken() async throws {
        let host = StubHTTP.uniqueHost("terabox")
        let session = StubHTTP.session(host: host) { request in
            if request.url.path == "/main" {
                let fetches = StubHTTP.requests(host: host).filter { $0.url.path == "/main" }.count
                return StubHTTP.Reply(headers: ["Content-Type": "text/html"], body: Data(Self.drivePage(jsToken: "T\(fetches)").utf8))
            }
            return request.query("jsToken") == "T1" ? .json(#"{"errno":4000023}"#) : .json(#"{"errno":0,"list":[]}"#)
        }
        let client = TeraBoxAPIClient(credentials: Self.credentials(host: host), session: session)
        _ = try await client.listFolder(path: "/")
        let calls = StubHTTP.requests(host: host)
        #expect(calls.filter { $0.url.path == "/main" }.count == 2)
        #expect(calls.last?.query("jsToken") == "T2")
    }

    @Test("A drive page without a bdstoken means signed out")
    func signedOut() async {
        let host = StubHTTP.uniqueHost("terabox")
        let session = StubHTTP.session(host: host) { _ in
            StubHTTP.Reply(headers: ["Content-Type": "text/html"], body: Data(Self.drivePage(bdstoken: "").utf8))
        }
        let client = TeraBoxAPIClient(credentials: Self.credentials(host: host), session: session)
        await #expect {
            try await client.listFolder(path: "/")
        } throws: { error in
            if case CloudProviderError.notAuthenticated = error { return true }
            return false
        }
    }

    // MARK: - Upload

    @Test("An upload announces the blocks, sends the ones asked for and creates the file")
    func upload() async throws {
        let host = StubHTTP.uniqueHost("terabox")
        let dataHost = "d.\(host)"
        let blockHost = StubHTTP.uniqueHost("terabox-block")
        let content = Data("hello terabox".utf8)
        let md5 = TeraBoxAPIClient.md5Hex(content)
        let session = StubHTTP.session(host: host) { request in
            switch request.url.path {
            case "/main": return StubHTTP.Reply(headers: ["Content-Type": "text/html"], body: Data(Self.drivePage().utf8))
            case "/api/precreate": return .json(#"{"errno":0,"uploadid":"U1","return_type":1,"block_list":[0]}"#)
            case "/api/create": return .json(#"{"errno":0}"#)
            default: return .json(#"{"errno":-1}"#, status: 404)
            }
        }
        StubHTTP.register(host: dataHost) { _ in .json(#"{"host":"\#(blockHost)"}"#) }
        StubHTTP.register(host: blockHost) { _ in .json(#"{"md5":"\#(md5)"}"#) }

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("terabox-\(UUID().uuidString).txt")
        try content.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let client = TeraBoxAPIClient(credentials: Self.credentials(host: host), session: session)
        try await client.uploadFile(from: file, to: "/Docs/hello.txt", onBytes: nil)

        let calls = StubHTTP.requests(host: host).map(\.url.path).filter { $0 != "/main" }
        #expect(calls == ["/api/precreate", "/api/create"])
        let precreate = try #require(StubHTTP.requests(host: host).first { $0.url.path == "/api/precreate" })
        #expect(precreate.bodyText.contains("block_list=%5B%22\(md5)%22%5D"))
        #expect(precreate.bodyText.contains("target_path=%2FDocs"))
        let block = try #require(StubHTTP.requests(host: blockHost).first)
        #expect(block.query("uploadid") == "U1" && block.query("partseq") == "0" && block.query("path") == "/Docs/hello.txt")
    }

    @Test("A file TeraBox has already is created without sending it")
    func rapidUpload() async throws {
        let host = StubHTTP.uniqueHost("terabox")
        let session = StubHTTP.session(host: host) { request in
            request.url.path == "/main"
                ? StubHTTP.Reply(headers: ["Content-Type": "text/html"], body: Data(Self.drivePage().utf8))
                : .json(#"{"errno":0,"return_type":2}"#)
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("terabox-\(UUID().uuidString).txt")
        try Data("same".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let client = TeraBoxAPIClient(credentials: Self.credentials(host: host), session: session)
        try await client.uploadFile(from: file, to: "/same.txt", onBytes: nil)
        #expect(StubHTTP.requests(host: host).map(\.url.path) == ["/main", "/api/precreate"])
    }

    @Test("The upload host is looked up on the region's host, then on TeraBox's general ones")
    func uploadLookup() {
        #expect(TeraBoxAPIClient.uploadLookupHosts(apiOrigin: "https://www.terabox.com", prefix: "www") == ["d.terabox.com", "jp-data.terabox.com"])
        #expect(TeraBoxAPIClient.uploadLookupHosts(apiOrigin: "https://dm.terabox.com", prefix: "dm") == ["dm-data.terabox.com", "d.terabox.com", "jp-data.terabox.com"])
    }

    @Test("Block sizes double for each 4 GB")
    func blockSizes() {
        let gb: Int64 = 1024 * 1024 * 1024
        #expect(TeraBoxAPIClient.blockSize(for: 10) == 4 * 1024 * 1024)
        #expect(TeraBoxAPIClient.blockSize(for: 4 * gb) == 4 * 1024 * 1024)
        #expect(TeraBoxAPIClient.blockSize(for: 5 * gb) == 8 * 1024 * 1024)
        #expect(TeraBoxAPIClient.blockSize(for: 9 * gb) == 16 * 1024 * 1024)
    }

    // MARK: - Errors

    @Test("Errors map to what they mean")
    func errors() {
        func error(_ json: [String: Any]) -> CloudProviderError? {
            do { try TeraBoxAPIClient.check(json, path: "/x"); return nil } catch { return error as? CloudProviderError }
        }
        #expect(error(["errno": 0]) == nil)
        if case .notAuthenticated? = error(["errno": -6]) {} else { Issue.record("-6") }
        if case .notFound? = error(["errno": -9]) {} else { Issue.record("-9") }
        if case .quotaExceeded? = error(["errno": -10]) {} else { Issue.record("-10") }
        if case .commandFailed(let message)? = error(["errno": 777, "show_msg": "Nope"]) { #expect(message == "Nope") } else { Issue.record("777") }
        if case .serverError(31)? = error(["errno": "31"]) {} else { Issue.record("31") }
    }

    @Test("Names TeraBox refuses are refused before anything is sent, naming the item")
    func refusedNames() async throws {
        for name in ["a:b.txt", "a?b", "a|b", "a\"b", "a<b", "a>b", "a*b", "emoji😀.txt", "flag🇩🇪", "tab\tx", "nl\nx", "del\u{7F}x"] {
            #expect(!TeraBoxAPIClient.acceptsName(name), "\(name.debugDescription)")
        }
        for name in ["a\\b.txt", " lead.txt", "trail.", ".DS_Store", "Icon\r", "sun☀.txt", "heart❤️.txt", "中文名.txt", "ü.txt", "a%b#c&d+e;f'g", "~$lock.docx"] {
            #expect(TeraBoxAPIClient.acceptsName(name), "\(name.debugDescription)")
        }

        let host = StubHTTP.uniqueHost("terabox")
        let session = StubHTTP.session(host: host) { _ in .json(#"{"errno":0}"#) }
        let client = TeraBoxAPIClient(credentials: Self.credentials(host: host), session: session)
        await #expect {
            try await client.createFolder(at: "/Docs/Notes: 2026")
        } throws: { error in
            if case CloudProviderError.commandFailed(let message) = error { return message.contains("“Notes: 2026”") }
            return false
        }
        await #expect(throws: CloudProviderError.self) { try await client.renameItem(at: "/a.txt", to: "a?.txt") }
        await #expect(throws: CloudProviderError.self) { try await client.moveItem(at: "/a.txt", toPath: "/B/😀.txt") }
        #expect(StubHTTP.requests(host: host).isEmpty)
    }

    @Test("A missing file's details are 'not found', however TeraBox says it")
    func missingFileDetails() {
        func isNotFound(_ json: [String: Any]) -> Bool {
            do { try TeraBoxAPIClient.checkMetas(json, path: "/x"); return false } catch CloudProviderError.notFound { return true } catch { return false }
        }
        #expect(isNotFound(["errno": 12]))
        #expect(isNotFound(["errno": 12, "info": [["errno": -9]]]))
        #expect(isNotFound(["errno": 0, "info": [["errno": -9]]]))
        #expect(!isNotFound(["errno": 0, "info": [["errno": 0, "server_filename": "x"]]]))
    }
}
