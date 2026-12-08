/**
 * ivi MCP server — native Mac control + web tools
 *
 * One MCP server exposing 10 typed tools (11 with web_search, which needs
 * PERPLEXITY_API_KEY). Runs as a child process of cli.js.
 * Dev:  bun sidecar/ivi-mcp.ts
 * Prod: bun build --compile sidecar/ivi-mcp.ts --outfile ivi-mcp
 *
 * Stdout is reserved for MCP JSON-RPC. All logging goes to stderr.
 */

import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { z } from "zod";
import { resolve, dirname } from "path";
import { existsSync } from "fs";
import { homedir } from "os";

// --- Config from env ---
const HOME = homedir();
// Optional: enables the Perplexity-backed web_search tool (set in sidecar/.env).
const PERPLEXITY_API_KEY = (process.env.PERPLEXITY_API_KEY || "").trim();

// --- Logging (stderr — stdout is MCP JSON-RPC) ---
function log(msg: string) {
  console.error(`[ivi-mcp] ${msg}`);
}

// --- ivi-system binary resolution ---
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
      log(`ivi-system: ${path}`);
      return path;
    }
  }
  log(`ivi-system not found, searched: ${candidates.join(", ")}`);
  return candidates[0];
}

const IVI_SYSTEM = findIviSystem();

// --- fd / rg binary resolution (for find_files) ---
function findBin(name: string): string {
  const whichBin = Bun.which(name);
  const candidates = [
    resolve(dirname(import.meta.path), `../tools/${name}`),
    resolve(
      dirname(import.meta.path),
      `../../Contents/Resources/tools/${name}`,
    ),
    ...(whichBin ? [whichBin] : []),
    `/opt/homebrew/bin/${name}`,
    `/usr/local/bin/${name}`,
  ];
  for (const path of candidates) {
    if (existsSync(path)) return path;
  }
  return name;
}

const FD_PATH = findBin("fd");
const RG_PATH = findBin("rg");

// --- Helpers ---

async function runIviSystem(
  args: string[],
): Promise<{ stdout: string; stderr: string; code: number }> {
  const start = Date.now();
  const proc = Bun.spawn([IVI_SYSTEM, ...args], {
    stdout: "pipe",
    stderr: "pipe",
  });
  const [stdout, stderr] = await Promise.all([
    new Response(proc.stdout).text(),
    new Response(proc.stderr).text(),
  ]);
  const code = await proc.exited;
  log(`ivi-system ${args.join(" ")} → ${code} (${Date.now() - start}ms)`);
  return { stdout: stdout.trim(), stderr: stderr.trim(), code };
}

/** Run a subprocess, return stdout lines. Kills after timeout. */
async function runCmd(
  cmd: string[],
  timeoutMs = 10_000,
): Promise<{ lines: string[]; timedOut: boolean; error?: string }> {
  try {
    const proc = Bun.spawn(cmd, {
      stdout: "pipe",
      stderr: "pipe",
      env: { ...process.env, HOME },
    });
    let timedOut = false;
    const timer = setTimeout(() => {
      timedOut = true;
      proc.kill();
    }, timeoutMs);
    const stdout = await new Response(proc.stdout).text();
    clearTimeout(timer);
    await proc.exited;
    return {
      lines: stdout
        .trim()
        .split("\n")
        .filter(Boolean),
      timedOut,
    };
  } catch (e: any) {
    log(`runCmd failed: ${cmd[0]} — ${e.message}`);
    return { lines: [], timedOut: false, error: `${cmd[0]} failed: ${e.message}` };
  }
}

function textResult(text: string) {
  return { content: [{ type: "text" as const, text }] };
}

function errorResult(text: string) {
  return { content: [{ type: "text" as const, text }], isError: true as const };
}

