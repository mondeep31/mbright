import AppKit
import CoreGraphics
import Foundation
import IOKit

// Built-in panel brightness via the private DisplayServices framework (what F1/F2 use).
private let displayServices = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
private typealias GetBrightnessFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
private typealias SetBrightnessFn = @convention(c) (CGDirectDisplayID, Float) -> Int32
private let dsGet = dlsym(displayServices, "DisplayServicesGetBrightness").map { unsafeBitCast($0, to: GetBrightnessFn.self) }
private let dsSet = dlsym(displayServices, "DisplayServicesSetBrightness").map { unsafeBitCast($0, to: SetBrightnessFn.self) }

final class Display {
    enum Mode: String, Codable { case builtIn = "builtin", ddc, software }

    let cgID: CGDirectDisplayID
    let index: Int            // 0 = built-in, 1... = externals left→right
    let name: String
    let isBuiltIn: Bool
    let vendor: UInt32
    let model: UInt32
    let serial: String?
    let ddc: DDCService?
    let mode: Mode
    let ddcAvailable: Bool    // a DDC service exists and answers
    let connection: Connection?
    let method: DimMethod     // how software dimming is drawn
    let extendedSplit: Int?   // DDC display with extended dimming: the slider value where the backlight reaches 0
    let matchScore: Int       // how confidently a framebuffer (and so a DDC channel) was paired; 0 = none
    private var ddcMax: Int?  // cached after the first successful read

    init(cgID: CGDirectDisplayID, index: Int, name: String, isBuiltIn: Bool, vendor: UInt32, model: UInt32,
         serial: String?, ddc: DDCService?, mode: Mode, ddcAvailable: Bool, connection: Connection?, method: DimMethod = .gamma, extendedSplit: Int? = nil, matchScore: Int = 0) {
        self.cgID = cgID; self.index = index; self.name = name; self.isBuiltIn = isBuiltIn
        self.vendor = vendor; self.model = model; self.serial = serial; self.ddc = ddc
        self.mode = mode; self.ddcAvailable = ddcAvailable; self.connection = connection; self.method = method; self.extendedSplit = extendedSplit; self.matchScore = matchScore
    }

    /// Dimmed by mbright itself (gamma or shade): a software display, or a DDC one dimming past its backlight minimum.
    var usesSoftware: Bool { mode == .software || extendedSplit != nil }

    var canControl: Bool { isBuiltIn ? dsGet != nil : (mode == .software || ddc != nil) }

    /// Brightness as 0–100.
    func getBrightness() -> Int? {
        if isBuiltIn {
            var v: Float = 0
            guard let dsGet, dsGet(cgID, &v) == 0 else { return nil }
            return Int((v * 100).rounded())
        }
        if mode == .software { return SoftwareDimmer.isDaemon ? SoftwareDimmer.value(for: self) : IPC.get(cgID) }
        // Extended dimming needs the daemon (it owns the software part); without it only the backlight moves.
        if extendedSplit != nil, !SoftwareDimmer.isDaemon, let v = IPC.get(cgID) { return v }
        guard let r = ddc?.read(.brightness) else { return nil }
        ddcMax = r.max
        let backlight = Double(r.current) * 100 / Double(r.max)
        guard let split = extendedSplit.map(Double.init), SoftwareDimmer.isDaemon else { return Int(backlight.rounded()) }
        // Slider 0...split dims in software with the backlight at 0; split...100 is the backlight.
        return Int((backlight > 0 ? split + backlight * (100 - split) / 100 : Double(SoftwareDimmer.value(for: self)) * split / 100).rounded())
    }

    @discardableResult
    func setBrightness(_ percent: Int) -> Bool {
        let p = max(0, min(100, percent))
        if isBuiltIn {
            guard let dsSet else { return false }
            return dsSet(cgID, Float(p) / 100) == 0
        }
        if mode == .software { return SoftwareDimmer.isDaemon ? SoftwareDimmer.set(self, p) : IPC.set(cgID, p) != nil }
        guard let split = extendedSplit.map(Double.init) else { return writeBacklight(p) }
        guard SoftwareDimmer.isDaemon else { return IPC.set(cgID, p) != nil || writeBacklight(p) }
        let v = Double(p)
        return writeBacklight(v >= split ? Int(((v - split) * 100 / (100 - split)).rounded()) : 0)
            && SoftwareDimmer.set(self, v >= split ? 100 : Int((v * 100 / split).rounded()))
    }

