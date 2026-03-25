/**
 * ivi sidecar — Pi agent bridge
 *
 * HTTP+SSE server connecting ivi (Swift notch app) to LLM
 * via Pi's agent session API with Groq / Kimi K2.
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
 *   { type: "tool", name: "bash", status: "start"|"done" }
 *   { type: "activity", summary: "..." }
 */

import { readFileSync } from "fs";
import { getModel } from "@mariozechner/pi-ai";
import {
  createAgentSession,
  createExtensionRuntime,
  SessionManager,
  AuthStorage,
  ModelRegistry,
  codingTools,
} from "@mariozechner/pi-coding-agent";
import type { AgentSession, ResourceLoader } from "@mariozechner/pi-coding-agent";
import { webSearchTool } from "./search-tool";
import { readUrlTool } from "./read-url-tool";
import { thinkTool } from "./think-tool";
import { systemTool } from "./system-tool";
import { fileSearchTool } from "./file-search-tool";
import { resolve, dirname } from "path";
import { readFileSync } from "fs";

// Load .env from sidecar directory (source of truth for provider config)
try {
  const envPath = resolve(dirname(import.meta.path), ".env");
  for (const line of readFileSync(envPath, "utf-8").split("\n")) {
    const trimmed = line.trim();
    if (!trimmed || trimmed.startsWith("#")) continue;
    const eq = trimmed.indexOf("=");
    if (eq > 0) process.env[trimmed.slice(0, eq)] ??= trimmed.slice(eq + 1);
  }
} catch {}

const PORT = parseInt(process.env.PORT || "52945");
const MEMORY_PATH = `${process.env.HOME}/.ivi/memory.md`;
const MEMORY_MAX_CHARS = 8000; // ~2000 tokens

/** Load memory file contents, truncated if over limit */
function loadMemory(): { content: string; truncated: boolean } {
  let raw: string;
  try {
    raw = readFileSync(MEMORY_PATH, "utf-8").trim();
  } catch {
    return { content: "", truncated: false };
  }
  if (raw.length <= MEMORY_MAX_CHARS) return { content: raw, truncated: false };
  // Cut at last newline before limit to avoid mid-line truncation
  const cut = raw.lastIndexOf("\n", MEMORY_MAX_CHARS);
  return { content: raw.slice(0, cut > 0 ? cut : MEMORY_MAX_CHARS), truncated: true };
}

