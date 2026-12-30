import Foundation

/// A snapshot of the exact targets shown when the user opens the Update All confirmation.
public struct UpdateBatchPreview: Identifiable, Sendable {
    public struct Row: Identifiable, Sendable, Equatable {
        public let id: UpdateItem.ID
        public let name: String
        public let location: String?
        public let packageKindLabel: String?
        public let isOutsideSearch: Bool
    }

    public let id = UUID()
    public let targets: [UpdateItem]
    public let rows: [Row]

    /// How many captured targets the active search hides, so the review can say so before the list.
    public var outsideSearchCount: Int { rows.count { $0.isOutsideSearch } }

    /// Pass nil when there is no search filter, or the visible item IDs when opening the confirmation.
    /// A filtered review can identify copies against the full inventory without adding them as targets.
    public init(targets: [UpdateItem], visibleIDs: Set<String>?, identifyingAmong inventory: [UpdateItem]? = nil) {
        self.targets = targets
        let targetsByName = Dictionary(grouping: inventory ?? targets) { $0.name.localizedLowercase }
        rows = targets.map { target in
            let peers = targetsByName[target.name.localizedLowercase] ?? []
            let location = target.path.flatMap { path in
                Self.distinguishingLocation(for: path, among: peers.compactMap(\.path))
            }
            // Same-named packages from different managers, or a formula and a cask, show where each comes from.
            let packageKindLabel = target.package.flatMap { package -> String? in
                guard peers.contains(where: { $0.package != nil && $0.package != package }) else { return nil }
                return package.kindTitle
            }
            return Row(id: target.id, name: target.name, location: location, packageKindLabel: packageKindLabel,
                       isOutsideSearch: visibleIDs?.contains(target.id) == false)
        }
    }

    private static func distinguishingLocation(for path: String, among paths: [String]) -> String? {
        let peers = paths.filter { $0 != path }.map { ($0 as NSString).pathComponents }
        guard !peers.isEmpty else { return nil }
        let components = (path as NSString).pathComponents
        for length in components.indices.dropFirst() {
            let suffix = components.suffix(length)
            if peers.allSatisfy({ $0.suffix(length) != suffix }) {
                return "…/" + suffix.joined(separator: "/")
            }
        }
        return (path as NSString).abbreviatingWithTildeInPath
    }
}
