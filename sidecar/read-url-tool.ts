/**
 * ivi URL reader tool — markdown.new or Jina AI
 *
 * Fetches a webpage and returns clean markdown content.
 * Two methods available, LLM chooses based on results:
 *   - "markdown" (default): Cloudflare markdown.new — cleaner output, less nav junk
 *   - "jina": Jina AI reader (r.jina.ai) — different extraction, sometimes works where markdown.new doesn't
 *
 * When to use what:
 *   web_search  → don't have a URL, need to find info
 *   read_url    → have a URL, want the page content
 *   curl (bash) → raw HTTP, APIs, real-time data, last resort
 */

import { Type } from "@sinclair/typebox";
import type { ToolDefinition } from "@mariozechner/pi-coding-agent";

const ReadUrlParams = Type.Object({
  url: Type.String({ description: "The URL to read" }),
  method: Type.Optional(
    Type.Union([Type.Literal("markdown"), Type.Literal("jina")], {
      description:
        'Which reader to use. "markdown" (default) = Cloudflare markdown.new. "jina" = Jina AI reader. Try markdown first, switch to jina if content is empty or unusable.',
    })
  ),
});

export const readUrlTool: ToolDefinition<typeof ReadUrlParams> = {
  name: "read_url",
  label: "Read URL",
  description:
    "Read a webpage as clean markdown. Use when you have a URL and want the content. Default method is 'markdown' (Cloudflare). If the result is empty or bad, retry with method='jina'. For search queries use web_search. For raw HTTP/APIs/real-time data use curl.",
  promptSnippet:
    "read_url: Read a webpage as clean markdown. Params: url (required), method ('markdown' default, or 'jina' fallback). Try markdown first — if content is empty or useless, retry with jina.",
  parameters: ReadUrlParams,
  async execute(_toolCallId, params, _signal, _onUpdate, _ctx) {
    const url = params.url.trim();
    const method = params.method || "markdown";
    console.log(`[read_url] ${method}: ${url}`);
    const startTime = Date.now();

    if (method === "jina") {
      return fetchJina(url, startTime);
    }
    return fetchMarkdown(url, startTime);
  },
};

async function fetchMarkdown(
  url: string,
  startTime: number
): Promise<{ content: { type: string; text: string }[]; details: undefined }> {
  try {
    const res = await fetch(`https://markdown.new/${url}`, {
      signal: AbortSignal.timeout(15_000),
    });

    if (!res.ok) {
      const body = await res.text().catch(() => "");
      const elapsed = Date.now() - startTime;
      console.log(`[read_url] markdown.new HTTP ${res.status} (${elapsed}ms)`);
      return {
        content: [
          {
            type: "text",
            text: `markdown.new returned HTTP ${res.status}. ${body.substring(0, 200)}\n\nTry again with method='jina', or use curl.`,
          },
        ],
        details: undefined,
      };
    }

    const text = await res.text();
    const elapsed = Date.now() - startTime;
    console.log(
      `[read_url] markdown.new OK (${text.length} chars, ${elapsed}ms)`
    );
    return {
      content: [{ type: "text", text: truncate(text) }],
      details: undefined,
    };
  } catch (e: any) {
    const elapsed = Date.now() - startTime;
    console.log(`[read_url] markdown.new error: ${e.message} (${elapsed}ms)`);
    return {
      content: [
        {
          type: "text",
          text: `markdown.new failed: ${e.message}\n\nTry again with method='jina', or use curl.`,
        },
      ],
      details: undefined,
    };
  }
}

async function fetchJina(
  url: string,
  startTime: number
): Promise<{ content: { type: string; text: string }[]; details: undefined }> {
  try {
    const res = await fetch(`https://r.jina.ai/${url}`, {
      headers: { Accept: "text/markdown" },
      signal: AbortSignal.timeout(15_000),
    });

    if (!res.ok) {
      const body = await res.text().catch(() => "");
      const elapsed = Date.now() - startTime;
      console.log(`[read_url] Jina HTTP ${res.status} (${elapsed}ms)`);
      return {
        content: [
          {
            type: "text",
            text: `Jina returned HTTP ${res.status}. ${body.substring(0, 200)}\n\nTry with method='markdown', or use curl.`,
          },
        ],
        details: undefined,
      };
    }

    const text = await res.text();
    const elapsed = Date.now() - startTime;
    console.log(`[read_url] Jina OK (${text.length} chars, ${elapsed}ms)`);
    return {
      content: [{ type: "text", text: truncate(text) }],
      details: undefined,
    };
  } catch (e: any) {
    const elapsed = Date.now() - startTime;
    console.log(`[read_url] Jina error: ${e.message} (${elapsed}ms)`);
    return {
      content: [
        {
          type: "text",
          text: `Jina failed: ${e.message}\n\nTry with method='markdown', or use curl.`,
        },
      ],
      details: undefined,
    };
  }
}

/** Cap content to ~48K chars to avoid blowing up context */
function truncate(text: string, max = 48_000): string {
  if (text.length <= max) return text;
  return text.substring(0, max) + "\n\n[... truncated, content too long]";
}
