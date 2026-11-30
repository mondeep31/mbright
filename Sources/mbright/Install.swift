import Foundation

private let label = "com.mbright.daemon"
private var home: URL { FileManager.default.homeDirectoryForCurrentUser }
private var appURL: URL { home.appendingPathComponent("Applications/mbright.app") }
private var appBinary: URL { appURL.appendingPathComponent("Contents/MacOS/mbright") }
private var installedBinary: URL { home.appendingPathComponent(".local/bin/mbright") }  // symlink to appBinary
private var plistURL: URL { home.appendingPathComponent("Library/LaunchAgents/\(label).plist") }
private var logURL: URL { home.appendingPathComponent("Library/Logs/mbright.log") }
private var domain: String { "gui/\(getuid())" }

@discardableResult
func run(_ path: String, _ args: [String]) -> (status: Int32, out: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
}

/// A stable code-signing identity, so macOS keeps the Accessibility grant across rebuilds.
/// `MBRIGHT_SIGN_IDENTITY` wins (a name or SHA-1, "-" forces ad-hoc); otherwise the first
/// Developer ID Application / Apple Development / "mbright" identity in the keychain is used.
private func signingIdentity() -> (hash: String, name: String)? {
    let env = ProcessInfo.processInfo.environment["MBRIGHT_SIGN_IDENTITY"]
    if env == "-" { return nil }
    let out = run("/usr/bin/security", ["find-identity", "-v", "-p", "codesigning"]).out
    // Lines look like:  1) <SHA1> "Apple Development: Name (TEAMID)"
    let ids: [(hash: String, name: String)] = out.split(separator: "\n").compactMap { line in
        let parts = line.split(separator: "\"", omittingEmptySubsequences: false)
        guard parts.count >= 2, let hash = parts[0].split(separator: " ").last, hash.count == 40 else { return nil }
        return (String(hash), String(parts[1]))
    }
    if let env { return ids.first { $0.hash == env || $0.name == env } ?? (env, env) }
    for prefix in ["Developer ID Application", "Apple Development", "mbright"] {
        if let id = ids.first(where: { $0.name.hasPrefix(prefix) }) { return id }
    }
    return nil
}

/// Finds assets/AppIcon.icns by walking up from the binary's directory (e.g. .build/release -> project root).
private func findIcon(from exe: URL) -> URL? {
    var dir = exe.deletingLastPathComponent()
    while dir.path != "/" {
        // assets/ in a source checkout or release archive; share/mbright/assets/ in a Homebrew keg.
        for rel in ["assets/AppIcon.icns", "share/mbright/assets/AppIcon.icns"] {
            let c = dir.appendingPathComponent(rel)
            if FileManager.default.fileExists(atPath: c.path) { return c }
        }
        dir.deleteLastPathComponent()
    }
    return nil
}

private func buildApp(from src: URL) throws {
    let fm = FileManager.default
    let resources = appURL.appendingPathComponent("Contents/Resources")
    try fm.createDirectory(at: appBinary.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fm.createDirectory(at: resources, withIntermediateDirectories: true)
    if src.path != appBinary.path {
        try? fm.removeItem(at: appBinary)
        try fm.copyItem(at: src, to: appBinary)
    }
    let icon = resources.appendingPathComponent("AppIcon.icns")
    if let found = findIcon(from: src) {
        try? fm.removeItem(at: icon)
        try fm.copyItem(at: found, to: icon)
    } else if !fm.fileExists(atPath: icon.path) {
        print("warning: assets/AppIcon.icns not found near \(src.path); the app will have a generic icon")
    }
    let info: [String: Any] = [
        "CFBundleIdentifier": "com.mbright.app",
        "CFBundleName": "mbright",
        "CFBundleDisplayName": "mbright",
        "CFBundleExecutable": "mbright",
        "CFBundleIconFile": "AppIcon",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "0.3.2",
        "LSUIElement": true,
        "LSMinimumSystemVersion": "13.0",
    ]
    try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        .write(to: appURL.appendingPathComponent("Contents/Info.plist"))
}

func installAgent() -> Never {
    let fm = FileManager.default
    ensureDefaultConfig()
    guard let src = Bundle.main.executableURL?.resolvingSymlinksInPath() else { fail("cannot locate running binary") }
    do {
        try fm.createDirectory(at: installedBinary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Stop the old daemon first so we are not replacing a running binary.
        run("/bin/launchctl", ["bootout", "\(domain)/\(label)"])
        try buildApp(from: src)
    } catch { fail("install failed: \(error)") }
    let identity = signingIdentity()
    let cs = run("/usr/bin/codesign", ["-f", "-s", identity?.hash ?? "-", "-i", "com.mbright.app", appURL.path])
    if cs.status != 0 { print("warning: codesign failed: \(cs.out)") }
    else if let identity { print("Signed with \"\(identity.name)\" (Accessibility survives rebuilds).") }
    else { print("Signed ad-hoc: Accessibility must be re-granted after each rebuild. See README → Signing.") }
    // The CLI path becomes a symlink into the app (replaces the old standalone copy).
    try? fm.removeItem(at: installedBinary)
    do { try fm.createSymbolicLink(at: installedBinary, withDestinationURL: appBinary) } catch { fail("could not link \(installedBinary.path): \(error)") }

    let plist: [String: Any] = [
        "Label": label,
        "ProgramArguments": [appBinary.path, "daemon"],
        "RunAtLoad": true,
        "KeepAlive": ["SuccessfulExit": false],  // "Quit mbright" stays quit until next login; crashes restart
        "StandardOutPath": logURL.path,
        "StandardErrorPath": logURL.path,
    ]
    do {
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: plistURL)
    } catch { fail("could not write plist: \(error)") }

    run("/bin/launchctl", ["bootout", "\(domain)/\(label)"])
    run("/bin/launchctl", ["enable", "\(domain)/\(label)"]) // install implies launch at login
    let r = run("/bin/launchctl", ["bootstrap", domain, plistURL.path])
    if r.status != 0 { fail("launchctl bootstrap failed (\(r.status)): \(r.out)") }

    print("""
    Installed. App: \(appURL.path)
    CLI: \(installedBinary.path) -> app binary
    LaunchAgent: \(plistURL.path)
    Log: \(logURL.path)

    Grant Accessibility to \(appURL.path):
      System Settings -> Privacy & Security -> Accessibility (add it with "+" if missing).
    The daemon notices the grant within 2 s; no restart is needed. The menu bar works without it.
    Make sure ~/.local/bin is on your PATH to use `mbright` from anywhere.
    """)
    exit(0)
}

func uninstallAgent(all: Bool) -> Never {
    let r = run("/bin/launchctl", ["bootout", "\(domain)/\(label)"])
    if r.status != 0 { print("launchctl bootout: \(r.out.trimmingCharacters(in: .whitespacesAndNewlines)) (agent may not have been loaded)") }
    try? FileManager.default.removeItem(at: plistURL)
    print("LaunchAgent removed.")
    if all {
        for u in [installedBinary, appURL, configDirectory] { try? FileManager.default.removeItem(at: u) }
        print("Removed \(installedBinary.path), \(appURL.path) and \(configDirectory.path).")
    } else {
        print("Kept \(appURL.path), \(installedBinary.path) and \(configDirectory.path) (use --all to remove).")
    }
    exit(0)
}

func reloadAgent() -> Never {
    let r = run("/bin/launchctl", ["kill", "HUP", "\(domain)/\(label)"])
    if r.status != 0 { fail("reload failed: \(r.out)") }
    print("Sent SIGHUP to \(label).")
    exit(0)
}
