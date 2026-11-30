// Software dimming for monitors whose DDC link is blocked: either by scaling the display's gamma
// table (its calibrated table is scaled, not replaced, so the colour profile survives) or with a
// black overlay (Shade). Gamma only lasts while the owning process lives, so only the daemon applies it.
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
    static func signalFactor(_ percent: Int) -> Double { pow(luminance(percent), 1 / displayGamma) }

    /// Light output for a slider value, as a fraction of full.
    private static func luminance(_ percent: Int) -> Double { minLuminance + (1 - minLuminance) * Double(percent) / 100 }
    /// Set by the daemon; other processes route software brightness through IPC.
    static var isDaemon = false

    private static var stateURL: URL { configDirectory.appendingPathComponent("state.json") }
    private static var state: [String: Int] = {
        (try? JSONDecoder().decode([String: Int].self, from: Data(contentsOf: stateURL))) ?? [:]
    }()
    private static var applied: [CGDirectDisplayID: DimMethod] = [:]

    /// A display's transfer table at full brightness: what `apply` scales.
    private struct Ramp { var r, g, b: [CGGammaValue] }
    private static var baselines: [CGDirectDisplayID: Ramp] = [:]

    private static func capture(_ id: CGDirectDisplayID) -> Ramp? {
        var ramp = Ramp(r: [CGGammaValue](repeating: 0, count: 256), g: [CGGammaValue](repeating: 0, count: 256), b: [CGGammaValue](repeating: 0, count: 256))
        var count: UInt32 = 0
        guard CGGetDisplayTransferByTable(id, 256, &ramp.r, &ramp.g, &ramp.b, &count) == .success, count > 0 else { return nil }
        return Ramp(r: Array(ramp.r.prefix(Int(count))), g: Array(ramp.g.prefix(Int(count))), b: Array(ramp.b.prefix(Int(count))))
    }

    private static func key(_ d: Display) -> String { d.serial ?? String(format: "%04x-%04x", d.vendor, d.model) }

    static func value(for d: Display) -> Int { state[key(d)] ?? 100 }

    @discardableResult
    static func set(_ d: Display, _ percent: Int) -> Bool {
        let p = max(0, min(100, percent))
        state[key(d)] = p
        if let data = try? JSONEncoder().encode(state) { try? data.write(to: stateURL, options: .atomic) }
        return apply(d, p)
    }

    @discardableResult
    private static func apply(_ d: Display, _ percent: Int) -> Bool {
        applied[d.cgID] = d.method
        if d.method == .shade {
            Shade.set(d.cgID, alpha: percent >= 100 ? 0 : 1 - luminance(percent))  // an overlay attenuates light linearly
            return true
        }
        let id = d.cgID, f = Float(signalFactor(percent))
        guard let b = baselines[id] else { return CGSetDisplayTransferByFormula(id, 0, f, 1, 0, f, 1, 0, f, 1) == .success }
        return CGSetDisplayTransferByTable(id, UInt32(b.r.count), b.r.map { $0 * f }, b.g.map { $0 * f }, b.b.map { $0 * f }) == .success
    }

    /// Re-applies saved values to software displays (macOS resets gamma on reconfiguration and wake)
    /// and clears displays that left software mode or switched method. Baselines are read right after
    /// a ColorSync reset, so they never include a previous dim (we own every software dim).
    static func sync(_ displays: [Display]) {
        let soft = displays.filter { $0.mode == .software }
        let gamma = soft.filter { $0.method == .gamma }
        if !gamma.isEmpty || applied.values.contains(.gamma) { CGDisplayRestoreColorSyncSettings() }
        baselines.removeAll()
        for d in gamma { baselines[d.cgID] = capture(d.cgID) }
        for (id, method) in applied where soft.first(where: { $0.cgID == id })?.method != method {
            if method == .shade { Shade.set(id, alpha: 0) }
            applied[id] = nil
        }
        for d in soft { apply(d, value(for: d)) }
    }

    static func restoreAll() { CGDisplayRestoreColorSyncSettings() }
}
