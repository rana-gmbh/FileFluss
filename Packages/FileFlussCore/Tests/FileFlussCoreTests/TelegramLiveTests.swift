import Foundation
import Testing
@testable import FileFlussCore

/// Talks to Telegram's real servers: creates an authorization key and sends
/// encrypted requests. Needs no account. Off unless FILEFLUSS_TELEGRAM_LIVE=1.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["FILEFLUSS_TELEGRAM_LIVE"] == "1"))
struct TelegramLiveTests {

    @Test(arguments: [false, true])
    func handshakeAndEncryptedRequests(testMode: Bool) async throws {
        let address = TelegramDataCenters.address(dc: 2, testMode: testMode)
        let transport = try await TelegramTCPTransport.connect(host: address.host, port: address.port)
        let started = Date()
        let key = try await TelegramHandshake.run(over: transport, dcID: 2, testMode: testMode)
        print("handshake (test: \(testMode)) took \(Date().timeIntervalSince(started))s")
        #expect(key.authKey.count == 256)

        let session = TelegramSession(dcID: 2, transport: transport, authKey: key.authKey,
                                      serverSalt: key.serverSalt, timeOffset: key.timeOffset)
        await session.start()

        // An encrypted MTProto-level request.
        let ping = try TLSchema.shared.encode(TLObject("ping_delay_disconnect", ["ping_id": .long(42), "disconnect_delay": .int(75)]))
        let pong = try await session.invoke(ping, timeout: 20)
        let decoded = try TLSchema.shared.decode(pong, as: "Pong").object
        #expect(decoded?["ping_id"]?.long == 42)

        // An API request: without a valid api_id, Telegram answers with an rpc_error.
        let query = try TLSchema.shared.encode(TLObject("help.getNearestDc"))
        let wrapped = try TLSchema.shared.encode(TLObject("invokeWithLayer", [
            "layer": .int(TLSchema.layer),
            "query": .object(TLObject("initConnection", [
                "api_id": .int(1), "device_model": .string("Test"), "system_version": .string("1"),
                "app_version": .string("1"), "system_lang_code": .string("en"), "lang_pack": .string(""),
                "lang_code": .string("en"), "query": .serialized(query),
            ])),
        ]))
        do {
            let answer = try await session.invoke(wrapped, timeout: 20)
            print("nearest dc answer: \(try TLSchema.shared.decode(answer, as: "NearestDc"))")
        } catch let error as TelegramError {
            print("rpc error as expected: \(error)")
            #expect(error.rpcMessage != nil)
        }
        await session.close()
    }
}
