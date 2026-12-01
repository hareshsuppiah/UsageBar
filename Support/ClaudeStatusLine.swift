import Foundation
import Darwin

// Invoked by Claude Code's statusLine command. Only numeric quota fields reach disk.
// In filter mode the previous status-line command receives its original input verbatim.
@main
struct ClaudeStatusLine {
    struct Window: Codable {
        let used_percentage: Double
        let resets_at: Double?
    }

    struct Snapshot: Encodable {
        let recorded_at: Double
        let rate_limits: [String: Window]
    }

    static func main() {
        let forward = CommandLine.arguments.dropFirst().contains("--forward")
        let input = FileHandle.standardInput.readDataToEndOfFile()
        let limits = capture(input)
        if forward {
            try? FileHandle.standardOutput.write(contentsOf: input)
        } else {
            let parts = [("five_hour", "5h"), ("seven_day", "7d")].compactMap { key, label -> String? in
                guard let value = limits[key] else { return nil }
                return "\(label) \(Int((100 - value.used_percentage).rounded()))% left"
            }
            if !parts.isEmpty { print(parts.joined(separator: " · ")) }
        }
    }

    private static func capture(_ input: Data) -> [String: Window] {
        guard let object = try? JSONSerialization.jsonObject(with: input) as? [String: Any],
              let raw = object["rate_limits"] as? [String: Any] else { return [:] }
        var limits: [String: Window] = [:]
        for (key, value) in raw {
            let suffix = key.dropFirst("seven_day_".count)
            let namedWeek = key.hasPrefix("seven_day_") && !suffix.isEmpty && suffix.allSatisfy {
                $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-")
            }
            guard key == "five_hour" || key == "seven_day" || namedWeek,
                  let fields = value as? [String: Any],
                  let used = fields["used_percentage"] as? NSNumber,
                  CFGetTypeID(used) != CFBooleanGetTypeID(), (0...100).contains(used.doubleValue) else { continue }
            var reset: Double?
            if let rawReset = fields["resets_at"], !(rawReset is NSNull) {
                guard let number = rawReset as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                      number.doubleValue.isFinite, number.doubleValue > 0 else { continue }
                reset = number.doubleValue
            }
            limits[key] = Window(used_percentage: used.doubleValue, resets_at: reset)
        }
        guard !limits.isEmpty else { return [:] }
        let support = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/UsageBar", isDirectory: true)
        let path = support.appendingPathComponent("claude-limits.json")
        _ = umask(0o077)
        do {
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let payload = Snapshot(recorded_at: Date().timeIntervalSince1970, rate_limits: limits)
            try JSONEncoder().encode(payload).write(to: path, options: .atomic)
        } catch {
            // A snapshot write failure must never interrupt Claude Code's existing status line.
        }
        return limits
    }
}
