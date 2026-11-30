---
name: mbright
description: Control screen brightness on this Mac — the built-in display and external monitors (DDC/CI). Use whenever the user asks to dim, brighten, check, or set brightness of the laptop screen, an external monitor, "monitor 1/2", or all screens, or to list connected displays and how they're connected (HDMI, USB-C, hub, dock).
---

# mbright — display brightness CLI

`mbright` is installed at `~/.local/bin/mbright` (symlink into `~/Applications/mbright.app`). Use the full path if `mbright` isn't on PATH. Source: https://github.com/mondeep31/mbright.

## Commands
```bash
mbright list --json              # always start here if unsure which display is which
mbright get <target> --json      # current brightness 0–100
mbright set <target> <0-100>     # absolute
mbright up <target> [step]       # relative, default step 6
mbright down <target> [step]
```

`<target>`:
- `0` / `builtin` / `laptop` — built-in display
- `1`, `2`, … — external monitors, numbered **left → right** by screen arrangement
- `external` — every external monitor
- `all` — every display
- any part of a display name, case-insensitive (e.g. `msi`)

Add `--json` for structured output. Exit code is 0 on success, 1 if a display failed or nothing matched, 2 for usage errors.

`list --json` gives one object per display: `id`, `name`, `builtIn`, `controllable`, `brightness`, `serial`, `mode` (`builtin`, `ddc`, or `software`), `ddcAvailable`, and `connection` (`kind` is one of `hdmi-port`, `usb-c-direct`, `usb-c-adapter`, `usb-c-hub-mst`, `thunderbolt-dock`, or `unknown`, followed by `port`, `downstream`, and `note`).

## How to act
- "Dim my monitor" / "make the external screen darker": if there is exactly one external display, use `down external`. If there are several, run `list --json` and pick the right one, or ask.
- "Set everything to 40": `set all 40`.
- "How bright is it": `get all --json`, then answer in one line.
- Values are percentages, so clamp to 0–100. Choose a sensible step yourself for "a bit" (about 10) or "a lot" (about 30).
- After changing brightness, report the new values in one short line.
- `mode: software` means the display is dimmed through its gamma table (a hub or adapter blocks DDC; it dims the picture, 0% is about 12% of full light, and it can only darken below the monitor's own OSD brightness). That needs the daemon running; without it the command fails with "uses software dimming; start the daemon". Don't restart the daemon yourself, tell the user.
- `list --json` also shows `method` (`gamma` or `shade`) for software-dimmed displays and `extended` (bool) for DDC ones. With `extended: true` the lower part of the 0–100 scale dims in software after the backlight hits 0; that needs the daemon, so a CLI run without it moves the backlight only. Don't change these settings yourself.
- If `controllable` is false or a command fails, the monitor didn't answer DDC. Show the `connection.note`. Common causes are a hub or adapter that blocks DDC, or DDC/CI being turned off in the monitor's on-screen menu.

## Don't
- Don't kill or restart the `com.mbright.daemon` LaunchAgent (it runs the menu bar and hotkeys), and don't edit `~/.config/mbright/config.json`, unless the user asks. Hotkeys and settings live in the mbright menu bar → Settings….
- Don't run `mbright install` or `uninstall` unasked.
