import AppKit
import ApplicationServices
import Combine
import SwiftUI

private let daemonLabel = "com.mbright.daemon"

// MARK: Model

private struct Slot: Identifiable {
    let title: String
    let target: String
    let up: Bool
    var id: String { "\(target):\(up ? "up" : "down")" }
}

private let slots: [Slot] = [
    Slot(title: "Monitor 1 darker", target: "1", up: false), Slot(title: "Monitor 1 brighter", target: "1", up: true),
    Slot(title: "Monitor 2 darker", target: "2", up: false), Slot(title: "Monitor 2 brighter", target: "2", up: true),
    Slot(title: "All displays darker", target: "all", up: false), Slot(title: "All displays brighter", target: "all", up: true),
    Slot(title: "Display under mouse darker", target: "mouse", up: false), Slot(title: "Display under mouse brighter", target: "mouse", up: true),
]

/// Edits a copy of the config file; every change is written back and the daemon reloads it.
/// View state lives here as @Published properties rather than SwiftUI @State: on the macOS 27 SDK
/// @State is a macro whose plugin ships only with Xcode, so it can't build with the Command Line Tools.
private final class SettingsModel: ObservableObject {
    @Published var raw = loadRawConfig()
    @Published var launchAtLogin = launchAtLoginEnabled()
    @Published var trusted = AXIsProcessTrusted()
    @Published var displays = BrightnessController.shared.snapshot()

    func refreshDisplayList() { displays = BrightnessController.shared.snapshot() }

    func save() {
        saveConfig(raw)
        reloadConfig()
    }

    /// Edits a display's config entry (keyed by serial or name), dropping it once it is empty, then re-detects displays.
    private func edit(_ d: Display, _ change: (inout RawDisplay) -> Void) {
        let key = d.serial ?? d.name
        var all = raw.displays ?? [:]
        var entry = all[key] ?? RawDisplay()
        change(&entry)
        all[key] = entry.mode == nil && entry.method == nil ? nil : entry
        raw.displays = all.isEmpty ? nil : all
        saveAndRefresh()
    }

    /// Writes a per-display mode override ("auto", "ddc" or "software").
    func setMode(_ mode: String, for d: Display) { edit(d) { $0.mode = mode == "auto" ? nil : mode } }

    /// Writes a per-display software dimming method ("auto", "gamma" or "shade").
    func setMethod(_ method: String, for d: Display) { edit(d) { $0.method = method == "auto" ? nil : method } }

    /// Saves, and re-detects displays for settings that change how they are dimmed.
    func saveAndRefresh() {
        save()
        BrightnessController.shared.refreshDisplays(reason: "settings", wait: true)
    }

    private func isAction(_ b: RawBinding, _ slot: Slot) -> Bool {
        b.target?.lowercased() == slot.target && b.action?.lowercased() == (slot.up ? "up" : "down")
    }

    /// Index of the binding that fills a slot (the first match).
    private func index(of slot: Slot) -> Int? { (raw.bindings ?? []).firstIndex { isAction($0, slot) } }

    func label(for slot: Slot) -> String? {
        guard let i = index(of: slot), let keys = raw.bindings?[i].keys, let (mods, code) = parseKeySpec(keys) else { return nil }
        return keyLabel(mods, code)
    }

    /// Returns false when another binding already uses the combination.
    func set(_ slot: Slot, _ mods: Modifiers, _ code: Int) -> Bool {
        guard let spec = keySpec(mods, code) else { return false }
        let own = index(of: slot)
        for (i, b) in (raw.bindings ?? []).enumerated() where i != own {
            if let keys = b.keys, let (m, c) = parseKeySpec(keys), m == mods, c == code { return false }
        }
        if let own { raw.bindings?[own].keys = spec }
        else { raw.bindings = (raw.bindings ?? []) + [RawBinding(keys: spec, action: slot.up ? "up" : "down", target: slot.target, step: nil)] }
        save()
        return true
    }

    func clear(_ slot: Slot) {
        guard let i = index(of: slot) else { return }
        raw.bindings?.remove(at: i)
        save()
    }

    /// Bindings that do not fill a slot (other targets, extra bindings for a slot, invalid ones).
    var custom: [RawBinding] {
        let all = raw.bindings ?? []
        let used = Set(slots.compactMap { index(of: $0) })
        return all.enumerated().filter { !used.contains($0.offset) }.map(\.element)
    }

    func restoreDefaults() {
        let defaults = (try? JSONDecoder().decode(RawConfig.self, from: Data(defaultConfigJSON.utf8)))?.bindings ?? []
        let used = Set(slots.compactMap { index(of: $0) })
        let kept = (raw.bindings ?? []).enumerated().filter { !used.contains($0.offset) }.map(\.element)
        raw.bindings = defaults + kept
        save()
    }
}

// MARK: Shortcut recorder

