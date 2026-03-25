/**
 * ivi system control tool — native Mac control via ivi-system CLI
 *
 * Spawns the ivi-system Swift binary with the given command string.
 * The binary is bundled in the app or found in the dev build directory.
 *
 * Output is plain text, designed for LLM consumption.
 * Errors go to stderr with actionable messages the LLM can act on.
 */

import { Type } from "@sinclair/typebox";
import type { ToolDefinition } from "@mariozechner/pi-coding-agent";
import { resizeImage } from "./node_modules/@mariozechner/pi-coding-agent/dist/utils/image-resize.js";
import { resolve, dirname } from "path";
import { existsSync } from "fs";

// Resolve ivi-system binary path once at import time
function findBinary(): string {
  const candidates = [
    // Dev: relative to sidecar directory
    resolve(dirname(import.meta.path), "../ivi-system/.build/release/ivi-system"),
    resolve(dirname(import.meta.path), "../ivi-system/.build/debug/ivi-system"),
    // Production: bundled in .app
    resolve(dirname(import.meta.path), "../tools/ivi-system"),
    // Xcode DerivedData: the app bundle's Resources
    resolve(dirname(import.meta.path), "../../Contents/Resources/tools/ivi-system"),
  ];

  for (const path of candidates) {
    if (existsSync(path)) {
      console.log(`[ivi-system] Found binary: ${path}`);
      return path;
    }
  }

  console.warn(`[ivi-system] Binary not found, searched: ${candidates.join(", ")}`);
  return candidates[0]; // will fail at runtime with a clear error
}

const BINARY_PATH = findBinary();

const SystemParams = Type.Object({
  command: Type.String({
    description: `The ivi-system command to run. Available commands:

AUDIO:
  audio get — current volume, muted state, output device, input device
  audio set <0-100> — set output volume
  audio mute — toggle mute on/off
  audio devices — list all audio devices with types and which is default
  audio output "<name>" — switch default output device (partial name match)
  audio input "<name>" — switch default input device (partial name match)
  audio input-volume get — get microphone volume
  audio input-volume set <0-100> — set microphone volume

DISPLAY:
  display get — brightness for all connected displays
  display set <0-100> — set brightness (auto-targets: external monitor if connected, otherwise built-in)
  display set <0-100> builtin — set built-in display brightness explicitly
  display list — list all displays with brightness level and DDC status

CLIPBOARD:
  clipboard get — read clipboard: text printed inline, images returned as vision input, file URLs listed
  clipboard set "<text>" — copy text to clipboard
  clipboard copy "<path>" — copy a file to clipboard (images paste as images, others as file references)

MEDIA:
  media info — now-playing JSON: title, artist, album, app, playing (bool), duration (sec), elapsed (sec)
  media play — resume playback
  media pause — pause playback
  media next — skip to next track
  media previous — go to previous track
  media seek <seconds> — seek to absolute position in seconds

SPOTIFY:
  spotify search "<query>" --type track — search tracks (default)
  spotify search "<query>" --type album — search albums
  spotify search "<query>" --type artist — search artists
  spotify search "<query>" --type playlist — search playlists
  spotify search "<query>" --type show — search podcast shows
  spotify search "<query>" --type episode — search podcast episodes
  spotify play <uri> — play a Spotify URI (verifies playback started, returns ok/state)

SYSTEM:
  system-info — macOS version, CPU, cores, RAM used, disk free, battery level + health + cycles, display resolutions, uptime, thermal state, hostname, IP, top processes by CPU`,
  }),
});

