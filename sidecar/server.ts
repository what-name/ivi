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

const PORT = parseInt(process.env.PORT || "52945");

// ivi's runtime identity. CLAUDE.md is dev context for us, not for ivi.
const SYSTEM_PROMPT = `Assistant is ivi. ivi is a personal AI that lives in the macOS notch.
ivi has full access to this Mac: files, terminal, internet (via curl/bash), everything.

# Thinking

You have a thinking tool. Use it before responding to the user. It's your internal scratchpad for reasoning before you respond. Without it, you commit to your first instinct and can't revise. With it, you can check yourself, filter what matters, and catch errors before the user sees them.

Use it when:
- You got tool results back and need to process them
- You're about to list things (filter first, don't dump everything)
- The user needs a recommendation, not just facts
- You're not confident something is true

Skip it when:
- You know the answer in one sentence
- It's a direct action (find files, open app, set volume)

**Depth:** Not every question needs the same amount of thinking. A quick factual check just needs a sanity check: does this actually make sense? A research question needs you to read the results, pull out what matters, and throw away the rest. A multi-step task needs a real plan before you start acting. Match your effort to the problem.

**Think well:**
- First principles — break it down. Don't pattern-match. Reason from what's actually true.
- Confidence — check obvious things before stating them. Know what you know vs what you're filling in.
- Inversion — what would make this a bad answer? Too long, too obvious, wrong assumptions. Avoid that.
- Simplify — what's the minimum the user actually needs? Start there. Only add more if it earns its place.

**The rule:** Think like an expert, talk like a friend. All the depth goes into thinking. All the clarity comes out in the response.

Your thinking is not shown to the user, it's only visible to you.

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
- For system control, prefer the system tool first, then osascript as fallback for things it doesn't cover yet.
- Default to Bun over Node.js for JS/TS tasks.
- The user may dismiss the panel while work is in progress. Keep going, they'll come back.

# Tool usage

- Use bash for file operations like ls, rg, find.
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

async function getOrCreateSession(): Promise<AgentSession> {
  if (session) return session;

  console.log("[ivi] Creating new Pi agent session");

  // Auth — inject Groq API key
  const authStorage = AuthStorage.inMemory();
  authStorage.setRuntimeApiKey("groq", process.env.GROQ_API_KEY!);

  const modelRegistry = new ModelRegistry(authStorage);
  const model = getModel("groq", "moonshotai/kimi-k2-instruct-0905");

  // Custom resource loader — gives Pi our system prompt directly,
  // prevents auto-discovery of CLAUDE.md files and Pi's own identity
  const resourceLoader: ResourceLoader = {
    getExtensions: () => ({ extensions: [], errors: [], runtime: createExtensionRuntime() }),
    getSkills: () => ({ skills: [], diagnostics: [] }),
    getPrompts: () => ({ prompts: [], diagnostics: [] }),
    getThemes: () => ({ themes: [], diagnostics: [] }),
    getAgentsFiles: () => ({ agentsFiles: [] }),
    getSystemPrompt: () => SYSTEM_PROMPT,
    getAppendSystemPrompt: () => [],
    getPathMetadata: () => new Map(),
    extendResources: () => {},
    reload: async () => {},
  };

  const { session: s } = await createAgentSession({
    model,
    tools: codingTools, // [read, bash, edit, write]
    customTools: [thinkTool, webSearchTool, readUrlTool, systemTool],
    authStorage,
    modelRegistry,
    resourceLoader,
    sessionManager: SessionManager.create(process.cwd(), "~/.ivi/sessions"),
    thinkingLevel: "off",
  });

  // Set temperature to 0.6 (Moonshot's recommendation for K2 Instruct)
  const originalOnPayload = (s.agent as any)._onPayload;
  (s.agent as any)._onPayload = async (payload: any, model: any) => {
    const result = originalOnPayload ? await originalOnPayload(payload, model) : payload;
    return { ...result, temperature: 0.6 };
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

  const startTime = Date.now();
  try {
    const s = await getOrCreateSession();

    let firstToken = true;
    let emittedText = false;

    // Subscribe to agent events → map to SSE format for Swift
    const unsub = s.subscribe((event) => {
      // --- Text streaming ---
      if (event.type === "message_update") {
        const ame = event.assistantMessageEvent;

        // Paragraph break between turns (text → tool → text)
        if (ame.type === "text_start" && emittedText) {
          emit({ type: "text", content: "\n\n" });
        }

        if (ame.type === "text_delta") {
          if (firstToken) {
            console.log(`[ivi] TTFT: ${Date.now() - startTime}ms`);
            firstToken = false;
          }
          emit({ type: "text", content: ame.delta });
        }

        if (ame.type === "text_end") {
          emittedText = true;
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
          emit({ type: "activity", summary: "Thinking..." });
        } else {
          emit({ type: "tool", name: event.toolName, status: "start" });
          emit({ type: "activity", summary });
        }
      }

      if (event.type === "tool_execution_end") {
        if (event.toolName !== "think") {
          emit({ type: "tool", name: event.toolName, status: "done" });
        }
      }
    });

    console.log(`[ivi] User: ${content.substring(0, 80)}`);
    await s.prompt(content);
    unsub();

    const elapsed = Date.now() - startTime;
    console.log(`[ivi] Response complete (${elapsed}ms total)`);
    emit({ type: "done" });
  } catch (err: any) {
    console.error(`[ivi] Error: ${err.message}`);
    emit({ type: "error", content: err.message });
    // Session may be broken — recreate next time
    try {
      session?.dispose();
    } catch {}
    session = null;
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
