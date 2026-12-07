import Foundation
import Network
import os

private let telegramSessionLog = Logger(subsystem: "com.rana.FileFluss", category: "telegramSession")

// MARK: - Errors

public enum TelegramError: LocalizedError, Equatable {
    case malformed
    case unknownConstructor(String)
    case missingField(String)
    case insecureParameters
    /// An RPC error from Telegram, e.g. 400 PHONE_CODE_INVALID.
    case rpc(code: Int32, message: String)
    /// A transport-level error code (e.g. -404: the server doesn't know the key).
    case transport(Int32)
    case connectionClosed
    case timeout

    public var errorDescription: String? {
        switch self {
        case .malformed, .unknownConstructor, .missingField:
            return L10n.text("Telegram sent an answer FileFluss couldn't read.")
        case .insecureParameters:
            return L10n.text("Telegram's server sent encryption parameters that failed FileFluss's security checks.")
        case .rpc(_, let message):
            return TelegramError.userMessage(for: message)
        case .transport(let code):
            return L10n.format("Telegram closed the connection (error %d).", Int(code))
        case .connectionClosed:
            return L10n.text("The connection to Telegram was lost.")
        case .timeout:
            return L10n.text("Telegram didn't answer in time.")
        }
    }

    /// The seconds in a FLOOD_WAIT_X / FLOOD_PREMIUM_WAIT_X error.
    var floodWaitSeconds: Int? {
        guard case .rpc(_, let message) = self else { return nil }
        for prefix in ["FLOOD_WAIT_", "FLOOD_PREMIUM_WAIT_", "SLOWMODE_WAIT_"] where message.hasPrefix(prefix) {
            return Int(message.dropFirst(prefix.count))
        }
        return nil
    }

    /// A failure on Telegram's side (RPC 500, or -503 "Timeout") that a
    /// second try may not meet.
    var isServerFailure: Bool {
        guard case .rpc(let code, _) = self else { return false }
        return code >= 500 || code == -503
    }

    /// The data center in a PHONE_MIGRATE_X / USER_MIGRATE_X / NETWORK_MIGRATE_X / FILE_MIGRATE_X error.
    var migrateDC: Int? {
        guard case .rpc(_, let message) = self else { return nil }
        for prefix in ["PHONE_MIGRATE_", "USER_MIGRATE_", "NETWORK_MIGRATE_", "FILE_MIGRATE_", "STATS_MIGRATE_"] where message.hasPrefix(prefix) {
            return Int(message.dropFirst(prefix.count))
        }
        return nil
    }

    var rpcMessage: String? {
        if case .rpc(_, let message) = self { return message }
        return nil
    }

    /// The session's sign-in is gone; the user has to sign in again.
    var isUnauthorized: Bool {
        guard case .rpc(let code, let message) = self else { return false }
        return code == 401 || ["AUTH_KEY_UNREGISTERED", "AUTH_KEY_INVALID", "SESSION_REVOKED",
                               "SESSION_EXPIRED", "USER_DEACTIVATED", "USER_DEACTIVATED_BAN"].contains(message)
    }

