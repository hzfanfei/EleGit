import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import path from "node:path";
import { PassThrough } from "node:stream";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";
import {
  AcpChannel,
  CALL_TURN_NOTE,
  DEFAULT_ACP_MODEL,
  acpModelId,
  setCursorModelPreference,
  acpPromptTimeoutMs,
  claudeConfiguredModel,
  claudeCodeCurrentModel,
  acpActivityLabelFromFsRead,
  acpActivityLabelFromUpdate,
  pushAcpToolActivity,
  toolLogSettled,
  acpVisibleTextFromUpdate,
  applyAcpEnginePreference,
  acpEnginePreference,
  setAcpEnginePreferences,
  sanitizeAcpUserVisibleText,
  buildAcpPrompt,
  acpPromptBlocks,
  questionWithImages,
  buildBookAcpPrompt,
  createSessionStore,
  sanitizeAcpEngine,
  codexModelFromConfigText,
  resolveCodexAgentCommand,
  setCodexModelPreference,
  setCodexModelOptions,
  codexOptionsFor,
  pickCursorVersionName,
  claudeCodeSessionOptions,
  preferredAcpModeIds,
  selectPermissionOption,
} from "../src/acp.js";
import { envWithNodeOnPath, whichSync } from "../src/which.js";

const fakeAcp = path.join(path.dirname(fileURLToPath(import.meta.url)), "fixtures", "fake-acp.js");

describe("pickCursorVersionName", () => {
  it("uses the newest dated build and skips names the launcher ignores", () => {
    assert.equal(
      pickCursorVersionName([
        "2026.05.24-dda726e",
        "2026.06.19-20-24-33-653a7fb",
        "2026.04.30-4edb302",
      ]),
      "2026.05.24-dda726e",
    );
  });
});

describe("sanitizeAcpEngine", () => {
  it("accepts claude, cursor, and codex", () => {
    assert.equal(sanitizeAcpEngine("claude"), "claude");
    assert.equal(sanitizeAcpEngine("Cursor"), "cursor");
    assert.equal(sanitizeAcpEngine("Codex"), "codex");
    assert.equal(sanitizeAcpEngine("other"), null);
    assert.equal(applyAcpEnginePreference("cursor"), "cursor");
    assert.equal(process.env.WENXIANG_ACP_ENGINE, "cursor");
    applyAcpEnginePreference("claude");
  });
});

describe("setAcpEnginePreferences", () => {
  it("keeps book and repo engines independent", () => {
    setAcpEnginePreferences({ book: "cursor", repo: "claude" });
    assert.equal(acpEnginePreference("book"), "cursor");
    assert.equal(acpEnginePreference("repo"), "claude");
    setAcpEnginePreferences({ book: "claude", repo: "claude" });
  });
});

describe("claudeCodeSessionOptions", () => {
  it("keeps user settings and turns superpowers off", () => {
    const options = claudeCodeSessionOptions("MiniMax-M3");
    assert.deepEqual(options.settingSources, ["user"]);
    assert.equal(options.settings.enabledPlugins["superpowers@claude-plugins-official"], false);
    assert.equal(options.permissionMode, "ask");
    assert.equal(options.tools, undefined);
    assert.equal(options.skills, undefined);
  });

  it("limits book sessions to read and search", () => {
    const options = claudeCodeSessionOptions("MiniMax-M3", { readOnly: true });
    assert.deepEqual(options.tools, ["Read", "Grep", "Glob"]);
    assert.deepEqual(options.skills, []);
    assert.equal(options.settings.disableBundledSkills, true);
    for (const id of [
      "superpowers@claude-plugins-official",
      "playwright@claude-plugins-official",
      "frontend-design@claude-plugins-official",
      "code-review@claude-plugins-official",
    ]) {
      assert.equal(options.settings.enabledPlugins[id], false);
    }
  });
});

describe("acpPromptTimeoutMs", () => {
  it("defaults to 15 minutes", () => {
    assert.equal(acpPromptTimeoutMs({}), 15 * 60 * 1000);
    assert.equal(acpPromptTimeoutMs({ WENXIANG_ACP_PROMPT_TIMEOUT_MS: "600000" }), 600_000);
  });
});

