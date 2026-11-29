// Figures out how an external display is attached: built-in HDMI port, direct USB-C,
// a USB-C adapter/hub, or a Thunderbolt dock. Reads the IORegistry port-transport nodes.
import Foundation
import IOKit

struct Connection: Codable {
    enum Kind: String, Codable {
        case hdmiPort = "hdmi-port"              // Mac's own HDMI socket
        case usbcDirect = "usb-c-direct"         // USB-C/DP cable straight to the monitor (DP Alt Mode)
        case usbcAdapter = "usb-c-adapter"       // USB-C → HDMI/DVI/VGA adapter or simple hub
        case usbcHub = "usb-c-hub-mst"           // DisplayPort MST hub feeding several monitors
        case thunderbolt = "thunderbolt-dock"    // Thunderbolt/USB4 dock (DisplayPort tunnelled over CIO)
        case unknown
    }
    var kind: Kind
    var port: String          // e.g. "Port-HDMI@3", "Port-USB-C@2"
    var downstream: String?   // signal type the monitor finally receives, e.g. "HDMI", "DP"
    var note: String?         // hint about DDC reliability on this path

    var summary: String {
        var s: String
        switch kind {
        case .hdmiPort: s = "HDMI port"
        case .usbcDirect: s = "USB-C direct"
        case .usbcAdapter: s = "USB-C adapter → \(downstream ?? "?")"
        case .usbcHub: s = "USB-C MST hub"
        case .thunderbolt: s = "Thunderbolt dock"
        case .unknown: s = "unknown"
        }
        if !port.isEmpty { s += " (\(port))" }
        return s
    }
}

private func prop(_ entry: io_registry_entry_t, _ key: String) -> Any? {
    IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
}

private func entries(ofClass cls: String) -> [io_registry_entry_t] {
    var iter: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(cls), &iter) == KERN_SUCCESS else { return [] }
    defer { IOObjectRelease(iter) }
    var out: [io_registry_entry_t] = []
    while case let e = IOIteratorNext(iter), e != 0 { out.append(e) }
    return out
}

/// Built-in ports (by number) that currently have a Thunderbolt/USB4 (CIO) link active.
private func portsWithActiveCIO() -> Set<Int> {
    var result = Set<Int>()
    for cls in ["AppleHPMInterfaceType10", "AppleHPMInterfaceType11", "AppleHPMInterfaceType12", "IOPortFeatureCIO", "IOPortTransportStateCIO"] {
        for e in entries(ofClass: cls) {
            defer { IOObjectRelease(e) }
            let active = (prop(e, "TransportsActive") as? [String])?.contains("CIO") == true
                || (cls.hasSuffix("CIO") && (prop(e, "Active") as? Bool) == true)
            if active, let n = (prop(e, "ParentBuiltInPortNumber") ?? prop(e, "PortNumber")) as? Int { result.insert(n) }
        }
    }
    return result
}

enum ConnectionDetector {
    /// Returns the connection for a display identified by EDID vendor + product id.
    static func detect(vendor: UInt32, product: UInt32) -> Connection? {
        let cio = portsWithActiveCIO()
        for e in entries(ofClass: "IOPortTransportStateDisplayPort") {
            defer { IOObjectRelease(e) }
            guard (prop(e, "Active") as? Bool) != false,
                  let meta = prop(e, "Metadata") as? [String: Any],
                  let pid = meta["ProductID"] as? Int, UInt32(pid) == product else { continue }
            if let edid = meta["EDID"] as? Data, edid.count > 10 {
                let v = UInt32(edid[8]) << 8 | UInt32(edid[9])
                if v != vendor { continue }
            }
            let portType = prop(e, "ParentBuiltInPortTypeDescription") as? String ?? ""
            let portNum = prop(e, "ParentBuiltInPortNumber") as? Int ?? 0
            let dfp = meta["DFP Type Description"] as? String
            let sinkCount = prop(e, "SinkCount") as? Int ?? 1
            let port = portType.isEmpty ? "" : "Port-\(portType)@\(portNum)"

            if portType == "HDMI" {
                return Connection(kind: .hdmiPort, port: port, downstream: "HDMI",
                                  note: "Built-in HDMI: DDC works on M2 Pro/M3 and newer; base M1/M2 often block it.")
            }
            if portType == "USB-C" {
                if cio.contains(portNum) {
                    return Connection(kind: .thunderbolt, port: port, downstream: dfp ?? "DP",
                                      note: "Thunderbolt docks usually pass DDC through; some DisplayLink docks do not.")
                }
                if sinkCount > 1 {
                    return Connection(kind: .usbcHub, port: port, downstream: dfp ?? "DP",
                                      note: "MST hubs often do not forward DDC to every monitor.")
                }
                if let dfp, dfp != "DP", dfp != "DisplayPort" {
                    return Connection(kind: .usbcAdapter, port: port, downstream: dfp,
                                      note: "Cheap USB-C → HDMI adapters/hubs sometimes block DDC.")
                }
                return Connection(kind: .usbcDirect, port: port, downstream: "DP", note: nil)
            }
            return Connection(kind: .unknown, port: port, downstream: dfp, note: nil)
        }
        return nil
    }
}
