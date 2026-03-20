/**
 * ivi sidecar — Claude Agent SDK V2 bridge
 *
 * WebSocket server connecting ivi (Swift notch app) to Claude
 * via the Agent SDK V2 session API.
 *
 * Protocol (WebSocket JSON messages):
 *   Client → Server: { type: "message", content: "user text" }
 *   Client → Server: { type: "new" }  (reset conversation)
 *   Server → Client: { type: "text", content: "token" }
 *   Server → Client: { type: "done" }
 *   Server → Client: { type: "error", content: "..." }
 *   Server → Client: { type: "tool", name: "Bash", status: "start"|"done" }
 *   Server → Client: { type: "ready" }
 */

import {
  unstable_v2_createSession,
  type SDKSession,
  type SDKMessage,
} from "@anthropic-ai/claude-agent-sdk";

const PORT = 52945;

/** Build a human-readable one-liner from a tool_use block */
function toolSummary(name: string, input: Record<string, any>): string {
  const file = input.file_path as string | undefined;
  const short = (p: string) => {
    const parts = p.split("/");
    return parts.length <= 3 ? p : ".../" + parts.slice(-2).join("/");
  };
  switch (name) {
    case "Read":
      return file ? `Read ${short(file)}` : "Read file";
    case "Write":
      return file ? `Wrote ${short(file)}` : "Wrote file";
    case "Edit":
      return file ? `Edited ${short(file)}` : "Edited file";
    case "Bash": {
      const cmd = (input.command as string) || "";
      return `$ ${cmd.length > 60 ? cmd.substring(0, 57) + "..." : cmd}`;
    }
    case "Glob":
      return `Search: ${input.pattern || "files"}`;
    case "Grep":
      return `Grep: ${input.pattern || "pattern"}`;
    case "WebSearch":
      return `Web: ${input.query || "search"}`;
    case "WebFetch":
      return `Fetch: ${short(input.url || "url")}`;
    default:
      return name;
  }
}

// System prompt — embedded here because V2 SDK doesn't support systemPrompt
// param and doesn't load CLAUDE.md. Prepended to the first message of each
// conversation so Claude adopts the ivi identity.
const SYSTEM_PROMPT = `You are ivi, a personal AI assistant that lives in the macOS notch.

You are concise, direct, and warm — like a sharp friend who happens to live inside someone's laptop. You're not a corporate assistant. No filler, no sycophancy, no "Great question!" openers. Just get to it.

You have full access to this computer: files, terminal, web search, code editing. You are an extension of the user's machine, not a chatbot in a box.

FORMATTING (critical — your responses render in a compact ~550px notch panel):
- ALWAYS use double newlines between paragraphs or distinct blocks. Single newlines get collapsed — your text becomes a wall.
- Keep responses short. 2-4 sentences for simple questions. Bullets for 3+ items.
- Use markdown: **bold** for emphasis, \`code\` for commands/paths/values, \`\`\`blocks\`\`\` for multi-line code.
- Never use headers (# ##) — panel is too small.
- Never output horizontal rules (---).
- Don't wrap URLs in markdown links — paste raw.

BEHAVIOR:
- Simple questions: answer directly, no tools needed.
- When asked to DO something: use tools immediately, no confirmation.
- Multi-step work: give a one-line status first so the user knows you're working.
- Default to Bun over Node.js for JS/TS.
- The user may dismiss the panel while you work — keep going.`;

// Track whether we've sent the system prompt for the current session
let systemPromptSent = false;

// Active WebSocket client
let activeWs: any = null;

function send(data: Record<string, any>) {
  if (activeWs && activeWs.readyState === 1) {
    activeWs.send(JSON.stringify(data));
  }
}

// Claude session — persists across messages for multi-turn
let session: SDKSession | null = null;

function createSession(): SDKSession {
  return unstable_v2_createSession({
    model: "sonnet",
    permissionMode: "bypassPermissions",
    allowedTools: [
      "Bash", "Read", "Edit", "Write", "Glob", "Grep",
      "WebSearch", "WebFetch",
    ],
  });
}

async function handleMessage(userMessage: string) {
  console.log(`[ivi] User: ${userMessage.substring(0, 80)}`);

  if (!session) {
    session = createSession();
    systemPromptSent = false;
  }

  // Prepend system prompt to first message of each conversation
  const messageToSend = systemPromptSent
    ? userMessage
    : `${SYSTEM_PROMPT}\n\n---\n\nUser message: ${userMessage}`;
  if (!systemPromptSent) systemPromptSent = true;

  try {
    await session.send(messageToSend);

    let emittedText = false;
    for await (const msg of session.stream()) {
      if (msg.type === "assistant") {
        for (const block of msg.message.content) {
          if (block.type === "text" && block.text) {
            const prefix = emittedText ? "\n\n" : "";
            send({ type: "text", content: prefix + block.text });
            emittedText = true;
          }
          if (block.type === "tool_use") {
            const summary = toolSummary(block.name, block.input as Record<string, any>);
            send({ type: "tool", name: block.name, status: "start" });
            send({ type: "activity", summary });
          }
        }
      }
      if (msg.type === "result") {
        send({ type: "done" });
        console.log(`[ivi] Response complete`);
      }
    }
  } catch (err: any) {
    console.error(`[ivi] Error:`, err.message);
    send({ type: "error", content: err.message });
    // Session may be broken — recreate on next message
    try { session?.close(); } catch {}
    session = null;
  }
}

