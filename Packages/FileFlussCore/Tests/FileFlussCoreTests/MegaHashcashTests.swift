import CryptoKit
import Foundation
import Testing
@testable import FileFlussCore

@Suite("Mega: hashcash")
struct MegaHashcashTests {
    private let tokenData = Data((0..<48).map { UInt8($0) })
    private var token: String {
        tokenData.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    @Test func anEasyChallengeIsSolvedWithANonceThatMeetsTheThreshold() async throws {
        // Easiness 255: the first word must be at most 127 << 24, about one hash in two.
        let solution = try await MegaAPIClient.solveHashcash(challenge: "1:255:0:\(token)", workerCount: 2)
        let parts = solution.split(separator: ":")
        #expect(parts.count == 3 && parts[0] == "1" && String(parts[1]) == token)

        var nonceText = String(parts[2]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while nonceText.count % 4 != 0 { nonceText += "=" }
        let nonce = try #require(Data(base64Encoded: nonceText))
        #expect(nonce.count == 4)

        var buffer = nonce
        for _ in 0..<262_144 { buffer.append(tokenData) }
        let digest = Array(SHA256.hash(data: buffer))
        let word = UInt32(digest[0]) << 24 | UInt32(digest[1]) << 16 | UInt32(digest[2]) << 8 | UInt32(digest[3])
        #expect(word <= 127 << 24)
    }

    @Test func cancellingStopsTheWorkers() async throws {
        // Easiness 0: the first word must be at most 8, which no worker meets in this test's lifetime.
        let challenge = "1:0:0:\(token)"
        let solving = Task { try await MegaAPIClient.solveHashcash(challenge: challenge, workerCount: 2) }
        try await Task.sleep(nanoseconds: 200_000_000)
        let started = Date()
        solving.cancel()
        await #expect(throws: CancellationError.self) { try await solving.value }
        #expect(Date().timeIntervalSince(started) < 5)
    }

    @Test func aMalformedChallengeIsRefused() async {
        await #expect(throws: CloudProviderError.self) {
            try await MegaAPIClient.solveHashcash(challenge: "2:255:0:\(token)")
        }
    }
}
