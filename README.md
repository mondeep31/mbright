<p align="center"><img src="assets/logo.svg" width="140" alt="mbright logo"></p>

<h1 align="center">mbright</h1>

<p align="center">
  Per-monitor brightness control for Apple Silicon Macs: CLI, menu bar sliders, global hotkeys, and an agent skill.
  <br><br>
  <a href="https://github.com/mondeep31/mbright/actions/workflows/ci.yml"><img src="https://github.com/mondeep31/mbright/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="MIT"></a>
  <img src="https://img.shields.io/badge/macOS-13%2B%20%C2%B7%20Apple%20Silicon-black" alt="macOS 13+ Apple Silicon">
</p>

---

macOS only controls the brightness of the built-in screen and Apple displays. External monitors expose brightness over **DDC/CI**, a small protocol on the display cable's I²C channel, and macOS ships no UI for it. Tools like MonitorControl change the monitor *under the mouse*. **mbright** gives every monitor its own keys, a slider, and a scriptable CLI. Because the CLI has a `--json` mode, AI agents can drive it too.

```console
$ mbright list
0  Built-in Retina Display   25%   built-in
1  MSI MP275QPG              19%   HDMI port (Port-HDMI@3)

$ mbright set 1 40
1  MSI MP275QPG: 40%
```

<p align="center"><img src="assets/screenshots/menu-bar.png" width="290" alt="mbright menu bar: brightness sliders for the built-in display and an external monitor using software dimming"></p>

## Features
- **CLI**: `list`, `get`, `set`, `up`, `down`. Targets can be a number, `builtin`, `external`, `all`, or part of a name. `--json` gives structured output.
- **Global hotkeys**: one key pair per monitor (defaults below). Plain F1/F2 stay native for the laptop.
- **Menu bar app**: a live slider per display, kept in sync with hotkey changes.
- **Native Settings window**: record shortcuts, set step sizes, launch at login, see display and connection info.
- **Connection detection**: tells the Mac's own HDMI port apart from direct USB-C, USB-C adapters, MST hubs, and Thunderbolt docks, with a note on how well DDC works on each.
- **Agent skill**: [`skills/mbright/SKILL.md`](skills/mbright/SKILL.md) teaches Claude Code, Codex, and other agents to run "dim my monitor" through the CLI.

## Default hotkeys
| Keys | Action |
|---|---|
| ⌃F1 / ⌃F2 | monitor 1 down / up |
| ⌃⌥F1 / ⌃⌥F2 | monitor 2 down / up |
| ⌃⌥⌘F1 / ⌃⌥⌘F2 | all displays down / up |
| ⌃⌥↓ / ⌃⌥↑ | display under the mouse down / up |
| add ⇧ to any of the above | fine step (2% instead of 6%) |

Monitors are numbered left → right by screen arrangement (0 is the built-in display). Both keyboard modes work: brightness media keys, and real F-keys with fn. Change the keys in **Settings → Shortcuts** or in `~/.config/mbright/config.json`.

## Install
Requires an Apple Silicon Mac, macOS 13 or later, and Swift 5.10 or later. Xcode isn't needed: the Command Line Tools (`xcode-select --install`) are enough.

> **Tested only on a MacBook Pro with Apple M5.** Other Apple Silicon Macs should work, but they haven't been tested.

### Homebrew (recommended)
```bash
brew tap mondeep31/tap
brew trust --formula mondeep31/tap/mbright   # Homebrew 7+ only loads trusted third-party formulae
brew install mbright
mbright install                              # menu bar app, hotkeys, start at login
```
Homebrew builds mbright from source, so macOS doesn't flag it as a downloaded app. `mbright install` then sets up the menu bar app and login item. After `brew upgrade mbright`, run `mbright install` again so the app picks up the new version. The formula lives in [mondeep31/homebrew-tap](https://github.com/mondeep31/homebrew-tap).

To remove a Homebrew install: `mbright uninstall --all && brew uninstall mbright`, then remove mbright under Privacy & Security → Accessibility.

### From source
```bash
git clone https://github.com/mondeep31/mbright.git && cd mbright
swift build -c release
.build/release/mbright install
```

`install` does the following:
1. Builds `~/Applications/mbright.app` with its icon.
2. Signs it.
3. Links `~/.local/bin/mbright` to the app binary so the CLI works anywhere.
4. Installs a LaunchAgent (`com.mbright.daemon`) that runs the menu bar and hotkeys at login.

