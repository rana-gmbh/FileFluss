import CryptoKit
import Foundation
import Testing
@testable import FileFlussCore

@Suite("115")
struct Cloud115Tests {

    // MARK: - Encodings

    @Test("RSA with 115's public key matches a modexp computed elsewhere")
    func rsaPublicOperation() throws {
        let block: [UInt8] = [0, 2] + Array(1...125) + [0]
        let expected = Cloud115Crypto.hexBytes(
            "5ead52bfd362414e7caded2d545d2627d70c40ac0eb13fdead3fcba13a8b2da12f20010bf391829f897e7b50b65d94e6"
                + "6bf83d04bd1ccbe079ca25139c6f39da81f880e722989cb4898c24b3e45cd36b1aafc5c9f77d885ae0370167d28ba4e9"
                + "311d9f625867656a3a0c39c44a793329e4e527eb2940ade6c3d134159746f462"
        )
        #expect(try Cloud115Crypto.rsaPublic(block) == expected)
    }

    @Test("M115 requests come out as whole RSA blocks")
    func m115EncodeLength() throws {
        let payload = Array(#"{"pickcode":"abcdefghijklmnop"}"#.utf8)
        let encoded = try Cloud115Crypto.m115Encode(payload, key: Cloud115Crypto.m115Key())
        let raw = try #require(Data(base64Encoded: encoded))
        #expect(raw.count == 128)
    }

    @Test("The XOR scrambling undoes itself")
    func xorTransformIsAnInvolution() {
        let key = Cloud115Crypto.xorDeriveKey(Array(0..<16), size: 4)
        let original: [UInt8] = Array("hello, 115 – a payload of odd length".utf8)
        var data = original
        Cloud115Crypto.xorTransform(&data, key: key)
        #expect(data != original)
        Cloud115Crypto.xorTransform(&data, key: key)
        #expect(data == original)
    }

    @Test("CRC-32 is the IEEE one")
    func crc32() {
        #expect(Cloud115Crypto.crc32(Array("123456789".utf8)) == 0xCBF4_3926)
    }

    @Test("LZ4 blocks with literals and a back reference decode")
    func lz4() throws {
        // "abc", then 9 bytes copied from 3 back, then "!".
        let block: [UInt8] = [0x35, 0x61, 0x62, 0x63, 0x03, 0x00, 0x10, 0x21]
        let output = try Cloud115Crypto.lz4DecompressBlock(block, maxOutput: 100)
        #expect(String(decoding: output, as: UTF8.self) == "abcabcabcabc!")
    }

    @Test("A broken LZ4 reference is refused, not read out of bounds")
    func lz4Broken() {
        #expect(throws: (any Error).self) {
            try Cloud115Crypto.lz4DecompressBlock([0x10, 0x61, 0x09, 0x00], maxOutput: 100)
        }
    }

    @Test("An EC115 answer decrypts to its LZ4 payload")
    func ecRoundTrip() throws {
        let json = Array(#"{"status":2,"statuscode":0}"#.utf8)
        // One literal-only LZ4 sequence: length nibble 15, then the rest.
        var block: [UInt8] = [0xF0, UInt8(json.count - 15)] + json
        block = [UInt8(block.count & 0xff), UInt8(block.count >> 8)] + block
        let encrypted = try Cloud115Crypto.ecEncrypt(block)
        #expect(try Cloud115Crypto.ecDecrypt(encrypted) == json)
    }

    @Test("The k_ec token is 48 bytes with its CRC at the end")
    func ecToken() throws {
        let token = try #require(Data(base64Encoded: Cloud115Crypto.ecToken(timestamp: 1_796_304_134)))
        let bytes = [UInt8](token)
        #expect(bytes.count == 48)
        // The time, in seconds, little-endian in bytes 20…23, masked with byte 15.
        let mask = bytes[15]
        let time = (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[20 + $1] ^ mask) << (8 * $1) }
        #expect(time == 1_796_304_134)
        let crc = Cloud115Crypto.crc32(Array("^j>WD3Kr?J2gLFjD4W2y@".utf8) + Array(bytes[0..<44]))
        #expect(bytes[44..<48].elementsEqual([UInt8(crc & 0xff), UInt8((crc >> 8) & 0xff), UInt8((crc >> 16) & 0xff), UInt8(crc >> 24)]))
    }