describe("acpModelId", () => {
  it("follows the Claude settings model", () => {
    const prevEngine = process.env.WENXIANG_ACP_ENGINE;
    const prevClaude = process.env.WENXIANG_CLAUDE_MODEL;
    const prevAcpModel = process.env.WENXIANG_ACP_MODEL;
    delete process.env.WENXIANG_CLAUDE_MODEL;
    delete process.env.WENXIANG_ACP_MODEL;
    process.env.WENXIANG_ACP_ENGINE = "claude";
    const settings = { env: { ANTHROPIC_MODEL: "mimo-v2.6-flash", ANTHROPIC_AUTH_TOKEN: "secret" } };
    try {
      assert.equal(claudeConfiguredModel(settings), "mimo-v2.6-flash");
      assert.equal(claudeCodeCurrentModel(settings), "mimo-v2.6-flash");
      assert.equal(
        claudeCodeCurrentModel({ model: "claude-sonnet-4-6", env: { ANTHROPIC_MODEL: "MiniMax-M3" } }),
        "MiniMax-M3",
      );
      assert.equal(claudeCodeCurrentModel({ model: "claude-sonnet-4-6" }), "claude-sonnet-4-6");
      assert.equal(claudeCodeCurrentModel({}), "MiniMax-M3");
      process.env.WENXIANG_ACP_MODEL = "grok-4.7-high-fast";
      assert.equal(claudeCodeCurrentModel(settings), "mimo-v2.6-flash");
      assert.equal(acpModelId(process.env, settings), "grok-4.7-high-fast");
      delete process.env.WENXIANG_ACP_MODEL;
      process.env.WENXIANG_CLAUDE_MODEL = "MiniMax-M3";
      assert.equal(acpModelId(process.env, settings), "MiniMax-M3");
    } finally {
      if (prevEngine !== undefined) process.env.WENXIANG_ACP_ENGINE = prevEngine;
      else delete process.env.WENXIANG_ACP_ENGINE;
      if (prevClaude !== undefined) process.env.WENXIANG_CLAUDE_MODEL = prevClaude;
      else delete process.env.WENXIANG_CLAUDE_MODEL;
      if (prevAcpModel !== undefined) process.env.WENXIANG_ACP_MODEL = prevAcpModel;
      else delete process.env.WENXIANG_ACP_MODEL;
    }
  });

  it("defaults to grok-4.7-high-fast for cursor engine", () => {
    const prev = process.env.WENXIANG_CURSOR_MODEL;
    const prev2 = process.env.CURSOR_MODEL;
    const prevEngine = process.env.WENXIANG_ACP_ENGINE;
    const prevAcpModel = process.env.WENXIANG_ACP_MODEL;
    delete process.env.WENXIANG_CURSOR_MODEL;
    delete process.env.CURSOR_MODEL;
    delete process.env.WENXIANG_ACP_MODEL;
    process.env.WENXIANG_ACP_ENGINE = "cursor";
    setCursorModelPreference("");
    try {
      assert.equal(acpModelId(), "grok-4.7-high-fast");
      assert.equal(DEFAULT_ACP_MODEL, "grok-4.7-high-fast");
      setCursorModelPreference("composer-2.5-fast");
      assert.equal(acpModelId(), "composer-2.5-fast");
      setCursorModelPreference("gpt-5.6-sol-high");
      assert.equal(acpModelId(), "gpt-5.6-sol-high");
      setCursorModelPreference("claude-opus-5-5-high");
      assert.equal(acpModelId(), "claude-opus-5-5-high");
      setCursorModelPreference("nope");
      assert.equal(acpModelId(), "grok-4.7-high-fast");
    } finally {
      setCursorModelPreference("");
      if (prev !== undefined) process.env.WENXIANG_CURSOR_MODEL = prev;
      if (prev2 !== undefined) process.env.CURSOR_MODEL = prev2;
      if (prevEngine !== undefined) process.env.WENXIANG_ACP_ENGINE = prevEngine;
      else delete process.env.WENXIANG_ACP_ENGINE;
      if (prevAcpModel !== undefined) process.env.WENXIANG_ACP_MODEL = prevAcpModel;
    }
  });

  it("keeps a Cursor model pin off the Codex engine", () => {
    const prevEngine = process.env.WENXIANG_ACP_ENGINE;
    const prevAcpModel = process.env.WENXIANG_ACP_MODEL;
    const prevCodex = process.env.WENXIANG_CODEX_MODEL;
    process.env.WENXIANG_ACP_ENGINE = "codex";
    process.env.WENXIANG_ACP_MODEL = "grok-4.7-high-fast";
    process.env.WENXIANG_CODEX_MODEL = "k3.1-pro-highspeed";
    try {
      assert.equal(acpModelId(), "k3.1-pro-highspeed");
      delete process.env.WENXIANG_CODEX_MODEL;
      assert.notEqual(acpModelId(), "grok-4.7-high-fast");
    } finally {
      if (prevEngine !== undefined) process.env.WENXIANG_ACP_ENGINE = prevEngine;
      else delete process.env.WENXIANG_ACP_ENGINE;
      if (prevAcpModel !== undefined) process.env.WENXIANG_ACP_MODEL = prevAcpModel;
      else delete process.env.WENXIANG_ACP_MODEL;
      if (prevCodex !== undefined) process.env.WENXIANG_CODEX_MODEL = prevCodex;
      else delete process.env.WENXIANG_CODEX_MODEL;
    }
  });
});

describe("whichSync", () => {
  it("resolves node from PATH on this machine", () => {
    const found = whichSync("node");
    assert.ok(found);
    assert.match(found, /node/i);
  });

  it("keeps PATH aligned when the environment was copied from Windows Path", () => {
    const next = envWithNodeOnPath({ Path: "C:\\custom-bin" });
    assert.match(String(next.PATH || ""), /custom-bin/i);
    if (process.platform === "win32") assert.equal(next.PATH, next.Path);
  });
});

describe("resolveCodexAgentCommand", () => {
  it("points at the installed adapter and the local Codex binary", () => {
    const command = resolveCodexAgentCommand();
    assert.ok(command);
    assert.equal(command.provider, "codex");
    assert.match(command.args[0], /codex-acp[\\/]dist[\\/]index\.js$/);
    assert.match(command.codexPath, /codex\.exe$/i);
  });
});

describe("codexModelFromConfigText", () => {
  it("reads the model line and ignores provider secrets", () => {
    const text = [
      'model = "k3.1-pro-highspeed"',
      "model_provider = \"custom\"",
      "[model_providers.custom]",
      'experimental_bearer_token = "sk-secret"',
    ].join("\n");
    assert.equal(codexModelFromConfigText(text), "k3.1-pro-highspeed");
    assert.equal(codexModelFromConfigText("model_provider = \"custom\"\n"), "");
  });
});