private final class RecorderButton: NSButton {
    var current = ""
    var onRecord: ((Modifiers, Int) -> Bool)?
    var onClear: (() -> Void)?
    private var monitor: Any?
    private var resignObserver: Any?
    private var recording = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        bezelStyle = .rounded
        target = self
        action = #selector(toggle)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let obs = resignObserver { NotificationCenter.default.removeObserver(obs); resignObserver = nil }
        guard let window else { stop(); return }
        resignObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
            self?.stop()
        }
    }

    func refresh() { title = recording ? "Type shortcut…" : (current.isEmpty ? "Record" : current) }

    @objc private func toggle() { recording ? stop() : start() }

    private func start() {
        recording = true
        hotkeysPaused = true
        window?.makeFirstResponder(self)
        refresh()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .systemDefined]) { [weak self] e in
            self?.handle(e) ?? e
        }
    }

    private func stop() {
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
        if recording { recording = false; hotkeysPaused = false; refresh() }
    }

    private func handle(_ e: NSEvent) -> NSEvent? {
        var code: Int
        if e.type == .systemDefined {
            guard e.subtype.rawValue == 8 else { return e }
            let nxKey = (e.data1 & 0xFFFF0000) >> 16
            switch nxKey {
            case 3: code = 122 // brightness down -> F1
            case 2: code = 120 // brightness up -> F2
            default: return e
            }
            if ((e.data1 & 0xFF00) >> 8) != 0xA { return nil }
        } else {
            code = Int(e.keyCode)
            if code == 53 { stop(); return nil }                  // Esc cancels
            if code == 51 || code == 117 { onClear?(); stop(); return nil }  // Delete clears
        }
        var mods: Modifiers = []
        let f = e.modifierFlags
        if f.contains(.control) { mods.insert(.ctrl) }
        if f.contains(.option) { mods.insert(.opt) }
        if f.contains(.command) { mods.insert(.cmd) }
        if f.contains(.shift) { mods.insert(.shift) }
        guard keyNames[code] != nil, !mods.isDisjoint(with: [.ctrl, .opt, .cmd]) else { NSSound.beep(); return nil }
        if onRecord?(mods, code) != true { NSSound.beep() }
        stop()
        return nil
    }

    deinit {
        if let m = monitor { NSEvent.removeMonitor(m) }
        if let obs = resignObserver { NotificationCenter.default.removeObserver(obs) }
        if recording { hotkeysPaused = false }
    }
}

private struct ShortcutRecorder: NSViewRepresentable {
    let label: String
    let onRecord: (Modifiers, Int) -> Bool
    let onClear: () -> Void

    func makeNSView(context: Context) -> RecorderButton { RecorderButton(frame: .zero) }
    func updateNSView(_ v: RecorderButton, context: Context) {
        v.current = label
        v.onRecord = onRecord
        v.onClear = onClear
        v.refresh()
    }
}

// MARK: Tabs

private func launchAtLoginEnabled() -> Bool {
    let r = run("/bin/launchctl", ["print-disabled", "gui/\(getuid())"])
    return !r.out.contains("\"\(daemonLabel)\" => disabled")
}

private struct GeneralTab: View {
    @ObservedObject var model: SettingsModel
    private let timer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    private var fineChoice: SwiftUI.Binding<String> {
        SwiftUI.Binding(get: { (model.raw.fineModifier ?? "shift").lowercased() },
                set: { model.raw.fineModifier = $0; model.save() })
    }

    private var methodChoice: SwiftUI.Binding<String> {
        SwiftUI.Binding(get: { (model.raw.softwareMethod ?? "gamma").lowercased() },
                set: { model.raw.softwareMethod = $0; model.saveAndRefresh() })
    }

    private var split: SwiftUI.Binding<Int> {
        SwiftUI.Binding(get: { model.raw.extendedSplit ?? 20 }, set: { model.raw.extendedSplit = $0; model.saveAndRefresh() })
    }

