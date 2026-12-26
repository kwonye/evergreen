import CryptoKit
import Foundation

public enum ConfigError: Error, LocalizedError, Equatable {
    case invalidJSON(String)
    case notAnObject
    case unexpectedType(key: String, expected: String)
    case invalidSettings([String])

    public var errorDescription: String? {
        switch self {
        case .invalidJSON(let detail):
            return "The configuration file is not valid JSON (\(detail)). Fix it by hand; Evergreen will not overwrite it."
        case .notAnObject:
            return "The configuration file must contain a JSON object. Evergreen will not overwrite it."
        case .unexpectedType(let key, let expected):
            return "Configuration key “\(key)” must be \(expected). Fix it by hand; Evergreen will not overwrite it."
        case .invalidSettings(let problems):
            return problems.joined(separator: "\n")
        }
    }
}

/// Where a whitelist entry lives in the configuration file.
public enum WhitelistSource: String, Sendable, Hashable {
    case whitelist
    /// Legacy `exclude` key, still honoured by the engine.
    case exclude
}

public struct WhitelistEntry: Sendable, Hashable, Identifiable {
    public let pattern: String
    public let source: WhitelistSource
    public var id: String { pattern }

    public init(pattern: String, source: WhitelistSource) {
        self.pattern = pattern
        self.source = source
    }
}

public enum ScheduleCadence: String, CaseIterable, Identifiable, Sendable {
    case daily, weekdays, weekly
    public var id: Self { self }

    public var title: String {
        switch self {
        case .daily: "Every day"
        case .weekdays: "Weekdays"
        case .weekly: "Once a week"
        }
    }
}

public enum ScheduleScope: String, CaseIterable, Identifiable, Sendable, Codable {
    /// `brew` is kept in configuration files; it covers every package manager Evergreen supports.
    case apps, brew, both
    public var id: Self { self }

    public var title: String {
        switch self {
        case .apps: "Apps"
        case .brew: "Packages"
        case .both: "Apps and Packages"
        }
    }
}

/// Gregorian weekday numbers as returned by Calendar.
public enum ScheduleWeekday: Int, CaseIterable, Identifiable, Sendable {
    case monday = 2, tuesday, wednesday, thursday, friday, saturday, sunday = 1
    public var id: Self { self }
    public var title: String { Calendar.current.weekdaySymbols[rawValue - 1] }
}

/// The subset of engine settings the Settings window edits.
public struct EngineSettings: Sendable, Equatable {
    public static let defaultTimezone = "America/Los_Angeles"

    public var hour: Int = 8
    public var minute = 0
    public var cadence: ScheduleCadence = .daily
    public var weekday: ScheduleWeekday = .monday
    public var automaticRuns = false
    /// When a scheduled run is missed because the Mac was asleep, off or signed out, run it once you're back
    /// instead of only reminding you.
    public var catchUpMissedRuns = true
    public var scheduleScope: ScheduleScope = .apps
    public var timezone: String = EngineSettings.defaultTimezone
    public var quitTimeoutSeconds: Double = 60
    public var restartCurrent: Bool = true
    static let defaultRestartUnmanaged = false
    public var restartUnmanaged: Bool = Self.defaultRestartUnmanaged
    public var directAppStoreUpdates = false

    public init() {}

    /// Human readable problems; empty when valid.
    public func validationErrors() -> [String] {
        var problems: [String] = []
        if !(0...59).contains(minute) { problems.append("Minute must be an integer from 0 through 59.") }
        if !(0...23).contains(hour) { problems.append("Hour must be an integer from 0 through 23.") }
        if !(1...600).contains(quitTimeoutSeconds) { problems.append("Quit timeout must be between 1 and 600 seconds.") }
        if TimeZone(identifier: timezone) == nil { problems.append("“\(timezone)” is not a valid IANA time zone.") }
        return problems
    }
}

/// A parsed configuration document. The app preserves unrecognized settings when editing it.
public struct ConfigDocument: Sendable, Equatable {
    public var root: [String: JSONValue]

