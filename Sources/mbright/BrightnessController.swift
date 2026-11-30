import CoreGraphics
import Foundation

let ddcQueue = DispatchQueue(label: "mbright.ddc")

/// Runs `f` on the main thread, also while a menu is open (event tracking mode).
func onMain(_ f: @escaping () -> Void) { RunLoop.main.perform(inModes: [.common], block: f) }

/// Owns the display list, the brightness cache and write coalescing for hotkeys and the menu.
/// `displayList` and `cache` are only touched on `ddcQueue`; callbacks fire on the main thread.
final class BrightnessController {
    static let shared = BrightnessController()

    var verbose = false
    var onChange: ((CGDirectDisplayID, Int) -> Void)?
    var onDisplaysChanged: (([Display]) -> Void)?

    private var displayList: [Display] = []
    private var cache: [CGDirectDisplayID: (value: Int, at: Date)] = [:]

    // Coalescing of pending work. Guarded by lock.
    private struct Pending { var delta: Int; var point: CGPoint }
    private let lock = NSLock()
    private var pending: [String: Pending] = [:]
    private var latest: [CGDirectDisplayID: Int] = [:]
    private var drainScheduled = false

    private func vlog(_ s: String) { if verbose { log(s) } }

    func snapshot() -> [Display] { ddcQueue.sync { displayList } }

    func refreshDisplays(reason: String? = nil, wait: Bool = false) {
        let work = {
            self.displayList = DisplayManager.list()
            self.cache.removeAll()
            SoftwareDimmer.sync(self.displayList)
            // A lit backlight means no software dim; drop a stale one left from when the display was software-dimmed.
            for d in self.displayList where d.extendedSplit.map({ (d.getBrightness() ?? 0) > $0 }) == true { SoftwareDimmer.set(d, 100) }
            let list = self.displayList
            if let reason { log("displays refreshed (\(reason)): \(list.count) found") }
            for d in list where !d.isBuiltIn { log("display \(d.index) \(d.name): framebuffer match score \(d.matchScore), \(d.mode.rawValue)") }
            onMain { self.onDisplaysChanged?(list) }
        }
        if wait { ddcQueue.sync(execute: work) } else { ddcQueue.async(execute: work) }
    }

    /// Synchronous get/set for IPC clients. Run on `ddcQueue`, so cache and menu sync stay correct.
    func value(cgID: CGDirectDisplayID) -> Int? {
        ddcQueue.sync { displayList.first { $0.cgID == cgID }.flatMap { current($0) } }
    }

    func apply(cgID: CGDirectDisplayID, value: Int) -> Int? {
        ddcQueue.sync {
            let v = max(0, min(100, value))
            return displayList.first { $0.cgID == cgID }.flatMap { write($0, v) ? v : nil }
        }
    }

    private func current(_ d: Display, maxAge: TimeInterval = 10) -> Int? {
        // The built-in panel also changes outside mbright (F1/F2, auto-brightness) and reads are cheap.
        if d.isBuiltIn { return d.getBrightness() }
        if let c = cache[d.cgID], Date().timeIntervalSince(c.at) < maxAge { return c.value }
        guard let v = d.getBrightness() else { return nil }
        cache[d.cgID] = (v, Date())
        return v
    }

    private func write(_ d: Display, _ value: Int) -> Bool {
        if d.setBrightness(value) {
            cache[d.cgID] = (value, Date())
            onMain { self.onChange?(d.cgID, value) }
            return true
        }
        cache[d.cgID] = nil
        log("display \(d.index) \(d.name): write FAILED")
        return false
    }

    /// Reads every controllable display (cached values under 2 s old are reused); calls back on main.
    func refreshValues(_ completion: @escaping ([CGDirectDisplayID: Int?]) -> Void) {
        ddcQueue.async {
            var out: [CGDirectDisplayID: Int?] = [:]
            for d in self.displayList where d.canControl { out[d.cgID] = self.current(d, maxAge: 2) }
            onMain { completion(out) }
        }
    }

    // MARK: Slider path: only the latest value per display is written, one write at a time.

    func set(cgID: CGDirectDisplayID, value: Int) {
        lock.lock()
        latest[cgID] = max(0, min(100, value))
        let schedule = !drainScheduled
        drainScheduled = true
        lock.unlock()
        if schedule { ddcQueue.async { self.drain() } }
    }

    // MARK: Hotkey path

    func adjust(target: String, delta: Int, point: CGPoint) {
        lock.lock()
        // The mouse target keys on the display under the pointer, so coalescing stays per-display.
        var key = target
        if target.lowercased() == "mouse" {
            var id: CGDirectDisplayID = 0; var n: UInt32 = 0
            CGGetDisplaysWithPoint(point, 1, &id, &n)
            key = "mouse:\(id)"
        }
        var p = pending[key] ?? Pending(delta: 0, point: point)
        p.delta += delta
        p.point = point
        pending[key] = p
        let schedule = !drainScheduled
        drainScheduled = true
        lock.unlock()
        if schedule { ddcQueue.async { self.drain() } }
    }

    private func targets(for target: String, at point: CGPoint) -> [Display] {
        if target.lowercased() == "mouse" {
            var id: CGDirectDisplayID = 0
            var n: UInt32 = 0
            CGGetDisplaysWithPoint(point, 1, &id, &n)
            guard n > 0 else { return [] }
            // A mirrored display is represented by its primary.
            let primary = CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay ? CGDisplayMirrorsDisplay(id) : id
            return displayList.filter { $0.cgID == primary }
        }
        return resolve(target, in: displayList)
    }

    private func drain() {
        lock.lock()
        let work = pending, sets = latest
        pending.removeAll()
        latest.removeAll()
        drainScheduled = false
        lock.unlock()
        for (id, v) in sets {
            guard let d = displayList.first(where: { $0.cgID == id }), d.canControl else { continue }
            if write(d, v) { vlog("display \(d.index) \(d.name): slider -> \(v)%") }
        }
        for (target, p) in work {
            let ds = targets(for: target, at: p.point).filter { $0.canControl }
            if ds.isEmpty { log("no controllable display for target '\(target)'"); continue }
            for d in ds {
                guard let cur = current(d) else { log("display \(d.index): could not read brightness"); continue }
                let next = max(0, min(100, cur + p.delta))
                if next == cur { vlog("display \(d.index) \(d.name): already \(cur)%"); continue }
                if write(d, next) { vlog("display \(d.index) \(d.name): \(cur)% -> \(next)%") }
            }
        }
    }
}