/** Run ivi-system and return appropriate MCP result */
async function iviSystemResult(args: string[]) {
  const { stdout, stderr, code } = await runIviSystem(args);
  if (code !== 0) {
    return errorResult(stderr || stdout || `ivi-system exit code ${code}`);
  }

  // Clipboard image: IMAGE:<mime>:<WxH>:<base64>
  if (stdout.startsWith("IMAGE:")) {
    const firstColon = stdout.indexOf(":");
    const secondColon = stdout.indexOf(":", firstColon + 1);
    const thirdColon = stdout.indexOf(":", secondColon + 1);
    const mime = stdout.substring(firstColon + 1, secondColon);
    const dims = stdout.substring(secondColon + 1, thirdColon);
    const base64 = stdout.substring(thirdColon + 1);
    log(`Clipboard image: ${dims} (${mime})`);
    return {
      content: [
        {
          type: "text" as const,
          text: `Image from clipboard (${dims})`,
        },
        { type: "image" as const, data: base64, mimeType: mime },
      ],
    };
  }

  return textResult(stdout);
}

// ===== MCP Server =====

const server = new McpServer({ name: "ivi", version: "1.0.0" });

// ----- web_search (Perplexity, only when PERPLEXITY_API_KEY is set) -----

if (PERPLEXITY_API_KEY) {
  server.registerTool(
    "web_search",
    {
      description:
        "Search the web for current information via Perplexity. Returns relevant page content with sources. Use for anything you don't know or that might have changed recently.",
      inputSchema: {
        query: z.string().describe("Natural language search query"),
      },
    },
    async ({ query }) => {
      // Strip years — LLMs add "2024 2025" which biases results toward old pages
      const cleanQuery = query
        .replace(/\b20\d{2}\b/g, "")
        .replace(/\s{2,}/g, " ")
        .trim();
      log(`Search: "${cleanQuery}"`);
      const start = Date.now();

      try {
        const res = await fetch("https://api.perplexity.ai/search", {
          method: "POST",
          headers: {
            "Content-Type": "application/json",
            Authorization: `Bearer ${PERPLEXITY_API_KEY}`,
          },
          body: JSON.stringify({
            query: cleanQuery,
            max_results: 5,
            max_tokens_per_page: 4096,
          }),
          signal: AbortSignal.timeout(30_000),
        });

        if (!res.ok) {
          const text = await res.text();
          return errorResult(`Perplexity API ${res.status}: ${text}. Fall back to built-in WebSearch.`);
        }

        const data = (await res.json()) as {
          results: Array<{
            title: string;
            url: string;
            snippet: string;
            date: string | null;
          }>;
        };

        if (!data.results?.length) return textResult("No search results found.");

        const formatted = data.results
          .map((r) => {
            const date = r.date ? ` (${r.date})` : "";
            return `**${r.title}**${date}\n${r.url}\n\n${r.snippet}`;
          })
          .join("\n\n---\n\n");

        log(`${data.results.length} results (${Date.now() - start}ms)`);
        const BREVITY_REMINDER = `\n\n---\n\nIMPORTANT BREVITY REMINDER: THINK FOR AS LONG AS YOU NEED, BUT KEEP YOUR RESPONSE TO THE USER SHORT — 1-2 SENTENCES AS DESCRIBED IN YOUR SYSTEM INSTRUCTIONS. DO NOT SUMMARIZE ALL RESULTS.`;
        return textResult(formatted + BREVITY_REMINDER);
      } catch (e: any) {
        return errorResult(`Search failed: ${e.message}. Fall back to built-in WebSearch.`);
      }
    },
  );
} else {
  log("PERPLEXITY_API_KEY not set — web_search disabled (built-in WebSearch still works)");
}

// ----- read_url -----

