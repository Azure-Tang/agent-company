import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { randomUUID } from "node:crypto";
import { createCompanyApp } from "../src/server.mjs";
import { getRuntimeDiagnostics, runWorker } from "../src/execution/adapters/index.mjs";
import { CLAUDE_CODE_RUNTIME } from "../src/execution/runtime-catalog.mjs";

const posix = { skip: process.platform === "win32" };
const role = { runtime: "claude-code", id: "dev", guardrails: { permissionMode: "full" } };
const readOnly = { ...role, guardrails: { permissionMode: "read-only" } };
const flag = (args, name) => args.includes(name) ? args[args.indexOf(name) + 1] : null;

function fixture(t, scenario = "") {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "claude-test-"));
  const cwd = path.join(root, "company");
  fs.mkdirSync(cwd);
  const claudeBin = path.join(root, "fake claude.mjs");
  const writeCli = (bin, name) => fs.writeFileSync(bin,
    `#!${process.execPath}\n` + fs.readFileSync(new URL(`./fixtures/${name}.mjs`, import.meta.url), "utf8").replace(/^#!.*\n/, ""),
    { mode: 0o700 });
  writeCli(claudeBin, "claude-code-cli");
  const env = { HOME: root, PATH: root, TEST_SCENARIO: scenario, AGENT_COMPANY_AUTH_TOKEN: "fake", AGENT_COMPANY_WORKER_TOKEN: "fake" };
  const companyConfig = { runtimeDefaults: { claudeBin } };
  const log = path.join(root, "calls.jsonl");
  const calls = () => fs.existsSync(log) ? fs.readFileSync(log, "utf8").trim().split("\n").map(JSON.parse) : [];
  const events = [];
  const run = options => runWorker({
    role, cwd, companyConfig, env, systemPrompt: "完整岗位", resumeAnchor: "续聊锚点", prompt: "本轮任务",
    retryDelaysMs: [0], onEvent: event => events.push(event), ...options,
  });
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  return { cwd, root, companyConfig, env, calls, events, run, writeCli };
}

test("Claude Code diagnostics use the configured binary; PATH fallback streams one turn without counting history", posix, async t => {
  const { root, run, env, writeCli, companyConfig, calls, events } = fixture(t, "tool");
  const piBin = path.join(root, "pi.mjs");
  writeCli(piBin, "pi-auth-cli");
  const defaults = { ...companyConfig.runtimeDefaults, codexBin: process.execPath, antigravityBin: process.execPath, piBin };
  const diagnostics = async claudeBin => (await getRuntimeDiagnostics({ runtimeDefaults: { ...defaults, claudeBin } },
    { ...env, PI_CODING_AGENT_DIR: root })).claudeCodeCli;
  assert.match((await diagnostics(defaults.claudeBin)).version, /Claude Code fixture/);
  assert.equal((await diagnostics(path.join(root, "missing"))).installed, false);
  fs.symlinkSync(defaults.claudeBin, path.join(root, "claude"));
  const res = await run({ companyConfig: {}, extraDirs: [root] });
  const [first] = calls();
  assert.deepEqual(first.args.slice(0, 6), ["-p", "--input-format", "text", "--output-format", "stream-json", "--verbose"]);
  assert.equal(flag(first.args, "--model"), "sonnet");
  assert.equal(flag(first.args, "--permission-mode"), "bypassPermissions");
  assert.equal(flag(first.args, "--add-dir"), root);
  assert.ok(!first.args.includes("--effort") && !first.args.includes("--resume"));
  assert.equal(first.tokens.length, 2);
  assert.equal(first.prompt, "完整岗位\n\n---\n\n本轮任务");
  assert.equal(res.text, "完成");
  assert.equal(res.sessionId, first.session_id);
  assert.ok(events.some(e => e.sessionId === res.sessionId));
  assert.deepEqual(events.filter(e => e.type.startsWith("tool_")).map(e => e.type), ["tool_start", "tool_end"]);
  assert.equal(events.filter(e => e.type === "usage").length, 1);
  assert.deepEqual([res.inputTokens, res.outputTokens, res.cacheReadTokens, res.usageCumulative], [14, 7, 6, false]);
});

