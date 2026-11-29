// DDC/CI proof of concept for Apple Silicon (IOAVService over I2C).
// Usage: swift ddc_poc.swift            -> read brightness of every external display
//        swift ddc_poc.swift set 40     -> set brightness of every external display to 40
import Foundation
import IOKit

@_silgen_name("IOAVServiceCreateWithService")
func IOAVServiceCreateWithService(_ allocator: CFAllocator?, _ service: io_service_t) -> Unmanaged<CFTypeRef>?
@_silgen_name("IOAVServiceReadI2C")
func IOAVServiceReadI2C(_ service: CFTypeRef, _ chipAddress: UInt32, _ offset: UInt32, _ buf: UnsafeMutableRawPointer, _ len: UInt32) -> IOReturn
@_silgen_name("IOAVServiceWriteI2C")
func IOAVServiceWriteI2C(_ service: CFTypeRef, _ chipAddress: UInt32, _ dataAddress: UInt32, _ buf: UnsafeMutableRawPointer, _ len: UInt32) -> IOReturn

let ddcAddr: UInt32 = 0x37
let hostAddr: UInt32 = 0x51

func externalServices() -> [(CFTypeRef, String)] {
    var result: [(CFTypeRef, String)] = []
    var iter: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iter) == KERN_SUCCESS else { return [] }
    defer { IOObjectRelease(iter) }
    while case let entry = IOIteratorNext(iter), entry != 0 {
        defer { IOObjectRelease(entry) }
        let loc = IORegistryEntryCreateCFProperty(entry, "Location" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
        var path = [CChar](repeating: 0, count: 512)
        IORegistryEntryGetPath(entry, kIOServicePlane, &path)
        print("found DCPAVServiceProxy location=\(loc ?? "nil") path=\(String(cString: path))")
        guard loc == "External", let svc = IOAVServiceCreateWithService(kCFAllocatorDefault, entry)?.takeRetainedValue() else { continue }
        result.append((svc, String(cString: path)))
    }
    return result
}

func send(_ svc: CFTypeRef, _ payload: [UInt8]) -> Bool {
    var packet: [UInt8] = [0x80 | UInt8(payload.count)] + payload
    var checksum = UInt8((ddcAddr << 1) ^ hostAddr)
    for b in packet { checksum ^= b }
    packet.append(checksum)
    return IOAVServiceWriteI2C(svc, ddcAddr, hostAddr, &packet, UInt32(packet.count)) == kIOReturnSuccess
}

func read(_ svc: CFTypeRef, vcp: UInt8) -> (cur: Int, max: Int)? {
    for attempt in 1...5 {
        guard send(svc, [0x01, vcp]) else { usleep(20_000); continue }
        usleep(50_000)
        var reply = [UInt8](repeating: 0, count: 11)
        let r = IOAVServiceReadI2C(svc, ddcAddr, 0, &reply, 11)
        var chk: UInt8 = 0x50
        for b in reply.dropLast() { chk ^= b }
        let ok = r == kIOReturnSuccess && reply[2] == 0x02 && reply[3] == 0x00 && reply[4] == vcp && chk == reply[10]
        if ok { return (Int(reply[8]) << 8 | Int(reply[9]), Int(reply[6]) << 8 | Int(reply[7])) }
        print("  attempt \(attempt): ret=\(r) reply=\(reply.map { String(format: "%02x", $0) }.joined(separator: " "))")
        usleep(40_000)
    }
    return nil
}

func write(_ svc: CFTypeRef, vcp: UInt8, value: Int) -> Bool {
    for _ in 1...2 { // MonitorControl sends writes twice for reliability
        guard send(svc, [0x03, vcp, UInt8(value >> 8), UInt8(value & 0xff)]) else { return false }
        usleep(20_000)
    }
    return true
}

let args = CommandLine.arguments
let services = externalServices()
if services.isEmpty { print("no external IOAVService found"); exit(1) }
for (i, (svc, _)) in services.enumerated() {
    if args.count >= 3, args[1] == "set", let v = Int(args[2]) {
        print("display \(i + 1): set brightness -> \(v): \(write(svc, vcp: 0x10, value: v) ? "sent" : "FAILED")")
        usleep(100_000)
    }
    if let b = read(svc, vcp: 0x10) { print("display \(i + 1): brightness \(b.cur) / \(b.max)") }
    else { print("display \(i + 1): DDC read FAILED") }
}
