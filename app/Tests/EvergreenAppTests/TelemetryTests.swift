import EvergreenKit
import Foundation
import Testing
@testable import EvergreenApp

/// Intercept every SDK request, including remote configuration. No network or real project.
private final class PostHogStub: URLProtocol, @unchecked Sendable {
    @MainActor static var uploads: [(URLRequest, Data)] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        if request.httpMethod == "POST" {
            var body = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    guard count > 0 else { break }
                    body.append(contentsOf: buffer.prefix(count))
                }
            }
            Task { @MainActor [request, body] in Self.uploads.append((request, body)) }
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"results":{}}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
struct TelemetryTests {
    private let token = "phc_test_" + UUID().uuidString
    private let host = "https://eu.i.posthog.com"

    private func client(_ info: [String: String], options: LaunchOptions = LaunchOptions(),
                        defaults: UserDefaults) -> TelemetryClient {
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [PostHogStub.self]
        return TelemetryClient(launchOptions: options, info: info, defaults: defaults, session: session)
    }

    @Test func unconfiguredAndSnapshotLaunchesStayDormant() throws {
        let defaults = try #require(UserDefaults(suiteName: token))
        defer { defaults.removePersistentDomain(forName: token) }
        defaults.set(false, forKey: "telemetryEnabled")
        #expect(!client([:], defaults: defaults).isConfigured)
        #expect(!client(["PostHogProjectToken": "phx_personal", "PostHogHost": host], defaults: defaults).isConfigured)
        #expect(!client(["PostHogProjectToken": token, "PostHogHost": "https://eu.posthog.com"], defaults: defaults).isConfigured)
        let info = ["PostHogProjectToken": token, "PostHogHost": host]
        let snapshot = LaunchOptions(arguments: ["Evergreen", "--snapshot", "/fixtures"])
        #expect(!client(info, options: snapshot, defaults: defaults).isConfigured)
        #expect(client(info, defaults: defaults).isConfigured)
        #expect(!client(info, defaults: defaults).isEnabled)
    }

    @Test func launchAndOptOutUseBundledProjectAndFilterProperties() async throws {
        let defaults = try #require(UserDefaults(suiteName: token))
        // The SDK persists a queue and anonymous ID per project even with an ephemeral URLSession.
        let storage = URL.applicationSupportDirectory
            .appending(path: Bundle.main.bundleIdentifier ?? "com.posthog.unknown")
            .appending(path: token)
        defer {
            defaults.removePersistentDomain(forName: token)
            try? FileManager.default.removeItem(at: storage)
        }
        PostHogStub.uploads = []
        let info = ["PostHogProjectToken": token, "PostHogHost": host]
        let telemetry = client(info, defaults: defaults)
        #expect(telemetry.isEnabled)
        let launch = try await upload(at: 0)
        #expect(launch.map { $0["event"] as? String } == ["app_launched"])

        telemetry.isEnabled = false
        telemetry.capture(.setupCompleted)
        #expect(!client(info, defaults: defaults).isEnabled)
        telemetry.isEnabled = true
        telemetry.capture(.paneViewed, ["pane": "packages", "path": "/private/fixture.app"])
        let resumed = try await upload(at: 1, flushing: telemetry)
        #expect(resumed.map { $0["event"] as? String } == ["pane_viewed"])
        let props = try #require(resumed.first?["properties"] as? [String: Any])
        #expect(props["pane"] as? String == "packages")
        #expect(props["$geoip_disable"] as? Bool == true)
        #expect(props["path"] == nil)
        #expect(props["$device_model"] == nil)
        #expect(props["$app_namespace"] == nil)
        let options = try #require(resumed.first?["options"] as? [String: Any])
        #expect(options["process_person_profile"] as? Bool == false)
    }

    private func upload(at index: Int, flushing client: TelemetryClient? = nil) async throws -> [[String: Any]] {
        for _ in 0..<100 {
            if PostHogStub.uploads.count > index { break }
            // The SDK skips flushes while handling the previous response. Simulate the next
            // timer tick for the resumed event without capturing it again.
            client?.flush()
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(PostHogStub.uploads.count > index)
        let (request, data) = PostHogStub.uploads[index]
        #expect(request.url?.host == "eu.i.posthog.com")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + token)
        var body = data
        if request.value(forHTTPHeaderField: "Content-Encoding") == "gzip" {
            // PostHog uses a fixed 10-byte gzip header and an 8-byte trailer around DEFLATE.
            try #require(body.count > 18)
            body = try (body.dropFirst(10).dropLast(8) as NSData).decompressed(using: .zlib) as Data
        }
        let payload = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        return try #require(payload["batch"] as? [[String: Any]])
    }

    @Test func bucketsAvoidExactInventoryCounts() {
        #expect([0, 1, 2, 5, 6, 20, 21, 100].map { TelemetryClient.bucket($0) }
            == ["0", "1", "2-5", "2-5", "6-20", "6-20", "21+", "21+"])
    }
}
