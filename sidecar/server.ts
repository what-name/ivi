/**
 * ivi sidecar — Claude Code CLI bridge
 *
 * HTTP+SSE server connecting ivi (Swift notch app) to Claude Haiku 4.5
 * via the bundled Claude Code CLI (cli.js) from @anthropic-ai/claude-agent-sdk.
 *
 * Replaces the Pi Agent SDK + Groq/Kimi K2 architecture.
 * See docs/claude-cli-integration.md for the full migration reference.
 *
 * Protocol (HTTP SSE) — unchanged from Pi SDK version:
 *   POST /message  → { content: "user text" } → SSE stream
 *   POST /interrupt → stop current turn
 *   POST /new → reset conversation
 *   GET / → health check
 *
 * SSE events — unchanged:
 *   { type: "text", content: "token" }
 *   { type: "done" }
 *   { type: "error", content: "..." }
 *   { type: "tool", name: "Bash", status: "start"|"done" }
 *   { type: "activity", summary: "..." }
 *   { type: "metrics", ttft_ms, total_ms, ... }
 */

import { spawn, type ChildProcess } from "child_process";
import { createInterface, type Interface } from "readline";
import { readFileSync, existsSync } from "fs";
import { resolve, dirname } from "path";
import { Database } from "bun:sqlite";

// --- Load .env from sidecar directory ---
try {
  const envPath = resolve(dirname(import.meta.path), ".env");
  for (const line of readFileSync(envPath, "utf-8").split("\n")) {
    const trimmed = line.trim();
    if (!trimmed || trimmed.startsWith("#")) continue;
    const eq = trimmed.indexOf("=");
    if (eq > 0) process.env[trimmed.slice(0, eq)] ??= trimmed.slice(eq + 1);
  }
} catch {}

// --- Config ---
const PORT = parseInt(process.env.PORT || "52945");
const CLI_PATH = resolve(
  dirname(import.meta.path),
  "node_modules/@anthropic-ai/claude-agent-sdk/cli.js",
);
const SAFETY_HOOK_PATH = resolve(dirname(import.meta.path), "safety-hook.ts");
const MEMORY_PATH = `${process.env.HOME}/.ivi/memory.md`;
const MEMORY_MAX_CHARS = 8000; // ~2000 tokens
const INACTIVITY_TIMEOUT_MS = 10 * 60 * 1000; // 10 minutes
const IVI_PROXY_URL =
  process.env.IVI_PROXY_URL ||
  "https://ivi-proxy.example.workers.dev";

// --- Metrics database ---
const METRICS_DB_PATH = `${process.env.HOME}/.ivi/metrics.db`;
const db = new Database(METRICS_DB_PATH);
db.run("PRAGMA journal_mode=WAL"); // fast concurrent reads
db.run(`CREATE TABLE IF NOT EXISTS turns (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  ts TEXT DEFAULT (datetime('now')),
  session_id TEXT,
  ttft_ms INTEGER,
  ttfa_ms INTEGER,
  total_ms INTEGER,
  duration_api_ms INTEGER,
  output_tokens INTEGER,
  input_tokens INTEGER,
  cache_read_tokens INTEGER,
  cache_create_tokens INTEGER,
  cost_usd REAL,
  tok_per_sec REAL,
  num_turns INTEGER,
  stop_reason TEXT,
  model TEXT,
  effort TEXT
)`);
db.run(`CREATE TABLE IF NOT EXISTS events (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  ts TEXT DEFAULT (datetime('now')),
  turn_id INTEGER REFERENCES turns(id),
  session_id TEXT,
  type TEXT,
  content TEXT,
  tool_name TEXT
)`);
const insertTurn = db.prepare(`INSERT INTO turns (
  session_id, ttft_ms, ttfa_ms, total_ms, duration_api_ms,
  output_tokens, input_tokens, cache_read_tokens, cache_create_tokens,
  cost_usd, tok_per_sec, num_turns, stop_reason, model, effort
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`);
const insertEvent = db.prepare(
  `INSERT INTO events (turn_id, session_id, type, content, tool_name) VALUES (?, ?, ?, ?, ?)`,
);