describe("preferredAcpModeIds", () => {
  it("picks each engine's write mode first and never a write mode for read", () => {
    assert.deepEqual(preferredAcpModeIds(true, true), ["bypassPermissions", "acceptEdits"]);
    assert.equal(preferredAcpModeIds(true, false)[0], "agent");
    assert.deepEqual(preferredAcpModeIds(false, false, "codex"), ["read-only"]);
    assert.equal(preferredAcpModeIds(true, false, "codex")[0], "agent-full-access");
    for (const claude of [true, false]) {
      const read = preferredAcpModeIds(false, claude);
      assert.deepEqual(read, ["ask"]);
      assert.equal(read.includes("plan"), false);
      assert.equal(read.some((id) => /dontAsk|bypass|agent|accept/i.test(id)), false);
    }
  });
});

describe("selectPermissionOption", () => {
  it("rejects write/edit tools and allows reads", () => {
    const options = [
      { optionId: "allow-once" },
      { optionId: "reject-once" },
    ];
    assert.equal(
      selectPermissionOption({ toolCall: { kind: "edit", title: "Write file" }, options }),
      "reject-once",
    );
    assert.equal(
      selectPermissionOption({ toolCall: { kind: "read", title: "Read file" }, options }),
      "allow-once",
    );
  });

  it("agent mode allows every tool, preferring allow-always", () => {
    const options = [
      { optionId: "allow-once" },
      { optionId: "allow-always" },
      { optionId: "reject-once" },
    ];
    assert.equal(
      selectPermissionOption(
        { toolCall: { kind: "edit", title: "Write file" }, options },
        { agentMode: true },
      ),
      "allow-always",
    );
    assert.equal(
      selectPermissionOption(
        { toolCall: { kind: "delete", title: "Remove file" }, options: [{ optionId: "allow-once" }, { optionId: "reject-once" }] },
        { agentMode: true },
      ),
      "allow-once",
    );
    assert.equal(
      selectPermissionOption(
        { toolCall: { kind: "edit", title: "Write file" }, options: [{ optionId: "reject-once" }] },
        { agentMode: true },
      ),
      "allow-always",
    );
  });
});

describe("acpActivityLabelFromUpdate", () => {
  it("describes tool and read activity without leaking thought text", () => {
    assert.equal(
      acpActivityLabelFromUpdate({
        sessionUpdate: "tool_call_update",
        toolCall: { title: "Grep", kind: "search" },
      }),
      "搜索·Grep",
    );
    assert.equal(
      acpActivityLabelFromUpdate({
        sessionUpdate: "tool_call",
        title: "Read chat_page.dart",
        path: "app/lib/screens/chat_page.dart",
      }),
      "读·chat_page.dart",
    );
    assert.equal(
      acpActivityLabelFromUpdate({
        sessionUpdate: "tool_call_update",
      }),
      "",
    );
    assert.equal(
      acpActivityLabelFromUpdate({
        sessionUpdate: "agent_thought_chunk",
        content: { type: "text", text: "secret plan" },
      }),
      "",
    );
    assert.equal(acpActivityLabelFromFsRead("src/acp.js"), "读·acp.js");
  });
});

describe("pushAcpToolActivity", () => {
  it("shows the tool name, command, a short output, and the thought text", () => {
    const log = { items: [] };
    const started = pushAcpToolActivity(log, {
      sessionUpdate: "tool_call",
      toolCallId: "sh1",
      title: "Shell",
      kind: "execute",
      rawInput: { command: "npm test" },
    });
    assert.match(started, /跑脚本/);
    assert.match(started, /npm test/);
    assert.match(started, /跑着/);

    const done = pushAcpToolActivity(log, {
      sessionUpdate: "tool_call_update",
      toolCallId: "sh1",
      status: "completed",
      rawOutput: { exitCode: 0, stdout: "3 passed\nsecond line\nthird line should drop" },
    });
    assert.match(done, /npm test/);
    assert.match(done, /second line/);
    assert.match(done, /third line/);
    assert.doesNotMatch(done, /3 passed/);
    assert.equal(log.items.length, 1);
    assert.equal(log.items[0].running, false);
    assert.equal(toolLogSettled(log), true);

    const searched = pushAcpToolActivity(log, {
      sessionUpdate: "tool_call",
      toolCallId: "g1",
      title: "Grep",
      kind: "search",
      rawInput: { pattern: "acpActivity", path: "server/src/acp.js" },
    });
    assert.match(searched, /Grep/);
    assert.match(searched, /acpActivity/);
    const counted = pushAcpToolActivity(log, {
      sessionUpdate: "tool_call_update",
      toolCallId: "g1",
      rawOutput: { totalMatches: 4 },
    });
    assert.match(counted, /4 处/);

    assert.doesNotMatch(counted, /secret plan/);

    const thought = pushAcpToolActivity(log, {
      sessionUpdate: "agent_thought_chunk",
      content: { type: "text", text: "先看登录" },
    });
    assert.match(thought, /思考/);
    assert.match(thought, /先看登录/);
    assert.match(thought, /npm test/);
    const continued = pushAcpToolActivity(log, {
      sessionUpdate: "agent_thought_chunk",
      content: { type: "text", text: "页" },
    });
    assert.match(continued, /先看登录页/);
    assert.equal(log.items.filter((entry) => entry.id === "thought").length, 1);

    const replaced = pushAcpToolActivity(log, {
      sessionUpdate: "agent_thought",
      content: { type: "text", text: "先看登录页，再对会话" },
    });
    assert.match(replaced, /先看登录页，再对会话/);
    assert.doesNotMatch(replaced, /先看登录页先看登录页/);
  });

  it("keeps a running script ahead of later thoughts and shows how long it has run", () => {
    const log = { items: [] };
    pushAcpToolActivity(log, {
      sessionUpdate: "tool_call",
      toolCallId: "sh2",
      title: "Run checks",
      kind: "execute",
      rawInput: { command: "node scripts/build-android.mjs" },
    });
    log.items[0].startedAt = Date.now() - 12_000;
    const shown = pushAcpToolActivity(log, {
      sessionUpdate: "agent_thought_chunk",
      content: { type: "text", text: "等打包" },
    });
    const blocks = shown.trim().split(/\n\n/);
    assert.match(blocks.at(-1), /跑脚本/);
    assert.match(blocks.at(-1), /已跑 12 秒/);
    assert.match(blocks.at(-1), /build-android\.mjs/);
    assert.match(shown, /思考/);
    assert.equal(log.items.at(-1).id, "sh2");

    const done = pushAcpToolActivity(log, {
      sessionUpdate: "tool_call_update",
      toolCallId: "sh2",
      status: "completed",
      rawOutput: { exitCode: 0, stdout: "OK" },
    });
    assert.match(done, /OK/);
    assert.doesNotMatch(done, /已跑/);
    assert.equal(log.items.find((entry) => entry.id === "sh2").running, false);
  });

  it("stops the script timer when the result includes an exit code", () => {
    const log = { items: [] };
    pushAcpToolActivity(log, {
      sessionUpdate: "tool_call",
      toolCallId: "sh3",
      title: "Shell",
      kind: "execute",
      rawInput: { command: "node scripts/restart-companion.mjs" },
    });
    const done = pushAcpToolActivity(log, {
      sessionUpdate: "tool_call_update",
      toolCallId: "sh3",
      rawOutput: { exitCode: 0, stdout: "stopped companion on :8787" },
    });
    assert.match(done, /stopped companion/);
    assert.doesNotMatch(done, /已跑/);
    assert.equal(log.items[0].running, false);
  });

  it("keeps the thought block when older tools fall off the log", () => {
    const log = { items: [] };
    pushAcpToolActivity(log, {
      sessionUpdate: "agent_thought_chunk",
      content: { type: "text", text: "还在想范围" },
    });
    for (let i = 0; i < 6; i += 1) {
      pushAcpToolActivity(log, {
        sessionUpdate: "tool_call",
        toolCallId: `t${i}`,
        title: "Read",
        kind: "read",
        rawInput: { path: `file-${i}.txt` },
      });
    }
    assert.equal(log.items.length, 4);
    assert.equal(log.items.some((entry) => entry.id === "thought"), true);
    const shown = pushAcpToolActivity(log, {
      sessionUpdate: "agent_thought_chunk",
      content: { type: "text", text: "，看文件" },
    });
    assert.match(shown, /还在想范围，看文件/);
  });
});

