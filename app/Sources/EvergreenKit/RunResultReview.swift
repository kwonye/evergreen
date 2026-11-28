/// Presentation-only filter for the results of one run.
public struct RunResultReview: Sendable {
    public enum Filter: Hashable, Sendable {
        case all
        case needsReview
    }

    public let results: [RunResult]
    public let needsReview: [RunResult]

    public init(results: [RunResult]) {
        self.results = results
        needsReview = results.filter(\.status.needsAttention)
    }

    public var canFilter: Bool { !needsReview.isEmpty && needsReview.count < results.count }

    /// Don't renumber or relabel same-named apps when some of their rows are hidden.
    public var labels: [RunResult.ID: String] { RunResultLabels.distinguishers(for: results) }

    public func visibleResults(_ filter: Filter) -> [RunResult] {
        filter == .needsReview && canFilter ? needsReview : results
    }
}
