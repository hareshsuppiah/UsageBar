import SwiftUI
import ServiceManagement

struct ContentView: View {
    @EnvironmentObject var store: UsageStore
    var inUsageWindow = false
    var shortcutLabel: String?
    @State private var showSettings = false
    @AppStorage("apiFiveHourTokenBudget") private var apiSessionBudget = 0
    @AppStorage("apiSevenDayTokenBudget") private var apiWeekBudget = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text("Usage").font(.system(size: 13, weight: .semibold))
                if let shortcutLabel { Text(shortcutLabel).font(.caption).foregroundStyle(.secondary).help("Show or hide UsageBar") }
                Spacer()
                Button("Refresh") { store.refresh() }.buttonStyle(.bordered)
                    .disabled(store.isRefreshing)
                if inUsageWindow {
                    Button("Settings…") { showSettings = true }
                        .keyboardShortcut(",", modifiers: .command)
                } else if #available(macOS 14.0, *) {
                    SettingsLink { Text("Settings…") }
                        .keyboardShortcut(",", modifiers: .command)
                } else {
                    Button("Settings…") {
                        NSApp.activate(ignoringOtherApps: true)
                        NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
                    }
                    .keyboardShortcut(",", modifiers: .command)
                }
                Button("Quit") { NSApplication.shared.terminate(nil) }
            }.controlSize(.small)

            Card(title: "Claude") {
                LimitRows(limits: store.claudePlan.limits, tint: Color(red: 0.88, green: 0.62, blue: 0.53), missing: "Awaiting Claude")
                if let when = store.claudePlan.reportedAt {
                    Text("\(store.claudePlan.source) · \(when.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Waiting for T3 or Claude Code.").font(.caption).foregroundStyle(.secondary)
                        .help("Open Usage → Limits in T3 or use a terminal Claude Code session, then refresh here.")
                }
                if store.claude.found {
                    DisclosureGroup("Token history") {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Last 5h · \(tokenText(store.claude.fiveHourTokens))")
                            Text("Last 7d · \(tokenText(store.claude.sevenDayTokens))")
                            Text("Today · \(UsageStore.fmt(store.claude.todayIn)) in / \(UsageStore.fmt(store.claude.todayOut)) out")
                            Text("All-time · \(UsageStore.fmt(store.claude.allIn)) in / \(UsageStore.fmt(store.claude.allOut)) out")
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.font(.caption)
                } else {
                    Text(store.isRefreshing ? "Reading local logs…" : "Claude usage not found in ~/.claude/projects/").foregroundStyle(.secondary)
                }
            }

            Card(title: "Codex — ChatGPT subscription") {
                LimitRows(limits: store.codex.limits, tint: .blue, missing: "Not reported")
                if !store.codex.hasLimits && store.codex.found {
                    Text("No rate_limits record in local Codex logs yet.").foregroundStyle(.secondary)
                } else if !store.codex.found {
                    Text(store.isRefreshing ? "Reading local sessions…" : "Codex sessions not found in ~/.codex/sessions/").foregroundStyle(.secondary)
                }
            }

            Card(title: "Antigravity CLI") {
                if store.antigravity.groups.isEmpty {
                    LimitRows(limits: PeriodLimits(), tint: .teal, missing: "No reading")
                } else {
                    ForEach(store.antigravity.groups.keys.sorted(), id: \.self) { group in
                        if !group.isEmpty { Text(group).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary) }
                        if let limits = store.antigravity.groups[group] {
                            LimitRows(limits: limits, tint: .teal, missing: "Not reported")
                        }
                    }
                }
                if store.antigravity.found {
                    if store.antigravity.stale {
                        Text("Snapshot is over 5 hours old.").font(.caption).foregroundStyle(.orange)
                    }
                    if let message = store.antigravity.message { Text(message).font(.caption).foregroundStyle(.secondary) }
                }
                HStack(spacing: 6) {
                    Button(store.updatingAntigravity ? "Updating…" : "Update Antigravity") {
                        Task { await store.updateAntigravity() }
                    }.disabled(store.updatingAntigravity)
                        .controlSize(.small)
                        .help("Check with Google once and save the new readings.")
                    if store.updatingAntigravity { ProgressView().controlSize(.small) }
                    Spacer()
                    if let date = store.antigravity.capturedAt {
                        Text("Snapshot \(date.formatted(date: .omitted, time: .shortened))")
                            .font(.caption).foregroundStyle(.secondary)
                            .help(date.formatted(date: .complete, time: .shortened))
                    }
                }
                if let message = store.antigravityUpdateMessage {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
            }

            Card(title: "OpenAI API — pay-per-use") {
                let periods = PeriodLimits(session: budgetReading(store.openAI.fiveHourTokens, budget: apiSessionBudget),
                                           weekly: budgetReading(store.openAI.sevenDayTokens, budget: apiWeekBudget))
                LimitRows(limits: periods, tint: .purple,
                          missing: store.openAI.hasKey ? "No reading" : "Needs key",
                          sessionMissing: store.openAI.hasKey && apiSessionBudget == 0 ? "No budget set" : nil,
                          weekMissing: store.openAI.hasKey && apiWeekBudget == 0 ? "No budget set" : nil)
                if let cost = store.openAI.costToday {
                    Text(String(format: "Today: $%.2f", cost))
                    if let tin = store.openAI.inToday, let tout = store.openAI.outToday {
                        Text("\(UsageStore.fmt(tin)) in / \(UsageStore.fmt(tout)) out").foregroundStyle(.secondary)
                    }
                    if let five = store.openAI.fiveHourTokens, let week = store.openAI.sevenDayTokens,
                       let end = store.openAI.periodsThrough {
                        Text("5h · \(tokenText(five))    7d · \(tokenText(week))").font(.caption)
                        Text("Personal token budgets · through \(end.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let error = store.openAI.error {
                    Text("Could not fetch: \(error)").foregroundStyle(.secondary)
                    Button("Retry OpenAI") { store.refreshOpenAI() }
                } else if !store.openAI.hasKey {
                    Text("Optional · Add an Admin key in Settings.")
                        .font(.caption).foregroundStyle(.secondary)
                } else if store.openAI.costToday == nil {
                    Text("Fetching today's usage…").foregroundStyle(.secondary)
                }
            }

            if let updated = store.lastUpdated {
                Text("Updated \(updated.formatted(date: .omitted, time: .shortened)) · Local refresh every 5 min")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 12))
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(width: 380)
        .sheet(isPresented: $showSettings) {
            VStack(alignment: .trailing, spacing: 0) {
                SettingsView(shortcutLabel: shortcutLabel)
                Button("Done") { showSettings = false }
                    .keyboardShortcut(.defaultAction)
                    .padding([.trailing, .bottom], 16)
            }
        }
    }

    private func tokenText(_ tokens: TokenCounts) -> String {
        "\(UsageStore.fmt(tokens.input)) in / \(UsageStore.fmt(tokens.output)) out"
    }

    private func budgetReading(_ tokens: TokenCounts?, budget: Int) -> LimitReading? {
        guard let tokens, budget > 0 else { return nil }
        let consumed = Double(tokens.input) + Double(tokens.output)
        return LimitReading(left: max(0, 100 * (1 - consumed / Double(budget))))
    }
}

