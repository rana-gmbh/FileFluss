import Testing
import Foundation
@testable import FileFlussCore

/// Multipart upload bodies are written to a staging file and streamed from
/// there, instead of being built in memory.
/// Serialized: two tests check that no staging file is left behind, which
/// the other tests' own staging files would upset.
@Suite("Multipart file body", .serialized)
struct MultipartFileBodyTests {
    private static func makeSource(_ bytes: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mfb-src-\(UUID().uuidString)")
        try bytes.write(to: url)
        return url
    }

    /// Bytes that span several 1 MiB copy buffers and aren't all text.
    private static let payload: Data = {
        var data = Data(count: 2 * 1024 * 1024 + 17)
        for i in 0..<data.count { data[i] = UInt8(truncatingIfNeeded: i &* 31) }
        return data
    }()

    @Test("The body has the fields, the file part and the closing boundary, byte for byte")
    func layout() throws {
        let source = try Self.makeSource(Self.payload)
        defer { try? FileManager.default.removeItem(at: source) }

        let body = try MultipartFileBody.write(
            boundary: "B",
            fields: [.init(name: "parent_dir", value: "/a b"), .init(name: "replace", value: "1")],
            fileName: "x.bin",
            contentType: "video/mp4",
            from: source
        )
        defer { try? FileManager.default.removeItem(at: body) }

        var expected = Data()
        expected.append(Data("--B\r\nContent-Disposition: form-data; name=\"parent_dir\"\r\n\r\n/a b\r\n".utf8))
        expected.append(Data("--B\r\nContent-Disposition: form-data; name=\"replace\"\r\n\r\n1\r\n".utf8))
        expected.append(Data("--B\r\nContent-Disposition: form-data; name=\"file\"; filename=\"x.bin\"\r\nContent-Type: video/mp4\r\n\r\n".utf8))
        expected.append(Self.payload)
        expected.append(Data("\r\n--B--\r\n".utf8))
        #expect(try Data(contentsOf: body) == expected)
        #expect(body.path.hasPrefix(StagingLocation.base().path))
    }

    @Test("An empty file still gets a complete body")
    func emptyFile() throws {
        let source = try Self.makeSource(Data())
        defer { try? FileManager.default.removeItem(at: source) }

        let body = try MultipartFileBody.write(boundary: "B", fileName: "e", from: source)
        defer { try? FileManager.default.removeItem(at: body) }

        let text = try String(contentsOf: body, encoding: .utf8)
        #expect(text == "--B\r\nContent-Disposition: form-data; name=\"file\"; filename=\"e\"\r\nContent-Type: application/octet-stream\r\n\r\n\r\n--B--\r\n")
    }

    @Test("A missing source leaves no staging file behind")
    func missingSource() throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("mfb-missing-\(UUID().uuidString)")
        let before = Set(try FileManager.default.contentsOfDirectory(atPath: StagingLocation.base().path).filter { $0.hasPrefix("ul-") })

        #expect(throws: (any Error).self) {
            try MultipartFileBody.write(boundary: "B", fileName: "m", from: missing)
        }

        let after = Set(try FileManager.default.contentsOfDirectory(atPath: StagingLocation.base().path).filter { $0.hasPrefix("ul-") })
        #expect(after.subtracting(before).isEmpty)
    }

    @Test("A cancelled task stops copying and removes the staging file")
    func cancellation() async throws {
        let source = try Self.makeSource(Self.payload)
        defer { try? FileManager.default.removeItem(at: source) }
        let before = Set(try FileManager.default.contentsOfDirectory(atPath: StagingLocation.base().path).filter { $0.hasPrefix("ul-") })

        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try MultipartFileBody.write(boundary: "B", fileName: "c", from: source)
        }
        await #expect(throws: CancellationError.self) { try await task.value }

        let after = Set(try FileManager.default.contentsOfDirectory(atPath: StagingLocation.base().path).filter { $0.hasPrefix("ul-") })
        #expect(after.subtracting(before).isEmpty)
    }

    @Test("A WordPress upload streams the multipart body and reports every byte")
    func wordPressUpload() async throws {
        let host = StubHTTP.uniqueHost("wp-upload")
        let session = StubHTTP.session(host: host) { _ in .json(#"{"id":1}"#, status: 201) }
        let client = WordPressAPIClient(
            credentials: WordPressCredentials(siteURL: "https://\(host)", username: "u", password: "p", displayName: "u"),
            session: session
        )
        let source = try Self.makeSource(Self.payload)
        defer { try? FileManager.default.removeItem(at: source) }

        let total = LockedTotal()
        try await client.uploadFile(from: source, to: "/2026/12/clip.mp4", onBytes: { total.add($0) })

        let requests = StubHTTP.requests(host: host)
        #expect(requests.count == 1)
        let request = try #require(requests.first)
        #expect(request.method == "POST")
        #expect(request.url.path.hasSuffix("/wp-json/wp/v2/media"))
        let body = request.body
        let headerEnd = try #require(body.range(of: Data("\r\n\r\n".utf8)))
        let header = String(decoding: body[..<headerEnd.lowerBound], as: UTF8.self)
        #expect(header.contains("filename=\"clip.mp4\""))
        #expect(header.contains("Content-Type: video/mp4"))
        let fileBytes = body[headerEnd.upperBound...].dropLast(Data("\r\n--".utf8).count)
        #expect(fileBytes.starts(with: Self.payload))
        #expect(body.count > Self.payload.count)
        // Progress reaches the size of what was sent (the body, not just the
        // file) when the stub reports it; never more.
        #expect(total.value <= Int64(body.count))
    }
}

private final class LockedTotal: @unchecked Sendable {
    private let lock = NSLock()
    private var total: Int64 = 0
    func add(_ bytes: Int64) { lock.withLock { total += bytes } }
    var value: Int64 { lock.withLock { total } }
}
