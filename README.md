# Open AG Patcher

Lightweight native macOS (**Swift 6 + SwiftUI**, ~3.3 MB, zero Electron) utility for managing Google Antigravity (`agy`) accounts, running a local multi-provider AI proxy gateway, and patching Antigravity binaries.

## Features

### 1. Accounts Manager
- **Multi-account pool** with live quota monitoring for both **5-hour (`5h`)** and **Weekly (`7d`)** windows.
- **Tier awareness & sorting:** distinguishes `Google AI Ultra`, `Google AI Pro`, `Google AI Pro · Trial`, and `Free`, placing non-trial paid subscriptions first.
- **One-click `agy` CLI switching** (syncs macOS Keychain `go-keyring-base64` + `~/.gemini`).
- **Smart Rotate (`⌘⇧K`):** automatically picks the best healthy account by subscription tier and remaining quota.
- **Sign-in & Verification:** Google OAuth via browser or **Copy Link** (for logging in via a separate browser/profile), refresh token import, and on-demand fresh `Verification Required` links.
- **Batch Export / Import:** export all `agy` accounts (refresh tokens only — no API keys or proxy settings) to a `0600` JSON file or clipboard to sign in on another device in one click.
- **macOS Menu Bar widget:** switch accounts, trigger Smart Rotate, toggle the local proxy, and toggle **Launch at Login** right from the menu bar.

### 2. Local Model Proxy (`127.0.0.1:8317`)
- Exposes both **Anthropic Messages API** (`/v1/messages`) and **OpenAI Chat Completions API** (`/v1/chat/completions`, `/v1/models`) with streaming SSE, thinking/reasoning, and tool calls.
- **Built-in Antigravity Pool:** routes Gemini 4 (`Neon`, `Carbon`, `Hydrogen`), Claude 5.5 (`Opus`, `Sonnet`), and Gemini 3 Flash across your healthy accounts with automatic token refresh and `429`/`403` failover.
- **Built-in Native Codex (ChatGPT Subscription):** talks directly to `chatgpt.com/backend-api/codex/responses` using `~/.codex/auth.json` with automatic rotating OAuth token refresh — no external daemon required.
- **Custom API Providers & Cross-Protocol Translation:** add OpenAI-compatible (DeepSeek V4 Pro / V4.1 Flash, OpenRouter, etc.) or Anthropic-compatible endpoints. Translates `Anthropic ↔ OpenAI` seamlessly so any client works with any provider.
- **Mid-chat model switching:** switch freely between Gemini 4, GPT 6.2, DeepSeek V4, and Claude inside the same conversation without breaking history or thinking signatures.
- **One-click Client Setup (`Apply to` + `Reset`):**
  - **Claude Code:** configures `~/.claude/settings.json` including `modelPicker` so all enabled proxy models appear cleanly in `/model`.
  - **OpenCode:** configures `~/.config/opencode/opencode.json` with `enabled_providers: ["openag"]` so only clean proxy models show up in `/models`.
  - **Pi:** configures `~/.pi/agent/models.json` and `~/.pi/agent/settings.json` (`enabledModels: ["openag/*"]`).

### 3. Binary & IDE Patcher
- Fast `memmem`-based signature scanner for `agy` CLI, Antigravity IDE (`main.js`), and Antigravity Manager (`language_server`).
- One-click **Patch**, **Restore** (automatic backups), and **Lock/Unlock write** (`chflags uchg/nouchg`).

---

## Installation (macOS 13+)

Download the latest release from [**Releases**](../../releases):
- **`Open-AG-Patcher-v2.2.0-macos-universal.zip`** — works on both Apple Silicon (M1–M4) and Intel Macs *(recommended)*.
- Individual **`arm64`** and **`x86_64`** archives are also provided.

Because the app is ad-hoc signed (not Apple-notarized), macOS Gatekeeper may quarantine downloaded binaries. Unzip `Open AG Patcher.app` into `/Applications`, then run once in Terminal:

```bash
xattr -cr "/Applications/Open AG Patcher.app"
open "/Applications/Open AG Patcher.app"
```

> **Platform note:** Open AG Patcher is built with native Swift 6, SwiftUI, and AppKit for macOS 13+ (Apple Silicon & Intel). Windows and Linux are not currently supported.

---

## Build from Source

Requires macOS 13+ and Swift 6 (`xcode-select --install`).

```bash
git clone https://github.com/NELKIO/open-ag-patcher.git
cd open-ag-patcher

# Run the independent test suite (21 tests)
swift run OpenAGSelfTest

# Build and install to /Applications/Open AG Patcher.app
./build.sh
```

To build release archives (`arm64`, `x86_64`, and `universal`):

```bash
./build.sh --release-archives
```

## Privacy & Local Storage

All credentials and settings stay strictly local on your Mac with `0600` file permissions under `~/Library/Application Support/OpenAGPatcher/`:
- `accounts.json` — Google OAuth tokens & cached quotas
- `proxy_config.json` — local proxy port, custom providers, and routing rules
- `codex_auth.json` — Codex OAuth token cache
- `oauth_client.json` — Google desktop OAuth client auto-discovered from your locally installed `agy` CLI (no OAuth secrets are bundled in this repository; you can also override via `OPENAG_OAUTH_CLIENT_ID` / `OPENAG_OAUTH_CLIENT_SECRET`)

Nothing is sent anywhere except directly to the upstream APIs you configure.

## License

[MIT](LICENSE)
