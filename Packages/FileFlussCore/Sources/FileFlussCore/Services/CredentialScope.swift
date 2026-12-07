import Foundation

/// Decides where login details may go.
public enum CredentialScope {

    /// Whether a request to `target` may carry credentials meant for
    /// `origin`: the same host and port, over a connection no weaker than the
    /// original. Moving up from `http` to `https` is fine, the other way round
    /// would send the password in the clear.
    public static func allows(_ target: URL?, for origin: URL?) -> Bool {
        guard let target, let origin,
              let targetHost = target.host?.lowercased(),
              targetHost == origin.host?.lowercased() else { return false }
        let targetScheme = target.scheme?.lowercased()
        let originScheme = origin.scheme?.lowercased()
        switch (originScheme, targetScheme) {
        case ("https", "https"), ("http", "http"):
            return effectivePort(target) == effectivePort(origin)
        case ("http", "https"):
            // The usual upgrade, on the standard ports only.
            return effectivePort(origin) == 80 && effectivePort(target) == 443
        default:
            return false
        }
    }

    private static func effectivePort(_ url: URL) -> Int? {
        url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80)
    }

    /// Whether a password sent to `address` would cross a network in the
    /// clear. Addresses on this Mac or the local network don't count: home
    /// NAS units are often reached over plain HTTP, and that's a fair choice.
    public static func exposesPassword(address: String) -> Bool {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.hasPrefix("http://"), let host = URLComponents(string: trimmed)?.host else { return false }
        if host == "localhost" || host.hasSuffix(".local") || host.hasSuffix(".localhost") { return false }
        let octets = host.split(separator: ".").compactMap { Int($0) }
        guard octets.count == 4 else { return true }
        switch (octets[0], octets[1]) {
        case (10, _), (127, _), (192, 168), (169, 254): return false
        case (172, 16...31): return false
        default: return true
        }
    }
}

// MARK: - Redirects

extension CredentialScope {
    /// The headers that carry a login and are set by hand on requests.
    static let credentialHeaders = ["Authorization", "Cookie"]

    /// Whether a redirect from `origin` to `target` may keep the credential
    /// headers set on the original request: the same host, and not down from
    /// `https` to `http`. A port change on the same host (a NAS sending
    /// http://nas:5000 on to https://nas:5001) keeps them.
    public static func allowsRedirect(to target: URL?, from origin: URL?) -> Bool {
        guard let target, let origin,
              let targetHost = target.host?.lowercased(),
              targetHost == origin.host?.lowercased() else { return false }
        let isDowngrade = origin.scheme?.lowercased() == "https" && target.scheme?.lowercased() != "https"
        return !isDowngrade
    }

    /// `request`, the next hop of a redirect from `origin`, without its
    /// `Authorization` and `Cookie` headers when they mustn't follow it.
    /// URLSession copies hand-set headers onto a redirected request, so a
    /// server (or anyone who can make it redirect) could otherwise collect
    /// them on another host or in the clear. The redirect itself goes ahead.
    public static func redirectRequest(_ request: URLRequest, from origin: URL?) -> URLRequest {
        guard !allowsRedirect(to: request.url, from: origin) else { return request }
        var stripped = request
        for header in credentialHeaders {
            stripped.setValue(nil, forHTTPHeaderField: header)
        }
        return stripped
    }
}

/// URLSession delegate that keeps hand-set credential headers from following
/// a redirect to another host or down to plain HTTP. Sessions that need more
/// (a certificate pin) subclass it.
public class CredentialRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    override public init() {
        super.init()
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(CredentialScope.redirectRequest(request, from: task.originalRequest?.url))
    }
}

extension URLSession {
    /// `URLSession.shared`'s configuration, for requests that set
    /// `Authorization` or `Cookie` by hand: those headers are dropped on a
    /// redirect to another host or down to plain HTTP.
    public static let credentialSafe = URLSession(
        configuration: .default, delegate: CredentialRedirectDelegate(), delegateQueue: nil
    )

    /// A session with `configuration` that drops credential headers on a
    /// redirect to another host or down to plain HTTP.
    static func credentialSafe(configuration: URLSessionConfiguration) -> URLSession {
        URLSession(configuration: configuration, delegate: CredentialRedirectDelegate(), delegateQueue: nil)
    }
}