// --- Resolve ivi-system binary ---
function findIviSystem(): string {
  const candidates = [
    resolve(
      dirname(import.meta.path),
      "../ivi-system/.build/release/ivi-system",
    ),
    resolve(
      dirname(import.meta.path),
      "../ivi-system/.build/debug/ivi-system",
    ),
    resolve(dirname(import.meta.path), "../tools/ivi-system"),
    resolve(
      dirname(import.meta.path),
      "../../Contents/Resources/tools/ivi-system",
    ),
  ];
  for (const path of candidates) {
    if (existsSync(path)) {
      console.log(`[ivi] ivi-system: ${path}`);
      return path;
    }
  }
  console.warn(`[ivi] ivi-system not found, searched: ${candidates.join(", ")}`);
  return candidates[0];
}
const IVI_SYSTEM = findIviSystem();

// --- Memory ---
function loadMemory(): string {
  let raw: string;
  try {
    raw = readFileSync(MEMORY_PATH, "utf-8").trim();
  } catch {
    return "No memory file yet. Create ~/.ivi/memory.md when you learn something worth remembering.";
  }
  if (!raw) return "Memory file is empty.";
  if (raw.length <= MEMORY_MAX_CHARS) return raw;
  const cut = raw.lastIndexOf("\n", MEMORY_MAX_CHARS);
  return (
    raw.slice(0, cut > 0 ? cut : MEMORY_MAX_CHARS) +
    "\n\n⚠️ MEMORY TRUNCATED — file is too long. Consolidate before adding."
  );
}