    public init(root: [String: JSONValue] = [:]) {
        self.root = root
    }

    public static func parse(_ data: Data) throws -> ConfigDocument {
        if data.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }) {
            return ConfigDocument()  // An empty file is treated like a missing one.
        }
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            throw ConfigError.invalidJSON((error as NSError).userInfo[NSDebugDescriptionErrorKey] as? String ?? error.localizedDescription)
        }
        guard case .object(let root) = try JSONValue(foundation: object) else { throw ConfigError.notAnObject }
        return ConfigDocument(root: root)
    }

    /// Pretty-printed, sorted keys, trailing newline (matches the engine's `write_json`).
    public func serialized() throws -> Data {
        var data = try JSONSerialization.data(
            withJSONObject: JSONValue.object(root).foundationValue,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        data.append(0x0A)
        return data
    }

    // Keep this metadata in the same atomic write as the protection changes. Its digest binds
    // it to the exact configuration, so changes made by other writers fall back to file mtime.
    private static let scheduleAnchorKey = "_evergreen_schedule_anchor"

    func scheduleChangedAt(fileModifiedAt: Date?) -> Date? {
        guard let fileModifiedAt,
              case .object(let anchor)? = root[Self.scheduleAnchorKey],
              let timestamp = anchor["timestamp"]?.numberValue,
              timestamp.isFinite, timestamp <= fileModifiedAt.timeIntervalSince1970,
              let digest = anchor["configuration"]?.stringValue,
              digest == protectionRevisionDigest() else { return fileModifiedAt }
        return Date(timeIntervalSince1970: timestamp)
    }

    fileprivate mutating func recordProtectionEdit(from previous: ConfigDocument, fileModifiedAt: Date?) {
        root.removeValue(forKey: Self.scheduleAnchorKey)
        guard let settings = try? previous.settings(), settings.automaticRuns, settings.catchUpMissedRuns,
              let date = previous.scheduleChangedAt(fileModifiedAt: fileModifiedAt) else { return }

        // Adding protection can only narrow an already authorized automatic run. Changing any
        // other setting, or removing even one protection, must never bring a missed run back.
        let ignoredKeys: Set<String> = ["whitelist", "exclude", Self.scheduleAnchorKey]
        guard root.filter({ !ignoredKeys.contains($0.key) }) == previous.root.filter({ !ignoredKeys.contains($0.key) }),
              let before = try? previous.whitelistEntries().map(\.pattern),
              let after = try? whitelistEntries().map(\.pattern),
              Set(before).isStrictSubset(of: Set(after)),
              let digest = protectionRevisionDigest() else { return }
        root[Self.scheduleAnchorKey] = .object([
            "timestamp": .double(date.timeIntervalSince1970),
            "configuration": .string(digest),
        ])
    }

    private func protectionRevisionDigest() -> String? {
        var document = self
        document.root.removeValue(forKey: Self.scheduleAnchorKey)
        guard let data = try? document.serialized() else { return nil }
        return SHA256.hash(data: data).description
    }

    // MARK: Whitelist

    func stringList(_ key: String) throws -> [String] {
        guard let value = root[key] else { return [] }
        guard case .array(let items) = value else {
            throw ConfigError.unexpectedType(key: key, expected: "an array of strings")
        }
        return try items.map {
            guard let string = $0.stringValue else {
                throw ConfigError.unexpectedType(key: key, expected: "an array of strings")
            }
            return string
        }
    }

    /// `whitelist` entries followed by legacy `exclude` entries, de-duplicated.
    public func whitelistEntries() throws -> [WhitelistEntry] {
        var seen = Set<String>()
        var entries: [WhitelistEntry] = []
        for pattern in try stringList("whitelist") where seen.insert(pattern).inserted {
            entries.append(WhitelistEntry(pattern: pattern, source: .whitelist))
        }
        for pattern in try stringList("exclude") where seen.insert(pattern).inserted {
            entries.append(WhitelistEntry(pattern: pattern, source: .exclude))
        }
        return entries
    }

    /// Adds to `whitelist`. Returns false if the pattern is already present under either key.
    @discardableResult
    public mutating func addWhitelistPattern(_ pattern: String) throws -> Bool {
        let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = Whitelist.validationError(for: trimmed) { throw ConfigError.invalidSettings([problem]) }
        var whitelist = try stringList("whitelist")
        let exclude = try stringList("exclude")
        guard !whitelist.contains(trimmed), !exclude.contains(trimmed) else { return false }
        whitelist.append(trimmed)
        root["whitelist"] = .array(whitelist.map(JSONValue.string))
        return true
    }

    /// Re-inserts an entry under the key it came from (used to undo a removal).
    public mutating func restoreWhitelistEntry(_ entry: WhitelistEntry) throws {
        let key = entry.source.rawValue
        var list = try stringList(key)
        let all = try whitelistEntries().map(\.pattern)
        guard !all.contains(entry.pattern) else { return }
        list.append(entry.pattern)
        root[key] = .array(list.map(JSONValue.string))
    }

    /// Removes the pattern from `whitelist` and from legacy `exclude`.
    public mutating func removeWhitelistPattern(_ pattern: String) throws {
        for key in ["whitelist", "exclude"] where root[key] != nil {
            let remaining = try stringList(key).filter { $0 != pattern }
            root[key] = .array(remaining.map(JSONValue.string))
        }
    }

    // MARK: Settings

    public func settings() throws -> EngineSettings {
        var settings = EngineSettings()
        if let value = root["hour"] {
            guard let hour = value.intValue else { throw ConfigError.unexpectedType(key: "hour", expected: "an integer") }
            settings.hour = hour
        }
        if let value = root["minute"] {
            guard let minute = value.intValue else { throw ConfigError.unexpectedType(key: "minute", expected: "an integer") }
            settings.minute = minute
        }
        if let value = root["schedule_cadence"] {
            guard let value = value.stringValue, let cadence = ScheduleCadence(rawValue: value) else {
                throw ConfigError.unexpectedType(key: "schedule_cadence", expected: "daily, weekdays, or weekly")
            }
            settings.cadence = cadence
        }
        if let value = root["schedule_scope"] {
            guard let value = value.stringValue,
                  let scope = value == "packages" ? .brew : ScheduleScope(rawValue: value) else {
                throw ConfigError.unexpectedType(key: "schedule_scope", expected: "apps, packages, or both")
            }
            settings.scheduleScope = scope
        }
        if let value = root["schedule_weekday"] {
            guard let value = value.intValue, let weekday = ScheduleWeekday(rawValue: value) else {
                throw ConfigError.unexpectedType(key: "schedule_weekday", expected: "an integer from 1 through 7")
            }
            settings.weekday = weekday
        }
        if let value = root["timezone"] {
            guard let zone = value.stringValue else { throw ConfigError.unexpectedType(key: "timezone", expected: "a string") }
            settings.timezone = zone
        }
        if let value = root["quit_timeout_seconds"] {
            guard let timeout = value.numberValue else { throw ConfigError.unexpectedType(key: "quit_timeout_seconds", expected: "a number") }
            settings.quitTimeoutSeconds = timeout
        }
        for (key, path) in [("restart_current", \EngineSettings.restartCurrent),
                            ("restart_unmanaged", \EngineSettings.restartUnmanaged),
                            ("direct_app_store_updates", \EngineSettings.directAppStoreUpdates),
                            ("automatic_runs", \EngineSettings.automaticRuns),
                            ("catch_up_missed_runs", \EngineSettings.catchUpMissedRuns)] {
            if let value = root[key] {
                guard let flag = value.boolValue else { throw ConfigError.unexpectedType(key: key, expected: "true or false") }
                settings[keyPath: path] = flag
            }
        }
        return settings
    }

    /// Suggestions presented for confirmation on first setup. Explicit configuration takes precedence.
    public func onboardingSettings(hasPackageManagers: Bool, timezone: TimeZone = .current) throws -> EngineSettings {
        var draft = try settings()
        if root["restart_current"] == nil { draft.restartCurrent = false }
        if root["direct_app_store_updates"] == nil { draft.directAppStoreUpdates = true }
        if root["automatic_runs"] == nil { draft.automaticRuns = true }
        if root["schedule_scope"] == nil { draft.scheduleScope = hasPackageManagers ? .both : .apps }
        if root["timezone"] == nil { draft.timezone = timezone.identifier }
        return draft
    }

    /// Writes only the settings whose value differs from `original`, so untouched defaults are not
    /// materialised into the file.
    public mutating func applySettings(_ settings: EngineSettings, original: EngineSettings) throws {
        let problems = settings.validationErrors()
        guard problems.isEmpty else { throw ConfigError.invalidSettings(problems) }
        if settings.hour != original.hour { root["hour"] = .int(settings.hour) }
        if settings.minute != original.minute { root["minute"] = .int(settings.minute) }
        if settings.cadence != original.cadence { root["schedule_cadence"] = .string(settings.cadence.rawValue) }
        if settings.weekday != original.weekday { root["schedule_weekday"] = .int(settings.weekday.rawValue) }
        if settings.automaticRuns != original.automaticRuns { root["automatic_runs"] = .bool(settings.automaticRuns) }
        if settings.catchUpMissedRuns != original.catchUpMissedRuns {
            root["catch_up_missed_runs"] = .bool(settings.catchUpMissedRuns)
        }
        if settings.scheduleScope != original.scheduleScope { root["schedule_scope"] = .string(settings.scheduleScope.rawValue) }
        if settings.timezone != original.timezone { root["timezone"] = .string(settings.timezone) }
        if settings.quitTimeoutSeconds != original.quitTimeoutSeconds {
            let value = settings.quitTimeoutSeconds
            root["quit_timeout_seconds"] = value.rounded() == value ? .int(Int(value)) : .double(value)
        }
        if settings.restartCurrent != original.restartCurrent { root["restart_current"] = .bool(settings.restartCurrent) }
        if settings.restartUnmanaged != original.restartUnmanaged { root["restart_unmanaged"] = .bool(settings.restartUnmanaged) }
        if settings.directAppStoreUpdates != original.directAppStoreUpdates {
            root["direct_app_store_updates"] = .bool(settings.directAppStoreUpdates)
        }
    }
}

