import SwiftUI
import FileFlussCore

@Observable @MainActor
final class SearchViewModel {
    var searchText: String = ""
    var results: [SearchResultItem] = [] {
        didSet { _filteredCache = nil; _groupedCache = nil; _sourcesCache = nil }
    }
    var status: SearchStatus = .idle
    var sourceFilter: SourceFilter = .all {
        didSet { _filteredCache = nil; _groupedCache = nil }
    }

    /// Memoised `filteredResults`, `groupedResults` and `availableSources`.
    /// The popup reads them several times per redraw, and it redraws for
    /// every batch while results stream in: recomputed each time, that was
    /// a pass over every result so far, several times a batch. Invalidated
    /// by the `didSet`s above; `@ObservationIgnored` so filling them never
    /// triggers a redraw of its own.
    @ObservationIgnored private var _filteredCache: [SearchResultItem]?
    @ObservationIgnored private var _groupedCache: [ResultGroup]?
    @ObservationIgnored private var _sourcesCache: [SourceOption]?

    typealias ResultGroup = (source: String, icon: String?, providerType: CloudProviderType?, items: [SearchResultItem])
    typealias SourceOption = (label: String, filter: SourceFilter, providerType: CloudProviderType?)
    /// When on, search also queries the offline index for unmounted drives
    /// and disconnected cloud accounts. Persisted across launches.
    var includeOffline: Bool = UserDefaults.standard.object(forKey: "search.includeOffline") as? Bool ?? false {
        didSet { UserDefaults.standard.set(includeOffline, forKey: "search.includeOffline") }
    }

    private var searchTask: Task<Void, Never>?

    enum SourceFilter: Hashable {
        case all
        case local
        case cloud(UUID)
    }

    var filteredResults: [SearchResultItem] {
        // Read first, so a view that only ever gets the cached value still
        // depends on the inputs.
        let results = results
        let sourceFilter = sourceFilter
        if let cached = _filteredCache { return cached }
        let filtered: [SearchResultItem]
        switch sourceFilter {
        case .all:
            filtered = results
        case .local:
            filtered = results.filter { $0.localFileItem != nil }
        case .cloud(let accountId):
            filtered = results.filter { $0.cloudAccountId == accountId }
        }
        _filteredCache = filtered
        return filtered
    }

    /// Groups results by source for display
    var groupedResults: [ResultGroup] {
        let filteredResults = filteredResults
        if let cached = _groupedCache { return cached }
        let groups = Self.group(filteredResults)
        _groupedCache = groups
        return groups
    }

    private static func group(_ filteredResults: [SearchResultItem]) -> [ResultGroup] {
        var localItems: [SearchResultItem] = []
        var cloudGroups: [UUID: (name: String, providerType: CloudProviderType?, items: [SearchResultItem])] = [:]
        var offlineGroups: [String: (name: String, items: [SearchResultItem])] = [:]

        for item in filteredResults {
            switch item {
            case .local:
                localItems.append(item)
            case .cloud(_, let accountId, let accountName):
                var group = cloudGroups[accountId] ?? (name: accountName, providerType: nil, items: [])
                group.items.append(item)
                cloudGroups[accountId] = group
            case .offline(_, _, _, _, _, let sourceId, let sourceName, _):
                var group = offlineGroups[sourceId] ?? (name: L10n.format("%@ (offline)", sourceName), items: [])
                group.items.append(item)
                offlineGroups[sourceId] = group
            }
        }

        var groups: [(source: String, icon: String?, providerType: CloudProviderType?, items: [SearchResultItem])] = []
        if !localItems.isEmpty {
            groups.append((source: L10n.text("Local Files"), icon: "externaldrive.fill", providerType: nil, items: localItems))
        }
        for (_, group) in cloudGroups.sorted(by: { $0.value.name < $1.value.name }) {
            groups.append((source: group.name, icon: nil, providerType: group.providerType, items: group.items))
        }
        for (_, group) in offlineGroups.sorted(by: { $0.value.name < $1.value.name }) {
            groups.append((source: group.name, icon: "wifi.slash", providerType: nil, items: group.items))
        }
        return groups
    }

    /// Available filter options based on current results
    var availableSources: [SourceOption] {
        let results = results
        if let cached = _sourcesCache { return cached }
        let sources = Self.sources(in: results)
        _sourcesCache = sources
        return sources
    }

    private static func sources(in results: [SearchResultItem]) -> [SourceOption] {
        var sources: [SourceOption] = []
        sources.append((L10n.text("All"), .all, nil))

        let hasLocal = results.contains { $0.localFileItem != nil }
        if hasLocal {
            sources.append((L10n.text("Local"), .local, nil))
        }

        var seenAccounts = Set<UUID>()
        for item in results {
            if case .cloud(_, let accountId, let accountName) = item, !seenAccounts.contains(accountId) {
                seenAccounts.insert(accountId)
                sources.append((accountName, .cloud(accountId), nil))
            }
        }
        return sources
    }

    func performSearch(
        localDirectory: URL?,
        allAccounts: [(id: UUID, name: String)],
        extraLocalRoots: [(url: URL, name: String)] = [],
        offlineCloudAccounts: [(id: UUID, name: String)] = [],
        offlineDrives: [(id: String, name: String)] = []
    ) {
        searchTask?.cancel()

        guard !searchText.isEmpty else {
            results = []
            status = .idle
            return
        }

        status = .searching(sourcesCompleted: 0, sourcesTotal: 0)

        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }

            results = []

            let request = SearchCoordinator.SearchRequest(
                query: searchText,
                scope: .allSources,
                localDirectory: localDirectory,
                cloudAccountId: nil,
                cloudPath: nil,
                allAccounts: allAccounts,
                extraLocalRoots: extraLocalRoots,
                includeOffline: includeOffline,
                offlineCloudAccounts: offlineCloudAccounts,
                offlineDrives: offlineDrives
            )

            let stream = await SearchCoordinator.shared.search(request: request)
            var completedSources = 0
            var seenResultIds = Set<String>()
            var totalSources = 0
            var seenSourceNames = Set<String>()

            for await batch in stream {
                guard !Task.isCancelled else { return }
                if batch.isComplete {
                    completedSources += 1
                } else {
                    if !batch.items.isEmpty && !seenSourceNames.contains(batch.source) {
                        totalSources += 1
                        seenSourceNames.insert(batch.source)
                    }
                    // Kept across batches: rebuilding this per batch meant
                    // re-deriving an id string for every result already on
                    // screen, so the list stalled exactly while it was
                    // filling — which is when the user is reading it.
                    let newItems = batch.items.filter { seenResultIds.insert($0.id).inserted }
                    results.append(contentsOf: newItems)
                }
                status = .searching(
                    sourcesCompleted: completedSources,
                    sourcesTotal: max(totalSources, completedSources)
                )
            }
            status = .complete(resultCount: results.count)
        }
    }

    func clear() {
        searchTask?.cancel()
        searchTask = nil
        searchText = ""
        results = []
        status = .idle
        sourceFilter = .all
    }
}
