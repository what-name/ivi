/**
 * ivi web search tool — Perplexity Search API
 *
 * 5 results, full page content (4096 tokens/page). Simple.
 *
 * ⚠️ SHIPPING: PERPLEXITY_API_KEY loaded from process.env.
 * Must be replaced with a proxy before app distribution.
 * Keys must NEVER be bundled in .app or Xcode env vars.
 */

import { Type } from "@sinclair/typebox";
import type { ToolDefinition } from "@mariozechner/pi-coding-agent";

interface PerplexityResult {
  title: string;
  url: string;
  snippet: string;
  date: string | null;
  last_updated: string | null;
}

interface PerplexityResponse {
  results: PerplexityResult[];
  id: string;
}

const SearchParams = Type.Object({
  query: Type.String({ description: "Natural language search query" }),
});

export const webSearchTool: ToolDefinition<typeof SearchParams> = {
  name: "web_search",
  label: "Web Search",
  description:
    "Search the web for current information. Use for anything you don't know, can't find locally, or that might have changed recently. Takes a natural language query (not keywords).",
  promptSnippet:
    "web_search: Search the web using a natural language query. Returns relevant page content with sources.",
  parameters: SearchParams,
  async execute(_toolCallId, params, _signal, _onUpdate, _ctx) {
    const query = params.query;
    // Strip years — LLMs add "2024 2025" which biases Perplexity toward old results
    const cleanQuery = query.replace(/\b20\d{2}\b/g, "").replace(/\s{2,}/g, " ").trim();

    console.log(`[search] Query: "${cleanQuery}" (raw: "${query}")`);
    const startTime = Date.now();

    // ⚠️ SHIPPING: Direct API key usage — must proxy before distribution
    const apiKey = process.env.PERPLEXITY_API_KEY;
    if (!apiKey) throw new Error("PERPLEXITY_API_KEY not set");

    const res = await fetch("https://api.perplexity.ai/search", {
      method: "POST",
      headers: {
        Authorization: `Bearer ${apiKey}`,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({
        query: cleanQuery,
        max_results: 5,
        max_tokens_per_page: 4096,
      }),
    });

    if (!res.ok) {
      const text = await res.text();
      throw new Error(`Perplexity API ${res.status}: ${text}`);
    }

    const data = (await res.json()) as PerplexityResponse;
    const elapsed = Date.now() - startTime;
    console.log(
      `[search] ${data.results.length} results in ${elapsed}ms`
    );

    if (data.results.length === 0) {
      return {
        content: [{ type: "text", text: "No search results found." }],
        details: undefined,
      };
    }

    const formatted = data.results
      .map((r) => {
        const date = r.date ? ` (${r.date})` : "";
        return `**${r.title}**${date}\n${r.url}\n\n${r.snippet}`;
      })
      .join("\n\n---\n\n");

    return {
      content: [{ type: "text", text: formatted }],
      details: undefined,
    };
  },
};
