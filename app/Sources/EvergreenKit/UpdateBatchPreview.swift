import Foundation

/// A snapshot of the exact targets shown when the user opens the Update All confirmation.
public struct UpdateBatchPreview: Sendable {
    public let targets: [UpdateItem]
    public let previewNames: [String]
    public let additionalCount: Int
    public let outsideSearchCount: Int

    /// Pass nil when there is no search filter, or the visible item IDs when opening the confirmation.
    public init(targets: [UpdateItem], visibleIDs: Set<String>?) {
        self.targets = targets
        previewNames = targets.prefix(4).map(\.name)
        additionalCount = targets.count - previewNames.count
        outsideSearchCount = visibleIDs.map { visible in
            targets.count { !visible.contains($0.id) }
        } ?? 0
    }

    public var summary: String {
        guard !previewNames.isEmpty else { return "" }
        var names = previewNames
        if additionalCount > 0 { names.append("\(additionalCount) more") }
        let included = "Includes \(ListFormatter.localizedString(byJoining: names))."
        switch outsideSearchCount {
        case 0: return included
        case 1: return included + " One update is outside the current search and is still included."
        default: return included + " \(outsideSearchCount) updates are outside the current search and are still included."
        }
    }
}
