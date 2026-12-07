import Foundation
import Testing
@testable import FileFlussCore

@Suite("Telegram: MTProto building blocks")
struct TelegramProtocolTests {

    @Test func bigIntegerRoundTripsBytes() {
        let bytes = Data(hex: "0102030405060708090a0b0c0d0e0f10ff")
        let n = TelegramBigUInt(bigEndian: bytes)
        #expect(n.bigEndianBytes() == bytes)
        #expect(n.bigEndianBytes(length: 20).count == 20)
        #expect(n.bitWidth == 129)
        #expect(TelegramBigUInt(bigEndian: Data([0, 0, 1])) == .one)
    }

    @Test func bigIntegerArithmetic() {
        let a = TelegramBigUInt(0xFFFF_FFFF_FFFF_FFFF)
        let b = TelegramBigUInt(1)
        #expect((a + b).bigEndianBytes() == Data(hex: "010000000000000000"))
        #expect(((a + b) - b) == a)
        #expect((a * a).bigEndianBytes() == Data(hex: "fffffffffffffffe0000000000000001"))
        #expect(a.shiftedRight(60) == TelegramBigUInt(15))
        #expect(TelegramBigUInt(1000).remainder(dividingBy: 7) == 1000 % 7)
    }

    @Test func modularExponentiationMatchesReference() {
        // Python: pow(0x1234567890abcdef1234567890abcdef, 0x10001, p)
        let result = TelegramBigUInt.modPow(TelegramBigUInt(bigEndian: Data(hex: "1234567890abcdef1234567890abcdef")),
                                            TelegramBigUInt(0x10001), TelegramCrypto.knownPrime)
        #expect(result.bigEndianBytes().hexString == "068ee31a4b61da2bc83951a0b4fe3de8545cf95318f3d05f18a0a4288c41e9c64a5f0a2eac7b4c1ef5b59b14792cfff988260f03425c7e2475bcf7a96c24a6eb299ce57607fef8e648af774952600a04f13b3e99ddc58fa11241f2eb5eff8f980232cf8e6e0dc5c0c151324eb2f579ce36d123dd0567a565a56538efc034987cd74dd92a1edaecf7fb29b925fce42dd5bc344e5315328aab431fc09fb22b052ef6c995ba60c43a9692e25e9832dc37bfcb389960bceb5db3b1cae6f99cea5a382b1b7526091fe2e04c186834ee3cc385b41fb32137c7645f5a3d06461793ffda0e61d37d37bec43328dda871128a004d945401e326e299afa6dd6d9c91d58658")
        #expect(TelegramBigUInt.modPow(TelegramBigUInt(3), TelegramBigUInt(5), TelegramBigUInt(7)) == TelegramBigUInt(5))
        #expect(TelegramBigUInt(100).reduced(modulo: TelegramBigUInt(7)) == TelegramBigUInt(2))
    }

    @Test func factorizesTheDocumentedPQ() throws {
        // The example from Telegram's "creating an authorization key".
        let result = try #require(TelegramFactor.factorize(0x17ED48941A08F981))
        #expect(result.p == 0x494C553B)
        #expect(result.q == 0x53911073)
    }

