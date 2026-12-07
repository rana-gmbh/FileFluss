import AppKit
import Foundation
import Network
import os
import FileFlussCore

private let oauthLog = Logger(subsystem: "com.rana.FileFluss", category: "loopbackOAuth")

/// macOS implementation of `OAuthAuthenticator`. Each call:
/// 1. Starts an `NWListener` on a random TCP port (`http://localhost:<port>`).
/// 2. Asks the provider to build the authorize URL with that loopback as
///    the redirect URI.
/// 3. Opens the system browser at that URL via `NSWorkspace`.
/// 4. Waits up to 5 minutes for the browser to redirect back to the
///    loopback listener with `?code=…&state=…`.
/// 5. Returns the callback URL plus the redirect URI string (the provider
///    has to pass the same string to its token-exchange POST).
///
/// Generalised out of each OAuth provider's inline NWListener block — Box,
/// Dropbox, Google Drive, OneDrive, and NextCloud all had near-identical
/// copies of this code. Centralising here lets the package stay platform-
/// agnostic and lets iOS plug in `ASWebAuthenticationSession` for the
/// same call site.
struct LoopbackOAuthAuthenticator: OAuthAuthenticator {
    /// How long to wait for the user to complete the browser handshake.
    private static let timeout: TimeInterval = 300

    func authenticate(
        callbackURLScheme: String,
        callbackPath: String,
        authURLBuilder: @escaping @Sendable (_ redirectURI: String) -> URL
    ) async throws -> OAuthCallback {
        try await authenticate(
            callbackURLScheme: callbackURLScheme,
            callbackPath: callbackPath,
            loopback: .localhost,
            authURLBuilder: authURLBuilder
        )
    }

    func authenticate(
        callbackURLScheme _: String,
        callbackPath _: String,
        loopback: OAuthLoopbackRedirect,
        authURLBuilder: @escaping @Sendable (_ redirectURI: String) -> URL
    ) async throws -> OAuthCallback {
        let listener: NWListener
        if case .fixedLocalhost(let ports) = loopback {
            guard let port = ports.first(where: Self.isPortFree),
                  let endpointPort = NWEndpoint.Port(rawValue: port) else {
                throw CloudProviderError.commandFailed(L10n.text("The sign-in needs a free local port, and all of them are in use by other apps."))
            }
            listener = try NWListener(using: Self.loopbackParameters(), on: endpointPort)
        } else {
            listener = try NWListener(using: Self.loopbackParameters(), on: .any)
        }
        let guard_ = ContinuationGuard<OAuthCallback>()

        return try await withCheckedThrowingContinuation { continuation in
            guard_.setContinuation(continuation)

            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard let port = listener.port?.rawValue else { return }
                    let redirectURI = Self.redirectURI(port: port, loopback: loopback)
                    let authURL = authURLBuilder(redirectURI)
                    DispatchQueue.main.async {
                        NSWorkspace.shared.open(authURL)
                    }
                    // Stash the redirect URI on the guard so it survives
                    // until the new-connection handler resumes.
                    guard_.setRedirectURI(redirectURI)
                case .failed(let error):
                    guard_.resume(throwing: CloudProviderError.networkError(error))
                default:
                    break
                }
            }

            listener.newConnectionHandler = { connection in
                // Defence in depth: the loopback-only parameters should make
                // off-machine peers unreachable already.
                guard connection.endpoint.isLoopbackPeer else {
                    connection.cancel()
                    return
                }
                connection.start(queue: .global())
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
                    guard let data, let requestString = String(data: data, encoding: .utf8) else {
                        connection.cancel()
                        return
                    }

                    guard let firstLine = requestString.components(separatedBy: "\r\n").first,
                          let urlPart = firstLine.split(separator: " ").dropFirst().first else {
                        connection.cancel()
                        return
                    }

                    let callbackURLString = "http://localhost\(urlPart)"
                    let components = URLComponents(string: callbackURLString)

                    if let errorParam = components?.queryItems?.first(where: { $0.name == "error" })?.value {
                        oauthLog.error("[OAuth] error: \(errorParam)")
                        let errorHTML = "<!DOCTYPE html><html><body><h2>Authentication failed</h2><p>\(Self.htmlEscaped(errorParam))</p><p>You can close this window.</p></body></html>"
                        let response = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(errorHTML.utf8.count)\r\nConnection: close\r\n\r\n\(errorHTML)"
                        connection.send(content: response.data(using: .utf8), completion: .contentProcessed { _ in
                            connection.cancel()
                        })
                        listener.cancel()
                        guard_.resume(throwing: CloudProviderError.unauthorized)
                        return
                    }

                    guard components?.queryItems?.contains(where: { $0.name == "code" }) == true else {
                        // Favicon / preflight / DNS probe — keep listening.
                        let emptyResponse = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                        connection.send(content: emptyResponse.data(using: .utf8), completion: .contentProcessed { _ in
                            connection.cancel()
                        })
                        return
                    }

                    let successHTML = "<!DOCTYPE html><html><body><h2>Signed in to FileFluss</h2><p>You can close this window and return to FileFluss.</p></body></html>"
                    let response = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(successHTML.utf8.count)\r\nConnection: close\r\n\r\n\(successHTML)"
                    connection.send(content: response.data(using: .utf8), completion: .contentProcessed { _ in
                        connection.cancel()
                    })

                    listener.cancel()

                    guard let callbackURL = URL(string: callbackURLString),
                          let redirectURI = guard_.redirectURI else {
                        guard_.resume(throwing: CloudProviderError.invalidResponse)
                        return
                    }
                    guard_.resume(returning: OAuthCallback(redirectURI: redirectURI, callbackURL: callbackURL))
                }
            }

            listener.start(queue: .global())

            DispatchQueue.global().asyncAfter(deadline: .now() + Self.timeout) {
                listener.cancel()
                guard_.resume(throwing: CloudProviderError.notAuthenticated)
            }
        }
    }
}

