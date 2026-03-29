/**
 * Smoke test: verify cli.js sessions land in ~/.ivi/sessions/ via symlink.
 *
 * Run after every @anthropic-ai/claude-agent-sdk version bump.
 * Requires ivi to be running (tests through the real sidecar).
 *
 *   bun ~/Desktop/Files/AI/ivi/sidecar/test-session-slug.ts
 */

import { existsSync, lstatSync, readlinkSync, readdirSync } from "fs";
import { join, resolve } from "path";
import { homedir } from "os";

const home = homedir();
const sessionsDir = join(home, ".ivi", "sessions");
const cwd = resolve(join(home, ".ivi"));
const slug = cwd.replace(/[^a-zA-Z0-9]/g, "-");
const slugDir = join(home, ".claude", "projects", slug);

let passed = 0;
let failed = 0;

function test(name: string, fn: () => void) {
  try {
    fn();
    console.log(`  PASS  ${name}`);
    passed++;
  } catch (e: any) {
    console.error(`  FAIL  ${name}: ${e.message}`);
    failed++;
  }
}

function assert(condition: boolean, msg: string) {
  if (!condition) throw new Error(msg);
}

console.log("\n--- Session slug smoke test ---\n");
console.log("Slug dir: ", slugDir);
console.log("Target:   ", sessionsDir);
console.log("");

// Test 1: slug dir exists
test("slug directory exists", () => {
  assert(existsSync(slugDir), `${slugDir} does not exist`);
});

// Test 2: slug dir is a symlink
test("slug directory is a symlink", () => {
  const stat = lstatSync(slugDir);
  assert(stat.isSymbolicLink(), `${slugDir} is a ${stat.isDirectory() ? "real directory" : "file"}, not a symlink`);
});

// Test 3: symlink points to ~/.ivi/sessions/
test("symlink points to ~/.ivi/sessions/", () => {
  const target = resolve(readlinkSync(slugDir));
  assert(
    target === resolve(sessionsDir),
    `points to ${target}, expected ${resolve(sessionsDir)}`,
  );
});

// Test 4: sessions directory has JSONL files
test("sessions directory contains JSONL files", () => {
  const files = readdirSync(sessionsDir).filter((f) => f.endsWith(".jsonl"));
  assert(files.length > 0, "no JSONL files found");
  console.log(`         (${files.length} session files)`);
});

// Test 5: send a message and verify new session appears (requires running sidecar)
const sidecarTest = async () => {
  console.log("\n  ...  sending test message to sidecar");
  try {
    const res = await fetch("http://localhost:52945/message", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ content: "say ok" }),
    });
    const text = await res.text();

    // Extract session_id from metrics event
    const metricsLine = text.split("\n").find((l) => l.includes('"session_id"'));
    if (!metricsLine) {
      console.error("  FAIL  session created in ~/.ivi/sessions/: no metrics in response");
      failed++;
      return;
    }
    const match = metricsLine.match(/"session_id":"([^"]+)"/);
    if (!match) {
      console.error("  FAIL  session created in ~/.ivi/sessions/: couldn't parse session_id");
      failed++;
      return;
    }

    const sessionId = match[1];
    const sessionFile = join(sessionsDir, `${sessionId}.jsonl`);

    // Give cli.js a moment to flush
    await new Promise((r) => setTimeout(r, 500));

    if (existsSync(sessionFile)) {
      console.log(`  PASS  session created in ~/.ivi/sessions/`);
      console.log(`         (${sessionId}.jsonl)`);
      passed++;
    } else {
      console.error(`  FAIL  session created in ~/.ivi/sessions/: ${sessionId}.jsonl not found`);
      console.error(`         Check ~/.claude/projects/ for unexpected new directories`);
      failed++;
    }
  } catch (e: any) {
    if (e.code === "ECONNREFUSED" || e.message?.includes("ECONNREFUSED")) {
      console.log("  SKIP  sidecar not running — start ivi and re-run to test live session creation");
    } else {
      console.error(`  FAIL  sidecar test: ${e.message}`);
      failed++;
    }
  }
};

await sidecarTest();

console.log(`\n--- ${passed} passed, ${failed} failed ---\n`);
process.exit(failed > 0 ? 1 : 0);
