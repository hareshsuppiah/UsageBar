import Foundation
import Combine
import Darwin

// MARK: - Stats models

struct LimitReading: Equatable {
    let left: Double
    let reset: Date?

    init?(left: Double?, reset: Date? = nil) {
        guard let left, left.isFinite, (0...100).contains(left) else { return nil }
        self.left = left
        self.reset = reset
    }

    init?(used: Double?, reset: Date? = nil) {
        guard let used else { return nil }
        self.init(left: 100 - used, reset: reset)
    }

    func current(at now: Date) -> Bool { reset.map { $0 > now } ?? true }
}

struct PeriodLimits {
    var session: LimitReading?
    var weekly: LimitReading?
    var modelWeeks: [String: LimitReading] = [:]
}

struct TokenCounts {
    var input = 0
    var output = 0

    mutating func add(input: Int, output: Int) {
        self.input += input
        self.output += output
    }
}

struct ClaudeStats {
    var found = false
    var todayIn = 0, todayOut = 0
    var allIn = 0, allOut = 0
    var fiveHourTokens = TokenCounts(), sevenDayTokens = TokenCounts()
}

struct ClaudePlan {
    var limits = PeriodLimits()
    var reportedAt: Date?
    var source = "Claude Code"

    func hasCurrentReading(at date: Date) -> Bool {
        ([limits.session, limits.weekly].compactMap { $0 } + Array(limits.modelWeeks.values))
            .contains { $0.current(at: date) }
    }

    mutating func record(_ name: String, used: Double?, reset: Date?, now: Date) {
        let duration: TimeInterval = name == "five_hour" ? 18000 : 604800
        guard let reportedAt, now.timeIntervalSince(reportedAt) < duration,
              let reading = LimitReading(used: used, reset: reset) else { return }
        switch name {
        case "five_hour": limits.session = reading
        case "seven_day": limits.weekly = reading
        default:
            guard name.hasPrefix("seven_day_") else { return }
            let model = name.dropFirst("seven_day_".count).replacingOccurrences(of: "_", with: " ").capitalized
            if !model.isEmpty { limits.modelWeeks[model] = reading }
        }
    }
}

struct CodexStats {
    var found = false
    var hasLimits = false
    var fiveHourUsed: Double?
    var sevenDayUsed: Double?
    var fiveHourReset: String?
    var sevenDayReset: String?

    var limits: PeriodLimits {
        PeriodLimits(session: LimitReading(used: fiveHourUsed, reset: fiveHourReset.flatMap(UsageStore.parseTimestamp)),
                     weekly: LimitReading(used: sevenDayUsed, reset: sevenDayReset.flatMap(UsageStore.parseTimestamp)))
    }
}

struct AntigravityStats {
    var found = false
    var capturedAt: Date?
    var ageHours: Double?
    var stale: Bool { (ageHours ?? 0) > 5 }
    var groups: [String: PeriodLimits] = [:]
    var message: String?
}

struct OpenAIStats {
    var hasKey = false
    var costToday: Double?
    var inToday: Int?
    var outToday: Int?
    var error: String?
    var fiveHourTokens: TokenCounts?
    var sevenDayTokens: TokenCounts?
    var periodsThrough: Date?
}

// MARK: - Store

@MainActor
final class UsageStore: ObservableObject {
    @Published var claude = ClaudeStats()
    @Published private(set) var claudePlan = ClaudePlan()
    @Published var codex = CodexStats()
    @Published var antigravity = AntigravityStats()
    @Published private(set) var updatingAntigravity = false
    @Published private(set) var antigravityUpdateMessage: String?
    @Published var openAI = OpenAIStats()
    @Published var lastUpdated: Date?
    @Published var isRefreshing = false