    @Test func knownPrimeIsASafePrimeForGenerator3() throws {
        try TelegramCrypto.checkDHParameters(prime: TelegramCrypto.knownPrime, g: 3)
        #expect(throws: TelegramError.insecureParameters) {
            try TelegramCrypto.checkDHParameters(prime: TelegramCrypto.knownPrime, g: 2)
        }
        #expect(TelegramCrypto.isProbablePrime(TelegramCrypto.knownPrime, rounds: 2))
        #expect(!TelegramCrypto.isProbablePrime(TelegramCrypto.knownPrime + TelegramBigUInt(2), rounds: 2))
    }

    @Test func igeMatchesOpenSSLVector() throws {
        // OpenSSL's IGE test vector (AES-128): "This is an imple" /
        // "mentation of IGE mode for OpenSS" → "L. Let's hope Ben got it right!\n".
        let key = Data(hex: "5468697320697320616E20696D706C65")
        let iv = Data(hex: "6D656E746174696F6E206F6620494745206D6F646520666F72204F70656E5353")
        let plaintext = Data(hex: "99706487A1CDE613BC6DE0B6F24B1C7AA448C8B9C3403E3467A8CAD89340F53B")
        let ciphertext = Data(hex: "4C2E204C6574277320686F70652042656E20676F74206974207269676874210A")
        #expect(try TelegramCrypto.igeEncrypt(plaintext, key: key, iv: iv) == ciphertext)
        #expect(try TelegramCrypto.igeDecrypt(ciphertext, key: key, iv: iv) == plaintext)
    }

    @Test func igeRoundTripsWith256BitKeys() throws {
        let key = TelegramCrypto.randomBytes(32), iv = TelegramCrypto.randomBytes(32)
        let plaintext = TelegramCrypto.randomBytes(16 * 33)
        let encrypted = try TelegramCrypto.igeEncrypt(plaintext, key: key, iv: iv)
        #expect(encrypted != plaintext)
        #expect(try TelegramCrypto.igeDecrypt(encrypted, key: key, iv: iv) == plaintext)
        #expect(throws: (any Error).self) { try TelegramCrypto.igeEncrypt(Data(count: 15), key: key, iv: iv) }
    }

    @Test func productionKeyFingerprint() {
        #expect(UInt64(bitPattern: TelegramCrypto.productionKey.fingerprint) == 0xd09d1d85de64fd85)
    }

    @Test func rsaPadProducesA256ByteBlock() throws {
        let encrypted = try TelegramCrypto.rsaPadEncrypt(Data(repeating: 7, count: 96), key: TelegramCrypto.productionKey)
        #expect(encrypted.count == 256)
        #expect(TelegramBigUInt(bigEndian: encrypted) < TelegramCrypto.productionKey.modulus)
    }

    @Test func messageKeysAreDirectional() {
        let authKey = TelegramCrypto.randomBytes(256)
        let plaintext = TelegramCrypto.randomBytes(64)
        let toServer = TelegramCrypto.messageKey(authKey: authKey, plaintext: plaintext, x: 0)
        let fromServer = TelegramCrypto.messageKey(authKey: authKey, plaintext: plaintext, x: 8)
        #expect(toServer.count == 16)
        #expect(toServer != fromServer)
        let keys = TelegramCrypto.messageKeys(authKey: authKey, msgKey: toServer, x: 0)
        #expect(keys.key.count == 32 && keys.iv.count == 32)
    }

    @Test func srpProofMatchesReferenceImplementation() throws {
        // Computed independently (Python, Telegram's documented SRP) with a fixed `a`.
        let p = TelegramCrypto.knownPrime.bigEndianBytes(length: 256)
        let srpB = Data(hex: "39d5a58164af02f5d8a6c3526a86600b773f7419a003453e6027c6a867310a0994fbc4b43be2ab2cdefd6e76e69d5db0eda3b0f6e84cd8f5e66788eed890f0fbe4c65ec15e4a71a80facfd1b565c5ea56c4ffc67324630d2422a2407e9d51d7435b4c1368c1de5aa52a663f79d9cd5dc89d8c984632ed488a474fa565f2689e7305c2bfa388975faf8eceb4424b2611147668494260dfadd28615a07ba847c27523b38af1018ef03e499c3ff28373dd10d04a867f0220e0f325802df289600e738d42023ebaea92d683d05388b08fec9fe678f2efdab1dc0251580bfcb191581237c105963f0f1067c6fa3792b016d68284f4e201aaaaa37be5989b7fb9857e9")
        let answer = try TelegramCrypto.srpAnswer(
            password: "hunter2 ü", salt1: Data(1...40), salt2: Data(100...115), g: 3, p: p, srpB: srpB,
            fixedA: Data(repeating: 5, count: 256))
        #expect(answer.a.hexString == "3b4f3b84b9cdeb41d080253f00337e7c1a0578b6ffe22f461354a0236f796ecadc509329d44f64df346c895d71e92f15f6f1c785cd19df15713cd7062f3e52e725d17ccd00bdb5dab5d8fca14316d9a6f891d4a7c326146fc58f348797d927181277fbe402ed9fe3d1bf8366dc701c8354cdc070fb61455980ccec20df97f84dcc82ad8aa162165a8dc99571c21516180e2611e7ed17647a8cf2c106d0f0c1215e1e8567b977ea6b82a9d62c536c96cc1d09b0a7faca8bff6d986ee75fd204bce17dd21bd09cda614a93e9f79fb877b917f2a6cab82e5d04fcbe5629f2bb653ff0fed50bcad2be584c6d666afe1cd76f04a58d7b9fb04131c1d90536652414f6")
        #expect(answer.m1.hexString == "1be1302c7ba86d9e486d1f53ed6c4647d7a5f209c430bdbac0a11fc6e19578cf")
    }

    @Test func gzipPackedContentInflates() throws {
        let packed = Data(hex: "1f8b08000000000002ff73cbcc4975cb292d2e5648afca2c5028492d2e5170a3b21800ea53fed364000000")
        #expect(String(decoding: try TelegramGzip.inflate(packed), as: UTF8.self) == String(repeating: "FileFluss gzip test ", count: 5))
        #expect(throws: TelegramError.malformed) { try TelegramGzip.inflate(Data([1, 2, 3])) }
    }
}

