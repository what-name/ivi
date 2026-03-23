/**
 * ivi file search tool — find files and folders by name or content
 *
 * Runs fd (filename/path match) and rg (content match) in parallel.
 * Results grouped: folders → files by name → content matches.
 *
 * fd: always searches the full path (fast, just reads directory entries)
 * rg: when path is ~ (default), only searches ~/Desktop, ~/Documents, ~/Downloads
 *     when path is specific, searches exactly there
 *
 * Skips .git, node_modules, build artifacts automatically.
 */

import { Type } from "@sinclair/typebox";
import type { ToolDefinition } from "@mariozechner/pi-coding-agent";
import { resolve, dirname } from "path";
import { existsSync } from "fs";
import { homedir } from "os";

// Resolve binary paths — bundled in .app for production, homebrew for dev
function findTool(name: string): string {
  const candidates = [
    resolve(dirname(import.meta.path), `../tools/${name}`),
    resolve(dirname(import.meta.path), `../../Contents/Resources/tools/${name}`),
    `/opt/homebrew/bin/${name}`,
  ];
  for (const path of candidates) {
    if (existsSync(path)) return path;
  }
  console.warn(`[search] ${name} not found, searched: ${candidates.join(", ")}`);
  return candidates[0];
}

const FD_PATH = findTool("fd");
const RG_PATH = findTool("rg");

const HOME = homedir();

// Default directories for content search when searching from home
const RG_DEFAULT_DIRS = [
  `${HOME}/Desktop`,
  `${HOME}/Documents`,
  `${HOME}/Downloads`,
];

const SearchParams = Type.Object({
  query: Type.String({
    description:
      "What to search for. Can be a filename, folder name, or text inside files.",
  }),
  path: Type.Optional(
    Type.String({
      description:
        "Directory to search in. Defaults to ~ for filenames, ~/Desktop + ~/Documents + ~/Downloads for content. Set a specific path to search content there instead.",
    })
  ),
  max_count: Type.Optional(
    Type.Number({
      description:
        "Max content matches per file. Default 5. Increase if you need more matches within a file.",
    })
  ),
});

// Run a subprocess, return stdout lines. Kills after timeout.
interface RunResult {
  lines: string[];
  timedOut: boolean;
}

async function run(cmd: string[], timeoutMs = 10000): Promise<RunResult> {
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
      lines: stdout.trim().split("\n").filter(Boolean),
      timedOut,
    };
  } catch {
    return { lines: [], timedOut: false };
  }
}

// Common junk to skip for fd (directory name matching)
const FD_EXCLUDES = [".Trash", ".cache", ".npm", ".bun/install"];

function fdExcludeArgs(): string[] {
  return FD_EXCLUDES.flatMap((e) => ["--exclude", e]);
}

