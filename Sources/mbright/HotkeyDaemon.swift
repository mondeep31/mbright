import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

private var daemonVerbose = false
private var config = Config()
private var tap: CFMachPort?
/// Set while the Settings window records a shortcut, so the tap lets every key through.
var hotkeysPaused = false
private var menuBar: MenuBar?
private let controller = BrightnessController.shared

private func vlog(_ s: String) { if daemonVerbose { log(s) } }

private func normalize(_ f: CGEventFlags) -> Modifiers {
    var m: Modifiers = []
    if f.contains(.maskControl) { m.insert(.ctrl) }
    if f.contains(.maskAlternate) { m.insert(.opt) }
    if f.contains(.maskCommand) { m.insert(.cmd) }
    if f.contains(.maskShift) { m.insert(.shift) }
    return m
}

/// Returns true if the event matched a binding (and should be swallowed).
private func handle(keyCode: Int, flags: CGEventFlags, isDown: Bool, location: CGPoint, source: String) -> Bool {
    if hotkeysPaused { return false }
    let mods = normalize(flags)
    var match = config.bindings.first { $0.keyCode == keyCode && $0.modifiers == mods }
    var fine = false
    if match == nil, !config.fineModifier.isEmpty, mods.contains(config.fineModifier) {
        let reduced = mods.subtracting(config.fineModifier)
        match = config.bindings.first { $0.keyCode == keyCode && $0.modifiers == reduced }
        fine = match != nil
    }
    guard let b = match else {
        if daemonVerbose && isDown && !mods.isEmpty { vlog("\(source) key=\(keyCode) mods=\(mods.rawValue) down: no match") }
        return false
    }
    if isDown {
        let step = fine ? config.fineStep : (b.step ?? config.step)
        vlog("\(source) key=\(keyCode) mods=\(mods.rawValue) matched '\(b.spec)'\(fine ? " (fine)" : "") -> \(b.up ? "up" : "down") \(step) on '\(b.target)'")
        controller.adjust(target: b.target, delta: b.up ? step : -step, point: location)
    }
    return true
}

private let tapCallback: CGEventTapCallBack = { _, type, event, _ in
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
        log("event tap was disabled by the system; re-enabled")
        return Unmanaged.passUnretained(event)
    }
    let swallow: Bool
    switch type.rawValue {
    case CGEventType.keyDown.rawValue, CGEventType.keyUp.rawValue:
        let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
        swallow = handle(keyCode: code, flags: event.flags, isDown: type == .keyDown, location: event.location, source: "key")
    case 14: // NX_SYSDEFINED
        guard let ns = NSEvent(cgEvent: event), ns.subtype.rawValue == 8 else { return Unmanaged.passUnretained(event) }
        let data = ns.data1
        let nxKey = (data & 0xFFFF0000) >> 16
        let isDown = ((data & 0xFF00) >> 8) == 0xA
        let mapped: Int
        switch nxKey {
        case 3: mapped = 122 // brightness down -> F1
        case 2: mapped = 120 // brightness up -> F2
        default: return Unmanaged.passUnretained(event)
        }
        swallow = handle(keyCode: mapped, flags: event.flags, isDown: isDown, location: event.location, source: "media")
    default:
        return Unmanaged.passUnretained(event)
    }
    return swallow ? nil : Unmanaged.passUnretained(event)
}

private func createTap() -> Bool {
    let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue) | (1 << 14)
    guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                    eventsOfInterest: mask, callback: tapCallback, userInfo: nil) else { return false }
    tap = t
    let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
    CGEvent.tapEnable(tap: t, enable: true)
    return true
}

private var rebuildItem: DispatchWorkItem?
private func scheduleRebuild(_ reason: String) {
    DispatchQueue.main.async {
        rebuildItem?.cancel()
        let item = DispatchWorkItem { controller.refreshDisplays(reason: reason) }
        rebuildItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: item)
    }
}

private func startTapWhenTrusted() {
    func attempt() -> Bool {
        guard AXIsProcessTrusted() else { return false }
        if createTap() {
            log("event tap active; \(config.bindings.count) binding(s) loaded")
            menuBar?.hotkeysNeedAccessibility = false
            return true
        }
        log("AXIsProcessTrusted is true but the event tap could not be created (Input Monitoring may be required)")
        return false
    }
    let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
    if AXIsProcessTrustedWithOptions(opts), attempt() { return }
    let exe = Bundle.main.bundlePath.hasSuffix(".app") ? Bundle.main.bundlePath : (Bundle.main.executablePath ?? CommandLine.arguments[0])
    log("""
    Accessibility permission is required for the global hotkeys.
    Grant it to: \(exe)
    System Settings -> Privacy & Security -> Accessibility. Waiting (polling every 2 s)...
    """)
    Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { timer in
        if attempt() { timer.invalidate() }
    }
}

func reloadConfig() {
    config = loadConfig()
    log("config reloaded: \(config.bindings.count) binding(s)")
}

func runDaemon(verbose: Bool, menu: Bool) -> Never {
    daemonVerbose = verbose
    SoftwareDimmer.isDaemon = true
    atexit { SoftwareDimmer.restoreAll() }  // a quit never leaves a dimmed screen
    controller.verbose = verbose
    setvbuf(stdout, nil, _IOLBF, 0)
    config = loadConfig()
    log("mbright daemon starting (config: \(configURL.path))")
    for b in config.bindings { vlog("binding \(b.spec) -> \(b.up ? "up" : "down") \(b.target)") }

    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)

    controller.refreshDisplays(wait: true)
    log("\(controller.snapshot().count) display(s) found")
    IPC.startServer(controller)
    if menu && config.menuBar {
        let m = MenuBar(controller: controller)
        m.hotkeysNeedAccessibility = !AXIsProcessTrusted()
        menuBar = m
    }

    CGDisplayRegisterReconfigurationCallback({ _, flags, _ in
        if flags.contains(.beginConfigurationFlag) { return }
        scheduleRebuild("display change")
    }, nil)
    NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
        scheduleRebuild("wake")
    }

    signal(SIGHUP, SIG_IGN)
    let hup = DispatchSource.makeSignalSource(signal: SIGHUP, queue: .main)
    hup.setEventHandler(handler: reloadConfig)
    hup.resume()
    for sig in [SIGTERM, SIGINT] {
        signal(sig, SIG_IGN)
        let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        s.setEventHandler { exit(0) }
        s.resume()
        signalSources.append(s)
    }
    signalSources.append(hup)

    startTapWhenTrusted()
    app.run()
    exit(0)
}

private var signalSources: [DispatchSourceSignal] = []
