#!/usr/bin/env bun
/**
 * Raw SSE capture — test what Qwen/Together actually emits for parallel tool calls.
 * Logs every SSE chunk to see the exact format.
 */

import { readFileSync } from "fs";
import { resolve, dirname } from "path";

// Load .env
try {
  const envPath = resolve(dirname(import.meta.path), ".env");
  for (const line of readFileSync(envPath, "utf-8").split("\n")) {
    const trimmed = line.trim();
    if (!trimmed || trimmed.startsWith("#")) continue;
    const eq = trimmed.indexOf("=");
    if (eq > 0) process.env[trimmed.slice(0, eq)] ??= trimmed.slice(eq + 1);
  }
} catch {}

const PROXY_URL = "https://ivi-proxy.example.workers.dev/v1/chat/completions";
const PROXY_SECRET = process.env.IVI_PROXY_SECRET!;
const MODEL = "Qwen/Qwen3.5-397B-A17B";

const body = {
  model: MODEL,
  messages: [
    {
      role: "system",
      content: "You are a helpful assistant with access to tools. When the user asks you to search for multiple things, call web_search for each one in parallel.",
    },
    {
      role: "user",
      content: "Search for the profitability of Figma, Airtable, and Asana.",
    },
  ],
  tools: [
    {
      type: "function",
      function: {
        name: "web_search",
        description: "Search the web for information",
        parameters: {
          type: "object",
          properties: {
            query: { type: "string", description: "Search query" },
          },
          required: ["query"],
        },
      },
    },
  ],
  stream: true,
  max_tokens: 4096,
  temperature: 0.6,
  top_p: 0.95,
  top_k: 20,
  chat_template_kwargs: { enable_thinking: true },
};

async function main() {
  console.log("=== Sending request to Together via proxy ===\n");

  const res = await fetch(PROXY_URL, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      Authorization: `Bearer ${PROXY_SECRET}`,
    },
    body: JSON.stringify(body),
  });

  if (!res.ok) {
    console.error(`HTTP ${res.status}: ${await res.text()}`);
    process.exit(1);
  }

  const reader = res.body!.getReader();
  const decoder = new TextDecoder();
  let buffer = "";
  let chunkIndex = 0;

  while (true) {
    const { done, value } = await reader.read();
    if (done) break;

    buffer += decoder.decode(value, { stream: true });
    const lines = buffer.split("\n");
    buffer = lines.pop()!; // keep incomplete line

    for (const line of lines) {
      if (!line.startsWith("data: ")) continue;
      const data = line.slice(6);
      if (data === "[DONE]") {
        console.log(`\n[${chunkIndex}] [DONE]`);
        continue;
      }

      try {
        const parsed = JSON.parse(data);
        const choice = parsed.choices?.[0];
        if (!choice) continue;

        const delta = choice.delta || {};
        const hasContent = delta.content !== null && delta.content !== undefined;
        const hasToolCalls = delta.tool_calls && delta.tool_calls.length > 0;
        const hasReasoning = delta.reasoning || delta.reasoning_content;
        const finishReason = choice.finish_reason;

        // Only log interesting chunks (skip pure reasoning deltas after the first few)
        if (hasToolCalls || hasContent || finishReason) {
          console.log(`\n[${chunkIndex}] ===`);
          if (hasContent) {
            console.log(`  content: ${JSON.stringify(delta.content)}`);
          }
          if (hasToolCalls) {
            for (const tc of delta.tool_calls) {
              console.log(`  tool_call:`, JSON.stringify(tc));
            }
          }
          if (finishReason) {
            console.log(`  finish_reason: ${finishReason}`);
          }
          if (parsed.usage) {
            console.log(`  usage:`, JSON.stringify(parsed.usage));
          }
        } else if (hasReasoning) {
          // Just show first/last reasoning chunks
          if (chunkIndex < 3) {
            const text = delta.reasoning || delta.reasoning_content || "";
            console.log(`[${chunkIndex}] reasoning: ${JSON.stringify(text.slice(0, 80))}...`);
          }
        }

        chunkIndex++;
      } catch (e) {
        // malformed chunk, skip
      }
    }
  }

  console.log("\n=== Done ===");
}

main().catch(console.error);
