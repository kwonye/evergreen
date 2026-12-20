import EvergreenKit
import Foundation
import Observation
import PostHog

/// The GUI owns analytics. The CLI and standalone schedule agent never create this client.
@MainActor
@Observable
final class TelemetryClient {
    enum Event: String, Sendable {
        case launched = "app_launched"
        case paneViewed = "pane_viewed"
        case setupCompleted = "setup_completed"
        case checkFinished = "update_check_finished"
        case installFinished = "update_install_finished"
        case scheduleFinished = "scheduled_run_finished"
    }

    private let defaults: UserDefaults
    private let config: PostHogConfig?
    @ObservationIgnored private var sdk: PostHogSDK?
    private static let preference = "telemetryEnabled"

    var isConfigured: Bool { config != nil }
    var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            defaults.set(isEnabled, forKey: Self.preference)
            if isEnabled {
                activate()
            } else {
                sdk?.optOut()
            }
        }
    }

    init(launchOptions: LaunchOptions, info: [String: Any]? = Bundle.main.infoDictionary,
         defaults: UserDefaults = .standard, session: URLSessionConfiguration? = nil) {
        self.defaults = defaults
        isEnabled = defaults.object(forKey: Self.preference) as? Bool ?? true
        guard launchOptions.snapshotDirectory == nil,
              let token = info?["PostHogProjectToken"] as? String,
              token.hasPrefix("phc_"), token.count >= 8,
              token.dropFirst(4).allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }),
              let host = info?["PostHogHost"] as? String,
              ["https://us.i.posthog.com", "https://eu.i.posthog.com"].contains(host) else {
            config = nil
            return
        }

        let config = PostHogConfig(projectToken: token, host: host)
        config.urlSessionConfiguration = session
        config.personProfiles = .never
        config.setDefaultPersonProperties = false
        config.disableGeoIp = true
        config.captureApplicationLifecycleEvents = false
        config.captureScreenViews = false
        config.enableSwizzling = false
        config.capturePushNotificationOpened = false
        config.capturePushNotificationSubscriptions = false
        config.preloadFeatureFlags = false
        config.sendFeatureFlagEvent = false
        // Strip automatic device, locale, network and screen metadata before queueing.
        let allowed: Set<String> = [
            "$app_version", "$lib", "$lib_version", "$geoip_disable", "$process_person_profile",
            "build_variant", "pane", "outcome", "available", "batch", "count",
        ]
        config.setBeforeSend { event in
            guard Event(rawValue: event.event) != nil else { return nil }
            event.properties = event.properties.filter { allowed.contains($0.key) }
            return event
        }
        self.config = config
        if isEnabled {
            activate()
            capture(.launched)
            flush()
        }
    }

    private func activate() {
        guard let config else { return }
        if sdk == nil { sdk = PostHogSDK.with(config) }
        // Settings is authoritative even if a previous launch saved an SDK opt-out.
        if sdk?.isOptOut() == true { sdk?.optIn() }
    }

    func capture(_ event: Event, _ properties: [String: Any] = [:]) {
        guard isEnabled, let sdk else { return }
        var properties = properties
        properties["build_variant"] = AppInfo.isDevelopmentBuild ? "dev" : "release"
        sdk.capture(event.rawValue, properties: properties)
    }

    func flush() {
        if isEnabled { sdk?.flush() }
    }

    static func bucket(_ count: Int) -> String {
        switch count {
        case ..<1: "0"
        case 1: "1"
        case 2...5: "2-5"
        case 6...20: "6-20"
        default: "21+"
        }
    }
}
