// Software dimming through the display's gamma table, for monitors whose DDC link is blocked.
// Gamma only lasts while the owning process lives, so only the daemon applies it.
import CoreGraphics
import Foundation

enum SoftwareDimmer {
    /// Light output at 0%, as a fraction of full: roughly what a monitor backlight gives at 0,
    /// so the screen dims like a backlight instead of going black.
    static let minLuminance = 0.12
    /// Typical display gamma: light output ≈ signal^2.2.
    private static let displayGamma = 2.2

    /// Signal scale for a slider value. The slider maps linearly to *light*, like a backlight;
    /// scaling the signal linearly would make 50% look like ~30% and 0% almost black.
    static func signalFactor(_ percent: Int) -> Double {
        let luminance = minLuminance + (1 - minLuminance) * Double(percent) / 100
        return pow(luminance, 1 / displayGamma)
    }
    /// Set by the daemon; other processes route software brightness through IPC.
    static var isDaemon = false

    private static var stateURL: URL { configDirectory.appendingPathComponent("state.json") }
    private static var state: [String: Int] = {
        (try? JSONDecoder().decode([String: Int].self, from: Data(contentsOf: stateURL))) ?? [:]
    }()
    private static var applied = Set<CGDirectDisplayID>()

    private static func key(_ d: Display) -> String { d.serial ?? String(format: "%04x-%04x", d.vendor, d.model) }

    static func value(for d: Display) -> Int { state[key(d)] ?? 100 }

    @discardableResult
    static func set(_ d: Display, _ percent: Int) -> Bool {
        let p = max(0, min(100, percent))
        state[key(d)] = p
        if let data = try? JSONEncoder().encode(state) { try? data.write(to: stateURL, options: .atomic) }
        return apply(d.cgID, p)
    }

    @discardableResult
    private static func apply(_ id: CGDirectDisplayID, _ percent: Int) -> Bool {
        let f = Float(signalFactor(percent))
        applied.insert(id)
        return CGSetDisplayTransferByFormula(id, 0, f, 1, 0, f, 1, 0, f, 1) == .success
    }

    /// Re-applies saved values to software displays (macOS resets gamma on reconfiguration and wake)
    /// and resets displays that left software mode.
    static func sync(_ displays: [Display]) {
        for d in displays where d.mode == .software { apply(d.cgID, value(for: d)) }
        for id in applied where !displays.contains(where: { $0.cgID == id && $0.mode == .software }) {
            apply(id, 100)
            applied.remove(id)
        }
    }

    static func restoreAll() { CGDisplayRestoreColorSyncSettings() }
}
