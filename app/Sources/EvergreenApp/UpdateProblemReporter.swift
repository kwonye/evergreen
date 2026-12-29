import EvergreenKit
import Foundation

/// A separate, stateless PostHog batch. In particular, the background agent can finish
/// sending before exit without starting a second SDK, sharing its queue or its device ID.
@MainActor
final class UpdateProblemReporter {
    static let preference = "telemetryEnabled"
    private static let generation = "updateReportingGeneration"

    struct Batch {
        let problems = UpdateProblems()
        fileprivate let generation: Int
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    let token: String
    let host: String
    private let defaults: UserDefaults
    private let session: URLSession
    private let version: String?

    init?(launchOptions: LaunchOptions, info: [String: Any]? = Bundle.main.infoDictionary,
          defaults: UserDefaults = .standard, session: URLSessionConfiguration? = nil) {
        guard launchOptions.snapshotDirectory == nil,
              let token = info?["PostHogProjectToken"] as? String,
              token.hasPrefix("phc_"), token.count >= 8,
              token.dropFirst(4).allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }),
              let host = info?["PostHogHost"] as? String,
              ["https://us.i.posthog.com", "https://eu.i.posthog.com"].contains(host) else { return nil }
        self.token = token
        self.host = host
        self.defaults = defaults
        version = info?["CFBundleShortVersionString"] as? String
        let configuration = session ?? .ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 5
        self.session = URLSession(configuration: configuration)
    }

    static func enabled(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: preference) == nil || defaults.bool(forKey: preference)
    }

    private var generation: Int { defaults.integer(forKey: Self.generation) }

    func begin() -> Batch? { Self.enabled(in: defaults) ? Batch(generation: generation) : nil }

    func cancel() {
        // Invalidate in-flight runs, even if sharing is enabled again before completion.
        defaults.set(generation &+ 1, forKey: Self.generation)
        session.getAllTasks { tasks in tasks.forEach { $0.cancel() } }
    }

    func submit(_ batch: Batch?) {
        guard let batch, !batch.problems.entries.isEmpty else { return }
        Task { await send(batch) }
    }

    func send(_ collection: Batch?) async {
        guard Self.enabled(in: defaults), let collection, collection.generation == generation,
              let url = URL(string: host + "/batch/") else { return }
        let entries = collection.problems.entries
        guard !entries.isEmpty else { return }
        let batch = entries.map { problem -> [String: Any] in
            var properties: [String: Any] = [
                "reason": problem.reason.rawValue, "route": problem.route,
                "$geoip_disable": true, "$process_person_profile": false,
            ]
            properties["target"] = problem.target
            properties["$app_version"] = version
            return ["event": "update_problem", "distinct_id": UUID().uuidString, "properties": properties]
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Evergreen", forHTTPHeaderField: "User-Agent")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["api_key": token, "batch": batch])
        // Reporting is best effort. Never retry an update, change the run result, or persist a backlog.
        _ = try? await session.data(for: request, delegate: NoRedirects())
    }
}