describe("acpVisibleTextFromUpdate", () => {
  it("preserves chunk-ending whitespace and standalone paragraph breaks", () => {
    const chunks = ["正在打包。", "\r\n\r\n", "===TASK_", "COMPLETED===\n", "已完成。  "];
    const answer = chunks.map((text) => acpVisibleTextFromUpdate({
      sessionUpdate: "agent_message_chunk",
      content: { type: "text", text },
    })).join("");
    assert.equal(answer, chunks.join(""));
    assert.equal(sanitizeAcpUserVisibleText("code  \n"), "code  \n");
  });
  it("forwards agent answer chunks only, not reasoning", () => {
    assert.equal(
      acpVisibleTextFromUpdate({
        sessionUpdate: "agent_message_chunk",
        content: { type: "text", text: "答案" },
      }),
      "答案",
    );
    assert.equal(
      acpVisibleTextFromUpdate({
        sessionUpdate: "agent_thought_chunk",
        content: { type: "text", text: "正在读 INDEX" },
      }),
      "",
    );
    assert.equal(
      acpVisibleTextFromUpdate({
        sessionUpdate: "agent_message",
        content: [{ type: "text", text: "整段" }],
      }),
      "整段",
    );
  });

  it("drops Claude Code auto-mode billing notices", () => {
    const notice =
      "We're changing auto mode to no longer charge for classifier requests in Claude Code. " +
      "However, this session isn't eligible because your requests go through api.minimaxi.com. " +
      "To fix it and access the new version of auto mode, ask your gateway to implement: " +
      "https://code.claude.com/docs/en/auto-mode-classifier-billing";
    assert.equal(sanitizeAcpUserVisibleText(notice), "");
    assert.equal(
      acpVisibleTextFromUpdate({
        sessionUpdate: "agent_message_chunk",
        content: { type: "text", text: notice },
      }),
      "",
    );
    assert.equal(
      sanitizeAcpUserVisibleText("正文。\n\nWe're changing auto mode to no longer charge for classifier requests."),
      "正文。",
    );
  });
});

describe("buildBookAcpPrompt", () => {
  it("includes book context and question", () => {
    const prompt = buildBookAcpPrompt({
      question: "主角是谁？",
      bookContext: "Book title: 样例书\nUnpacked EPUB directory: /tmp/book",
      seedHistory: false,
    });
    assert.match(prompt, /问象·问书/);
    assert.match(prompt, /样例书/);
    assert.match(prompt, /主角是谁/);
    assert.match(prompt, /本题作答/);
  });

  it("does not tell the agent how to search files", () => {
    const book = buildBookAcpPrompt({
      question: "这本书讲啥",
      bookContext: "Book title: 样例书",
      currentChapter: "第三章",
    });
    assert.doesNotMatch(book, /read INDEX\.md/i);
    assert.doesNotMatch(book, /open the matching file/i);
    assert.doesNotMatch(book, /chapters\/\*\.md, then answer/i);
    const repo = buildAcpPrompt({
      question: "最近在做什么",
      githubContext: "Repository: hzfanfei/fwechat",
    });
    assert.doesNotMatch(repo, /read the checkout and answer/i);
    assert.match(repo, /ask mode/);
    const agent = buildAcpPrompt({
      question: "把 README 标题改掉",
      agentMode: true,
    });
    assert.match(agent, /agent mode/);
    assert.doesNotMatch(agent, /Do not edit files/);
    const downloads = buildAcpPrompt({
      question: "把安装包发到手机",
      agentMode: true,
      staticFiles: {
        dir: "C:\\问象\\static",
        linkTemplate: "https://example.ngrok.dev/files/<path>?token=abc",
      },
    });
    assert.match(downloads, /C:\\问象\\static/);
    assert.match(downloads, /files\/<path>\?token=abc/);
    assert.match(downloads, /Do not put secrets/);
  });
});