    static func userMessage(for message: String) -> String {
        switch message {
        case "API_ID_INVALID", "API_ID_PUBLISHED_FLOOD":
            return L10n.text("Telegram doesn't accept this api_id and api_hash. Copy both again from my.telegram.org.")
        case "PHONE_NUMBER_INVALID":
            return L10n.text("Telegram doesn't know this phone number. Enter it with the country code, e.g. +49 170 1234567.")
        case "PHONE_NUMBER_BANNED", "USER_DEACTIVATED_BAN":
            return L10n.text("Telegram has banned this phone number.")
        case "PHONE_NUMBER_UNOCCUPIED":
            return L10n.text("This phone number has no Telegram account. Create one in the Telegram app first.")
        case "PHONE_CODE_INVALID", "PHONE_CODE_EMPTY":
            return L10n.text("The login code is wrong. Check it and try again.")
        case "PHONE_CODE_EXPIRED":
            return L10n.text("The login code has expired. Start the sign-in again to get a new one.")
        case "PASSWORD_HASH_INVALID":
            return L10n.text("The password is wrong.")
        case "AUTH_KEY_UNREGISTERED", "AUTH_KEY_INVALID", "SESSION_REVOKED", "SESSION_EXPIRED", "USER_DEACTIVATED":
            return L10n.text("Telegram ended this sign-in. Sign in again.")
        case "CHANNELS_TOO_MUCH":
            return L10n.text("This Telegram account has joined or created the maximum number of channels.")
        case "FILE_PARTS_INVALID", "FILE_PART_SIZE_INVALID", "FILE_PART_TOO_BIG":
            return L10n.text("Telegram refused the file's upload.")
        case "MEDIA_CAPTION_TOO_LONG":
            return L10n.text("The path is too long for Telegram. Use shorter folder or file names.")
        case "CHAT_ADMIN_REQUIRED", "CHAT_WRITE_FORBIDDEN", "MESSAGE_AUTHOR_REQUIRED", "MESSAGE_EDIT_TIME_EXPIRED":
            return L10n.text("Telegram doesn't allow changing this item.")
        default:
            if message.hasPrefix("FLOOD_WAIT_") || message.hasPrefix("FLOOD_PREMIUM_WAIT_") {
                return L10n.format("Telegram asks FileFluss to wait %@ seconds. Try again later.", String(message.split(separator: "_").last ?? ""))
            }
            return L10n.format("Telegram reported an error: %@", message)
        }
    }
}

// MARK: - Transport

protocol TelegramTransport: AnyObject, Sendable {
    /// Queues one packet; packets go out in the order they were queued.
    func send(_ packet: Data)
    /// The next packet from the server.
    func receive() async throws -> Data
    func close()
}

/// TCP with MTProto's "intermediate" framing: 0xeeeeeeee once, then each
/// packet prefixed with its 4-byte little-endian length.
final class TelegramTCPTransport: TelegramTransport, @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "com.rana.FileFluss.telegram.tcp")
    private let failure = OSAllocatedUnfairLockBox<Error?>(nil)

    init(host: String, port: UInt16) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 15
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 30
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!,
                                  using: NWParameters(tls: nil, tcp: tcp))
    }

    static func connect(host: String, port: UInt16) async throws -> TelegramTCPTransport {
        let transport = TelegramTCPTransport(host: host, port: port)
        try await transport.start()
        return transport
    }

    private func start() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = TelegramOnce(continuation)
            connection.stateUpdateHandler = { [failure] state in
                switch state {
                case .ready: once.resume(nil)
                case .failed(let error):
                    failure.withLock { $0 = error }
                    once.resume(CloudProviderError.networkError(error))
                case .waiting(let error):
                    once.resume(CloudProviderError.networkError(error))
                case .cancelled:
                    once.resume(TelegramError.connectionClosed)
                default: break
                }
            }
            connection.start(queue: queue)
        }
        // Afterwards, a failure only has to be remembered for receive().
        connection.stateUpdateHandler = { [failure] state in
            if case .failed(let error) = state { failure.withLock { $0 = error } }
        }
        connection.send(content: Data([0xee, 0xee, 0xee, 0xee]), completion: .idempotent)
    }

    func send(_ packet: Data) {
        var frame = Data(capacity: packet.count + 4)
        withUnsafeBytes(of: UInt32(packet.count).littleEndian) { frame.append(contentsOf: $0) }
        frame.append(packet)
        connection.send(content: frame, completion: .contentProcessed { [failure] error in
            if let error { failure.withLock { $0 = error } }
        })
    }

    func receive() async throws -> Data {
        let header = try await read(4)
        let length = Int(header[0]) | Int(header[1]) << 8 | Int(header[2]) << 16 | Int(header[3]) << 24
        guard length >= 4, length <= 16 * 1024 * 1024 else { throw TelegramError.malformed }
        return try await read(length)
    }

    private func read(_ count: Int) async throws -> Data {
        var buffer = Data()
        while buffer.count < count {
            let chunk: Data = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: count - buffer.count) { [failure] data, _, isComplete, error in
                    if let error {
                        continuation.resume(throwing: CloudProviderError.networkError(error))
                    } else if let data, !data.isEmpty {
                        continuation.resume(returning: data)
                    } else if isComplete {
                        continuation.resume(throwing: failure.withLock { $0 }.map { CloudProviderError.networkError($0) } ?? TelegramError.connectionClosed)
                    } else {
                        continuation.resume(returning: Data())
                    }
                }
            }
            buffer.append(chunk)
        }
        return buffer
    }

    func close() {
        connection.cancel()
    }
}

