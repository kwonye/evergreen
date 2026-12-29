import Darwin
import Foundation

struct ProcessOutput: Sendable {
    let exitCode: Int32
    let stdout: Data
    let stderr: Data

    var stderrText: String { String(decoding: stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
}

struct UpdaterTimeout: LocalizedError {
    let command: String
    var errorDescription: String? { "\(command): timeout; completion is uncertain" }
}

struct UpdaterProcess: Sendable {
    private static let inherited = ProcessInfo.processInfo.environment
    private static let defaultPath = "/usr/bin:/bin:/usr/sbin:/sbin"
    typealias Runner = @Sendable ([String], TimeInterval) throws -> ProcessOutput
    var searchPath: String
    private let runner: Runner?
    private var environment = Self.inherited
    private var directory: URL?

    init(searchPath: String = Self.inherited["PATH"] ?? Self.defaultPath, run: Runner? = nil) {
        self.searchPath = searchPath
        runner = run
    }

    func run(_ argv: [String], _ timeout: TimeInterval) throws -> ProcessOutput {
        if let runner { return try runner(argv, timeout) }
        return try Self.execute(argv, timeout, environment: environment, directory: directory)
    }

    /// Never let a repository's local configuration select a toolchain, plugin or registry.
    func forGlobalTools() -> Self {
        var copy = self
        copy.directory = URL(fileURLWithPath: "/", isDirectory: true)
        copy.environment["PWD"] = "/"
        return copy
    }

    static func forGUI() -> UpdaterProcess {
        var process = UpdaterProcess(searchPath: guiSearchPath)
        process.environment["PATH"] = guiSearchPath
        return process
    }

    /// Apps opened from Finder get a minimal PATH. Package managers installed by nvm, Bun, Cargo and similar
    /// tools are on the PATH a login shell builds, so that comes first, then this process's PATH and the
    /// usual install locations in case the shell couldn't answer.
    private static let guiSearchPath: String = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let standard = ["/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin", "/opt/local/bin", "/usr/local/share/dotnet"]
            + [".bun/bin", ".cargo/bin", ".local/bin", "Library/pnpm", ".volta/bin", "go/bin", ".composer/vendor/bin",
               ".local/share/mise/shims", ".asdf/shims", ".dotnet", ".luarocks/bin"].map { home + "/" + $0 }
        let current = (inherited["PATH"] ?? defaultPath).components(separatedBy: ":")
        return searchPath(shell: loginShellPath(), inherited: current, standard: standard)
    }()

    static func searchPath(shell: [String], inherited: [String], standard: [String]) -> String {
        var seen = Set<String>()
        return (shell + inherited + standard).filter { $0.hasPrefix("/") && seen.insert($0).inserted }.joined(separator: ":")
    }

    /// The PATH the person's login shell sets up, read between markers so shell start-up output can't leak in.
    /// `EVERGREEN_RESOLVING_ENVIRONMENT` lets shell configuration skip slow or interactive steps.
    private static func loginShellPath(timeout: TimeInterval = 10) -> [String] {
        guard let entry = getpwuid(getuid()), let shellPointer = entry.pointee.pw_shell else { return [] }
        let shell = String(cString: shellPointer)
        guard shell.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: shell) else { return [] }
        let marker = "__EVERGREEN_PATH__"
        var environment = inherited
        environment["EVERGREEN_RESOLVING_ENVIRONMENT"] = "1"
        let command = "printf '%s%s%s' '\(marker)' \"$PATH\" '\(marker)'"
        guard let result = try? execute([shell, "-i", "-l", "-c", command], timeout, environment: environment) else { return [] }
        return pathComponents(between: marker, in: String(decoding: result.stdout, as: UTF8.self))
    }

    static func pathComponents(between marker: String, in output: String) -> [String] {
        let parts = output.components(separatedBy: marker)
        guard parts.count >= 3 else { return [] }
        return parts[parts.count - 2].components(separatedBy: ":").filter { $0.hasPrefix("/") }
    }

    func checked(_ argv: [String], _ timeout: TimeInterval) throws -> String {
        let result = try run(argv, timeout)
        guard result.exitCode == 0 else {
            throw EngineFailure("\(URL(fileURLWithPath: argv[0]).lastPathComponent) exited \(result.exitCode)")
        }
        return String(decoding: result.stdout, as: UTF8.self)
    }

    func executable(named name: String) -> String? {
        searchPath.components(separatedBy: ":").lazy
            .map { URL(fileURLWithPath: $0.isEmpty ? "." : $0).appendingPathComponent(name).path }
            .first { FileManager.default.isExecutableFile(atPath: $0) && isFile($0) }
    }

    private static func execute(_ argv: [String], _ timeout: TimeInterval, environment: [String: String], directory: URL? = nil) throws -> ProcessOutput {
        let executable = URL(fileURLWithPath: argv[0])
        let name = executable.lastPathComponent
        let storage = FileManager.default.temporaryDirectory.appendingPathComponent("evergreen-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: storage) }
        let stdout = storage.appendingPathComponent("out")
        let stderr = storage.appendingPathComponent("err")
        for url in [stdout, stderr] { try Data().write(to: url) }
        let out = try FileHandle(forWritingTo: stdout)
        let err = try FileHandle(forWritingTo: stderr)
        let child = Process()
        child.executableURL = executable
        child.arguments = Array(argv.dropFirst())
        child.environment = environment
        if let directory { child.currentDirectoryURL = directory }
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = out
        child.standardError = err
        let finished = DispatchSemaphore(value: 0)
        child.terminationHandler = { _ in finished.signal() }
        do { try child.run() }
        catch { throw EngineFailure("\(name): could not start command") }
        guard finished.wait(timeout: .now() + timeout) == .success else {
            // Only interrupt the launched command. Lifecycle operations on apps use AppKit.
            if child.isRunning { child.terminate() }
            throw UpdaterTimeout(command: name)
        }
        return ProcessOutput(exitCode: child.terminationStatus,
                             stdout: try Data(contentsOf: stdout), stderr: try Data(contentsOf: stderr))
    }
}

func isFile(_ path: String) -> Bool {
    var directory: ObjCBool = false
    return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && !directory.boolValue
}