test("Claude Code read-only restricts files, tools, hooks and credentials; review and receipt have no tools", posix, async t => {
  const { run, root, env, calls, events } = fixture(t);
  const sessionId = randomUUID();
  const opts = { role: readOnly, sessionId, extraDirs: [root] };
  await run(opts);
  const [first] = calls();
  assert.equal(flag(first.args, "--tools"), "Read,Glob,Grep");
  assert.equal(flag(first.args, "--resume"), sessionId);
  assert.equal(first.prompt, "续聊锚点\n\n本轮任务");
  events.length = 0;
  env.TEST_REPLY = "\nVERDICT: PASS\n";
  const review = await run({ ...opts, triggerType: "unbiased_review", stateless: true });
  assert.equal(review.text, env.TEST_REPLY);
  const receipt = await run({ ...opts, role, receiptReview: true });
  assert.equal(receipt.sessionId, null);
  assert.equal(review.sessionId, null);
  assert.ok(!events.some(e => e.sessionId));
  for (const [i, call] of calls().entries()) {
    assert.deepEqual(call.tokens, []);
    for (const arg of ["--restricted", "--safe-mode", "--strict-mcp-config", "--disable-slash-commands"]) assert.ok(call.args.includes(arg));
    assert.equal(flag(call.args, "--permission-mode"), "dontAsk");
    assert.equal(flag(call.args, "--disallowedTools"), "mcp__*");
    assert.ok(!call.args.includes("bypassPermissions"));
    if (i === 0) continue;
    assert.equal(flag(call.args, "--tools"), "");
    assert.ok(call.args.includes("--no-session-persistence"));
    assert.ok(!call.args.includes("--resume") && !call.args.includes("--add-dir"));
    assert.match(call.prompt, /^完整岗位/);
  }
  env.TEST_SCENARIO = "unsafe";
  await assert.rejects(run(opts), /只读权限/);
  env.TEST_SCENARIO = "tool";
  await assert.rejects(run({ ...opts, receiptReview: true }), /未授权工具/);
});

test("Claude Code rejects invalid settings and untrusted managed hooks before spawn", posix, async t => {
  const { run, calls, companyConfig } = fixture(t);
  for (const override of [{ thinking: "max" }, { model: "--help" }, { guardrails: { permissionMode: "workspace-write" } }]) {
    await assert.rejects(run({ role: { ...role, ...override } }), /Claude Code/);
  }
  companyConfig.runtimeDefaults.claudeManagedHooksTrusted = false;
  await assert.rejects(run({ role: readOnly }), /托管钩子/);
  assert.deepEqual(calls(), []);
});

const init = { type: "system", subtype: "init", permissionMode: "dontAsk", tools: ["Glob", "Grep", "Read"] };
const success = { type: "result", subtype: "success", is_error: false, result: "VERDICT: PASS" };
const assistant = (...content) => ({ type: "assistant", message: { content } });
const tool = id => assistant({ type: "tool_use", id, name: "Read", input: { file_path: "doc.md" } });
const receipt = (id, failed = false) => ({ type: "user", message: {
  content: [{ type: "tool_result", tool_use_id: id, is_error: failed }],
} });

test("Claude Code read-only requires a confirmed dontAsk init and the correct tool boundary", posix, async t => {
  const { run, env } = fixture(t);
  for (const events of [
    [success], [success, init], [{ ...init, permissionMode: "acceptEdits" }, success],
    [{ ...init, permissionMode: undefined }, success], [{ ...init, tools: undefined }, success],
    [{ ...init, tools: "Read" }, success], [{ ...init, tools: ["Read", "Read"] }, success],
  ]) {
    env.TEST_EVENTS = JSON.stringify(events);
    await assert.rejects(run({ role: readOnly }), /只读权限/);
  }
  env.TEST_EVENTS = JSON.stringify([{ type: "system", subtype: "ui_invalidate" }, init, success]);
  assert.equal((await run({ role: readOnly })).text, success.result);
  await assert.rejects(run({ triggerType: "unbiased_review" }), /只读权限/);
  await assert.rejects(run({ receiptReview: true }), /只读权限/);
  env.TEST_EVENTS = JSON.stringify([success]);
  await assert.rejects(run({ triggerType: "unbiased_review" }), /只读权限/);
});

