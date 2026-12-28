import Testing
import Foundation
@testable import FileFlussCore

/// pCloud's `copyfolder` copies into a folder that exists; given the copy's
/// own path it answers 2208. So the folder is made first, and only the
/// contents are copied into it.
@Suite("pCloud folder copies")
struct PCloudFolderCopyTests {

    private func client(host: String, replies: [String: String]) -> PCloudAPIClient {
        let session = StubHTTP.session(host: host) { request in
            .json(replies[request.url.lastPathComponent] ?? #"{"result": 5000}"#)
        }
        return PCloudAPIClient(
            credentials: PCloudCredentials(accessToken: "T", hostname: host, userId: 1, isOAuth: true),
            session: session)
    }

    private func methods(_ host: String) -> [String] {
        StubHTTP.requests(host: host).map(\.url.lastPathComponent)
    }

    @Test("The copy gets a new folder, under its own name")
    func copies() async throws {
        let host = StubHTTP.uniqueHost("pcloud")
        let ok = #"{"result": 0}"#
        try await client(host: host, replies: ["createfolder": ok, "copyfolder": ok])
            .copyFolder(path: "/temp/2026/12", toPath: "/temp/12 2")

        let requests = StubHTTP.requests(host: host)
        try #require(methods(host) == ["createfolder", "copyfolder"])
        #expect(requests[0].query("path") == "/temp/12 2")
        #expect(requests[1].query("path") == "/temp/2026/12")
        #expect(requests[1].query("topath") == "/temp/12 2")
        #expect(requests[1].query("copycontentonly") == "1")
    }

    @Test("A copy that fails leaves nothing behind")
    func cleansUp() async throws {
        let host = StubHTTP.uniqueHost("pcloud")
        let client = client(host: host, replies: [
            "createfolder": #"{"result": 0}"#,
            "copyfolder": #"{"result": 2008, "error": "User is over quota."}"#,
            "deletefolderrecursive": #"{"result": 0}"#,
        ])
        await #expect {
            try await client.copyFolder(path: "/Docs", toPath: "/Backup/Docs")
        } throws: { error in
            if case CloudProviderError.quotaExceeded = error { return true }
            return false
        }
        try #require(methods(host) == ["createfolder", "copyfolder", "deletefolderrecursive"])
        #expect(StubHTTP.requests(host: host)[2].query("path") == "/Backup/Docs")
    }

    @Test("A folder that is already there is neither filled nor removed")
    func leavesExistingAlone() async throws {
        let host = StubHTTP.uniqueHost("pcloud")
        let client = client(host: host, replies: [
            "createfolder": #"{"result": 2004, "error": "File or folder already exists."}"#,
        ])
        await #expect {
            try await client.copyFolder(path: "/Docs", toPath: "/Backup/Docs")
        } throws: { error in
            if case CloudProviderError.commandFailed(let message) = error { return message.contains("Docs") }
            return false
        }
        #expect(methods(host) == ["createfolder"])
    }
}
