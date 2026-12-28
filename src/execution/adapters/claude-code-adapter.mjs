import { execFileSync } from "node:child_process";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { createInterface } from "node:readline";
import { CLAUDE_CODE_RUNTIME } from "../runtime-catalog.mjs";
import {
  assertValidWorkingDir, createAbortError, killProcessTree, providerFailure, spawnWorkerProcess,
  waitForChildClose, workerExitFailure, workerOutputText,
} from "./process-utils.mjs";

const isSessionId = id => typeof id === "string" && /^[\da-f]{8}-(?:[\da-f]{4}-){3}[\da-f]{12}$/i.test(id);
const READ_TOOLS = ["Read", "Glob", "Grep"];

export function checkClaudeCodeCli(env = process.env, { binOverride } = {}) {
  const bin = binOverride || "claude";
  const runtime = "claude-code";
  try {
    const version = execFileSync(bin, ["--version"], {
      encoding: "utf8", env, windowsHide: true, timeout: 5000, stdio: ["ignore", "pipe", "pipe"],
    }).trim();
    return { runtime, bin, installed: true, version, status: "ready" };
  } catch (err) {
    return { runtime, bin, installed: false, version: null, status: "not_ready", detail: err.message.slice(0, 160) };
  }
}

function turnUsage(usage) {
  const count = n => Number.isSafeInteger(n) && n > 0 ? n : 0;
  // result.usage covers this turn; modelUsage can include earlier turns on resume.
  return {
    inputTokens: count(usage.input_tokens) + count(usage.cache_creation_input_tokens),
    outputTokens: count(usage.output_tokens),
    cacheReadTokens: usage.cache_read_input_tokens == null ? null : count(usage.cache_read_input_tokens),
    usageCumulative: false,
  };
}

