// Runs lambda/control/static/app.js against a minimal fake DOM (node:vm) and
// simulates the user. Usage: node tests/static/control_app_dom_test.mjs
// Exit 0 when every case passes, 1 otherwise. No network, no files written.
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import vm from "node:vm";
import { fileURLToPath } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");
const APP_JS = fs.readFileSync(path.join(root, "lambda/control/static/app.js"), "utf8");
const APP_PY = fs.readFileSync(path.join(root, "lambda/control/app.py"), "utf8");

async function flush() {
  for (let i = 0; i < 20; i += 1) {
    await new Promise((resolve) => setImmediate(resolve));
  }
}

function makeElement(id) {
  const listeners = {};
  const hidden = { value: false };
  const element = {
    id,
    textContent: "",
    checked: false,
    value: "",
    disabled: false,
    max: "",
    dataset: {},
    children: [],
    classList: {
      toggle(name, force) {
        if (name === "hidden") {
          hidden.value = Boolean(force);
        }
      },
    },
    get hidden() {
      return hidden.value;
    },
    addEventListener(type, fn) {
      (listeners[type] = listeners[type] || []).push(fn);
    },
    dispatch(type, init = {}) {
      const event = { type, target: element, preventDefault() {}, ...init };
      (listeners[type] || []).forEach((fn) => fn(event));
    },
    querySelectorAll() {
      return element.children;
    },
    replaceChildren() {
      element.children = [];
    },
    append() {},
  };
  return element;
}

// Builds a fresh environment, runs app.js and waits for init() to settle.
async function boot({ pinned = false, confirmAnswer = true, pinStatus = 200 } = {}) {
  const elements = {};
  const docListeners = {};
  const server = {
    pinned,
    pinStatus,
    calls: [],
    held: {}, // "METHOD /path" -> release function holder (one-shot)
  };
  const confirms = [];
  const timers = new Map();
  let nextTimer = 1;

  const getElement = (id) => {
    if (!elements[id]) {
      elements[id] = makeElement(id);
      if (id === "hold-chips") {
        elements[id].children = [1800, 3600, 7200, 14400].map((seconds) => {
          const chip = makeElement("chip-" + seconds);
          chip.dataset.seconds = String(seconds);
          return chip;
        });
      }
    }
    return elements[id];
  };

  const document = {
    visibilityState: "visible",
    getElementById: getElement,
    createElement: () => makeElement("created"),
    addEventListener(type, fn) {
      (docListeners[type] = docListeners[type] || []).push(fn);
    },
  };

  const statusBody = () => ({
    instance: { id: "i-0123456789abcdef0", state: "running", launch_time: 0, uptime_seconds: 600 },
    ssm: { ping: "Online" },
    pinned: server.pinned,
    phase: "runtime_starting",
    cost: { hourly_usd: 0.0821, session_usd: 0.01, ebs_monthly_usd_estimate: 3.2, pin_daily_usd: 1.97 },
    limits: { max_uptime_hours: 8, max_hold_hours: 8 },
    server_now: 0,
  });
  const hostBody = () => ({
    health: "healthy",
    host_now: 100,
    hold_until: null,
    shutdown_estimate_seconds: 1800,
    max_uptime_remaining_seconds: 20000,
    idle: { seconds: 0, limit_seconds: 1800, remaining_seconds: 1800, reason: "ok", updated_at: 100 },
  });

  async function fakeFetch(route, options) {
    const method = options.method;
    const key = method + " " + route;
    const body = options.body === undefined ? undefined : JSON.parse(options.body);
    server.calls.push([method, route, body]);
    // The response is snapshotted when the request is made; mutations apply
    // when it is delivered, so a held PUT leaves the server state unchanged.
    let status = 200;
    let data = null;
    let apply = () => {};
    if (key === "GET /api/status") {
      data = statusBody();
    } else if (key === "GET /api/host") {
      data = hostBody();
    } else if (key === "PUT /api/pin") {
      status = server.pinStatus;
      data = {};
      apply = () => {
        if (status === 200) {
          server.pinned = Boolean(body.pinned);
        }
      };
    } else if (key === "POST /api/hold") {
      data = {};
    } else {
      status = 404;
    }
    if (server.held[key]) {
      const gate = server.held[key];
      delete server.held[key];
      await gate.promise;
    }
    apply();
    return { status, json: async () => data };
  }

  function hold(key) {
    let release;
    const promise = new Promise((resolve) => {
      release = resolve;
    });
    server.held[key] = { promise };
    return release;
  }

  const window = {
    setTimeout(fn) {
      const id = nextTimer++;
      timers.set(id, fn);
      return id;
    },
    clearTimeout(id) {
      timers.delete(id);
    },
    confirm(message) {
      confirms.push(message);
      return confirmAnswer;
    },
    location: { hash: "", pathname: "/" },
    history: { replaceState() {} },
  };

  const context = vm.createContext({
    document,
    window,
    navigator: {},
    fetch: fakeFetch,
    Date,
    Number,
    String,
    JSON,
    Math,
    Error,
    Boolean,
    console,
  });
  vm.runInContext(APP_JS, context, { filename: "app.js" });
  await flush();

  const toggle = getElement("pin-toggle");
  return {
    server,
    confirms,
    timers,
    getElement,
    toggle,
    hold,
    pinCalls: () => server.calls.filter((c) => c[0] === "PUT" && c[1] === "/api/pin"),
    holdCalls: () => server.calls.filter((c) => c[0] === "POST" && c[1] === "/api/hold"),
    // Like a browser: the checkbox flips first, then "change" fires.
    clickToggle() {
      toggle.checked = !toggle.checked;
      toggle.dispatch("change");
    },
    fireVisibility() {
      (docListeners.visibilitychange || []).forEach((fn) => fn({ type: "visibilitychange" }));
    },
  };
}

