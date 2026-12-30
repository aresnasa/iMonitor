# iMonitor

A macOS menu bar system monitor that displays CPU, Memory, GPU, disk I/O and network speed per process.

## Features

- **System Metrics** — Real-time CPU, Memory, and GPU utilization with animated bar charts in the menu bar, plus system-wide disk read/write throughput in the panel and tooltip
- **Network Monitoring** — Upload/download speed with per-process breakdown
- **Adjustable Menu Bar Width** — The CPU/memory/network slot has a configurable fixed width (Settings › Menu Bar Icon), so it can sit tight against the next icon without shifting as speeds change
- **Per-Process Details** — CPU%, memory, GPU%, disk read/write and network for each process; sort by any metric (including download, upload, disk read or disk write) from the Sort menu or by clicking its value in a process row
- **Hide Menu Bar Icons** — An arrow and separator that tuck icons you choose out of sight (ported from Hidden Bar), with auto-collapse and expand-on-hover
- **Hidden Icons Dropdown** — Double-click the arrow (or the iMonitor icon) to list every menu-bar icon in one dropdown — fully hidden ones and icons squeezed behind the notch included — click to open, ⌘-drag to rearrange, without expanding the bar
- **Screen Lock (Input Lock)** — Cover every display and block keyboard/mouse input without locking the macOS session. Unlock with a password or, on Touch ID Macs, the fingerprint sensor. The password defaults to `universe42` and can be customized in Settings with no complexity rules; `universe42` always unlocks and clears a custom password. The lock shortcut is configurable (default ⌃⌥⌘L), and the input hook exists only while the lock is on.
- **Screen Capture** — Global shortcuts save the display under the pointer as a PNG screenshot, an animated GIF, or an editable SVG. All three shortcuts and the GIF length are configurable; the SVG is rebuilt from vector rectangles rather than embedding a bitmap.
- **Dark Mode** — Automatically adapts to system appearance
- **Universal Binary** — Native support for Apple Silicon (arm64) and Intel (x86_64)

## System Metrics

CPU, memory and GPU update at the system sampling interval (5 s by default);
network rates come from `nettop` (2 s). The panel overview adds disk read and
write throughput, summed from the IORegistry's `IOBlockStorageDriver`
counters across every block device; an added or ejected disk only resets its
own baseline. Per-process disk activity comes from `proc_pid_rusage` and is
shown as bytes transferred during each system sample. The **NET** and **DISK**
buttons sort directly by download-plus-upload and read-plus-write totals; their
adjacent chevrons offer individual download/upload or read/write metrics.
Clicking any metric in a process row selects that exact sort; click it again to
reverse the order. Processes owned by other users can report no per-process
disk counters (macOS restricts `proc_pid_rusage`), but their I/O is still
included in the system totals.

## Menu Bar Icons (Hidden Bar)

Click the arrow to hide the icons to its left; click it again to bring them back
out, to the left of the arrow. **Double-click** the arrow instead to open a
dropdown below it listing **all** menu-bar icons — the fully hidden ones and the
icons squeezed behind the camera notch included — while the bar stays collapsed:
click an entry to open it, or ⌘-drag entries to rearrange the bar.

**⌘-drag the `|` separator** to choose which icons get hidden: everything left of
the separator hides when collapsed. Right-click the arrow or the separator for the
menu (Show Menu-bar Items, Expand Menu Bar, Auto Collapse toggle, Settings, Quit).
Double-click the arrow for the icon list.

The arrow itself always stays on the bar: iMonitor puts it back if macOS's
menu-bar management removes it (System Settings › Control Center, or ⌘-dragging
it away), and another manager's hiding cannot take it away with the icons around
it.

**Expand on hover** (Settings, off by default) peeks at the hidden icons when the
pointer *rests* on an empty part of the menu bar — on the arrow's hidden side,
past the app's menus. Moving across the bar to an app menu or another icon, or
clicking one, never reveals them, and a peek hides again once the pointer leaves
the bar. The arrow itself never expands on hover, only on a click.

On macOS 27 the system's own hiding mode keeps the clock visible but
unresponsive while the icons are hidden (Wi-Fi and Control Center keep working).
iMonitor passes a click on the clock through: the hidden icons pop out for a
moment, the calendar and widgets panel opens, and the icons hide again once the
panel is dismissed.