describe("buildAcpPrompt", () => {
  it("seeds history only when reconnecting", () => {
    const history = [
      { role: "user", content: "仓库叫什么" },
      { role: "assistant", content: "fwechat" },
    ];
    const seeded = buildAcpPrompt({
      question: "再说一遍",
      history,
      githubContext: "Repository: hzfanfei/fwechat",
      seedHistory: true,
    });
    assert.match(seeded, /Prior conversation/);
    assert.match(seeded, /fwechat/);
    const live = buildAcpPrompt({
      question: "再说一遍",
      history,
      githubContext: "Repository: hzfanfei/fwechat",
      seedHistory: false,
    });
    assert.doesNotMatch(live, /Prior conversation/);
    assert.match(live, /再说一遍/);
  });

  it("marks attached images in seeded history and the prompt blocks", () => {
    const imageId = "ab".repeat(16);
    const seeded = buildAcpPrompt({
      question: "这是什么报错",
      history: [
        { role: "user", content: "", images: [{ id: imageId }] },
        { role: "assistant", content: "像是空指针" },
      ],
      seedHistory: true,
    });
    assert.match(seeded, /User: （附图） \[附图1张\]/);
    assert.match(seeded, /这是什么报错/);
    const blocks = acpPromptBlocks("看图", [
      { mimeType: "image/png", data: "abc", path: "C:\\img.png" },
    ]);
    assert.equal(blocks[0].type, "text");
    assert.equal(blocks[1].type, "image");
    assert.equal(blocks[1].mimeType, "image/png");
    assert.equal(blocks[1].data, "abc");
    assert.match(questionWithImages("看图", blocks.slice(1).map((block) => ({
      ...block,
      path: "C:\\img.png",
    }))), /C:\\img.png/);
  });
});

