# Fanshu Monitor

A macOS menu bar system monitor, external display controller, and scheduled lock utility for Apple Silicon.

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

Current version: `0.3.4`

## Highlights

- Menu bar panel for CPU, GPU, unified memory, power, Codex limits, and display state
- Optional animated power flow whose direction and line weight reflect adapter input, system load, and battery charging or discharge
- macOS Shortcuts actions for reading live power flow and locking the screen immediately. On the tested macOS 27.2 system, macOS rejects runtime registration of locally self-signed builds without a Team ID. Revalidate Shortcuts with a build signed using a valid Apple Team ID.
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
- Codex shows plan, 5H and weekly quota, separate reset times, and every running conversation with its progress
- About settings include update checks, project links, and reference project notes

## Screenshots

This is the current `0.3.4` website and live panel preview. Open the [website](https://louis16s.github.io/fanshu_monitor/) to interact with the display, lock, mouse, and Codex demos.

<p align="center">
  <img src="images/site-preview.png" width="900" alt="Fanshu Monitor website and live panel preview">
</p>

## Run Locally

GitHub Releases contain version notes and source only; they do not provide installable binaries. Clone the repository and run:

```bash
./script/build_and_run.sh --verify
```

The script builds and launches a local app. It uses the `Fanshu Monitor Local Code Signing` certificate when installed, or ad hoc signing otherwise. Local signing is not Developer ID signing or Apple notarization.

Grant Accessibility or Input Monitoring in **System Settings → Privacy & Security** only for features that need it. Changing the signing identity or app path may cause macOS to request permission again.

## Build

Use the project script to build Release, refresh `outputs/番薯Monitor.app` and `outputs/番薯Monitor.zip`, then launch the new app:

```bash
./script/build_and_run.sh --verify
```

Change the version only in the root [`VERSION`](../VERSION) file. The build script synchronizes the Xcode project, both website languages, READMEs, and the website preview image; run `node scripts/sync_version.js` to update them without building the app.

Or build with Xcode directly:

```bash
xcodebuild -project 番薯monitor.xcodeproj -scheme 番薯Monitor -configuration Release -destination 'platform=macOS' build
```

## Codex Data and Privacy

Reading Codex limits requires local Codex sign-in data and a request to ChatGPT's Codex usage service. Active task names and progress are read from local Codex session files and are not uploaded by Fanshu Monitor. You can disable the Codex module or its activity metric in Settings; the local proxy is off by default. See [Security](SECURITY.md) for data sources and access details.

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
