import EvergreenKit
import SwiftUI

struct HistoryView: View {
    let history: HistoryModel
    let stateDirectory: URL
    let reveal: () -> Void

    @State private var selection: HistorySelection?
    @State private var reviewID = UUID()
    @State private var filter: HistoryJournal.Filter = .all

    var body: some View {
        Group {
            if let selection {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 10) {
                        Button {
                            self.selection = nil
                        } label: {
                            Label("All Runs", systemImage: "chevron.backward")
                                .font(.callout.weight(.medium))
                        }
                        .floatingGlassButton(size: .small)
                        Spacer()
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    Divider()
                    detail(for: selection)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                overview
            }
        }
        .onChange(of: history.requestedReview, initial: true) {
            guard let requested = history.requestedReview else { return }
            selection = HistorySelection.reviewDestination(for: requested, latest: history.latest)
            reviewID = UUID()
            history.requestedReview = nil
        }
        .onChange(of: history.latest) {
            if case .review(let requested) = selection, requested != history.latest {
                selection = nil
            }
        }
        .navigationTitle("History")
        .toolbar {
            ToolbarItemGroup {
                Button(action: reveal) {
                    Label("Show Reports in Finder", systemImage: "folder")
                }
                .help("Reveal the state folder: \(stateDirectory.path)")
                Button {
                    Task { await history.refresh() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .help("Reload reports (⌘R)")
                .disabled(history.state.isLoading)
            }
        }
    }

    @ViewBuilder
    private var overview: some View {
        let journal = HistoryJournal(latest: history.latest, runs: history.runs)
        let error = history.state.errorMessage
        if journal.isEmpty && error == nil {
            if history.state == .loaded {
                ContentUnavailableView("No Runs Yet", systemImage: "clock.arrow.circlepath",
                                       description: Text("Reports appear here after the first update or scheduled run."))
            } else {
                LoadingView(message: "Loading runs…")
            }
        } else {
            let visible = filter == .all ? journal
                : HistoryJournal(latest: history.latest, runs: history.runs, filter: filter)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    if let latest = visible.latest {
                        FeaturedRun(report: latest, filter: $filter, hasRuns: !journal.isEmpty) {
                            selection = .latest
                        }
                    } else {
                        if !journal.isEmpty {
                            Picker("Show runs", selection: $filter) {
                                Text("All Runs").tag(HistoryJournal.Filter.all)
                                Text("Needs Review").tag(HistoryJournal.Filter.needsReview)
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                            .frame(maxWidth: 260)
                        }
                        if let error {
                            ErrorStateView(title: "Couldn’t Load the Latest Report", message: error) {
                                Task { await history.refresh() }
                            }
                        }
                    }

                    if filter == .needsReview && visible.isEmpty && error == nil {
                        EvergreenCard {
                            ContentUnavailableView("Nothing Needs Review", systemImage: "checkmark.circle",
                                                   description: Text("None of your recent runs needs your attention."))
                                .padding(.vertical, 40)
                                .frame(maxWidth: .infinity)
                        }
                    }

                    ForEach(archiveMonths(visible.earlier), id: \.month) { section in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(section.month?.formatted(.dateTime.month(.wide).year()) ?? "Undated runs")
                                .font(.system(.title3, design: .serif))
                                .padding(.horizontal, 4)
                            EvergreenCard {
                                ForEach(Array(section.runs.enumerated()), id: \.element.id) { index, run in
                                    if index > 0 {
                                        Rectangle()
                                            .fill(EvergreenTheme.rowDivider)
                                            .frame(height: 0.5)
                                            .padding(.leading, 68)
                                    }
                                    Button { selection = .stored(run.url) } label: {
                                        ArchiveRow(run: run)
                                    }
                                    .buttonStyle(JournalButtonStyle())
                                }
                            }
                        }
                    }
                }
                .padding(24)
                .frame(maxWidth: EvergreenTheme.maxContentWidth)
                .frame(maxWidth: .infinity)
            }
        }
    }

    private func archiveMonths(_ runs: [StoredRun]) -> [(month: Date?, runs: [StoredRun])] {
        let calendar = Calendar.current
        let groups = Dictionary(grouping: runs) { run in
            run.date.flatMap { calendar.dateInterval(of: .month, for: $0)?.start }
        }
        return groups.map { (month: $0.key, runs: $0.value) }
            .sorted { ($0.month ?? .distantPast) > ($1.month ?? .distantPast) }
    }

    @ViewBuilder
    private func detail(for item: HistorySelection) -> some View {
        switch item {
        case .review(let report):
            ReportDetail(report: report, initialFilter: .needsReview)
                .id(reviewID)
        case .latest:
            if let report = history.latest {
                ReportDetail(report: report)
            } else if let message = history.state.errorMessage {
                ErrorStateView(title: "Couldn’t Load the Latest Report", message: message) {
                    Task { await history.refresh() }
                }
            } else {
                LoadingView(message: "Loading last run…")
            }
        case .stored(let url):
            if let run = history.runs.first(where: { $0.id == url }) {
                if let report = run.report {
                    ReportDetail(report: report)
                } else {
                    ErrorStateView(title: "Unreadable Report", message: run.error ?? "Unknown error")
                }
            } else {
                ContentUnavailableView("Report Not Found", systemImage: "doc.questionmark")
            }
        }
    }
}