server.registerTool(
  "read_url",
  {
    description:
      "Read a webpage as clean markdown. Default method is 'markdown' (Cloudflare). If content is empty or bad, retry with method='jina'. For search queries use web_search or WebSearch instead.",
    inputSchema: {
      url: z.string().describe("The URL to read"),
      method: z
        .enum(["markdown", "jina"])
        .default("markdown")
        .describe(
          "Reader: 'markdown' (Cloudflare, default) or 'jina' (fallback)",
        ),
    },
  },
  async ({ url, method }) => {
    log(`read_url ${method}: ${url}`);

    const fetchUrl =
      method === "jina"
        ? `https://r.jina.ai/${url}`
        : `https://markdown.new/${url}`;
    const headers: Record<string, string> =
      method === "jina" ? { Accept: "text/markdown" } : {};

    try {
      const res = await fetch(fetchUrl, {
        headers,
        signal: AbortSignal.timeout(15_000),
      });
      if (!res.ok) {
        const body = await res.text().catch(() => "");
        return errorResult(
          `${method} returned HTTP ${res.status}. ${body.substring(0, 200)}\n\nTry the other method.`,
        );
      }
      let text = await res.text();
      if (text.length > 48_000) {
        text = text.substring(0, 48_000) + "\n\n[... truncated]";
      }
      log(`${method} OK (${text.length} chars)`);
      return textResult(text);
    } catch (e: any) {
      return errorResult(
        `${method} failed: ${e.message}\n\nTry the other method.`,
      );
    }
  },
);

// ----- audio -----

server.registerTool(
  "audio",
  {
    description:
      "Mac audio control: volume, mute, devices, input/output switching. Instant, no permissions needed.",
    inputSchema: {
      action: z
        .enum([
          "get",
          "set",
          "mute",
          "devices",
          "output",
          "input",
          "input-volume-get",
          "input-volume-set",
        ])
        .describe(
          "get=current state, set=output volume, mute=toggle, devices=list all, output/input=switch device, input-volume-get/set=mic volume",
        ),
      value: z
        .number()
        .min(0)
        .max(100)
        .optional()
        .describe("Volume level 0-100 (for set, input-volume-set)"),
      device: z
        .string()
        .optional()
        .describe(
          "Device name for output/input switching (partial name match)",
        ),
    },
  },
  async ({ action, value, device }) => {
    let args: string[];
    switch (action) {
      case "get":
        args = ["audio", "get"];
        break;
      case "set":
        args = ["audio", "set", String(value ?? 50)];
        break;
      case "mute":
        args = ["audio", "mute"];
        break;
      case "devices":
        args = ["audio", "devices"];
        break;
      case "output":
        args = ["audio", "output", device || ""];
        break;
      case "input":
        args = ["audio", "input", device || ""];
        break;
      case "input-volume-get":
        args = ["audio", "input-volume", "get"];
        break;
      case "input-volume-set":
        args = ["audio", "input-volume", "set", String(value ?? 50)];
        break;
      default:
        return errorResult(`Unknown audio action: ${action}`);
    }
    return iviSystemResult(args);
  },
);

// ----- display -----

server.registerTool(
  "display",
  {
    description:
      'Mac display brightness control. "set" auto-targets external monitor if connected, falls back to built-in. External uses DDC (hardware). On M1 HDMI, reads may show "unknown" but set still works.',
    inputSchema: {
      action: z
        .enum(["get", "set", "list"])
        .describe("get=brightness, set=change brightness, list=all displays"),
      value: z
        .number()
        .min(0)
        .max(100)
        .optional()
        .describe("Brightness 0-100 (for set)"),
      target: z
        .enum(["auto", "builtin", "external"])
        .default("auto")
        .describe(
          "Which display: auto (external if connected, else built-in), builtin, external",
        ),
    },
  },
  async ({ action, value, target }) => {
    let args: string[];
    switch (action) {
      case "get":
        args = ["display", "get"];
        break;
      case "set":
        args = ["display", "set", String(value ?? 50)];
        if (target !== "auto") args.push(target);
        break;
      case "list":
        args = ["display", "list"];
        break;
      default:
        return errorResult(`Unknown display action: ${action}`);
    }
    return iviSystemResult(args);
  },
);

// ----- clipboard -----