Another manager using the same native restriction (OnlySwitch, or OneSwitch) is
kept compatible: macOS intersects all active allow-lists, so iMonitor always
allows those managers' own items. While such a manager is running, iMonitor also
keeps a 1-point invisible anchor at the trailing end of the bar, putting itself
on that manager's visible side. The anchor stays for as long as the manager runs
— its divider moves with the icons around it, and its hiding can be switched on
from its own menu at any time — so the arrow and stats icons stay on the bar
either way. Once the manager quits, the anchor leaves no empty slot behind.

On **macOS 26 and later**, macOS manages menu-bar items through Control Center: if
the arrow does not appear after enabling a feature, add it under
**System Settings › Control Center › Menu Bar**. The icon list needs the
**Accessibility permission** to read other apps' icons (it prompts on first use).
On macOS 27, hiding is per app and uses the system's own menu-bar visibility, so
iMonitor needs that permission for hiding too.

## Screen Lock

Choose **Lock Screen** from the iMonitor menu, or press the lock shortcut
(default **⌃⌥⌘L**, configurable), to cover every display and suppress keyboard,
mouse and trackpad input. Unlike macOS's own lock, this does **not** lock the
login session: background apps keep running, downloads continue, and no system
lock screen or system password prompt appears.

Unlocking always accepts a password; on Macs where Touch ID is available, the
lock screen also shows a fingerprint button. Click it and touch the sensor to
unlock. The password remains available when Touch ID is unavailable, fails, or
is dismissed. While the lock is up, iMonitor's Touch ID has priority over other
apps' biometric prompts: a competing prompt is dismissed and the lock screen's
prompt is presented instead, so a fingerprint read unlocks iMonitor first; the
other app's request can be retried once the lock is gone. The default password
is **universe42**. On the first lock, if no
custom password is configured, iMonitor opens a setup panel: set a custom
password or continue with the default. The same panel is available later under
**Settings › Screen Lock** with **Set Password…** / **Change Password…**;
changing asks for the current password (the custom one or `universe42`). There
are no length or character rules. The lock captures raw key events, so use
characters your keyboard produces without IME composition. While the lock is on,
the keyboard is used only to type the password, and mouse input is limited to
the lock screen's Touch ID button.

The default password **universe42** always unlocks. If a custom password is set,
entering `universe42` also clears that custom password and reverts to the
default. Custom passwords are stored only as a salted SHA-256 hash. Because the
default password is fixed and public, this is a convenience screen lock, not a
security boundary.

The lock shortcut is configured under **Settings › Screen Lock › Lock shortcut**.
It must include at least one of ⌘, ⌥ or ⌃; the default is ⌃⌥⌘L and **Reset**
restores it. The shortcut only starts the lock while iMonitor is unlocked; while
the lock is up, use the password or Touch ID to unlock.

Blocking input needs the **Accessibility permission**. The event tap is installed
only while the lock is up and removed immediately on unlock, so iMonitor adds no
input-processing cost in normal use. While locked, iMonitor holds kernel power
assertions (`PreventUserIdleSystemSleep`, `PreventUserIdleDisplaySleep`,
`PreventDiskIdle`) plus a user-initiated activity token: the Mac does not idle
sleep, dim the display or park disks, and iMonitor's samplers stay out of App
Nap. Background builds, downloads and renders therefore keep running while the
lock is up; thermal throttling and Low Power Mode remain under macOS control.
Normal sleeping resumes on unlock. If macOS itself sleeps or shows the login
window, iMonitor releases the input block so the system password field stays
usable.

## Screen Capture

Global shortcuts capture the display containing the pointer:

- **⌃⌥⌘S** — screenshot. The display is frozen once: the overlay dims
  everything outside the box, which starts at the pointer's current position;
  move to size and click to capture (Esc cancels). The **same overlay then
  switches in place to the editor** (no second window or capture pass) with
  rectangles, ellipses, lines, arrows, freehand, text, three redaction styles
  (pixelate, blur, solid black), a **colored frame** toggle for a border around
  the whole image, plus **OCR**: the text-recognition button runs the system
  Vision engine and shows selectable text with **Copy Text**. Saving writes a
  PNG; turn off **Edit before saving** under Settings for an immediate crop.
- **⌃⌥⌘G** — animated GIF at 10 fps (length configurable, 5 s by default).
- **⌃⌥⌘V** — SVG: the image is quantized to a small palette and rebuilt from
  vector rectangles, so flat UI areas stay editable; fine text becomes blocky
  when zoomed in.

