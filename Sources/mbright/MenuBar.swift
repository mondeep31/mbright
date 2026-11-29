import AppKit

private let rowWidth: CGFloat = 300
private let rowHeight: CGFloat = 52

/// One menu row: "<title>   <42%>" over a 0–100 slider. Frame-based: menu item views get no Auto Layout pass.
private final class SliderRow: NSView {
    let title = NSTextField(labelWithString: "")
    let percent = NSTextField(labelWithString: "")
    let slider = NSSlider(value: 0, minValue: 0, maxValue: 100, target: nil, action: nil)
    var lastUserChange = Date.distantPast
    var onSlide: ((Int) -> Void)?
    var suffix = ""

    init(title t: String, enabled: Bool, note: String? = nil) {
        super.init(frame: NSRect(x: 0, y: 0, width: rowWidth, height: rowHeight))
        title.stringValue = t
        title.font = .menuFont(ofSize: 13)
        title.lineBreakMode = .byTruncatingTail
        percent.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        percent.alignment = .right
        percent.stringValue = note ?? "–"
        percent.textColor = .secondaryLabelColor
        slider.isContinuous = true
        slider.isEnabled = enabled
        slider.target = self
        slider.action = #selector(moved)
        slider.frame = NSRect(x: 14, y: 6, width: rowWidth - 28, height: 20)
        for v in [title, percent, slider] { v.translatesAutoresizingMaskIntoConstraints = true; addSubview(v) }
        layoutLabels()
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func moved() {
        lastUserChange = Date()
        show(slider.integerValue)
        onSlide?(slider.integerValue)
    }

    func show(_ v: Int) {
        slider.integerValue = v
        percent.stringValue = "\(v)%\(suffix)"
        percent.textColor = .labelColor
        layoutLabels()
    }

    /// The percent label takes the width its text needs; the title gets the rest and truncates last.
    private func layoutLabels() {
        let pw = ceil(percent.intrinsicContentSize.width)
        percent.frame = NSRect(x: rowWidth - 16 - pw, y: 28, width: pw, height: 18)
        title.frame = NSRect(x: 16, y: 28, width: max(40, percent.frame.minX - 8 - 16), height: 18)
    }
}

final class MenuBar: NSObject, NSMenuDelegate {
    private let controller: BrightnessController
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private var displays: [Display] = []
    private var rows: [CGDirectDisplayID: SliderRow] = [:]
    private var values: [CGDirectDisplayID: Int] = [:]

    var hotkeysNeedAccessibility = false { didSet { if oldValue != hotkeysNeedAccessibility { rebuild() } } }

    init(controller: BrightnessController) {
        self.controller = controller
        super.init()
        item.button?.image = Self.icon()
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        displays = controller.snapshot()
        rebuild()
        controller.onDisplaysChanged = { [weak self] list in self?.displays = list; self?.rebuild() }
        controller.onChange = { [weak self] id, v in self?.changed(id, v) }
    }

