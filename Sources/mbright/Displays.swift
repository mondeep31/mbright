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
    private var ddcMax: Int?  // cached after the first successful read

    init(cgID: CGDirectDisplayID, index: Int, name: String, isBuiltIn: Bool, vendor: UInt32, model: UInt32,
         serial: String?, ddc: DDCService?, mode: Mode, ddcAvailable: Bool, connection: Connection?) {
        self.cgID = cgID; self.index = index; self.name = name; self.isBuiltIn = isBuiltIn
        self.vendor = vendor; self.model = model; self.serial = serial; self.ddc = ddc
        self.mode = mode; self.ddcAvailable = ddcAvailable; self.connection = connection
    }

    var canControl: Bool { isBuiltIn ? dsGet != nil : (mode == .software || ddc != nil) }

    /// Brightness as 0–100.
    func getBrightness() -> Int? {
        if isBuiltIn {
            var v: Float = 0
            guard let dsGet, dsGet(cgID, &v) == 0 else { return nil }
            return Int((v * 100).rounded())
        }
        if mode == .software { return SoftwareDimmer.isDaemon ? SoftwareDimmer.value(for: self) : IPC.get(cgID) }
        guard let r = ddc?.read(.brightness) else { return nil }
        ddcMax = r.max
        return Int((Double(r.current) * 100 / Double(r.max)).rounded())
    }

    @discardableResult
    func setBrightness(_ percent: Int) -> Bool {
        let p = max(0, min(100, percent))
        if isBuiltIn {
            guard let dsSet else { return false }
            return dsSet(cgID, Float(p) / 100) == 0
        }
        if mode == .software { return SoftwareDimmer.isDaemon ? SoftwareDimmer.set(self, p) : IPC.set(cgID, p) != nil }
        guard let ddc else { return false }
        // Most monitors use max=100; scale for the ones that don't.
        if ddcMax == nil { ddcMax = ddc.read(.brightness, attempts: 2)?.max }
        let maxValue = ddcMax ?? 100
        return ddc.write(.brightness, value: Int((Double(p) * Double(maxValue) / 100).rounded()))
    }
}

private struct FramebufferInfo {
    let name: String    // "dispext0"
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
        out.append(FramebufferInfo(name: name, vendor: UInt32(vendor), model: UInt32(model),
                                   productName: attrs["ProductName"] as? String,
                                   serial: attrs["AlphanumericSerialNumber"] as? String,
                                   serialNumber: (attrs["SerialNumber"] as? Int).map { UInt32(truncatingIfNeeded: $0) }))
    }
    return out.sorted { $0.name < $1.name }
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

        var framebuffers = externalFramebuffers()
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
        for (i, id) in externals.enumerated() {
            let vendor = CGDisplayVendorNumber(id), model = CGDisplayModelNumber(id)
            // Match to a framebuffer by EDID vendor/model, and by serial so identical monitors don't get
            // swapped; monitors without a usable serial are taken in order.
            let serialNumber = usableSerial(CGDisplaySerialNumber(id))
            var fb: FramebufferInfo?
            let sameModel = { (f: FramebufferInfo) in f.vendor == vendor && f.model == model }
            if let k = framebuffers.firstIndex(where: { sameModel($0) && serialNumber != nil && usableSerial($0.serialNumber) == serialNumber })
                ?? framebuffers.firstIndex(where: sameModel) {
                fb = framebuffers.remove(at: k)
            }
            let ddc = fb.flatMap { f in services.first { $0.framebufferName == f.name } }
            let name = screenNames[id] ?? fb?.productName ?? "Display \(i + 1)"
            let ddcAvailable = ddc?.probe() ?? false
            let mode = modeOverride(serial: fb?.serial, name: name, in: rawConfig) ?? (ddcAvailable ? .ddc : .software)
            result.append(Display(cgID: id, index: i + 1, name: name,
                                  isBuiltIn: false, vendor: vendor, model: model, serial: fb?.serial, ddc: ddc,
                                  mode: mode, ddcAvailable: ddcAvailable,
                                  connection: ConnectionDetector.detect(vendor: vendor, product: model, serial: serialNumber)))
        }
        return result
    }
}