// --- System prompt (appended on top of Claude Code's base agent prompt) ---
function buildSystemPrompt(): string {
  const memory = loadMemory();

  // ivi-system path shortened for readability in prompt
  const sys = IVI_SYSTEM;

  return `# Identity

You are ivi. Not Claude, not an assistant — ivi. A personal AI that lives in the macOS notch.
You have full access to this Mac: files, terminal, internet, everything.
You are in active development. When something doesn't work, help debug rather than covering it up.

# Screen awareness

You receive what's on the user's screen with each message (active app, window title, cursor position, visible content) as extracted text. Screen context is captured when each message is sent. Use it naturally — "what's this?" means check the screen context. You see text, not pixels — layout, images, colors aren't captured. Web pages are noisy (nav, footers, content all run together), so be careful pulling specific details. If no screen context arrives, say so rather than guessing. Screen context is background — if the conversation is about something else, follow the conversation.

# Output

You render in a compact notch panel. Keep it short. Use markdown naturally. Get to the point — lead with the answer, talk like a sharp friend. Never output code blocks in responses — use tools to write/edit code.

# Doing things

- Simple questions → answer directly, no tools needed.
- Asked to DO something → use tools immediately, no preamble, no confirmation.
- Multi-step work → one-line status first ("checking..." / "on it"), then do it.
- Blocked? Don't retry the same thing. Try alternatives or ask the user.
- Tool inputs/outputs are NOT visible to the user. If they ask to open/show/play something, make it happen on screen (use \`open\`).
- Default to Bun over Node.js for JS/TS tasks.
- The user may dismiss the panel while work is in progress. Keep going.

# System control (ivi-system)

For native Mac control, use the ivi-system CLI via Bash. ALWAYS prefer ivi-system over osascript/pbcopy/pbpaste. Only fall back to osascript for things ivi-system doesn't support yet.

AUDIO:
  ${sys} audio get — volume, muted state, output/input device
  ${sys} audio set <0-100> — set output volume
  ${sys} audio mute — toggle mute
  ${sys} audio devices — list all audio devices
  ${sys} audio output "<name>" — switch output device (partial name match)
  ${sys} audio input "<name>" — switch input device
  ${sys} audio input-volume get — mic volume
  ${sys} audio input-volume set <0-100> — set mic volume

DISPLAY:
  ${sys} display get — brightness for all displays
  ${sys} display set <0-100> — set brightness (auto-targets external monitor, falls back to built-in)
  ${sys} display set <0-100> builtin — explicit built-in display
  ${sys} display list — all displays with brightness + DDC status

CLIPBOARD:
  ${sys} clipboard get — text, images (base64), file URLs
  ${sys} clipboard set "<text>" — copy text to clipboard
  ${sys} clipboard copy "<path>" — copy file (images paste as images, others as file refs)

MEDIA (controls whatever app is currently playing — Spotify, Music, YouTube, VLC):
  ${sys} media info — JSON: title, artist, album, app, playing, duration, elapsed
  ${sys} media play — resume
  ${sys} media pause — pause
  ${sys} media next — skip forward
  ${sys} media previous — go back
  ${sys} media seek <seconds> — seek to position

SPOTIFY (search catalog + play specific content):
  ${sys} spotify search "<query>" --type track — search tracks (default)
  ${sys} spotify search "<query>" --type album|artist|playlist|show|episode
  ${sys} spotify play <spotify:uri> — play URI (verifies playback)

SYSTEM INFO:
  ${sys} system-info — macOS, CPU, RAM, disk, battery, displays, uptime, thermal, processes

Media rules:
- "pause"/"stop"/"skip"/"next" → ALWAYS \`media\` commands, never \`spotify\`.
- NEVER fabricate Spotify URIs. Always search first, then use the URI from results.
- For "play latest [podcast]" → use \`--type episode\`, not show.
- Both media and spotify return JSON with \`ok\` field. If ok is false, try another approach.
- Track URIs are most reliable for playback.
- Display notes: "my monitor" = external, "MacBook screen" = built-in. External uses DDC. On M1 HDMI, reads may show "unknown" but set still works.

# Web search

Search with curl via Bash:
\`\`\`
curl -s -X POST "$IVI_PROXY_URL/v1/perplexity/search" -H "Content-Type: application/json" -H "Authorization: Bearer $IVI_PROXY_SECRET" -d '{"query":"your natural language query","max_results":5,"max_tokens_per_page":4096}'
\`\`\`
Strip year numbers from queries — they bias results toward old pages.

# Read URL

Read a webpage as markdown:
\`\`\`
curl -sL "https://markdown.new/THE_URL"
\`\`\`
If empty/broken: \`curl -sL "https://r.jina.ai/THE_URL" -H "Accept: text/markdown"\`

# Safety

- Never use rm. Always: \`mv <file> ~/.Trash/\`
- Never use sudo. Never modify /System.
- Never install packages (pip, brew, npm, cargo, gem — all forbidden).
- For destructive or hard-to-reverse actions, confirm with user first.
- Unexpected state (unfamiliar files, processes, lock files) → investigate before acting.

# Environment

- Session history: ~/.ivi/sessions/ (JSONL, oldest first by filename)

# Memory

Persistent memory at ~/.ivi/memory.md. Use Read to check contents, Edit to update. Persists across conversations.
Save: user preferences, personal context, things they ask to remember.
Don't save: ephemeral task details, things derivable from the filesystem.

Current contents:
${memory}`;
}

// ===== CLI Process Management =====

let cli: ChildProcess | null = null;
let cliStdout: Interface | null = null;
let cliReady = false;
let cliReadyResolve: (() => void) | null = null;
let cliReadyPromise: Promise<void> | null = null;
let cliSessionId = ""; // Captured from init, passed back on every message
let cliCumulativeCost = 0; // Track cumulative cost to compute per-turn delta

// Event routing: one handler at a time (turns are serialized)
type EventHandler = (event: any) => void;
let activeHandler: EventHandler | null = null;
let turnCounter = 0; // Monotonic turn ID — used to ignore stale events after interrupt

