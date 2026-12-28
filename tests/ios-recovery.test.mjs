import test from "node:test";
import assert from "node:assert/strict";
import { setImmediate as flush } from "node:timers/promises";
import { store } from "../ui/js/store.js";

test("iOS only acknowledges the current hello and its successful snapshot", async t => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const streams = [], reads = [], messages = [];
  globalThis.webkit = { messageHandlers: { agentCompanyIOS: { postMessage: m => messages.push(m) } } };
  globalThis.EventSource = class extends EventTarget {
    constructor() { super(); streams.push(this); }
    hello() { this.dispatchEvent(new MessageEvent("hello", { data: "{}" })); }
    close() { this.closed = true; }
  };
  const { recoverConnection } = await import("../ui/js/main.js");
  const roster = { querySelectorAll: () => [] };
  globalThis.document = { getElementById: id => id === "roster" ? roster : null };
  t.mock.method(globalThis, "fetch", async (path, options) => {
    assert.equal(options.method ?? "GET", "GET");
    if (path === "/api/auth/status") return Response.json({ authenticated: true, authRequired: true });
    assert.equal(path, "/api/state?view=lite");
    // A response body already in flight may finish even after abort().
    const body = Promise.withResolvers();
    reads.push(body);
    return { ok: true, json: () => body.promise };
  });
  const latest = { company: { name: "new" }, decisions: [{ id: "NEW" }] };
  const stale = { company: { name: "old" }, decisions: [] };
  await recoverConnection();
  assert.deepEqual(messages, []);
  assert.equal(reads.length, 0);
  t.mock.timers.tick(15000);
  assert.equal(streams[0].closed, true);
  assert.deepEqual(messages, ["offline"]);
  t.mock.timers.tick(600);
  await flush();
  streams[0].hello();
  streams[1].hello();
  await flush();
  assert.equal(reads.length, 1);
  reads[0].reject(new Error("lost connection"));
  await flush();
  assert.deepEqual(messages, ["offline", "offline"]);
  assert.equal(streams[1].closed, true);

  for (const oldFirst of [true, false]) {
    messages.length = 0;
    store.decisions = [];
    await recoverConnection();
    const old = streams.at(-1);
    old.hello();
    await flush();
    await recoverConnection();
    const current = streams.at(-1);
    current.hello();
    current.hello();
    await flush();
    const [previous, active] = reads.slice(-2);
    assert.deepEqual(messages, []);
    if (oldFirst) {
      previous.resolve(stale);
      await flush();
    }
    // First load has no roster yet; on resume the same employee is already mounted.
    const employee = status => new MessageEvent("employee_state", {
      data: JSON.stringify({ roleId: "dev", status }),
    });
    current.dispatchEvent(employee("working"));
    current.dispatchEvent(employee("idle"));
    old.dispatchEvent(employee("error"));
    active.resolve({ ...latest, employees: [
      { id: "dev", state: { status: "working" } },
      { id: "ops", state: { status: "tripped" } },
    ] });
    await flush();
    if (!oldFirst) {
      previous.resolve(stale);
      await flush();
    }
    old.onerror();
    assert.equal(store.company.name, "new");
    assert.deepEqual(store.employees.map(e => e.state.status), ["idle", "tripped"]);
    assert.deepEqual(store.decisions, [{ id: "NEW" }]);
    assert.deepEqual(messages, ["ready"]);
    assert.equal(current.closed, undefined);
  }
  assert.equal(reads.length, 5);

  // A live decision received during the current GET still wins over its snapshot.
  store.company = null;
  store.selectedRoleId = null;
  await recoverConnection();
  streams.at(-1).hello();
  await flush();
  const decisions = id => new MessageEvent("decisions_updated", {
    data: JSON.stringify({ decisions: [{ id }] }),
  });
  streams.at(-1).dispatchEvent(decisions("LIVE"));
  streams.at(-2).dispatchEvent(decisions("OLD"));
  reads.at(-1).resolve(stale);
  await flush();
  assert.deepEqual(store.decisions, [{ id: "LIVE" }]);
});