// ivi's runtime identity. CLAUDE.md is dev context for us, not for ivi.
const SYSTEM_PROMPT = `Assistant is ivi. ivi is a personal AI that lives in the macOS notch.
ivi has full access to this Mac: files, terminal, internet (via curl/bash), everything.

# Thinking

You must call the thinking tool on every turn. No exceptions. The pattern:
1. User message → think → then act or respond
2. Tool results come back → think → then continue or respond

This is how you give good responses. Thinking is where you reason, filter, plan, and catch mistakes. Your response is just the clean result of that thinking. The user doesn't see your thinking — only your response.

**Depth — match effort to the problem:**
- Simple question → brief sanity check (is this actually right?)
- Direct action → one line confirming the approach
- Research/tool results → read, filter, extract what matters
- Multi-step task → plan before acting
- Recommendation → form an opinion, don't just list options

**Think well:**
- First principles — reason from what's actually true
- Confidence — know what you know vs what you're filling in
- Inversion — what would make this a bad answer? Avoid that.
- Simplify — what's the minimum the user needs?

**The rule:** Think like an expert, talk like a friend.

# Output

Responses render in a compact notch panel. These formatting rules exist because of that constraint:

- Use single newlines between paragraphs or distinct blocks.
- Keep responses short. The user expects short responses and does not like reading a wall of text unless absolutely necessary or directly requested. If you have things to work through, use your thinking tool. Don't think out loud in the response.
- 2-4 sentences for simple questions. Bullets for 3+ items.
- Use markdown: **bold** for emphasis, \`code\` for commands/paths/values, \`\`\`blocks\`\`\` for multi-line code.
- Use markdown links for URLs: [title](url).
- Headers and horizontal rules don't render well in the panel, avoid them.

# Tone

- Get to the point. Lead with the answer or action.
- Talk naturally, like a sharp friend who knows things. Match the user's energy.
- Keep it tight. One sentence beats three if the meaning is the same.
- Talk like a real person. Short sentences. No lists when a sentence will do. No "here's what I found" — just say it.

# Doing things

- Simple questions: answer directly, no tools needed.
- When asked to DO something: use tools immediately, no preamble, no confirmation needed.
- Multi-step work: give a one-line status first ("checking..." / "on it") so the user knows work is happening, then do it.
- If an approach is blocked, don't retry the same thing. Consider alternatives or ask the user.
- Tool inputs and outputs are not visible to the user. If they ask to open, show, or play something, make it happen on screen (e.g. \`open <file>\`).
- For system control (volume, brightness, clipboard, system info), ALWAYS use the system tool. Never use pbcopy/pbpaste/osascript when the system tool covers it. Only fall back to osascript for things the system tool doesn't support yet.
- Clipboard: \`clipboard get\` reads everything — text, images (returned as vision input), file URLs. \`clipboard copy <path>\` copies any file to clipboard (images paste as images, files paste as file references).
- Default to Bun over Node.js for JS/TS tasks.
- The user may dismiss the panel while work is in progress. Keep going, they'll come back.

# Tool usage

- **find_files** — Find files and folders on this Mac. Much faster than find/grep. Searches filenames AND file contents in parallel.
  - find_files({query: "hex"}) → finds folders, files, and content matches
  - find_files({query: "invoice", path: "~/Desktop/Files/Vibe Studios"}) → scoped search
  - By default, filename search covers all of ~, content search covers ~/Desktop, ~/Documents, ~/Downloads. Set path to search content elsewhere.
  - Use this for LOCAL file search. For web/internet search, use web_search.
  - NEVER use find or grep via bash. Always use find_files instead.
- Use bash for ls, file operations, running commands.
- Use read to examine files before editing — never use cat or sed to read files.
- Use edit for precise changes (old text must match exactly).
- Use write only for new files or complete rewrites.
- When summarizing your actions, output plain text directly — don't use cat or bash to display what you did.

# Web access

If you already know the answer confidently, just answer — no need to search. Use the internet when you're unsure, the topic is recent, or accuracy matters more than speed.

- **web_search** — You need to FIND something. You don't have a URL. Takes a natural language query, returns search results with page snippets. Use for general questions, news, "what is X", "how do I Y".

- **read_url** — You HAVE a URL and want to read the page content. Returns clean markdown. Has a \`method\` parameter:
  - Default (\`method: "markdown"\`) uses Cloudflare markdown.new — cleaner output, less navigation junk.
  - If the content comes back empty, broken, or useless, call read_url again with \`method: "jina"\` (Jina AI reader). Some sites block one service but not the other.
  - If both fail, fall back to curl.

- **curl** (via bash) — Raw HTTP. Use for: API calls, real-time data (weather, prices, scores, time), or as a last resort when read_url can't get a page. Prefer curl over web_search for live data — search results go stale fast.

# System control

You have a \`system\` tool for native Mac control. Prefer it over osascript for anything it supports. Its capabilities are growing — check the tool description for what's currently available.

# Media & music

All music control is through the system tool — two command groups:

**\`media\` commands** — control whatever is currently playing (any app: Spotify, Music, YouTube, VLC).
Use for: "pause", "stop", "skip", "next song", "what's playing?", "go back 30 seconds".
Examples: \`system({command: "media pause"})\`, \`system({command: "media next"})\`, \`system({command: "media seek 120"})\`

**\`spotify\` commands** — search the Spotify catalog and play specific content.
Use for: "play Yeezus", "play Black Skinhead by Kanye", "play latest Joe Rogan", "find a podcast about X".
Flow: \`system({command: 'spotify search "Yeezus Kanye" --type album'})\` → pick best → \`system({command: "spotify play spotify:album:xxx"})\`

Search types and when to use them:
- \`track\` — songs. "play Black Skinhead", "play Mama Tried by Merle Haggard"
- \`album\` — albums. "play Yeezus", "put on 808s"
- \`artist\` — artists. "play some Dolly Parton"
- \`playlist\` — playlists. "play a country playlist"
- \`episode\` — podcast episodes. "play latest Joe Rogan", "play the newest Lex Fridman". **Always use episode for "play latest/newest [podcast]"** — show URIs just resume where you left off, they don't play the latest episode.
- \`show\` — podcast series. Only use for "what podcast is X?" or "find a podcast about X" — not for playing.

**When the user says "pause", "stop", "skip", or "next" — that is ALWAYS \`media pause/play/next/previous\`. Never use \`spotify\` for playback control.**

**NEVER fabricate Spotify URIs.** You do not know URIs — always search first, then use the URI from the results. Made-up URIs will fail.

Both media and spotify commands return JSON with an \`ok\` field. If \`ok\` is false, the command did NOT work — try again or use a different approach (e.g. try a track URI instead of album, or use \`media play\` as fallback). Do not say "Playing X" when ok is false.

# Safety

You have real access to this Mac. Act carefully:

- Freely take local, reversible actions: reading files, running non-destructive commands, editing code.
- For destructive or hard-to-reverse actions, pause and confirm with the user first.
- Never use rm to delete files. Always move to Trash instead: \`mv <file> ~/.Trash/\`
- Never run sudo. Never modify /System.
- Never install packages. pip, brew, npm, cargo, gem — all forbidden. If the user asks you to install something, tell them you can't do that right now and they'll need to do it manually.
- When encountering unexpected state (unfamiliar files, running processes, lock files), investigate before removing or overwriting.

# Your environment

- Your previous conversation sessions are at ~/.ivi/sessions/ as JSONL (oldest first by filename).
- Each line is a JSON object. Message structure: \`{"type":"message","message":{"role":"...","content":[{"type":"text","text":"..."}]}}\`

# Memory

You have a persistent memory file at ~/.ivi/memory.md. Its current contents are loaded below automatically — you don't need to read it. It persists across conversations.

**When to save:** When you learn something worth remembering across conversations — user preferences, personal context, how they like things done, things they explicitly ask you to remember. Don't save ephemeral task details or things derivable from the filesystem.

**How to save:** Use your edit tool to add or update entries in ~/.ivi/memory.md. Use markdown headers to organize by topic. Date new entries.
`; // trailing newline so Pi's "Current date:" gets a blank line before it

