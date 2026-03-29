/**
 * Smoke test: verify cli.js session slug algorithm hasn't changed.
 *
 * Run after every @anthropic-ai/claude-agent-sdk version bump:
 *   bun run sidecar/test-session-slug.ts
 *
 * NOTE: Cannot run from inside a Claude Code session (cli.js singleton lock).
 * Run from a plain terminal, or from the ivi sidecar context.
 */

import { spawn } from "child_process";
import { createInterface } from "readline";
import {
  existsSync,
  readdirSync,
  rmSync,
  mkdirSync,
  realpathSync,
} from "fs";
import { resolve, dirname, join } from "path";
import { homedir } from "os";

const CLI_PATH = resolve(
  dirname(import.meta.path),
  "node_modules/@anthropic-ai/claude-agent-sdk/cli.js",
);

// Use /tmp — simple, predictable. realpathSync resolves macOS /tmp → /private/tmp
const testDir = "/tmp/ivi-slug-test";
rmSync(testDir, { recursive: true, force: true });
mkdirSync(testDir, { recursive: true });
const resolvedTestDir = realpathSync(testDir);
const expectedSlug = resolvedTestDir.replace(/[^a-zA-Z0-9]/g, "-");
const expectedSlugDir = join(homedir(), ".claude", "projects", expectedSlug);

console.log("Test cwd:     ", resolvedTestDir);
console.log("Expected slug:", expectedSlug);
console.log("Expected dir: ", expectedSlugDir);

// Clean up any leftover slug dir from a previous run
rmSync(expectedSlugDir, { recursive: true, force: true });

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
    "--input-format",
    "stream-json",
    "--output-format",
    "stream-json",
    "--verbose",
    "--dangerously-skip-permissions",
    "--settings",
    JSON.stringify({ cleanupPeriodDays: 9999 }),
  ],
  {
    cwd: resolvedTestDir,
    env: { ...process.env },
    stdio: ["pipe", "pipe", "pipe"],
  },
);

// Log stderr
const stderrRL = createInterface({ input: proc.stderr! });
stderrRL.on("line", (line) => console.log("[stderr]", line));

proc.on("exit", (code) => {
  console.log("[process] exited with code", code);
  if (!verified) {
    console.error("\nFAIL: cli.js exited before producing a result");
    cleanup(1);
  }
});

const rl = createInterface({ input: proc.stdout! });
let sessionId = "";
let verified = false;

rl.on("line", (line) => {
  try {
    const msg = JSON.parse(line);

    // Skip hook events
    if (msg.type === "system" && msg.subtype === "init") {
      sessionId = msg.session_id || "";
      console.log("CLI ready, session:", sessionId);

      proc.stdin!.write(
        JSON.stringify({ type: "user_message", content: "say ok" }) + "\n",
      );
    }

    if (msg.type === "result") {
      setTimeout(() => verify(), 500);
    }
  } catch {
    // ignore non-JSON
  }
});

const timeout = setTimeout(() => {
  console.error("\nFAIL: Timeout after 60s");
  console.error(
    "If running inside Claude Code, this is expected (singleton lock).",
  );
  console.error("Run from a plain terminal instead.");
  cleanup(1);
}, 60_000);

function verify() {
  verified = true;
  clearTimeout(timeout);

  if (!existsSync(expectedSlugDir)) {
    console.error("\nFAIL: Expected slug directory does not exist!");
    console.error("     ", expectedSlugDir);

    // Help debug: show any matching dirs
    const projectsDir = join(homedir(), ".claude", "projects");
    if (existsSync(projectsDir)) {
      const dirs = readdirSync(projectsDir).filter((d) =>
        d.includes("ivi-slug-test"),
      );
      if (dirs.length > 0) {
        console.error("  Found slug-test dirs:", dirs);
      } else {
        console.error("  No slug-test dirs found — slug algorithm may have changed");
      }
    }
    cleanup(1);
    return;
  }

  const files = readdirSync(expectedSlugDir);
  const jsonl = files.find((f) => f.endsWith(".jsonl"));
  if (!jsonl) {
    console.error("\nFAIL: Slug directory exists but no JSONL files");
    cleanup(1);
    return;
  }

  console.log("\nPASS: Session JSONL landed in expected slug directory");
  console.log("  File:", jsonl);
  cleanup(0);
}

function cleanup(code: number) {
  proc.kill("SIGTERM");
  try { rmSync(testDir, { recursive: true }); } catch {}
  try { rmSync(expectedSlugDir, { recursive: true }); } catch {}
  process.exit(code);
}