/// Resumes a continuation once, whichever callback gets there first.
final class TelegramOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?

    init(_ continuation: CheckedContinuation<Void, Error>) { self.continuation = continuation }

    func resume(_ error: Error?) {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        if let error { c?.resume(throwing: error) } else { c?.resume() }
    }
}

// MARK: - Unencrypted messages (key exchange)

enum TelegramPlainMessage {
    static func send(_ body: Data, over transport: TelegramTransport, messageID: Int64) {
        var w = TLWriter()
        w.int64(0)
        w.int64(messageID)
        w.int32(Int32(body.count))
        w.raw(body)
        transport.send(w.data)
    }

    static func receive(from transport: TelegramTransport) async throws -> Data {
        let packet = try await transport.receive()
        if packet.count == 4 {
            var r = TLReader(packet)
            throw TelegramError.transport(try r.int32())
        }
        var r = TLReader(packet)
        guard try r.int64() == 0 else { throw TelegramError.malformed }
        _ = try r.int64()
        let length = Int(try r.int32())
        return try r.raw(length)
    }
}

// MARK: - Key exchange

struct TelegramAuthKeyResult: Sendable {
    let authKey: Data
    let serverSalt: Int64
    let timeOffset: Int64
}

enum TelegramHandshake {
    /// Creates a permanent authorization key with the server at the other
    /// end of `transport` (Telegram's "creating an authorization key").
    static func run(over transport: TelegramTransport, dcID: Int, testMode: Bool) async throws -> TelegramAuthKeyResult {
        let schema = TLSchema.shared
        var lastMessageID: Int64 = 0
        func messageID(offset: Int64) -> Int64 {
            var id = TelegramSession.makeMessageID(timeOffset: offset)
            if id <= lastMessageID { id = lastMessageID + 4 }
            lastMessageID = id
            return id
        }
        func call(_ object: TLObject, offset: Int64 = 0, result: String) async throws -> TLObject {
            TelegramPlainMessage.send(try schema.encode(object), over: transport, messageID: messageID(offset: offset))
            let body = try await TelegramPlainMessage.receive(from: transport)
            guard let answer = try schema.decode(body, as: result).object else { throw TelegramError.malformed }
            return answer
        }

        let nonce = TelegramCrypto.randomBytes(16)
        let resPQ = try await call(TLObject("req_pq_multi", ["nonce": .raw(nonce)]), result: "ResPQ")
        guard resPQ["nonce"]?.data == nonce, let serverNonce = resPQ["server_nonce"]?.data,
              let pqData = resPQ["pq"]?.data, pqData.count <= 8 else { throw TelegramError.malformed }
        let pq = pqData.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        guard let (p, q) = TelegramFactor.factorize(pq) else { throw TelegramError.insecureParameters }
        let fingerprints = resPQ["server_public_key_fingerprints"]?.vector?.compactMap(\.long) ?? []
        let candidates = testMode ? [TelegramCrypto.testKey, TelegramCrypto.productionKey] : [TelegramCrypto.productionKey, TelegramCrypto.testKey]
        guard let key = candidates.first(where: { fingerprints.contains($0.fingerprint) }) else {
            throw TelegramError.insecureParameters
        }

        let newNonce = TelegramCrypto.randomBytes(32)
        let pBytes = TelegramBigUInt(p).bigEndianBytes()
        let qBytes = TelegramBigUInt(q).bigEndianBytes()
        let inner = try schema.encode(TLObject("p_q_inner_data_dc", [
            "pq": .bytes(pqData), "p": .bytes(pBytes), "q": .bytes(qBytes),
            "nonce": .raw(nonce), "server_nonce": .raw(serverNonce), "new_nonce": .raw(newNonce),
            "dc": .int(Int32(testMode ? 10000 + dcID : dcID)),
        ]))
        let encrypted = try TelegramCrypto.rsaPadEncrypt(inner, key: key)
        let dhParams = try await call(TLObject("req_DH_params", [
            "nonce": .raw(nonce), "server_nonce": .raw(serverNonce), "p": .bytes(pBytes), "q": .bytes(qBytes),
            "public_key_fingerprint": .long(key.fingerprint), "encrypted_data": .bytes(encrypted),
        ]), result: "Server_DH_Params")
        guard dhParams.name == "server_DH_params_ok", dhParams["nonce"]?.data == nonce,
              dhParams["server_nonce"]?.data == serverNonce,
              let encryptedAnswer = dhParams["encrypted_answer"]?.data else { throw TelegramError.insecureParameters }

        let tmpKey = TelegramCrypto.sha1(newNonce + serverNonce) + TelegramCrypto.sha1(serverNonce + newNonce).prefix(12)
        let tmpIV = TelegramCrypto.sha1(serverNonce + newNonce).subdata(in: 12..<20)
            + TelegramCrypto.sha1(newNonce + newNonce) + newNonce.prefix(4)
        let answerWithHash = try TelegramCrypto.igeDecrypt(encryptedAnswer, key: Data(tmpKey), iv: Data(tmpIV))
        guard answerWithHash.count > 20 else { throw TelegramError.malformed }
        var answerReader = TLReader(answerWithHash.subdata(in: 20..<answerWithHash.count))
        let dhInner = try schema.decodeBoxedObject(from: &answerReader)
        let answerData = answerWithHash.subdata(in: 20..<(20 + answerReader.position))
        guard TelegramCrypto.sha1(answerData) == answerWithHash.prefix(20),
              dhInner.name == "server_DH_inner_data", dhInner["nonce"]?.data == nonce,
              dhInner["server_nonce"]?.data == serverNonce,
              let g = dhInner["g"]?.int, let primeData = dhInner["dh_prime"]?.data,
              let gAData = dhInner["g_a"]?.data, let serverTime = dhInner["server_time"]?.int else {
            throw TelegramError.insecureParameters
        }
        let prime = TelegramBigUInt(bigEndian: primeData)
        let gA = TelegramBigUInt(bigEndian: gAData)
        try TelegramCrypto.checkDHParameters(prime: prime, g: g)
        try TelegramCrypto.checkDHValue(gA, prime: prime)
        let timeOffset = Int64(serverTime) - Int64(Date().timeIntervalSince1970)

        let montgomery = TelegramMontgomery(modulus: prime)
        var retryID: Int64 = 0
        for _ in 0..<4 {
            let b = TelegramBigUInt(bigEndian: TelegramCrypto.randomBytes(256))
            let gB = montgomery.pow(TelegramBigUInt(UInt64(g)), b)
            try TelegramCrypto.checkDHValue(gB, prime: prime)
            let clientInner = try schema.encode(TLObject("client_DH_inner_data", [
                "nonce": .raw(nonce), "server_nonce": .raw(serverNonce), "retry_id": .long(retryID),
                "g_b": .bytes(gB.bigEndianBytes()),
            ]))
            var dataWithHash = TelegramCrypto.sha1(clientInner) + clientInner
            let padding = (16 - dataWithHash.count % 16) % 16
            dataWithHash += TelegramCrypto.randomBytes(padding)
            let encryptedInner = try TelegramCrypto.igeEncrypt(dataWithHash, key: Data(tmpKey), iv: Data(tmpIV))
            let answer = try await call(TLObject("set_client_DH_params", [
                "nonce": .raw(nonce), "server_nonce": .raw(serverNonce), "encrypted_data": .bytes(encryptedInner),
            ]), offset: timeOffset, result: "Set_client_DH_params_answer")

            let authKey = montgomery.pow(gA, b).bigEndianBytes(length: 256)
            let authKeyHash = TelegramCrypto.sha1(authKey)
            let auxHash = authKeyHash.prefix(8)
            func nonceHash(_ n: UInt8) -> Data { TelegramCrypto.sha1(newNonce + Data([n]) + auxHash).subdata(in: 4..<20) }
            switch answer.name {
            case "dh_gen_ok":
                guard answer["new_nonce_hash1"]?.data == nonceHash(1) else { throw TelegramError.insecureParameters }
                let saltBytes = TelegramCrypto.xor(newNonce.prefix(8), serverNonce.prefix(8))
                var saltReader = TLReader(saltBytes)
                return TelegramAuthKeyResult(authKey: authKey, serverSalt: try saltReader.int64(), timeOffset: timeOffset)
            case "dh_gen_retry":
                guard answer["new_nonce_hash2"]?.data == nonceHash(2) else { throw TelegramError.insecureParameters }
                var auxReader = TLReader(Data(auxHash))
                retryID = try auxReader.int64()
            default:
                throw TelegramError.insecureParameters
            }
        }
        throw TelegramError.insecureParameters
    }
}