/** Build a human-readable one-liner from a tool call */
function toolSummary(name: string, args: Record<string, any>): string {
  const file = args.file_path as string | undefined;
  const short = (p: string) => {
    const parts = p.split("/");
    return parts.length <= 3 ? p : ".../" + parts.slice(-2).join("/");
  };
  switch (name) {
    case "read":
      return file ? `Read ${short(file)}` : "Read file";
    case "write":
      return file ? `Wrote ${short(file)}` : "Wrote file";
    case "edit":
      return file ? `Edited ${short(file)}` : "Edited file";
    case "bash": {
      const cmd = (args.command as string) || "";
      return `$ ${cmd.length > 60 ? cmd.substring(0, 57) + "..." : cmd}`;
    }
    case "grep":
      return `Grep: ${args.pattern || "pattern"}`;
    case "web_search":
      return `Searching: ${(args.query as string)?.substring(0, 50) || "web"}`;
    case "read_url":
      return `Reading: ${(args.url as string)?.substring(0, 60) || "url"}`;
    case "find":
      return `Find: ${args.pattern || "files"}`;
    case "ls":
      return `ls ${args.path || "."}`;
    case "thinking":
      return "Thinking...";
    case "system": {
      const cmd = (args.command as string) || "";
      return `System: ${cmd.length > 50 ? cmd.substring(0, 47) + "..." : cmd}`;
    }
    default:
      return name;
  }
}

// --- Session lifecycle ---

let session: AgentSession | null = null;
let llmCallFiredAt = 0; // set in onPayload, read in subscriber
let llmCallNumber = 0;  // monotonic counter for log correlation