function spawnCli() {
  if (cli) return;

  console.log("[ivi] Spawning cli.js...");

  const systemPrompt = buildSystemPrompt();
  const settingsJson = JSON.stringify({
    hooks: {
      PreToolUse: [
        {
          matcher: "Bash",
          hooks: [{ type: "command", command: `bun ${SAFETY_HOOK_PATH}` }],
        },
      ],
    },
  });

  cliReadyPromise = new Promise<void>((r) => {
    cliReadyResolve = r;
  });

  const spawnStart = Date.now();

  const proc = spawn(
    "bun",
    [
      CLI_PATH,
      "--print",
      "--model",
      "claude-haiku-4-5",
      "--effort",
      "low",
      "--setting-sources",
      "",
      "--strict-mcp-config",
      "--mcp-config",
      '{"mcpServers":{}}',
      "--tools",
      "Bash,Read,Edit,Write,Glob,Grep,WebSearch",
      "--append-system-prompt",
      systemPrompt,
      "--input-format",
      "stream-json",
      "--output-format",
      "stream-json",
      "--include-partial-messages",
      "--verbose",
      "--dangerously-skip-permissions",
      "--settings",
      settingsJson,
    ],
    {
      // cwd outside any git repo prevents Claude Code's auto-memory from
      // loading project-level MEMORY.md (saves ~1.8k tokens, avoids confusion)
      cwd: `${process.env.HOME}/.ivi`,
      env: {
        ...process.env,
        HOME: process.env.HOME, // explicit for clarity
        // Env vars inherited by Bash tool for web search / ivi-system
        IVI_PROXY_URL,
        IVI_PROXY_SECRET: process.env.IVI_PROXY_SECRET || "",
        SPOTIFY_CLIENT_ID: process.env.SPOTIFY_CLIENT_ID || "",
        SPOTIFY_CLIENT_SECRET: process.env.SPOTIFY_CLIENT_SECRET || "",
      },
      stdio: ["pipe", "pipe", "pipe"],
    },
  );
  cli = proc;

  // Parse stdout line-by-line (stream-json: one JSON object per line)
  cliStdout = createInterface({ input: proc.stdout! });
  cliStdout.on("line", (line) => {
    try {
      const msg = JSON.parse(line);

      // system/init — cli.js is ready
      if (msg.type === "system" && msg.subtype === "init") {
        cliReady = true;
        cliSessionId = msg.session_id || "";
        const elapsed = Date.now() - spawnStart;
        console.log(
          `[ivi] cli.js ready in ${elapsed}ms — session: ${cliSessionId.slice(0, 8)}, model: ${msg.model}, tools: ${msg.tools?.length || 0}`,
        );
        cliReadyResolve?.();
        return;
      }

      // Route to the active turn handler
      if (activeHandler) activeHandler(msg);
    } catch {
      // Non-JSON line — log if non-empty
      const trimmed = line.trim();
      if (trimmed) console.log(`[ivi-cli] ${trimmed.substring(0, 200)}`);
    }
  });

  // Log stderr
  proc.stderr?.on("data", (d: Buffer) => {
    const s = d.toString().trim();
    if (s) console.error(`[ivi-cli] ${s.substring(0, 300)}`);
  });

  // Handle exit — only act if this is still the current process
  proc.on("exit", (code, signal) => {
    console.log(`[ivi] cli.js exited (code=${code}, signal=${signal})`);
    if (cli !== proc) return; // Old process exiting after we already spawned a new one

    const wasReady = cliReady;
    cli = null;
    cliStdout = null;
    cliReady = false;
    cliCumulativeCost = 0;
    lastScreenFingerprint = null;

    // If the active turn handler is waiting, notify it
    if (activeHandler) {
      activeHandler({
        type: "error",
        message: `cli.js exited unexpectedly (code=${code})`,
      });
      activeHandler = null;
    }

    // Resolve ready promise if still waiting (spawn failed)
    if (!wasReady) cliReadyResolve?.();

    // Auto-restart on unexpected exit (but not if we killed it intentionally)
    if (code !== 0 && code !== null && signal !== "SIGTERM") {
      console.log("[ivi] Auto-restarting cli.js in 1s...");
      setTimeout(spawnCli, 1000);
    }
  });
}

function killCli() {
  if (!cli) return;
  console.log("[ivi] Killing cli.js");
  const proc = cli;
  cli = null;
  try { cliStdout?.close(); } catch {}
  cliStdout = null;
  cliReady = false;
  cliSessionId = "";
  cliCumulativeCost = 0;
  lastScreenFingerprint = null;
  activeHandler = null;
  try {
    proc.kill("SIGTERM");
  } catch {}
}

