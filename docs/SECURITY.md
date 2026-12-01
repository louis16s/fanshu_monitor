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
- The Codex quota module reads `~/.codex/auth.json` only when the module is enabled, then sends its access token to `https://chatgpt.com/backend-api/wham/usage` to retrieve quota data.
- While the panel is open and the Codex module is visible, task progress reads conversation names from `~/.codex/session_index.jsonl`. For a small set of recent local `~/.codex/sessions` rollout files it searches backward in 1 MiB chunks, up to 16 MiB, only until the latest task boundary is found; after that it follows appended bytes only. This data stays on the Mac and is never uploaded by Fanshu Monitor.
- DDC, SMC, IOKit, and Logitech HID++ integrations access local hardware only.

## Reporting A Vulnerability

Please do not publish credential exposure, privilege escalation, or arbitrary code execution details in a public issue first. Use GitHub's private vulnerability reporting feature for this repository when available, or contact the maintainer through the repository owner profile with a minimal reproduction and affected version.
