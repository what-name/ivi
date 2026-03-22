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
      "Your internal reasoning. Not shown to the user. Use this to plan, analyze, reflect on tool results, or work through complex problems before responding.",
  }),
});

export const thinkTool: ToolDefinition<typeof ThinkParams> = {
  name: "thinking",
  label: "Thinking",
  description:
    "Use this tool to think through problems step-by-step before responding. Your thinking is not shown to the user, it's only visible to you.",
  promptSnippet: `thinking: Internal reasoning scratchpad. Use this to:
- Plan your approach before acting
- Analyze and synthesize tool results (search results, file contents, command output)
- Decide what information the user actually needs vs what you can skip
- Work through multi-step problems

No length constraints on thinking. Be as thorough as you need.`,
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
