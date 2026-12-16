import { test } from "node:test";
import assert from "node:assert/strict";
import { launcherResults } from "../app/foundry/launcher-commands.ts";
import { hashForProgress } from "../app/foundry/story/story-hash.ts";
import { toolBeat, toolExamples } from "../app/foundry/story/tools-motion.ts";

test("the launcher opens each example at its own story stop", () => {
  for (const [example, id] of [["clip", "clipboard"], [" PNG ", "convert"], ["hello", "translation"], [";thx", "snippets"]]) {
    const { results } = launcherResults(example);
    assert.deepEqual(results.map(result => result.id), [id]);
  }
  const { results } = launcherResults("");
  assert.ok(results.length > 1);
  for (const { id, target } of results) {
    assert.equal(hashForProgress(target.progress), target.section);
    if (target.section === "#tools") assert.equal(toolExamples[toolBeat(target.progress).selected].id, id);
  }
});

test("expressions show only the copy action and unmatched input has no action", () => {
  const { results, answer } = launcherResults("24 × 18");
  assert.equal(answer, "432");
  assert.deepEqual(results.map(result => result.id), ["calculator"]);
  assert.deepEqual(launcherResults("nothing here"), { results: [], answer: null });
});