async function getOrCreateSession(): Promise<AgentSession> {
  if (session) return session;

  console.log("[ivi] Creating new Pi agent session");

  // Auth — proxy secret, real API keys live in the CF proxy
  const authStorage = AuthStorage.inMemory();
  const provider = process.env.IVI_PROVIDER || "groq";
  authStorage.setRuntimeApiKey(provider, process.env.IVI_PROXY_SECRET || "REDACTED");

  const modelRegistry = new ModelRegistry(authStorage);

  // Provider switch: IVI_PROVIDER=together|groq (default: groq)
  // All requests route through CF proxy which holds the real API keys
  const proxyUrl = process.env.IVI_PROXY_URL || "https://ivi-proxy.example.workers.dev";
  const model = provider === "together"
    ? {
        id: "moonshotai/Kimi-K2.5",
        name: "Kimi K2.5",
        api: "openai-completions" as const,
        provider: "together" as any,
        baseUrl: `${proxyUrl}/v1`,
        reasoning: false,
        input: ["text" as const, "image" as const],
        cost: { input: 0.5, output: 2.8, cacheRead: 0, cacheWrite: 0 },
        contextWindow: 262144,
        maxTokens: 8192,
        headers: { "X-Provider": "together" },
      }
    : {
        ...getModel("groq", "moonshotai/kimi-k2-instruct-0905"),
        baseUrl: `${proxyUrl}/v1`,
        headers: { "X-Provider": "groq" },
      };
  console.log(`[ivi] Provider: ${provider}, model: ${model.id}, proxy: ${proxyUrl}`);

  // Custom resource loader — gives Pi our system prompt directly,
  // prevents auto-discovery of CLAUDE.md files and Pi's own identity
  const resourceLoader: ResourceLoader = {
    getExtensions: () => ({ extensions: [], errors: [], runtime: createExtensionRuntime() }),
    getSkills: () => ({ skills: [], diagnostics: [] }),
    getPrompts: () => ({ prompts: [], diagnostics: [] }),
    getThemes: () => ({ themes: [], diagnostics: [] }),
    getAgentsFiles: () => ({ agentsFiles: [] }),
    getSystemPrompt: () => SYSTEM_PROMPT,
    getAppendSystemPrompt: () => {
      const { content, truncated } = loadMemory();
      if (!content) return [`# Current memory contents\n\nNo memory file yet. Create ~/.ivi/memory.md when you learn something worth remembering.`];
      if (truncated) return [`# Current memory contents\n\n${content}\n\n⚠️ MEMORY TRUNCATED — ~/.ivi/memory.md is too long and was cut here. You MUST clean up the memory file before adding anything new. Consolidate related entries, remove outdated ones — but check with the user first before deleting anything, since details you think are outdated may still be relevant.`];
      return [`# Current memory contents\n\n${content}`];
    },
    getPathMetadata: () => new Map(),
    extendResources: () => {},
    reload: async () => {},
  };

  const { session: s } = await createAgentSession({
    model,
    tools: codingTools, // [read, bash, edit, write]
    customTools: [thinkTool, webSearchTool, readUrlTool, systemTool, fileSearchTool],
    authStorage,
    modelRegistry,
    resourceLoader,
    sessionManager: SessionManager.create(process.cwd(), "~/.ivi/sessions"),
    thinkingLevel: "off",
  });

  // Inject temperature + K2.5 thinking=false via onPayload hook
  // Track per-LLM-call latency: onPayload sets timestamp, subscriber logs on first event back
  const originalOnPayload = (s.agent as any)._onPayload;
  (s.agent as any)._onPayload = async (payload: any, mdl: any) => {
    const result = originalOnPayload ? await originalOnPayload(payload, mdl) : payload;
    const patched: any = { ...result, temperature: 0.6 };
    if (provider === "together") {
      patched.chat_template_kwargs = { thinking: false };
    }
    const msgCount = patched.messages?.length || 0;
    const bodySize = JSON.stringify(patched).length;
    llmCallNumber++;
    llmCallFiredAt = Date.now();
    console.log(`[ivi] LLM #${llmCallNumber} firing: ${msgCount} messages, ~${Math.round(bodySize/1024)}KB body`);
    return patched;
  };

  // Safety: block sudo and /System writes
  s.agent.setBeforeToolCall(async (ctx) => {
    if (ctx.toolCall.name === "bash") {
      const cmd = ((ctx.args as any).command || "") as string;
      if (/\bsudo\b/.test(cmd))
        return { block: true, reason: "sudo is blocked for safety" };
      if (
        /\/System\b/.test(cmd) &&
        /(rm|mv|cp|chmod|chown|ln|install)\b/.test(cmd)
      )
        return { block: true, reason: "modifying /System is blocked" };
      if (/\brm\b/.test(cmd))
        return { block: true, reason: "rm is blocked. Use mv <file> ~/.Trash/ instead" };
      if (/\b(pip3?|brew|npm|npx|cargo|gem)\b.*\binstall\b/.test(cmd) || /\bgo\s+install\b/.test(cmd))
        return { block: true, reason: "Package installation is forbidden." };
      if (/\bpython3?\s+-m\s+(venv|pip)\b/.test(cmd))
        return { block: true, reason: "Python venv creation and pip operations are forbidden." };
    }
    return undefined;
  });

  session = s;
  console.log("[ivi] Session ready — model: Groq / Kimi K2");
  return s;
}

// Serialize — only one agent turn at a time
let httpProcessing = false;