describe("session store", () => {
  it("creates, lists, switches implicit chat, and closes without reuse", async () => {
    const store = createSessionStore({
      resolveCommand: () => ({
        id: "acp",
        path: process.execPath,
        args: [fakeAcp],
        mode: "ask",
        transport: "stdio",
      }),
      spawnImpl: spawn,
    });
    const first = store.create("hzfanfei", "fwechat");
    assert.equal(first.title, "新会话");
    assert.equal(first.active, true);
    const listed = store.list("hzfanfei", "fwechat");
    assert.equal(listed.sessions.length, 1);
    assert.equal(listed.activeSessionId, first.id);

    const implicit = store.resolveForChat("hzfanfei", "fwechat", "");
    assert.equal(implicit.id, first.id);

    const second = store.create("hzfanfei", "fwechat");
    assert.equal(store.list("hzfanfei", "fwechat").activeSessionId, second.id);
    assert.notEqual(second.id, first.id);

    const ephemeral = store.createEphemeral("hzfanfei", "fwechat");
    assert.notEqual(ephemeral.id, second.id);
    assert.equal(store.list("hzfanfei", "fwechat").activeSessionId, second.id);
    await store.close("hzfanfei", "fwechat", ephemeral.id);

    const closed = await store.close("hzfanfei", "fwechat", first.id);
    assert.equal(closed.closed, true);
    const recovered = store.resolveForChat("hzfanfei", "fwechat", first.id);
    assert.equal(recovered.id, first.id);
    assert.equal(store.resolveForChat("hzfanfei", "fwechat", second.id).id, second.id);
    const fresh = createSessionStore({
      resolveCommand: () => ({
        id: "acp",
        path: process.execPath,
        args: [fakeAcp],
        mode: "ask",
        transport: "stdio",
      }),
      spawnImpl: spawn,
    });
    const afterRestart = fresh.resolveForChat("hzfanfei", "fwechat", first.id);
    assert.ok(afterRestart.id);
    assert.equal(afterRestart.id, first.id);
  });

  it("warms one ACP process per phone chat", async () => {
    let spawns = 0;
    const store = createSessionStore({
      resolveCommand: () => ({
        id: "acp",
        path: process.execPath,
        args: [fakeAcp],
        mode: "ask",
        transport: "stdio",
      }),
      spawnImpl: (file, args, opts) => {
        spawns += 1;
        return spawn(file, args, opts);
      },
    });
    const cwd = process.cwd();
    const first = store.resolveForChat("hzfanfei", "fwechat", "");
    await store.prompt(first, {
      question: "hello",
      history: [],
      githubContext: "",
      cwd,
      onDelta: () => {},
    });
    const other = store.create("hzfanfei", "fwechat");
    await store.prompt(store.resolveForChat("hzfanfei", "fwechat", other.id), {
      question: "again",
      history: [],
      githubContext: "",
      cwd,
      onDelta: () => {},
    });
    assert.equal(spawns, 2);
    await store.prompt(first, {
      question: "third",
      history: [],
      githubContext: "",
      cwd,
      onDelta: () => {},
    });
    assert.equal(spawns, 2);
    await store.close("hzfanfei", "fwechat", first.id);
    await store.close("hzfanfei", "fwechat", other.id);
  });

  it("applies invalidation on the next turn without interrupting the current answer", async () => {
    let spawns = 0;
    const store = createSessionStore({
      resolveCommand: () => ({ id: "acp", path: process.execPath, args: [fakeAcp], transport: "stdio" }),
      spawnImpl: (file, args, opts) => {
        spawns += 1;
        return spawn(file, args, {
          ...opts,
          env: { ...opts.env, FAKE_ACP_PROGRESS: "text", FAKE_ACP_PROGRESS_GAP_MS: "30" },
        });
      },
    });
    const session = store.resolveForChat("owner", "repo", "");
    let invalidated = false;
    try {
      await store.prompt(session, {
        question: "first", cwd: process.cwd(),
        onDelta: () => {
          if (!invalidated) { invalidated = true; store.invalidateChannels(); }
        },
      });
      assert.equal(invalidated, true);
      assert.equal(spawns, 1);
      await store.prompt(session, { question: "second", cwd: process.cwd(), onDelta: () => {} });
      assert.equal(spawns, 2);
    } finally {
      await store.close("owner", "repo", session.id);
    }
  });

  it("starts a new channel after an engine switch, even if the old warm finishes late", async () => {
    let engine = "claude";
    let held = null;
    const store = createSessionStore({
      resolveCommand: () => ({
        id: engine,
        provider: engine,
        path: process.execPath,
        args: [fakeAcp],
        mode: "ask",
        transport: "stdio",
      }),
      spawnImpl: (file, args, opts) => {
        const child = spawn(file, args, opts);
        if (!held) {
          const stdout = child.stdout;
          const gate = new PassThrough();
          child.stdout = gate;
          held = () => stdout.pipe(gate);
        }
        return child;
      },
    });
    const cwd = process.cwd();
    store.resolveForChat("hzfanfei", "fwechat", "");
    const firstWarm = store.warmRepo("hzfanfei", "fwechat", cwd);
    await new Promise((resolve) => setTimeout(resolve, 30));
    engine = "cursor";
    await store.resetAllChannels();
    held?.();
    await firstWarm.catch(() => {});
    const second = await store.warmRepo("hzfanfei", "fwechat", cwd);
    assert.equal(second.reused, false);
    assert.equal(second.warmed, true);
    await store.resetAllChannels();
  });

  it("reseeds prior chat when the Claude process is recreated", async () => {
    const store = createSessionStore({
      resolveCommand: () => ({
        id: "acp",
        path: process.execPath,
        args: [fakeAcp],
        mode: "ask",
        transport: "stdio",
      }),
      spawnImpl: spawn,
    });
    const cwd = process.cwd();
    const history = [
      { role: "user", content: "仓库叫什么" },
      { role: "assistant", content: "fwechat" },
    ];
    const session = store.resolveForChat("hzfanfei", "fwechat", "");
    const first = [];
    await store.prompt(session, {
      question: "第一问",
      history,
      githubContext: "Repository: hzfanfei/fwechat",
      cwd,
      onDelta: (text) => first.push(text),
    });
    assert.match(first.join(""), /seeded/);
    assert.match(first.join(""), /persona:/);

    const second = [];
    await store.prompt(session, {
      question: "第二问",
      history: [
        ...history,
        { role: "user", content: "第一问" },
        { role: "assistant", content: "答过了" },
      ],
      githubContext: "Repository: hzfanfei/fwechat",
      cwd,
      onDelta: (text) => second.push(text),
    });
    assert.match(second.join(""), /followup/);
    assert.doesNotMatch(second.join(""), /seeded/);
    assert.doesNotMatch(second.join(""), /persona:/);

    await store.resetAllChannels();
    const restored = [];
    await store.prompt(session, {
      question: "重启后再问",
      history: [
        ...history,
        { role: "user", content: "第一问" },
        { role: "assistant", content: "答过了" },
      ],
      githubContext: "Repository: hzfanfei/fwechat",
      cwd,
      onDelta: (text) => restored.push(text),
    });
    assert.match(restored.join(""), /seeded/);
    assert.match(restored.join(""), /persona:/);
    await store.resetAllChannels();
  });

  it("sends the call note on every call turn, even after the text chat primed the thread", async () => {
    const store = createSessionStore({
      resolveCommand: () => ({
        id: "acp",
        path: process.execPath,
        args: [fakeAcp],
        mode: "ask",
        transport: "stdio",
      }),
      spawnImpl: spawn,
    });
    const cwd = process.cwd();
    const session = store.resolveForChat("hzfanfei", "fwechat", "");
    const turn = async (question, call) => {
      const out = [];
      await store.prompt(session, { question, cwd, turnNote: call ? CALL_TURN_NOTE : "", onDelta: (t) => out.push(t) });
      return out.join("");
    };
    assert.doesNotMatch(await turn("文字问", false), /spoken:/);
    const call = await turn("电话里问", true);
    assert.match(call, /spoken:/);
    assert.doesNotMatch(call, /persona:/);
    assert.match(await turn("电话里再问", true), /spoken:/);
    assert.doesNotMatch(await turn("回到文字", false), /spoken:/);
    await store.resetAllChannels();

    const fresh = store.resolveForChat("hzfanfei", "fwechat", "");
    const out = [];
    await store.prompt(fresh, { question: "一上来就打电话", cwd, turnNote: CALL_TURN_NOTE, onDelta: (t) => out.push(t) });
    assert.match(out.join(""), /persona:spoken:/);
    await store.resetAllChannels();
  });

  it("waits for the phone to answer ask_question", async () => {
    const store = createSessionStore({
      resolveCommand: () => ({
        id: "acp",
        path: process.execPath,
        args: [fakeAcp],
        mode: "ask",
        transport: "stdio",
      }),
      spawnImpl: (file, args, opts) =>
        spawn(file, args, {
          ...opts,
          env: { ...opts.env, FAKE_ACP_ASK: "1" },
        }),
    });
    const cwd = process.cwd();
    const session = store.resolveForChat("hzfanfei", "fwechat", "");
    const chunks = [];
    await store.prompt(session, {
      question: "请选择方案",
      history: [],
      cwd,
      onDelta: (text) => chunks.push(text),
      onInteraction: (event) => {
        assert.equal(event.kind, "ask");
        assert.equal(event.questions[0].id, "q1");
        assert.equal(
          store.answerInteraction(session.id, event.requestId, {
            kind: "ask",
            answers: [{ questionId: "q1", selectedOptionIds: ["a"] }],
          }),
          true,
        );
      },
    });
    assert.match(chunks.join(""), /first:1/);
    await store.resetAllChannels();
  });

  it("relays create_plan only in agent mode", async () => {
    const store = createSessionStore({
      resolveCommand: () => ({
        id: "acp",
        path: process.execPath,
        args: [fakeAcp],
        mode: "ask",
        transport: "stdio",
      }),
      spawnImpl: (file, args, opts) =>
        spawn(file, args, {
          ...opts,
          env: { ...opts.env, FAKE_ACP_PLAN: "1" },
        }),
    });
    const cwd = process.cwd();
    const session = store.resolveForChat("hzfanfei", "fwechat", "");
    const askChunks = [];
    let asked = 0;
    await store.prompt(session, {
      question: "只读时出计划",
      history: [],
      cwd,
      onDelta: (text) => askChunks.push(text),
      onInteraction: () => {
        asked += 1;
      },
    });
    assert.equal(asked, 0);
    assert.match(askChunks.join(""), /plan:rejected/);

    const agentChunks = [];
    await store.prompt(session, {
      question: "Agent 时出计划",
      history: [],
      cwd,
      agentMode: true,
      onDelta: (text) => agentChunks.push(text),
      onInteraction: (event) => {
        assert.equal(event.kind, "plan");
        assert.equal(event.title, "改登录");
        assert.equal(
          store.answerInteraction(session.id, event.requestId, {
            kind: "plan",
            accept: true,
          }),
          true,
        );
      },
    });
    assert.match(agentChunks.join(""), /plan:accepted/);
    await store.resetAllChannels();
  });
});