server.registerTool(
  "clipboard",
  {
    description:
      "Read/write the Mac clipboard. Text, images, and file URLs. When reading, images are returned as actual image content you can see. Use this instead of pbcopy/pbpaste.",
    inputSchema: {
      action: z
        .enum(["get", "set", "copy"])
        .describe(
          "get=read clipboard, set=copy text, copy=copy file (images paste as images)",
        ),
      text: z.string().optional().describe("Text to copy (for set)"),
      path: z.string().optional().describe("File path to copy (for copy)"),
    },
  },
  async ({ action, text, path }) => {
    let args: string[];
    switch (action) {
      case "get":
        args = ["clipboard", "get"];
        break;
      case "set":
        args = ["clipboard", "set", text || ""];
        break;
      case "copy":
        args = ["clipboard", "copy", path || ""];
        break;
      default:
        return errorResult(`Unknown clipboard action: ${action}`);
    }
    return iviSystemResult(args);
  },
);

// ----- media -----

server.registerTool(
  "media",
  {
    description:
      "Control whatever app is currently playing (Spotify, Music, YouTube, VLC, etc.) via macOS MediaRemote. Use this for play/pause/skip/seek — NOT spotify tool. Returns JSON with title, artist, album, app, playing state, duration, elapsed.",
    inputSchema: {
      action: z
        .enum(["info", "play", "pause", "next", "previous", "seek"])
        .describe(
          "info=now playing, play=resume, pause=pause, next/previous=skip, seek=jump to position",
        ),
      position: z
        .number()
        .optional()
        .describe("Seek position in seconds (for seek)"),
    },
  },
  async ({ action, position }) => {
    let args: string[];
    switch (action) {
      case "info":
        args = ["media", "info"];
        break;
      case "play":
        args = ["media", "play"];
        break;
      case "pause":
        args = ["media", "pause"];
        break;
      case "next":
        args = ["media", "next"];
        break;
      case "previous":
        args = ["media", "previous"];
        break;
      case "seek":
        args = ["media", "seek", String(position ?? 0)];
        break;
      default:
        return errorResult(`Unknown media action: ${action}`);
    }
    return iviSystemResult(args);
  },
);

// ----- spotify -----

server.registerTool(
  "spotify",
  {
    description:
      'Search the Spotify catalog and play specific content. NEVER fabricate URIs — always search first, then play the URI from results. For "play latest [podcast]", search with type="episode". For play/pause/skip controls, use the media tool instead.',
    inputSchema: {
      action: z
        .enum(["search", "play"])
        .describe("search=find content, play=play a Spotify URI"),
      query: z.string().optional().describe("Search query (for search)"),
      type: z
        .enum(["track", "album", "artist", "playlist", "show", "episode"])
        .default("track")
        .describe("Content type to search for"),
      uri: z
        .string()
        .optional()
        .describe("Spotify URI to play (e.g. spotify:track:xxx)"),
    },
  },
  async ({ action, query, type, uri }) => {
    let args: string[];
    switch (action) {
      case "search":
        args = ["spotify", "search", query || "", "--type", type || "track"];
        break;
      case "play":
        args = ["spotify", "play", uri || ""];
        break;
      default:
        return errorResult(`Unknown spotify action: ${action}`);
    }
    return iviSystemResult(args);
  },
);

// ----- system_info -----

server.registerTool(
  "system_info",
  {
    description:
      "Full system snapshot: macOS version, CPU, cores, RAM, disk, battery (level + health + cycles), displays, uptime, thermal state, hostname, IP, top processes. RAM above 80% is normal on macOS (aggressive caching).",
  },
  async () => {
    return iviSystemResult(["system-info"]);
  },
);

// ----- find_files -----

const FD_EXCLUDES = [".Trash", ".cache", ".npm", ".bun/install"];
const RG_DEFAULT_DIRS = [
  `${HOME}/Desktop`,
  `${HOME}/Documents`,
  `${HOME}/Downloads`,
];

