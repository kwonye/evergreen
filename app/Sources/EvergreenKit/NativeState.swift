import Darwin
import Foundation
import os

struct EngineFailure: LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }

    init(_ message: String) { self.message = message }
}

struct NativeState: Sendable {
    let directory: URL

    func status() throws -> Data {
        let url = directory.appendingPathComponent("latest.json")
        do {
            let data = try Data(contentsOf: url)
            let object = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
            return try Self.json(object)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return try Self.json(["status": "never_run"])
        }
    }

    func withLock<T>(_ action: () throws -> T) throws -> T {
        let fd = try acquireLock()
        defer { releaseLock(fd) }
        return try action()
    }

    func withAsyncLock<T>(_ action: () async throws -> T) async throws -> T {
        let fd = try acquireLock()
        defer { releaseLock(fd) }
        return try await action()
    }

    private func releaseLock(_ fd: Int32) {
        // A concurrent fork can hold a copy of the descriptor until exec.
        _ = flock(fd, LOCK_UN)
        close(fd)
    }

    /// Takes the run lock without waiting, for work that must not overlap a run. Nil while a run holds it.
    func holdLock() throws -> RunLockHold? {
        try lockIfFree().map(RunLockHold.init(descriptor:))
    }

    private func acquireLock() throws -> Int32 {
        guard let fd = try lockIfFree() else { throw EngineFailure("Another Evergreen run is active") }
        return fd
    }

    private func lockIfFree() throws -> Int32? {
        try createDirectory(directory)
        let fd = open(directory.appendingPathComponent("run.lock").path, O_CREAT | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.posixError() }
        do {
            guard fchmod(fd, 0o600) == 0 else { throw Self.posixError() }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                if errno == EWOULDBLOCK {
                    close(fd)
                    return nil
                }
                throw Self.posixError()
            }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    func due(at now: Date, config: EngineConfiguration) throws -> (isDue: Bool, localDate: String) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = config.timeZone
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .weekday], from: now)
        let date = String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
        let eligible: Bool
        switch config.cadence {
        case .daily: eligible = true
        case .weekdays: eligible = (2...6).contains(parts.weekday ?? 0)
        case .weekly: eligible = parts.weekday == config.weekday.rawValue
        }
        let minutes = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        guard eligible, minutes >= config.hour * 60 + config.minute else { return (false, date) }
        let previous: String?
        do {
            let data = try Data(contentsOf: directory.appendingPathComponent("schedule.json"))
            guard let state = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw EngineFailure("Schedule state must be a JSON object")
            }
            previous = state["last_date"] as? String
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            previous = nil
        }
        return (previous.map { date > $0 } ?? true, date)
    }

    func consume(date: String, startedAt: String) throws {
        try write(Self.json(["last_date": date, "started_at": startedAt, "status": "started"]),
                  to: directory.appendingPathComponent("schedule.json"))
    }

    func latestScheduleSlot(at now: Date, config: EngineConfiguration) throws -> Date? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = config.timeZone
        let today = calendar.startOfDay(for: now)
        for offset in 0...7 {
            guard let day = calendar.date(byAdding: .day, value: -offset, to: today),
                  let slot = calendar.date(bySettingHour: config.hour, minute: config.minute, second: 0,
                                           of: day, matchingPolicy: .nextTime, direction: .forward),
                  calendar.isDate(slot, inSameDayAs: day), slot <= now else { continue }
            let weekday = calendar.component(.weekday, from: day)
            guard config.cadence == .daily
                    || (config.cadence == .weekdays && (2...6).contains(weekday))
                    || (config.cadence == .weekly && config.weekday.rawValue == weekday) else { continue }
            return try due(at: slot, config: config).isDue ? slot : nil
        }
        return nil
    }

    /// The first scheduled time after `now`, whether or not a run has claimed its date yet.
    func nextScheduleSlot(after now: Date, config: EngineConfiguration) -> Date? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = config.timeZone
        let today = calendar.startOfDay(for: now)
        for offset in 0...8 {
            guard let day = calendar.date(byAdding: .day, value: offset, to: today),
                  let slot = calendar.date(bySettingHour: config.hour, minute: config.minute, second: 0,
                                           of: day, matchingPolicy: .nextTime, direction: .forward),
                  calendar.isDate(slot, inSameDayAs: day), slot > now else { continue }
            let weekday = calendar.component(.weekday, from: day)
            if config.cadence == .daily
                || (config.cadence == .weekdays && (2...6).contains(weekday))
                || (config.cadence == .weekly && config.weekday.rawValue == weekday) { return slot }
        }
        return nil
    }

    private var reminderURL: URL { directory.appendingPathComponent("schedule-reminder.json") }

    func scheduleReminder() throws -> ScheduleReminder? {
        do {
            return try JSONDecoder().decode(ScheduleReminder.self, from: Data(contentsOf: reminderURL))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    func saveScheduleReminder(_ reminder: ScheduleReminder) throws {
        try write(JSONEncoder().encode(reminder), to: reminderURL)
    }

    func save(_ report: Data, at date: Date = Date()) throws {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss"
        let sequence = String(format: "%020llu", DispatchTime.now().uptimeNanoseconds)
        let name = "\(formatter.string(from: date))-\(sequence)-\(getpid()).json"
        let runs = directory.appendingPathComponent("runs")
        try write(report, to: runs.appendingPathComponent(name))
        try write(report, to: directory.appendingPathComponent("latest.json"))
        let files = try FileManager.default.contentsOfDirectory(at: runs, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" && isFile($0.path) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for old in files.dropLast(30) { try FileManager.default.removeItem(at: old) }
    }

    static func json(_ value: Any) throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed])
        data.append(0x0a)
        return data
    }

    private func createDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    func write(_ data: Data, to url: URL) throws {
        try createDirectory(url.deletingLastPathComponent())
        // A private temporary file on the same volume keeps permissions and atomic replacement.
        var template = Array(url.deletingLastPathComponent().appendingPathComponent(".evergreen-XXXXXX").path.utf8CString)
        let fd = mkstemp(&template)
        guard fd >= 0 else { throw Self.posixError() }
        let path = String(decoding: template.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        defer { unlink(path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        guard rename(path, url.path) == 0 else { throw Self.posixError() }
    }

    static func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

/// Evergreen's run lock. While it's held, no scheduled, command-line or in-app run can start.
/// Exiting the process releases it too.
public final class RunLockHold: Sendable {
    private let descriptor: OSAllocatedUnfairLock<Int32?>

    init(descriptor: Int32) {
        self.descriptor = OSAllocatedUnfairLock(initialState: descriptor)
    }

    deinit { release() }

    public func release() {
        descriptor.withLock { descriptor in
            guard let open = descriptor else { return }
            _ = flock(open, LOCK_UN)
            close(open)
            descriptor = nil
        }
    }
}
