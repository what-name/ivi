/**
 * ivi thinking tool — internal reasoning scratchpad
 *
 * No-op tool that gives the model a place to reason without
 * outputting tokens to the user. The model's regular text output
 * goes to the user; thinking tool content stays invisible.
 *
 * Based on Anthropic's research showing 54% improvement on
 * complex agentic tasks with think tool + system prompt instructions.
 * The tool itself is trivial — the prompting is what matters.
 *
 * Reference: https://www.anthropic.com/engineering/claude-think-tool
 */

import { Type } from "@sinclair/typebox";
import type { ToolDefinition } from "@mariozechner/pi-coding-agent";

const ThinkParams = Type.Object({
  thought: Type.String({
    description:
      "Your reasoning, analysis, and planning.",
  }),
});

export const thinkTool: ToolDefinition<typeof ThinkParams> = {
  name: "thinking",
  label: "Thinking",
  description:
    "Your reasoning step. Call this before responding and after receiving tool results to prepare your best response.",
  promptSnippet: `thinking: Your internal reasoning step.
- Call FIRST on every turn before any other tool or text
- Call again after receiving tool results to process them
- Plan your approach before acting
- Analyze and synthesize tool results
- Decide what information the user actually needs vs what you can skip
- Work through multi-step problems

No length constraints. Be as thorough as you need.`,
  parameters: ThinkParams,
  async execute(_toolCallId, _params, _signal, _onUpdate, _ctx) {
    // No-op. The value is in the model generating the thought tokens,
    // which persist in context as working memory for subsequent turns.
    return {
      content: [{ type: "text", text: "ok" }],
      details: undefined,
    };
  },
};