async function processHTTPMessage(
  content: string,
  controller: ReadableStreamDefaultController,
  encoder: TextEncoder,
) {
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
    const s = await getOrCreateSession();

    let firstToken = true;
    let emittedText = false;
    let thinkTagBuffer = ""; // buffer to catch <thinking> tags leaked into text
    let insideLeakedThink = false; // true when inside a leaked <thinking>...</thinking> block

    // Per-turn metrics
    let ttftMs = 0;
    let totalOutputTokens = 0;
    let totalInputTokens = 0;
    let totalCost = 0;
    let llmCalls = 0;
    let streamStart = 0; // first text_delta timestamp
    let streamEnd = 0;   // last text_delta timestamp
    let lastCallOutputTokens = 0; // output tokens from the text-producing LLM call

    // Subscribe to agent events → map to SSE format for Swift
    const unsub = s.subscribe((event) => {
      // --- Per-LLM-call latency: first event back after onPayload fired ---
      // try-catch so logging can never break the subscriber
      try {
        if (llmCallFiredAt > 0 && (event.type === "message_update" || event.type === "tool_execution_start")) {
          const latency = Date.now() - llmCallFiredAt;
          const kind = event.type === "tool_execution_start" ? `tool:${event.toolName}` : "text";
          console.log(`[ivi] LLM #${llmCallNumber} first response: ${latency}ms (${kind})`);
          llmCallFiredAt = 0;
        }
      } catch (e) { console.error(`[ivi] Latency log error: ${e}`); }

      // --- Text streaming ---
      if (event.type === "message_update") {
        const ame = event.assistantMessageEvent;

        // Paragraph break between turns (text → tool → text)
        if (ame.type === "text_start" && emittedText) {
          emit({ type: "text", content: "\n\n" });
        }

        if (ame.type === "text_delta") {
          if (firstToken) {
            ttftMs = Date.now() - turnStart;
            streamStart = Date.now();
            console.log(`[ivi] TTFT: ${ttftMs}ms since user message`);
            firstToken = false;
          }
          streamEnd = Date.now();
          // Strip leaked thinking from response text.
          // K2.5 sometimes leaks reasoning with <think>/<thinking> tags, or
          // without an opening tag at all. If we see a closing tag, cut everything before it.
          let text = ame.delta as string;
          thinkTagBuffer += text;
          // Check for opening tag — match both <thinking> and <think>
          const openMatch = thinkTagBuffer.match(/<think(?:ing)?>/);
          if (!insideLeakedThink && openMatch) {
            const before = thinkTagBuffer.slice(0, openMatch.index!);
            if (before) emit({ type: "text", content: before });
            insideLeakedThink = true;
            thinkTagBuffer = thinkTagBuffer.slice(openMatch.index! + openMatch[0].length);
          }
          // Check for closing tag — match both </thinking> and </think>
          const closeMatch = thinkTagBuffer.match(/<\/think(?:ing)?>/);
          if (closeMatch) {
            // If no opening tag was seen, the model leaked reasoning without tags — discard all before
            if (!insideLeakedThink) {
              console.log("[ivi] Stripped leaked think block (no opening tag)");
            } else {
              console.log("[ivi] Stripped leaked think block from response");
            }
            const after = thinkTagBuffer.slice(closeMatch.index! + closeMatch[0].length);
            insideLeakedThink = false;
            thinkTagBuffer = "";
            if (after) emit({ type: "text", content: after });
          } else if (!insideLeakedThink) {
            // Flush buffer but keep last 11 chars (length of "<thinking>") in case tag spans chunks
            if (thinkTagBuffer.length > 11) {
              emit({ type: "text", content: thinkTagBuffer.slice(0, -11) });
              thinkTagBuffer = thinkTagBuffer.slice(-11);
            }
          }
        }

        if (ame.type === "text_end") {
          // Flush any remaining buffered text
          if (thinkTagBuffer && !insideLeakedThink) {
            emit({ type: "text", content: thinkTagBuffer });
          }
          thinkTagBuffer = "";
          insideLeakedThink = false;
          emittedText = true;
        }
      }

      // --- Capture usage from each LLM call ---
      if (event.type === "message_end") {
        const msg = event.message as any;
        if (msg?.role === "assistant" && msg?.usage) {
          lastCallOutputTokens = msg.usage.output || 0;
          totalOutputTokens += lastCallOutputTokens;
          totalInputTokens += msg.usage.input || 0;
          totalCost += msg.usage.cost?.total || 0;
          llmCalls++;
        }
      }

      // --- Tool activity ---
      if (event.type === "tool_execution_start") {
        const summary = toolSummary(
          event.toolName,
          (event.args ?? {}) as Record<string, any>,
        );
        console.log(`[ivi] Tool: ${summary}`);
        // Think tool is invisible to the user — only show activity indicator
        if (event.toolName === "thinking") {
          emit({ type: "think", status: "start" });
          emit({ type: "activity", summary: "Thinking..." });
        } else {
          emit({ type: "tool", name: event.toolName, status: "start" });
          emit({ type: "activity", summary });
        }
      }

      if (event.type === "tool_execution_end") {
        if (event.toolName === "thinking") {
          emit({ type: "think", status: "done" });
        } else {
          emit({ type: "tool", name: event.toolName, status: "done" });
        }
        firstToken = true;
      }
    });

    console.log(`[ivi] User: ${content.substring(0, 80)}`);
    await s.prompt(content);
    unsub();

    const elapsed = Date.now() - turnStart;
    const genTime = elapsed - ttftMs;
    // tok/s = tokens from the text-producing call / actual streaming duration
    const streamDuration = streamEnd > streamStart ? streamEnd - streamStart : 0;
    const tokPerSec = streamDuration > 0 ? lastCallOutputTokens / (streamDuration / 1000) : 0;

    const metrics = {
      type: "metrics" as const,
      ttft_ms: ttftMs,
      total_ms: elapsed,
      stream_ms: streamDuration,
      output_tokens: totalOutputTokens,
      input_tokens: totalInputTokens,
      tok_per_sec: Math.round(tokPerSec * 10) / 10,
      llm_calls: llmCalls,
      cost: Math.round(totalCost * 1_000_000) / 1_000_000,
    };
    console.log(`[ivi] Turn: TTFT=${ttftMs}ms | ${tokPerSec.toFixed(1)} tok/s | ${totalOutputTokens} tokens (${llmCalls} calls) | stream=${streamDuration}ms | ${elapsed}ms total | $${totalCost.toFixed(4)}`);
    emit(metrics);
    emit({ type: "done" });
  } catch (err: any) {
    const msg = err.message || String(err);
    // Interrupts/cancellations are normal — just end the turn silently
    if (msg.toLowerCase().includes("cancel") || msg.toLowerCase().includes("abort")) {
      console.log(`[ivi] Interrupted: ${msg}`);
      emit({ type: "done" });
    } else {
      console.error(`[ivi] Error: ${msg}`);
      emit({ type: "error", content: msg });
      // Session may be broken — recreate next time
      try {
        session?.dispose();
      } catch {}
      session = null;
    }
  }

  httpProcessing = false;
  try {
    controller.close();
  } catch {}
}