export const systemTool: ToolDefinition<typeof SystemParams> = {
  name: "system",
  label: "System Control",
  description:
    "Native Mac control: media (play/pause/skip/seek/info — works with any app), spotify (search catalog + play specific songs/albums/podcasts), audio (volume, devices, mute), display (brightness), clipboard (get/set/copy — text, images, files), system info (CPU, RAM, battery, disk, displays, processes). Fast and reliable. Prefer this over osascript for anything it supports.",
  promptSnippet: `system: Native Mac control via ivi-system CLI. Use this instead of osascript when possible.

Media commands (works with ANY app — Spotify, Music, YouTube, VLC, etc.):
  system({command: "media info"}) → JSON: title, artist, album, app, playing, duration, elapsed
  system({command: "media play"}) → resume playback
  system({command: "media pause"}) → pause playback
  system({command: "media next"}) → next track
  system({command: "media previous"}) → previous track
  system({command: "media seek 120"}) → seek to 2:00

Media notes:
- These control whatever app is currently playing via macOS MediaRemote (same as Control Center).
- "media info" returns JSON. Use it to check what's playing before acting.

Spotify commands (search catalog + play specific content):
  system({command: 'spotify search "Yeezus Kanye West" --type album'}) → album results with URIs
  system({command: 'spotify search "Black Skinhead"'}) → track results (default)
  system({command: 'spotify search "Joe Rogan" --type show'}) → podcast shows
  system({command: 'spotify search "Joe Rogan latest" --type episode'}) → podcast episodes
  system({command: 'spotify play spotify:track:722tgOgdIbNe3BEyLnejw4'}) → plays in Spotify, verifies playback

Spotify notes:
- Search types: track (default), album, artist, playlist, show, episode.
- Play verifies playback started and returns JSON with ok field.
- Track URIs are most reliable. Album/playlist/artist/episode auto-play only if Spotify is already open (the tool handles launching Spotify automatically for non-track URIs).

Audio commands:
  system({command: "audio get"}) → volume, muted, output/input device
  system({command: "audio set 50"}) → set output volume to 50%
  system({command: "audio mute"}) → toggle mute
  system({command: "audio devices"}) → list all audio devices
  system({command: 'audio output "AirPods"'}) → switch output (partial name match)
  system({command: 'audio input "MacBook"'}) → switch input (partial name match)
  system({command: "audio input-volume get"}) → microphone volume
  system({command: "audio input-volume set 75"}) → set mic volume

Display commands:
  system({command: "display get"}) → brightness for all displays
  system({command: "display set 50"}) → set brightness to 50% (auto-targets external, falls back to built-in)
  system({command: "display set 50 builtin"}) → set built-in display brightness
  system({command: "display list"}) → list displays with brightness + DDC status

Display notes:
- "monitor" or "brightness" without qualifier = external monitor if one is connected, otherwise built-in.
- "my monitor" = external. "MacBook screen" / "laptop screen" / "built-in" = built-in display.
- External brightness uses DDC (hardware control). Built-in uses Apple's display API. Both 0-100 range.
- On M1 HDMI, reads may be unavailable — set works but get may show "unknown". This is normal.

Clipboard commands:
  system({command: "clipboard get"}) → read clipboard contents (text, images, file URLs). Images are returned as vision input automatically.
  system({command: 'clipboard set "hello"'}) → copy text to clipboard
  system({command: 'clipboard copy "~/Downloads/photo.png"'}) → copy file to clipboard. Images paste as image data; other files paste as file references (Cmd+V in Finder).

System info:
  system({command: "system-info"}) → full system snapshot: macOS version, CPU, RAM, disk, battery health, displays, uptime, thermal, top processes

Notes:
- Audio commands need no permissions, work instantly.
- RAM usage above 80% is normal on macOS (aggressive caching). Only flag if thermal is serious/critical or user asks why things are slow.
- Top process CPU percentages are per-core (100% = one core). Total capacity shown in output.`,
  parameters: SystemParams,
  async execute(_toolCallId, params, signal, _onUpdate, _ctx) {
    const command = params.command.trim();
    // Split on spaces but respect quoted strings
    const args = command.match(/(?:[^\s"]+|"[^"]*")/g)?.map(s => s.replace(/^"|"$/g, "")) || [];

    console.log(`[ivi-system] Running: ${command}`);
    const startTime = Date.now();

    try {
      const proc = Bun.spawn([BINARY_PATH, ...args], {
        stdout: "pipe",
        stderr: "pipe",
      });

      const [stdout, stderr] = await Promise.all([
        new Response(proc.stdout).text(),
        new Response(proc.stderr).text(),
      ]);

      const exitCode = await proc.exited;
      const elapsed = Date.now() - startTime;
      console.log(`[ivi-system] Done in ${elapsed}ms (exit ${exitCode})`);

      if (exitCode !== 0) {
        const errorMsg = stderr.trim() || stdout.trim() || `Command failed with exit code ${exitCode}`;
        return {
          content: [{ type: "text" as const, text: errorMsg }],
          details: undefined,
        };
      }

      const output = stdout.trim();

      // Clipboard image: IMAGE:<mime>:<WxH>:<base64>
      if (output.startsWith("IMAGE:")) {
        try {
          const firstColon = output.indexOf(":");
          const secondColon = output.indexOf(":", firstColon + 1);
          const thirdColon = output.indexOf(":", secondColon + 1);
          const mime = output.substring(firstColon + 1, secondColon);
          const dims = output.substring(secondColon + 1, thirdColon);
          const base64 = output.substring(thirdColon + 1);

          const resized = await resizeImage({ type: "image", data: base64, mimeType: mime });
          const note = resized.wasResized
            ? `Image from clipboard (${dims}, resized to ${resized.width}x${resized.height})`
            : `Image from clipboard (${dims})`;
          console.log(`[ivi-system] Clipboard image: ${dims}, ${resized.wasResized ? `resized to ${resized.width}x${resized.height}` : "no resize needed"}`);

          return {
            content: [
              { type: "text" as const, text: note },
              { type: "image" as const, data: resized.data, mimeType: resized.mimeType },
            ],
            details: undefined,
          };
        } catch (e: any) {
          console.error(`[ivi-system] Image parse error: ${e.message}`);
          return {
            content: [{ type: "text" as const, text: "Clipboard contains an image but failed to process it." }],
            details: undefined,
          };
        }
      }

      return {
        content: [{ type: "text" as const, text: output }],
        details: undefined,
      };
    } catch (err: any) {
      const msg = err?.message || String(err);
      if (msg.includes("ENOENT") || msg.includes("No such file")) {
        return {
          content: [
            {
              type: "text" as const,
              text: `Error: ivi-system binary not found at ${BINARY_PATH}. Run 'cd ivi-system && swift build -c release' to build it.`,
            },
          ],
          details: undefined,
        };
      }
      return {
        content: [{ type: "text" as const, text: `Error: ${msg}` }],
        details: undefined,
      };
    }
  },
};