extension LoopbackOAuthAuthenticator {
    /// TCP on the loopback interface only. An unparameterised listener binds
    /// the IPv6 wildcard and is reachable from the LAN for as long as the
    /// sign-in waits. Restricting the interface type (rather than pinning
    /// 127.0.0.1) keeps both 127.0.0.1 and ::1 working, which matters because
    /// the redirect URI says `localhost` and browsers may resolve it either way.
    static func loopbackParameters() -> NWParameters {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        return params
    }

    /// `text` safe to place in HTML element content. The OAuth `error`
    /// parameter comes from the query string, which anyone can craft.
    static func htmlEscaped(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for ch in text {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&#39;"
            default: out.append(ch)
            }
        }
        return out
    }

    /// The redirect URI handed to the provider, which must match what was
    /// registered with the OAuth server character for character (apart
    /// from the port, where the server allows that).
    static func redirectURI(port: UInt16, loopback: OAuthLoopbackRedirect) -> String {
        switch loopback {
        case .localhost: return "http://localhost:\(port)"
        case .ipLiteralCallback: return "http://127.0.0.1:\(port)/callback"
        case .fixedLocalhost: return port == 80 ? "http://localhost" : "http://localhost:\(port)"
        }
    }

    /// Whether nothing is listening on `port`, over IPv4 or IPv6. A quick
    /// bind-and-release; the real listener is created right after.
    static func isPortFree(_ port: UInt16) -> Bool {
        func canBind(ipv6: Bool) -> Bool {
            let fd = socket(ipv6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            if ipv6 {
                var address = sockaddr_in6()
                address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
                address.sin6_family = sa_family_t(AF_INET6)
                address.sin6_port = port.bigEndian
                address.sin6_addr = in6addr_any
                return withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) == 0
                    }
                }
            }
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr = in_addr(s_addr: INADDR_ANY)
            return withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
        }
        return canBind(ipv6: false) && canBind(ipv6: true)
    }
}

/// Single-shot guard around a `CheckedContinuation` so the multiple
/// callback sites in NWListener can race without resuming twice. Also
/// stashes the redirect URI that the state-ready handler computes, since
/// the new-connection handler needs it to build the OAuthCallback.
private final class ContinuationGuard<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private(set) var redirectURI: String?

    func setContinuation(_ continuation: CheckedContinuation<T, Error>) {
        lock.lock(); defer { lock.unlock() }
        self.continuation = continuation
    }

    func setRedirectURI(_ uri: String) {
        lock.lock(); defer { lock.unlock() }
        redirectURI = uri
    }

    func resume(returning value: T) {
        lock.lock(); defer { lock.unlock() }
        continuation?.resume(returning: value)
        continuation = nil
    }

    func resume(throwing error: Error) {
        lock.lock(); defer { lock.unlock() }
        continuation?.resume(throwing: error)
        continuation = nil
    }
}

extension NWEndpoint {
    /// Whether this (peer) endpoint is on the loopback interface: 127.0.0.0/8,
    /// ::1 or an IPv4-mapped 127.x address. Used by the local listeners
    /// (OAuth callback, Google Drive Picker) to turn away anything else.
    var isLoopbackPeer: Bool {
        guard case .hostPort(let host, _) = self else { return false }
        switch host {
        case .ipv4(let addr):
            return addr.rawValue.first == 127
        case .ipv6(let addr):
            if addr == .loopback { return true }
            if let v4 = addr.asIPv4 { return v4.rawValue.first == 127 }
            return false
        default:
            return false
        }
    }
}
