import AppKit
import Foundation
import FileFlussCore
import NetFS
import os

private let mountLog = Logger(subsystem: "com.rana.FileFluss", category: "mount")

/// Spins up a per-account `WebDAVServer` and asks macOS's built-in
/// `mount_webdav` to mount it under `/Volumes`. The mount lives only as
/// long as FileFluss does — quitting tears every active mount down.
@MainActor
@Observable
public final class LoopbackMountService {
    public struct ActiveMount: Identifiable, Hashable {
        public let id = UUID()
        public let accountId: UUID
        public let providerRoot: String
        public let displayName: String
        public let mountPoint: URL
        public let port: UInt16
        nonisolated public static func == (lhs: ActiveMount, rhs: ActiveMount) -> Bool { lhs.id == rhs.id }
        nonisolated public func hash(into hasher: inout Hasher) { hasher.combine(id) }

        /// Where an account's remote path is to be found inside this mount.
        nonisolated public func url(forRemotePath remotePath: String) -> URL {
            LoopbackMountService.mountedURL(
                forRemotePath: remotePath, mountPoint: mountPoint, providerRoot: providerRoot
            )
        }
    }

    /// Where a remote path is to be found inside a mounted volume.
    ///
    /// The mount serves `providerRoot` at the volume's root, so that prefix
    /// comes off first: a mount rooted at `/Backups` makes `/Backups/2026`
    /// into `<volume>/2026`, not `<volume>/Backups/2026`.
    nonisolated public static func mountedURL(
        forRemotePath remotePath: String,
        mountPoint: URL,
        providerRoot: String
    ) -> URL {
        var relative = remotePath
        if providerRoot != "/", relative.hasPrefix(providerRoot) {
            relative = String(relative.dropFirst(providerRoot.count))
        }
        while relative.hasPrefix("/") { relative.removeFirst() }
        guard !relative.isEmpty else { return mountPoint }
        return mountPoint.appendingPathComponent(relative)
    }

    public private(set) var mounts: [ActiveMount] = []

    /// Backing server + sidecar per active mount. Kept out of the public
    /// `ActiveMount` value type so SwiftUI can observe `mounts` without
    /// having to think about Sendable on the server actor.
    private var servers: [UUID: WebDAVServer] = [:]

    public init() {}

    public func mount(
        provider: any CloudProvider,
        accountId: UUID,
        providerRoot: String = "/",
        displayName: String
    ) async throws -> ActiveMount {
        // Guard against double-mount: if the UI fires a Mount click twice
        // in quick succession (or two views both think they should mount),
        // return the existing mount rather than spinning up a second
        // server on a second port.
        if let existing = mount(for: accountId, providerRoot: providerRoot) {
            mountLog.info("[mount] reusing existing mount for \(displayName, privacy: .public)")
            return existing
        }
        let safeName = uniqueVolumeName(displayName: displayName, accountId: accountId)
        let requestedMountPoint = URL(fileURLWithPath: "/Volumes/\(safeName)")

        let sidecarRoot = sidecarBaseURL.appendingPathComponent(accountId.uuidString)
        let sidecar = WebDAVSidecarStore(root: sidecarRoot)

        // LRU read cache lives under ~/Library/Caches, separate from the
        // sidecar (which is precious — it carries Finder view state).
        let cacheRoot = Self.readCacheBaseURL.appendingPathComponent(accountId.uuidString)
        let cacheBudgetMB = max(0, UserDefaults.standard.integer(forKey: Self.cacheBudgetMBKey))
        let cacheBudget = Int64(cacheBudgetMB == 0 ? Self.defaultCacheBudgetMB : cacheBudgetMB) * 1024 * 1024
        let readCache = WebDAVReadCache(root: cacheRoot, maxBytes: cacheBudget)

        // The server answers only below a random secret path segment, which
        // reaches NetFS in the URL alone. The label after it is the name the
        // volume always had, `<name>.localhost`: NetFS names a WebDAV mount
        // after the URL's last path component (after the host when there is
        // none), so either way the volume is still called that.
        let server = WebDAVServer(
            provider: provider, mountRoot: providerRoot,
            sidecar: sidecar, readCache: readCache,
            volumeLabel: "\(safeName).localhost"
        )
        let port = try await server.start()

        // NetFS returns the path it actually mounted at — store that, not
        // what we proposed, so unmount targets the right thing.
        let actualMountPoint: URL
        do {
            actualMountPoint = try await runMountWebDAV(port: port, server: server, requestedMountPoint: requestedMountPoint)
        } catch {
            await server.stop()
            throw error
        }

        let mount = ActiveMount(
            accountId: accountId,
            providerRoot: providerRoot,
            displayName: actualMountPoint.lastPathComponent,
            mountPoint: actualMountPoint,
            port: port
        )
        servers[mount.id] = server
        mounts.append(mount)
        mountLog.info("[mount] mounted \(mount.displayName, privacy: .public) at \(actualMountPoint.path, privacy: .public) on port \(port)")
        return mount
    }