// MARK: - Small views

struct Card<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Divider().padding(.bottom, 2)
            Text(title).font(.system(size: 12, weight: .semibold))
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct LimitRows: View {
    let limits: PeriodLimits
    let tint: Color
    let missing: String
    var sessionMissing: String?
    var weekMissing: String?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { timeline in
            VStack(spacing: 1) {
                LimitRow(label: "Session · 5h", limit: limits.session, duration: 18000, tint: tint, now: timeline.date, missing: sessionMissing ?? missing)
                LimitRow(label: "Weekly · 7d", limit: limits.weekly, duration: 604800, tint: tint, now: timeline.date, missing: weekMissing ?? missing)
                ForEach(limits.modelWeeks.keys.sorted(), id: \.self) { model in
                    LimitRow(label: "Weekly · \(model)", limit: limits.modelWeeks[model], duration: 604800, tint: tint, now: timeline.date, missing: missing)
                }
            }
        }
    }
}

private struct LimitRow: View {
    let label: String
    let limit: LimitReading?
    let duration: TimeInterval
    let tint: Color
    let now: Date
    let missing: String
    var body: some View {
        let current = limit.flatMap { $0.current(at: now) ? $0 : nil }
        let timeLeft = current?.reset.map { $0.timeIntervalSince(now) }
        HStack(spacing: 6) {
            Text(label).font(.system(size: 11)).lineLimit(2)
                .frame(width: 84, alignment: .leading)
            Group {
                if let current {
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text("\(UsageStore.pct(current.left))%").font(.system(size: 12, weight: .medium)).monospacedDigit()
                        Text("left").font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Text(limit == nil ? missing : "Reset passed").font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(width: 75, alignment: .trailing)
            Canvas { context, size in
                let bounds = CGRect(origin: .zero, size: size)
                let width = size.width * CGFloat((current?.left ?? 0) / 100)
                let color = current == nil ? Color.secondary : tint
                context.clip(to: Path(roundedRect: bounds, cornerRadius: 4))
                context.fill(Path(bounds), with: .color(color.opacity(0.055)))
                var hatch = context
                hatch.clip(to: Path(CGRect(x: width, y: 0, width: size.width - width, height: size.height)))
                var stripes = Path()
                for x in stride(from: -size.height, through: size.width, by: 6) {
                    stripes.move(to: CGPoint(x: x, y: size.height))
                    stripes.addLine(to: CGPoint(x: x + size.height, y: 0))
                }
                hatch.stroke(stripes, with: .color(color.opacity(0.28)), lineWidth: 1)
                if width > 0 {
                    context.fill(Path(roundedRect: CGRect(x: 0, y: 0, width: width, height: size.height), cornerRadius: 3),
                                 with: .color(color.opacity(0.48)))
                }
                if let seconds = timeLeft, seconds <= duration {
                    let x = min(size.width - 1, max(1, size.width * seconds / duration))
                    context.fill(Path(CGRect(x: x - 0.75, y: 0, width: 1.5, height: size.height)), with: .color(.primary))
                }
            }
            .frame(height: 8)
            HStack(spacing: 0) {
                if let timeLeft, let reset = current?.reset {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.clockwise").accessibilityHidden(true)
                        Text(countdown(timeLeft))
                    }
                    .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                    .font(.caption2).monospacedDigit().foregroundStyle(.secondary)
                    .help("Resets \(reset.formatted(date: .complete, time: .shortened))")
                }
            }
            .frame(width: 69, alignment: .trailing)
        }
        .frame(minHeight: 18)
        .accessibilityElement(children: .combine)
        .help("Solid fill shows allowance left. The tick shows time left in this period when a reset is reported.")
    }

    private func countdown(_ seconds: TimeInterval) -> String {
        guard seconds < Double(Int.max) else { return "Later" }
        let minutes = max(1, Int(ceil(seconds / 60)))
        if minutes >= 1440 { return "\(minutes / 1440)d \((minutes % 1440) / 60)h" }
        if minutes >= 60 { return "\(minutes / 60)h \(minutes % 60)m" }
        return "\(minutes)m"
    }
}

// MARK: - Settings

struct SettingsView: View {
    @EnvironmentObject var store: UsageStore
    var shortcutLabel: String?
    @State private var key = ""
    @State private var savedMessage = ""
    @State private var launchAtLogin = false
    @State private var loginMessage = ""
    @AppStorage("apiFiveHourTokenBudget") private var apiSessionBudget = 0
    @AppStorage("apiSevenDayTokenBudget") private var apiWeekBudget = 0
    @State private var sessionBudgetText = ""
    @State private var weekBudgetText = ""
    @State private var budgetNote = ""

