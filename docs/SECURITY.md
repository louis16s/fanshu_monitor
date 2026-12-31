# Security

## Supported Releases

Current [GitHub Releases](https://github.com/louis16s/fanshu_monitor/releases) provide source and release notes only. Build from the official repository using `./script/build_and_run.sh --verify`.

## Release Trust

Local builds reuse the `Fanshu Monitor Local Code Signing` identity when installed, or use ad hoc signing otherwise. Set `FANSHU_SIGNING_IDENTITY` to select a different local identity (or `-` for ad hoc). Keep the private key in the local Keychain. Switching identities can require granting Accessibility again. Neither method provides Developer ID signing or Apple notarization. Inspect the signature from the repository directory:

```bash
codesign -dv --verbose=2 ../outputs/番薯Monitor.app
codesign --verify --deep --strict ../outputs/番薯Monitor.app
```

## Permissions And Local Data

- Accessibility and Input Monitoring are used only for optional F1/F2 takeover and mouse button mapping.
- Only the current CLI login is used. The monitor does not manage accounts, change the CLI home, or launch desktop windows. The desktop app may have its own login.
- Quota queries use the installed [Codex App Server](https://developers.openai.com/codex/app-server/) on demand over stdio. They call `account/rateLimits/read` and, if needed, `account/read` with `refreshToken: false`. The CLI handles credentials. The monitor observes login file metadata and change events, not token contents. The optional quota proxy applies to this subprocess only.
- Replies are size- and time-bounded. Raw replies, account IDs and CLI diagnostics are not logged. A truncated hash distinguishes quota histories and recovery alerts. Notifications identify the quota window, not the account.
- F50 is off by default. The app checks the primary route and reported device model before showing the panel. UFI-TOOLS requests to `http://192.168.0.1:2333` are read-only and do not follow redirects. **HTTP is unencrypted.** The ATS exception is scoped to the device IP. Use only on a trusted LAN; a route and model check cannot authenticate a device.
- Saving a password is opt-in after successful sign-in. A local, non-synchronizing Keychain item is scoped to a digest of the network service, interface and network signature. Preferences contain an opt-in flag keyed by that digest, not the password. Reconnection checks the current network again after Keychain lookup. A rejected credential disables automatic retries. Forgetting a password removes only the current network’s item. Switching networks, sleeping or disabling F50 ends the live session.
- With F50 alerts enabled and authorized, the closed panel still checks the local limit and usage once a minute. Preferences store the selected metrics and the last notified period and cap, not a history of device readings. Notifications include usage and the configured cap; macOS notification preview settings apply.
- Only while the panel, Codex module and task metric are visible, task progress reads the session index and recent local rollouts in the current CLI home, excluding spawned workers. Large files are searched backward in 256 KiB chunks up to 16 MiB. Task data stays on the Mac.
- DDC, SMC, IOKit, and Logitech HID++ integrations access local hardware only.

## Reporting A Vulnerability

Please do not publish credential exposure, privilege escalation, or arbitrary code execution details in a public issue first. Use GitHub's private vulnerability reporting feature for this repository when available, or contact the maintainer through the repository owner profile with a minimal reproduction and affected version.