/// Preserving read/modify/write access to the engine configuration file.
public struct ConfigStore: Sendable {
    public static var defaultURL: URL {
        let files = FileManager.default
        let home = files.homeDirectoryForCurrentUser
        if AppInfo.isDevelopmentBuild {
            return home.appendingPathComponent(".config/evergreen-dev/config.json")
        }
        let current = home.appendingPathComponent(".config/evergreen/config.json")
        let legacy = home.appendingPathComponent(".config/daybreak/config.json")
        return !files.fileExists(atPath: current.path) && files.fileExists(atPath: legacy.path) ? legacy : current
    }

    public let url: URL

    public init(url: URL = ConfigStore.defaultURL) {
        self.url = url
    }

    public var exists: Bool { FileManager.default.fileExists(atPath: url.path) }

    var modificationDate: Date? {
        try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    /// Missing file → empty document. Unparseable file → throws (and is never overwritten).
    public func load() throws -> ConfigDocument {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return ConfigDocument()
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            return ConfigDocument()
        }
        return try ConfigDocument.parse(data)
    }

    /// Atomic write. Symlinks (e.g. dotfile managers) are resolved so the link target is updated.
    public func save(_ document: ConfigDocument) throws {
        let target = url.resolvingSymlinksInPath()
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try document.serialized().write(to: target, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
    }

    /// Re-reads the file from disk, applies `change`, and writes it back. If the file fails to
    /// parse, nothing is written and the parse error is thrown.
    @discardableResult
    public func update(_ change: (inout ConfigDocument) throws -> Void) throws -> ConfigDocument {
        var document = try load()
        let before = document
        let fileModifiedAt = modificationDate
        try change(&document)
        if document != before {
            document.recordProtectionEdit(from: before, fileModifiedAt: fileModifiedAt)
            try save(document)
        }
        return document
    }
}