    private var timer: Timer?
    private var openAICacheAt: Date?
    private var cachedOpenAI: OpenAIStats?
    private var openAIRequest: UUID?
    private var antigravityReadID: UUID?
    private let openAISession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        return URLSession(configuration: config, delegate: RefuseRedirects(), delegateQueue: nil)
    }()

    var menuBarLabel: String {
        var parts: [String] = []
        let now = Date()
        if let limit = codex.limits.session, limit.current(at: now) { parts.append("Codex \(Self.pct(limit.left))% left") }
        else if let limit = codex.limits.weekly, limit.current(at: now) { parts.append("Codex \(Self.pct(limit.left))% left (7d)") }
        if let limit = claudePlan.limits.session, limit.current(at: now) { parts.append("Claude \(Self.pct(limit.left))% left") }
        else if let limit = claudePlan.limits.weekly, limit.current(at: now) { parts.append("Claude \(Self.pct(limit.left))% left (7d)") }
        else if claude.found { parts.append("Claude \(Self.fmt(claude.todayIn + claude.todayOut)) today") }
        let geminiWeek = antigravity.groups["Gemini Models"]?.weekly ?? antigravity.groups["Gemini"]?.weekly
        if let limit = geminiWeek, limit.current(at: now) {
            parts.append("Gemini \(Self.pct(limit.left))% left (7d)")
        }
        return parts.isEmpty ? "Usage" : parts.joined(separator: " · ")
    }

    init() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func refresh() {
        reloadClaudePlan()
        guard !isRefreshing else { return }
        isRefreshing = true
        Task { await fetchOpenAI(force: false) }
        Task {
            async let history = Task.detached(priority: .utility) { Self.readClaude() }.value
            async let subscription = Task.detached(priority: .utility) { Self.readCodex() }.value
            await reloadAntigravity()
            codex = await subscription
            claude = await history
            lastUpdated = Date()
            isRefreshing = false
        }
    }

    func refreshOpenAI() {
        Task { await fetchOpenAI(force: true) }
    }

    func reloadClaudePlan() {
        let local = Self.readClaudePlan(), t3 = Self.readT3ClaudePlan()
        let now = Date()
        let candidates = [t3, local].filter { $0.hasCurrentReading(at: now) }
        // Keep each provider snapshot intact, including its model-specific windows.
        claudePlan = (candidates.isEmpty ? [t3, local] : candidates).max {
            ($0.reportedAt ?? .distantPast) < ($1.reportedAt ?? .distantPast)
        } ?? local
    }

    func updateAntigravity() async {
        guard !updatingAntigravity else { return }
        updatingAntigravity = true
        antigravityUpdateMessage = nil
        defer { updatingAntigravity = false }
        do {
            try await Task.detached(priority: .userInitiated) { try AntigravityCLI.update() }.value
            await reloadAntigravity()
            antigravityUpdateMessage = "Updated from Antigravity."
        } catch {
            antigravityUpdateMessage = error.localizedDescription
        }
    }

    func reloadAntigravity() async {
        let id = UUID()
        antigravityReadID = id
        let snapshot = await Task.detached(priority: .utility) { Self.readAntigravity() }.value
        if antigravityReadID == id { antigravity = snapshot }
    }

    // MARK: - Formatting helpers

    static func fmt(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.1fk", Double(n) / 1_000) }
        return "\(n)"
    }

    static func pct(_ v: Double) -> String {
        let rounded = (v * 10).rounded() / 10
        if rounded.truncatingRemainder(dividingBy: 1) == 0 { return "\(Int(rounded))" }
        return String(format: "%.1f", rounded)
    }

    // MARK: - Local JSON helpers

    /// Recursively find the first value for `key` in a JSON object/array.
    nonisolated static func findKey(_ obj: Any, _ key: String) -> Any? {
        if let dict = obj as? [String: Any] {
            if let v = dict[key] { return v }
            for v in dict.values { if let r = findKey(v, key) { return r } }
        } else if let arr = obj as? [Any] {
            for v in arr { if let r = findKey(v, key) { return r } }
        }
        return nil
    }

    /// Process one line at a time. Session files can exceed hundreds of megabytes.
    private nonisolated static func forEachRecord(at url: URL, withKey key: String,
                                                  _ visit: ([String: Any]) -> Void) {
        guard let file = fopen(url.path, "r") else { return }
        var buffer: UnsafeMutablePointer<CChar>?
        var capacity = 0
        defer {
            free(buffer)
            fclose(file)
        }
        let marker = Data("\"\(key)\"".utf8)
        let unicodeEscape = Data("\\u".utf8)
        while true {
            let count = getline(&buffer, &capacity, file)
            guard count > 0, let line = buffer else { break }
            autoreleasepool {
                let data = Data(bytesNoCopy: line, count: count, deallocator: .none)
                guard data.range(of: marker) != nil || data.range(of: unicodeEscape) != nil,
                      let obj = try? JSONSerialization.jsonObject(with: Data(bytes: line, count: count)) as? [String: Any] else { return }
                visit(obj)
            }
        }
    }

    nonisolated static func jsonlFiles(under dir: URL) -> [URL] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
        guard let enumerator = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: keys,
                                                              errorHandler: { _, _ in true }) else { return [] }
        var files: [URL] = []
        for case let url as URL in enumerator where url.pathExtension == "jsonl" {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if values?.isRegularFile == true && values?.isSymbolicLink != true { files.append(url) }
        }
        return files.sorted(by: { $0.path < $1.path })
    }

    // MARK: - Claude (local transcripts and quota snapshots)

    nonisolated static func readClaude() -> ClaudeStats {
        var s = ClaudeStats()
        let home = FileManager.default.homeDirectoryForCurrentUser
        let dir = home.appendingPathComponent(".claude/projects")
        let today = Date()
        let calendar = Calendar.current
        let fiveHoursAgo = today.addingTimeInterval(-5 * 3600)
        let sevenDaysAgo = today.addingTimeInterval(-7 * 86400)
        for file in jsonlFiles(under: dir) {
            forEachRecord(at: file, withKey: "usage") { obj in
                guard let usage = findKey(obj, "usage") as? [String: Any],
                      usage["input_tokens"] is NSNumber || usage["output_tokens"] is NSNumber else { return }
                s.found = true
                let tin = (usage["input_tokens"] as? NSNumber)?.intValue ?? 0
                let tout = (usage["output_tokens"] as? NSNumber)?.intValue ?? 0
                s.allIn += tin; s.allOut += tout
                if let ts = obj["timestamp"] as? String, let instant = parseTimestamp(ts) {
                    if calendar.isDate(instant, inSameDayAs: today) { s.todayIn += tin; s.todayOut += tout }
                    if instant <= today && instant > sevenDaysAgo {
                        s.sevenDayTokens.add(input: tin, output: tout)
                        if instant > fiveHoursAgo { s.fiveHourTokens.add(input: tin, output: tout) }
                    }
                }
            }
        }
        return s
    }

    private nonisolated static func readClaudePlan() -> ClaudePlan {
        var plan = ClaudePlan()
        let today = Date()
        let snapshot = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/UsageBar/claude-limits.json")
        if let data = readRegularFile(snapshot), let captured = try? JSONDecoder().decode(ClaudeLimitSnapshot.self, from: data) {
            let sampled = Date(timeIntervalSince1970: captured.recorded_at)
            guard sampled <= today else { return plan }
            plan.reportedAt = sampled
            for (name, value) in captured.rate_limits {
                let reset = value.resets_at.map(Date.init(timeIntervalSince1970:))
                plan.record(name, used: value.used_percentage, reset: reset, now: today)
            }
        }
        return plan
    }

    private nonisolated static func readT3ClaudePlan() -> ClaudePlan {
        var plan = ClaudePlan(source: "T3")
        let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".t3/caches/claudeAgent.json")
        let now = Date()
        guard let data = readRegularFile(file), let cache = try? JSONDecoder().decode(T3ClaudeCache.self, from: data),
              let report = cache.usageLimits, let date = parseTimestamp(report.checkedAt), date <= now else { return plan }
        plan.reportedAt = date
        for window in report.windows {
            let reset = window.resetsAt.flatMap(parseTimestamp)
            guard window.resetsAt == nil || reset != nil else { continue }
            plan.record(window.id, used: window.usedPercent, reset: reset, now: now)
        }
        return plan
    }

    nonisolated static func parseTimestamp(_ text: String) -> Date? {
        (try? Date(text, strategy: .iso8601)) ??
            (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }

    // MARK: - Codex (local logs only)

    nonisolated static func readCodex() -> CodexStats {
        var s = CodexStats()
        let home = FileManager.default.homeDirectoryForCurrentUser
        let dir = home.appendingPathComponent(".codex/sessions")
        var files: [(url: URL, modified: Date)] = jsonlFiles(under: dir).map { url in
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
            return (url, values?.contentModificationDate ?? Date.distantPast)
        }
        files.sort { left, right in
            if left.modified == right.modified { return left.url.path > right.url.path }
            return left.modified > right.modified
        }
        s.found = !files.isEmpty
        var latest: Date?
        for (file, mtime) in files {
            // A session written before the latest recorded sample cannot contain a newer sample.
            if let latest, mtime < latest { break }
            forEachRecord(at: file, withKey: "rate_limits") { obj in
                guard let rl = findKey(obj, "rate_limits") as? [String: Any] else { return }
                if let id = rl["limit_id"] as? String, id != "codex" { return }
                let fiveHour = limitWindow(rl, minutes: 300)
                let sevenDay = limitWindow(rl, minutes: 10_080)
                guard fiveHour != nil || sevenDay != nil else { return }
                let sampled = (obj["timestamp"] as? String).flatMap(parseTimestamp) ?? mtime
                if let latest, sampled < latest { return }
                latest = sampled
                s.hasLimits = true
                s.fiveHourUsed = (fiveHour?["used_percent"] as? NSNumber)?.doubleValue
                s.sevenDayUsed = (sevenDay?["used_percent"] as? NSNumber)?.doubleValue
                s.fiveHourReset = resetTime(fiveHour)
                s.sevenDayReset = resetTime(sevenDay)
            }
        }
        return s
    }

    private nonisolated static func limitWindow(_ limits: [String: Any], minutes: Int) -> [String: Any]? {
        // Older records and hand-written fixtures omit the duration. Only those use slot order.
        for (slot, legacyMinutes) in [("primary", 300), ("secondary", 10_080)] {
            guard let window = limits[slot] as? [String: Any] else { continue }
            let duration = window["window_minutes"]
            let explicitMinutes = (duration as? NSNumber)?.intValue ?? (duration as? String).flatMap(Int.init)
            if (duration == nil ? legacyMinutes : explicitMinutes) == minutes { return window }
        }
        return nil
    }

    private nonisolated static func resetTime(_ window: [String: Any]?) -> String? {
        let value = window?["resets_at"] ?? window?["reset_at"]
        if let seconds = value as? NSNumber {
            return Date(timeIntervalSince1970: seconds.doubleValue).formatted(.iso8601)
        }
        return value as? String
    }

    // MARK: - Antigravity (read the saved snapshot)

    nonisolated static func readAntigravity() -> AntigravityStats {
        var s = AntigravityStats()
        let home = FileManager.default.homeDirectoryForCurrentUser
        let snap = home.appendingPathComponent("antigravity-usage.json")
        guard let values = try? snap.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]),
              values.isRegularFile == true, values.isSymbolicLink != true else { return s }
        s.found = true
        if let mtime = values.contentModificationDate {
            s.capturedAt = mtime
            s.ageHours = Date().timeIntervalSince(mtime) / 3600
        }
        guard let data = readRegularFile(snap),
              let json = try? JSONSerialization.jsonObject(with: data) else {
            s.message = "The saved snapshot could not be read as JSON."
            return s
        }
        s.groups = AntigravitySnapshot.groups(in: json)
        if s.groups.isEmpty { s.message = "This snapshot has no recognised five-hour or weekly quota readings." }
        return s
    }

    private nonisolated static func readRegularFile(_ url: URL) -> Data? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var attributes = stat()
        guard fstat(fd, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG else { return nil }
        return try? file.readToEnd()
    }

    // MARK: - OpenAI API (Admin key only, cached 15 min)

    func fetchOpenAI(force: Bool) async {
        guard let key = KeychainHelper.load(), KeychainHelper.isAdminKey(key) else {
            openAIRequest = nil
            cachedOpenAI = nil
            openAICacheAt = nil
            openAI = OpenAIStats(hasKey: false)
            return
        }
        let now = Date()
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
        if !force && openAIRequest != nil { return }
        if !force, let cached = cachedOpenAI, let at = openAICacheAt,
           utcCal.isDate(at, inSameDayAs: now), now.timeIntervalSince(at) < 900 {
            openAI = cached; return
        }
        let requestID = UUID()
        openAIRequest = requestID
        cachedOpenAI = nil
        openAICacheAt = nil
        var result = OpenAIStats(hasKey: true)
        openAI = result
        do {
            let startUTC = utcCal.startOfDay(for: now)
            let startTime = Int(startUTC.timeIntervalSince1970)

            // Costs today
            let costsURL = URL(string: "https://api.openai.com/v1/organization/costs?start_time=\(startTime)&bucket_width=1d&limit=1")!
            let costs = try await getRows(CostRow.self, from: costsURL, key: key)
            guard openAIRequest == requestID else { return }
            result.costToday = costs.reduce(0) { $0 + $1.amount.value }

            // Tokens today
            let usageURL = URL(string: "https://api.openai.com/v1/organization/usage/completions?start_time=\(startTime)&bucket_width=1d&limit=1")!
            let tokens = try await getRows(TokenRow.self, from: usageURL, key: key)
            guard openAIRequest == requestID else { return }
            result.inToday = tokens.reduce(0) { $0 + $1.input_tokens }
            result.outToday = tokens.reduce(0) { $0 + $1.output_tokens }
            // Aligned, completed UTC hours give both periods an exact, common endpoint.
            let end = Int(now.timeIntervalSince1970) / 3600 * 3600
            let start = end - 168 * 3600
            let periodsURL = URL(string: "https://api.openai.com/v1/organization/usage/completions?start_time=\(start)&end_time=\(end)&bucket_width=1h&limit=168")!
            let buckets = try await getBuckets(TokenRow.self, from: periodsURL, key: key)
            guard openAIRequest == requestID else { return }
            var session = TokenCounts(), week = TokenCounts()
            var hours = Set<Int>()
            for bucket in buckets {
                guard let hour = bucket.start_time, (start..<end).contains(hour), hour % 3600 == 0,
                      bucket.end_time == hour + 3600, hours.insert(hour).inserted else {
                    throw URLError(.cannotParseResponse)
                }
                for row in bucket.results {
                    week.add(input: row.input_tokens, output: row.output_tokens)
                    if hour >= end - 5 * 3600 { session.add(input: row.input_tokens, output: row.output_tokens) }
                }
            }
            result.fiveHourTokens = session
            result.sevenDayTokens = week
            result.periodsThrough = Date(timeIntervalSince1970: TimeInterval(end))
            cachedOpenAI = result; openAICacheAt = now
        } catch {
            result.error = error.localizedDescription
        }
        guard openAIRequest == requestID else { return }
        openAIRequest = nil
        openAI = result
    }

    private func getRows<Row: Decodable>(_ type: Row.Type, from url: URL, key: String) async throws -> [Row] {
        try await getBuckets(type, from: url, key: key).flatMap(\.results)
    }

    private func getBuckets<Row: Decodable>(_ type: Row.Type, from url: URL, key: String) async throws -> [UsagePage<Row>.Bucket] {
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await openAISession.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "UsageBar.OpenAI", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "OpenAI returned HTTP \(http.statusCode)."])
        }
        let page = try JSONDecoder().decode(UsagePage<Row>.self, from: data)
        // These requests cover at most the limit supplied with each request.
        guard page.has_more != true else { throw URLError(.cannotParseResponse) }
        return page.data
    }
}