    /// Monitor outline with a half-filled sun, drawn as a template image.
    private static func icon() -> NSImage {
        let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            NSColor.black.set()
            let screen = NSBezierPath(roundedRect: NSRect(x: 1.75, y: 5.25, width: 14.5, height: 10), xRadius: 2, yRadius: 2)
            screen.lineWidth = 1.5
            screen.stroke()
            let stand = NSBezierPath()
            stand.move(to: NSPoint(x: 9, y: 5)); stand.line(to: NSPoint(x: 9, y: 2.5))
            stand.move(to: NSPoint(x: 5.5, y: 2)); stand.line(to: NSPoint(x: 12.5, y: 2))
            stand.lineWidth = 1.5; stand.lineCapStyle = .round
            stand.stroke()
            let sun = NSRect(x: 6.25, y: 7.25, width: 5.5, height: 5.5)
            let ring = NSBezierPath(ovalIn: sun)
            ring.lineWidth = 1
            ring.stroke()
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: NSRect(x: sun.minX, y: sun.minY, width: sun.width / 2, height: sun.height)).addClip()
            NSBezierPath(ovalIn: sun).fill()
            NSGraphicsContext.restoreGraphicsState()
            return true
        }
        img.isTemplate = true
        return img
    }

    private func rebuild() {
        menu.removeAllItems()
        rows.removeAll()
        if hotkeysNeedAccessibility {
            let ax = NSMenuItem(title: "Hotkeys need Accessibility — Open Settings…", action: #selector(openAccessibility), keyEquivalent: "")
            ax.target = self
            menu.addItem(ax)
            menu.addItem(.separator())
        }
        if #available(macOS 14.0, *) {
            menu.addItem(.sectionHeader(title: "Brightness"))
        } else {
            let header = NSMenuItem(title: "Brightness", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
        }
        for d in displays {
            let row = SliderRow(title: "\(d.index)  \(d.name)", enabled: d.canControl, note: d.canControl ? nil : "unavailable")
            if d.canControl {
                if d.mode == .software { row.suffix = " · software" }
                row.onSlide = { [weak self] v in self?.slid(d.cgID, v) }
                if let v = values[d.cgID] { row.show(v) }
                rows[d.cgID] = row
            }
            add(row)
        }
        menu.addItem(.separator())
        action("Settings…", #selector(openSettings), key: ",")
        action("Refresh Displays", #selector(refresh))
        menu.addItem(.separator())
        action("Quit mbright", #selector(quit))
        let height = menu.items.compactMap { $0.view?.frame.height }.min() ?? 0
        log("menu: \(rows.count) display rows (h=\(Int(height)))")
        if !displays.isEmpty && height <= 0 { log("menu: WARNING slider rows have zero height") }
    }

    private func add(_ view: NSView) {
        let mi = NSMenuItem()
        mi.view = view
        menu.addItem(mi)
    }

    private func action(_ title: String, _ sel: Selector, key: String = "") {
        let mi = NSMenuItem(title: title, action: sel, keyEquivalent: key)
        mi.target = self
        menu.addItem(mi)
    }

    private func slid(_ id: CGDirectDisplayID, _ v: Int) {
        values[id] = v
        controller.set(cgID: id, value: v)
    }

    /// A write finished (hotkey or slider). Skip rows the user is dragging right now.
    private func changed(_ id: CGDirectDisplayID, _ v: Int) {
        guard let row = rows[id], row.lastUserChange.timeIntervalSinceNow < -0.5 else { return }
        values[id] = v
        row.show(v)
    }

    func menuWillOpen(_ menu: NSMenu) {
        controller.refreshValues { [weak self] out in
            guard let self else { return }
            for (id, v) in out {
                guard let v, let row = self.rows[id], row.lastUserChange.timeIntervalSinceNow < -0.5 else { continue }
                self.values[id] = v
                row.show(v)
            }
        }
        startBuiltInPolling()
    }

    func menuDidClose(_ menu: NSMenu) {
        builtInTimer?.invalidate()
        builtInTimer = nil
    }

    /// Plain F1/F2, auto-brightness and Control Center change the built-in panel without going
    /// through mbright, so poll it (a cheap DisplayServices read) while the menu is open.
    private var builtInTimer: Timer?
    private func startBuiltInPolling() {
        builtInTimer?.invalidate()
        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            guard let self else { return }
            for d in self.displays where d.isBuiltIn {
                guard let v = d.getBrightness(), v != self.values[d.cgID],
                      let row = self.rows[d.cgID], row.lastUserChange.timeIntervalSinceNow < -0.5 else { continue }
                self.values[d.cgID] = v
                row.show(v)
            }
        }
        RunLoop.main.add(timer, forMode: .common)  // keeps firing while the menu is tracking
        builtInTimer = timer
    }

    @objc private func openAccessibility() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
    @objc private func openSettings() { SettingsWindow.shared.show() }
    @objc private func refresh() { controller.refreshDisplays(reason: "menu") }
    @objc private func quit() { NSApp.terminate(nil) }
}