test("Claude Code requires matching tool receipts before success without replaying actions", posix, async t => {
  const { run, calls, env, events } = fixture(t);
  for (const sequence of [
    [tool("a"), success], [tool("a"), receipt("b"), success], [success, tool("a")],
    [tool("a"), success, receipt("a")], [tool("a"), tool("b"), receipt("b"), success],
    [tool("a"), { ...success, is_error: true, result: "503 service unavailable" }],
  ]) {
    const before = calls().length;
    env.TEST_EVENTS = JSON.stringify([init, ...sequence]);
    await assert.rejects(run({ role: readOnly }), error => error.mayHaveActed === true);
    assert.equal(calls().length, before + 1);
  }
  events.length = 0;
  env.TEST_EVENTS = JSON.stringify([init, tool("wrong"), receipt("wrong", true), assistant({ type: "thinking" }),
    tool("fixed"), receipt("fixed"), success]);
  assert.equal((await run({ role: readOnly })).text, success.result);
  assert.deepEqual(events.filter(e => e.type === "tool_end").map(e => e.payload.exitCode), [1, 0]);
  env.TEST_EVENTS = JSON.stringify([assistant({ type: "server_tool_use", id: "s", name: "web_search" },
    { type: "web_search_tool_result", tool_use_id: "s" }, { type: "redacted_thinking" }), success]);
  assert.equal((await run()).text, success.result);
});

test("Claude Code read-only replies cannot write journals, create decisions or dispatch subordinates", posix, async t => {
  const { cwd, companyConfig, env, calls } = fixture(t);
  const app = createCompanyApp({ companyDir: cwd, startBackground: false });
  try {
    app.configStore.saveConfig({ ...companyConfig, defaultCwd: cwd });
    const manager = { ...readOnly, id: "ceo", tier: 1, reportsTo: "owner" };
    app.registry.saveRole(manager);
    app.registry.saveRole({ id: "lead", tier: 2, reportsTo: "ceo", runtime: "mock" });
    const append = { type: "append_memory", entry: "fixture-journal" };
    const reply = actions => "已核对\n```company-actions\n" + JSON.stringify(actions) + "\n```";
    t.mock.method(app.configStore, "loadLocalEnv", () => ({
      ...env, TEST_REPLY: calls().length ? reply([append]) : reply([append, { type: "request_decision", title: "fixture" },
        { type: "escalate_urgent", title: "fixture" }, { type: "delegate", to: "lead", description: "fixture" }]),
    }));
    const execute = () => app.orchestrator.executeRoleRun({ roleId: "ceo", prompt: "核对" });
    const res = await execute();
    assert.equal(res.text, "已核对");
    assert.match(res.raw.text, /append_memory/);
    assert.deepEqual(res.urgentActions, []);
    assert.deepEqual(fs.readdirSync(app.memoryStore.journalDir), []);
    assert.deepEqual(app.stateStore.listDecisions(), []);
    assert.deepEqual(app.db.listTasks(), []);
    assert.equal(calls().length, 1);
    app.registry.saveRole({ ...manager, guardrails: role.guardrails });
    await execute();
    assert.equal(fs.readdirSync(app.memoryStore.journalDir).length, 1);
  } finally {
    await app.orchestrator.waitForDrain();
    await app.close();
  }
});