    @discardableResult
    public func unmount(_ mount: ActiveMount) async -> Bool {
        await runUmount(mountPoint: mount.mountPoint)
        if let server = servers.removeValue(forKey: mount.id) {
            await server.stop()
        }
        mounts.removeAll { $0.id == mount.id }
        mountLog.info("[mount] unmounted \(mount.displayName, privacy: .public)")
        return true
    }

    /// Find an active mount by (account, providerRoot) — what the UI keys
    /// off when toggling the per-account "Mount" button.
    public func mount(for accountId: UUID, providerRoot: String = "/") -> ActiveMount? {
        mounts.first { $0.accountId == accountId && $0.providerRoot == providerRoot }
    }

    /// Called on app quit so we don't leave orphan Volumes entries pointing
    /// at a server that's about to disappear.
    public func unmountAll() async {
        for mount in mounts {
            _ = await unmount(mount)
        }
    }

    /// Scan `/Volumes` for WebDAV mounts whose source URL points at our
    /// `*.localhost` loopback pattern and whose server is gone, and try to
    /// unmount each. Called on app launch — if a previous run crashed or was
    /// killed before its `unmountAll()` ran, Finder is sitting on dead mounts.
    /// They look hung; this clears them.
    ///
    /// Mounts whose server still answers belong to another FileFluss that is
    /// running, the installed one beside a Debug build for instance. Forcing
    /// those off would cut into whatever is being copied to them. A test run
    /// leaves every mount alone: it has none of its own.
    public static func cleanupOrphanMounts() async {
        guard !AppFolders.isTestProcess else { return }
        let orphans = await Task.detached(priority: .utility) {
            orphanMountPoints(among: webDAVMounts(), isAnswering: isAnswering(port:))
        }.value
        guard !orphans.isEmpty else { return }
        mountLog.info("[mount] cleanup found \(orphans.count, privacy: .public) orphan mount(s) from a previous run")
        for path in orphans {
            await Task.detached(priority: .utility) {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/sbin/umount")
                // -f forces the unmount even though the source server is
                // gone — without it umount blocks waiting for a graceful
                // close that will never come.
                process.arguments = ["-f", path]
                process.standardOutput = Pipe()
                process.standardError = Pipe()
                try? process.run()
                process.waitUntilExit()
            }.value
            mountLog.info("[mount] cleaned up orphan mount at \(path, privacy: .public)")
        }
    }

    struct WebDAVMount: Equatable, Sendable {
        /// The address it was mounted from.
        let source: String
        let mountPoint: String
    }

    /// The mount points of ours whose server is gone. Anything else — a real
    /// WebDAV server the user mounted manually — is left alone.
    nonisolated static func orphanMountPoints(
        among mounts: [WebDAVMount], isAnswering: (UInt16) -> Bool
    ) -> [String] {
        mounts.filter { mount in
            guard let port = loopbackPort(ofSource: mount.source) else { return false }
            return !isAnswering(port)
        }.map(\.mountPoint)
    }

    /// The port in a mount's address if it's one of ours. Those look like
    /// `http://<name>.localhost:<port>/FileFluss-…/`, in older versions
    /// without the part after the port.
    nonisolated static func loopbackPort(ofSource source: String) -> UInt16? {
        guard let match = source.firstMatch(of: /^https?:\/\/[^\/]+\.localhost:([0-9]+)(?:\/|$)/) else { return nil }
        return UInt16(match.1)
    }