private struct UsagePage<Row: Decodable>: Decodable {
    struct Bucket: Decodable {
        let start_time: Int?
        let end_time: Int?
        let results: [Row]
    }
    let data: [Bucket]
    let has_more: Bool?
}

private struct ClaudeLimitSnapshot: Decodable {
    struct Window: Decodable { let used_percentage: Double; let resets_at: Double? }
    let recorded_at: Double
    let rate_limits: [String: Window]
}

private struct T3ClaudeCache: Decodable {
    struct Report: Decodable {
        struct Window: Decodable { let id: String; let usedPercent: Double?; let resetsAt: String? }
        let checkedAt: String
        let windows: [Window]
    }
    let usageLimits: Report?
}

enum AntigravitySnapshot {
    private enum Period { case session, weekly }
    private static func canonical(_ text: String) -> String { text.lowercased().filter(\.isLetterOrNumber) }

    private static func period(_ text: String) -> Period? {
        switch canonical(text) {
        case "5h", "5hour", "5hours", "fivehour", "fivehours", "session", "sessionlimit": return .session
        case "7d", "7day", "7days", "sevenday", "sevendays", "week", "weekly", "weeklylimit": return .weekly
        default: return nil
        }
    }

    private static func bucketName(_ text: String) -> (String?, Period?) {
        if let window = period(text) { return (nil, window) }
        // For example, Google's quota dictionary names the Gemini weekly bucket "gemini-weekly".
        let parts = text.replacingOccurrences(of: "_", with: "-").split(separator: "-")
        for n in [2, 1] where parts.count > n {
            if let window = period(parts.suffix(n).joined()) {
                return (parts.dropLast(n).joined(separator: " ").capitalized, window)
            }
        }
        return (nil, nil)
    }