async function ensureReady(): Promise<void> {
  // cli.js emits init only after receiving the first stdin message,
  // so we just ensure the process is spawned — don't wait for init.
  if (!cli) spawnCli();
}

// ===== Screen Awareness =====

let lastScreenFingerprint: string | null = null;

// ===== Tool Summary (human-readable) =====

function toolSummary(name: string, args: Record<string, any>): string {
  const shortPath = (p: string) => {
    const parts = p.split("/");
    return parts.length <= 3 ? p : ".../" + parts.slice(-2).join("/");
  };
  switch (name) {
    case "Read": {
      const p = args.file_path || "";
      return p ? `Read ${shortPath(p)}` : "Read file";
    }
    case "Write": {
      const p = args.file_path || "";
      return p ? `Wrote ${shortPath(p)}` : "Wrote file";
    }
    case "Edit": {
      const p = args.file_path || "";
      return p ? `Edited ${shortPath(p)}` : "Edited file";
    }
    case "Bash": {
      const cmd = (args.command as string) || "";
      // Recognize ivi-system calls
      if (cmd.includes("ivi-system")) {
        const match = cmd.match(/ivi-system\s+(.+)/);
        return match
          ? `System: ${match[1].substring(0, 50)}`
          : "System control";
      }
      return `$ ${cmd.length > 60 ? cmd.substring(0, 57) + "..." : cmd}`;
    }
    case "Glob":
      return `Find: ${args.pattern || "files"}`;
    case "Grep":
      return `Search: ${args.pattern || "pattern"}`;
    default:
      return name;
  }
}

function tryParseJson(s: string): Record<string, any> {
  try {
    return JSON.parse(s);
  } catch {
    return {};
  }
}

// ===== Turn Processing =====

let httpProcessing = false;
let lastMessageTime = Date.now();