test("Claude Code material-only turns cannot expand @files even with the default full role", posix, async t => {
  const { run, calls, cwd } = fixture(t);
  fs.writeFileSync(path.join(cwd, "fixture.txt"), "not part of the review");
  const opts = { role: { runtime: role.runtime, id: role.id }, prompt: "核验 @fixture.txt", extraDirs: [cwd] };
  await assert.rejects(run({ ...opts, cwd: path.join(cwd, "missing"), receiptReview: true }), { code: "INVALID_CWD" });
  await run(opts);
  await Promise.all([run({ ...opts, triggerType: "unbiased_review" }), run({ ...opts, receiptReview: true })]);
  const [ordinary, ...reviews] = calls();
  assert.equal(CLAUDE_CODE_RUNTIME.defaultPermissionMode, "full");
  assert.equal(flag(ordinary.args, "--permission-mode"), "bypassPermissions");
  assert.equal(ordinary.attached, true);
  assert.equal(new Set(reviews.map(call => call.cwd)).size, 2);
  for (const call of reviews) {
    assert.equal(call.mode, 0o700);
    assert.ok(call.empty && !call.attached);
    assert.equal(flag(call.args, "--tools"), "");
    assert.equal(flag(call.args, "--permission-mode"), "dontAsk");
    assert.ok(!call.args.includes("--add-dir") && !fs.existsSync(call.cwd));
  }
  assert.ok(fs.existsSync(path.join(cwd, "fixture.txt")));
});

test("Claude Code cleanup follows child exit and cannot mask a verdict, API error or spawn failure", posix, async t => {
  const { run, calls, env, root } = fixture(t);
  const rm = fs.promises.rm;
  const cleaned = [];
  t.mock.method(fs.promises, "rm", async (dir, options) => {
    const child = calls().find(c => c.cwd === fs.realpathSync(dir));
    if (child) assert.throws(() => process.kill(child.pid, 0), { code: "ESRCH" });
    await rm(dir, options);
    cleaned.push(dir);
    throw Object.assign(new Error("simulated cleanup failure"), { code: "EBUSY" });
  });
  t.mock.method(console, "warn", () => {});
  const opts = { triggerType: "unbiased_review", role: readOnly };
  env.TEST_REPLY = "VERDICT: PASS";
  assert.equal((await run(opts)).text, env.TEST_REPLY);
  env.TEST_SCENARIO = "api-error";
  await assert.rejects(run(opts), { terminalReason: "api_error" });
  env.TEST_SCENARIO = "rate-limit";
  await assert.rejects(run(opts), { terminalReason: "api_error", apiErrorStatus: 429 });
  await assert.rejects(run({ ...opts, companyConfig: { runtimeDefaults: { claudeBin: path.join(root, "missing") } } }), { code: "ENOENT" });
  assert.equal(cleaned.length, 4);
  assert.ok(cleaned.every(dir => !fs.existsSync(dir)));
});

test("Claude Code resumes only UUIDs, recreates a stale conversation with full context, and respects stateless", posix, async t => {
  const { run, calls } = fixture(t, "stale");
  const sessionId = randomUUID();
  const res = await run({ sessionId, role: { ...role, model: "opus", thinking: "high" } });
  assert.ok(res.sessionRecreated);
  assert.notEqual(res.sessionId, sessionId);
  await run({ sessionId: "named session" });
  const ephemeral = await run({ sessionId, stateless: true });
  assert.equal(ephemeral.sessionId, null);
  const [initial, ...fresh] = calls();
  assert.equal(flag(initial.args, "--resume"), sessionId);
  assert.equal(flag(initial.args, "--model"), "opus");
  assert.equal(flag(initial.args, "--effort"), "high");
  assert.equal(fresh.length, 3);
  for (const call of fresh) {
    assert.ok(!call.args.includes("--resume"));
    assert.match(call.prompt, /^完整岗位/);
  }
  assert.ok(fresh.at(-1).args.includes("--no-session-persistence"));
});