@Suite("Telegram: TL serialisation")
struct TelegramTLTests {
    let schema = TLSchema.shared

    @Test func stringsArePaddedToFourBytes() throws {
        for length in [0, 1, 3, 4, 253, 254, 1000] {
            var w = TLWriter()
            w.bytes(Data(repeating: 0xAB, count: length))
            #expect(w.data.count % 4 == 0)
            var r = TLReader(w.data)
            #expect(try r.bytes().count == length)
            #expect(r.remaining == 0)
        }
    }

    @Test func schemaIsBundledAndParsed() throws {
        #expect(schema.byName.count > 1500)
        #expect(try schema.combinator(named: "messages.sendMedia").type == "Updates")
        #expect(schema.byID[0x5162463]?.name == "resPQ")
        #expect(try schema.combinator(named: "message").params.contains { $0.name == "media" && $0.condition?.bit == 9 })
    }

    @Test func flagsAreComputedFromPresentFields() throws {
        let data = try schema.encode(TLObject("messages.deleteMessages", ["revoke": .bool(true), "id": .vector([.int(5), .int(6)])]))
        var r = TLReader(data)
        #expect(try r.uint32() == 0xe58e95d2)
        #expect(try r.uint32() == 1)  // flags: revoke
        #expect(try r.uint32() == TLSchema.vectorID)
        #expect(try r.int32() == 2)
    }

    @Test func messagesRoundTripThroughTheSchema() throws {
        let document = TLObject("document", [
            "id": .long(77), "access_hash": .long(-5), "file_reference": .bytes(Data([1, 2, 3])), "date": .int(1_700_000_000),
            "mime_type": .string("application/pdf"), "size": .long(5_000_000_000), "dc_id": .int(4),
            "attributes": .vector([.object(TLObject("documentAttributeFilename", ["file_name": .string("Bericht.pdf")]))]),
        ])
        let message = TLObject("message", [
            "out": .bool(true), "id": .int(42), "peer_id": .object(TLObject("peerUser", ["user_id": .long(1)])),
            "date": .int(1_700_000_000), "message": .string("/Projekte/2026/Bericht.pdf"),
            "media": .object(TLObject("messageMediaDocument", ["document": .object(document)])),
        ])
        let encoded = try schema.encode(TLObject("messages.messages", [
            "messages": .vector([.object(message)]), "topics": .vector([]), "chats": .vector([]), "users": .vector([]),
        ]))
        let decoded = try #require(try schema.decode(encoded, as: "messages.Messages").object)
        let file = try #require(decoded["messages"]?.objects.first.flatMap(TelegramAPIClient.mediaFile))
        #expect(file.messageID == 42)
        #expect(file.size == 5_000_000_000)
        #expect(file.fileName == "Bericht.pdf")
        #expect(file.caption == "/Projekte/2026/Bericht.pdf")
        #expect(file.location == .document(id: 77, accessHash: -5, fileReference: Data([1, 2, 3]), dcID: 4))
    }

    @Test func boxedVectorsOfPrimitivesDecode() throws {
        var w = TLWriter()
        w.uint32(TLSchema.vectorID)
        w.int32(2)
        w.int64(10)
        w.int64(-1)
        #expect(try schema.decode(w.data, as: "Vector<long>").vector?.compactMap(\.long) == [10, -1])
    }

    @Test func unknownConstructorsAreReported() {
        var w = TLWriter()
        w.uint32(0xdeadbeef)
        #expect(throws: TelegramError.self) { try schema.decode(w.data, as: "Updates") }
    }

    @Test func missingRequiredFieldsAreRefused() {
        #expect(throws: TelegramError.self) { try schema.encode(TLObject("auth.sendCode", ["phone_number": .string("1")])) }
    }

