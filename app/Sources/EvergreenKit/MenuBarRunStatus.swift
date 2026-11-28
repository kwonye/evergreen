import Foundation

/// Presentation-only summary of current activity and the latest applied update report.
public struct MenuBarRunStatus: Sendable {
    public let reviewReport: RunReport?
    public let message: String
    public let reviewMessage: String?

    public init(isInstalling: Bool, isChecking: Bool, isRunningSchedule: Bool,
                missedUpdateCount: Int?, latestReport: RunReport?, isReady: Bool) {
        let applied = latestReport.flatMap { report in
            report.apply && report.status == nil && report.startedDate != nil ? report : nil
        }
        switch applied?.attentionCount ?? 0 {
        case 0: reviewMessage = nil
        case 1: reviewMessage = "1 result needs review"
        case let count: reviewMessage = "\(count) results need review"
        }

        reviewReport = reviewMessage == nil ? nil : applied

        if isInstalling {
            message = "Installing update…"
        } else if isChecking {
            message = "Checking for updates…"
        } else if isRunningSchedule {
            message = "Running scheduled updates…"
        } else if let missedUpdateCount {
            message = "Scheduled update missed · \(missedUpdateCount) ready"
        } else if let date = applied?.startedDate {
            let lastRun = "Last update run \(date.formatted(date: .abbreviated, time: .shortened))"
            message = reviewMessage.map { "\(lastRun) · \($0)" } ?? lastRun
        } else {
            message = isReady ? "Ready" : "Starting…"
        }
    }
}

public enum HistorySelection: Hashable {
    case latest
    case stored(URL)
    case review(RunReport)

    public static func reviewDestination(for requested: RunReport, latest: RunReport?) -> Self? {
        requested == latest ? .review(requested) : nil
    }
}