    var body: some View {
        Form {
            Section {
                Stepper("Step size: \(model.raw.step ?? 6)%", value: SwiftUI.Binding(get: { model.raw.step ?? 6 }, set: { model.raw.step = $0; model.save() }), in: 1...25)
                Stepper("Fine step: \(model.raw.fineStep ?? 2)%", value: SwiftUI.Binding(get: { model.raw.fineStep ?? 2 }, set: { model.raw.fineStep = $0; model.save() }), in: 1...10)
                Picker("Fine-step modifier", selection: fineChoice) {
                    Text("Shift").tag("shift")
                    Text("Option").tag("opt")
                    Text("Command").tag("cmd")
                    Text("None").tag("none")
                }
            }
            Section("Dimming without DDC") {
                Picker("Software dimming method", selection: methodChoice) {
                    Text("Gamma: keeps colour calibration").tag("gamma")
                    Text("Shade: works with Night Shift and HDR").tag("shade")
                }
                Toggle("Extended dimming below the backlight minimum", isOn: SwiftUI.Binding(get: { model.raw.extendedDimming ?? false }, set: { model.raw.extendedDimming = $0; model.saveAndRefresh() }))
                if model.raw.extendedDimming == true {
                    Stepper("Backlight reaches 0 at slider \(split.wrappedValue)%", value: split, in: 10...40)
                }
            }
            Section {
                Toggle("Launch at login", isOn: SwiftUI.Binding(get: { model.launchAtLogin }, set: { on in
                    run("/bin/launchctl", [on ? "enable" : "disable", "gui/\(getuid())/\(daemonLabel)"])
                    model.launchAtLogin = launchAtLoginEnabled()
                }))
                LabeledContent("Accessibility (needed for hotkeys)") {
                    if model.trusted {
                        Label("Granted", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    } else {
                        Button("Open Accessibility Settings") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onReceive(timer) { _ in model.trusted = AXIsProcessTrusted() }
    }
}

private struct ShortcutsTab: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            Section("Monitors are numbered left to right; each shortcut needs at least one of ⌃ ⌥ ⌘") {
                ForEach(slots) { slot in
                    LabeledContent(slot.title) {
                        HStack(spacing: 6) {
                            ShortcutRecorder(label: model.label(for: slot) ?? "",
                                             onRecord: { model.set(slot, $0, $1) },
                                             onClear: { model.clear(slot) })
                                .frame(width: 130)
                            Button { model.clear(slot) } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.borderless)
                                .help("Clear shortcut")
                                .disabled(model.label(for: slot) == nil)
                        }
                    }
                }
                Button("Restore Defaults") { model.restoreDefaults() }
            }
            if !model.custom.isEmpty {
                Section("Custom (from config file)") {
                    ForEach(Array(model.custom.enumerated()), id: \.offset) { _, b in
                        LabeledContent(b.keys ?? "?", value: "\(b.action ?? "?") \(b.target ?? "?")")
                    }
                    Button("Open config file…") { NSWorkspace.shared.open(configURL) }
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct DisplaysTab: View {
    @ObservedObject var model: SettingsModel

    private func modeText(_ d: Display) -> String {
        switch d.mode {
        case .builtIn: return "Built-in"
        case .ddc: return "DDC (backlight)"
        case .software: return d.ddcAvailable ? "Software dimming" : "Software dimming (adapter blocks DDC)"
        }
    }

    private func override(_ d: Display) -> SwiftUI.Binding<String> {
        SwiftUI.Binding {
            modeOverride(serial: d.serial, name: d.name, in: model.raw).map { $0 == .ddc ? "ddc" : "software" } ?? "auto"
        } set: { v in
            model.setMode(v, for: d)
            model.refreshDisplayList()
        }
    }

    private func methodOverride(_ d: Display) -> SwiftUI.Binding<String> {
        SwiftUI.Binding {
            (model.raw.displays?[d.serial ?? d.name]?.method ?? "auto").lowercased()
        } set: { v in
            model.setMethod(v, for: d)
            model.refreshDisplayList()
        }
    }

    var body: some View {
        Form {
            Section("Monitor numbers go left → right by screen arrangement.") {
                ForEach(model.displays, id: \.cgID) { d in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(d.index)  \(d.name)").font(.headline)
                        Text(d.isBuiltIn ? "Built-in" : (d.connection?.summary ?? "unknown connection")).foregroundStyle(.secondary)
                        Text("Mode: \(modeText(d))\(d.usesSoftware ? " · \(d.method.rawValue)" : "")   Serial: \(d.serial ?? "–")")
                            .font(.caption).foregroundStyle(.secondary)
                        if !d.isBuiltIn {
                            Picker("Dimming", selection: override(d)) {
                                Text("Auto").tag("auto")
                                Text("DDC").tag("ddc")
                                Text("Software").tag("software")
                            }
                            .pickerStyle(.segmented)
                            Picker("Software method", selection: methodOverride(d)) {
                                Text("Default").tag("auto")
                                Text("Gamma").tag("gamma")
                                Text("Shade").tag("shade")
                            }
                            .pickerStyle(.segmented)
                        }
                    }
                }
                Button("Refresh") { model.refreshDisplayList() }
            }
        }
        .formStyle(.grouped)
        .onAppear { model.refreshDisplayList() }
    }
}

// MARK: Window

final class SettingsWindow {
    static let shared = SettingsWindow()
    private var window: NSWindow?

    private func tab<V: View>(_ label: String, _ symbol: String, _ view: V) -> NSTabViewItem {
        let host = NSHostingController(rootView: view)
        host.sizingOptions = []
        host.preferredContentSize = NSSize(width: 520, height: 500)
        let item = NSTabViewItem(viewController: host)
        item.label = label
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        return item
    }

    private func make() -> NSWindow {
        let model = SettingsModel()
        let tabs = NSTabViewController()
        tabs.tabStyle = .toolbar
        tabs.addTabViewItem(tab("General", "gearshape", GeneralTab(model: model)))
        tabs.addTabViewItem(tab("Shortcuts", "keyboard", ShortcutsTab(model: model)))
        tabs.addTabViewItem(tab("Displays", "display", DisplaysTab(model: model)))
        let w = NSWindow(contentViewController: tabs)
        w.styleMask = [.titled, .closable]
        w.toolbarStyle = .preference
        w.title = "mbright Settings"
        w.isReleasedWhenClosed = false
        w.setContentSize(NSSize(width: 520, height: 500))
        w.center()
        return w
    }

    func show() {
        if window == nil { window = make() }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