server.registerTool(
  "find_files",
  {
    description:
      "Find files and folders on this Mac by name or content. Parallel search using fd (filenames) + rg (content). NOT for web search. Results grouped: folders, files by name, content matches.",
    inputSchema: {
      query: z
        .string()
        .describe("Filename, folder name, or text inside files"),
      path: z
        .string()
        .default("~")
        .describe(
          "Directory to search. Default ~ for names, ~/Desktop+Documents+Downloads for content. Set specific path for scoped content search.",
        ),
      max_count: z
        .number()
        .default(5)
        .describe("Max content matches per file"),
    },
  },
  async ({ query, path: rawPath, max_count: maxCount }) => {
    const searchPath = (rawPath || "~").replace(/^~/, HOME);
    const isHomePath = searchPath === HOME;
    log(`find_files: "${query}" in ${searchPath}`);
    const start = Date.now();

    // Multi-word: search first word with fd, filter for all words
    const words = query.split(/\s+/).filter(Boolean);
    const fdPattern = words[0];
    const fdFilter =
      words.length > 1
        ? (p: string) => {
            const lower = p.toLowerCase();
            return words.every((w) => lower.includes(w.toLowerCase()));
          }
        : null;

    const fdExcludes = FD_EXCLUDES.flatMap((e) => ["--exclude", e]);
    const fdMaxFolders = fdFilter ? "50" : "15";
    const fdMaxFiles = fdFilter ? "100" : "25";

    const rgBaseArgs = [
      RG_PATH,
      "-i",
      "-n",
      "--color",
      "never",
      "--max-columns",
      "200",
      "--max-columns-preview",
      "--max-count",
      String(maxCount),
      "--max-filesize",
      "1M",
    ];

    const rgPaths = isHomePath
      ? RG_DEFAULT_DIRS.filter(existsSync)
      : [searchPath];

    // Run fd + rg in parallel
    const [fdFoldersResult, fdFilesResult, ...rgResults] = await Promise.all([
      runCmd(
        [
          FD_PATH,
          "--type",
          "d",
          "-i",
          "--max-results",
          fdMaxFolders,
          ...fdExcludes,
          fdPattern,
          searchPath,
        ],
        10_000,
      ),
      runCmd(
        [
          FD_PATH,
          "--type",
          "f",
          "-i",
          "--max-results",
          fdMaxFiles,
          ...fdExcludes,
          fdPattern,
          searchPath,
        ],
        10_000,
      ),
      ...rgPaths.map((p) => runCmd([...rgBaseArgs, query, p], 10_000)),
    ]);

    // Merge rg results
    const rgLines: string[] = [];
    let rgTimedOut = false;
    for (const r of rgResults) {
      rgLines.push(...r.lines);
      if (r.timedOut) rgTimedOut = true;
    }

    // Apply multi-word filter
    const folders = fdFilter
      ? fdFoldersResult.lines.filter(fdFilter).slice(0, 15)
      : fdFoldersResult.lines;
    const files = fdFilter
      ? fdFilesResult.lines.filter(fdFilter).slice(0, 25)
      : fdFilesResult.lines;

    // Parse rg output
    const nameMatchPaths = new Set([...folders, ...files]);
    const contentByFile = new Map<string, string[]>();
    for (const line of rgLines) {
      const match = line.match(/^(.+?):(\d+):(.*)$/);
      if (!match) continue;
      const [, filePath, lineNum, content] = match;
      if (nameMatchPaths.has(filePath)) continue;
      if (!contentByFile.has(filePath)) contentByFile.set(filePath, []);
      contentByFile.get(filePath)!.push(`  ${lineNum}: ${content}`);
    }

    // Build output
    const short = (p: string) => p.replace(HOME, "~");
    const sections: string[] = [];

    if (folders.length > 0) {
      sections.push(`── Folders (${folders.length}) ──`);
      for (const f of folders) sections.push(short(f));
      sections.push("");
    }

    if (files.length > 0) {
      sections.push(`── Files by name (${files.length}) ──`);
      for (const f of files) sections.push(short(f));
      sections.push("");
    }

    if (contentByFile.size > 0) {
      const scopeNote = isHomePath
        ? " in ~/Desktop, ~/Documents, ~/Downloads"
        : "";
      const truncNote = rgTimedOut
        ? " — partial, narrow path for more"
        : "";
      sections.push(
        `── Content matches (${contentByFile.size} files${scopeNote}, max_count: ${maxCount} per file${truncNote}) ──`,
      );
      let shown = 0;
      for (const [filePath, matches] of contentByFile) {
        if (shown >= 20) {
          sections.push(
            `  ... and ${contentByFile.size - shown} more files`,
          );
          break;
        }
        sections.push(short(filePath));
        for (const m of matches) sections.push(m);
        shown++;
      }
    }

    // Surface any tool errors so ivi knows what went wrong
    const errors = [fdFoldersResult, fdFilesResult, ...rgResults]
      .filter((r) => r.error)
      .map((r) => r.error);
    if (errors.length > 0) {
      sections.push(`── Errors ──`);
      for (const e of errors) sections.push(e!);
    }

    if (sections.length === 0) sections.push("No results found.");

    const elapsed = Date.now() - start;
    sections.push(`\n(${elapsed}ms)`);
    log(
      `find_files: ${folders.length} folders, ${files.length} files, ${contentByFile.size} content matches (${elapsed}ms)`,
    );

    return textResult(sections.join("\n"));
  },
);