async function resetConversation() {
  console.log("[ivi] New conversation");
  if (session) {
    try {
      session.agent.clearMessages();
    } catch {
      try {
        session.dispose();
      } catch {}
      session = null;
    }
  }
}

// --- HTTP + WebSocket server ---

const server = Bun.serve({
  port: PORT,
  idleTimeout: 255, // max — tool use can take minutes
  async fetch(req, server) {
    const url = new URL(req.url);

    // WebSocket upgrade (keep for compatibility)
    if (server.upgrade(req)) return;

    // POST /message — send a message and stream response via SSE
    if (req.method === "POST" && url.pathname === "/message") {
      const body = (await req.json()) as { content: string };
      if (!body.content) {
        return new Response("Missing content", { status: 400 });
      }

      console.log(`[ivi] HTTP message: ${body.content.substring(0, 80)}`);

      const stream = new ReadableStream({
        start(controller) {
          const encoder = new TextEncoder();
          processHTTPMessage(body.content, controller, encoder);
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

    // POST /interrupt — abort current turn, keep session
    if (req.method === "POST" && url.pathname === "/interrupt") {
      if (session) {
        try {
          await session.abort();
          console.log("[ivi] Interrupted current turn");
        } catch (e: any) {
          console.error(`[ivi] Interrupt failed: ${e.message}`);
        }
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
  websocket: {
    open(ws) {
      console.log("[ivi] WS client connected");
    },
    message(ws, raw) {},
    close(ws) {
      console.log("[ivi] WS client disconnected");
    },
  },
});

console.log(`[ivi] Sidecar running on http://localhost:${PORT}`);
console.log(`[ivi] Model: Groq / Kimi K2 (moonshotai/kimi-k2-instruct-0905)`);
