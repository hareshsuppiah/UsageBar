import Foundation
import Darwin

/// Invoked exclusively by the Update Antigravity button.
enum AntigravityCLI {
    private static let childLock = NSLock()
    private static var child: Process?
    private static var quitting = false

    static func stopOnQuit() {
        childLock.lock()
        defer { childLock.unlock() }
        quitting = true
        if let child, child.isRunning { _ = kill(child.processIdentifier, SIGKILL) }
    }

    enum Failure: String, LocalizedError {
        case missing = "Google’s Antigravity CLI (agy) is missing on this Mac."
        case version = "Update the Google Antigravity CLI to version 1.1.11 or later."
        case timeout = "Antigravity took too long to respond. You can try again."
        case command = "Could not get usage. Check your connection and sign in to Antigravity if prompted, then try again."
        case invalid = "The CLI returned no recognised quota readings. Your last saved snapshot was kept."
        case save = "Could not save ~/antigravity-usage.json as a regular file."
        var errorDescription: String? { rawValue }
    }

    static func update(home: URL = FileManager.default.homeDirectoryForCurrentUser) throws {
        let common = [home.appendingPathComponent(".local/bin").path, "/opt/homebrew/bin", "/usr/local/bin",
                      home.appendingPathComponent("bin").path]
        let path = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let tools = (common + path.filter { $0.hasPrefix("/") }).lazy.map {
            URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent("agy", isDirectory: false)
        }
        guard let cli = tools.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else { throw Failure.missing }
        // A quota check needs no project files. Give both invocations their own empty workspace.
        let files = FileManager.default
        let workspace = files.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("UsageBar-quota-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: workspace, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: workspace) }
        let version = try run(cli, ["--version"], in: workspace, timeout: 8)
        guard supportsUsage(version) else { throw Failure.version }
        let raw = try run(cli, ["-p", "/usage", "--output-format", "json"], in: workspace, timeout: 40)
        guard let object = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] else { throw Failure.invalid }
        if let status = object["status"] as? String, ["ERROR", "FAILED", "FAILURE"].contains(status.uppercased()) { throw Failure.command }
        guard let command = object["command"] as? [String: Any], let name = command["name"] as? String,
              ["usage", "quota"].contains(name.lowercased()), !AntigravitySnapshot.groups(in: object).isEmpty
        else { throw Failure.invalid }
        try save(raw, to: home.appendingPathComponent("antigravity-usage.json"))
    }

    private static func supportsUsage(_ data: Data) -> Bool {
        let text = String(decoding: data, as: UTF8.self)
        guard let range = text.range(of: #"(?<![\d.])\d+\.\d+\.\d+(?:-[A-Za-z0-9.-]+)?"#, options: .regularExpression) else { return false }
        let release = text[range].split(separator: "-", maxSplits: 1)
        let parts = release[0].split(separator: ".").compactMap { Int($0) }
        let minimum = [1, 1, 11]
        return parts.count == 3 && !parts.lexicographicallyPrecedes(minimum) && (parts != minimum || release.count == 1)
    }

    private static func run(_ executable: URL, _ arguments: [String], in workspace: URL, timeout: TimeInterval) throws -> Data {
        // An unlinked private temporary file avoids a full output pipe blocking the CLI.
        guard let temporary = tmpfile() else { throw Failure.command }
        defer { fclose(temporary) }
        let output = FileHandle(fileDescriptor: fileno(temporary), closeOnDealloc: false)
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = workspace
        var environment = ProcessInfo.processInfo.environment
        environment["PWD"] = workspace.path
        environment.removeValue(forKey: "OLDPWD")
        environment.removeValue(forKey: "INIT_CWD")
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = arguments == ["--version"] ? output : FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try childLock.withLock {
            guard !quitting else { throw Failure.command }
            do { try process.run() } catch { throw Failure.command }
            child = process
        }
        defer { childLock.withLock { if child === process { child = nil } } }
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            if process.isRunning { process.terminate() }
            if finished.wait(timeout: .now() + 1) == .timedOut, process.isRunning {
                _ = kill(process.processIdentifier, SIGKILL)
            }
            throw Failure.timeout
        }
        guard process.terminationStatus == 0 else { throw Failure.command }
        var info = stat()
        guard fstat(output.fileDescriptor, &info) == 0, info.st_size > 0, info.st_size <= 4 * 1024 * 1024 else { throw Failure.invalid }
        try output.seek(toOffset: 0)
        return try output.readToEnd() ?? Data()
    }

    private static func save(_ data: Data, to destination: URL) throws {
        var existing = stat()
        if lstat(destination.path, &existing) == 0, existing.st_mode & S_IFMT != S_IFREG { throw Failure.save }
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".usagebar-quota-\(UUID().uuidString).tmp")
        let fd = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.save }
        defer { unlink(temporary.path) }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try output.write(contentsOf: data)
        try output.synchronize()
        try output.close()
        guard rename(temporary.path, destination.path) == 0 else { throw Failure.save }
    }
}
