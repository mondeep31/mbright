import Foundation

/// Diagnostics go to stderr so CLI output (especially `--json`) stays clean; the LaunchAgent sends
/// both streams to the same log file.
func log(_ msg: String) {
    FileHandle.standardError.write(Data((msg + "\n").utf8))
}

struct Modifiers: OptionSet, Hashable {
    let rawValue: Int
    static let ctrl = Modifiers(rawValue: 1)
    static let opt = Modifiers(rawValue: 2)
    static let cmd = Modifiers(rawValue: 4)
    static let shift = Modifiers(rawValue: 8)

    static func named(_ s: String) -> Modifiers? {
        switch s.lowercased() {
        case "ctrl", "control": return .ctrl
        case "opt", "alt", "option": return .opt
        case "cmd", "command": return .cmd
        case "shift": return .shift
        default: return nil
        }
    }
}

/// Logical key identifiers use macOS virtual key codes.
let keyCodes: [String: Int] = [
    "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
    "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
    "up": 126, "down": 125, "left": 123, "right": 124,
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11,
    "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "o": 31, "u": 32, "i": 34, "p": 35,
    "l": 37, "j": 38, "k": 40, "n": 45, "m": 46,
    "1": 18, "2": 19, "3": 20, "4": 21, "5": 23, "6": 22, "7": 26, "8": 28, "9": 25, "0": 29,
]

/// Reverse lookup of `keyCodes`: virtual key code -> logical key name.
let keyNames: [Int: String] = Dictionary(uniqueKeysWithValues: keyCodes.map { ($0.value, $0.key) })

/// Canonical config spelling of a shortcut, e.g. "ctrl+opt+f1".
func keySpec(_ mods: Modifiers, _ code: Int) -> String? {
    guard let key = keyNames[code] else { return nil }
    var parts: [String] = []
    if mods.contains(.ctrl) { parts.append("ctrl") }
    if mods.contains(.opt) { parts.append("opt") }
    if mods.contains(.cmd) { parts.append("cmd") }
    if mods.contains(.shift) { parts.append("shift") }
    return (parts + [key]).joined(separator: "+")
}

/// Human display of a shortcut, e.g. "⌃⌥F1".
func keyLabel(_ mods: Modifiers, _ code: Int) -> String {
    var s = ""
    if mods.contains(.ctrl) { s += "⌃" }
    if mods.contains(.opt) { s += "⌥" }
    if mods.contains(.shift) { s += "⇧" }
    if mods.contains(.cmd) { s += "⌘" }
    let arrows = ["up": "↑", "down": "↓", "left": "←", "right": "→"]
    let name = keyNames[code] ?? "?"
    return s + (arrows[name] ?? name.uppercased())
}

struct Binding {
    let spec: String
    let modifiers: Modifiers
    let keyCode: Int
    let up: Bool
    let target: String
    let step: Int?
}

struct RawBinding: Codable {
    var keys: String?
    var action: String?
    var target: String?
    var step: Int?
}

/// How software dimming is drawn: by scaling the gamma table, or with a black overlay window.
enum DimMethod: String, Codable { case gamma, shade }

struct RawDisplay: Codable {
    var mode: String?     // "auto" (default), "ddc" or "software"
    var method: String?   // "gamma" or "shade"; overrides the top-level softwareMethod
}

struct RawConfig: Codable {
    var step: Int?
    var fineStep: Int?
    var fineModifier: String?
    var bindings: [RawBinding]?
    var menuBar: Bool?
    var softwareMethod: String?           // "gamma" (default) or "shade"
    var extendedDimming: Bool?            // keep dimming in software once a DDC backlight reaches 0
    var extendedSplit: Int?               // slider value (10–40, default 20) where the backlight hits 0
    var displays: [String: RawDisplay]?   // keyed by serial or name substring
}

struct Config {
    var step = 6
    var fineStep = 2
    var fineModifier: Modifiers = .shift
    var bindings: [Binding] = []
    var menuBar = true
}

let defaultConfigJSON = """
{
  "step": 6,
  "fineStep": 2,
  "fineModifier": "shift",
  "bindings": [
    { "keys": "ctrl+f1",          "action": "down", "target": "1" },
    { "keys": "ctrl+f2",          "action": "up",   "target": "1" },
    { "keys": "ctrl+opt+f1",      "action": "down", "target": "2" },
    { "keys": "ctrl+opt+f2",      "action": "up",   "target": "2" },
    { "keys": "ctrl+opt+cmd+f1",  "action": "down", "target": "all" },
    { "keys": "ctrl+opt+cmd+f2",  "action": "up",   "target": "all" },
    { "keys": "ctrl+opt+down",    "action": "down", "target": "mouse" },
    { "keys": "ctrl+opt+up",      "action": "up",   "target": "mouse" }
  ]
}

"""