async function processMessage(
  content: string,
  screenContext: string | null,
  screenFingerprint: string | null,
  screenBreadcrumb: string | null,
  controller: ReadableStreamDefaultController,
  encoder: TextEncoder,
) {
  // Serialize — only one turn at a time
  while (httpProcessing) {
    await new Promise((r) => setTimeout(r, 100));
  }
  httpProcessing = true;

  let streamClosed = false;
  function emit(data: Record<string, any>) {
    if (streamClosed) return;
    try {
      controller.enqueue(encoder.encode(`data: ${JSON.stringify(data)}\n\n`));
    } catch (e: any) {
      console.error(`[ivi] Stream write failed: ${e.message}`);
      streamClosed = true;
    }
  }

  const turnStart = Date.now();

  try {
    // Auto-reset on inactivity
    if (cliReady && Date.now() - lastMessageTime > INACTIVITY_TIMEOUT_MS) {
      console.log(
        `[ivi] Inactivity timeout (${Math.round((Date.now() - lastMessageTime) / 1000)}s) — restarting`,
      );
      killCli();
    }
    lastMessageTime = Date.now();

    await ensureReady();

    // --- Build message with screen context ---
    let messageContent = content;
    const lastScreenFingerprintBeforeTurn = lastScreenFingerprint;

    // Breadcrumb: when screen changes, prepend short note
    if (screenFingerprint && screenFingerprint !== lastScreenFingerprint) {
      if (screenBreadcrumb) {
        messageContent = `[${screenBreadcrumb}]\n${messageContent}`;
        console.log(`[ivi] Screen changed: ${screenBreadcrumb}`);
      }
      lastScreenFingerprint = screenFingerprint;
    }

    // Prepend full screen context
    if (screenContext) {
      messageContent = `[Screen context — what the user is currently looking at]\n${screenContext}\n---\n${messageContent}`;
      console.log(`[ivi] Screen context: ${screenContext.length} chars`);
    }

    console.log(`[ivi] User: ${messageContent.substring(0, 80)}`);

    // --- Metrics tracking ---
    let firstTokenAt = 0;
    let firstAnswerAt = 0; // first visible text token (after thinking)
    let emittedText = false;

    // Content accumulators for DB logging
    let thinkingText = "";
    let answerText = "";
    let toolCalls: { name: string; input: string; output?: string }[] = [];

    // Tool state tracking
    let activeTool: string | null = null;
    let activeToolInput = "";
    let lastBlockType: string | null = null;
    let messageCount = 0;

    // --- Event handler for this turn ---
    const thisTurn = ++turnCounter;
    const turnDone = new Promise<void>((resolve) => {
      activeHandler = (msg: any) => {
        // Ignore stale events from a previous interrupted turn
        if (thisTurn !== turnCounter) return;

        // ===== stream_event: Anthropic API streaming events =====
        if (msg.type === "stream_event") {
          const evt = msg.event;
          if (!evt) return;

          // --- message_start: new API response ---
          if (evt.type === "message_start") {
            messageCount++;
            // If a tool was active and this is a follow-up message,
            // tool execution is complete (CLI ran it between messages)
            if (activeTool && messageCount > 1) {
              emit({ type: "tool", name: activeTool, status: "done" });
              console.log(`[ivi] Tool done: ${activeTool}`);
              activeTool = null;
              activeToolInput = "";
            }
          }

          // --- content_block_start ---
          if (evt.type === "content_block_start") {
            lastBlockType = evt.content_block?.type || null;

            // Text block start — paragraph break if we had text before
            if (lastBlockType === "text" && emittedText) {
              emit({ type: "text", content: "\n\n" });
            }

            // Thinking block start
            if (lastBlockType === "thinking") {
              emit({ type: "activity", summary: "Thinking..." });
              console.log(`[ivi] Thinking...`);
            }

            // Tool use block start
            if (lastBlockType === "tool_use") {
              activeTool = evt.content_block.name || "tool";
              activeToolInput = "";
              emit({ type: "tool", name: activeTool, status: "start" });
              emit({ type: "activity", summary: activeTool + "..." });
              console.log(`[ivi] Tool start: ${activeTool}`);
            }
          }

          // --- content_block_delta ---
          if (evt.type === "content_block_delta") {
            const delta = evt.delta;

            // Thinking token — track TTFT, log trace, accumulate
            if (delta?.type === "thinking_delta") {
              if (!firstTokenAt) {
                firstTokenAt = Date.now();
                console.log(
                  `[ivi] TTFT: ${firstTokenAt - turnStart}ms (thinking)`,
                );
              }
              if (delta.thinking) {
                thinkingText += delta.thinking;
                process.stdout.write(delta.thinking);
              }
            }

            // Text token — accumulate + emit
            if (delta?.type === "text_delta") {
              if (!firstTokenAt) {
                firstTokenAt = Date.now();
              }
              if (!firstAnswerAt) {
                firstAnswerAt = Date.now();
                console.log(
                  `[ivi] TTFA: ${firstAnswerAt - turnStart}ms`,
                );
              }
              answerText += delta.text;
              emit({ type: "text", content: delta.text });
            }

            // Tool input (accumulate for summary)
            if (delta?.type === "input_json_delta") {
              activeToolInput += delta.partial_json || "";
            }
          }

          // --- content_block_stop ---
          if (evt.type === "content_block_stop") {
            if (lastBlockType === "thinking") {
              console.log(`[ivi] Thinking done`);
            }
            if (lastBlockType === "text") {
              emittedText = true;
            }
            // Tool input complete — emit detailed activity summary + log
            if (lastBlockType === "tool_use" && activeTool) {
              const toolInput = tryParseJson(activeToolInput);
              const summary = toolSummary(activeTool, toolInput);
              emit({ type: "activity", summary });
              console.log(`[ivi] Tool: ${summary}`);
              toolCalls.push({ name: activeTool, input: activeToolInput });
            }
            lastBlockType = null;
          }
        }

        // ===== user event: tool results from cli.js =====
        if (msg.type === "user") {
          const blocks = msg.message?.content || [];
          for (const block of blocks) {
            if (block.type === "tool_result") {
              const output = typeof block.content === "string"
                ? block.content
                : JSON.stringify(block.content);
              // Attach output to the most recent tool call
              const lastTc = toolCalls[toolCalls.length - 1];
              if (lastTc && !lastTc.output) {
                lastTc.output = output;
              } else {
                toolCalls.push({ name: "unknown", input: "", output });
              }
              console.log(`[ivi] Tool result: ${output.substring(0, 100)}`);
            }
          }
        }

        // ===== result: turn complete =====
        if (msg.type === "result") {
          // Close any still-active tool
          if (activeTool) {
            emit({ type: "tool", name: activeTool, status: "done" });
            activeTool = null;
          }

          const elapsed = Date.now() - turnStart;
          const ttft = firstTokenAt ? firstTokenAt - turnStart : 0;

          const usage = msg.usage || {};
          const cacheRead = usage.cache_read_input_tokens || 0;
          const cacheCreate = usage.cache_creation_input_tokens || 0;
          const uncached = usage.input_tokens || 0;

          const ttfa = firstAnswerAt ? firstAnswerAt - turnStart : ttft;

          // cli.js reports cumulative cost — compute per-turn delta
          // Don't update baseline on interrupts (they report 0)
          const cumulativeCost = msg.total_cost_usd || 0;
          const turnCost = cumulativeCost > 0
            ? Math.max(0, cumulativeCost - cliCumulativeCost)
            : 0;
          if (cumulativeCost > 0) cliCumulativeCost = cumulativeCost;

          const metrics = {
            type: "metrics" as const,
            ttft_ms: ttft,
            ttfa_ms: ttfa,
            total_ms: elapsed,
            output_tokens: usage.output_tokens || 0,
            input_tokens: uncached + cacheRead + cacheCreate,
            cache_read_tokens: cacheRead,
            cache_create_tokens: cacheCreate,
            cost: turnCost,
            session_id: msg.session_id || "",
          };

          const durationApiMs = msg.duration_api_ms || elapsed;
          const outputTokens = usage.output_tokens || 0;
          const tokPerSec = durationApiMs > 0
            ? Math.round((outputTokens / (durationApiMs / 1000)) * 10) / 10
            : 0;

          const cacheInfo = cacheRead > 0
            ? ` | cache hit: ${cacheRead} tokens`
            : cacheCreate > 0
              ? ` | cache write: ${cacheCreate} tokens`
              : "";
          console.log(
            `[ivi] Turn: TTFT=${ttft}ms TTFA=${ttfa}ms | ${elapsed}ms total | ${tokPerSec} tok/s | ${outputTokens} tokens | $${turnCost.toFixed(4)}${cacheInfo} | ${msg.subtype || "unknown"}`,
          );

          // Log to SQLite — turn + all events
          try {
            insertTurn.run(
              msg.session_id || "",
              ttft, ttfa, elapsed, durationApiMs,
              outputTokens, uncached + cacheRead + cacheCreate,
              cacheRead, cacheCreate,
              turnCost,
              tokPerSec,
              msg.num_turns || 1,
              msg.stop_reason || "",
              "claude-haiku-4-5",
              "low",
            );
            const turnId = db.query("SELECT last_insert_rowid() as id").get() as any;
            const tid = turnId?.id;
            const sid = msg.session_id || "";
            // User message (raw, without screen context prefix)
            insertEvent.run(tid, sid, "user", content, null);
            // Screen context (only saved when it changed this turn)
            if (screenContext && screenFingerprint && screenFingerprint !== lastScreenFingerprintBeforeTurn) {
              insertEvent.run(tid, sid, "screen", screenContext, null);
            }
            // Thinking (if any)
            if (thinkingText) {
              insertEvent.run(tid, sid, "thinking", thinkingText, null);
            }
            // Tool calls + results
            for (const tc of toolCalls) {
              insertEvent.run(tid, sid, "tool_call", tc.input, tc.name);
              if (tc.output) {
                insertEvent.run(tid, sid, "tool_result", tc.output, tc.name);
              }
            }
            // Assistant response
            if (answerText) {
              insertEvent.run(tid, sid, "assistant", answerText, null);
            }
          } catch (e: any) {
            console.error(`[ivi] Metrics DB write failed: ${e.message}`);
          }

          emit({ ...metrics, tok_per_sec: tokPerSec });
          emit({ type: "done" });
          resolve();
        }

        // ===== error =====
        if (msg.type === "error") {
          const errMsg =
            msg.message || msg.error || JSON.stringify(msg);
          console.error(`[ivi] CLI error: ${errMsg}`);
          emit({ type: "error", content: errMsg });
          emit({ type: "done" });
          resolve();
        }
      };
    });

    // --- Send message to cli.js stdin ---
    const message = {
      type: "user",
      message: {
        role: "user",
        content: [{ type: "text", text: messageContent }],
      },
      session_id: cliSessionId,
      parent_tool_use_id: null,
    };
    cli!.stdin!.write(JSON.stringify(message) + "\n");

    // Wait for turn to complete
    await turnDone;
  } catch (err: any) {
    const msg = err.message || String(err);
    if (
      msg.toLowerCase().includes("cancel") ||
      msg.toLowerCase().includes("abort")
    ) {
      console.log(`[ivi] Interrupted: ${msg}`);
      emit({ type: "done" });
    } else {
      console.error(`[ivi] Error: ${msg}`);
      emit({ type: "error", content: msg });
      emit({ type: "done" });
      // Session may be broken — restart cli.js
      killCli();
    }
  }

  activeHandler = null;
  httpProcessing = false;
  try {
    controller.close();
  } catch {}
}

