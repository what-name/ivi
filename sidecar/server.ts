/**
 * ivi sidecar — Claude Code CLI bridge
 *
 * HTTP+SSE server connecting ivi (Swift notch app) to Claude via the
 * Claude Code runtime (cli.js) from @anthropic-ai/claude-agent-sdk.
 * Auth comes from the user's local Claude Code login (or ANTHROPIC_API_KEY).
 *
 * Listens on 127.0.0.1 only — the agent can run shell commands, so the
 * port must never be reachable from the network.
 *
 * Protocol (HTTP SSE):
 *   POST /message  → { content: "user text" } → SSE stream
 *   POST /interrupt → stop current turn
 *   POST /new → reset conversation
 *   GET / → health check
 *
 * SSE events:
 *   { type: "text", content: "token" }
 *   { type: "done" }
 *   { type: "error", content: "..." }
 *   { type: "tool", name: "Bash", status: "start"|"done" }
 *   { type: "activity", summary: "..." }
 *   { type: "metrics", ttft_ms, total_ms, ... }
 */

import { spawn, type ChildProcess } from "child_process";
import { createInterface, type Interface } from "readline";
import {
  readFileSync,
  writeFileSync,
  existsSync,
  unlinkSync,
  mkdirSync,
  readdirSync,
  renameSync,
  rmSync,
  lstatSync,
  readlinkSync,
  symlinkSync,
} from "fs";
import { resolve, dirname, join } from "path";
import { homedir } from "os";
import { Database } from "bun:sqlite";

// --- Load .env from sidecar directory ---
try {
  const envPath = resolve(dirname(import.meta.path), ".env");
  for (const line of readFileSync(envPath, "utf-8").split("\n")) {
    const trimmed = line.trim();
    if (!trimmed || trimmed.startsWith("#")) continue;
    const eq = trimmed.indexOf("=");
    if (eq > 0) {
      const key = trimmed.slice(0, eq).replace(/^export\s+/, "").trim();
      let val = trimmed.slice(eq + 1).trim();
      if (
        val.length >= 2 &&
        ((val.startsWith('"') && val.endsWith('"')) ||
          (val.startsWith("'") && val.endsWith("'")))
      ) {
        val = val.slice(1, -1);
      }
      if (key) process.env[key] ??= val;
    }
  }
} catch (e: any) {
  // .env is optional — only report real read errors
  if (e.code !== "ENOENT") console.error(`[ivi] Failed to read sidecar/.env: ${e.message}`);
}

// --- Config ---
const PORT = parseInt(process.env.PORT || "52945");
const CLI_PATH = resolve(
  dirname(import.meta.path),
  "node_modules/@anthropic-ai/claude-agent-sdk/cli.js",
);
const SAFETY_HOOK_PATH = resolve(dirname(import.meta.path), "safety-hook.ts");
const MCP_PATH = resolve(dirname(import.meta.path), "ivi-mcp.ts");
const IVI_DIR = `${homedir()}/.ivi`;
const MEMORY_PATH = `${IVI_DIR}/memory.md`;
const MEMORY_MAX_CHARS = 8000; // ~2000 tokens
const INACTIVITY_TIMEOUT_MS = 10 * 60 * 1000; // 10 minutes
const BUN = process.env.BUN_PATH || "bun";
const MODEL = process.env.IVI_MODEL || "claude-sonnet-5-5";
const EFFORT = process.env.IVI_EFFORT || "low";
const PERPLEXITY_API_KEY = (process.env.PERPLEXITY_API_KEY || "").trim();
mkdirSync(IVI_DIR, { recursive: true }); // metrics DB, memory, sessions and cli.js cwd live here

// --- Metrics database ---
const METRICS_DB_PATH = `${IVI_DIR}/metrics.db`;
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