// MARK: - Encrypted session

/// One MTProto session over one connection to one data center: encrypts
/// requests, matches answers to them, acknowledges what the server sends and
/// copes with the service messages (new salt, clock skew, containers, gzip).
actor TelegramSession {
    let dcID: Int
    private let transport: TelegramTransport
    private let authKey: Data
    private let authKeyID: Data
    private var serverSalt: Int64
    private var timeOffset: Int64
    private let sessionID = TelegramCrypto.randomInt64()
    private var seqNo: Int32 = 0
    private var lastMessageID: Int64 = 0
    private var pendingAcks: [Int64] = []
    private var receiveTask: Task<Void, Never>?
    private(set) var isClosed = false
    /// Set once the first request (wrapped in initConnection) has gone out.
    var isInitialized = false

    private struct Request {
        let body: Data
        let continuation: CheckedContinuation<Data, Error>
    }
    private var requests: [UUID: Request] = [:]
    private var messageToRequest: [Int64: UUID] = [:]

    init(dcID: Int, transport: TelegramTransport, authKey: Data, serverSalt: Int64, timeOffset: Int64) {
        self.dcID = dcID
        self.transport = transport
        self.authKey = authKey
        self.authKeyID = TelegramCrypto.sha1(authKey).subdata(in: 12..<20)
        self.serverSalt = serverSalt
        self.timeOffset = timeOffset
    }

    func start() {
        guard receiveTask == nil else { return }
        // The loop ends when the connection closes; close() ends it on purpose.
        receiveTask = Task { await self.receiveLoop() }
    }

    func markInitialized() { isInitialized = true }

    /// Sends a serialized request and returns the serialized `result` of its
    /// rpc_result, or throws the server's rpc_error. Cancelling the calling
    /// task ends the wait at once with a CancellationError; a late answer to
    /// the request is then ignored.
    func invoke(_ body: Data, timeout: TimeInterval = 60) async throws -> Data {
        guard !isClosed else { throw TelegramError.connectionClosed }
        try Task.checkCancellation()
        let token = UUID()
        let timeoutTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            if !Task.isCancelled { await self.fail(token, with: TelegramError.timeout) }
        }
        defer { timeoutTask.cancel() }
        // The request is registered before the actor is free again, so the
        // cancel below always finds it (or finds it already answered).
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                requests[token] = Request(body: body, continuation: continuation)
                let messageID = sendEncrypted(body, contentRelated: true)
                messageToRequest[messageID] = token
            }
        } onCancel: {
            Task { await self.fail(token, with: CancellationError()) }
        }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        receiveTask?.cancel()
        transport.close()
        failAll(TelegramError.connectionClosed)
    }

    // MARK: Sending

    static func makeMessageID(timeOffset: Int64) -> Int64 {
        let now = Date().timeIntervalSince1970 + Double(timeOffset)
        let seconds = Int64(now)
        let fraction = Int64((now - Double(seconds)) * 4_294_967_296) & ~3
        return (seconds << 32) | fraction
    }

    private func nextMessageID() -> Int64 {
        var id = Self.makeMessageID(timeOffset: timeOffset)
        if id <= lastMessageID { id = lastMessageID + 4 }
        lastMessageID = id
        return id
    }

    private func nextSeqNo(contentRelated: Bool) -> Int32 {
        if contentRelated {
            defer { seqNo += 1 }
            return seqNo * 2 + 1
        }
        return seqNo * 2
    }

    @discardableResult
    private func sendEncrypted(_ body: Data, contentRelated: Bool) -> Int64 {
        let messageID = nextMessageID()
        var w = TLWriter()
        w.int64(serverSalt)
        w.int64(sessionID)
        w.int64(messageID)
        w.int32(nextSeqNo(contentRelated: contentRelated))
        w.int32(Int32(body.count))
        w.raw(body)
        let unpadded = w.data.count
        let padding = 12 + (16 - (unpadded + 12) % 16) % 16
        let plaintext = w.data + TelegramCrypto.randomBytes(padding)
        let msgKey = TelegramCrypto.messageKey(authKey: authKey, plaintext: plaintext, x: 0)
        let keys = TelegramCrypto.messageKeys(authKey: authKey, msgKey: msgKey, x: 0)
        guard let encrypted = try? TelegramCrypto.igeEncrypt(plaintext, key: keys.key, iv: keys.iv) else { return messageID }
        transport.send(authKeyID + msgKey + encrypted)
        return messageID
    }

    private func resend(_ oldMessageID: Int64) {
        guard let token = messageToRequest.removeValue(forKey: oldMessageID), let request = requests[token] else { return }
        let messageID = sendEncrypted(request.body, contentRelated: true)
        messageToRequest[messageID] = token
    }

    private func fail(_ token: UUID, with error: Error) {
        guard let request = requests.removeValue(forKey: token) else { return }
        messageToRequest = messageToRequest.filter { $0.value != token }
        request.continuation.resume(throwing: error)
    }

    private func complete(messageID: Int64, with result: Result<Data, Error>) {
        guard let token = messageToRequest.removeValue(forKey: messageID),
              let request = requests.removeValue(forKey: token) else { return }
        request.continuation.resume(with: result)
    }

    private func failAll(_ error: Error) {
        let pending = requests
        requests.removeAll()
        messageToRequest.removeAll()
        for request in pending.values { request.continuation.resume(throwing: error) }
    }

    // MARK: Receiving

    private func receiveLoop() async {
        while !isClosed && !Task.isCancelled {
            do {
                let packet = try await transport.receive()
                try handlePacket(packet)
                flushAcks()
            } catch {
                if !isClosed {
                    telegramSessionLog.info("[Telegram] DC\(self.dcID) connection ended: \(error.localizedDescription, privacy: .public)")
                    isClosed = true
                    transport.close()
                    failAll(error)
                }
                return
            }
        }
    }

    private func handlePacket(_ packet: Data) throws {
        if packet.count == 4 {
            var r = TLReader(packet)
            throw TelegramError.transport(try r.int32())
        }
        guard packet.count >= 24 + 16, packet.prefix(8) == authKeyID else { throw TelegramError.malformed }
        let msgKey = packet.subdata(in: 8..<24)
        let keys = TelegramCrypto.messageKeys(authKey: authKey, msgKey: msgKey, x: 8)
        let plaintext = try TelegramCrypto.igeDecrypt(packet.subdata(in: 24..<packet.count), key: keys.key, iv: keys.iv)
        guard TelegramCrypto.messageKey(authKey: authKey, plaintext: plaintext, x: 8) == msgKey else {
            throw TelegramError.insecureParameters
        }
        var r = TLReader(plaintext)
        _ = try r.int64()  // salt
        guard try r.int64() == sessionID else { return }
        let messageID = try r.int64()
        let seq = try r.int32()
        let length = Int(try r.int32())
        guard length >= 0, length <= r.remaining, r.remaining - length >= 12, r.remaining - length <= 1024 else {
            throw TelegramError.malformed
        }
        try handleMessage(id: messageID, seqNo: seq, body: try r.raw(length))
    }

    private func handleMessage(id: Int64, seqNo seq: Int32, body: Data) throws {
        if seq & 1 == 1 { pendingAcks.append(id) }
        var r = TLReader(body)
        let constructor = try r.uint32()
        switch constructor {
        case 0xf35c6d01:  // rpc_result
            let requestID = try r.int64()
            var result = try r.raw(r.remaining)
            if result.count >= 4, result.prefix(4) == Data([0xa1, 0xcf, 0x72, 0x30]) {
                var g = TLReader(result)
                _ = try g.uint32()
                result = try TelegramGzip.inflate(try g.bytes())
            }
            if result.count >= 4, result.prefix(4) == Data([0x19, 0xca, 0x44, 0x21]) {
                var e = TLReader(result)
                _ = try e.uint32()
                let code = try e.int32()
                let message = String(decoding: try e.bytes(), as: UTF8.self)
                complete(messageID: requestID, with: .failure(TelegramError.rpc(code: code, message: message)))
            } else {
                complete(messageID: requestID, with: .success(result))
            }
        case 0x73f1f8dc:  // msg_container
            let count = try r.int32()
            for _ in 0..<count {
                let innerID = try r.int64()
                let innerSeq = try r.int32()
                let innerLength = Int(try r.int32())
                try handleMessage(id: innerID, seqNo: innerSeq, body: try r.raw(innerLength))
            }
        case TLSchema.gzipPackedID:
            try handleMessage(id: id, seqNo: 0, body: try TelegramGzip.inflate(try r.bytes()))
        case 0x9ec20908:  // new_session_created
            _ = try r.int64()
            _ = try r.int64()
            serverSalt = try r.int64()
        case 0xedab447b:  // bad_server_salt
            let badID = try r.int64()
            _ = try r.int32()
            _ = try r.int32()
            serverSalt = try r.int64()
            resend(badID)
        case 0xa7eff811:  // bad_msg_notification
            let badID = try r.int64()
            _ = try r.int32()
            let code = try r.int32()
            switch code {
            case 16, 17:
                timeOffset = (id >> 32) - Int64(Date().timeIntervalSince1970)
                resend(badID)
            case 32, 33:
                seqNo += code == 32 ? 16 : -16
                if seqNo < 0 { seqNo = 0 }
                resend(badID)
            default:
                complete(messageID: badID, with: .failure(TelegramError.rpc(code: code, message: "BAD_MSG_\(code)")))
            }
        case 0x347773c5:  // pong
            let pingMessageID = try r.int64()
            complete(messageID: pingMessageID, with: .success(body))
        case 0x276d3ec6:  // msg_detailed_info
            _ = try r.int64()
            pendingAcks.append(try r.int64())
        case 0x809db6df:  // msg_new_detailed_info
            pendingAcks.append(try r.int64())
        default:
            break  // acks, updates and the like
        }
    }

    private func flushAcks() {
        guard !pendingAcks.isEmpty else { return }
        var w = TLWriter()
        w.uint32(0x62d6b459)
        w.uint32(TLSchema.vectorID)
        w.int32(Int32(pendingAcks.count))
        for id in pendingAcks { w.int64(id) }
        pendingAcks.removeAll()
        sendEncrypted(w.data, contentRelated: false)
    }
}

// MARK: - Data centers

enum TelegramDataCenters {
    /// Telegram's published addresses; `help.getConfig` refreshes them after sign-in.
    static let production: [Int: String] = [
        1: "149.154.175.53", 2: "149.154.167.51", 3: "149.154.175.100", 4: "149.154.167.91", 5: "91.108.56.130",
    ]
    static let test: [Int: String] = [
        1: "149.154.175.10", 2: "149.154.167.40", 3: "149.154.175.117",
    ]

    static func address(dc: Int, testMode: Bool, overrides: [Int: String] = [:]) -> (host: String, port: UInt16) {
        let host = overrides[dc] ?? (testMode ? test[dc] : production[dc]) ?? (testMode ? test[2]! : production[2]!)
        return (host, 443)
    }
}