    @Test func onlyServerFailuresAreSavedAgain() {
        #expect(TelegramError.rpc(code: 500, message: "INTERNAL").isServerFailure)
        #expect(TelegramError.rpc(code: -503, message: "Timeout").isServerFailure)
        #expect(!TelegramError.rpc(code: 400, message: "FILE_PART_INVALID").isServerFailure)
        #expect(!TelegramError.rpc(code: 420, message: "FLOOD_WAIT_3").isServerFailure)
        #expect(!TelegramError.connectionClosed.isServerFailure)
    }

    @Test func ownChannelsAreRecognised() {
        let own = TLObject("channel", ["creator": .bool(true), "broadcast": .bool(true), "id": .long(9),
                                       "access_hash": .long(3), "title": .string("Fotos")])
        #expect(TelegramAPIClient.ownChannel(own)?.chat == TelegramChat(kind: .channel(id: 9, accessHash: 3), title: "Fotos"))
        var joined = own
        joined.fields["creator"] = nil
        #expect(TelegramAPIClient.ownChannel(joined) == nil)
        var group = own
        group.fields["broadcast"] = nil
        #expect(TelegramAPIClient.ownChannel(group) == nil)
    }
}

@Suite("Telegram: folders and files")
struct TelegramIndexTests {

    private func file(_ id: Int32, caption: String = "", name: String? = nil, size: Int64 = 10,
                      mime: String = "application/octet-stream", photo: Bool = false) -> TelegramMediaFile {
        TelegramMediaFile(messageID: id, date: Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + Int(id))),
                          caption: caption, fileName: name, mimeType: mime, size: size,
                          location: .document(id: Int64(id), accessHash: 0, fileReference: Data(), dcID: 2), isPhoto: photo)
    }

    @Test func splitsPaths() {
        #expect(TelegramPaths.split("/") == nil)
        #expect(TelegramPaths.split("/Saved Messages")! == ("Saved Messages", "/"))
        #expect(TelegramPaths.split("/Fotos/2026/a.jpg/")! == ("Fotos", "/2026/a.jpg"))
        #expect(TelegramPaths.parent("/a/b") == "/a")
        #expect(TelegramPaths.parent("/a") == "/")
        #expect(TelegramPaths.join("/", "x") == "/x")
        #expect(TelegramPaths.join("/a", "x") == "/a/x")
    }

    @Test func onlyPathCaptionsArePaths() {
        #expect(TelegramPaths.captionPath("/a/b.txt") == "/a/b.txt")
        #expect(TelegramPaths.captionPath("Urlaub 2026") == nil)
        #expect(TelegramPaths.captionPath("/a\nb") == nil)
        #expect(TelegramPaths.captionPath("/") == nil)
        #expect(TelegramPaths.captionPath("/a//b") == nil)
    }

    @Test func filesWithoutPathCaptionsUseTheirOwnNames() {
        #expect(TelegramPaths.defaultName(for: file(1, name: "Scan.pdf")) == "Scan.pdf")
        #expect(TelegramPaths.defaultName(for: file(2, name: "a/b.txt")) == "a\u{2215}b.txt")
        #expect(TelegramPaths.defaultName(for: file(3, mime: "video/mp4")) == "video_3.mp4")
        #expect(TelegramPaths.defaultName(for: file(4, mime: "image/jpeg", photo: true)) == "photo_4.jpg")
    }

    @Test func buildsNestedFoldersFromCaptions() {
        let index = TelegramChatIndex(messages: [
            file(1, caption: "/Projekte/2026/Bericht.pdf"),
            file(2, caption: "/Projekte/Notizen.txt"),
            file(3, name: "Foto.jpg"),
            file(4, caption: "/Leer/", name: TelegramPaths.folderMarkerName),
        ])
        #expect(index.folders == ["/", "/Projekte", "/Projekte/2026", "/Leer"])
        let top = index.children(of: "/")
        #expect(top.folders == ["Leer", "Projekte"])
        #expect(top.files.map(\.name) == ["Foto.jpg"])
        #expect(index.children(of: "/Projekte").files.map(\.name) == ["Notizen.txt"])
        #expect(index.entries(under: "/Projekte").count == 2)
        #expect(index.markerIDs(under: "/Leer").map(\.id) == [4])
        #expect(index.files["/Leer/.filefluss-folder"] == nil)
    }

    @Test func listingEveryFolderOfABigChatStaysLinear() {
        // 1,000 folders of 20 files each, listed folder by folder as a walk does.
        var messages: [TelegramMediaFile] = []
        for folder in 0..<1_000 {
            for file in 0..<20 {
                let name = String(format: "/d%04d/f%02d.txt", folder, 19 - file)
                messages.append(self.file(Int32(folder * 20 + file + 1), caption: name))
            }
        }
        let index = TelegramChatIndex(messages: messages)

        let top = index.children(of: "/")
        #expect(top.folders.count == 1_000)
        #expect(top.folders.first == "d0000")
        #expect(top.files.isEmpty)
        for folder in 0..<1_000 {
            let children = index.children(of: String(format: "/d%04d", folder))
            #expect(children.folders.isEmpty)
            #expect(children.files.count == 20)
            #expect(children.files.first?.name == "f00.txt")
        }
        #expect(index.children(of: "/missing").files.isEmpty)
    }

    @Test func sameNamesGetTheMessageIDAppended() {
        let index = TelegramChatIndex(messages: [file(5, name: "IMG.jpg"), file(9, name: "IMG.jpg")])
        #expect(index.files["/IMG.jpg"]?.file.messageID == 9)
        #expect(index.files["/IMG (5).jpg"]?.file.messageID == 5)
    }

    @Test func aFolderWinsItsNameOverAFile() {
        let index = TelegramChatIndex(messages: [file(1, caption: "/Docs"), file(2, caption: "/Docs/a.txt")])
        #expect(index.folders.contains("/Docs"))
        #expect(index.files["/Docs (1)"]?.file.messageID == 1)
    }

    @Test func chatNamesAreUniqueAndSavedMessagesComesFirst() {
        let names = TelegramPaths.chatNames([
            TelegramChat(kind: .channel(id: 1, accessHash: 0), title: "Backup"),
            TelegramChat(kind: .channel(id: 2, accessHash: 0), title: "Backup"),
            TelegramChat(kind: .channel(id: 3, accessHash: 0), title: "Archiv/2026"),
            TelegramChat(kind: .channel(id: 4, accessHash: 0), title: "Saved Messages"),
        ]).map(\.name)
        #expect(names == ["Saved Messages", "Archiv\u{2215}2026", "Backup (1)", "Backup (2)", "Saved Messages (4)"])
    }

    @Test func phoneNumbersAndAPICredentials() {
        #expect(TelegramProvider.normalizedPhoneNumber("+49 (170) 123-4567") == "491701234567")
        #expect(TelegramProvider.normalizedPhoneNumber("0049 170 1234567") == "491701234567")
        #expect(TelegramProvider.validateAPICredentials(apiID: " 123456 ", apiHash: "0123456789abcdef0123456789abcdef") == 123456)
        #expect(TelegramProvider.validateAPICredentials(apiID: "abc", apiHash: "0123456789abcdef0123456789abcdef") == nil)
        #expect(TelegramProvider.validateAPICredentials(apiID: "1", apiHash: "short") == nil)
    }

    @Test func uploadLimitsFollowPremium() {
        #expect(TelegramProvider.uploadLimit == 2_097_152_000)
        #expect(TelegramProvider.premiumUploadLimit == 4_194_304_000)
    }
}

