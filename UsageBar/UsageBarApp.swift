import SwiftUI
import Carbon.HIToolbox

@main
struct UsageBarApp: App {
    @NSApplicationDelegateAdaptor(UsageBarDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            UsageDashboard(shortcutLabel: delegate.shortcutLabel)
                .environmentObject(delegate.store)
                .onAppear { delegate.store.reloadClaudePlan() }
        } label: {
            UsageMenuLabel(store: delegate.store)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(shortcutLabel: delegate.shortcutLabel)
                .environmentObject(delegate.store)
        }
    }
}

private struct DashboardHeight: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct UsageDashboard: View {
    let shortcutLabel: String?
    var onPanelHeight: ((CGFloat) -> Void)?
    @State private var naturalHeight: CGFloat = 520

    var body: some View {
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let available = max(200, (screen?.visibleFrame.height ?? 730) - 30)
        ScrollView {
            ContentView(inUsageWindow: onPanelHeight != nil, shortcutLabel: shortcutLabel)
                .fixedSize(horizontal: false, vertical: true)
                .background(GeometryReader { geometry in
                    Color.clear.preference(key: DashboardHeight.self, value: geometry.size.height)
                })
        }
        .frame(width: 380, height: onPanelHeight == nil ? min(naturalHeight, available) : nil)
        .onPreferenceChange(DashboardHeight.self) { measured in
            guard measured > 0 else { return }
            let height = ceil(measured)
            naturalHeight = height
            onPanelHeight?(height)
        }
    }
}

private struct UsageMenuLabel: View {
    @ObservedObject var store: UsageStore

    var body: some View {
        Text("\(Image(systemName: "chart.bar")) \(store.menuBarLabel)")
            .accessibilityLabel(Text(store.menuBarLabel))
    }
}

@MainActor
final class UsageBarDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    let store = UsageStore()
    @Published private(set) var shortcutLabel: String?
    private var panel: NSPanel?
    private var dashboardHeight: CGFloat = 520
    private var hotKey: EventHotKeyRef?
    private var eventHandler: EventHandlerRef?
    nonisolated private static let hotKeyID = EventHotKeyID(signature: 0x55424152, id: 1) // UBAR

    func applicationDidFinishLaunching(_ notification: Notification) {
        registerShortcut()
        let event = NSAppleEventManager.shared().currentAppleEvent
        let reason = event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue
        if reason != keyAELaunchedAsLogInItem && reason != keyAELaunchedAsServiceItem {
            DispatchQueue.main.async { [weak self] in self?.showUsage() }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showUsage()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        AntigravityCLI.stopOnQuit()
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let eventHandler { RemoveEventHandler(eventHandler) }
    }

    private func registerShortcut() {
        let target = GetApplicationEventTarget()
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(target, { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let result = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                           EventParamType(typeEventHotKeyID), nil,
                                           MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard result == noErr, id.signature == UsageBarDelegate.hotKeyID.signature,
                  id.id == UsageBarDelegate.hotKeyID.id else { return OSStatus(eventNotHandledErr) }
            let delegate = Unmanaged<UsageBarDelegate>.fromOpaque(context).takeUnretainedValue()
            Task { @MainActor in delegate.toggleUsage() }
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &eventHandler)
        guard status == noErr else { return }

        let choices = [(controlKey | cmdKey, "⌃⌘U"), (controlKey | optionKey | cmdKey, "⌃⌥⌘U")]
        for (modifiers, label) in choices {
            let result = RegisterEventHotKey(UInt32(kVK_ANSI_U), UInt32(modifiers), Self.hotKeyID,
                                             target, OptionBits(kEventHotKeyExclusive), &hotKey)
            if result == noErr {
                shortcutLabel = label
                return
            }
        }
    }

    private func toggleUsage() {
        if let panel, panel.isVisible && panel.isOnActiveSpace {
            panel.orderOut(nil)
        } else {
            showUsage()
        }
    }

    private func showUsage() {
        store.reloadClaudePlan()
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let window: NSPanel
        if let panel {
            window = panel
        } else {
            let content = UsageDashboard(shortcutLabel: shortcutLabel) { [weak self] height in
                guard let self else { return }
                self.dashboardHeight = height
                if let panel = self.panel { self.fit(panel, to: panel.screen ?? NSScreen.main) }
            }
            .environmentObject(store)
            let host = NSHostingController(rootView: content)
            window = UsagePanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 555),
                                styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.title = "UsageBar"
            window.isReleasedWhenClosed = false
            window.hidesOnDeactivate = false
            window.level = .floating
            window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            window.contentViewController = host
            window.contentMinSize = NSSize(width: 380, height: 200)
            window.contentMaxSize = NSSize(width: 380, height: CGFloat.greatestFiniteMagnitude)
            panel = window
        }
        if !window.isVisible || !window.isOnActiveSpace {
            fit(window, to: screen)
            if let frame = screen?.visibleFrame {
                window.setFrameOrigin(NSPoint(x: frame.midX - window.frame.width / 2,
                                              y: frame.midY - window.frame.height / 2))
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func fit(_ window: NSPanel, to screen: NSScreen?) {
        guard let available = screen?.visibleFrame else { return }
        var frame = window.frame
        let wanted = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: 380, height: dashboardHeight))
        let height = min(wanted.height, available.height - 8)
        guard abs(frame.height - height) > 0.5 else { return }
        frame.origin.y = max(available.minY, min(frame.maxY, available.maxY) - height)
        frame.size.height = height
        window.setFrame(frame, display: true)
    }
}

private final class UsagePanel: NSPanel {
    override func cancelOperation(_ sender: Any?) { orderOut(sender) }
}
