import Foundation

extension URLRequest {
    /// A new availability check must contact the feed even when an earlier response
    /// is still within its freshness lifetime. Servers can revalidate unchanged data.
    static func updateMetadata(_ url: URL, timeout: TimeInterval = 15) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadRevalidatingCacheData, timeoutInterval: timeout)
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        return request
    }
}

public struct UpdateCheckCache: Codable, Sendable {
    public static let automaticCooldown: TimeInterval = 3600

    public let attemptedAt: Date
    public let checkedAt: Date?
    private let rows: [Row]

    public init(attemptedAt: Date, checkedAt: Date?, items: [UpdateItem]) {
        self.attemptedAt = attemptedAt
        self.checkedAt = checkedAt
        rows = items.map(Row.init)
    }

    public func allowsAutomaticCheck(at now: Date) -> Bool {
        Self.allowsAutomaticCheck(after: attemptedAt, at: now)
    }

    fileprivate static func allowsAutomaticCheck(after attempt: Date?, at now: Date) -> Bool {
        guard let attempt else { return true }
        let elapsed = now.timeIntervalSince(attempt)
        return elapsed < 0 || elapsed >= Self.automaticCooldown
    }

    /// Keep live paths, running state, exclusions and link destinations.
    public func restore(into inventory: [UpdateItem]) -> [UpdateItem] {
        let byID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        return inventory.map { item in
            guard item.status == .readyToCheck, let cached = byID[item.id], cached.status != .managedElsewhere,
                  cached.bundleID == item.bundleID, cached.isMacAppStoreApp == item.isMacAppStoreApp,
                  cached.version == item.installedVersion, cached.build == item.installedBuild,
                  cached.repository == item.repository?.name,
                  cached.routeID == item.routeID,
                  cached.packageID == item.package?.id else { return item }
            return cached.restore(into: item)
        }
    }

    private struct Row: Codable {
        enum Action: String, Codable { case original, none, install, enableStoreUpdates, openApp }
        let id: String
        let bundleID: String?
        let isMacAppStoreApp: Bool
        let version: String
        let build: String
        let repository: String?
        let packageID: String?
        let routeID: String?
        let sourceID: String?
        let status: UpdateItem.Status
        let offeredVersion: String
        let detail: String
        let sourceLabel: String?
        let catalogToken: String?
        let action: Action

        /// `brewPackageID` predates other package managers; Homebrew IDs are unchanged.
        enum CodingKeys: String, CodingKey {
            case id, bundleID, isMacAppStoreApp, version, build, repository, packageID = "brewPackageID"
            case status, offeredVersion, detail, sourceLabel, catalogToken, action, routeID, sourceID
        }

        init(_ item: UpdateItem) {
            id = item.id
            bundleID = item.bundleID
            isMacAppStoreApp = item.isMacAppStoreApp
            version = item.installedVersion
            build = item.installedBuild
            repository = item.repository?.name
            packageID = item.package?.id
            routeID = item.routeID
            sourceID = item.sourceID
            status = item.status
            offeredVersion = item.offeredVersion
            detail = item.detail
            sourceLabel = item.sourceLabel.isEmpty ? nil : item.sourceLabel
            if case .openRelease(let page) = item.action, HomebrewCatalog.listing(page.lastPathComponent) == page {
                catalogToken = page.lastPathComponent
            } else {
                catalogToken = nil
            }
            switch item.action {
            case .enableStoreUpdates: action = .enableStoreUpdates
            case .install: action = .install
            case .openApp: action = .openApp
            case nil: action = .none
            default: action = .original
            }
        }

        func restore(into item: UpdateItem) -> UpdateItem {
            var result = item
            result.status = status
            result.offeredVersion = offeredVersion
            result.sourceID = sourceID
            result.detail = detail
            if let sourceLabel, !sourceLabel.isEmpty { result.sourceLabel = sourceLabel }
            switch action {
            case .original:
                if status == .newerRelease, item.action == .openApp, let catalogToken,
                   let listing = HomebrewCatalog.listing(catalogToken) {
                    result.action = .openRelease(listing)
                }
            case .enableStoreUpdates: result.action = item.isMacAppStoreApp ? .enableStoreUpdates : item.action
            case .none: result.action = nil
            case .install: result.action = item.path != nil || item.packageCanUpgrade ? .install : item.action
            case .openApp: result.action = item.path == nil ? item.action : .openApp
            }
            return result
        }
    }
}

/// Coalesce work while an install, inventory load or check is in flight. A new run
/// report requires a full check even if the previous check just started.
package struct UpdateRefreshQueue {
    package enum Job { case inventory, check }

    package private(set) var pending: Job?
    private var lastAttempt: Date?

    package init() {}

    package mutating func request(_ job: Job) {
        if pending != .check { pending = job }
    }

    package mutating func takeIfReady(_ ready: Bool, at now: Date) -> Job? {
        guard ready else { return nil }
        defer { pending = nil }
        if pending == .check || UpdateCheckCache.allowsAutomaticCheck(after: lastAttempt, at: now) {
            lastAttempt = now
            return .check
        }
        return pending
    }
}
