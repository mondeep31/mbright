// Posts a synthetic brightness media key. Usage: swift post_key.swift <down|up> [ctrl,opt,cmd,shift]
import AppKit
let a = CommandLine.arguments
let key = (a.count > 1 && a[1] == "up") ? 2 : 3 // NX_KEYTYPE_BRIGHTNESS_UP=2, DOWN=3
var flags: NSEvent.ModifierFlags = []
for m in (a.count > 2 ? a[2] : "").split(separator: ",") {
    switch m { case "ctrl": flags.insert(.control); case "opt": flags.insert(.option)
    case "cmd": flags.insert(.command); case "shift": flags.insert(.shift); default: break }
}
for down in [true, false] {
    let d1 = (key << 16) | ((down ? 0xA : 0xB) << 8)
    NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                       context: nil, subtype: 8, data1: d1, data2: -1)?.cgEvent?.post(tap: .cghidEventTap)
    usleep(30_000)
}
