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
async function boot({
  pinned = false,
  confirmAnswer = true,
  pinStatus = 200,
  parking = null, // the volume_parking block of /api/status; null is the legacy app
  parkingInfo = null, // body of GET /api/parking
  status = {}, // shallow overrides of the /api/status body
  scheduleReply = { status: 201, data: {} },
  startReply = { status: 202, data: { state: "stopped", phase: "restore:requested", restore: "started" } },
} = {}) {
  const elements = {};
  const docListeners = {};
  const clock = { offsetMs: 0 };
  // Date with a movable "now" so tests can let minutes pass.
  class FakeDate extends Date {
    constructor(...args) {
      if (args.length === 0) {
        super(Date.now() + clock.offsetMs);
      } else {
        super(...args);
      }
    }

    static now() {
      return Date.now() + clock.offsetMs;
    }
  }
  const server = {
    pinned,
    pinStatus,
    parking,
    parkingInfo,
    scheduleReply,
    startReply,
    calls: [],
    held: {}, // "METHOD /path" -> release function holder (one-shot)
  };
  const confirms = [];
  const timers = new Map();
  const delays = [];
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
    ...status,
    ...(server.parking === null ? {} : { volume_parking: server.parking }),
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
    } else if (key === "GET /api/parking" && server.parkingInfo !== null) {
      data = server.parkingInfo;
    } else if (key === "POST /api/start") {
      status = server.startReply.status;
      data = server.startReply.data;
    } else if (key === "POST /api/stop") {
      if (body && body.force) {
        status = 202;
        data = { state: "stopping" };
      } else {
        status = 409;
        data = { status: "ssm_offline", hint: "force" };
      }
    } else if (key === "PUT /api/schedule") {
      status = server.scheduleReply.status;
      data = server.scheduleReply.data;
    } else if (key === "DELETE /api/schedule") {
      data = { schedule: null };
    } else if (key === "POST /api/reconcile") {
      status = 202;
      data = { reconcile: "started" };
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
    setTimeout(fn, ms) {
      const id = nextTimer++;
      timers.set(id, fn);
      delays.push(ms);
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
    Date: FakeDate,
    Intl,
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
    delays,
    clock,
    getElement,
    toggle,
    hold,
    pinCalls: () => server.calls.filter((c) => c[0] === "PUT" && c[1] === "/api/pin"),
    holdCalls: () => server.calls.filter((c) => c[0] === "POST" && c[1] === "/api/hold"),
    callsTo: (method, route) => server.calls.filter((c) => c[0] === method && c[1] === route),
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


// --- volume parking (#62) ---------------------------------------------------------

const block = (overrides = {}) => ({
  phase: "parked",
  progress: 100,
  flow: "idle",
  step: "parked",
  since: 1,
  updated: 1,
  cycle: "p-20261226T100000Z-1a2b3c",
  eta_s: null,
  eta_basis: "none",
  eta_samples: 0,
  overdue: false,
  stale: false,
  can_start: true,
  start_preempts_park: false,
  error: null,
  poll_after_s: 30,
  ...overrides,
});
const stopped = { phase: "stopped", ssm: { ping: "Offline" }, instance: { id: "i-0123456789abcdef0", state: "stopped", launch_time: null, uptime_seconds: null } };
const info = (overrides = {}) => ({
  data_state: { phase: "parked", label_key: "parked", updated: 1 },
  last_backup: { at: 1766744100, data: { snapshot_gib: 41.3, volume_gb: 100 }, root: { snapshot_gib: 4.1, volume_gb: 30 } },
  cost: {
    session: { compute_usd: null, volumes_usd: null, fast_start_usd: null, total_usd: null },
    last_cycle: { hours: 5.2, total_usd: 0.5 },
    parked_monthly_usd_estimate: 2.27,
  },
  fast_start: { rate_mibps: 300, snapshot_gib: 45.4, usd_per_gib: null, estimated_usd: null },
  schedule: null,
  schedule_limits: { min_lead_s: 120, max_days: 7 },
  ready_email: true,
  ...overrides,
});
const localInput = (date) => {
  const pad = (n) => String(n).padStart(2, "0");
  return `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())}T${pad(date.getHours())}:${pad(date.getMinutes())}`;
};

test("restore phases show the step, ETA and a disabled start button", async () => {
  const env = await boot({
    status: stopped,
    parking: block({ phase: "restore:creating", step: "restoring", flow: "start", eta_s: 95, eta_basis: "history", eta_samples: 4, can_start: false, poll_after_s: 5 }),
    parkingInfo: info(),
  });
  assert.equal(env.getElement("phase").textContent, "Restaurando discos");
  assert.equal(env.getElement("step-restoring").dataset.state, "active");
  assert.equal(env.getElement("step-attaching").dataset.state, "pending");
  assert.equal(env.getElement("steps-start").hidden, false);
  assert.equal(env.getElement("steps-stop").hidden, true);
  const eta = env.getElement("eta");
  assert.equal(eta.hidden, false);
  assert.ok(eta.textContent.includes("≈") && eta.textContent.includes("4 ciclos"), eta.textContent);
  assert.equal(env.getElement("primary-btn").disabled, true);
  assert.equal(env.getElement("primary-btn").textContent, "Encendiendo…");
});

test("backing up shows the real percentage and lets the user start with a confirmation", async () => {
  const backing = block({ phase: "park:snapshotting", step: "backing_up", flow: "stop", progress: 42, start_preempts_park: true, poll_after_s: 15, eta_s: 480, eta_basis: "progress" });
  const env = await boot({ status: stopped, parking: backing, parkingInfo: info() });
  assert.equal(env.getElement("phase").textContent, "Respaldando 42 %");
  assert.equal(env.getElement("phase-progress").value, 42);
  assert.equal(env.getElement("phase-progress").hidden, false);
  assert.equal(env.getElement("step-stopping").dataset.state, "done");
  assert.equal(env.getElement("step-backing_up").dataset.state, "active");
  assert.equal(env.getElement("primary-btn").textContent, "Encender");
  env.getElement("primary-btn").dispatch("click");
  await flush();
  assert.ok(env.confirms[0].includes("cancela"), env.confirms[0]);
  assert.deepEqual(env.callsTo("POST", "/api/start").map((c) => c[2]), [{ fast: false }]);

  const declined = await boot({ status: stopped, parking: backing, parkingInfo: info(), confirmAnswer: false });
  declined.getElement("primary-btn").dispatch("click");
  await flush();
  assert.equal(declined.confirms.length, 1);
  assert.equal(declined.callsTo("POST", "/api/start").length, 0);
});

test("fast start sends fast:true and shows the cost or the missing price", async () => {
  const priced = await boot({
    status: stopped,
    parking: block(),
    parkingInfo: info({ fast_start: { rate_mibps: 300, snapshot_gib: 45.4, usd_per_gib: 0.01, estimated_usd: 0.45 } }),
  });
  assert.equal(priced.getElement("fast-wrap").hidden, false);
  const toggle = priced.getElement("fast-toggle");
  toggle.checked = true;
  toggle.dispatch("change");
  await flush();
  assert.ok(priced.getElement("fast-note").textContent.includes("$0.45"), priced.getElement("fast-note").textContent);
  priced.getElement("primary-btn").dispatch("click");
  await flush();
  assert.deepEqual(priced.callsTo("POST", "/api/start").map((c) => c[2]), [{ fast: true }]);

  const unpriced = await boot({ status: stopped, parking: block(), parkingInfo: info() });
  const other = unpriced.getElement("fast-toggle");
  other.checked = true;
  other.dispatch("change");
  await flush();
  assert.ok(unpriced.getElement("fast-note").textContent.includes("Tarifa no configurada"));
});

test("schedule create sends the epoch and the browser time zone", async () => {
  const env = await boot({ status: stopped, parking: block(), parkingInfo: info() });
  assert.equal(env.getElement("card-schedule").hidden, false);
  assert.equal(env.getElement("schedule-form").hidden, false);
  const value = localInput(new Date(Date.now() + 86400 * 1000));
  env.getElement("schedule-at").value = value;
  env.getElement("schedule-fast").checked = true;
  env.getElement("schedule-form").dispatch("submit");
  env.getElement("schedule-at").value = "2000-01-01T00:00";
  env.getElement("schedule-fast").checked = false;
  await flush();
  const calls = env.callsTo("PUT", "/api/schedule");
  assert.equal(calls.length, 1);
  assert.deepEqual(calls[0][2], {
    at: Math.floor(new Date(value).getTime() / 1000),
    tz: Intl.DateTimeFormat().resolvedOptions().timeZone || "UTC",
    fast: true,
  });
});

test("schedule errors are explained", async () => {
  const value = localInput(new Date(Date.now() + 86400 * 1000));
  const exists = await boot({ status: stopped, parking: block(), parkingInfo: info(), scheduleReply: { status: 409, data: { status: "schedule_exists" } } });
  exists.getElement("schedule-at").value = value;
  exists.getElement("schedule-form").dispatch("submit");
  await flush();
  assert.equal(exists.getElement("schedule-note").textContent, "Ya hay un encendido programado. Cancélalo primero.");

  const past = await boot({ status: stopped, parking: block(), parkingInfo: info(), scheduleReply: { status: 400, data: { status: "bad_request", reason: "at_past" } } });
  past.getElement("schedule-at").value = value;
  past.getElement("schedule-form").dispatch("submit");
  await flush();
  assert.equal(past.getElement("schedule-note").textContent, "La hora debe ser al menos 2 minutos en el futuro.");

  const local = await boot({ status: stopped, parking: block(), parkingInfo: info() });
  local.getElement("schedule-at").value = "2000-01-01T00:00";
  local.getElement("schedule-form").dispatch("submit");
  await flush();
  assert.equal(local.callsTo("PUT", "/api/schedule").length, 0);
  assert.ok(local.getElement("schedule-note").textContent.includes("futuro"));
});

test("cancel deletes after confirming", async () => {
  const env = await boot({
    status: stopped,
    parking: block(),
    parkingInfo: info({ schedule: { at: 1893492000, tz: "America/Santiago", fast: false } }),
  });
  assert.equal(env.getElement("schedule-cancel").hidden, false);
  assert.equal(env.getElement("schedule-form").hidden, true);
  assert.ok(env.getElement("schedule-current").textContent.includes("Programado para"));
  assert.ok(env.getElement("schedule-current").textContent.includes("America/Santiago"));
  env.getElement("schedule-cancel").dispatch("click");
  await flush();
  assert.ok(env.confirms[0].includes("Cancelar") || env.confirms[0].includes("cancelar"));
  assert.equal(env.callsTo("DELETE", "/api/schedule").length, 1);
});

test("failed cycle shows the clear error and the right actions", async () => {
  const env = await boot({
    status: stopped,
    parking: block({
      phase: "failed",
      step: "failed",
      flow: "failed",
      error: { code: "snapshot_error", at: "park:snapshotting", title: "Respaldo falló, el disco sigue intacto", detail: "No se borró nada.", actions: ["reconcile"] },
    }),
    parkingInfo: info(),
  });
  assert.equal(env.getElement("parking-error").hidden, false);
  assert.equal(env.getElement("parking-error-title").textContent, "Respaldo falló, el disco sigue intacto");
  assert.equal(env.getElement("reconcile-btn").hidden, false);
  assert.equal(env.getElement("retry-start").hidden, true);
  env.getElement("reconcile-btn").dispatch("click");
  await flush();
  assert.deepEqual(env.callsTo("POST", "/api/reconcile").map((c) => c[2]), [{}]);
});

const runningOffline = (ping) => ({
  phase: "booting",
  ssm: { ping },
  instance: { id: "i-0123456789abcdef0", state: "running", launch_time: 1, uptime_seconds: 60 },
});

test("a running host that SSM cannot reach can still be stopped (waiting_host)", async () => {
  const env = await boot({
    status: runningOffline("Offline"),
    parking: block({ phase: "started", step: "waiting_host", flow: "start", can_start: false }),
    parkingInfo: info(),
  });
  assert.equal(env.getElement("primary-btn").textContent, "Apagar");
  assert.equal(env.getElement("primary-btn").disabled, false);
  assert.ok(env.getElement("phase-detail").textContent.includes("SSM"), env.getElement("phase-detail").textContent);
  env.getElement("primary-btn").dispatch("click");
  await flush();
  assert.deepEqual(env.callsTo("POST", "/api/stop").map((c) => c[2]), [{ force: false }, { force: true }]);
});

test("a running host still tagged restore:starting can be stopped", async () => {
  const env = await boot({
    status: runningOffline("Offline"),
    parking: block({ phase: "restore:starting", step: "booting", flow: "start", can_start: false }),
    parkingInfo: info(),
  });
  assert.equal(env.getElement("primary-btn").textContent, "Apagar");
  assert.equal(env.getElement("primary-btn").disabled, false);
});

test("a pending instance cannot be stopped while booting", async () => {
  const env = await boot({
    status: { ...runningOffline("unknown"), instance: { id: "i-0123456789abcdef0", state: "pending", launch_time: 1, uptime_seconds: 0 } },
    parking: block({ phase: "restore:starting", step: "booting", flow: "start", can_start: false }),
    parkingInfo: info(),
  });
  assert.equal(env.getElement("primary-btn").textContent, "Encendiendo…");
  assert.equal(env.getElement("primary-btn").disabled, true);
});

test("reconcile stays hidden when the error does not offer it", async () => {
  for (const actions of [["retry_start"], []]) {
    const env = await boot({
      status: stopped,
      parking: block({
        phase: "failed",
        step: "failed",
        flow: "failed",
        error: { code: "x", at: "restore:creating", title: "Falló", detail: "d", actions },
      }),
      parkingInfo: info(),
    });
    assert.equal(env.getElement("parking-error").hidden, false);
    assert.equal(env.getElement("reconcile-btn").hidden, true);
    assert.equal(env.getElement("retry-start").hidden, actions.length === 0);
  }
});

test("polling follows the server hint and backs off when nothing changes", async () => {
  const env = await boot({
    status: stopped,
    parking: block({ phase: "park:snapshotting", step: "backing_up", flow: "stop", progress: 10, poll_after_s: 15 }),
    parkingInfo: info(),
  });
  assert.equal(env.delays.at(-1), 15000);
  env.clock.offsetMs = 11 * 60 * 1000;
  env.fireVisibility();
  await flush();
  assert.equal(env.delays.at(-1), 30000);

  const legacy = await boot({});
  assert.equal(legacy.delays.at(-1), 5000);
});

test("legacy status hides every parking card", async () => {
  const env = await boot({});
  assert.equal(env.getElement("card-schedule").hidden, true);
  assert.equal(env.getElement("card-data").hidden, true);
  assert.equal(env.getElement("fast-wrap").hidden, true);
  assert.equal(env.getElement("parking-error").hidden, true);
  assert.equal(env.getElement("eta").hidden, true);
  assert.equal(env.callsTo("GET", "/api/parking").length, 0);
  assert.equal(env.getElement("phase").textContent, "Lista");
});

test("the info card renders the backup, sizes and costs with textContent", async () => {
  const env = await boot({ status: stopped, parking: block(), parkingInfo: info() });
  assert.equal(env.getElement("card-data").hidden, false);
  assert.equal(env.getElement("data-size").textContent, "41.3 GiB de 100 GiB");
  assert.equal(env.getElement("root-size").textContent, "4.1 GiB de 30 GiB");
  assert.equal(env.getElement("parked-monthly").textContent, "$2.27");
  assert.equal(env.getElement("ready-email").textContent, "Activado");
  assert.ok(env.getElement("data-state").textContent.includes("Apagada y respaldada"));
});

// --- immediate start feedback and cost model (#73) -----------------------------------

const parkedCost = (overrides = {}) => ({
  model: "parked",
  hourly_usd: 0.0821,
  volumes_hourly_usd: 0.0143,
  running_hourly_usd: 0.0964,
  session_usd: 0,
  pin_daily_usd: 2.31,
  ...overrides,
});
const startEta = { eta_s: 40, eta_basis: "history", eta_samples: 5 };
const parkedBlock = () => block({ start_eta: startEta });
const restoring = () =>
  block({ phase: "restore:creating", step: "restoring", flow: "start", eta_s: 30, eta_basis: "history", eta_samples: 5, can_start: false, poll_after_s: 5, start_eta: null });

test("clicking start paints the pending state before the API answers and sends one POST", async () => {
  const env = await boot({ status: stopped, parking: parkedBlock(), parkingInfo: info() });
  const button = env.getElement("primary-btn");
  assert.equal(button.textContent, "Encender");
  const release = env.hold("POST /api/start");
  button.dispatch("click");
  button.dispatch("click");
  button.dispatch("click");
  await flush();
  assert.equal(button.textContent, "Encendiendo…");
  assert.equal(button.disabled, true);
  assert.equal(button.dataset.busy, "1");
  assert.equal(env.getElement("phase").textContent, "Solicitando encendido…");
  assert.equal(env.getElement("steps-start").hidden, false);
  assert.equal(env.getElement("step-restoring").dataset.state, "active");
  assert.equal(env.getElement("eta").hidden, false);
  assert.ok(env.getElement("eta").textContent.includes("≈"), env.getElement("eta").textContent);
  release();
  await flush();
  assert.equal(env.callsTo("POST", "/api/start").length, 1);
});

test("while the server still says parked the pending state holds and polls every 3 s", async () => {
  const env = await boot({ status: stopped, parking: parkedBlock(), parkingInfo: info() });
  const button = env.getElement("primary-btn");
  button.dispatch("click");
  await flush();
  assert.equal(button.textContent, "Encendiendo…");
  assert.equal(button.disabled, true);
  assert.equal(env.getElement("phase").textContent, "Restaurando discos");
  assert.equal(env.delays.at(-1), 3000);
  button.dispatch("click");
  await flush();
  assert.equal(env.callsTo("POST", "/api/start").length, 1);
  env.server.parking = restoring();
  env.fireVisibility();
  await flush();
  assert.equal(env.getElement("phase").textContent, "Restaurando discos");
  assert.equal(env.delays.at(-1), 5000);
  assert.equal(button.dataset.busy, undefined);
  assert.equal(env.callsTo("POST", "/api/start").length, 1);
});

test("a failed start request clears the pending state and explains the error", async () => {
  const env = await boot({ status: stopped, parking: parkedBlock(), parkingInfo: info(), startReply: { status: 502, data: null } });
  const button = env.getElement("primary-btn");
  button.dispatch("click");
  await flush();
  assert.equal(env.getElement("message").textContent, "Error de AWS.");
  assert.equal(env.getElement("message").hidden, false);
  assert.equal(button.textContent, "Encender");
  assert.equal(button.disabled, false);
  assert.equal(button.dataset.busy, undefined);
  assert.equal(env.getElement("phase").textContent, "Apagada y respaldada");
});

const failedErr = { code: "restore_error", at: "restore:creating", title: "Error en el ciclo de discos", detail: "Falló la restauración.", actions: ["retry_start"] };
const failedBlock = (overrides = {}) => block({ phase: "failed", step: "failed", flow: "failed", error: failedErr, start_eta: startEta, ...overrides });

test("retrying from a failed cycle keeps the pending state while the server still says failed", async () => {
  const env = await boot({ status: stopped, parking: failedBlock(), parkingInfo: info() });
  const button = env.getElement("primary-btn");
  button.dispatch("click");
  button.dispatch("click");
  await flush();
  assert.equal(env.callsTo("POST", "/api/start").length, 1);
  assert.equal(button.textContent, "Encendiendo…");
  env.fireVisibility();
  await flush();
  assert.equal(button.textContent, "Encendiendo…");
  assert.equal(button.disabled, true);
  assert.equal(env.delays.at(-1), 3000);
  button.dispatch("click");
  env.getElement("retry-start").dispatch("click");
  await flush();
  assert.equal(env.callsTo("POST", "/api/start").length, 1);
});

test("a new failed cycle after the retry clears the pending state and shows the error", async () => {
  const env = await boot({ status: stopped, parking: failedBlock(), parkingInfo: info() });
  const button = env.getElement("primary-btn");
  button.dispatch("click");
  await flush();
  assert.equal(button.textContent, "Encendiendo…");
  env.server.parking = failedBlock({ updated: 99, since: 98 });
  env.fireVisibility();
  await flush();
  assert.equal(button.dataset.busy, undefined);
  assert.equal(button.disabled, false);
  assert.equal(env.getElement("parking-error").hidden, false);
  assert.equal(env.getElement("parking-error-title").textContent, "Error en el ciclo de discos");
});

test("an unconfirmed start times out after 90 s with an explicit message", async () => {
  const env = await boot({ status: stopped, parking: parkedBlock(), parkingInfo: info() });
  const button = env.getElement("primary-btn");
  button.dispatch("click");
  await flush();
  assert.equal(button.disabled, true);
  env.clock.offsetMs = 91 * 1000;
  env.fireVisibility();
  await flush();
  assert.ok(env.getElement("message").textContent.includes("90 s"), env.getElement("message").textContent);
  assert.equal(env.getElement("message").hidden, false);
  assert.equal(button.textContent, "Encender");
  assert.equal(button.disabled, false);
  assert.equal(button.dataset.busy, undefined);
});

test("restore in_progress is shown as progress, not as an error", async () => {
  const env = await boot({
    status: stopped,
    parking: parkedBlock(),
    parkingInfo: info(),
    startReply: { status: 202, data: { phase: "restore:requested", restore: "in_progress" } },
  });
  env.getElement("primary-btn").dispatch("click");
  await flush();
  assert.equal(env.getElement("message").hidden, true);
  assert.equal(env.getElement("primary-btn").textContent, "Encendiendo…");
  assert.ok(env.getElement("phase-detail").textContent.includes("encendido en curso"), env.getElement("phase-detail").textContent);
});

test("legacy start shows Encendiendo until the phase leaves stopped", async () => {
  const env = await boot({ status: stopped });
  const button = env.getElement("primary-btn");
  assert.equal(button.textContent, "Encender");
  const release = env.hold("POST /api/start");
  button.dispatch("click");
  await flush();
  assert.equal(button.textContent, "Encendiendo…");
  assert.equal(button.disabled, true);
  assert.equal(button.dataset.busy, "1");
  assert.equal(env.getElement("phase").textContent, "Solicitando encendido…");
  release();
  await flush();
  assert.equal(button.textContent, "Encendiendo…");
  assert.equal(env.getElement("phase").textContent, "Encendiendo (EC2)");
  assert.equal(env.delays.at(-1), 3000);
  button.dispatch("click");
  await flush();
  assert.equal(env.callsTo("POST", "/api/start").length, 1);
});

test("parked cost shows backups when off and instance plus disks when on", async () => {
  const env = await boot({
    status: { ...stopped, cost: parkedCost() },
    parking: parkedBlock(),
    parkingInfo: info(),
  });
  assert.equal(env.getElement("cost-parked").hidden, false);
  assert.equal(env.getElement("cost-parked").textContent, "$2.27 / mes");
  assert.equal(env.getElement("cost-running").textContent, "$0.096 / h");
  assert.equal(env.getElement("cost-running").hidden, false);
  assert.equal(env.getElement("cost-note").hidden, false);
  assert.ok(env.getElement("cost-note").textContent.includes("$0.082/h"), env.getElement("cost-note").textContent);
  assert.equal(env.getElement("ebs-monthly").hidden, true);
  assert.equal(env.getElement("ebs-monthly-label").hidden, true);
  assert.equal(env.getElement("volumes-hourly").hidden, false);
  assert.equal(env.getElement("volumes-hourly").textContent, "$0.014 / h");
  assert.equal(env.getElement("hourly").textContent, "$0.082 / h");
  assert.equal(env.getElement("hourly-label").textContent, "Instancia por hora");

  const bound = await boot({
    status: { ...stopped, cost: parkedCost() },
    parking: parkedBlock(),
    parkingInfo: info({ cost: { ...info().cost, parked_monthly_usd_estimate: 6.5, parked_monthly_upper_bound: true } }),
  });
  assert.equal(bound.getElement("cost-parked").textContent, "≤ $6.50 / mes");
  assert.equal(bound.getElement("parked-monthly").textContent, "≤ $6.50");
});

test("always-on cost keeps the old rows and hides the parked ones", async () => {
  const env = await boot({ status: { ...stopped, cost: { model: "always_on", hourly_usd: 0.0821, session_usd: 0, ebs_monthly_usd_estimate: 3.2, pin_daily_usd: 1.97 } } });
  assert.equal(env.getElement("ebs-monthly").hidden, false);
  assert.equal(env.getElement("ebs-monthly").textContent, "$3.20 / mes");
  assert.equal(env.getElement("hourly").textContent, "$0.08 / h");
  assert.equal(env.getElement("hourly-label").textContent, "Tarifa por hora");
  assert.equal(env.getElement("cost-parked").hidden, true);
  assert.equal(env.getElement("cost-running").hidden, true);
  assert.equal(env.getElement("cost-note").hidden, true);
  assert.equal(env.getElement("volumes-hourly").hidden, true);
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
