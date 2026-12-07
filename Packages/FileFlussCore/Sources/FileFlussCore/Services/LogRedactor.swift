import Foundation

/// Last line of defence for the support log: masks what looks like a
/// credential before a line is stored. Providers must still never log
/// secrets, but a server's error body may echo a token, an error description
/// may carry a signed URL, and the user hands the saved log to strangers on
/// GitHub. Mirrors the Windows port's `LogRedactor`.
public enum LogRedactor {
    public static let mask = "<redacted>"

    /// `text` with tokens, passwords, cookies and URL credentials masked.
    public static func redact(_ text: String) -> String {
        if text.isEmpty { return text }

        // One pass over the bytes decides which patterns can match at all,
        // so the common message ("Listing /Photos") costs almost nothing.
        var hasColon = false, hasEquals = false, hasAt = false, hasSpace = false
        for byte in text.utf8 {
            switch byte {
            case UInt8(ascii: ":"): hasColon = true
            case UInt8(ascii: "="): hasEquals = true
            case UInt8(ascii: "@"): hasAt = true
            case UInt8(ascii: " "), UInt8(ascii: "\t"): hasSpace = true
            default: break
            }
        }
        if !hasColon && !hasEquals && !hasSpace { return text }

        var result = text
        if hasSpace {
            result = replace(authorizationScheme, in: result, with: "$1 \(mask)")
        }
        if hasColon {
            result = replace(secretHeader, in: result, with: "$1: \(mask)")
            result = replace(secretJSON, in: result, with: "\"$1\":\"\(mask)\"")
        }
        if hasEquals {
            result = replace(secretParameter, in: result, with: "$1$2=\(mask)")
        }
        if hasAt && hasColon {
            result = replace(urlCredentials, in: result, with: "$1\(mask)@")
        }
        return result
    }

    private static func replace(_ regex: NSRegularExpression?, in text: String, with template: String) -> String {
        guard let regex else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }

    // MARK: - Patterns (compiled once)

    /// "Bearer eyJ…", "Basic dXNlcjpwYXNz". A credential has a digit, a
    /// capital or a symbol in it, which keeps prose such as "Basic
    /// authentication" readable.
    private static let authorizationScheme = try? NSRegularExpression(
        pattern: #"\b((?i:Bearer|Basic|Digest))\s+(?=[A-Za-z0-9\-._~+/=]*[0-9A-Z\-._~+/=])[A-Za-z0-9\-._~+/=]{8,}"#
    )

    /// "Authorization: …", "Cookie: …", "Set-Cookie: …" up to the end of the line.
    private static let secretHeader = try? NSRegularExpression(
        pattern: #"\b(Authorization|Proxy-Authorization|Set-Cookie|Cookie|X-Auth-Token|X-Api-Key|X-Amz-Security-Token|X-Storage-Token|X-SYNO-TOKEN|X-SEAFILE-OTP|Dropbox-API-Select-User)\s*:\s*[^\r\n]+"#,
        options: [.caseInsensitive]
    )

    /// A JSON string member whose name says it holds a secret. The value may
    /// be cut off at the end of the text (a truncated response body), so a
    /// missing closing quote still counts.
    private static let secretJSON = try? NSRegularExpression(
        pattern: #""((?:access|refresh|id|auth|session|upload|api|bearer|csrf|js|bds)?_?token|accessToken|refreshToken|idToken|authToken|sessionToken|password|passwd|client_secret|clientSecret|secret|api_?key|apiKey|private_?key|privateKey|masterKeys?|master_keys?|privk|k|mnemonic|cookie|sid|_sid|csid|tsid|authSid|session_?id|sessionId|auth|synotoken|qtoken|vtoken|personalToken|secretAccessKey|uploadKey|otp_code|ndus)"\s*:\s*"(?:[^"\\]|\\.)*(?:"|\\?\z)"#,
        options: [.caseInsensitive]
    )

    /// A query, form or "name=value" parameter whose name says it holds a secret.
    private static let secretParameter = try? NSRegularExpression(
        pattern: #"(^|[?&;,\s"'(])((?:access_|refresh_|id_|auth_|session_|js|bds)?token|authtoken|auth|password|passwd|pwd|secret|client_secret|code|code_verifier|otp_code|api_?key|key|uploadKey|ndus|sig|signature|x-amz-signature|x-amz-credential|x-amz-security-token|x-goog-signature|x-goog-credential|sid|_sid|csid|tsid|session_?id|upload_id|synotoken|qtoken|vtoken)=([^&\s"'#,;)]+)"#,
        options: [.caseInsensitive]
    )

    /// "https://user:password@host": user info with a password.
    private static let urlCredentials = try? NSRegularExpression(
        pattern: #"\b([a-z][a-z0-9+.\-]*://)[^/\s:@]+:[^/\s@]*@"#,
        options: [.caseInsensitive]
    )
}
