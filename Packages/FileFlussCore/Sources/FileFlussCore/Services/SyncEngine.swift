import Foundation

public actor SyncEngine {
    public static let shared = SyncEngine()

    private var providers: [UUID: any CloudProvider] = [:]

    public func registerProvider(for accountId: UUID, provider: any CloudProvider) {
        providers[accountId] = provider
    }

    public func removeProvider(for accountId: UUID) {
        providers.removeValue(forKey: accountId)
    }

    public func provider(for accountId: UUID) -> (any CloudProvider)? {
        providers[accountId]
    }

}