    static func groups(in root: Any) -> [String: PeriodLimits] {
        var output: [String: PeriodLimits] = [:]
        let envelopes: Set<String> = ["data", "result", "payload", "commandresult", "structuredoutput", "usage"]
        let containers: Set<String> = ["quota", "quotas", "buckets", "quotabuckets", "limits", "windows", "quotawindows",
                                       "groups", "quotagroups", "modelquotagroups", "quotainfo", "models", "modelgroups", "entries"]
        func walk(_ node: Any, group: String?, window: Period?, inQuota: Bool) {
            if let rows = node as? [Any] {
                for row in rows { walk(row, group: group, window: window, inQuota: inQuota) }
                return
            }
            guard let object = node as? [String: Any] else { return }
            let fields = Dictionary(object.map { (canonical($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })
            if let status = fields["status"] as? String, ["ERROR", "FAILED", "FAILURE"].contains(status.uppercased()) { return }
            if (fields["numturns"] as? NSNumber)?.intValue ?? 0 > 0 { return }
            if fields["enabled"] as? Bool == false || fields["disabled"] as? Bool == true { return }
            if let command = fields["command"] as? [String: Any] {
                guard let name = command["name"] as? String, ["usage", "quota"].contains(name.lowercased()),
                      let data = command["data"] else { return }
                walk(data, group: nil, window: nil, inQuota: false)
                return
            }
            func string(_ keys: [String]) -> String? { keys.compactMap { fields[$0] as? String }.first }
            func number(_ keys: [String]) -> Double? {
                for key in keys {
                    if let n = fields[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.doubleValue }
                    if let text = fields[key] as? String, let n = Double(text) { return n }
                }
                return nil
            }
            let label = string(["bucketid", "id", "bucket", "label", "name", "displayname"])
            let (bucketGroup, bucketPeriod) = label.map(bucketName) ?? (nil, nil)
            let explicitGroup = string(["groupname", "modelgroup", "group", "modelname", "model"])
            var currentGroup = explicitGroup ?? group ?? bucketGroup
            if currentGroup == nil, inQuota, let label, bucketPeriod == nil { currentGroup = label }
            var currentPeriod = string(["window", "period", "windowtype", "duration"]).flatMap(period) ?? bucketPeriod ?? window
            if let minutes = number(["windowminutes", "durationminutes"]) {
                currentPeriod = minutes == 300 ? .session : minutes == 10080 ? .weekly : nil
            } else if let seconds = number(["windowseconds", "durationseconds", "windowdurationseconds"]) {
                currentPeriod = seconds == 18000 ? .session : seconds == 604800 ? .weekly : nil
            }
            if let currentPeriod {
                let reportedReset = string(["resettime", "resetsat", "resetat"]).flatMap(UsageStore.parseTimestamp)
                    ?? number(["resettime", "resetsat", "resetat"]).map(Date.init(timeIntervalSince1970:))
                let fraction = number(["remainingfraction"]).map { $0 * 100 }
                let left = number(["remainingpercentage", "remainingpercent", "percentremaining"]) ?? fraction
                let used = number(["usedpercentage", "usedpercent", "percentused"])
                // agy uses the Unix epoch for a full bucket that has no scheduled reset.
                let full = left.map { $0 == 100 } ?? (used == 0)
                let reset = full && reportedReset?.timeIntervalSince1970 == 0 ? nil : reportedReset
                let reading = LimitReading(left: left, reset: reset)
                    ?? LimitReading(used: used, reset: reset)
                if let reading {
                    let name = currentGroup ?? ""
                    switch currentPeriod {
                    case .session: output[name, default: PeriodLimits()].session = reading
                    case .weekly: output[name, default: PeriodLimits()].weekly = reading
                    }
                }
            }
            for key in object.keys.sorted() {
                guard let child = object[key], child is [String: Any] || child is [Any] else { continue }
                let field = canonical(key)
                if ["contextwindow", "credits", "cost", "metadata", "response", "messages"].contains(field) { continue }
                let (name, childPeriod) = bucketName(key)
                if let childPeriod {
                    walk(child, group: name ?? currentGroup, window: childPeriod, inQuota: true)
                } else if containers.contains(field) || envelopes.contains(field) {
                    walk(child, group: currentGroup, window: currentPeriod, inQuota: inQuota || containers.contains(field))
                } else if inQuota {
                    walk(child, group: currentGroup ?? key, window: currentPeriod, inQuota: true)
                }
            }
        }
        walk(root, group: nil, window: nil, inQuota: false)
        return output
    }
}

private extension Character {
    var isLetterOrNumber: Bool { isLetter || isNumber }
}

private struct CostRow: Decodable {
    struct Amount: Decodable { let value: Double }
    let amount: Amount
}

private struct TokenRow: Decodable {
    let input_tokens: Int
    let output_tokens: Int
}

/// Only the two configured API URLs may receive a request.
private final class RefuseRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