const cases = [];
const test = (name, fn) => cases.push([name, fn]);

test("enabling the pin sends true after asking for confirmation with the daily cost", async () => {
  const env = await boot({ pinned: false });
  assert.equal(env.toggle.checked, false);
  env.clickToggle();
  await flush();
  assert.deepEqual(env.pinCalls().map((c) => c[2]), [{ pinned: true }]);
  assert.equal(env.confirms.length, 1);
  assert.ok(env.confirms[0].includes("$1.97"), env.confirms[0]);
  assert.equal(env.toggle.checked, true);
  assert.equal(env.toggle.disabled, false);
});

test("disabling the pin sends false without confirmation", async () => {
  const env = await boot({ pinned: true });
  assert.equal(env.toggle.checked, true);
  env.clickToggle();
  await flush();
  assert.deepEqual(env.pinCalls().map((c) => c[2]), [{ pinned: false }]);
  assert.equal(env.confirms.length, 0);
  assert.equal(env.toggle.checked, false);
});

test("cancelling the confirmation never calls the API", async () => {
  const env = await boot({ pinned: false, confirmAnswer: false });
  env.clickToggle();
  await flush();
  assert.equal(env.pinCalls().length, 0);
  assert.equal(env.toggle.checked, false);
});

test("polling does not override the switch while the request is in flight", async () => {
  const env = await boot({ pinned: false });
  const release = env.hold("PUT /api/pin");
  env.clickToggle();
  await flush();
  assert.equal(env.timers.size, 0, "act() must pause the polling timer");
  env.fireVisibility();
  await flush();
  assert.equal(env.toggle.checked, true);
  assert.equal(env.toggle.disabled, true);
  release();
  await flush();
  assert.equal(env.toggle.checked, true);
  assert.equal(env.toggle.disabled, false);
  assert.equal(env.timers.size, 1, "exactly one polling timer after the action");
});

test("a stale status response does not revert the switch", async () => {
  const env = await boot({ pinned: false });
  const releaseStale = env.hold("GET /api/status");
  env.fireVisibility(); // status read in flight, will answer pinned:false
  await flush();
  env.clickToggle();
  await flush();
  assert.equal(env.toggle.checked, true);
  releaseStale();
  await flush();
  assert.equal(env.toggle.checked, true);
  assert.equal(env.server.pinned, true);
});

test("a server error reverts the switch and explains it", async () => {
  const env = await boot({ pinned: false, pinStatus: 502 });
  env.clickToggle();
  await flush();
  assert.equal(env.toggle.checked, false);
  const message = env.getElement("message");
  assert.equal(message.textContent, "Error de AWS.");
  assert.equal(message.hidden, false);
});

test("hold reads the values at click time", async () => {
  const env = await boot({ pinned: false });
  env.getElement("hold-chips").children[1].dispatch("click");
  await flush();
  assert.deepEqual(env.holdCalls().map((c) => c[2]), [{ seconds: 3600 }]);

  env.getElement("hold-hours").value = "1";
  env.getElement("hold-minutes").value = "30";
  env.getElement("hold-form").dispatch("submit");
  env.getElement("hold-hours").value = "0";
  env.getElement("hold-minutes").value = "0";
  await flush();
  assert.deepEqual(env.holdCalls().map((c) => c[2]).slice(1), [{ seconds: 5400 }]);
});

test("the visible version matches APP_VERSION", async () => {
  const expected = /^APP_VERSION = "([^"]+)"/m.exec(APP_PY)[1];
  const env = await boot({ pinned: false });
  assert.equal(env.getElement("version").textContent, expected);
});

let failed = 0;
for (const [name, fn] of cases) {
  try {
    await fn();
    console.log("ok   - " + name);
  } catch (error) {
    failed += 1;
    console.log("FAIL - " + name + "\n       " + String(error.message).split("\n").join("\n       "));
  }
}
if (failed > 0) {
  console.log(failed + " of " + cases.length + " cases failed");
  process.exit(1);
}
console.log("all " + cases.length + " cases passed");
