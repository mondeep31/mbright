// Diagnoses DDC through hubs/adapters: is the I2C channel alive (EDID at 0x50), and does
// DDC/CI (0x37) answer with longer delays? Usage: swiftc -O poc/ddc_probe.swift -o /tmp/ddc_probe && /tmp/ddc_probe
import Foundation
import IOKit

@_silgen_name("IOAVServiceCreateWithService")
func IOAVServiceCreateWithService(_ allocator: CFAllocator?, _ service: io_service_t) -> Unmanaged<CFTypeRef>?
@_silgen_name("IOAVServiceReadI2C")
func IOAVServiceReadI2C(_ service: CFTypeRef, _ chipAddress: UInt32, _ offset: UInt32, _ buf: UnsafeMutableRawPointer, _ len: UInt32) -> IOReturn
@_silgen_name("IOAVServiceWriteI2C")
func IOAVServiceWriteI2C(_ service: CFTypeRef, _ chipAddress: UInt32, _ dataAddress: UInt32, _ buf: UnsafeMutableRawPointer, _ len: UInt32) -> IOReturn

func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined(separator: " ") }

var iter: io_iterator_t = 0
IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iter)
while case let e = IOIteratorNext(iter), e != 0 {
    let loc = IORegistryEntryCreateCFProperty(e, "Location" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
    guard loc == "External", let svc = IOAVServiceCreateWithService(kCFAllocatorDefault, e)?.takeRetainedValue() else { continue }
    print("== external AV service")

    // 1. EDID over I2C (0x50). If this fails, the I2C side channel is dead on this path.
    var edid = [UInt8](repeating: 0, count: 16)
    let er = IOAVServiceReadI2C(svc, 0x50, 0, &edid, 16)
    print("EDID read ret=\(er) bytes=\(hex(edid))  \(edid.starts(with: [0, 255, 255, 255, 255, 255, 255, 0]) ? "VALID HEADER" : "no header")")

    // 2. DDC/CI brightness read with increasing delays.
    for (writeGap, readDelay) in [(10_000, 50_000), (20_000, 100_000), (40_000, 200_000), (60_000, 400_000)] {
        var ok = 0, writeFail = 0
        var lastReply: [UInt8] = []
        for _ in 0..<4 {
            var packet: [UInt8] = [0x82, 0x01, 0x10]
            var chk: UInt8 = 0x6E ^ 0x51
            for b in packet { chk ^= b }
            packet.append(chk)
            var wr = kIOReturnSuccess
            for _ in 0..<2 { wr = IOAVServiceWriteI2C(svc, 0x37, 0x51, &packet, UInt32(packet.count)); usleep(UInt32(writeGap)) }
            if wr != kIOReturnSuccess { writeFail += 1; continue }
            usleep(UInt32(readDelay))
            var reply = [UInt8](repeating: 0, count: 11)
            let rr = IOAVServiceReadI2C(svc, 0x37, 0, &reply, 11)
            lastReply = reply
            if rr == kIOReturnSuccess, reply[2] == 0x02, reply[4] == 0x10 { ok += 1 }
        }
        print("delays write=\(writeGap / 1000)ms read=\(readDelay / 1000)ms: \(ok)/4 valid, \(writeFail) write errors, last reply: \(hex(lastReply))")
    }
}
