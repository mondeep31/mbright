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
        var checksum = UInt8((Self.ddcAddress << 1) ^ Self.hostAddress)
        for b in packet { checksum ^= b }
        packet.append(checksum)
        return IOAVServiceWriteI2C(service, Self.ddcAddress, Self.hostAddress, &packet, UInt32(packet.count)) == kIOReturnSuccess
    }

    /// Reads a VCP value. Returns nil if the monitor didn't answer with a valid reply.
    func read(_ vcp: VCP, attempts: Int = 5) -> (current: Int, max: Int)? {
        for _ in 0..<attempts {
            guard send([0x01, vcp.rawValue]) else { usleep(20_000); continue }
            usleep(50_000)
            var reply = [UInt8](repeating: 0, count: 11)
            let r = IOAVServiceReadI2C(service, Self.ddcAddress, 0, &reply, 11)
            var chk: UInt8 = 0x50
            for b in reply.dropLast() { chk ^= b }
            if r == kIOReturnSuccess, reply[2] == 0x02, reply[3] == 0x00, reply[4] == vcp.rawValue, chk == reply[10] {
                let max = Int(reply[6]) << 8 | Int(reply[7])
                let cur = Int(reply[8]) << 8 | Int(reply[9])
                if max > 0 { return (cur, max) }
            }
            usleep(40_000)
        }
        return nil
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