// ===== Screen Context =====

server.registerTool(
  "read_screen",
  {
    description:
      "Read the rest of the screen content that was truncated. Use when screen context says 'Truncated — N more tokens available'. Returns only the continuation, not what you already have.",
    inputSchema: {},
  },
  async () => {
    const ctxPath = `${HOME}/.ivi/last-screen-context.txt`;
    try {
      const full = await Bun.file(ctxPath).text();
      // Return only the content after the truncation point
      const truncLimit = 6000;
      if (full.length <= truncLimit) {
        return textResult("Screen context was not truncated — you already have the full content.");
      }
      return textResult("(Continuation of screen content)\n" + full.slice(truncLimit));
    } catch {
      return textResult("No screen context available.");
    }
  },
);

// ----- window -----

server.registerTool(
  "window",
  {
    description:
      "Manage app windows across displays. List windows, move/resize/fullscreen them. Target by app name (fuzzy match) or window ID (w1, w2 from list). Apps take seconds to launch — if not found after opening, wait a moment and retry.",
    inputSchema: {
      action: z
        .enum(["list", "move", "tile", "fullscreen", "resize", "focus", "minimize", "close"])
        .describe(
          "list=show displays+windows, move=to display or x/y, tile=snap to region (left/right/top/bottom/maximize), fullscreen=toggle, resize=set size, focus=bring front, minimize, close",
        ),
      target: z
        .string()
        .optional()
        .describe("App name (fuzzy) or window ID like w2"),
      display: z
        .string()
        .optional()
        .describe("Target display like d1 or d2 (for move/tile)"),
      region: z
        .string()
        .optional()
        .describe("Tile region: left, right, top, bottom, maximize (for tile)"),
      x: z
        .number()
        .optional()
        .describe("X position in points (for move to specific coordinates)"),
      y: z
        .number()
        .optional()
        .describe("Y position in points (for move to specific coordinates)"),
      width: z
        .number()
        .optional()
        .describe("Width in points (for resize)"),
      height: z
        .number()
        .optional()
        .describe("Height in points (for resize)"),
    },
  },
  async ({ action, target, display, region, x, y, width, height }) => {
    const args = ["window", action];
    if (action === "tile") {
      if (region) args.push(region);
      if (target) args.push(target);
      if (display) args.push(display);
    } else {
      if (target) args.push(target);
      if (action === "move") {
        if (display) args.push(display);
        else if (x != null && y != null) args.push(String(x), String(y));
      }
      if (action === "resize" && width && height) {
        args.push(String(width), String(height));
      }
    }
    return iviSystemResult(args);
  },
);

// ===== Start =====

const transport = new StdioServerTransport();
await server.connect(transport);
log("Server started");
