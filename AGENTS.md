# AGENTS.md

Instructions for coding agents (Claude Code, Codex, etc.) and contributors working in `ivi`.

## What ivi is

`ivi` is a native macOS notch AI agent that sees your screen context and controls your Mac. It combines a SwiftUI/AppKit notch app (`ivi-app/`), a native Swift Mac-control CLI (`ivi-system/`), and a local Bun/TypeScript sidecar (`sidecar/`) that runs the Claude Code runtime (`cli.js`) over `stream-json` with an MCP server (`sidecar/ivi-mcp.ts`).

## Repository layout

- `ivi-app/` — macOS app (SwiftUI + AppKit). Custom notch window (`NotchKit/`), Accessibility screen/window capture (`ScreenContext.swift`), global hotkey (`App.swift`, `SettingsView.swift`), HTTP/SSE sidecar client (`SidecarService.swift`), local Parakeet STT (`VoiceManager.swift`), local HollerKit streaming TTS (`TTSService.swift`, `TTSPlayer.swift`), model downloads (`ModelManager.swift`), onboarding (`OnboardingView.swift`).
- `ivi-system/` — Native Swift CLI (`swift-argument-parser`) for Mac control: audio (`Audio.swift`), display brightness/DDC (`Display.swift`, `DDCBridge/`), clipboard with image support (`Clipboard.swift`), media playback via MediaRemote (`Media.swift`), Spotify search/play (`Spotify.swift`), system snapshot (`SystemInfo.swift`), window management (`Window.swift`).
- `sidecar/` — Bun HTTP/SSE bridge (`server.ts`), MCP tool server (`ivi-mcp.ts`), Bash safety hook (`safety-hook.ts`), session-slug smoke test (`test-session-slug.ts`), and env template (`.env.example`).
- `Config/Signing.xcconfig` — Default ad-hoc signing (`CODE_SIGN_IDENTITY = -`). Optionally includes gitignored `Config/Local.xcconfig` for a personal Apple signing identity so macOS privacy permissions persist across rebuilds.
- `project.yml` — XcodeGen spec that generates `ivi.xcodeproj`.
- `scripts/setup.sh` — End-to-end setup and Release build script from a fresh clone.
- `scripts/bundle-bun.sh` — Xcode pre-build script that downloads and bundles the pinned Bun binary inside `ivi.app/Contents/Resources/bun`.
- `launch.sh` — Restarts the full `ivi.app` bundle cleanly.

## Setup & build (for setting up ivi on a user's Mac)

Requirements:
- Apple Silicon Mac (`arm64`), macOS 15+, Xcode 26+ (with Metal Toolchain — `scripts/setup.sh` downloads it automatically if missing).
- Claude Code installed and signed in (`claude` in Terminal), or `ANTHROPIC_API_KEY` set in `sidecar/.env`.
- Optional: `fd` and `rg` (`brew install fd ripgrep`) for the `find_files` MCP tool.

One-step build (safe to re-run):
```bash
./scripts/setup.sh
```
Build and launch:
```bash
./scripts/setup.sh --launch
```

The Release app builds to `build/Build/Products/Release/ivi.app`.

**Always build Release.** Debug builds make HollerKit's MLX Metal inference very slow.

**If you edit `project.yml`**, regenerate the Xcode project first (requires `xcodegen`):
```bash
xcodegen generate
```

**Local code signing:**
- Default is ad-hoc (`Config/Signing.xcconfig`) so anyone can build without an Apple developer account. Because ad-hoc binaries change signature on rebuild, macOS may re-prompt for Accessibility/Microphone permissions after rebuilding.
- If the user has an Apple Development or Developer ID certificate, create `Config/Local.xcconfig` (gitignored):
  ```xcconfig
  CODE_SIGN_IDENTITY = Apple Development
  DEVELOPMENT_TEAM = YOUR_TEAM_ID
  ```
  Then re-run `./scripts/setup.sh`.

**Optional environment variables (`sidecar/.env`):**
Copy `sidecar/.env.example` to `sidecar/.env` (gitignored). Everything in it is optional:
- `IVI_MODEL` — defaults to `claude-sonnet-5-5`
- `IVI_EFFORT` — defaults to `low`
- `ANTHROPIC_API_KEY` — use an API key instead of local Claude Code login
- `PERPLEXITY_API_KEY` — enables the `web_search` MCP tool (Perplexity Search API); when unset, `web_search` is omitted and `ivi` uses Claude Code's built-in `WebSearch`
- `SPOTIFY_CLIENT_ID` / `SPOTIFY_CLIENT_SECRET` — enables Spotify catalog search via Client Credentials (`ivi-system spotify search`); playback of known URIs and `media` controls work without them

## Runtime architecture & lifecycle

```
ivi.app (Swift)
  ├─ spawns bundled bun → sidecar/server.ts (127.0.0.1:52945, HTTP/SSE)
  │    └─ spawns bun → cli.js (@anthropic-ai/claude-agent-sdk)
  │         ├─ PreToolUse hook: sidecar/safety-hook.ts
  │         └─ MCP stdio: sidecar/ivi-mcp.ts → ivi-system CLI + web tools
  ├─ FluidAudio (Parakeet v2 CoreML STT, in-process, ~/.ivi/models/)
  └─ HollerKit (Qwen3-TTS MLX, in-process, ~/.ivi/models/)
```

- `ivi.app` finds the sidecar via `IVI_SIDECAR_DIR` or the `IVISourceRoot` build-time Info.plist key (`$(PROJECT_DIR)`).
- Always restart the whole app (`./launch.sh`), not just the sidecar — the sidecar is a child process of `ivi.app`.
- The sidecar must always bind strictly to `127.0.0.1`. Because the agent can run shell commands, never bind `0.0.0.0` or expose port `52945` to the network.
- `cli.js` runs with `cwd: ~/.ivi` to avoid picking up project memory files, and `sidecar/server.ts` symlinks `~/.claude/projects/<slug>/` to `~/.ivi/sessions/`.

## Debugging & verification

- Sidecar logs: `~/Library/Logs/ivi/sidecar.log`
- Swift logs: `~/Library/Logs/ivi/swift.log`
- Session transcripts: `~/.ivi/sessions/`
- Turn/event metrics SQLite DB: `~/.ivi/metrics.db`
- User memory file: `~/.ivi/memory.md`
- Session symlink smoke test (requires `ivi.app` running):
  ```bash
  bun sidecar/test-session-slug.ts
  ```
- Direct sidecar test via curl:
  ```bash
  curl -N -X POST http://127.0.0.1:52945/message \
    -H "Content-Type: application/json" \
    -d '{"content":"what is my current volume?"}'
  ```

## Engineering rules

- **Never silently swallow errors.** Every `catch` must log or surface the failure. Synthetic/auth/rate-limit errors from `cli.js` must be emitted as SSE error events so the user sees them in the notch.
- **Surface tool failures to the agent.** MCP tools and `ivi-system` commands must return clear errors back to the LLM so it can recover or tell the user why something failed.
- **Never commit secrets or machine-specific paths.** Keep credentials in `sidecar/.env` (gitignored) and personal signing config in `Config/Local.xcconfig` (gitignored).
- **60fps animations in the notch panel.** Use `TimelineView(.animation)` inside `.screenSaver`-level panels where `withAnimation` can fail silently.