describe("AcpChannel", () => {
  it("steers only the active question and lets the client keep input on an idle race", async () => {
    const sessions = createSessionStore({
      resolveCommand: () => ({ path: process.execPath, args: [fakeAcp], provider: "codex" }),
      spawnImpl: (file, args, opts) => spawn(file, args, {
        ...opts,
        env: { ...opts.env, FAKE_ACP_STEERING: "2.5.0", FAKE_ACP_PROMPT_DELAY_MS: "900" },
      }),
    });
    const session = sessions.resolveForChat("owner", "repo", "session");
    try {
      const { promise, resolve } = Promise.withResolvers();
      const pending = sessions.prompt(session, {
        question: "active prompt", cwd: process.cwd(), turnId: "current", onSteerReady: resolve,
      });
      await Promise.race([promise, pending.then(() => assert.fail("Steering was not advertised"))]);
      assert.equal(await sessions.steer(session.id, "old", "do not send", []), false);
      assert.equal(await sessions.steer(session.id, "current", "adjust", []), true);
      assert.equal(await sessions.steer(session.id, "current", "idle", []), false);
      await pending;
      assert.equal(await sessions.steer(session.id, "current", "too late", []), false);
    } finally {
      await sessions.resetAllChannels();
    }
  });

  it("handshakes, streams, and keeps the same ACP session for a follow-up", async () => {
    const channel = new AcpChannel({
      command: { path: process.execPath, args: [fakeAcp] },
      cwd: process.cwd(),
      spawnImpl: spawn,
      idleMs: 0,
    });
    const chunks = [];
    await channel.start();
    assert.equal(channel.sessionId, "fake-acp-session");
    await channel.prompt("first question", { onDelta: (t) => chunks.push(t) });
    await channel.prompt("follow up", { onDelta: (t) => chunks.push(t) });
    await channel.close();
    assert.deepEqual(chunks, ["first:1", "followup:2"]);
  });

  it("answers an unsupported terminal request instead of waiting it out", async () => {
    const channel = new AcpChannel({
      command: { path: process.execPath, args: [fakeAcp] },
      cwd: process.cwd(),
      spawnImpl: (file, args, opts) =>
        spawn(file, args, {
          ...opts,
          env: { ...opts.env, FAKE_ACP_TERMINAL: "1" },
        }),
      idleMs: 0,
    });
    try {
      await channel.start();
      const started = Date.now();
      const chunks = [];
      await channel.prompt("run script", { onDelta: (t) => chunks.push(t), timeoutMs: 3000 });
      assert.ok(Date.now() - started < 2500);
      assert.equal(chunks.some((t) => t.includes("first:")), true);
    } finally {
      await channel.close();
    }
  });

  it("does not close the channel while a prompt is still running", async () => {
    const channel = new AcpChannel({
      command: { path: process.execPath, args: [fakeAcp] },
      cwd: process.cwd(),
      spawnImpl: (file, args, opts) =>
        spawn(file, args, {
          ...opts,
          env: { ...opts.env, FAKE_ACP_PROMPT_DELAY_MS: "160" },
        }),
      idleMs: 40,
    });
    try {
      await channel.start();
      const pending = channel.prompt("slow question");
      await new Promise((resolve) => setTimeout(resolve, 80));
      assert.equal(channel.alive, true);
      await pending;
      assert.equal(channel.alive, true);
      await new Promise((resolve) => setTimeout(resolve, 80));
      assert.equal(channel.alive, false);
    } finally {
      await channel.close();
    }
  });

  it("restarts the prompt timeout when text or tools arrive", async () => {
    for (const progress of ["text", "tool"]) {
      const channel = new AcpChannel({
        command: { path: process.execPath, args: [fakeAcp] },
        cwd: process.cwd(),
        spawnImpl: (file, args, opts) =>
          spawn(file, args, {
            ...opts,
            env: {
              ...opts.env,
              FAKE_ACP_PROGRESS: progress,
              FAKE_ACP_PROGRESS_GAP_MS: "300",
              FAKE_ACP_PROGRESS_TICKS: "4",
            },
          }),
        idleMs: 0,
      });
      try {
        await channel.start();
        const started = Date.now();
        await channel.prompt("keep going", { timeoutMs: 500 });
        const elapsed = Date.now() - started;
        assert.ok(elapsed >= 900, `${progress} finished too soon (${elapsed}ms)`);
      } finally {
        await channel.close();
      }
    }
  });

  it("still times out when only usage updates arrive", async () => {
    const channel = new AcpChannel({
      command: { path: process.execPath, args: [fakeAcp] },
      cwd: process.cwd(),
      spawnImpl: (file, args, opts) =>
        spawn(file, args, {
          ...opts,
          env: {
            ...opts.env,
            FAKE_ACP_PROGRESS: "usage",
            FAKE_ACP_PROGRESS_GAP_MS: "300",
            FAKE_ACP_PROGRESS_TICKS: "4",
          },
        }),
      idleMs: 0,
    });
    try {
      await channel.start();
      const started = Date.now();
      await assert.rejects(
        channel.prompt("quiet", { timeoutMs: 500 }),
        /ACP session\/prompt timed out/,
      );
      assert.ok(Date.now() - started < 1000);
    } finally {
      await channel.close();
    }
  });

  it("does not speak the cancelled turn's tail as the next answer", async () => {
    const channel = new AcpChannel({
      command: { path: process.execPath, args: [fakeAcp] },
      cwd: process.cwd(),
      spawnImpl: (file, args, opts) =>
        spawn(file, args, {
          ...opts,
          env: { ...opts.env, FAKE_ACP_PROMPT_DELAY_MS: "5000", FAKE_ACP_SLOW_ONCE: "1" },
        }),
      idleMs: 0,
    });
    try {
      await channel.start();
      const old = [];
      const first = channel.prompt("slow question", { onDelta: (t) => old.push(t) }).catch((err) => err.code);
      await new Promise((resolve) => setTimeout(resolve, 80));
      await channel.cancel();
      assert.equal(await first, "cancelled");
      const fresh = [];
      const started = Date.now();
      await channel.prompt("next question", { onDelta: (t) => fresh.push(t) });
      assert.ok(Date.now() - started < 2000);
      assert.deepEqual(old, []);
      assert.equal(fresh.some((t) => t.includes("stale-tail")), false);
      assert.equal(fresh.some((t) => t.includes(":1")), true);
    } finally {
      await channel.close();
    }
  });
});