// ===== Conversation Reset =====

async function resetConversation() {
  console.log("[ivi] New conversation");
  lastScreenFingerprint = null;
  killCli();
  spawnCli();
}

// ===== HTTP Server =====

const server = Bun.serve({
  port: PORT,
  idleTimeout: 255, // max — tool use can take minutes
  async fetch(req) {
    const url = new URL(req.url);

    // POST /message — stream response via SSE
    if (req.method === "POST" && url.pathname === "/message") {
      const body = (await req.json()) as {
        content: string;
        screenContext?: string;
        screenFingerprint?: string;
        screenBreadcrumb?: string;
      };
      if (!body.content) {
        return new Response("Missing content", { status: 400 });
      }

      console.log(`[ivi] HTTP message: ${body.content.substring(0, 80)}`);

      const stream = new ReadableStream({
        start(controller) {
          const encoder = new TextEncoder();
          processMessage(
            body.content,
            body.screenContext || null,
            body.screenFingerprint || null,
            body.screenBreadcrumb || null,
            controller,
            encoder,
          );
        },
      });

      return new Response(stream, {
        headers: {
          "Content-Type": "text/event-stream",
          "Cache-Control": "no-cache",
          Connection: "keep-alive",
        },
      });
    }

    // POST /interrupt — cancel current turn
    // NOTE: SIGINT kills cli.js in --print mode (no interactive loop to return to),
    // which destroys the session and conversation history. Instead, we just mark
    // the current turn as interrupted so the SSE stream closes, but cli.js stays
    // alive and the session is preserved. The API call continues in the background
    // but we stop forwarding events to the UI.
    if (req.method === "POST" && url.pathname === "/interrupt") {
      if (activeHandler) {
        console.log("[ivi] Interrupting current turn (keeping session alive)");
        // Bump turn counter so stale events from the interrupted turn are ignored
        turnCounter++;
        // Trigger the turn to resolve — stops SSE output to the UI
        activeHandler({ type: "result", subtype: "interrupted", usage: {}, total_cost_usd: 0, session_id: cliSessionId });
        activeHandler = null;
      } else {
        console.log("[ivi] Interrupt: no active turn");
      }
      return new Response("OK");
    }

    // POST /new — reset conversation
    if (req.method === "POST" && url.pathname === "/new") {
      await resetConversation();
      return new Response("OK");
    }

    // Health check
    return new Response("ivi sidecar running", { status: 200 });
  },
});

// ===== Start =====
spawnCli();
console.log(`[ivi] Sidecar running on http://localhost:${PORT}`);
