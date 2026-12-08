# ivi

A native macOS notch agent that sees what's on your screen and controls your Mac.

> **Development Preview** — `ivi` is an active work in progress, published early so you can explore the code and try it locally. It builds and runs on Apple Silicon today, with some rough edges noted below.

![ivi demo](https://github.com/what-name/ivi/releases/download/demo-assets/ivi-demo.webp)

<details>
<summary>Full 60fps video with audio (1920×1248 MP4)</summary>

[Watch on ivi.computer](https://ivi.computer) or download [ivi-demo-final.mp4](https://github.com/what-name/ivi/releases/download/demo-assets/ivi-demo-final.mp4).

</details>

---

## Why ivi

Most AI tools live inside a browser tab or a chat window, cut off from the computer you're actually using. `ivi` is an exploration of a system-wide agent built into macOS itself: tap a hotkey from anywhere to summon it in the notch (or hold to talk), and let it read your active window, manage apps and displays, control audio and media, search files, browse the web, and run commands.

Voice is optional — you can type everything, or hold your hotkey for local push-to-talk speech recognition and spoken replies.

## Things you can ask

| Area | Example prompts |
| --- | --- |
| **Screen & cursor** | *"Summarize the page I'm looking at"* · *"What's this error under my cursor?"* |
| **Windows & displays** | *"Tile Safari left and Terminal right"* · *"Move Slack to my external monitor and drop its brightness to 60%"* |
| **Audio & media** | *"Switch output to AirPods and set volume to 35%"* · *"Play Around the World by Daft Punk on Spotify"* · *"Skip this track"* |
| **Clipboard (text & vision)** | *"What's in the screenshot I just copied?"* · *"Format the JSON on my clipboard and copy it back"* |
| **Files & system** | *"Find the invoice PDF in Downloads"* · *"What's using the most RAM right now?"* |
| **Web & shell** | *"What's the latest stable Swift release?"* · *"Open my project folder in Finder"* |

## Architecture

```
ivi.app (SwiftUI + AppKit, native notch UI)
  │
  ├── ScreenContext.swift    macOS Accessibility tree, cursor element, displays & window IDs
  ├── NotchKit/              Custom borderless notch panel + 60fps Metal-backed animations
  ├── VoiceManager.swift     Local push-to-talk STT (Parakeet v2 CoreML via FluidAudio)
  ├── TTSService.swift       Local streaming TTS (HollerKit / Qwen3-TTS on MLX)
  │
  └── HTTP + SSE (127.0.0.1:52945)
        │
        ▼
sidecar/server.ts (bundled Bun runtime)
  │
  └── stdin/stdout stream-json
        │
        ▼
Claude Code runtime (cli.js via @anthropic-ai/claude-agent-sdk)
  ├── Auth: your local Claude Code login (or ANTHROPIC_API_KEY)
  ├── Safety hook: sidecar/safety-hook.ts (PreToolUse Bash guard)
  ├── Built-in tools: Bash, Read, Edit, Write, Glob, Grep, WebSearch
  └── MCP server (stdio): sidecar/ivi-mcp.ts
        ├── ivi-system (Swift CLI): audio, display/DDC, clipboard, media, spotify, window, system-info
        ├── find_files (parallel fd + rg)
        ├── read_screen (continuation of truncated screen context)
        ├── read_url (markdown.new / jina.ai reader)
        └── web_search (optional Perplexity Search API; falls back to built-in WebSearch)
```

## What works today

- **Native notch UI (`ivi-app/NotchKit/`)** — Always-available notch panel (with a virtual notch on notchless displays), animated mascot eyes, live tool activity indicators, onboarding flow, and settings window.
- **Screen & system awareness (`ivi-app/ScreenContext.swift`)** — Extracts active app, window title, URL, browser tabs, headings, page/app text, hovered element under the cursor, and all connected displays + window IDs via macOS Accessibility APIs, with fingerprint deduplication.
- **Native Mac control (`ivi-system/`)** — Swift CLI exposed over MCP:
  - Audio volume, mute, and input/output device switching
  - Built-in and external monitor brightness (hardware DDC on Apple Silicon)
  - Window listing, moving across displays, tiling, resizing, focus, minimize, and close
  - Clipboard read/write including images passed as vision content
  - System-wide media playback control via MediaRemote (`play`, `pause`, `next`, `previous`, `seek`, `info`)
  - Spotify catalog search and URI playback
  - System snapshot (CPU, RAM, disk, battery, displays, thermal state, top processes)
- **Full agent loop (`sidecar/`)** — Long-lived Claude Code runtime (`claude-sonnet-5-5`, configurable via `IVI_MODEL` / `IVI_EFFORT`), persistent memory (`~/.ivi/memory.md`), local session history (`~/.ivi/sessions/`), SQLite turn/event metrics (`~/.ivi/metrics.db`), and a `PreToolUse` safety hook blocking `sudo`, `rm`, `/System` edits, and package installs.
- **Local voice (optional)** — Push-to-talk STT with Parakeet v2 (CoreML) and streaming TTS with [HollerKit](https://github.com/sentiuminc/holler) (MLX). Typing works immediately even without downloading the speech models.

## What's still WIP

- **Distribution & notarization** — Built from source right now; no signed `.dmg` installer yet.
- **Ad-hoc signing permission resets** — By default `ivi` builds ad-hoc so anyone can run it without an Apple Developer account. macOS ties Accessibility/Microphone grants to the binary signature, so ad-hoc rebuilds may re-prompt unless you add a local signing identity (see below).
- **Accessibility extraction edge cases** — Browser and native app text extraction works across common apps, but complex Electron/custom UIs can still produce noisy context.
- **Self-written skills & richer notch widgets** — Planned, not wired up yet.

## Quick start

### Requirements

- **Apple Silicon Mac** (`arm64`) running **macOS 15+**
- **Xcode 26+** (`sudo xcode-select -s /Applications/Xcode.app`; `scripts/setup.sh` installs the Metal Toolchain component if needed)
- **Claude Code** installed and logged in (`claude` in Terminal), or an `ANTHROPIC_API_KEY` in `sidecar/.env`
- Optional: `brew install fd ripgrep` for the `find_files` MCP tool

### Build and run

Clone the repo and run the setup script:

```bash
./scripts/setup.sh --launch
```

`scripts/setup.sh` checks prerequisites, installs sidecar dependencies (using your installed Bun or downloading the pinned version), builds `ivi-system` in Release, and builds `ivi.app` in Release to `build/Build/Products/Release/ivi.app`.

You can open `build/Build/Products/Release/ivi.app` directly (or move it to `/Applications` and launch it from Spotlight — the app spawns its bundled sidecar automatically). On first launch, `ivi` opens a guided onboarding window for Accessibility (required), optional Microphone & Full Disk Access, opt-in local speech models, and a quick hotkey check.

To restart `ivi` from Terminal while developing:

```bash
./launch.sh
```

> **Note:** Local speech models (~2.1 GB total) are completely opt-in — you can skip them during onboarding and type immediately, or download them anytime later in Settings → Models.

### Set up with Claude Code or Codex

If you'd rather have your coding agent set `ivi` up for you, clone the repo and prompt it with:

> Read `AGENTS.md`, run `./scripts/setup.sh` to build `ivi`, configure `Config/Local.xcconfig` if I have a local Apple signing certificate, verify the sidecar starts on `127.0.0.1:52945`, and launch `ivi`.

### Optional configuration (`sidecar/.env`)

Copy `sidecar/.env.example` to `sidecar/.env` to customize model settings or enable optional integrations:

```bash
cp sidecar/.env.example sidecar/.env
```

| Variable | Purpose |
| --- | --- |
| `IVI_MODEL` | Claude model ID (default: `claude-sonnet-5-5`) |
| `IVI_EFFORT` | Reasoning effort (default: `low`) |
| `ANTHROPIC_API_KEY` | Optional API key override instead of local Claude Code login |
| `PERPLEXITY_API_KEY` | Enables Perplexity-backed `web_search` MCP tool. When unset, `ivi` uses Claude Code's built-in `WebSearch` |
| `SPOTIFY_CLIENT_ID` / `SPOTIFY_CLIENT_SECRET` | Enables Spotify catalog search via Client Credentials (free app at developer.spotify.com). Playback controls work without them |

### Persistent macOS permissions across rebuilds (optional)

By default `Config/Signing.xcconfig` signs ad-hoc (`CODE_SIGN_IDENTITY = -`) so anyone can build out of the box. If you have a free Apple Development or Developer ID certificate and don't want macOS to re-prompt for Accessibility/Microphone after rebuilding, create gitignored `Config/Local.xcconfig`:

```xcconfig
CODE_SIGN_IDENTITY = Apple Development
DEVELOPMENT_TEAM = YOUR_TEAM_ID
```

Then rebuild with `./scripts/setup.sh`.

## Security note

`sidecar/server.ts` binds strictly to `127.0.0.1:52945` and never listens on network interfaces. `sidecar/safety-hook.ts` runs as a Claude Code `PreToolUse` hook to block destructive shell commands (`rm`, `sudo`, `/System` writes, package managers). Still, `ivi` runs Claude Code with `--dangerously-skip-permissions` against your local Mac — treat it like giving an agent a local terminal and inspect the code before running.

## License

Apache License 2.0. See [LICENSE](LICENSE).
