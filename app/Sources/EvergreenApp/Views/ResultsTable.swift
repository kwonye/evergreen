import AppKit
import EvergreenKit
import SwiftUI

/// Per-app results of a run or a stored report.
struct ResultsTable: View {
    let results: [RunResult]
    @ScaledMetric(relativeTo: .body) private var rowHeight = 46.0
    @State private var selection: RunResult.ID?
    @State private var sortOrder: [KeyPathComparator<RunResult>] = []
    @State private var reviewFilter: RunResultReview.Filter = .all

    init(results: [RunResult], initialFilter: RunResultReview.Filter = .all) {
        self.results = results
        _reviewFilter = State(initialValue: initialFilter)
    }

    var body: some View {
        let review = RunResultReview(results: results)
        let distinguishers = review.labels
        let shown = review.visibleResults(reviewFilter)
        let rows = sortOrder.isEmpty ? shown : shown.sorted(using: sortOrder)
        Table(rows, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("App", value: \.historyDisplayName) { result in
                ResultAppCell(result: result, subtitle: distinguishers[result.id], rowHeight: rowHeight)
            }
            .width(min: 150, ideal: 210)

            TableColumn("Status", value: \.status.rawValue) { result in
                StatusBadge(status: result.status, isSelected: selection == result.id)
                    .fixedSize()
                    .frame(height: rowHeight, alignment: .leading)
            }
            .width(min: 120, ideal: 165, max: 200)

            TableColumn("Version", value: \.versionChange) { result in
                Text(result.versionChange.isEmpty ? "—" : result.versionChange)
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(height: rowHeight, alignment: .leading)
                    .help(result.versionChange)
                    .foregroundStyle(result.after.isEmpty ? .secondary : .primary)
            }
            .width(min: 60, ideal: 100, max: 180)

            TableColumn("Detail", value: \.detail) { result in
                Text(result.detail)
                    .lineLimit(2)
                    .frame(height: rowHeight, alignment: .leading)
                    .foregroundStyle(.secondary)
                    .help(ResultDetail.text(for: result))
                    .accessibilityHint(ResultDetail.text(for: result).isEmpty ? "" : "Select the row to read the full explanation below the table.")
            }
            .width(min: 120)
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if review.canFilter {
                ResultFilterBar(review: review, filter: $reviewFilter)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            selectedDetail(rows: rows, labels: distinguishers)
        }
        .onChange(of: shown.map(\.id)) { _, visibleIDs in
            if let selection, !visibleIDs.contains(selection) { self.selection = nil }
        }
        .contextMenu(forSelectionType: RunResult.ID.self) { ids in
            if let id = ids.first, let result = rows.first(where: { $0.id == id }) {
                Button("Copy Bundle ID") { copy(result.bundleID) }
                    .disabled(result.bundleID.isEmpty)
                Button("Copy App Path") { copy(result.path) }
                    .disabled(result.path.isEmpty)
                Button("Copy Detail") { copy(ResultDetail.text(for: result)) }
                    .disabled(ResultDetail.text(for: result).isEmpty)
            }
        }
    }

    @ViewBuilder
    private func selectedDetail(rows: [RunResult], labels: [RunResult.ID: String]) -> some View {
        if let detail = ResultDetail(selection: selection, rows: rows, labels: labels) {
            ResultDetailPane(detail: detail, copy: copy)
        }
    }

    private func copy(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }
}

/// The explanation shown for the selected row: its heading and the one text payload that
/// both the detail pane and the context menu copy.
struct ResultDetail: Equatable {
    let heading: String
    let text: String

    /// `nil` when nothing is selected, the selection is not among `rows`, or the row has nothing to explain.
    init?(selection: RunResult.ID?, rows: [RunResult], labels: [RunResult.ID: String]) {
        guard let selected = rows.first(where: { $0.id == selection }) else { return nil }
        let text = Self.text(for: selected)
        guard !text.isEmpty else { return nil }
        let name = selected.historyDisplayName
        self.heading = labels[selected.id].map { "\(name), \($0)" } ?? name
        self.text = text
    }

    static func text(for result: RunResult) -> String {
        [result.detail, result.verification.isEmpty ? "" : "Verification: \(result.verification)"]
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }
}

struct ResultDetailPane: View {
    let detail: ResultDetail
    let copy: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider()
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(detail.heading)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Button("Copy Detail", action: copyDetail)
                    .controlSize(.small)
                    .accessibilityLabel("Copy Detail, \(detail.heading)")
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 4)
            ScrollView {
                Text(detail.text)
                    .font(.callout)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
            }
            .frame(maxHeight: 110)
            .fixedSize(horizontal: false, vertical: true)
        }
        .background(.background)
    }

    func copyDetail() { copy(detail.text) }
}

private struct ResultFilterBar: View {
    let review: RunResultReview
    @Binding var filter: RunResultReview.Filter

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Picker("App results", selection: $filter) {
                    Text("All Results").tag(RunResultReview.Filter.all)
                    Text("Needs Review").tag(RunResultReview.Filter.needsReview)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(maxWidth: 240)
                Text("\(review.needsReview.count) of \(review.results.count) need review")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            Divider()
        }
        .background(.background)
    }
}

private struct ResultAppCell: View {
    let result: RunResult
    let subtitle: String?
    let rowHeight: Double

    private var helpText: String {
        let name = result.historyDisplayName
        return subtitle.map { "\(name), \($0)" } ?? name
    }

    var body: some View {
        HStack(spacing: 8) {
            BundleIconView(bundleID: result.bundleID, size: 20)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(result.historyDisplayName).lineLimit(1)
                    if result.bundleID == InventoryApp.ownBundleID {
                        Image(systemName: "tree.fill")
                            .font(.caption)
                            .foregroundStyle(.blue)
                            .help("Evergreen leaves itself running during updates.")
                            .accessibilityLabel("This app")
                    }
                }
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
        .frame(height: rowHeight, alignment: .leading)
        .help(helpText)
        .accessibilityElement(children: .combine)
    }
}

/// One-line summary of status counts, e.g. "3 Updated · 1 Deferred".
struct ResultsSummary: View {
    let report: RunReport

    var body: some View {
        let counts = Dictionary(grouping: report.results, by: \.status).mapValues(\.count)
        let ordered = ResultStatus.known.filter { counts[$0] != nil }
            + counts.keys.filter { !$0.isKnown }.sorted { $0.rawValue < $1.rawValue }
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
            ForEach(ordered, id: \.self) { status in
                HStack(spacing: 3) {
                    Image(systemName: status.symbolName)
                    Text("\(counts[status] ?? 0) \(status.title)")
                }
                .font(.caption)
                .foregroundStyle(status.tone.color)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(status.tone.color.opacity(0.12), in: Capsule())
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(counts[status] ?? 0) \(status.title)")
                .fixedSize()
            }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
