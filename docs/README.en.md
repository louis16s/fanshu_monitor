# Fanshu Monitor

Track system load, power flow, Codex limits and F50 signal strength in the Mac menu bar. Adjust external displays and schedule screen locks.

<p align="center">
  <img src="images/icon-128.png" width="112" alt="Fanshu Monitor logo">
</p>

<p align="center">
  <a href="https://louis16s.github.io/fanshu_monitor/">Website</a> ·
  <a href="https://github.com/louis16s/fanshu_monitor/releases">Releases</a> ·
  <a href="../README.md">中文</a>
</p>

## System Requirements

- Apple Silicon Mac
- Minimum macOS version: macOS 26.0
- CI builds and tests on macOS 26/Xcode 26 and macOS 27/Xcode 27
- External display brightness control requires a DDC/CI-capable display, cable, and connection path
- F1/F2 takeover and mouse button mapping require Accessibility permission; some input-monitoring scenarios also require Input Monitoring permission

## Overview

Fanshu Monitor is a persistent Mac menu bar status panel. It brings together CPU, GPU, unified memory, power, Codex limits, mouse, and display status; routes F1/F2 brightness keys according to the display under your pointer; and can lock macOS directly on a schedule.

Current version: [0.3.7](https://github.com/louis16s/fanshu_monitor/releases/tag/v0.3.7) · [Release notes](RELEASE_NOTES.md) · [F50 demo](https://louis16s.github.io/fanshu_monitor/en/#f50)

## Highlights

- Menu bar panel for CPU, GPU, unified memory, power, Codex limits, and display state. Optional seasonal icons show progress along their outlines
- Optional animated power flow whose direction and line weight reflect adapter input, system load, and battery charging or discharge
- Shortcuts actions for reading power flow and locking the screen. Builds without an Apple Team ID may fail to register these actions
- External display brightness target follows the pointer
- While the panel is visible, built-in display brightness lightly syncs with the system value every 0.2 seconds; relaunch reads the actual value without replaying historical dimming
- Built-in and unsupported displays pass F1/F2 back to macOS
- Display capability, DDC state, and unsupported reasons are shown per display
- DDC failures are isolated per display with timeout circuit breaking and backoff
- Scheduled locking supports custom ranges, next-day times, independent idle limits, and per-rule pause
- Hidden modules stop sampling; refresh slows when the panel is closed, and heavier features load on demand
- Display discovery, heavy battery telemetry, and HID data load on demand
- UMA panel shows the app's own memory footprint
- Mouse enhancements currently support Logitech MX Anywhere 3S: DPI read/apply, button mapping, and recorded custom shortcuts
- Codex reads the current CLI plan, 5H and WEEK limits and reset times. Optional recovery alerts and local task progress are available
- The optional F50 module provides 10 header readings, a bars-only mode, 50 detail metrics and data-cap alerts through UFI-TOOLS. It is off by default and hides when you leave the network
- The About page links to the website and checks for updates on demand

## Screenshots

The [interactive demo](https://louis16s.github.io/fanshu_monitor/en/#f50) uses sample data. Try different F50 signal levels and header readings, or explore the display, lock, mouse and Codex panels.

<p align="center">
  <img src="images/site-preview.en.png" width="900" alt="Fanshu Monitor panel with Codex limits and color-coded F50 signal bars">
</p>

## Run Locally

GitHub Releases contain version notes and source only; they do not provide installable binaries. Install Xcode 26 or 27 and Node.js, then run this in the source directory:

```bash
./script/build_and_run.sh --verify
```

The script uses a configured signing identity or a single valid Apple Development certificate, then falls back to `Fanshu Monitor Local Code Signing` or ad hoc signing. Local builds are not Developer ID distributions or notarized installers.

Grant Accessibility or Input Monitoring in **System Settings → Privacy & Security** only for features that need it. Changing the signing identity or app path may cause macOS to request permission again.

## Build

`--verify` builds Release, refreshes `../outputs/番薯Monitor.app` and `../outputs/番薯Monitor.zip` one level above the repository, and verifies startup. These artifacts stay on your Mac.

Use `./script/build_and_run.sh --package` to sign and package without stopping or opening the app. It refuses to replace a running output bundle.

Change the version only in the root [`VERSION`](../VERSION) file. The build script synchronizes the Xcode project, both website languages, READMEs, and the website preview image; run `node scripts/sync_version.js` to update them without building the app.

Or build with Xcode directly:

```bash
xcodebuild -project 番薯monitor.xcodeproj -scheme 番薯Monitor -configuration Release -destination 'platform=macOS' build
```

## Codex Data and Privacy

Sign in with the official Codex CLI first. Fanshu Monitor reads limits for that CLI login, which may differ from the desktop app. It starts the installed [Codex App Server](https://developers.openai.com/codex/app-server/) on demand over standard I/O and never changes the login or opens desktop windows. The optional quota proxy is off by default.

Recovery alerts require a verified change from below 100% to 100% for the same login and quota window. Cached results and reset times never trigger notifications. Optional task progress reads local sessions in the current CLI home only while the panel is open. See [Security](SECURITY.md).

## F50 Data and Signal

Enable **Settings → F50** and sign in to UFI-TOOLS at `http://192.168.0.1:2333` on a trusted network. HTTP is unencrypted. **Save password and connect automatically** is optional. The local Keychain stores the password only after a successful sign-in. The app checks the same network and F50 model before reconnecting. Use the key button to forget that network’s password.

Pick a header for remaining data or percentage, daily or monthly usage, live download and upload speeds, signal strength, SINR / SNR, network and band, Wi-Fi clients or CPU temperature. Select **None** to hide the text reading but keep the signal bars. Expanded details and data-cap alerts are unchanged.

The modem’s one to five bars appear in red, orange, gold, leaf green and emerald respectively. Zero bars leave a gray track. If the modem reports no reading, the bars are hidden.

Remaining data is the configured cap minus usage for the device’s day, month or billing cycle. It is not a carrier billing record. With notification permission, the app alerts once per cycle and cap without changing the router’s settings.

Choose from 50 details. Automatic RSRP, RSRQ and SINR / SNR use the serving radio. Pinned LTE metrics can be absent on 5G. Missing readings are not zero. Live polling stops when the panel closes; authorized data-cap alerts can still check usage once a minute.

## Verification

GitHub Actions runs unit tests, app and UI-test builds, UI smoke tests, and static analysis on macOS 26/Xcode 26 and macOS 27/Xcode 27. UI smoke tests do not cover physical displays, mouse hardware, or Accessibility behavior; see [Testing](TESTING.md) for hardware regression scenarios.

## Website Deployment

The GitHub Pages site lives in `docs/`. In the GitHub repository, open `Settings` → `Pages`, choose `Deploy from a branch`, select `main`, and set the directory to `/docs`.

Deployed URL:

```text
https://louis16s.github.io/fanshu_monitor/
```

## Brand Assets

The editable logo source is [`scripts/logo.html`](../scripts/logo.html), drawn entirely with HTML and CSS. App icons, website icons, and README assets are rendered from this single source.

## License

This project is licensed under the [MIT License](../LICENSE).

Fanshu Monitor incorporates or was informed by ideas and small portions of implementation from projects including MonitorControl, Hagimi Monitor, Mouser, and BatteryHarbor. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for third-party license and source notes.

## Security

See [SECURITY.md](SECURITY.md) for permission, Codex quota, and release verification notes.