All three shortcuts can be re-recorded under **Settings › Screen Capture**;
they use the same Accessibility grant as the lock. The camera button in the
panel header (and **Capture › Screenshot**) runs the same screenshot action
without remembering the chord. Screenshots and GIF/SVG have **separate save
folders**, both defaulting to `~/Desktop` and both configurable under Settings
(the chosen paths persist). Files are named
`iMonitor Screenshot/Recording/Vector <date>.<ext>`. Exported images contain
only pixels — no EXIF/GPS metadata is written — and redactions are baked into
the PNG rather than left as removable overlays. Capture needs the **Screen
Recording permission** (System Settings › Privacy & Security › Screen
Recording); the Settings row and the Capture menu link straight to the pane.
Screenshots freeze the display once; the same overlay dims everything outside
the selection and then switches in place to the markup/OCR editor for the crop
(no second window and no second capture). GIF and SVG save directly. GIF frames
are downscaled to 900 px wide to keep files manageable.

## Requirements

- macOS 11.0 (Big Sur) or later

## Install

**Homebrew:**

```bash
brew tap aresnasa/homebrew-tap
brew install --cask imonitor
```

**Download:**

Download the latest zip from [Releases](https://github.com/aresnasa/iMonitor/releases/latest), extract, and move `iMonitor.app` to `/Applications`.

## Updating

iMonitor updates itself automatically by default: shortly after launch and then every 6 hours it checks GitHub for a new release, downloads the DMG, verifies and mounts it, replaces the installed `iMonitor.app`, and relaunches. Automatic updates run quietly unless the panel is visible, and can be turned off in **Settings › Updates**.

Two update paths are supported:

- **GitHub download** (default): downloads the release DMG from GitHub Releases, verifies and mounts it, replaces the installed app, strips quarantine, and relaunches.
- **Homebrew fallback**: if the GitHub path fails and iMonitor was installed with the Homebrew cask, it runs `brew update && brew upgrade --cask imonitor` and relaunches.

**Check for Updates…** (gear menu or menu-bar menu) runs the same GitHub-first flow on demand, also falling back to Homebrew on failure.

## Build from Source

1. Install [XcodeGen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`
2. Generate the Xcode project: `xcodegen generate`
3. Open `iMonitor.xcodeproj` and build, or run: `xcodebuild -project iMonitor.xcodeproj -scheme iMonitor -configuration Release build ONLY_ACTIVE_ARCH=NO`

## Build Script

```bash
./build.sh                # Build Release .app
./build.sh --dmg          # Build + package as DMG
./build.sh --ci           # CI mode (build + DMG)
./build.sh --clean        # Remove build artefacts
```

## Release

```bash
./build.sh --release 1.2.3                # Full release
./build.sh --release 1.2.3 --dry-run      # Preview without publishing
./build.sh --release 1.2.3 --skip-brew    # Skip Homebrew cask update
./build.sh --release 1.2.3 --fix-sha      # Fix cask SHA from existing GitHub release
./build.sh --release 1.2.3 --force        # Overwrite existing tag/release
./build.sh --release 1.2.3 --proxy http://127.0.0.1:7890  # Custom proxy
./build.sh --release 1.2.3 --no-proxy     # Publish without a proxy
```

The `--release` flag runs the full release cycle: build universal binary + DMG, create & push git tag, create GitHub Release with the DMG, and update the Homebrew tap (`aresnasa/homebrew-tap`) cask.

All GitHub/Homebrew traffic (`gh`, `git push`, `curl`, `brew fetch`) goes through the proxy at `http://127.0.0.1:7890` by default (override with `--proxy URL` or the `RELEASE_PROXY` env var, disable with `--no-proxy`). The script probes the proxy before building so a dead proxy fails fast instead of timing out mid-publish.

**Prerequisites:** `gh` CLI authenticated (`gh auth login`) and git push access.

## Screenshot

<img src="./snapshot.png" width="600" alt="iMonitor menu-bar stats and per-process breakdown" />

Menu-bar CPU, memory, GPU and network stats with the per-process breakdown below.

## Acknowledgments

- [eul](https://github.com/gao-sun/eul) — System monitoring API reference
- [ITraffic](https://github.com/foamzou/ITraffic-monitor-for-mac) — Original network monitoring project
- [Hidden Bar](https://github.com/dwarvesf/hidden) — Menu-bar icon hiding and notch-overflow menu (MIT, © Dwarves Foundation)

## License

MIT
