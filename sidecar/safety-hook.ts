/**
 * safety-hook.ts — PreToolUse hook for ivi
 *
 * Blocks dangerous Bash commands before cli.js executes them.
 * Receives tool input on stdin, returns decision on stdout.
 *
 * Same rules as the old Pi SDK beforeToolCall, now as a Claude Code hook.
 */

const input = JSON.parse(await Bun.stdin.text());
const cmd: string = input.tool_input?.command || "";

const blocks: [RegExp, string][] = [
  [/\bsudo\b/, "sudo is blocked for safety"],
  [/\/System\b.*\b(rm|mv|cp|chmod|chown|ln|install)\b/, "modifying /System is blocked"],
  [/\brm\b/, "rm is blocked. Use mv <file> ~/.Trash/ instead"],
  [/\b(pip3?|brew|npm|npx|cargo|gem)\b.*\binstall\b/, "Package installation is forbidden."],
  [/\bpython3?\s+-m\s+(venv|pip)\b/, "Python venv/pip operations are forbidden."],
];

for (const [pattern, reason] of blocks) {
  if (pattern.test(cmd)) {
    console.log(JSON.stringify({
      hookSpecificOutput: {
        hookEventName: "PreToolUse",
        permissionDecision: "deny",
        permissionDecisionReason: reason,
      },
    }));
    process.exit(0);
  }
}

// Allow — no output needed, exit 0 means proceed
process.exit(0);