    var body: some View {
        Form {
            Section("OpenAI API spending (optional)") {
                Text("For Claude or ChatGPT subscription limits, leave these fields blank.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                SecureField("sk-admin-...", text: $key)
                Text("To track API spending, enter an organisation Admin key with access to usage and costs.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Save to Keychain") {
                        let candidate = key.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard KeychainHelper.isAdminKey(candidate) else {
                            savedMessage = "Enter an organisation Admin key beginning with sk-admin-."
                            return
                        }
                        if KeychainHelper.save(candidate) {
                            savedMessage = "Saved. Fetching…"
                            store.refreshOpenAI()
                        } else { savedMessage = "Could not save to Keychain." }
                    }
                    Button("Clear key") {
                        if KeychainHelper.delete() {
                            key = ""
                            savedMessage = "Cleared."
                            store.refreshOpenAI()
                        } else { savedMessage = "Could not clear the Keychain entry." }
                    }
                }
                if !savedMessage.isEmpty { Text(savedMessage).font(.caption) }
            }
            DisclosureGroup("Personal API token budgets (optional)") {
                Text("Optional. Enter your own token allowances to see a percentage left. Each budget counts input and output tokens across complete hours.")
                    .font(.caption).foregroundStyle(.secondary)
                TextField("5-hour tokens", text: $sessionBudgetText)
                TextField("7-day tokens", text: $weekBudgetText)
                Button("Save budgets") {
                    func budget(_ value: String) -> Int? {
                        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
                        if text.isEmpty { return 0 }
                        guard let count = Int(text), count > 0 else { return nil }
                        return count
                    }
                    guard let session = budget(sessionBudgetText), let week = budget(weekBudgetText) else {
                        budgetNote = "Use positive whole token counts, or leave a field blank to clear it."; return
                    }
                    apiSessionBudget = session; apiWeekBudget = week; budgetNote = "Budgets saved."
                }
                if !budgetNote.isEmpty { Text(budgetNote).font(.caption) }
            }
            Section("General") {
                LabeledContent("Show or hide usage", value: shortcutLabel ?? "Open UsageBar from Finder")
                Toggle("Launch at login", isOn: Binding(
                    get: { launchAtLogin },
                    set: { newValue in
                        do {
                            if newValue { try SMAppService.mainApp.register() }
                            else { try SMAppService.mainApp.unregister() }
                            loginMessage = ""
                        } catch { loginMessage = "Launch-at-login failed: \(error.localizedDescription)" }
                        updateLoginStatus()
                    }
                ))
                if !loginMessage.isEmpty { Text(loginMessage).font(.caption) }
                Text("Update Antigravity runs Google’s official CLI once. Scheduled refreshes read the saved result.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 430, height: 390)
        .onAppear {
            key = KeychainHelper.load() ?? ""
            sessionBudgetText = apiSessionBudget > 0 ? String(apiSessionBudget) : ""
            weekBudgetText = apiWeekBudget > 0 ? String(apiWeekBudget) : ""
            updateLoginStatus()
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func updateLoginStatus() {
        let status = SMAppService.mainApp.status
        launchAtLogin = status == .enabled || status == .requiresApproval
        if status == .requiresApproval {
            loginMessage = "Allow UsageBar in System Settings → General → Login Items."
        }
    }
}