export const fileSearchTool: ToolDefinition<typeof SearchParams> = {
  name: "find_files",
  label: "Find Files",
  description:
    "Find files and folders on this Mac by name or content. Fast parallel search across the local filesystem. NOT for web search.",
  promptSnippet: `find_files: Find files and folders on this Mac by name or content. Local filesystem only — NOT for web search.
  find_files({query: "hex"}) → folders, files, and content matches for "hex"
  find_files({query: "invoice", path: "~/Desktop/Files/Vibe Studios"}) → scoped search
  find_files({query: "API_KEY"}) → finds files containing API_KEY
  find_files({query: "report.pdf"}) → finds files named report.pdf

How it works:
- Filenames/paths (fd): searches the full home directory — very fast
- Content (rg): by default only searches ~/Desktop, ~/Documents, ~/Downloads
  If you set path, content search uses that path instead
  To search content in other locations (e.g. ~/Library, ~/Movies), set path explicitly

Results grouped by: folders → files by name → content matches (with line snippet)
Skips .git, node_modules, build artifacts automatically.
Content matches are capped per file (default 5). Output tells you the cap.
Use this instead of find or grep via bash. Much faster.`,
  parameters: SearchParams,

  async execute(_toolCallId, params) {
    const query = params.query.trim();
    const rawPath = params.path || "~";
    const searchPath = rawPath.replace(/^~/, HOME);
    const isHomePath = searchPath === HOME;
    const maxCount = params.max_count || 5;

    console.log(`[search] Query: "${query}" in ${searchPath}${isHomePath ? " (fd: ~, rg: Desktop+Documents+Downloads)" : ""}`);
    const startTime = Date.now();

    // For multi-word queries: search the first word (fast), filter results for all words
    // This avoids expensive .* regex evaluation across the entire filesystem
    const words = query.split(/\s+/).filter(Boolean);
    const fdPattern = words[0]; // always search first word only
    const fdFilter = words.length > 1
      ? (path: string) => {
          const lower = path.toLowerCase();
          return words.every((w) => lower.includes(w.toLowerCase()));
        }
      : null;

    // rg args (shared across all rg calls)
    const rgBaseArgs = [
      RG_PATH, "-i", "-n", "--color", "never",
      "--max-columns", "200", "--max-columns-preview",
      "--max-count", String(maxCount),
      "--max-filesize", "1M",
    ];

    // Determine rg search paths
    // If path is ~ (default): search Desktop, Documents, Downloads in parallel
    // If path is specific: search exactly there
    const rgPaths = isHomePath ? RG_DEFAULT_DIRS.filter(existsSync) : [searchPath];

    // Run fd (full home, fast) and rg (scoped) in parallel
    // When filtering multi-word, request more results since we'll discard non-matches
    const fdMaxFolders = fdFilter ? "50" : "15";
    const fdMaxFiles = fdFilter ? "100" : "25";

    const fdFoldersPromise = run([
      FD_PATH, "--type", "d", "-i", "--max-results", fdMaxFolders,
      ...fdExcludeArgs(), fdPattern, searchPath,
    ], 10000);

    const fdFilesPromise = run([
      FD_PATH, "--type", "f", "-i", "--max-results", fdMaxFiles,
      ...fdExcludeArgs(), fdPattern, searchPath,
    ], 10000);

    // Run rg across each content search path in parallel
    const rgPromises = rgPaths.map((p) =>
      run([...rgBaseArgs, query, p], 10000)
    );

    const [fdFoldersResult, fdFilesResult, ...rgResults] = await Promise.all([
      fdFoldersPromise,
      fdFilesPromise,
      ...rgPromises,
    ]);

    // Merge rg results from all paths
    const rgLines: string[] = [];
    let rgTimedOut = false;
    for (const r of rgResults) {
      rgLines.push(...r.lines);
      if (r.timedOut) rgTimedOut = true;
    }

    // Apply multi-word filter to fd results (fd searched first word, we filter for all)
    let folders = fdFilter
      ? fdFoldersResult.lines.filter(fdFilter).slice(0, 15)
      : fdFoldersResult.lines;
    let files = fdFilter
      ? fdFilesResult.lines.filter(fdFilter).slice(0, 25)
      : fdFilesResult.lines;

    // Parse rg output lines — format is filepath:linenum:content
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
      const scopeNote = isHomePath ? " in ~/Desktop, ~/Documents, ~/Downloads" : "";
      const truncNote = rgTimedOut ? " — partial, narrow path for more" : "";
      sections.push(
        `── Content matches (${contentByFile.size} files${scopeNote}, max_count: ${maxCount} per file${truncNote}) ──`
      );
      let shown = 0;
      for (const [filePath, matches] of contentByFile) {
        if (shown >= 20) {
          sections.push(`  ... and ${contentByFile.size - shown} more files`);
          break;
        }
        sections.push(short(filePath));
        for (const m of matches) sections.push(m);
        shown++;
      }
    }

    if (sections.length === 0) {
      sections.push("No results found.");
    }

    const elapsed = Date.now() - startTime;
    sections.push(`\n(${elapsed}ms)`);

    console.log(
      `[search] Done in ${elapsed}ms: ${folders.length} folders, ${files.length} files, ${contentByFile.size} content files`
    );

    return {
      content: [{ type: "text" as const, text: sections.join("\n") }],
      details: undefined,
    };
  },
};