var configDirectory: URL {
    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/mbright")
}
var configURL: URL { configDirectory.appendingPathComponent("config.json") }

@discardableResult
func ensureDefaultConfig() -> Bool {
    if FileManager.default.fileExists(atPath: configURL.path) { return true }
    do {
        try FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: true)
        try defaultConfigJSON.write(to: configURL, atomically: true, encoding: .utf8)
        return true
    } catch {
        log("could not write default config: \(error)")
        return false
    }
}

func parseKeySpec(_ spec: String) -> (Modifiers, Int)? {
    let parts = spec.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
    guard let keyName = parts.last, let code = keyCodes[keyName] else { return nil }
    var mods: Modifiers = []
    for p in parts.dropLast() {
        guard let m = Modifiers.named(p) else { return nil }
        mods.insert(m)
    }
    return (mods, code)
}

func loadRawConfig() -> RawConfig {
    ensureDefaultConfig()
    do {
        return try JSONDecoder().decode(RawConfig.self, from: Data(contentsOf: configURL))
    } catch {
        log("config error (\(configURL.path)): \(error). Using built-in defaults.")
        return try! JSONDecoder().decode(RawConfig.self, from: Data(defaultConfigJSON.utf8))
    }
}

/// Writes the config pretty-printed with sorted keys. Returns false (and logs) on failure.
@discardableResult
func saveConfig(_ raw: RawConfig) -> Bool {
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    do {
        try FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: true)
        try (enc.encode(raw) + Data("\n".utf8)).write(to: configURL, options: .atomic)
        return true
    } catch {
        log("could not save config: \(error)")
        return false
    }
}

func loadConfig() -> Config {
    let raw = loadRawConfig()
    var cfg = Config()
    if let s = raw.step, s > 0 { cfg.step = s }
    if let s = raw.fineStep, s > 0 { cfg.fineStep = s }
    if let m = raw.fineModifier {
        if m.lowercased() == "none" { cfg.fineModifier = [] }
        else if let mod = Modifiers.named(m) { cfg.fineModifier = mod }
        else { log("config: unknown fineModifier '\(m)', using shift") }
    }
    if let m = raw.menuBar { cfg.menuBar = m }
    for (i, b) in (raw.bindings ?? []).enumerated() {
        guard let keys = b.keys, let (mods, code) = parseKeySpec(keys) else {
            log("config: skipping binding #\(i + 1): invalid keys '\(b.keys ?? "<missing>")'"); continue
        }
        guard let action = b.action?.lowercased(), action == "up" || action == "down" else {
            log("config: skipping binding '\(keys)': action must be 'up' or 'down'"); continue
        }
        guard let target = b.target, !target.isEmpty else {
            log("config: skipping binding '\(keys)': missing target"); continue
        }
        cfg.bindings.append(Binding(spec: keys, modifiers: mods, keyCode: code, up: action == "up", target: target, step: b.step))
    }
    return cfg
}

/// The config entry for a display: serial exact first, then case-insensitive name substring.
private func displayEntry(serial: String?, name: String, in raw: RawConfig) -> RawDisplay? {
    let all = raw.displays ?? [:]
    return serial.flatMap { all[$0] } ?? all.first { name.lowercased().contains($0.key.lowercased()) }?.value
}

/// The configured mode override for a display; nil means auto.
func modeOverride(serial: String?, name: String, in raw: RawConfig) -> Display.Mode? {
    switch displayEntry(serial: serial, name: name, in: raw)?.mode?.lowercased() {
    case "ddc": return .ddc
    case "software": return .software
    default: return nil
    }
}

/// How a display is dimmed in software: its own setting, else the top-level one, else gamma.
func dimMethod(serial: String?, name: String, in raw: RawConfig) -> DimMethod {
    DimMethod(rawValue: (displayEntry(serial: serial, name: name, in: raw)?.method ?? raw.softwareMethod ?? "").lowercased()) ?? .gamma
}

func printConfigPath() -> Never {
    ensureDefaultConfig()
    print(configURL.path)
    let cfg = loadConfig()
    FileHandle.standardError.write("\(cfg.bindings.count) valid binding(s)\n".data(using: .utf8)!)
    exit(0)
}
