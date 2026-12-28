import fs from "node:fs";
import path from "node:path";
import { randomUUID } from "node:crypto";
import { spawn } from "node:child_process";

const args = process.argv.slice(2);
if (args[0] === "--version") {
  console.log("2.1.0 (Claude Code fixture)");
  process.exit(0);
}
const flag = name => args.includes(name) ? args[args.indexOf(name) + 1] : null;
const session_id = flag("--resume") || randomUUID();
const prompt = fs.readFileSync(0, "utf8");
const scenario = process.env.TEST_SCENARIO;
const log = path.join(import.meta.dirname, "calls.jsonl");
const attempt = fs.existsSync(log) ? fs.readFileSync(log, "utf8").trim().split("\n").length + 1 : 1;
const tokens = ["AGENT_COMPANY_WORKER_TOKEN", "AGENT_COMPANY_AUTH_TOKEN"].filter(key => key in process.env);
const cwd = process.cwd();
const mode = fs.statSync(cwd).mode & 0o777;
const empty = fs.readdirSync(cwd).length === 0;
const attached = prompt.includes("@fixture.txt") && fs.existsSync("fixture.txt");
fs.appendFileSync(log, JSON.stringify({ args, session_id, prompt, tokens, pid: process.pid, cwd, mode, empty, attached }) + "\n");
const send = obj => console.log(JSON.stringify({ ...obj, session_id }));
if (process.env.TEST_EVENTS) {
  for (const event of JSON.parse(process.env.TEST_EVENTS)) send(event);
  process.exit(0);
}
if (scenario === "stale" && flag("--resume")) {
  console.error(`No conversation found with session ID: ${session_id}`);
  process.exit(1);
}
if (scenario === "retry" && attempt === 1) {
  console.error("503 service unavailable");
  process.exit(1);
}
const tools = scenario === "unsafe" ? ["Bash"] : flag("--tools")?.split(",").filter(Boolean);
if (scenario === "hang") {
  const grandchild = spawn(process.execPath, ["-e", "setInterval(() => {}, 1000)"], { stdio: "ignore" });
  fs.writeFileSync(path.join(import.meta.dirname, "grandchild"), String(grandchild.pid));
}
send({ type: "system", subtype: "init", tools, permissionMode: flag("--permission-mode") });
if (scenario === "hang") {
  send({ type: "assistant", message: { content: [{ type: "text", text: "waiting" }] } });
  await new Promise(() => {});
}
if (scenario === "tool" || scenario === "acted") {
  send({ type: "assistant", message: { content: [{ type: "tool_use", name: "Read", id: "t", input: { file_path: "a.txt" } }] } });
  send({ type: "user", message: { content: [{ type: "tool_result", tool_use_id: "t", content: "Error 503" }] } });
}
send({ type: "assistant", message: { content: [{ type: "text", text: "VERDICT: PASS" }] } });
if (scenario === "truncated") process.exit(0);
if (scenario === "interrupted") {
  console.error("503 after partial output");
  process.exit(1);
}
const result = {
  type: "result", subtype: "success", is_error: false, terminal_reason: "completed", session_id, result: process.env.TEST_REPLY || " 完成 ",
  usage: { input_tokens: 10, cache_creation_input_tokens: 4, cache_read_input_tokens: 6, output_tokens: 7 },
  modelUsage: { sonnet: { inputTokens: 100, outputTokens: 90 } },
};
if (scenario === "quota") Object.assign(result, { is_error: true, result: "You've hit your limit · resets later" });
if (scenario === "api-error") Object.assign(result, { terminal_reason: "api_error", result: "VERDICT: PASS" });
if (scenario === "rate-limit") {
  Object.assign(result, { terminal_reason: "api_error", is_error: true, api_error_status: 429, result: "API Error: Request rejected (429)" });
  process.exitCode = 1;
}
if (scenario === "acted") Object.assign(result, { is_error: true, result: "503 service unavailable" });
if (scenario === "failed") Object.assign(result, { subtype: "error_during_execution", errors: ["fixture failed"] });
if (scenario === "exit") {
  process.exitCode = 1;
  console.error("503 after result");
}
// Split a UTF-8 sequence and omit the final newline.
const bytes = Buffer.from(JSON.stringify(result));
const split = bytes.findIndex(byte => byte >= 128) + 1;
process.stdout.write(bytes.subarray(0, split));
process.stdout.write(bytes.subarray(split));
