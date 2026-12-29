import CryptoKit
import Foundation
import os

/// One operation's diagnostics. No references to inventory rows, reports or error strings escape.
public final class UpdateProblems: Sendable {
    public struct Problem: Hashable, Sendable {
        public enum Reason: String, Sendable {
            case listing, check, missing, manual, install, verify, uncertain
        }

        public let reason: Reason
        public let route: String
        public let target: String?

        fileprivate init(_ reason: Reason, route: String, id: String? = nil) {
            self.reason = reason
            self.route = route
            // A public catalog can match this code. It is not a secret or a user identifier.
            target = id.flatMap { id in
                guard !id.isEmpty, id.utf8.count <= 512 else { return nil }
                let input = "evergreen:v1:" + id.lowercased()
                return SHA256.hash(data: Data(input.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
            }
        }
    }

    private let storage = OSAllocatedUnfairLock(initialState: Set<Problem>())
    public init() {}
    public var entries: Set<Problem> { storage.withLock { $0 } }

    private func record(_ problem: Problem) {
        storage.withLock { _ = $0.insert(problem) }
    }

    func listingFailed(_ manager: PackageManagerID) {
        record(Problem(.listing, route: manager.rawValue))
    }

    private func record(_ reason: Problem.Reason, for item: UpdateItem) {
        guard item.package != nil || item.bundleID != nil else { return } // macOS
        let route = item.package?.manager.rawValue ?? item.updater?.rawValue ?? (item.isMacAppStoreApp ? "app-store" : "app")
        record(Problem(reason, route: route, id: item.bundleID ?? item.package?.id))
    }

    public func checked(_ item: UpdateItem) {
        switch item.status {
        case .failed:
            if let package = item.package, item.action == nil {
                // A single outdated-list failure affects every row for this manager.
                record(Problem(.check, route: package.manager.rawValue))
            } else {
                record(.check, for: item)
            }
        case .inconclusive, .checkInApp:
            record(.missing, for: item)
        case .openUpdater:
            if item.action != .install { record(.missing, for: item) }
        case .available, .newerRelease:
            if item.action != .install && item.action != .enableStoreUpdates { record(.manual, for: item) }
        case .readyToCheck, .current, .managedElsewhere, .excluded: break
        }
    }

    public func installed(_ item: UpdateItem) {
        if item.status == .inconclusive { record(.verify, for: item) }
        else { checked(item) }
    }

    public func installFailed(_ item: UpdateItem, error: Error) {
        guard !(error is CancellationError), (error as? EngineFailure) != .runActive else { return }
        if let failure = error as? UpdateInstallFailure {
            if let reason = failure.problem { record(reason, for: item) }
        } else if let reason = (error as? EngineFailure)?.problem {
            record(reason, for: item)
        } else {
            record(error is UpdaterTimeout ? .uncertain : .install, for: item)
        }
    }

    func scheduled(_ result: AppOutcome) {
        guard let reason = result.problem else { return }
        if result.path.isEmpty {
            let manager = result.backend == "homebrew" ? .homebrew : PackageManagerID(rawValue: result.backend)
            guard let manager else { return } // No individual app or package was identified.
            if result.bundleID == result.backend {
                record(Problem(.check, route: manager.rawValue))
            } else {
                record(Problem(reason, route: manager.rawValue, id: result.bundleID))
            }
        } else {
            let backend = result.diagnosticBackend ?? UpdateBackend.Kind(rawValue: result.backend)
            let route = backend == .homebrew ? PackageManagerID.homebrew.rawValue : backend?.rawValue ?? "app"
            record(Problem(reason, route: route, id: result.bundleID))
        }
    }
}

extension AppOutcome {
    var problem: UpdateProblems.Problem.Reason? {
        guard !wasCancelled else { return nil }
        switch status {
        case .unsupported: return needsApp || path.isEmpty ? .manual : .missing
        case .restartOnlyUnverified: return .missing
        case .uncertain: return .uncertain
        case .unchanged: return .verify
        case .checkedAndRelaunched: return attemptedUpdate && updateOutcome != "no_update" ? .verify : nil
        case .deferred:
            if needsApp { return .manual }
            return verification.isEmpty ? nil : .verify
        case .failed:
            switch phase {
            case .preparing: return .check
            case .installing: return .install
            case .verifying, .reopening: return .verify
            }
        default: return nil
        }
    }
}
