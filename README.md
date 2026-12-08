<p align="center">
  <img src="docs/icon.png" width="112" height="112" alt="Open AGManager icon">
</p>

<h1 align="center">Open AGManager</h1>

<p align="center">
  Lightweight native macOS (<strong>Swift 6 + SwiftUI</strong>, ~3.4 MB, zero Electron) app for managing Google Antigravity (<code>agy</code>) accounts, running a local multi-provider AI proxy gateway, and patching Antigravity binaries.
</p>

<p align="center">
  <a href="https://github.com/NELKIO/open-agmanager/releases"><img src="https://img.shields.io/badge/macOS-13%2B%20(Universal)-000000?style=flat&logo=apple&logoColor=white" alt="macOS 13+ Universal"></a>
  <img src="https://img.shields.io/badge/Swift-6.0-F05138?style=flat&logo=swift&logoColor=white" alt="Swift 6.0">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-34C759?style=flat" alt="MIT License"></a>
</p>

---

## Screenshots

### Accounts Manager & Menu Bar Widget
<table>
  <tr>
    <td width="68%" valign="top">
      <img src="docs/screenshots/accounts.png" alt="Open AGManager — Accounts Tab">
    </td>
    <td width="32%" valign="top">
      <img src="docs/screenshots/menubar.png" alt="Open AGManager — macOS Menu Bar Widget">
    </td>
  </tr>
</table>

### Local Multi-Provider Proxy (`127.0.0.1:8317`)
<p align="center">
  <img src="docs/screenshots/proxy.png" alt="Open AGManager — Local Proxy Tab" width="820">
</p>

### Usage Statistics & Charts
<p align="center">
  <img src="docs/screenshots/stats.png" alt="Open AGManager — Usage Statistics Tab" width="820">
</p>

### Binary & IDE Patcher
<p align="center">
  <img src="docs/screenshots/patcher.png" alt="Open AGManager — Patcher Tab" width="820">
</p>

---

## Features

### 1. Accounts Manager
- **Multi-account pool** with live quota monitoring for both **5-hour (`5h`)** and **Weekly (`7d`)** windows.
- **Tier awareness & sorting:** distinguishes `Google AI Ultra`, `Google AI Pro`, `Google AI Pro · Trial`, and `Free`, placing non-trial paid subscriptions first.
- **One-click `agy` CLI switching** (syncs macOS Keychain `go-keyring-base64` + `~/.gemini`).
- **Smart Rotate (`⌘⇧K`):** automatically picks the best healthy account by subscription tier and remaining quota.
- **Per-account Pause / Exclusive mode (`⋯`):** disable individual accounts (or pick **Use Only This Account** / **Enable All Accounts**) to exclude them from the local Proxy pool, Smart Rotate, and Warm Up All without removing them.
- **One-click Quota Warm-Up (`🔥`):** sends a minimal `"hi"` (`maxOutputTokens: 1`) ping using the cheapest model in each quota group (`gemini-4-hydrogen-low` + `claude-sonnet-5-5-low` if available) to start the 5-hour quota window at the exact time you want, then refreshes the countdown automatically.
- **Sign-in & Verification:** Google OAuth via browser or **Copy Link** (for logging in via a separate browser/profile), refresh token import, and on-demand fresh `Verification Required` links.
- **Batch Export / Import:** export all `agy` accounts (refresh tokens only — no API keys or proxy settings) to a `0600` JSON file or clipboard to sign in on another device in one click.
- **macOS Menu Bar widget:** switch accounts, trigger Smart Rotate, toggle the local proxy, and toggle **Launch at Login** right from the menu bar.

### 2. Local Model Proxy (`127.0.0.1:8317`)
- Exposes both **Anthropic Messages API** (`/v1/messages`) and **OpenAI Chat Completions API** (`/v1/chat/completions`, `/v1/models`) with streaming SSE, thinking/reasoning, and tool calls.
- **Built-in Antigravity Pool:** routes Gemini 4 (`Neon`, `Carbon`, `Hydrogen`), Claude 5.5 (`Opus`, `Sonnet`), and Gemini 3 Flash across your healthy accounts with automatic token refresh and `429`/`403` failover (can be toggled on/off independently).
- **Built-in Native Codex (ChatGPT Subscription):** talks directly to `chatgpt.com/backend-api/codex/responses` using `~/.codex/auth.json` with automatic rotating OAuth token refresh — no external daemon required.
- **Custom API Providers & Cross-Protocol Translation:** add OpenAI-compatible (DeepSeek V4 Pro / V4.1 Flash, OpenRouter, etc.) or Anthropic-compatible endpoints. Translates `Anthropic ↔ OpenAI` seamlessly so any client works with any provider.
- **Mid-chat model switching:** switch freely between Gemini 4, GPT 6.2, DeepSeek V4, and Claude inside the same conversation without breaking history or thinking signatures.
- **One-click Client Setup (`Apply to` + `Reset`):**
  - **Claude Code:** configures `~/.claude/settings.json` including `modelPicker` so all enabled proxy models appear cleanly in `/model`.
  - **OpenCode:** configures `~/.config/opencode/opencode.json` with `enabled_providers: ["openag"]` so only clean proxy models show up in `/models`.
  - **Pi:** configures `~/.pi/agent/models.json` and `~/.pi/agent/settings.json` (`enabledModels: ["openag/*"]`).