describe("Codex scoped preferences", () => {
  it("keeps selections and tuning independent, including the same model", () => {
    try {
      setCodexModelPreference("shared");
      setCodexModelPreference("auto", "repo");
      assert.equal(acpModelId({ WENXIANG_CODEX_MODEL: "fallback-model" }, undefined, "codex", "repo"), "fallback-model");
      setCodexModelPreference("shared", "repo");
      setCodexModelPreference("book-model", "book");
      assert.equal(acpModelId({}, undefined, "codex", "book"), "book-model");
      assert.equal(acpModelId({}, undefined, "codex", "repo"), "shared");
      setCodexModelPreference("shared", "book");
      setCodexModelOptions({
        book: { shared: { effort: "low", fast: true } },
        repo: { shared: { effort: "high", fast: false } },
      });
      assert.deepEqual(codexOptionsFor("book"), { effort: "low", fast: true });
      assert.deepEqual(codexOptionsFor("repo"), { effort: "high", fast: false });
      const bookCommand = resolveCodexAgentCommand("book");
      const repoCommand = resolveCodexAgentCommand("repo");
      if (bookCommand && repoCommand) {
        assert.equal(bookCommand.model, "shared");
        assert.deepEqual(bookCommand.modelOptions, { effort: "low", fast: true });
        assert.deepEqual(repoCommand.modelOptions, { effort: "high", fast: false });
      }
    } finally {
      setCodexModelPreference("");
      setCodexModelOptions({});
    }
  });
});

describe("Codex model configuration", () => {
  it("applies the model, reasoning effort, and fast mode before a prompt", async () => {
    const channel = new AcpChannel({ command: { provider: "codex", model: "test-model", modelOptions: { effort: "high", fast: true } } });
    channel.sessionId = "test-session";
    const requests = [];
    channel.request = async (method, params) => { requests.push({ method, ...params }); return {}; };
    await channel._applyModel({ configOptions: [] });
    assert.deepEqual(requests.map(r => [r.method, r.configId, r.value]), [
      ["session/set_config_option", "model", "test-model"],
      ["session/set_config_option", "reasoning_effort", "high"],
      ["session/set_config_option", "fast-mode", "on"],
    ]);
  });
  it("explicitly turns fast mode off when the adapter advertises it", async () => {
    const channel = new AcpChannel({ command: { provider: "codex", model: "test-model", modelOptions: { fast: false } } });
    channel.sessionId = "test-session";
    const requests = [];
    channel.request = async (method, params) => { requests.push(params); return {}; };
    await channel._applyModel({ configOptions: [{ configId: "fast-mode" }] });
    assert.equal(requests.at(-1).configId, "fast-mode");
    assert.equal(requests.at(-1).value, "off");
  });
});