Then grant **mbright** under System Settings → Privacy & Security → **Accessibility**. Only the hotkeys need it; the sliders and CLI work without it.

Prebuilt `tar.gz` archives are attached to each [release](https://github.com/mondeep31/mbright/releases). To use one, run `xattr -dr com.apple.quarantine mbright-*/ && mbright-*/bin/mbright install`.

`mbright uninstall` removes the LaunchAgent. `uninstall --all` also removes the app, the CLI link, and the config.

### Signing (why the permission sometimes resets)
macOS ties the Accessibility grant to the app's code signature. `install` picks the first of these it finds:
1. `MBRIGHT_SIGN_IDENTITY`, set to an identity's name or SHA-1, or `-` to force ad-hoc signing.
2. A **Developer ID Application** or **Apple Development** identity in your keychain.
3. An identity whose name starts with "mbright".

If none of these exist, it signs ad-hoc. An ad-hoc signature changes with every build, so you have to grant Accessibility again after each rebuild. Any certificate keeps the grant across rebuilds; a free Apple Development certificate from Xcode works.

## Software dimming
Some hubs and USB-C adapters block DDC, so the monitor can't be told to change its backlight. When mbright can't get a valid DDC reply from a monitor (`mbright list` shows `· software dimming`), it dims that display in software instead, by scaling its gamma table (the default) or with a dark overlay. Sliders, hotkeys, and the CLI work as usual.
- It dims the picture, not the backlight, so blacks stay as bright as the backlight makes them. The slider is mapped to light output (compensating for display gamma), so it feels like a backlight: 50% looks half as bright and 0% is about 12% of full light, never black.
- It can only darken. The monitor's own backlight stays wherever it was last set, so set the monitor's OSD brightness high (or run `mbright set 1 100` while it's still on a DDC-capable connection) before using it behind a hub.
- Gamma dimming scales the display's own calibrated gamma table instead of replacing it, so its colour profile is kept.
- It needs the daemon (`mbright install`): gamma only lasts while the process that set it lives. CLI commands on a software display go through the daemon and fail with a clear error if it isn't running. Quitting the daemon restores normal gamma.
- The value is saved in `~/.config/mbright/state.json` and re-applied after login, wake, and display changes.
- Override the choice per display in **Settings → Displays**, or in `config.json` (key is the serial or part of the name; `mode` is `auto`, `ddc`, or `software`):
```json
"displays": { "YOUR-MONITOR-SERIAL": { "mode": "software" } }
```

### Shade method
Gamma tables fight with Night Shift and HDR. With `"softwareMethod": "shade"` (in **Settings → General**, or per display with `"method": "shade"` in `displays`), mbright instead covers the display with a black, click-through window whose opacity follows the slider. Colour profiles, Night Shift and HDR keep working, and screenshots show the undimmed picture. The shade also dims the menu bar and Dock of that display, and it disappears when the daemon quits.
```json
"softwareMethod": "gamma",
"displays": { "YOUR-MONITOR-SERIAL": { "method": "shade" } }
```

### Extended dimming
A DDC monitor's backlight stops at its minimum, which can still be too bright at night. With `"extendedDimming": true` (off by default), the lower part of the slider keeps dimming in software once the backlight reaches 0: slider values from `extendedSplit` (default 20, range 10-40) up to 100 drive the backlight, and values below it dim the picture with the backlight at 0. Hotkeys, sliders, and the CLI all use the combined value. The CLI needs the daemon for this; without it only the backlight moves, and it prints a note.
```json
"extendedDimming": true,
"extendedSplit": 20
```

### DDC vs software dimming
Software dimming does the job, but it's a fallback. Use a DDC-capable connection when you can: the Mac's HDMI port, a direct USB-C → DisplayPort cable, or a hub that forwards DDC.

| | DDC (backlight) | Software dimming (hub/adapter) |
|---|---|---|
| What changes | the monitor's backlight | the picture signal (gamma table) |
| Contrast at low brightness | kept: image stays clear | lower: whites and blacks move together, so it can feel murky (shade is the same) |
| Range | the monitor's full 0–100 | from the monitor's own OSD brightness down to about 12% of it |
| Persists without mbright | yes, the monitor stores it | no, it's reset when mbright quits |
| Colour profile / Night Shift on that screen | untouched | gamma keeps the calibrated profile but conflicts with Night Shift and HDR; shade works with both |
| Needs | a link that passes DDC | the mbright daemon running |

### Tested connections
All tested on a MacBook Pro (Apple M5).

| Connection | Monitor | Result |
|---|---|---|
| Mac HDMI port → HDMI | MSI MP275QPG, Lenovo R27q-30 | ✅ DDC (backlight) |
| USB-C → Amazon Basics 8-in-1 hub → HDMI | MSI MP275QPG | ❌ DDC: the bridge answers with the monitor's EDID → software dimming |
| USB-C → Honeywell USB-C-to-HDMI adapter → HDMI | Lenovo R27q-30 | ❌ DDC: the adapter rejects DDC writes → software dimming |

Two identical monitors are told apart by a match score (registry location, EDID serial, manufacture date, name), so each one keeps its own port, DDC channel, and brightness even when they have no serial.

### Why a hub can work on Linux but not on a Mac
On Linux, the GPU driver exposes each DisplayPort output's I²C-over-AUX channel as `/dev/i2c-N`, and `ddcutil` talks to it directly. Many hub bridge chips forward those raw transactions to the monitor. On Apple Silicon, the display coprocessor (DCP) firmware owns that channel. Apps only get the private `IOAVService` I²C calls, and behind some bridges those calls reach the bridge instead of the monitor. On one tested Amazon Basics 8-in-1 hub, `0x37` returned the bridge's cached EDID and `0xB7` returned junk, so DDC can't work there and mbright falls back to software dimming. Windows' monitor API also often fails behind converters. Run `poc/ddc_probe.swift` to see what your adapter returns.

## What mbright changes on your Mac and monitor
- **Monitor:** over DDC, mbright sends the same brightness command as the monitor's buttons, and the monitor stores it. Slider drags are coalesced into a few writes, the same approach MonitorControl and BetterDisplay use. Behind a blocking hub, nothing is written to the monitor; only read requests are sent while probing.
- **No system files.** Everything lives in your home folder:
  - `~/Applications/mbright.app`
  - `~/.local/bin/mbright` (a symlink)
  - `~/.config/mbright/` (`config.json`, `state.json`)
  - `~/Library/LaunchAgents/com.mbright.daemon.plist`
  - `~/Library/Logs/mbright.log`
  - `~/Library/Application Support/mbright/daemon.sock` (owner-only)
- **Built-in display:** uses the same `DisplayServices` call as the F1/F2 keys.
- **Gamma (software dimming only):** affects only the dimmed display, and is restored when mbright quits or crashes, or when set to 100%. mbright resets ColorSync gamma when it starts and on display changes, to read each display's calibrated table.
- **Shade (software dimming only):** one borderless, click-through window per dimmed display. It lives only while the daemon runs.
- **Accessibility / key events:** mbright needs this permission for the hotkeys. It only acts on the configured shortcut combinations and passes every other key through untouched. Keystrokes are never logged, except that `--verbose` logs key codes pressed with a modifier, for debugging.
- **Uninstall:** run `mbright uninstall --all`, then remove mbright under Privacy & Security → Accessibility. Monitors keep the last brightness they were set to, as if you had used their buttons.

## For agents
```bash
mbright list --json
mbright down external 10
mbright set all 30 --json
```
Link the skill into your agent's skills folder:
```bash
ln -s "$PWD/skills/mbright" ~/.claude/skills/mbright   # Claude Code
ln -s "$PWD/skills/mbright" ~/.codex/skills/mbright    # Codex
```

## How it works
```
 keyboard ──► CGEventTap ──► BrightnessController ──► DDCService ──► IOAVService I²C ──► monitor
 menu slider ───────────────►   (cache, coalescing,     (VCP 0x10)
 CLI ───────────────────────►    one write in flight)
   (software displays: via          ├──► DisplayServices (built-in panel)
    the daemon's socket)            └──► SoftwareDimmer (gamma or Shade, when DDC is blocked
                                          or below the backlight minimum)
```
- **DDC on Apple Silicon**: Apple Silicon has no `IOFramebuffer` I²C, so mbright sends DDC packets through the private `IOAVServiceWriteI2C` / `ReadI2C` calls on each external `DCPAVServiceProxy`. It matches each service to its screen through the `IOMobileFramebufferShim` registry entry: vendor/model must agree, and the registry location from CoreDisplay's info dictionary, the serial, the manufacture date and the name raise the score, so identical monitors pair correctly.
- **Built-in display**: uses the private `DisplayServices` framework, the same path the F1/F2 keys use.
- **Hotkeys**: a session event tap decodes both `NX_SYSDEFINED` brightness media keys and plain F-key presses. It matches exact modifier sets and swallows matched events, so the laptop doesn't change at the same time.
- **Smooth sliders**: DDC writes take roughly 50–100 ms. Slider drags keep only the latest value per display with one write in flight, and held hotkeys add up their deltas into a single write.
- **Connection detection**: reads `IOPortTransportStateDisplayPort` nodes: the parent port type, the downstream-facing port type, sink count, and whether a CIO/Thunderbolt transport is active.

## Project layout
```
Sources/mbright/
  DDC.swift                  DDC/CI over IOAVService
  Displays.swift             display discovery, built-in + external brightness
  SoftwareDimmer.swift       gamma-based dimming for displays without DDC
  Shade.swift                overlay-window dimming (alternative to gamma)
  IPC.swift                  CLI -> daemon socket for software displays
  Connection.swift           HDMI / USB-C / hub / dock detection
  Config.swift               config file + key binding parser
  BrightnessController.swift shared cache and write coalescing
  HotkeyDaemon.swift         event tap, key decoding, run loop
  MenuBar.swift              status item with sliders
  SettingsWindow.swift       native Settings window (AppKit + SwiftUI)
  Install.swift              app bundle, signing, LaunchAgent
  CLI.swift / main.swift     command-line interface
poc/                         DDC proof of concept, ddc_probe (hub/adapter diagnosis), synthetic key poster
skills/mbright/              agent skill
```

## Troubleshooting
- **`brew install` fails with "Your Xcode is too outdated" or "Your Command Line Tools (CLT) does not support macOS …"**: Homebrew needs tools that match your macOS. If you don't use Xcode, remove it and install current Command Line Tools:
  ```bash
  osascript -e 'tell application "Finder" to delete POSIX file "/Applications/Xcode.app"'   # moves Xcode to the Trash
  sudo rm -rf /Library/Developer/CommandLineTools
  xcode-select --install
  sudo xcode-select -s /Library/Developer/CommandLineTools
  ```
  If you do use Xcode, update it from the App Store instead. Then `brew doctor` should be clean.
- **`Refusing to load formula … from untrusted tap`**: run `brew trust --formula mondeep31/tap/mbright` (Homebrew 7+).
- **"no reply" / not controllable**: the monitor ignored DDC. Turn on DDC/CI in the monitor's on-screen menu. Some USB-C adapters, MST hubs, and DisplayLink docks don't forward DDC.
- **`swiftc -O poc/ddc_probe.swift -o /tmp/ddc_probe && /tmp/ddc_probe`** shows what the DDC channel returns. If the replies are EDID bytes (`00 ff ff ff ff ff ff 00 …`) instead of a VCP reply, your adapter blocks DDC; mbright falls back to [software dimming](#software-dimming). Before giving up, mbright also tries the bridge address `0xB7`, which some USB-C bridges (MegaChips MCDP29xx) use to forward DDC/CI to the monitor. It is only used when a valid brightness reply comes back.
- **Built-in HDMI on base M1/M2** often blocks DDC. USB-C works on those Macs, and M2 Pro, M3 and later are fine.
- **Hotkeys do nothing**: check that Accessibility is granted (the log shows `event tap active`), then run `mbright daemon --verbose --no-menu` to see each decoded key.
- Log: `~/Library/Logs/mbright.log`.

## Releasing
1. Bump `CFBundleShortVersionString` in `Sources/mbright/Install.swift`, commit, then tag and push: `git tag -a vX.Y.Z -m "…" && git push origin main vX.Y.Z`.
2. The [Release workflow](.github/workflows/release.yml) builds and attaches `mbright-vX.Y.Z-macos-arm64.tar.gz` and its SHA-256.
3. Update the Homebrew formula in [mondeep31/homebrew-tap](https://github.com/mondeep31/homebrew-tap): set `url` to the tag's source archive and `sha256` to `curl -sL https://github.com/mondeep31/mbright/archive/refs/tags/vX.Y.Z.tar.gz | shasum -a 256`. The tap's CI audits, builds and tests the formula on every push.

## Acknowledgements
The DDC packet format and the Apple Silicon IOAVService approach follow [MonitorControl](https://github.com/MonitorControl/MonitorControl) (MIT). Four more ideas come from it, reimplemented here: scaling the display's calibrated gamma table, score-based pairing of displays and framebuffers, the shade overlay as an alternative to gamma, and extended dimming below the backlight minimum.

## License
[MIT](LICENSE)