private enum RunHeadline {
    static func title(for report: RunReport) -> String {
        let visible = report.results.filter { !$0.isProtected }
        if visible.count == 1, let only = visible.first {
            return only.historyDisplayName
        }
        let updated = visible.filter { $0.status == .updated || $0.status == .updatedAndRelaunched }
        if updated.count == 1, let only = updated.first, visible.count <= 3 {
            return only.historyDisplayName
        }
        if !updated.isEmpty && updated.count <= 2 {
            return updated.map(\.historyDisplayName).joined(separator: ", ")
        }
        if !updated.isEmpty {
            return "\(updated.prefix(2).map(\.historyDisplayName).joined(separator: ", ")) +\(updated.count - 2)"
        }
        return report.apply ? "Applied run" : "Preview"
    }

    static func detail(for report: RunReport) -> String? {
        let visible = report.results.filter { !$0.isProtected }
        if visible.count == 1, let only = visible.first {
            if !only.versionChange.isEmpty {
                return "\(only.status.title) · \(only.versionChange)"
            }
            return only.status.title
        }
        return nil
    }
}

private struct FeaturedRun: View {
    let report: RunReport
    @Binding var filter: HistoryJournal.Filter
    let hasRuns: Bool
    let openLatest: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button(action: openLatest) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("LATEST RUN")
                                .font(.caption2.weight(.semibold))
                                .tracking(1.0)
                                .foregroundStyle(.white.opacity(0.68))
                            Text(report.startedDate?.formatted(.dateTime.weekday(.wide).month(.wide).day()) ?? "Unknown date")
                                .font(.system(size: 30, weight: .regular, design: .serif))
                            if let date = report.startedDate {
                                Text("\(date.formatted(.dateTime.year()))  ·  \(date.formatted(date: .omitted, time: .shortened))")
                                    .foregroundStyle(.white.opacity(0.78))
                                    .font(.subheadline)
                            }
                        }
                        Spacer(minLength: 12)
                        Group {
                            let icon = Image(systemName: "arrow.up.forward")
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.92))
                                .frame(width: 30, height: 30)
                                .background(.white.opacity(0.14), in: Circle())
                                .overlay(Circle().strokeBorder(.white.opacity(0.24), lineWidth: 0.75))
                            if #available(macOS 26.0, *) {
                                icon.glassEffect(.clear.interactive(), in: .circle)
                            } else {
                                icon
                            }
                        }
                        .accessibilityHidden(true)
                    }

                    HStack(spacing: 8) {
                        Text(RunHeadline.title(for: report))
                            .fontWeight(.semibold)
                        Text("·")
                            .foregroundStyle(.white.opacity(0.5))
                        if let extra = RunHeadline.detail(for: report) {
                            Text(extra)
                                .foregroundStyle(.white.opacity(0.86))
                                .monospacedDigit()
                        } else {
                            RunCounts(report: report)
                        }
                        Spacer(minLength: 0)
                    }
                    .font(.callout)
                    .padding(.top, 14)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(JournalButtonStyle())

            if hasRuns {
                EvergreenGlassGroup(spacing: 8) {
                    HStack(spacing: 8) {
                        HeroFilterChip(title: "All Runs", count: nil, isSelected: filter == .all) {
                            filter = .all
                        }
                        HeroFilterChip(title: "Needs Review", count: nil, isSelected: filter == .needsReview) {
                            filter = .needsReview
                        }
                    }
                }
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 24)
        .padding(.vertical, 20)
        .background {
            ZStack(alignment: .trailing) {
                EvergreenTheme.heroGradient
                GrowthRings()
                    .frame(maxWidth: 250)
                    .mask(LinearGradient(colors: [.clear, .white], startPoint: .leading, endPoint: .trailing))
            }
            .clipShape(RoundedRectangle(cornerRadius: EvergreenTheme.cardCornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: EvergreenTheme.cardCornerRadius, style: .continuous)
                    .strokeBorder(EvergreenTheme.heroSpecularRim, lineWidth: 1)
            )
        }
    }
}

