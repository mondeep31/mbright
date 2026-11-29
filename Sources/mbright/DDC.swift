// DDC/CI over I2C on Apple Silicon via the private IOAVService API (in IOKit).
// Protocol details follow MonitorControl's Arm64DDC.swift (MIT).
import Foundation
import IOKit

@_silgen_name("IOAVServiceCreateWithService")
private func IOAVServiceCreateWithService(_ allocator: CFAllocator?, _ service: io_service_t) -> Unmanaged<CFTypeRef>?
@_silgen_name("IOAVServiceReadI2C")
private func IOAVServiceReadI2C(_ service: CFTypeRef, _ chipAddress: UInt32, _ offset: UInt32, _ buf: UnsafeMutableRawPointer, _ len: UInt32) -> IOReturn
@_silgen_name("IOAVServiceWriteI2C")
private func IOAVServiceWriteI2C(_ service: CFTypeRef, _ chipAddress: UInt32, _ dataAddress: UInt32, _ buf: UnsafeMutableRawPointer, _ len: UInt32) -> IOReturn

enum VCP: UInt8 {
    case brightness = 0x10
    case contrast = 0x12
}

final class DDCService {
    private let service: CFTypeRef
    /// The `dispextN` name of the framebuffer this service drives, used to link it to a display.
    let framebufferName: String

    private static let ddcAddress: UInt32 = 0x37
    /// Some USB-C bridges (e.g. MegaChips MCDP29xx) answer 0x37 themselves and only forward DDC/CI
    /// to the monitor at 0xB7. Chosen by `probe()`.
    private static let bridgeAddress: UInt32 = 0xB7
    private(set) var address: UInt32 = DDCService.ddcAddress
    private static let hostAddress: UInt32 = 0x51

    init(service: CFTypeRef, framebufferName: String) {
        self.service = service
        self.framebufferName = framebufferName
    }

    /// Every external DCPAVServiceProxy, tagged with the framebuffer (dispextN) it belongs to.
    static func all() -> [DDCService] {
        var result: [DDCService] = []
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iter) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iter) }
        while case let entry = IOIteratorNext(iter), entry != 0 {
            defer { IOObjectRelease(entry) }
            let location = IORegistryEntryCreateCFProperty(entry, "Location" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
            guard location == "External",
                  let svc = IOAVServiceCreateWithService(kCFAllocatorDefault, entry)?.takeRetainedValue() else { continue }
            var pathBuf = [CChar](repeating: 0, count: 1024)
            IORegistryEntryGetPath(entry, kIOServicePlane, &pathBuf)
            let path = String(cString: pathBuf)
            // ".../dispext0:dcpav-service-epic:0/DCPAVServiceProxy" -> "dispext0"
            let fb = path.split(separator: "/").first { $0.hasPrefix("dispext") }?.split(separator: ":").first.map(String.init) ?? ""
            result.append(DDCService(service: svc, framebufferName: fb))
        }
        return result
    }

    private func send(_ payload: [UInt8]) -> Bool {
        var packet: [UInt8] = [0x80 | UInt8(payload.count)] + payload
        var checksum = UInt8((Self.ddcAddress << 1) ^ Self.hostAddress)  // always 0x6E ^ 0x51, also at 0xB7
        for b in packet { checksum ^= b }
        packet.append(checksum)
        return IOAVServiceWriteI2C(service, address, Self.hostAddress, &packet, UInt32(packet.count)) == kIOReturnSuccess
    }

    /// Sends a VCP read request and returns the raw 11-byte reply, or nil if the I2C transfer failed.
    private func exchange(_ vcp: VCP) -> [UInt8]? {
        guard send([0x01, vcp.rawValue]) else { return nil }
        usleep(50_000)
        var reply = [UInt8](repeating: 0, count: 11)
        return IOAVServiceReadI2C(service, address, 0, &reply, 11) == kIOReturnSuccess ? reply : nil
    }

    private static func parse(_ reply: [UInt8], _ vcp: VCP) -> (current: Int, max: Int)? {
        var chk: UInt8 = 0x50
        for b in reply.dropLast() { chk ^= b }
        guard reply[2] == 0x02, reply[3] == 0x00, reply[4] == vcp.rawValue, chk == reply[10] else { return nil }
        let max = Int(reply[6]) << 8 | Int(reply[7])
        return max > 0 ? (Int(reply[8]) << 8 | Int(reply[9]), max) : nil
    }

    /// Reads a VCP value. Returns nil if the monitor didn't answer with a valid reply.
    func read(_ vcp: VCP, attempts: Int = 5) -> (current: Int, max: Int)? {
        for _ in 0..<attempts {
            guard let reply = exchange(vcp) else { usleep(20_000); continue }
            if let r = Self.parse(reply, vcp) { return r }
            usleep(40_000)
        }
        return nil
    }

    /// True if the monitor answers a brightness read. Some hubs and adapters answer DDC reads with the EDID instead.
    func probe() -> Bool {
        address = Self.ddcAddress
        if probe(at: Self.ddcAddress) { return true }
        // The adapter answered for the monitor; see whether it forwards DDC/CI at the bridge address.
        // Only reads are sent here, and 0xB7 is used only if a valid VCP reply comes back.
        address = Self.bridgeAddress
        if probe(at: Self.bridgeAddress) { log("DDC works at bridge address 0xB7"); return true }
        address = Self.ddcAddress
        log("adapter blocks DDC (no valid reply at 0x37 or 0xB7)")
        return false
    }

    private func probe(at chip: UInt32) -> Bool {
        for _ in 0..<3 {
            guard let reply = exchange(.brightness) else { usleep(20_000); continue }
            if chip == Self.ddcAddress, reply.starts(with: [0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00]) {
                return false  // the bridge returns the monitor's EDID instead of a DDC reply
            }
            if Self.parse(reply, .brightness) != nil { return true }
            usleep(40_000)
        }
        return false
    }

    @discardableResult
    func write(_ vcp: VCP, value: Int) -> Bool {
        var ok = false
        for _ in 0..<2 { // sent twice: some monitors drop the first write
            ok = send([0x03, vcp.rawValue, UInt8((value >> 8) & 0xff), UInt8(value & 0xff)]) || ok
            usleep(20_000)
        }
        return ok
    }
}