/// A server that takes every packet and never answers.
private final class SilentTelegramTransport: TelegramTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var sent = 0
    var packetsSent: Int { lock.withLock { sent } }
    func send(_ packet: Data) { lock.withLock { sent += 1 } }
    func receive() async throws -> Data {
        try await Task.sleep(nanoseconds: 3_600_000_000_000)
        throw TelegramError.connectionClosed
    }
    func close() {}
}

@Suite("Telegram: cancelling a request")
struct TelegramCancellationTests {
    @Test func cancellingEndsTheWaitAtOnce() async throws {
        let transport = SilentTelegramTransport()
        let session = TelegramSession(dcID: 2, transport: transport, authKey: Data(repeating: 7, count: 256),
                                      serverSalt: 1, timeOffset: 0)
        let request = Task { try await session.invoke(Data(repeating: 0, count: 8), timeout: 120) }
        while transport.packetsSent == 0 { await Task.yield() }
        let started = Date()
        request.cancel()
        await #expect(throws: CancellationError.self) { try await request.value }
        #expect(Date().timeIntervalSince(started) < 5)
    }

    @Test func aCancelledTaskSendsNothing() async throws {
        let transport = SilentTelegramTransport()
        let session = TelegramSession(dcID: 2, transport: transport, authKey: Data(repeating: 7, count: 256),
                                      serverSalt: 1, timeOffset: 0)
        let request = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await session.invoke(Data(repeating: 0, count: 8))
        }
        await #expect(throws: CancellationError.self) { try await request.value }
        #expect(transport.packetsSent == 0)
    }
}