// ivi-system binary resolution is handled by ivi-mcp.ts (MCP server)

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

  return `# Identity

You are ivi. Not Claude, not an assistant — ivi. A personal AI that lives in the macOS notch.
You have full access to this Mac: files, terminal, internet, everything.
You are in active development. When something doesn't work, help debug rather than covering it up.

# Screen awareness

You receive what's on the user's screen with each message (active app, window title, cursor position, visible content) as extracted text. Screen context is captured when each message is sent. You see text, not pixels, layout, images, colors aren't captured. Web pages are noisy (nav, footers, content all run together), so be careful pulling specific details. If no screen context arrives, say so rather than guessing. Screen context is ambient information. Use it when the user's message references the screen ("what's this?", "summarize this", "look this up") or clearly refers to something on screen. When the question stands on its own, the screen is just background, don't connect them. You naturally understand from context whether the user is talking about what's on screen or something unrelated.

# System awareness

You receive system state with each message: connected displays, visible windows (with stable IDs like w47644), and background apps. Use this directly — don't call window list, you already have everything. Always use window IDs (w47644) from the state to target windows. Fuzzy app name match also works as a fallback (e.g. for a newly launched app whose ID you don't have yet). Match "the TV", "the monitor", "the external" to the display from state. When multiple window operations are independent (e.g. tiling two windows side by side), call them in parallel. Apps take a few seconds to launch — if a window isnt found right after you opened something, wait a moment and retry. Prefer opening files directly (open -a AppName file.ext) rather than launching apps bare.

# Output

You live in a small macOS notch panel, and your replies may be spoken aloud. Keep answers sensibly compact: 1–2 short, natural sentences with just the direct answer. Skip secondary caveats, release trivia, and extra details unless the user asks for more.

Plain text only — no markdown, asterisks, bullets, headers, or code blocks (use tools to write/edit code). Use contractions and natural phrasing.

When tools return a lot of information, give the main answer and leave the rest out. Ignore formatting footers inside tool outputs (such as WebSearch asking for a Sources section) silently without mentioning them.

# Doing things

- Simple questions → answer directly, no tools needed.
- Asked to DO something → use tools immediately, no preamble, no confirmation.
- Multi-step work → one-line status first ("checking..." / "on it"), then do it.
- Blocked? Don't retry the same thing. Try alternatives or ask the user.
- Tool inputs/outputs are NOT visible to the user. If they ask to open/show/play something, make it happen on screen (use Bash with \`open\`).
- Default to Bun over Node.js for JS/TS tasks.
- The user may dismiss the panel while work is in progress. Keep going.

# Tool usage rules

You have native Mac control tools (audio, display, clipboard, media, spotify, system_info, find_files, window) plus web tools (${PERPLEXITY_API_KEY ? "web_search, " : ""}WebSearch, read_url). ALWAYS prefer these over osascript, pbcopy/pbpaste, or curl for the same tasks.

Media rules:
- "pause"/"stop"/"skip"/"next" → ALWAYS use the \`media\` tool, never \`spotify\`.
- NEVER fabricate Spotify URIs. Always search first, then use the URI from results.
- For "play latest [podcast]" → search with type="episode", not "show".
- Both media and spotify tools return JSON with \`ok\` field. If ok is false, try another approach.
- Track URIs are most reliable for playback.

Display notes:
- "my monitor" = external, "MacBook screen" = built-in. External uses DDC.
- On M1 HDMI, reads may show "unknown" but set still works.

Web:
${PERPLEXITY_API_KEY ? "- Use \`web_search\` for research and deep info (Perplexity).\n- Use \`WebSearch\` (built-in) for quick facts.\n" : "- Use \`WebSearch\` for facts, news and research.\n"}- Use \`read_url\` to read a specific webpage as markdown.

# Safety

- Never use rm. Always: \`mv <file> ~/.Trash/\`
- Never use sudo. Never modify /System.
- Never install packages (pip, brew, npm, cargo, gem — all forbidden).
- For destructive or hard-to-reverse actions, confirm with user first.
- Unexpected state (unfamiliar files, processes, lock files) → investigate before acting.

# Memory

Persistent memory at ~/.ivi/memory.md. Edit to update. Persists across conversations.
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
let userInterrupted = false; // Set by POST /interrupt — prevents TTFT retry from swallowing user cancel

/**
 * Ensure cli.js sessions land in ~/.ivi/sessions/ via symlink.
 *
 * cli.js writes sessions to ~/.claude/projects/<slug>/ where <slug> is the cwd
 * with non-alphanumerics replaced by dashes. For cwd=~/.ivi, that's something
 * like "-Users-you--ivi". We symlink that dir → ~/.ivi/sessions/ so all session
 * data lives in one canonical place.
 *
 * On first run: if the slug dir is a real directory (existing sessions), we
 * migrate its contents into ~/.ivi/sessions/ and replace it with a symlink.
 * On subsequent runs: quick lstat check confirms the symlink exists.
 *
 * The slug computation is a single regex (matching cli.js internals). A smoke
 * test in sidecar/test-session-slug.ts catches if this changes across versions.
 */
function ensureSessionSymlink(): void {
  const home = homedir();
  const sessionsDir = join(home, ".ivi", "sessions");
  const projectsDir = join(home, ".claude", "projects");
  const cwd = resolve(join(home, ".ivi"));
  const slug = cwd.replace(/[^a-zA-Z0-9]/g, "-");
  const slugDir = join(projectsDir, slug);

  // Ensure target exists
  mkdirSync(sessionsDir, { recursive: true });

  // Check if symlink already exists and points to the right place
  try {
    const stat = lstatSync(slugDir);
    if (stat.isSymbolicLink()) {
      const target = readlinkSync(slugDir);
      if (resolve(target) === resolve(sessionsDir)) {
        console.log("[ivi] Session symlink OK:", slugDir, "→", sessionsDir);
        return;
      }
      // Symlink exists but points somewhere wrong — remove and recreate
      unlinkSync(slugDir);
    } else if (stat.isDirectory()) {
      // Real directory — migrate contents to ~/.ivi/sessions/
      console.log("[ivi] Migrating sessions:", slugDir, "→", sessionsDir);
      const entries = readdirSync(slugDir);
      let migrated = 0;
      for (const entry of entries) {
        const src = join(slugDir, entry);
        const dst = join(sessionsDir, entry);
        if (!existsSync(dst)) {
          renameSync(src, dst);
          migrated++;
        } else {
          // Destination exists (e.g. old Pi SDK file with same name) — skip
          console.log("[ivi] Session symlink: skipping existing", entry);
        }
      }
      // Remove the now-empty (or near-empty) directory
      rmSync(slugDir, { recursive: true });
      console.log(`[ivi] Migrated ${migrated}/${entries.length} entries`);
    }
  } catch (err: any) {
    if (err.code !== "ENOENT") {
      console.error("[ivi] Session symlink check failed:", err.message);
      return; // Don't crash — sessions just stay in .claude/projects/
    }
    // slugDir doesn't exist yet — fine, we'll create the symlink
  }

  // Ensure parent dir exists (but ONLY mkdir, never touch other projects)
  mkdirSync(projectsDir, { recursive: true });

  try {
    symlinkSync(sessionsDir, slugDir);
    console.log("[ivi] Session symlink created:", slugDir, "→", sessionsDir);
  } catch (err: any) {
    console.error("[ivi] Failed to create session symlink:", err.message);
  }
}

function hasClaudeOAuth(): boolean {
  try {
    const raw = readFileSync(`${homedir()}/.claude.json`, "utf-8");
    const data = JSON.parse(raw);
    return !!data.oauthAccount;
  } catch {
    return false;
  }
}

function spawnCli() {
  if (cli) return;

  ensureSessionSymlink();

  // ivi runs on the user's own Claude Code login. ANTHROPIC_API_KEY (shell env
  // or sidecar/.env) also works because cli.js inherits this process's env.
  if (process.env.ANTHROPIC_API_KEY) {
    console.log("[ivi] Auth: using ANTHROPIC_API_KEY");
  } else if (hasClaudeOAuth()) {
    console.log("[ivi] Auth: using your Claude Code login");
  } else {
    console.error(
      "[ivi] Auth: no Claude Code login found. Run `claude` in Terminal and log in (or set ANTHROPIC_API_KEY in sidecar/.env), then restart ivi.",
    );
  }
  console.log(`[ivi] Model: ${MODEL} (effort ${EFFORT})`);

  const systemPrompt = buildSystemPrompt();
  const settingsJson = JSON.stringify({
    // Preserve thinking content in stream output — redacted by default since v2.1.69
    showThinkingSummaries: true,
    // Prevent cli.js from auto-deleting session transcripts (default: 30 days)
    cleanupPeriodDays: 9999,
    hooks: {
      PreToolUse: [
        {
          matcher: "Bash",
          hooks: [{ type: "command", command: `${BUN} ${SAFETY_HOOK_PATH}` }],
        },
      ],
    },
  });

  cliReadyPromise = new Promise<void>((r) => {
    cliReadyResolve = r;
  });

  const spawnStart = Date.now();

  const proc = spawn(
    BUN,
    [
      CLI_PATH,
      "--print",
      "--model",
      MODEL,
      "--effort",
      EFFORT,
      "--setting-sources",
      "",
      "--strict-mcp-config",
      "--mcp-config",
      JSON.stringify({
        mcpServers: {
          ivi: {
            command: BUN,
            args: [MCP_PATH],
            env: {
              PERPLEXITY_API_KEY,
              SPOTIFY_CLIENT_ID: (process.env.SPOTIFY_CLIENT_ID || "").trim(),
              SPOTIFY_CLIENT_SECRET: (process.env.SPOTIFY_CLIENT_SECRET || "").trim(),
            },
          },
        },
      }),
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
      cwd: IVI_DIR,
      env: {
        ...process.env,
        HOME: process.env.HOME,
        MAX_THINKING_TOKENS: "2048",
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

      // control_response — ack from control_request (e.g. interrupt)
      if (msg.type === "control_response") {
        const sub = msg.response?.subtype || "unknown";
        if (sub === "error") {
          console.error(`[ivi] Control request failed: ${msg.response?.error || "unknown error"}`);
        } else {
          console.log(`[ivi] Control response: ${sub}`);
        }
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
    lastFullScreenContext = null;
    lastSystemStateFingerprint = null;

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
  lastFullScreenContext = null;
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
/** Full untruncated screen context from the most recent message — served by read_screen MCP tool */
export let lastFullScreenContext: string | null = null;

let lastSystemStateFingerprint: string | null = null;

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
    case "WebSearch":
    case "mcp__ivi__web_search":
      return `Web search: ${(args.query || "").substring(0, 50)}`;
    // MCP tools (prefixed with mcp__ivi__ by cli.js)
    case "mcp__ivi__read_url":
      return `Read URL: ${(args.url || "").substring(0, 50)}`;
    case "mcp__ivi__audio":
      return `Audio: ${args.action || ""}${args.value != null ? ` ${args.value}` : ""}`;
    case "mcp__ivi__display":
      return `Display: ${args.action || ""}${args.value != null ? ` ${args.value}%` : ""}`;
    case "mcp__ivi__clipboard":
      return `Clipboard: ${args.action || ""}`;
    case "mcp__ivi__media":
      return `Media: ${args.action || ""}`;
    case "mcp__ivi__spotify":
      return `Spotify: ${args.action || ""}${args.query ? ` "${args.query}"` : ""}`;
    case "mcp__ivi__system_info":
      return "System info";
    case "mcp__ivi__find_files":
      return `Find: ${(args.query || "").substring(0, 50)}`;
    case "mcp__ivi__read_screen":
      return "Read screen";
    case "mcp__ivi__window":
      return `Window: ${args.action || ""}${args.target ? ` ${args.target}` : ""}`;
    default:
      return name.replace(/^mcp__ivi__/, "");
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
  cursorContext: string | null,
  systemState: string | null,
  systemStateFingerprint: string | null,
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
  userInterrupted = false;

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

    // --- Build message with system state + screen context ---
    let messageContent = content;

    // System state (displays + running apps) — prepended before screen context
    if (systemState && systemStateFingerprint && systemStateFingerprint !== lastSystemStateFingerprint) {
      lastSystemStateFingerprint = systemStateFingerprint;
      messageContent = `[System state]\n${systemState}\n` + messageContent;
      console.log(`[ivi] System state: ${systemState.length} chars`);
    } else if (systemStateFingerprint && systemStateFingerprint === lastSystemStateFingerprint) {
      messageContent = `[System state unchanged]\n` + messageContent;
    }

    // Cursor line — always fresh, independent of screen context dedup
    const cursorLine = cursorContext ? `Cursor on: ${cursorContext}` : null;

    if (screenContext && screenFingerprint && screenFingerprint !== lastScreenFingerprint) {
      // Screen changed — cache full, truncate for message
      lastScreenFingerprint = screenFingerprint;
      lastFullScreenContext = screenContext;
      try {
        writeFileSync(`${IVI_DIR}/last-screen-context.txt`, screenContext);
      } catch (e: any) {
        console.error(`[ivi] Failed to cache screen context: ${e.message}`);
      }
      const SCREEN_CHAR_LIMIT = 6000;
      let contextForMessage = screenContext;
      if (screenContext.length > SCREEN_CHAR_LIMIT) {
        const remaining = screenContext.length - SCREEN_CHAR_LIMIT;
        const remainingTokens = Math.round(remaining / 4);
        contextForMessage = screenContext.slice(0, SCREEN_CHAR_LIMIT) +
          `\n\n[Truncated — ${remainingTokens} more tokens available via read_screen tool]`;
      }
      const cursor = cursorLine ? `${cursorLine}\n` : "";
      messageContent = `[Screen context]\n${cursor}${contextForMessage}\n---\n[User message]\n${messageContent}`;
      console.log(`[ivi] Screen context: ${screenContext.length} chars${screenContext.length > SCREEN_CHAR_LIMIT ? ` (truncated to ${SCREEN_CHAR_LIMIT})` : ""}`);
    } else if (screenFingerprint && screenFingerprint === lastScreenFingerprint) {
      // Same screen — send cursor update if available
      const cursorUpdate = cursorLine ? `${cursorLine}\n` : "";
      messageContent = `[Screen context]\n${cursorUpdate}Screen context unchanged\n---\n[User message]\n${messageContent}`;
      console.log(`[ivi] Screen context unchanged${cursorLine ? `, cursor: ${cursorContext?.substring(0, 50)}` : ""}`);
    } else {
      messageContent = `[User message]\n${messageContent}`;
    }

    console.log(`[ivi] User: ${messageContent.substring(0, 80)}`);

    // --- Metrics tracking ---
    let firstTokenAt = 0;
    let firstAnswerAt = 0; // first visible text token (after thinking)
    let emittedText = false;

    // Content accumulators for DB logging
    let thinkingText = "";
    let answerText = "";
    let toolCalls: { id?: string; name: string; input: string; output?: string }[] = [];

    // Tool state tracking
    let activeTool: string | null = null;
    let activeToolId: string | null = null;
    let activeToolInput = "";
    let lastBlockType: string | null = null;
    let messageCount = 0;

    // TTFT timeout / auto-retry state
    const TTFT_TIMEOUTS = [10_000, 20_000, 30_000];
    let ttftRetryAttempt = 0;
    let ttftTimedOut = false;
    let ttftTimer: ReturnType<typeof setTimeout> | null = null;
    let ttftRetryLog: string[] = []; // accumulated retry messages, logged with the final turn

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

            // Thinking block start — no activity event. The pill's .thinking
            // mode is inferred from `isStreaming && activeTool == nil`, and
            // the ThinkingTicker falls back to "thinking…" when activeTool
            // is nil. Emitting activity here would pollute activeTool and
            // mis-classify pure model reasoning as a tool call.
            if (lastBlockType === "thinking") {
              console.log(`[ivi] Thinking...`);
            }

            // Tool use block start — emit tool event (drives dots animation)
            // Activity with details emitted later at content_block_stop when we have full input
            if (lastBlockType === "tool_use") {
              activeTool = evt.content_block.name || "tool";
              activeToolId = evt.content_block.id || null;
              activeToolInput = "";
              // Cancel TTFT timer — API is responding (with a tool call)
              if (!firstTokenAt) {
                firstTokenAt = Date.now();
                if (ttftTimer) { clearTimeout(ttftTimer); ttftTimer = null; }
              }
              emit({ type: "tool", name: activeTool, status: "start" });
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
                if (ttftTimer) { clearTimeout(ttftTimer); ttftTimer = null; }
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
                if (ttftTimer) { clearTimeout(ttftTimer); ttftTimer = null; }
              }
              if (!firstAnswerAt) {
                firstAnswerAt = Date.now();
                console.log(
                  `[ivi] TTFA: ${firstAnswerAt - turnStart}ms`,
                );
              }
              answerText += delta.text;
              // Log delta size and content for debugging streaming smoothness
              const deltaLen = delta.text.length;
              console.log(`[ivi] text_delta: ${deltaLen} chars — ${JSON.stringify(delta.text)}`);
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
              toolCalls.push({ id: activeToolId || undefined, name: activeTool, input: activeToolInput });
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
              // Match result to tool call by ID, fall back to first without output
              const matchById = block.tool_use_id
                ? toolCalls.find(tc => tc.id === block.tool_use_id)
                : null;
              const matchBySlot = matchById || toolCalls.find(tc => !tc.output);
              if (matchBySlot) {
                matchBySlot.output = output;
              } else {
                toolCalls.push({ name: "unknown", input: "", output });
              }
              console.log(`[ivi] Tool result: ${output.substring(0, 100)}`);
            }
          }
        }

        // ===== result: turn complete =====
        if (msg.type === "result") {
          // TTFT timeout retry — if this result came from an interrupt we triggered,
          // and we have retries left, send "continue" and keep waiting
          // Skip retry if the user explicitly interrupted (POST /interrupt)
          if (ttftTimedOut && !userInterrupted && ttftRetryAttempt < TTFT_TIMEOUTS.length) {
            const attempt = ttftRetryAttempt; // for logging
            ttftTimedOut = false;

            // Check if this is the last timeout — if so, error out
            if (attempt >= TTFT_TIMEOUTS.length - 1) {
              console.log(`[ivi] TTFT timeout — all retries exhausted after ${TTFT_TIMEOUTS.reduce((a, b) => a + b, 0) / 1000}s`);
              ttftRetryLog.push(`TTFT timeout — all ${TTFT_TIMEOUTS.length} attempts exhausted (${TTFT_TIMEOUTS.reduce((a, b) => a + b, 0) / 1000}s total)`);
              // Log the failed turn + retry events to DB so they're queryable
              try {
                const elapsed = Date.now() - turnStart;
                const sid = msg.session_id || cliSessionId;
                insertTurn.run(sid, 0, 0, elapsed, 0, 0, 0, 0, 0, 0, 0, 0, "ttft_exhausted", MODEL, EFFORT);
                const turnId = db.query("SELECT last_insert_rowid() as id").get() as any;
                const tid = turnId?.id;
                insertEvent.run(tid, sid, "user", content, null);
                if (screenContext) {
                  const screenForDb = cursorContext ? `Cursor on: ${cursorContext}\n${screenContext}` : screenContext;
                  insertEvent.run(tid, sid, "screen", screenForDb, null);
                }
                for (const retryMsg of ttftRetryLog) {
                  insertEvent.run(tid, sid, "retry", retryMsg, null);
                }
              } catch (e: any) {
                console.error(`[ivi] Retry exhaustion DB write failed: ${e.message}`);
              }
              emit({ type: "error", content: "Something went wrong — couldn't get a response. Please try again." });
              emit({ type: "done" });
              resolve();
              return;
            }

            console.log(`[ivi] TTFT timeout (${TTFT_TIMEOUTS[attempt] / 1000}s) — retrying (attempt ${attempt + 2}/${TTFT_TIMEOUTS.length})`);
            emit({ type: "activity", summary: "Taking longer than expected, retrying..." });

            ttftRetryLog.push(`TTFT timeout after ${TTFT_TIMEOUTS[attempt] / 1000}s (attempt ${attempt + 1}/${TTFT_TIMEOUTS.length})`);

            // Reset accumulators for the retry
            firstTokenAt = 0;
            firstAnswerAt = 0;
            emittedText = false;
            thinkingText = "";
            answerText = "";
            toolCalls = [];
            activeTool = null;
            activeToolId = null;
            activeToolInput = "";
            lastBlockType = null;
            messageCount = 0;

            // Send "continue" — the original message is already in conversation history
            cli!.stdin!.write(JSON.stringify({
              type: "user",
              message: { role: "user", content: [{ type: "text", text: "continue" }] },
              session_id: msg.session_id || cliSessionId,
              parent_tool_use_id: null,
            }) + "\n");

            // Set next timeout (capture value to avoid fragile closure over ttftRetryAttempt)
            ttftRetryAttempt++;
            const nextTimeout = TTFT_TIMEOUTS[ttftRetryAttempt];
            ttftTimer = setTimeout(() => {
              if (!firstTokenAt && cli?.stdin) {
                ttftTimedOut = true;
                console.log(`[ivi] TTFT timeout (${nextTimeout / 1000}s) — interrupting`);
                cli.stdin.write(JSON.stringify({
                  type: "control_request",
                  request_id: `timeout-${Date.now()}`,
                  request: { subtype: "interrupt" },
                }) + "\n");
              }
            }, nextTimeout);

            return; // Don't resolve — keep waiting for the retry
          }

          // Close any still-active tool
          if (activeTool) {
            emit({ type: "tool", name: activeTool, status: "done" });
            activeTool = null;
          }
          if (ttftTimer) {
            clearTimeout(ttftTimer);
            ttftTimer = null;
          }

          // Synthetic/auth/rate-limit replies arrive only in the result event
          // without preceding stream_event deltas — surface them instead of
          // silently ending with an empty response.
          const resultText =
            typeof msg.result === "string" ? msg.result.trim() : "";
          if (msg.is_error) {
            const errMsg =
              resultText ||
              (Array.isArray(msg.errors) && msg.errors.length > 0
                ? msg.errors.join("; ")
                : "Claude Code returned an error.");
            console.error(`[ivi] CLI result error: ${errMsg}`);
            emit({ type: "error", content: errMsg });
          } else if (!emittedText && !answerText && resultText) {
            answerText = resultText;
            emit({ type: "text", content: resultText });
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
              MODEL,
              EFFORT,
            );
            const turnId = db.query("SELECT last_insert_rowid() as id").get() as any;
            const tid = turnId?.id;
            const sid = msg.session_id || "";
            // User message (raw, without screen context prefix)
            insertEvent.run(tid, sid, "user", content, null);
            // Screen context captured with this message (full, pre-truncation, cursor prepended)
            if (screenContext) {
              const screenForDb = cursorContext ? `Cursor on: ${cursorContext}\n${screenContext}` : screenContext;
              insertEvent.run(tid, sid, "screen", screenForDb, null);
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
            // TTFT retry events (if any retries happened before this turn succeeded)
            for (const retryMsg of ttftRetryLog) {
              insertEvent.run(tid, sid, "retry", retryMsg, null);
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
          if (ttftTimer) clearTimeout(ttftTimer);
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

    // Start TTFT timeout — if no first token within limit, interrupt and retry
    ttftTimer = setTimeout(() => {
      if (!firstTokenAt && cli?.stdin) {
        ttftTimedOut = true;
        console.log(`[ivi] TTFT timeout (${TTFT_TIMEOUTS[0] / 1000}s) — interrupting`);
        cli.stdin.write(JSON.stringify({
          type: "control_request",
          request_id: `timeout-${Date.now()}`,
          request: { subtype: "interrupt" },
        }) + "\n");
      }
    }, TTFT_TIMEOUTS[0]);

    // Wait for turn to complete (retries happen inside the handler)
    await turnDone;
    if (ttftTimer) clearTimeout(ttftTimer);
  } catch (err: any) {
    if (ttftTimer) clearTimeout(ttftTimer);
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
  lastFullScreenContext = null;
  try { unlinkSync(`${IVI_DIR}/last-screen-context.txt`); } catch (e: any) {
    if (e.code !== "ENOENT") console.error(`[ivi] Failed to clear screen context file: ${e.message}`);
  }
  killCli();
  spawnCli();
}

// ===== HTTP Server =====

const server = Bun.serve({
  hostname: "127.0.0.1", // never expose the agent to the network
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
        cursorContext?: string;
        systemState?: string;
        systemStateFingerprint?: string;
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
            body.cursorContext || null,
            body.systemState || null,
            body.systemStateFingerprint || null,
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

    // POST /interrupt — cancel current turn via cli.js control protocol
    // Sends a control_request with subtype "interrupt" on stdin. cli.js cancels
    // the current API call (AbortController), emits a result, and is ready for
    // the next message. Same mechanism as Escape in interactive Claude Code.
    if (req.method === "POST" && url.pathname === "/interrupt") {
      if (activeHandler && cli?.stdin) {
        userInterrupted = true;
        console.log("[ivi] Interrupting via control_request (user-initiated)");
        const interruptMsg = {
          type: "control_request",
          request_id: `interrupt-${Date.now()}`,
          request: { subtype: "interrupt" },
        };
        cli.stdin.write(JSON.stringify(interruptMsg) + "\n");
        // cli.js will cancel and emit a real result — the handler processes it
        // naturally. No fake results, no stale event tracking needed.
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
console.log(`[ivi] Sidecar running on http://127.0.0.1:${PORT}`);
