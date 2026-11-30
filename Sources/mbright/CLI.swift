import Foundation

let usage = """
mbright — control monitor brightness from the command line

USAGE
  mbright list                     list displays (0 = built-in, 1.. = externals left→right)
  mbright get <target>             print brightness (0–100)
  mbright set <target> <0-100>     set brightness
  mbright up <target> [step]       raise brightness (default step 6)
  mbright down <target> [step]     lower brightness

  mbright daemon [--verbose] [--no-menu]  run the menu bar + hotkey daemon in the foreground
  mbright install                  install the daemon as a LaunchAgent (runs at login)
  mbright uninstall [--all]        remove the LaunchAgent (--all also removes app, CLI link and config)
  mbright reload                   make the running daemon re-read its config
  mbright config                   print the config path (creates the default if missing)

  <target> is a number, "builtin", "all", "external", or part of a display name.
  Add --json to any command for machine-readable output.
"""

struct DisplayJSON: Codable {
    let id: Int
    let name: String
    let builtIn: Bool
    let controllable: Bool
    let brightness: Int?
    let serial: String?
    let connection: Connection?
    let mode: Display.Mode
    let ddcAvailable: Bool
    let method: DimMethod?   // software-dimmed displays: how
    let extended: Bool?      // DDC displays: dims past the backlight minimum
}

func json(_ d: Display, brightness: Int?) -> DisplayJSON {
    DisplayJSON(id: d.index, name: d.name, builtIn: d.isBuiltIn, controllable: d.canControl,
                brightness: brightness, serial: d.serial, connection: d.connection,
                mode: d.mode, ddcAvailable: d.ddcAvailable,
                method: d.usesSoftware ? d.method : nil, extended: d.mode == .ddc ? d.extendedSplit != nil : nil)
}

func printJSON<T: Encodable>(_ value: T) {
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    print(String(data: try! enc.encode(value), encoding: .utf8)!)
}

func fail(_ msg: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write((msg + "\n").data(using: .utf8)!)
    exit(code)
}

func resolve(_ target: String, in displays: [Display]) -> [Display] {
    switch target.lowercased() {
    case "all": return displays
    case "external", "externals": return displays.filter { !$0.isBuiltIn }
    case "builtin", "built-in", "laptop": return displays.filter { $0.isBuiltIn }
    default:
        if let n = Int(target) { return displays.filter { $0.index == n } }
        return displays.filter { $0.name.lowercased().contains(target.lowercased()) }
    }
}


func runCLI(_ argv: [String]) -> Never {
    var args = argv
    let asJSON = args.contains("--json")
    args.removeAll { $0 == "--json" }

    guard let command = args.first, command != "-h", command != "--help", command != "help" else {
        print(usage); exit(0)
    }

    switch command {
    case "daemon": runDaemon(verbose: args.contains("--verbose"), menu: !args.contains("--no-menu"))
    case "install": installAgent()
    case "uninstall": uninstallAgent(all: args.contains("--all"))
    case "reload": reloadAgent()
    case "config": printConfigPath()
    default: break
    }

    let displays = DisplayManager.list()
    if ["get", "set", "up", "down"].contains(command), args.count >= 2, !IPC.daemonRunning,
       let d = resolve(args[1], in: displays).first(where: { $0.mode == .software }) {
        fail("display \(d.index) uses software dimming; start the daemon (mbright install)")
    }

    if ["get", "set", "up", "down"].contains(command), args.count >= 2, !IPC.daemonRunning,
       resolve(args[1], in: displays).contains(where: { $0.extendedSplit != nil }) {
        FileHandle.standardError.write("note: extended dimming needs the daemon; using the backlight only\n".data(using: .utf8)!)
    }

    switch command {
    case "list", "ls":
        if asJSON {
            printJSON(displays.map { json($0, brightness: $0.getBrightness()) })
        } else {
            for d in displays {
                let b = d.getBrightness().map { "\($0)%" } ?? (d.canControl ? "no reply" : "not controllable")
                let conn = d.isBuiltIn ? "built-in" : (d.connection?.summary ?? "unknown connection")
                print("\(d.index)  \(d.name.padding(toLength: 24, withPad: " ", startingAt: 0))  \(b.padding(toLength: 8, withPad: " ", startingAt: 0))  \(conn)\(d.mode == .software ? " · software dimming" : "")")
                if d.mode == .software, !d.ddcAvailable { print("   ↳ \(d.ddc == nil ? "no DDC channel found" : "DDC blocked by the adapter or monitor"); dimming the picture instead") }
            }
        }

    case "get", "set", "up", "down":
        guard args.count >= 2 else { fail(usage, code: 2) }
        let targets = resolve(args[1], in: displays)
        if targets.isEmpty { fail("no display matches '\(args[1])'. Run `mbright list`.") }

        var results: [DisplayJSON] = []
        var anyFailed = false
        for d in targets {
            var value: Int?
            switch command {
            case "get":
                value = d.getBrightness()
            case "set":
                guard args.count >= 3, let v = Int(args[2]) else { fail("usage: mbright set <target> <0-100>", code: 2) }
                value = d.setBrightness(v) ? max(0, min(100, v)) : nil
            default:
                let step = args.count >= 3 ? (Int(args[2]) ?? 6) : 6
                if let cur = d.getBrightness() {
                    let next = max(0, min(100, cur + (command == "up" ? step : -step)))
                    value = d.setBrightness(next) ? next : nil
                }
            }
            if value == nil { anyFailed = true }
            results.append(json(d, brightness: value))
            if !asJSON {
                print("\(d.index)  \(d.name): \(value.map { "\($0)%" } ?? "FAILED")")
            }
        }
        if asJSON { printJSON(results) }
        exit(anyFailed ? 1 : 0)

    default:
        fail("unknown command '\(command)'\n\n\(usage)", code: 2)
    }
    exit(0)
}