    /// Whether something listens on this port of the Mac. Only a refused
    /// connection counts as a no: a server that is slow to answer is running.
    nonisolated static func isAnswering(port: UInt16) -> Bool {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return true }
        defer { Darwin.close(descriptor) }
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if connected == 0 { return true }
        guard errno == EINPROGRESS else { return errno != ECONNREFUSED }

        var waiting = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
        guard poll(&waiting, 1, 1000) > 0 else { return true }
        var failure: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &failure, &length)
        return failure != ECONNREFUSED
    }

    /// Every WebDAV volume mounted right now, from `getmntinfo`.
    nonisolated private static func webDAVMounts() -> [WebDAVMount] {
        var statsPtr: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&statsPtr, MNT_NOWAIT)
        guard count > 0, let buffer = statsPtr else { return [] }
        var result: [WebDAVMount] = []
        for i in 0..<Int(count) {
            var entry = buffer[i]
            let fstype = withUnsafePointer(to: &entry.f_fstypename) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) {
                    String(cString: $0)
                }
            }
            guard fstype == "webdav" else { continue }
            let source = withUnsafePointer(to: &entry.f_mntfromname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                    String(cString: $0)
                }
            }
            let mountPoint = withUnsafePointer(to: &entry.f_mntonname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                    String(cString: $0)
                }
            }
            result.append(WebDAVMount(source: source, mountPoint: mountPoint))
        }
        return result
    }

    // MARK: - Process plumbing

    private func runMountWebDAV(port: UInt16, server: WebDAVServer, requestedMountPoint: URL) async throws -> URL {
        // If a directory from a previously failed attempt is still sitting
        // at the requested path it can poison NetFS's mount step with
        // errno 2. Clear it (best-effort; leaves real mounts untouched
        // because rmdir won't succeed on a populated/mounted dir) and
        // then recreate fresh.
        try? FileManager.default.removeItem(at: requestedMountPoint)
        try? FileManager.default.createDirectory(at: requestedMountPoint, withIntermediateDirectories: true)

        // Self-probe: confirm our own server responds before handing the URL
        // to NetFS. If this fails the bug is on our side and the diagnostic
        // is much clearer than NetFS's status code would be.
        try await probeServer(port: port, basePath: server.basePath)

        // Modern macOS shipped /sbin/mount_webdav without its setuid bit, so
        // a regular app process can't call it directly — the mount(2) call
        // inside fails with EPERM. NetFS does the same job via a launchd-
        // launched privileged helper, which is the supported path.
        return try await mountViaNetFS(port: port, server: server, mountPoint: requestedMountPoint)
    }

    private func mountViaNetFS(port: UInt16, server: WebDAVServer, mountPoint: URL) async throws -> URL {
        // Use a `<name>.localhost` hostname instead of bare `localhost`.
        // RFC 6761 mandates that any `*.localhost` resolves to loopback, so
        // the resolver still sends NetFS to 127.0.0.1 — but the *hostname*
        // it remembers (and uses to label the mount point as
        // `/Volumes/<name>.localhost`) becomes the account name.
        // `kNetFSMountAtMountDirKey` is broken on Tahoe for WebDAV, so this
        // URL-host trick is the only way to influence the mount's name.
        let host = mountPoint.lastPathComponent
        guard let url = server.mountURL(host: "\(host).localhost", port: port) else {
            throw NSError(domain: "FileFluss.Mount", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: L10n.text("Couldn't build the loopback URL.")])
        }
        // `kNetFSUseGuestKey=true` short-circuits the auth prompt.
        // `AllowLoopback=true` allows the loopback mount at all. We
        // deliberately do NOT set `kNetFSMountAtMountDirKey` — it's broken
        // on Tahoe for WebDAV (errno 2 on any mount path we propose).
        // Letting NetFS pick a mount point under /Volumes from the URL host
        // is the only path that works; the URL host above is already the
        // account name + .localhost so the name flows through.
        // NetFSMountURLSync blocks the calling thread; run it off the main
        // actor so the UI's `isWorking` spinner stays responsive. The option
        // dictionaries are built in here rather than passed in: they are
        // reference types, and handing one across isolation makes it shared
        // state the compiler has to reason about.
        let mountedURL: URL
        let status: Int32
        (status, mountedURL) = await Task.detached { () -> (Int32, URL) in
            let openOptions = Self.mountOpenOptions()
            let mountOptions: NSMutableDictionary = [:]
            var mountedPaths: Unmanaged<CFArray>?
            let s = NetFSMountURLSync(
                url as CFURL,
                nil,                    // mountpath — let NetFS pick
                nil,                    // username — guest mode supplies it
                nil,                    // password — guest mode supplies it
                openOptions,
                mountOptions,
                &mountedPaths
            )
            // NetFS mounts at /Volumes/<host>; with our `.localhost`
            // hostname trick that means /Volumes/<sanitised-name>.localhost.
            var resolved = URL(fileURLWithPath: "/Volumes/\(host).localhost")
            if let paths = mountedPaths?.takeRetainedValue() as? [String], let first = paths.first {
                resolved = URL(fileURLWithPath: first)
            }
            return (s, resolved)
        }.value

        if status != 0 {
            let message = Self.netfsErrorMessage(status: status)
            mountLog.error("[mount] NetFS failed: status=\(status, privacy: .public) message=\(message, privacy: .public)")
            try? FileManager.default.removeItem(at: mountPoint)
            throw NSError(
                domain: "FileFluss.Mount", code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: L10n.format("Could not mount in Finder: %@", message)]
            )
        }

        return mountedURL
    }


    /// The options handed to NetFS for a loopback WebDAV mount.
    ///
    /// Pulled out as a pure value because the exact spelling is the whole
    /// story (issue #59): suppressing NetFS's dialogs takes the key
    /// `kNAUIOptionKey` — the string "UIOption" — carrying the *value*
    /// `kNAUIOptionNoUI`, the string "NoUI". This used to pass `"NoUI":
    /// true`: the value used as a key, with a boolean. NetFS ignored it and
    /// went on showing its own UI, which is why every mount raised macOS's
    /// "Unsecured Connection" alert — our bridge to Finder speaks plain HTTP
    /// on 127.0.0.1, and NetFS warns about that before sending credentials.
    ///
    /// Suppressing the UI is safe here: the loopback server binds to
    /// 127.0.0.1 and asks for no credentials, so there is nothing NetFS
    /// would need to prompt for. If it ever does need to ask, it now fails
    /// with `EAUTH` instead, which `netfsErrorMessage` explains.
    ///
    /// The constants are `CFSTR` macros in `NetFS.h`, which Swift doesn't
    /// import, so the strings are written out — and pinned by a test.
    nonisolated static func mountOpenOptions() -> NSMutableDictionary {
        [
            kNetFSNoUserPreferencesKey as String: true,
            kNetFSUseGuestKey as String: true,
            // kNetFSAllowLoopbackKey
            "AllowLoopback": true,
            // kNAUIOptionKey: kNAUIOptionNoUI
            "UIOption": "NoUI",
        ]
    }

    nonisolated static func netfsErrorMessage(status: Int32) -> String {
        // Now that NetFS is told not to put up its own dialogs, a mount it
        // can't complete without asking something comes back as an error
        // instead of a prompt. Say what that means, since there is nothing
        // on screen explaining it.
        switch status {
        case EAUTH:
            return L10n.format("the mount needed credentials (errno %d). The internal server asks for none, so this shouldn't happen — please report it.", Int(EAUTH))
        case ENETFSNOAUTHMECHSUPP:
            return L10n.format("macOS and the internal server couldn't agree on an authentication method (NetFS status %d). Please report it.", Int(ENETFSNOAUTHMECHSUPP))
        case ENETFSNOSHARESAVAIL:
            return L10n.format("macOS found nothing to mount at the internal server (NetFS status %d).", Int(ENETFSNOSHARESAVAIL))
        default:
            break
        }
        // Everything else comes back as a POSIX errno. Translate via
        // strerror so the user gets something readable instead of a code.
        if status > 0, let str = String(validatingUTF8: strerror(status)) {
            return "\(str) (errno \(status))"
        }
        return "NetFS status \(status)"
    }

    // NetFS.h defines these as C macros, which Swift doesn't import.
    nonisolated static let ENETFSNOSHARESAVAIL: Int32 = -5998
    nonisolated static let ENETFSNOAUTHMECHSUPP: Int32 = -5997

    /// HTTP probe against the just-started WebDAV server. Throws on failure
    /// with a message the user can act on — almost always "the listener
    /// didn't actually bind", which mount_webdav would have reported as an
    /// opaque exit code.
    private func probeServer(port: UInt16, basePath: String) async throws {
        // Sent to the URL NetFS is about to be given, secret included.
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(basePath)/")!)
        request.httpMethod = "OPTIONS"
        request.timeoutInterval = 3
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                throw NSError(domain: "FileFluss.Mount", code: -1,
                              userInfo: [NSLocalizedDescriptionKey: L10n.text("The internal WebDAV server didn't respond with 200 OK to OPTIONS.")])
            }
        } catch {
            throw NSError(domain: "FileFluss.Mount", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: L10n.format("Could not reach the internal WebDAV server on 127.0.0.1:%@: %@", String(port), error.localizedDescription)])
        }
    }

    private func runUmount(mountPoint: URL) async {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/sbin/umount")
        process.arguments = [mountPoint.path]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        do {
            try process.run()
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                process.terminationHandler = { _ in continuation.resume() }
            }
        } catch {
            mountLog.error("[mount] umount failed to launch: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Helpers

    /// Sanitises a cloud-account display name into something macOS's NetFS
    /// will accept as a mount point. On Tahoe NetFS rejects mount paths
    /// containing parens *or* spaces with errno 2, so we map both — plus
    /// anything else not in a tight whitelist — to `-` and collapse runs.
    /// The resulting name is hyphenated but unambiguous.
    private func sanitiseVolumeName(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._@"))
        var mapped = String(raw.unicodeScalars.map { Character(allowed.contains($0) ? $0 : Unicode.Scalar("-")) })
        while mapped.contains("--") { mapped = mapped.replacingOccurrences(of: "--", with: "-") }
        mapped = mapped.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return mapped.isEmpty ? "FileFluss" : mapped
    }

    /// Build a sanitised volume name that doesn't collide with anything
    /// already in `/Volumes`. If "Google-Drive" is busy (a real Google
    /// Drive app mount, a leftover orphan we missed, or two FileFluss
    /// accounts with the same display name), fall back to
    /// "Google-Drive-<short-id>" so the mount still succeeds. The short
    /// id is the first 6 chars of the account UUID — stable across
    /// reconnects so the user keeps seeing the same volume name.
    private func uniqueVolumeName(displayName: String, accountId: UUID) -> String {
        let base = sanitiseVolumeName(displayName)
        let withSuffix = "\(base)-\(accountId.uuidString.prefix(6))"
        let baseExists = FileManager.default.fileExists(atPath: "/Volumes/\(base)")
                      || FileManager.default.fileExists(atPath: "/Volumes/\(base).localhost")
        return baseExists ? withSuffix : base
    }

    private var sidecarBaseURL: URL {
        let dir = AppFolders.data.appendingPathComponent("WebDAV-Mounts", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Read-cache root. Lives in ~/Library/Caches so it doesn't get
    /// backed up to iCloud Documents and so macOS can evict it under disk
    /// pressure when the app isn't running. Exposed for the Settings UI
    /// so it can show the on-disk size of the whole cache tree.
    static var readCacheBaseURL: URL {
        // Honour the user-chosen cache folder (Settings → Storage) so Finder
        // mount caching can also be kept off the internal disk; otherwise use
        // ~/Library/Caches.
        let base = StagingLocation.customFolder ?? AppFolders.caches
        let dir = base.appendingPathComponent("\(AppFolders.folderName)/WebDAV-Cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// User-configurable cap on the per-mount read cache, in megabytes.
    /// Mirrored to / from the Settings → Storage slider.
    static let cacheBudgetMBKey = "webdavReadCacheMaxMB"
    static let defaultCacheBudgetMB = 500
}
