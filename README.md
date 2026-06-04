# GridTerm

A tiny macOS **menu-bar app** that snaps your **Terminal.app** windows into a
perfect grid — **2×2 (4)**, **3×3 (9)**, or **4×4 (16)** — and labels each zone
both in the window's **title bar** and via a flash **overlay** on screen, so you
can track which terminal is doing what.

Each zone is also **color-coded by status** (green = working, orange = needs input,
blue = done), auto-detected from each terminal — handy for tracking parallel
Claude Code sessions.

## Install on any Mac

Requires the Xcode command-line tools (`xcode-select --install`) for `swiftc`.

```bash
git clone https://github.com/zenli0626/gridterm.git
cd gridterm
./build.sh            # → GridTerm.app (ad-hoc signed)
open GridTerm.app     # menu-bar ▦ icon appears; no Dock icon
```

On the first tile, macOS asks to let GridTerm control Terminal — click **OK**
(Automation permission; no Accessibility needed). To start at login, add
`GridTerm.app` under **System Settings → General → Login Items**.

## Use

Menu-bar icon (▦) → **Tile 2×2 / 3×3 / 4×4**, or global hotkeys:

| Hotkey | Layout |
|---|---|
| ⌃⌥4 | 2×2 (4 zones) |
| ⌃⌥9 | 3×3 (9 zones) |
| ⌃⌥G | 4×4 (16 zones) |
| ⌃⌥S | Refresh status colors |

## Status colors

Each zone is color-coded by the live state of its terminal (auto-detected from the
foreground process + visible text — tuned for Claude Code sessions):

| Color | Meaning | Detected when |
|---|---|---|
| 🟢 green | **working** | "esc to interrupt" is showing, or a process is busy |
| 🟠 orange | **needs input** | a prompt is waiting (e.g. "Do you want…", a y/n / numbered choice) |
| 🔵 blue | **done** | idle at the prompt, nothing running |

The color shows on the overlay box **and** as an emoji prefix in each window's title
bar (`🟢 Z3 · art-UI`). **Refresh status** (⌃⌥S) re-reads every zone without moving
windows. **Live status overlay** keeps the colored overlay up and auto-refreshes
every 3s — toggle it from the menu.

- The N **frontmost** Terminal windows fill the grid left→right, top→bottom
  (Z1 = top-left). Extra windows are left untouched.
- **Label zones…** opens an editor — type a name per zone (e.g. `referral`,
  `art-UI`, `email`). Saving re-tiles and writes `Z3 · art-UI` into each window's
  title bar. Labels persist across launches.
- Tiling flashes a translucent **Z1…Zn overlay** so you can eyeball the map.
- **Re-tile last** repeats the previous layout.

## Build

```bash
cd ~/Claude/Tools/GridTerm
./build.sh          # → GridTerm.app (ad-hoc signed)
open GridTerm.app   # menu-bar icon appears; no Dock icon (LSUIElement)
```

Install permanently: `cp -R GridTerm.app /Applications/` and add it to
**System Settings → General → Login Items** to start at login.

## Permissions

On the **first tile**, macOS asks to let GridTerm control **Terminal**
(Automation / Apple Events) — click **OK**. If you missed it:
**System Settings → Privacy & Security → Automation → GridTerm → Terminal ✔**.
No Accessibility permission is needed.

## Notes / limits

- Tiles on the **primary screen** (the one with the menu bar). Multi-monitor
  targeting isn't handled in v1.
- Uses `visibleFrame`, so it respects the menu bar and Dock.
- Terminal-only by design. (Generic any-window tiling would need the
  Accessibility API — easy to add later if you want it.)
