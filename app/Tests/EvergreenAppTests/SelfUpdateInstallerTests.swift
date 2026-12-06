import Foundation
import Testing
@testable import EvergreenApp
@testable import EvergreenKit

@MainActor
struct SelfUpdateInstallerTests {
    private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("evergreen-self-update-\(UUID().uuidString)")
        lazy var client = EngineClient(configURL: directory.appendingPathComponent("config.json"), stateDirectory: directory)
        var applying = false
        var inUse = false
        var installs = 0
        var announced: [(String, Bool)] = []

        deinit { try? FileManager.default.removeItem(at: directory) }

        @MainActor
        func installer(retryDelay: Duration = .seconds(60)) -> SelfUpdateInstaller {
            SelfUpdateInstaller(isApplying: { [unowned self] in applying }, isInUse: { [unowned self] in inUse },
                                holdRunLock: { [unowned self] in client.holdRunLock() },
                                willInstall: { [unowned self] in announced.append(($0, $1)) },
                                retryDelay: retryDelay)
        }

        func install() { installs += 1 }
    }

    @Test func installsAtOnceWhenIdleAndHoldsTheRunLock() {
        let fixture = Fixture()
        let installer = fixture.installer()

        installer.ready(version: "1.3.0", install: fixture.install)

        #expect(fixture.installs == 1)
        #expect(fixture.announced.map(\.0) == ["1.3.0"])
        #expect(fixture.announced.map(\.1) == [true])
        #expect(installer.isInstalling)
        #expect(fixture.client.holdRunLock() == nil, "No run may start while Sparkle replaces the app")
        #expect(!installer.installIfQuiet(), "One attempt at a time")
        #expect(fixture.installs == 1)
    }

    @Test func waitsWhileInUseOrApplyingThenInstalls() {
        let fixture = Fixture()
        let installer = fixture.installer()
        fixture.inUse = true

        installer.ready(version: "1.3.0", install: fixture.install)
        #expect(fixture.installs == 0)
        #expect(installer.readyVersion == "1.3.0")

        fixture.inUse = false
        fixture.applying = true
        #expect(!installer.installIfQuiet())
        #expect(!installer.canInstallNow)

        fixture.applying = false
        #expect(installer.installIfQuiet())
        #expect(fixture.installs == 1)
    }

    @Test func waitsForARunInAnotherEvergreenProcess() throws {
        let fixture = Fixture()
        let installer = fixture.installer()
        let scheduledRun = try #require(fixture.client.holdRunLock())

        installer.ready(version: "1.3.0", install: fixture.install)
        #expect(fixture.installs == 0)
        #expect(!installer.installNow())

        scheduledRun.release()
        #expect(installer.installIfQuiet())
        #expect(fixture.installs == 1)
    }

    @Test func installNowWorksWhileInUseButNotDuringARun() {
        let fixture = Fixture()
        let installer = fixture.installer()
        fixture.inUse = true
        installer.ready(version: "1.3.0", install: fixture.install)

        fixture.applying = true
        #expect(!installer.installNow())
        fixture.applying = false
        #expect(installer.canInstallNow)
        #expect(installer.installNow())
        #expect(fixture.installs == 1)
        #expect(fixture.announced.map(\.1) == [false])
    }

    @Test func nothingToInstallUntilSparkleHasAnUpdate() {
        let fixture = Fixture()
        let installer = fixture.installer()
        #expect(!installer.installIfQuiet())
        #expect(!installer.installNow())
        #expect(!installer.canInstallNow)
        #expect(fixture.client.holdRunLock() != nil)
    }

    @Test func releasesTheRunLockAndRetriesWhenEvergreenStaysOpen() async throws {
        let fixture = Fixture()
        let installer = fixture.installer(retryDelay: .milliseconds(20))
        installer.ready(version: "1.3.0", install: fixture.install)
        #expect(fixture.installs == 1)

        for _ in 0..<100 where installer.isInstalling { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!installer.isInstalling)
        #expect(installer.installIfQuiet())
        #expect(fixture.installs == 2)
    }
}

@MainActor
struct EvergreenInUseTests {
    @Test func countsAsInUseAfterLaunchAndForAMinuteAfterSwitchingAway() {
        var options = LaunchOptions()
        options.snapshotDirectory = "/fixtures/snapshots"
        let app = AppModel(launchOptions: options)
        let launch = Date()

        #expect(app.isInUse(now: launch.addingTimeInterval(30), isActive: false), "Just opened")
        #expect(!app.isInUse(now: launch.addingTimeInterval(61), isActive: false))
        #expect(app.isInUse(now: launch.addingTimeInterval(120), isActive: true))
        #expect(app.isInUse(now: launch.addingTimeInterval(150), isActive: false), "Switched away 30 seconds ago")
        #expect(!app.isInUse(now: launch.addingTimeInterval(181), isActive: false))
    }
}

struct SelfUpdateRelaunchTests {
    private func defaults() -> UserDefaults {
        let name = "evergreen-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func keepsTheWindowClosedOnceForTheInstalledVersion() {
        let defaults = defaults()
        let now = Date()
        SelfUpdateRelaunch.record(version: "1.3.0", windowOpen: false, at: now, defaults: defaults)
        #expect(SelfUpdateRelaunch.keepsWindowClosed(version: "1.3.0", now: now.addingTimeInterval(5), defaults: defaults))
        #expect(!SelfUpdateRelaunch.keepsWindowClosed(version: "1.3.0", now: now.addingTimeInterval(6), defaults: defaults),
                "Used once")
    }

    @Test(arguments: [(true, "1.3.0", 5.0), (false, "1.2.9", 5.0), (false, "1.3.0", 601.0), (false, "1.3.0", -5.0)])
    func opensNormallyOtherwise(windowOpen: Bool, launchedVersion: String, secondsLater: TimeInterval) {
        let defaults = defaults()
        let now = Date()
        SelfUpdateRelaunch.record(version: "1.3.0", windowOpen: windowOpen, at: now, defaults: defaults)
        #expect(!SelfUpdateRelaunch.keepsWindowClosed(version: launchedVersion, now: now.addingTimeInterval(secondsLater),
                                                      defaults: defaults))
        #expect(defaults.dictionary(forKey: SelfUpdateRelaunch.key) == nil)
    }
}