export async function runClaudeCodeWorker({
  role, systemPrompt, resumeAnchor, prompt, cwd, extraDirs = [], sessionId, stateless = false,
  triggerType = "", receiptReview = false, claudeBin, managedHooksTrusted = true,
  env = process.env, timeoutSec, signal, onEvent = () => {},
}) {
  const workDir = assertValidWorkingDir(cwd, { role, runtime: "claude-code", triggerType });
  const model = String(role.model || CLAUDE_CODE_RUNTIME.defaultModel).trim();
  const effort = role.thinking || CLAUDE_CODE_RUNTIME.defaultThinking;
  const mode = role.guardrails?.permissionMode ?? CLAUDE_CODE_RUNTIME.defaultPermissionMode;
  if (!model || /^-|\0/.test(model)) throw new Error("Invalid Claude Code model");
  if (!CLAUDE_CODE_RUNTIME.supportedThinking.includes(effort)) throw new Error("Unsupported Claude Code effort");
  if (!["full", "read-only"].includes(mode)) throw new Error("Unsupported Claude Code permission mode");

  const materialsOnly = receiptReview || triggerType === "unbiased_review";
  const readOnly = materialsOnly || mode === "read-only";
  const ephemeral = materialsOnly || stateless;
  const resume = !ephemeral && isSessionId(sessionId) ? sessionId : null;
  const header = resume ? resumeAnchor : systemPrompt && `${systemPrompt}\n\n---`;
  const input = header ? `${header}\n\n${prompt}` : prompt;
  const args = ["-p", "--input-format", "text", "--output-format", "stream-json", "--verbose", "--model", model];
  if (effort !== "off") args.push("--effort", effort);
  if (resume) args.push("--resume", resume);
  if (ephemeral) args.push("--no-session-persistence");
  if (!materialsOnly) {
    for (const dir of extraDirs) {
      args.push("--add-dir", assertValidWorkingDir(path.resolve(workDir, dir), { role, runtime: "claude-code", triggerType }));
    }
  }
  const childEnv = { ...env };
  const tools = materialsOnly ? [] : READ_TOOLS;
  if (readOnly) {
    // Restricted/safe mode still honors administrator-managed policy and plugin hooks.
    if (managedHooksTrusted !== true) throw new Error("Claude Code 只读执行要求可信的管理员托管钩子");
    for (const key of Object.keys(childEnv)) {
      if (/^AGENT_COMPANY_(WORKER|AUTH)_TOKEN$/i.test(key)) delete childEnv[key];
    }
    args.push("--restricted", "--safe-mode", "--disable-slash-commands", "--strict-mcp-config",
      "--settings", '{"disableAllHooks":true}', "--permission-mode", "dontAsk",
      "--tools", tools.join(","), "--disallowedTools", "mcp__*");
  } else {
    args.push("--permission-mode", "bypassPermissions");
  }

  onEvent({ type: "status", summary: `${resume ? "续接" : "启动"} Claude Code (${model})` });
  // Claude expands @file references even with --tools "". Give each materials-only turn an empty root.
  const scratch = materialsOnly ? await fs.mkdtemp(path.join(os.tmpdir(), "claude-review-")) : null;
  if (scratch) {
    childEnv.PWD = scratch;
    delete childEnv.OLDPWD;
  }
  return new Promise((resolve, reject) => {
    if (signal?.aborted) return reject(createAbortError(signal.reason));
    const child = spawnWorkerProcess(claudeBin || "claude", args, {
      cwd: scratch || workDir, env: childEnv, stdio: ["pipe", "pipe", "pipe"], windowsHide: true,
    });
    const closed = waitForChildClose(child);
    const lines = createInterface({ input: child.stdout, crlfDelay: Infinity });
    const pendingTools = new Map();
    let confirmedTools = null;
    let settled = false;
    let started = false;
    let acted = false;
    let providerId = resume;
    let stderr = "";
    let result = null;
    let usage = null;

    function finish(error) {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      signal?.removeEventListener("abort", onAbort);
      if (error) {
        if (usage) error.partialUsage = usage;
        if (acted) error.mayHaveActed = true;
        killProcessTree(child);
        closed.then(() => reject(error));
      } else {
        closed.then(() => resolve({
          text: workerOutputText(result.result, triggerType), sessionId: providerId, ...usage,
        }));
      }
    }
    const onAbort = () => finish(createAbortError(signal.reason));
    signal?.addEventListener("abort", onAbort, { once: true });
    const timer = timeoutSec > 0 && Number.isFinite(timeoutSec)
      ? setTimeout(() => finish(new Error(`Claude Code 执行超时 (${timeoutSec}s)`)), timeoutSec * 1000) : null;

    function handleEvent(ev) {
      if (ev.type === "error") throw new Error(ev.error?.message || ev.message || "Claude Code stream error");
      if (ev.type === "system" && ev.subtype === "init") {
        started = true;
        if (readOnly) {
          if (result || ev.permissionMode !== "dontAsk" || !Array.isArray(ev.tools) ||
              ev.tools.some(name => !tools.includes(name)) || new Set(ev.tools).size !== ev.tools.length) {
            throw new Error("Claude Code 未按只读权限启动");
          }
          confirmedTools = ev.tools;
        }
        if (!ephemeral && isSessionId(ev.session_id)) {
          providerId = ev.session_id;
          onEvent({ type: "status", sessionId: providerId, summary: "Claude Code 会话已就绪" });
        }
      } else if (ev.type === "assistant" || ev.type === "user") {
        started = true;
        const blocks = ev.message?.content;
        if (!Array.isArray(blocks)) return;
        for (const block of blocks) {
          if (["tool_use", "server_tool_use", "tool_result"].includes(block.type)) {
            acted = true;
            if (result) throw new Error("Claude Code 终态后仍有工具操作");
          }
          if (block.type === "tool_use" || block.type === "server_tool_use") {
            if (readOnly && !confirmedTools?.includes(block.name)) throw new Error("Claude Code 请求了未授权工具");
            const target = block.input?.file_path || block.input?.path || block.input?.pattern || "";
            const payload = { tool: block.name, toolId: block.id, command: block.input?.command };
            // Server tools report their own result blocks, not a user tool_result.
            if (block.type === "tool_use") {
              if (ev.type !== "assistant" || typeof block.id !== "string" || !block.id.trim() || pendingTools.has(block.id)) {
                throw new Error("Claude Code 工具调用标识无效或重复");
              }
              pendingTools.set(block.id, payload);
            }
            onEvent({ type: "tool_start", summary: `工具调用: ${block.name} ${target}`.trim().slice(0, 150), payload });
          } else if (block.type === "tool_result") {
            const tool = pendingTools.get(block.tool_use_id);
            if (materialsOnly) throw new Error("Claude Code 无工具审阅收到工具结果");
            if (ev.type !== "user" || !tool) throw new Error("Claude Code 工具回执与调用不匹配");
            pendingTools.delete(block.tool_use_id);
            onEvent({ type: "tool_end", summary: `工具 ${tool?.tool || "Claude"} ${block.is_error ? "失败" : "完成"}`,
              payload: { ...tool, exitCode: block.is_error ? 1 : 0 } });
          } else if (ev.type === "assistant" && block.type === "text" && block.text) {
            onEvent({ type: "message", summary: block.text.slice(0, 120), payload: { text: block.text } });
          }
        }
      } else if (ev.type === "result") {
        if (result) throw new Error("Claude Code 返回了重复的终态");
        result = ev;
        if (!ephemeral && isSessionId(ev.session_id)) providerId = ev.session_id;
        usage = turnUsage(ev.usage || {});
        onEvent({ type: "usage", summary: `本轮完成 (in=${usage.inputTokens}, out=${usage.outputTokens})`, payload: usage });
      }
    }

    lines.on("line", line => {
      if (settled || !line.trim()) return;
      let ev;
      try { ev = JSON.parse(line); } catch { return finish(new Error("Claude Code 返回了无效的 stream-json")); }
      try { handleEvent(ev); } catch (err) { finish(err); }
    });
    lines.on("error", finish);
    child.stderr.setEncoding("utf8").on("data", chunk => { stderr = (stderr + chunk).slice(-4096); });
    child.once("error", finish);
    child.stdin.on("error", err => { if (err.code !== "EPIPE") finish(err); });
    child.once("close", (code, exitSignal) => {
      if (settled) return;
      const apiError = result?.terminal_reason === "api_error" || result?.api_error_status >= 400;
      const success = result?.subtype === "success" && result.is_error === false && !apiError;
      if (success && code === 0 && typeof result.result === "string" && result.result.trim()) {
        if (readOnly && !confirmedTools) return finish(new Error("Claude Code 未确认只读权限"));
        if (pendingTools.size) return finish(new Error("Claude Code 工具调用缺少回执"));
        return finish();
      }
      let error;
      if (apiError || result?.is_error === true || /^error_/.test(result?.subtype)) {
        const message = String(result.errors?.[0] || result.result || stderr.trim() || `Claude Code: ${result.subtype}`);
        const diagnostic = apiError && result.api_error_status === 429
          ? message.replace(/^API Error: Request rejected \(429\) · /, "") : message;
        const quota = /^(?:you['’]ve hit your (?:weekly |session )?limit\b|claude (?:ai )?usage limit reached\b)/i.test(diagnostic);
        error = providerFailure(message, acted, quota ? "usage_limit_reached" : result.error?.code || result.error, result.api_error_status);
        if (apiError) {
          error.terminalReason = "api_error";
          error.apiErrorStatus = result.api_error_status;
        }
      } else if (code !== 0) {
        error = workerExitFailure("Claude Code", stderr.trim(), code, exitSignal, acted || Boolean(result), started);
      } else {
        error = new Error("Claude Code 缺少有效的最终结果");
      }
      if (resume && !acted && !success && error.message.replace(/^Error:\s*/, "").trim() === `No conversation found with session ID: ${resume}`) {
        error.staleSession = true;
      } else if (started && !result) {
        error.mayHaveActed = true;
        error.workerExitUnconfirmed = true;
      }
      finish(error);
    });
    try { child.stdin.end(input, "utf8"); } catch (err) { finish(err); }
  }).finally(async () => {
    if (!scratch) return;
    try { await fs.rm(scratch, { recursive: true, force: true, maxRetries: 2 }); }
    catch (err) { console.warn(`Claude Code 审阅临时目录清理失败 (${err.code}): ${scratch}`); }
  });
}