test("Claude Code persisted session is replaced on permission changes, including a return to full", posix, async t => {
  const { cwd, companyConfig, calls } = fixture(t);
  const app = createCompanyApp({ companyDir: cwd, startBackground: false });
  try {
    app.configStore.saveConfig({ ...companyConfig, defaultCwd: cwd });
    for (const spec of [role, role, readOnly, readOnly, role]) {
      app.registry.saveRole({ ...spec, tier: 3, reportsTo: "ceo", model: "sonnet", agentsMd: "持久岗位正文" });
      await app.orchestrator.executeRoleRun({ roleId: role.id, prompt: "核对" });
    }
    const log = calls();
    assert.deepEqual(log.map(c => flag(c.args, "--resume")), [null, log[0].session_id, null, log[2].session_id, null]);
    for (const i of [0, 2, 4]) assert.match(log[i].prompt, /持久岗位正文/);
    assert.deepEqual(log[2].tokens, []);
    assert.equal(app.db.getActiveSession(role.id).active_session_id, log[4].session_id);
    assert.deepEqual(app.db.listRunsByRole(role.id, 5).map(r => r.input_tokens), [14, 14, 14, 14, 14]);
    await app.orchestrator.executeRoleRun({ roleId: role.id, prompt: "参会", triggerType: "meeting_round",
      stateless: true, meetingSignal: new AbortController().signal });
    const meeting = calls().at(-1);
    assert.equal(flag(meeting.args, "--tools"), "Read,Glob,Grep");
    assert.ok(meeting.args.includes("--no-session-persistence") && !meeting.args.includes("--resume"));
    assert.deepEqual(meeting.tokens, []);
    assert.equal(app.db.getActiveSession(role.id).active_session_id, log[4].session_id);
  } finally {
    await app.orchestrator.waitForDrain();
    await app.close();
  }
});

test("Claude Code distinguishes wrapped weekly quota from ordinary 429 and keeps the original message", posix, async t => {
  const { run, env } = fixture(t);
  for (const [detail, quota] of [["You've hit your weekly limit", true], ["rate limit exceeded", false]]) {
    const message = `API Error: Request rejected (429) · ${detail}`;
    env.TEST_EVENTS = JSON.stringify([{ ...success, terminal_reason: "api_error", is_error: true, api_error_status: 429, result: message }]);
    await assert.rejects(run(), err => {
      assert.equal(Boolean(err.providerQuota), quota);
      assert.equal(err.message, message);
      return true;
    });
  }
});

test("Claude Code only retries a startup transport failure; partial replies and ambiguous exits cannot pass", posix, async t => {
  const { run, calls, env } = fixture(t, "retry");
  await run();
  assert.equal(calls().length, 2);
  for (const [scenario, expected] of [
    ["truncated", /最终结果/], ["failed", /fixture failed/],
    ["interrupted", err => err.workerExitUnconfirmed && err.mayHaveActed],
    ["quota", err => err.providerQuota && err.partialUsage?.inputTokens === 14],
    ["acted", err => err.workerTransient && err.mayHaveActed],
    ["exit", err => err.mayHaveActed && err.partialUsage?.outputTokens === 7],
  ]) {
    const before = calls().length;
    env.TEST_SCENARIO = scenario;
    await assert.rejects(run(), expected);
    assert.equal(calls().length, before + 1);
  }
});

for (const abort of [false, true]) {
  test(`Claude Code ${abort ? "cancellation" : "timeout"} drains the worker and its subprocess`, { ...posix, timeout: 8000 }, async t => {
    const { run, calls, root } = fixture(t, "hang");
    const controller = new AbortController();
    const work = run({
      triggerType: abort ? "unbiased_review" : "delegate", receiptReview: !abort,
      role: { ...role, circuitBreaker: { runTimeoutSec: abort ? 5 : 1 } },
      signal: controller.signal, onEvent: event => { if (abort && event.type === "message") controller.abort("stop"); },
    });
    await assert.rejects(work, abort ? { code: "ABORTED" } : /超时/);
    assert.equal(calls().length, 1);
    assert.ok(!fs.existsSync(calls()[0].cwd));
    for (const pid of [calls()[0].pid, Number(fs.readFileSync(path.join(root, "grandchild")))]) {
      if (process.platform === "linux" && fs.existsSync(`/proc/${pid}/stat`)) {
        assert.match(fs.readFileSync(`/proc/${pid}/stat`, "utf8"), /\) Z /);
      } else {
        assert.throws(() => process.kill(pid, 0), { code: "ESRCH" });
      }
    }
  });
}