    private func writeBacklight(_ p: Int) -> Bool {
        guard let ddc else { return false }
        // Most monitors use max=100; scale for the ones that don't.
        if ddcMax == nil { ddcMax = ddc.read(.brightness, attempts: 2)?.max }
        let maxValue = ddcMax ?? 100
        return ddc.write(.brightness, value: Int((Double(p) * Double(maxValue) / 100).rounded()))
    }
}

// CoreDisplay's per-display info dictionary (EDID-derived fields and the framebuffer's registry path).
private let coreDisplay = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY)
private typealias InfoFn = @convention(c) (CGDirectDisplayID) -> Unmanaged<CFDictionary>?
private let infoFn = dlsym(coreDisplay, "CoreDisplay_DisplayCreateInfoDictionary").map { unsafeBitCast($0, to: InfoFn.self) }

private func displayInfo(_ id: CGDirectDisplayID) -> [String: Any] {
    infoFn?(id)?.takeRetainedValue() as? [String: Any] ?? [:]
}

private struct FramebufferInfo {
    let name: String    // "dispext0"
    let path: String    // IORegistry path, equals the display's IODisplayLocation
    let year: Int?
    let week: Int?
    let vendor: UInt32
    let model: UInt32
    let productName: String?
    let serial: String?
    let serialNumber: UInt32?  // EDID numeric serial, same value as CGDisplaySerialNumber
}

/// EDID numeric serial, or nil for the placeholders monitors use when they have none.
func usableSerial(_ n: UInt32?) -> UInt32? {
    guard let n, n != 0, n != 0xFFFF_FFFF else { return nil }
    return n
}

