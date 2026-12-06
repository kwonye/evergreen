import AppKit
import Darwin
import EvergreenKit

@MainActor
enum AppInstance {
    static func run(_ launch: () -> Void) {
        let bundleID = AppInfo.bundleIdentifier
        let directory = URL.applicationSupportDirectory.appending(path: bundleID, directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            // Keep the same lock file across launches and across copies of the app.
            let fd = open(directory.appending(path: "app.lock").path,
                          O_CREAT | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { close(fd) }
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                launch()
            } else if errno == EWOULDBLOCK {
                NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                    .first { $0.processIdentifier != getpid() && !$0.isTerminated && $0.activationPolicy != .prohibited }?
                    .activate()
            } else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            NSLog("Evergreen could not acquire its application lock: %@", error.localizedDescription)
            exit(EXIT_FAILURE)
        }
    }
}
