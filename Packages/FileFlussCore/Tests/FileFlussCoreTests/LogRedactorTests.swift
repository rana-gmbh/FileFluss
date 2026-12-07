import Testing
import Foundation
@testable import FileFlussCore

@Suite("LogRedactor")
struct LogRedactorTests {
    private let mask = LogRedactor.mask

    @Test("Query and form values of secret parameters are masked", arguments: [
        "access_token", "refresh_token", "auth", "sid", "_sid", "passwd", "password",
        "token", "code", "client_secret", "otp_code", "jsToken", "bdstoken", "uploadKey", "ndus",
    ])
    func queryParameter(name: String) {
        let text = "GET https://api.example.com/x?path=%2FPhotos&\(name)=S3cr3tValue123&limit=10"
        let redacted = LogRedactor.redact(text)
        #expect(!redacted.contains("S3cr3tValue123"))
        #expect(redacted.contains("\(name)=\(mask)"))
        #expect(redacted.contains("path=%2FPhotos"))
        #expect(redacted.contains("limit=10"))

        let form = "body: grant_type=authorization_code&\(name)=S3cr3tValue123"
        #expect(!LogRedactor.redact(form).contains("S3cr3tValue123"))
    }

    @Test("JSON string values of secret members are masked", arguments: [
        "access_token", "refresh_token", "auth", "sid", "_sid", "passwd", "password",
        "token", "client_secret", "otp_code", "jsToken", "bdstoken", "uploadKey", "ndus",
        "mnemonic", "masterKey", "masterKeys", "privk", "k", "cookie", "apiKey", "secret",
    ])
    func jsonMember(name: String) {
        let text = #"HTTP 400: {"error":"invalid","\#(name)": "S3cr3tValue123","path":"/Photos"}"#
        let redacted = LogRedactor.redact(text)
        #expect(!redacted.contains("S3cr3tValue123"))
        #expect(redacted.contains(#""\#(name)":"\#(mask)""#))
        #expect(redacted.contains(#""path":"/Photos""#))
        #expect(redacted.contains(#""error":"invalid""#))
    }

    @Test("A JSON value cut off at the end of the text is still masked")
    func unterminatedJSONValue() {
        let text = #"Response body: {"user":"a@b.c","access_token":"eyJhbGciOiJIUzI1NiJ9.abcdef"#
        let redacted = LogRedactor.redact(text)
        #expect(!redacted.contains("eyJhbGciOiJIUzI1NiJ9"))
        #expect(redacted.hasSuffix(#""access_token":"\#(mask)""#))

        let trailingBackslash = #"{"password":"abc\"#
        #expect(!LogRedactor.redact(trailingBackslash).contains("abc"))
    }

    @Test("JSON values with escaped quotes are masked whole")
    func escapedQuotes() {
        let text = #"{"password":"pa\"ss\"word","x":1}"#
        let redacted = LogRedactor.redact(text)
        #expect(redacted == #"{"password":"\#(mask)","x":1}"#)
    }

    @Test("Bearer, Basic and Digest credentials are masked")
    func authorizationSchemes() {
        #expect(LogRedactor.redact("sent Bearer eyJhbGciOiJSUzI1NiJ9.payload.sig") == "sent Bearer \(mask)")
        #expect(LogRedactor.redact("using basic dXNlcjpwYXNzd29yZA==") == "using basic \(mask)")
        #expect(!LogRedactor.redact("Digest username=abc123DEF456").contains("abc123DEF456"))
        // Prose stays readable.
        #expect(LogRedactor.redact("Basic authentication failed") == "Basic authentication failed")
    }

    @Test("Authorization, Cookie and Set-Cookie header values are masked")
    func headers() {
        #expect(LogRedactor.redact("Authorization: Token abcdef") == "Authorization: \(mask)")
        #expect(LogRedactor.redact("Cookie: ndus=Y2xpZW50; BDUSS=abc") == "Cookie: \(mask)")
        #expect(LogRedactor.redact("set-cookie: session=xyz; Path=/; HttpOnly") == "set-cookie: \(mask)")
        let multi = LogRedactor.redact("Headers:\nCookie: a=b\nContent-Type: text/html")
        #expect(multi == "Headers:\nCookie: \(mask)\nContent-Type: text/html")
    }

    @Test("Passwords in URL user info are masked")
    func urlCredentials() {
        let redacted = LogRedactor.redact("PROPFIND https://alice:hunter2@dav.example.com/remote.php")
        #expect(redacted == "PROPFIND https://\(mask)@dav.example.com/remote.php")
    }

    @Test("Ordinary messages pass through unchanged", arguments: [
        "Listing /Users/alice/Documents/Projects/2026 Report.pdf",
        "Connecting to nas.local:5006 over https",
        "copy /Photos/a.jpg → /Backup/Photos/a.jpg (deleteSource=false)",
        "HTTP 404 from https://api.dropboxapi.com/2/files/list_folder",
        "transferItemsToSubfolder 3 item(s) → /Docs (deleteSource=true)",
        "SFTP ls: drwxr-xr-x 2 alice staff 64 Dec  6 10:00 Photos",
        "Upload chunk 3/10 to graph.microsoft.com, size=10485760",
        "",
    ])
    func unchanged(message: String) {
        #expect(LogRedactor.redact(message) == message)
    }

    @Test("SupportLogger stores the redacted message")
    func loggerRedacts() {
        let start = Date()
        let logger = SupportLogger()
        logger.log("callback ?code=4/0AbCdEf123&state=xyz", category: "test")
        let entries = logger.snapshot(since: start)
        #expect(entries.last?.message == "callback ?code=\(mask)&state=xyz")
    }
}

@Suite("FTP curl config escaping")
struct FTPConfigEscapeTests {
    @Test("Line breaks, quotes and backslashes cannot end the config entry")
    func escapesLineBreaks() {
        let escaped = FTPAPIClient.escapeForConfig("pa\"ss\\w\r\nord\n--upload-file /etc/passwd")
        #expect(!escaped.contains("\n"))
        #expect(!escaped.contains("\r"))
        #expect(escaped == #"pa\"ss\\w\r\nord\n--upload-file /etc/passwd"#)
    }
}