/// External framebuffers and the EDID identity of whatever is plugged into them.
private func externalFramebuffers() -> [FramebufferInfo] {
    var iter: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMobileFramebufferShim"), &iter) == KERN_SUCCESS else { return [] }
    defer { IOObjectRelease(iter) }
    var out: [FramebufferInfo] = []
    while case let e = IOIteratorNext(iter), e != 0 {
        defer { IOObjectRelease(e) }
        func p(_ k: String) -> Any? { IORegistryEntryCreateCFProperty(e, k as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() }
        guard (p("external") as? Bool) == true,
              let attrs = (p("DisplayAttributes") as? [String: Any])?["ProductAttributes"] as? [String: Any],
              let vendor = attrs["LegacyManufacturerID"] as? Int, let model = attrs["ProductID"] as? Int else { continue }
        var parent: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(e, kIOServicePlane, &parent) == KERN_SUCCESS else { continue }
        defer { IOObjectRelease(parent) }
        var nameBuf = [CChar](repeating: 0, count: 128)
        IORegistryEntryGetName(parent, &nameBuf)
        let name = String(cString: nameBuf).split(separator: "@").first.map(String.init) ?? ""
        var pathBuf = [CChar](repeating: 0, count: 1024)
        IORegistryEntryGetPath(e, kIOServicePlane, &pathBuf)
        out.append(FramebufferInfo(name: name, path: String(cString: pathBuf),
                                   year: attrs["YearOfManufacture"] as? Int, week: attrs["WeekOfManufacture"] as? Int,
                                   vendor: UInt32(vendor), model: UInt32(model),
                                   productName: attrs["ProductName"] as? String,
                                   serial: attrs["AlphanumericSerialNumber"] as? String,
                                   serialNumber: (attrs["SerialNumber"] as? Int).map { UInt32(truncatingIfNeeded: $0) }))
    }
    return out.sorted { $0.name < $1.name }
}

/// How well a framebuffer fits a display; 0 means they are not the same model. The registry path is
/// definitive, the rest (serial, manufacture date, name) separate identical monitors that lack it.
private func matchScore(_ f: FramebufferInfo, vendor: UInt32, model: UInt32, serial: UInt32?, info: [String: Any]) -> Int {
    guard f.vendor == vendor, f.model == model else { return 0 }
    var score = 1
    if let loc = info["IODisplayLocation"] as? String, loc == f.path { score += 10 }
    if let serial, usableSerial(f.serialNumber) == serial { score += 2 }
    if let y = f.year, let w = f.week, y == info["DisplayYearManufacture"] as? Int, w == info["DisplayWeekManufacture"] as? Int { score += 1 }
    if let n = f.productName?.lowercased(), let names = info["DisplayProductName"] as? [String: String],
       let name = names["en_US"] ?? names.values.first, name.lowercased() == n { score += 1 }
    return score
}

enum DisplayManager {
    static func list() -> [Display] {
        var count: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &ids, &count)
        // Skip mirrored secondaries; they share brightness with their primary.
        ids = ids.filter { CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }

        let screenNames: [CGDirectDisplayID: String] = Dictionary(uniqueKeysWithValues: NSScreen.screens.compactMap { s in
            (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { ($0.uint32Value, s.localizedName) }
        })

        let framebuffers = externalFramebuffers()
        let services = DDCService.all()

        let rawConfig = loadRawConfig()
        var result: [Display] = []
        let builtIns = ids.filter { CGDisplayIsBuiltin($0) != 0 }
        let externals = ids.filter { CGDisplayIsBuiltin($0) == 0 }.sorted {
            let a = CGDisplayBounds($0), b = CGDisplayBounds($1)
            return a.minX != b.minX ? a.minX < b.minX : a.minY < b.minY
        }
        for id in builtIns {
            result.append(Display(cgID: id, index: 0, name: screenNames[id] ?? "Built-in Display", isBuiltIn: true,
                                  vendor: CGDisplayVendorNumber(id), model: CGDisplayModelNumber(id), serial: nil, ddc: nil, mode: .builtIn, ddcAvailable: false, connection: nil))
        }
        // Pair displays with framebuffers by score, best first, each used once.
        let infos = externals.map(displayInfo)
        let serials = externals.map { usableSerial(CGDisplaySerialNumber($0)) }
        var pairs: [(display: Int, fb: Int, score: Int)] = []
        for (i, id) in externals.enumerated() {
            for (k, f) in framebuffers.enumerated() {
                let score = matchScore(f, vendor: CGDisplayVendorNumber(id), model: CGDisplayModelNumber(id), serial: serials[i], info: infos[i])
                if score > 0 { pairs.append((i, k, score)) }
            }
        }
        pairs.sort { $0.score != $1.score ? $0.score > $1.score : ($0.display, $0.fb) < ($1.display, $1.fb) }
        var matched: [Int: (fb: FramebufferInfo, score: Int)] = [:]
        var usedFramebuffers = Set<Int>()
        for p in pairs where matched[p.display] == nil && !usedFramebuffers.contains(p.fb) {
            matched[p.display] = (framebuffers[p.fb], p.score)
            usedFramebuffers.insert(p.fb)
        }
        for (i, id) in externals.enumerated() {
            let vendor = CGDisplayVendorNumber(id), model = CGDisplayModelNumber(id)
            let fb = matched[i]?.fb
            let ddc = fb.flatMap { f in services.first { $0.framebufferName == f.name } }
            let name = screenNames[id] ?? fb?.productName ?? "Display \(i + 1)"
            let ddcAvailable = ddc?.probe() ?? false
            let mode = modeOverride(serial: fb?.serial, name: name, in: rawConfig) ?? (ddcAvailable ? .ddc : .software)
            result.append(Display(cgID: id, index: i + 1, name: name,
                                  isBuiltIn: false, vendor: vendor, model: model, serial: fb?.serial, ddc: ddc,
                                  mode: mode, ddcAvailable: ddcAvailable,
                                  connection: ConnectionDetector.detect(vendor: vendor, product: model, serial: serials[i], edid: infos[i]["IODisplayEDID"] as? Data),
                                  method: dimMethod(serial: fb?.serial, name: name, in: rawConfig),
                                  extendedSplit: mode == .ddc && rawConfig.extendedDimming == true ? max(10, min(40, rawConfig.extendedSplit ?? 20)) : nil,
                                  matchScore: matched[i]?.score ?? 0))
        }
        return result
    }
}
