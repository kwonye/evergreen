import EvergreenStoreBridge
import Foundation
import Testing
@testable import EvergreenKit

struct NativeStoreTests {
    @Test func directInstallsRequireOptIn() throws {
        let original = try ConfigDocument.parse(Data(#"{"exclude":["com.example.app"]}"#.utf8))
        var document = original
        let defaults = try original.settings()
        #expect(!defaults.directAppStoreUpdates)
        #expect(try !EngineConfiguration(url: nil).directAppStoreUpdates)
        var settings = defaults
        settings.directAppStoreUpdates = true
        try document.applySettings(settings, original: defaults)
        #expect(try document.settings().directAppStoreUpdates)
        #expect(document.root["exclude"] == original.root["exclude"])
        #expect(document.root["direct_app_store_updates"] == .bool(true))
    }

    @Test func directStoreUpdateRequiresTheReviewedListingAndExactVersion() throws {
        var reviewed = UpdateItem(name: "Canvas", bundleID: "test.canvas", path: "/fixtures/Canvas.app",
                                  installedVersion: "1", isRunning: true, isMacAppStoreApp: true,
                                  status: .available, action: .install, offeredVersion: "2.0")
        reviewed.sourceID = "42"
        let matching = UpdateCatalog.StoreResult.available(id: "42", version: "2.0", direct: true)
        #expect(try UpdateCatalog.confirmedStoreID(for: reviewed, liveID: "42", fresh: matching) == 42)
        let rejected: [UpdateCatalog.StoreResult?] = [
            nil, .current, .available(id: "42", version: "2.0", direct: false),
            .available(id: "43", version: "2.0", direct: true), .available(id: "42", version: "3.0", direct: true),
            .available(id: "42", version: "2.0.0", direct: true), .available(id: "42", version: "", direct: true),
        ]
        for offer in rejected {
            #expect(throws: EngineFailure.self) { try UpdateCatalog.confirmedStoreID(for: reviewed, liveID: "42", fresh: offer) }
        }
        #expect(throws: EngineFailure.self) { try UpdateCatalog.confirmedStoreID(for: reviewed, liveID: "43", fresh: matching) }
        reviewed.sourceID = nil
        #expect(throws: EngineFailure.self) { try UpdateCatalog.confirmedStoreID(for: reviewed, liveID: "42", fresh: matching) }
        #expect(StoreBundleInstaller.matchesReview("2.0", reviewedVersion: "2.0"))
        #expect(!StoreBundleInstaller.matchesReview("3.0", reviewedVersion: "2.0"))
        #expect(!StoreBundleInstaller.matchesReview("", reviewedVersion: ""))
        #expect(!StoreBundleInstaller.matchesReview(" ", reviewedVersion: " "))
    }

    @Test func installerRejectsTheSameVersionOrDowngrades() {
        #expect(StoreBundleInstaller.versionIncreases(oldVersion: "1.9", oldBuild: "20", newVersion: "1.10", newBuild: "1"))
        #expect(StoreBundleInstaller.versionIncreases(oldVersion: "2.0", oldBuild: "20", newVersion: "2.0.0", newBuild: "21"))
        #expect(!StoreBundleInstaller.versionIncreases(oldVersion: "2.0", oldBuild: "20", newVersion: "2.0.0", newBuild: "20"))
        #expect(!StoreBundleInstaller.versionIncreases(oldVersion: "2.0", oldBuild: "20", newVersion: "1.10", newBuild: "999"))
        #expect(!StoreBundleInstaller.versionIncreases(oldVersion: "2.0", oldBuild: "20", newVersion: "other", newBuild: "999"))
        #expect(!StoreBundleInstaller.supportedDestination("/tmp/App.app"))
    }

    @Test func receiptParsingRejectsTrailingAndTruncatedData() throws {
        // SET { SEQUENCE { field 2, field version 1, OCTET STRING { UTF8String "app" } } }
        let data = Data([0x31, 0x0f, 0x30, 0x0d, 0x02, 0x01, 0x02, 0x02,
                         0x01, 0x01, 0x04, 0x05, 0x0c, 0x03, 0x61, 0x70, 0x70])
        #expect(try StoreReceipt.fields(data) == [2: "app"])
        #expect(throws: EngineFailure.self) { try StoreReceipt.fields(data.dropLast()) }
        #expect(throws: EngineFailure.self) { try StoreReceipt.fields(data + Data([0])) }
        #expect(throws: EngineFailure.self) { try StoreReceipt(verified: data) }
    }

    @Test func findsOnlyOneTopLevelAppInExpandedStoreComponents() throws {
        let files = FileManager.default
        let root = temporaryURL()
        defer { try? files.removeItem(at: root) }
        let payload = root.appendingPathComponent("expanded")
        let id = "org.example.fixture"

        func makeApp(_ url: URL, bundleID: String) throws {
            let contents = url.appendingPathComponent("Contents")
            try files.createDirectory(at: contents, withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": bundleID], format: .xml, options: 0)
                .write(to: contents.appendingPathComponent("Info.plist"))
        }

        let apps = payload.appendingPathComponent("component.pkg/Payload/Applications")
        let app = apps.appendingPathComponent("Fixture.app")
        try makeApp(apps.appendingPathComponent("Other.app"), bundleID: "org.example.other")
        try makeApp(apps.appendingPathComponent("Other.app/Contents/Helpers/Helper.app"), bundleID: id)
        try makeApp(apps.appendingPathComponent("Resources.bundle/Helper.app"), bundleID: id)
        let outside = root.appendingPathComponent("Outside.app")
        try makeApp(outside, bundleID: id)
        try files.createSymbolicLink(at: apps.appendingPathComponent("Link.app"), withDestinationURL: outside)
        #expect(try NativeStoreUpdate.packagedApp(in: payload, bundleID: id) == nil)

        try makeApp(app, bundleID: id)
        let expected = try #require(canonicalPath(app.path))
        #expect(try NativeStoreUpdate.packagedApp(in: payload, bundleID: id) == expected)
        let second = payload.appendingPathComponent("second.pkg/Payload/Fixture.app")
        try makeApp(second, bundleID: id)
        #expect(try NativeStoreUpdate.packagedApp(in: payload, bundleID: id) == nil)

        try files.removeItem(at: second)
        let flat = payload.appendingPathComponent("Fixture.app")
        try files.moveItem(at: app, to: flat)
        let flatPath = try #require(canonicalPath(flat.path))
        #expect(try NativeStoreUpdate.packagedApp(in: payload, bundleID: id) == flatPath)
    }

    @Test func nativeStorePreflightReadsAnInstalledApp() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["DAYBREAK_STORE_TEST_APP"] else { return }
        let metadata = try BundleMetadata.read(path, observed: [], fingerprintExecutable: false)
        let id = try #require(try BundleMetadata.info(path)["CFBundleIdentifier"] as? String)
        let receipt = try StoreReceipt(verified: Data(contentsOf: URL(fileURLWithPath: path + "/Contents/_MASReceipt/receipt")))
        #expect(receipt.bundleID == id)
        #expect(receipt.version == metadata.version)
        #expect(StoreBundleInstaller.isStoreSigned(path, bundleID: id))
        #expect(DBStoreIsAvailable())
    }
}