    @Test("The upload token carries the client version it is told")
    func uploadToken() {
        let fileID = "3F786850E387550FDAB836ED7E6DC881DE23001B"
        func token(_ signKey: String, _ signValue: String, _ version: String) -> String {
            Cloud115Crypto.uploadToken(
                userID: "103708085", fileID: fileID, fileSize: "12", signKey: signKey, signValue: signValue,
                timestamp: "1796304134000", appVersion: version)
        }
        // Golden values worked out apart from this code.
        #expect(token("", "", "36.0.1") == "a22d6cfe59fff8198fd2dcec2fbf8c51")
        #expect(token("2BC2FE51", "ABCDEF", "36.0.1") == "d5332deae1c79d1b0224672292ae4791")
        #expect(token("", "", "27.0.5.7") != token("", "", "36.0.1"))
    }

    @Test("The upload start is laid out as 115's own clients send it")
    func cookieInitForm() {
        func form(_ signKey: String, _ signValue: String) -> [(String, String)] {
            Cloud115APIClient.cookieInitForm(
                userID: "103708085", userKey: "key", name: "a b.txt", size: 12,
                fileID: "3F786850E387550FDAB836ED7E6DC881DE23001B", target: "U_1_42",
                signKey: signKey, signValue: signValue, timestamp: "1796304134")
        }
        let first = form("", "")
        // 115 refuses an appid, and a layout other than its clients'.
        #expect(first.map(\.0) == ["appversion", "fileid", "filename", "filesize", "sig", "t", "target", "token", "topupload", "userid", "userkey"])
        let values = Dictionary(uniqueKeysWithValues: first)
        #expect(values["appversion"] == Cloud115Crypto.uploadAppVersion)
        #expect(values["userkey"] == "key")
        #expect(values["token"] == Cloud115Crypto.uploadToken(
            userID: "103708085", fileID: "3F786850E387550FDAB836ED7E6DC881DE23001B", fileSize: "12",
            signKey: "", signValue: "", timestamp: "1796304134", appVersion: Cloud115Crypto.uploadAppVersion))
        #expect(form("2BC2FE51", "ABCDEF").map(\.0).contains("sign_key"))
        #expect(form("2BC2FE51", "ABCDEF").map(\.0) == form("2BC2FE51", "ABCDEF").map(\.0).sorted())
        #expect(Cloud115APIClient.uploadUserAgent.contains("115disk/\(Cloud115Crypto.uploadAppVersion)"))
    }

    @Test("OSS V1 signatures sort the x-oss headers")
    func ossSignature() {
        let header = Cloud115Crypto.ossAuthorization(
            method: "PUT",
            contentType: "application/octet-stream",
            date: "Thu, 03 Dec 2026 12:00:00 GMT",
            ossHeaders: ["x-oss-security-token": "tok", "X-OSS-Callback": "Y2I="],
            resource: "/bucket/obj/key",
            accessKeyID: "id",
            accessKeySecret: "secret"
        )
        #expect(header == "OSS id:MCvpNxvD9wMjwLXgQXNBSjxikB0=")
    }

    // MARK: - Listings

    @Test("Open Platform listings: folders, files, and the recycle bin left out")
    func openListing() throws {
        let json = try object(#"""
        {"state":true,"cid":"2000000000000000001","count":3,"data":[
          {"fid":"2000000000000000002","aid":"1","pid":"2000000000000000001","fc":"0","fn":"Fotos","upt":1764000000},
          {"fid":"2000000000000000003","aid":"1","fc":"1","fn":"Bericht.pdf","fs":12345,"pc":"abcpick","sha1":"AABBCC","upt":1764000100},
          {"fid":"2000000000000000004","aid":"7","fc":"1","fn":"Gelöscht.txt","fs":1}
        ]}
        """#)
        let page = try Cloud115APIClient.openListingPage(json, folderID: "2000000000000000001")
        #expect(page.entries.map(\.name) == ["Fotos", "Bericht.pdf"])
        #expect(page.entries[0].isFolder)
        #expect(page.entries[1].id == "2000000000000000003")
        #expect(page.entries[1].pickCode == "abcpick")
        #expect(page.entries[1].size == 12345)
        #expect(page.consumed == 3)
        #expect(page.entries[1].cloudFileItem(parentPath: "/Docs").path == "/Docs/Bericht.pdf")
    }

    @Test("A listing for another folder than asked is not taken for it")
    func openListingForWrongFolder() throws {
        // 115 answers an id it doesn't know with the root.
        let json = try object(#"{"state":true,"cid":0,"count":1,"data":[{"fid":"1","fc":"0","fn":"A"}]}"#)
        #expect(throws: (any Error).self) { try Cloud115APIClient.openListingPage(json, folderID: "123") }
    }

    @Test("Web API listings: a folder's id is its cid, a file's its fid")
    func cookieListing() throws {
        let json = try object(#"""
        {"state":true,"cid":"0","count":2,"data":[
          {"cid":"3000000000000000001","pid":"0","n":"Musik","t":"1764000000"},
          {"fid":"3000000000000000002","cid":"0","n":"Lied.mp3","s":"4096","pc":"pick2","sha":"DDEE","t":"2026-12-03 15:04"}
        ]}
        """#)
        let page = try Cloud115APIClient.cookieListingPage(json, folderID: "0")
        #expect(page.entries.count == 2)
        #expect(page.entries[0].isFolder && page.entries[0].id == "3000000000000000001")
        #expect(!page.entries[1].isFolder && page.entries[1].id == "3000000000000000002")
        #expect(page.entries[1].size == 4096)
        // 15:04 in China is 07:04 UTC.
        let expected = ISO8601DateFormatter().date(from: "2026-12-03T07:04:00Z")
        #expect(page.entries[1].modified == expected)
    }

    @Test("A download link is found under the file's id")
    func downloadLink() throws {
        let data = try object(#"{"2323423573680609857":{"file_name":"a.txt","url":{"url":"https://cdn.115.com/a?t=1"}}}"#)
        #expect(Cloud115APIClient.firstDownloadLink(data) == "https://cdn.115.com/a?t=1")
        let none = try object(#"{"1":{"file_name":"a.txt","url":false}}"#)
        #expect(Cloud115APIClient.firstDownloadLink(none) == nil)
    }

    @Test("Codes that end the sign-in")
    func authCodes() {
        #expect(Cloud115APIClient.isAuthCode(99))
        #expect(Cloud115APIClient.isAuthCode(40140125))
        #expect(Cloud115APIClient.isAuthCode(990001))
        #expect(!Cloud115APIClient.isAuthCode(20004))
    }

    @Test("The range check hashes both ends of the range")
    func rangeHash() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("115-range-\(UUID().uuidString)")
        try Data("0123456789".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        // SHA-1 of "2345".
        #expect(try Cloud115APIClient.sha1(of: url, range: "2-5") == "D2F75E8204FEDF2EACD261E2461B2964E3BFD5BE")
        let digest = try Cloud115APIClient.digest(of: url)
        #expect(digest.size == 10)
        #expect(digest.sha1 == digest.preID)
        #expect(digest.sha1 == "87ACEC17CD9DCD20A716CC2CF67417B71C8A7016")
    }

    @Test("A range past the end hashes what the file has, without reading the range in one piece")
    func rangePastTheEnd() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("115-range-\(UUID().uuidString)")
        try Data("0123456789".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        func hex(_ text: String) -> String {
            Insecure.SHA1.hash(data: Data(text.utf8)).map { String(format: "%02X", $0) }.joined()
        }

        // "89": the file ends there, however far the server's range goes —
        // even past anything that could be read in one piece.
        #expect(try Cloud115APIClient.sha1(of: url, range: "8-20") == hex("89"))
        #expect(try Cloud115APIClient.sha1(of: url, range: "8-\(Int64.max)") == hex("89"))

        // Starting past the end: nothing to hash.
        #expect(try Cloud115APIClient.sha1(of: url, range: "50-60") == hex(""))

        // A backwards, negative or malformed range is an invalid answer.
        for range in ["5-2", "-5-10", "-1-3", "1-2-3", "a-3", ""] {
            #expect(throws: CloudProviderError.self) { try Cloud115APIClient.sha1(of: url, range: range) }
        }
    }

    @Test("Hashing stops when the upload is cancelled")
    func hashingIsCancellable() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("115-cancel-\(UUID().uuidString)")
        try Data(count: 64 * 1024).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let digest = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try Cloud115APIClient.digest(of: url)
        }
        await #expect(throws: CancellationError.self) { try await digest.value }

        let range = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try Cloud115APIClient.sha1(of: url, range: "0-1000")
        }
        await #expect(throws: CancellationError.self) { try await range.value }
    }

    @Test("Forms are encoded with only unreserved ASCII left as it is")
    func formEncoding() {
        let body = String(decoding: Cloud115APIClient.formEncode([("a b", "x+y"), ("fid[0]", "ö")]), as: UTF8.self)
        #expect(body == "a%20b=x%2By&fid%5B0%5D=%C3%B6")
    }

    private func object(_ text: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }
}