### 3. Usage Statistics & Charts
- **Unified local telemetry:** automatically combines **Local Proxy** requests (`usage_stats.json`, `0600` permissions) with read-only native **`agy` CLI** (`~/.gemini/antigravity-cli/conversations/*.db`) and **Antigravity IDE** (`~/.gemini/antigravity/conversations/*.db`) usage history — including prompt cache hits/writes, reasoning/thinking tokens, TTFT, and generation speed (`tok/s`).
- **Interactive native Swift Charts:** switch between `24H`, `7D`, `30D`, and `All` ranges, filter by provider, and inspect hover readouts across **Token Throughput**, **Request Volume**, **Latency (TTFT)**, and **Generation Speed (`tok/s`)**.
- **Breakdowns at a glance:** **Token Breakdown** stacked bar (Cache Read · Cache Write · Fresh Input · Output · Reasoning), **Provider Share** interactive donut chart (`SectorMark` on macOS 14+, proportional bar on macOS 13), **Top Models** with speed, **Reasoning Effort** (`Low` → `Max`), **24h Activity Rhythm**, and **Account Pool Load**.
- **One-click Export & Reset:** export filtered statistics to CSV or JSON, or copy a concise Markdown summary to your clipboard.

### 4. Binary & IDE Patcher
- Fast `memmem`-based signature scanner for `agy` CLI, Antigravity IDE (`main.js`), and Antigravity Manager (`language_server`).
- One-click **Patch**, **Restore** (automatic backups), and **Lock/Unlock write** (`chflags uchg/nouchg`).

---

## Installation (macOS 13+)

Download the latest release from [**Releases**](https://github.com/NELKIO/open-agmanager/releases):
- **`Open-AGManager-v2.2.0-macos-universal.zip`** — works on both Apple Silicon (M1–M4) and Intel Macs *(recommended)*.
- Individual **`arm64`** and **`x86_64`** archives are also provided.

Because the app is ad-hoc signed (not Apple-notarized), macOS Gatekeeper may quarantine downloaded binaries. Unzip `Open AGManager.app` into `/Applications`, then run once in Terminal:

```bash
xattr -cr "/Applications/Open AGManager.app"
open "/Applications/Open AGManager.app"
```

> **Platform note:** Open AGManager is built with native Swift 6, SwiftUI, and AppKit for macOS 13+ (Apple Silicon & Intel). Windows and Linux are not currently supported.

---

## Build from Source

Requires macOS 13+ and Swift 6 (`xcode-select --install`).

```bash
git clone https://github.com/NELKIO/open-agmanager.git
cd open-agmanager

# Run the independent test suite (22 tests)
swift run OpenAGSelfTest

# Build and install to /Applications/Open AGManager.app
./build.sh
```

To build release archives (`arm64`, `x86_64`, and `universal`):

```bash
./build.sh --release-archives
```

## Privacy & Local Storage

All credentials and settings stay strictly local on your Mac with `0600` file permissions under `~/Library/Application Support/OpenAGManager/` (automatically migrated from `OpenAGPatcher/` on first launch):
- `accounts.json` — Google OAuth tokens & cached quotas
- `proxy_config.json` — local proxy port, custom providers, and routing rules
- `usage_stats.json` — local proxy usage telemetry (tokens, latency, cache hits, providers, effort levels)
- `codex_auth.json` — Codex OAuth token cache
- `oauth_client.json` — Google desktop OAuth client auto-discovered from your locally installed `agy` CLI (no OAuth secrets are bundled in this repository; you can also override via `OPENAG_OAUTH_CLIENT_ID` / `OPENAG_OAUTH_CLIENT_SECRET`)

Nothing is sent anywhere except directly to the upstream APIs you configure.

## License

[MIT](LICENSE)