/// A cropped woodcut of annual rings. Each contour shares the same irregular grain.
struct GrowthRings: View {
    var body: some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width * 0.94, y: size.height * 0.26)
            for ring in 1...19 {
                var path = Path()
                for step in 0..<120 {
                    let angle = Double(step) * .pi / 60
                    let grain = 1 + 0.065 * sin(3 * angle) + 0.035 * cos(5 * angle + Double(ring) * 0.09)
                    let radius = Double(ring) * 13 * grain
                    let point = CGPoint(x: center.x + cos(angle) * radius,
                                        y: center.y + sin(angle) * radius * 0.86)
                    if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
                path.closeSubpath()
                context.stroke(path, with: .color(.white.opacity(0.18)), lineWidth: ring.isMultiple(of: 4) ? 1.2 : 0.7)
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

private struct RunCounts: View {
    let report: RunReport

    var body: some View {
        let updated = report.results.count { $0.status == .updated || $0.status == .updatedAndRelaunched }
        if updated > 0 {
            Text("\(updated) updated")
        } else {
            Text("\(report.results.count) \(report.results.count == 1 ? "app" : "apps")")
        }
        if report.attentionCount > 0 {
            Label("\(report.attentionCount) to review", systemImage: "exclamationmark.circle")
        }
    }
}

private struct ArchiveRow: View {
    let run: StoredRun

    var body: some View {
        HStack(spacing: 14) {
            if let date = run.date {
                VStack(spacing: 0) {
                    Text(date.formatted(.dateTime.day()))
                        .font(.system(size: 22, design: .serif))
                    Text(date.formatted(.dateTime.weekday(.abbreviated)).uppercased())
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .frame(width: 40)
                .accessibilityLabel(date.formatted(date: .complete, time: .omitted))
            }

            if let report = run.report,
               let single = singleResult(in: report),
               !single.bundleID.isEmpty {
                BundleIconView(bundleID: single.bundleID, fallbackPath: single.path.isEmpty ? nil : single.path, size: 28)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(run.report.map(RunHeadline.title(for:)) ?? "Unreadable report")
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(run.date?.formatted(date: .omitted, time: .shortened) ?? run.url.lastPathComponent)
                    if let report = run.report, let detail = RunHeadline.detail(for: report) {
                        Text("·")
                        Text(detail)
                            .monospacedDigit()
                    } else if let report = run.report {
                        Text("·")
                        Text(report.apply ? "Applied run" : "Preview")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }

            Spacer(minLength: 8)

            if let report = run.report {
                HStack(spacing: 10) {
                    if report.attentionCount > 0 {
                        Label("\(report.attentionCount) to review", systemImage: "exclamationmark.circle.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(.orange.opacity(0.11), in: Capsule())
                    } else if let single = singleResult(in: report),
                              single.status == .updated || single.status == .updatedAndRelaunched {
                        Label("Updated", systemImage: "checkmark.circle.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(EvergreenTheme.accent)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(EvergreenTheme.accent.opacity(0.12), in: Capsule())
                    } else {
                        Text("\(report.results.count) \(report.results.count == 1 ? "app" : "apps")")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }

            Image(systemName: "chevron.forward")
                .font(.caption2.bold())
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .contentShape(Rectangle())
        .hoverRowHighlight()
        .accessibilityElement(children: .combine)
    }

    private func singleResult(in report: RunReport) -> RunResult? {
        let visible = report.results.filter { !$0.isProtected }
        return visible.count == 1 ? visible.first : nil
    }
}

private struct JournalButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.84 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private struct ReportDetail: View {
    let report: RunReport
    var initialFilter: RunResultReview.Filter = .all
    @State private var showProtected = false

    var body: some View {
        if report.isNeverRun {
            ContentUnavailableView("No Runs Yet", systemImage: "clock",
                                   description: Text("Reports appear here after the first update or scheduled run."))
        } else if let status = report.status, report.results.isEmpty {
            ContentUnavailableView("No Results", systemImage: "tray",
                                   description: Text("The engine reported status “\(status)”."))
        } else {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(report.startedDate.map { $0.formatted(date: .complete, time: .shortened) } ?? "Unknown date")
                        .font(.system(.title2, design: .serif))
                    Text([report.apply ? "Applied run" : "Preview", report.timezone]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack(alignment: .center) {
                        ResultsSummary(report: report)
                        Spacer(minLength: 12)
                        if report.results.contains(where: \.isProtected) {
                            Toggle("Show protected apps", isOn: $showProtected)
                                .toggleStyle(.checkbox)
                                .fixedSize()
                        }
                    }
                    .padding(.top, 2)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
                Divider()
                switch ReportResultsPresentation(report: report, showProtected: showProtected) {
                case .noAppResults:
                    ContentUnavailableView("No App Results", systemImage: "tray",
                                           description: Text("This report has no app results to display."))
                case .protectedOnly:
                    ContentUnavailableView("Only Protected Apps", systemImage: "checkmark.shield",
                                           description: Text("Show protected apps to see the full report."))
                case .table(let results):
                    ResultsTable(results: results, initialFilter: initialFilter)
                }
            }
        }
    }
}

enum ReportResultsPresentation: Equatable {
    case noAppResults
    case protectedOnly
    case table([RunResult])

    init(report: RunReport, showProtected: Bool) {
        if report.results.isEmpty, report.apply, report.status == nil, report.startedDate != nil {
            self = .noAppResults
        } else {
            let results = report.results.filter { showProtected || !$0.isProtected }
            self = results.isEmpty && !report.results.isEmpty ? .protectedOnly : .table(results)
        }
    }
}