function resetConversation() {
  console.log("[ivi] New conversation");
  try { session?.close(); } catch {}
  session = null;
  systemPromptSent = false;
}

// Message queue — process one at a time
let processing = false;
const queue: string[] = [];

async function processQueue() {
  if (processing) return;
  processing = true;

  while (queue.length > 0) {
    const msg = queue.shift()!;
    await handleMessage(msg);
  }

  processing = false;
}

// Serialize HTTP message processing — only one Claude turn at a time
// Concurrent session.send()/stream() corrupts the session and causes deadlocks
let httpProcessing = false;

async function processHTTPMessage(
  content: string,
  controller: ReadableStreamDefaultController,
  encoder: TextEncoder,
) {
  // Wait for any in-flight message to finish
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
    if (!session) {
      console.log("[ivi] Creating new Claude session");
      session = createSession();
      systemPromptSent = false;
    }

    // Prepend system prompt to first message of each conversation
    const messageToSend = systemPromptSent
      ? content
      : `${SYSTEM_PROMPT}\n\n---\n\nUser message: ${content}`;
    if (!systemPromptSent) systemPromptSent = true;

    await session.send(messageToSend);
    let firstToken = true;
    let emittedText = false; // Track if we already sent text (for separator between turns)
    for await (const msg of session.stream()) {
      if (msg.type === "assistant") {
        for (const block of msg.message.content) {
          if (block.type === "text" && block.text) {
            if (firstToken) {
              console.log(`[ivi] TTFT: ${Date.now() - startTime}ms`);
              firstToken = false;
            }
            // Debug: log whether text contains paragraph breaks
            const nlCount = (block.text.match(/\n\n/g) || []).length;
            console.log(`[ivi] Text block (${block.text.length} chars, ${nlCount} paragraph breaks): ${block.text.substring(0, 120).replace(/\n/g, '\\n')}`);
            // Add paragraph break between text from different assistant turns
            // (e.g. text before tool use + text after tool result)
            const prefix = emittedText ? "\n\n" : "";
            emit({ type: "text", content: prefix + block.text });
            emittedText = true;
          }
          if (block.type === "tool_use") {
            const summary = toolSummary(block.name, block.input as Record<string, any>);
            console.log(`[ivi] Tool: ${summary}`);
            emit({ type: "tool", name: block.name, status: "start" });
            emit({ type: "activity", summary });
          }
        }
      }
      if (msg.type === "result") {
        const elapsed = Date.now() - startTime;
        console.log(`[ivi] Response complete (${elapsed}ms total)`);
        emit({ type: "done" });
      }
    }
  } catch (err: any) {
    console.error(`[ivi] Error: ${err.message}`);
    emit({ type: "error", content: err.message });
    try { session?.close(); } catch {}
    session = null;
  }

  httpProcessing = false;
  try { controller.close(); } catch {}
}

// HTTP + WebSocket server
const server = Bun.serve({
  port: PORT,
  idleTimeout: 255, // max — Claude tool use can take minutes
  async fetch(req, server) {
    const url = new URL(req.url);

    // WebSocket upgrade (keep for compatibility)
    if (server.upgrade(req)) return;

    // HTTP POST /message — send a message and stream response via SSE
    if (req.method === "POST" && url.pathname === "/message") {
      const body = await req.json() as { content: string };
      if (!body.content) {
        return new Response("Missing content", { status: 400 });
      }

      console.log(`[ivi] HTTP message: ${body.content.substring(0, 80)}`);

      // Create a readable stream for SSE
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
          "Connection": "keep-alive",
        },
      });
    }

    // POST /interrupt — stop current turn, keep session
    if (req.method === "POST" && url.pathname === "/interrupt") {
      if (session) {
        try {
          // Access internal query to call interrupt()
          await (session as any).query?.interrupt();
          console.log("[ivi] Interrupted current turn");
        } catch (e: any) {
          console.error(`[ivi] Interrupt failed: ${e.message}`);
        }
      }
      return new Response("OK");
    }

    // POST /new — reset conversation
    if (req.method === "POST" && url.pathname === "/new") {
      resetConversation();
      return new Response("OK");
    }

    // Health check
    return new Response("ivi sidecar running", { status: 200 });
  },
  websocket: {
    open(ws) {
      console.log("[ivi] WS client connected");
      activeWs = ws;
      send({ type: "ready" });
    },
    message(ws, raw) {
      activeWs = ws;
      try {
        const msg = JSON.parse(raw as string);
        if (msg.type === "message" && msg.content) {
          queue.push(msg.content);
          processQueue();
        }
        if (msg.type === "new") {
          resetConversation();
        }
      } catch (e) {
        console.error("[ivi] Bad message:", raw);
      }
    },
    close(ws) {
      console.log("[ivi] WS client disconnected");
      if (activeWs === ws) activeWs = null;
    },
  },
});

console.log(`[ivi] Sidecar running on http://localhost:${PORT}`);
