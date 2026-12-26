"use strict";
(function () {
  const VERSION = "5";
  const BACKOFF = [5, 10, 20, 60];
  const HOST_EVERY_MS = 15000;
  const FAILURES_BEFORE_ERROR = 3;
  const STARTUP_TIMEOUT_MS = 10 * 60 * 1000;
  const POLL_STABLE_READY_S = 30;
  const IDLE_BACKOFF_AFTER_MS = 10 * 60 * 1000;
  const POLL_MAX_S = 60;
  const PARKING_EVERY_MS = 120000;
  const SCHEDULE_MIN_LEAD_S = 120;
  const START_STEPS = ["restoring", "attaching", "booting", "waiting_host", "ready"];
  const STOP_STEPS = ["stopping", "backing_up", "parked"];
  const STEP_LABELS = {
    restoring: "Restaurando discos",
    attaching: "Conectando discos",
    booting: "Arrancando",
    waiting_host: "Esperando al host",
    ready: "Lista",
    stopping: "Apagando",
    backing_up: "Respaldando",
    parked: "Apagada y respaldada",
    reconciling: "Reconciliando",
    failed: "Error en el ciclo de discos",
  };

  const el = (id) => document.getElementById(id);
  const text = (id, value) => {
    el(id).textContent = value;
  };
  const show = (id, visible) => {
    el(id).classList.toggle("hidden", !visible);
  };

  const app = {
    status: null,
    host: null,
    lastHost: 0,
    failures: 0,
    timer: null,
    startedAt: 0,
    busy: false,
    authed: false,
    seq: 0,
    parking: null,
    lastParking: 0,
    parkingStep: null,
    fast: false,
    lastStep: null,
    stepSince: 0,
  };

  async function api(method, path, body) {
    const options = {
      method,
      credentials: "same-origin",
      headers: { "content-type": "application/json", "X-Agent-Host": "1" },
    };
    if (body !== undefined) {
      options.body = JSON.stringify(body);
    }
    const response = await fetch(path, options);
    let data = null;
    if (response.status !== 204) {
      try {
        data = await response.json();
      } catch (error) {
        data = null;
      }
    }
    return { status: response.status, data };
  }

  function showLogin() {
    app.authed = false;
    show("view-app", false);
    show("view-login", true);
    el("token").value = "";
  }

  function showApp() {
    app.authed = true;
    show("view-login", false);
    show("view-app", true);
  }

  function fmtDuration(seconds) {
    if (seconds === null || seconds === undefined) {
      return "-";
    }
    const total = Math.max(0, Math.round(seconds));
    const h = Math.floor(total / 3600);
    const m = Math.floor((total % 3600) / 60);
    return h > 0 ? h + " h " + m + " min" : m + " min";
  }

  function fmtMoney(value) {
    return "$" + Number(value).toFixed(2);
  }

  function fmtTime(epoch) {
    return new Date(epoch * 1000).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" });
  }

  function fmtDateTime(epoch) {
    return new Date(epoch * 1000).toLocaleString([], {
      weekday: "short",
      day: "2-digit",
      month: "short",
      hour: "2-digit",
      minute: "2-digit",
    });
  }

  function pad2(value) {
    return String(value).padStart(2, "0");
  }

  // Local YYYY-MM-DDTHH:MM, the value format of <input type="datetime-local">.
  function toLocalInput(date) {
    return (
      date.getFullYear() +
      "-" +
      pad2(date.getMonth() + 1) +
      "-" +
      pad2(date.getDate()) +
      "T" +
      pad2(date.getHours()) +
      ":" +
      pad2(date.getMinutes())
    );
  }

  function fmtSeconds(seconds) {
    if (seconds === null || seconds === undefined) {
      return "-";
    }
    return Math.max(0, Math.round(seconds)) + " s (" + fmtDuration(seconds) + ")";
  }

  function isReady() {
    return (
      app.status !== null &&
      app.status.phase === "runtime_starting" &&
      app.host !== null &&
      app.host.health === "healthy"
    );
  }

  // The volume_parking block of /api/status; null without volume parking.
  function vp() {
    return app.status && app.status.volume_parking ? app.status.volume_parking : null;
  }

  // The new phase experience only applies once DataState carries a v1 cycle.
  function rich() {
    const v = vp();
    return v !== null && v.step !== "legacy";
  }

  function currentStep() {
    const v = vp();
    if (v === null) {
      return null;
    }
    if (v.step === "waiting_host" && isReady()) {
      return "ready";
    }
    return v.step;
  }

  function wantsStart() {
    if (rich()) {
      return vp().can_start === true;
    }
    return app.status.phase === "stopped";
  }

  function phaseLabel() {
    const phase = app.status.phase;
    if (rich()) {
      const step = currentStep();
      if (step === "backing_up") {
        return STEP_LABELS.backing_up + " " + (vp().progress || 0) + " %";
      }
      return STEP_LABELS[step] || "Error";
    }
    if (isReady()) {
      return "Lista";
    }
    const labels = {
      stopped: "Apagada",
      starting: "Encendiendo (EC2)",
      booting: "Arrancando sistema (SSM)",
      runtime_starting: "Iniciando runtime",
      stopping: "Apagando",
    };
    return labels[phase] || "Error";
  }

  function setMessage(message) {
    text("message", message || "");
    show("message", Boolean(message));
  }

  function renderDetail(s) {
    const idle = app.host && app.host.idle ? app.host.idle : null;
    const id = String(s.instance.id || "");
    text("instance-id", id ? id.slice(0, 12) : "-");
    text("hourly", fmtMoney(s.cost.hourly_usd) + " / h");
    text("ebs-monthly", fmtMoney(s.cost.ebs_monthly_usd_estimate) + " / mes");
    text("idle-seconds", idle ? fmtSeconds(idle.seconds) : "-");
    text("idle-limit", idle ? fmtSeconds(idle.limit_seconds) : "-");
    text("idle-remaining", idle ? fmtSeconds(idle.remaining_seconds) : "-");
    text("max-uptime-remaining", app.host ? fmtSeconds(app.host.max_uptime_remaining_seconds) : "-");
    text("idle-reason", idle && idle.reason ? idle.reason : "-");
    text("idle-updated", idle && idle.updated_at ? fmtTime(idle.updated_at) : "-");
  }

  function renderSteps(v) {
    const step = currentStep();
    const start = v !== null && v.flow === "start";
    const stop = v !== null && (v.flow === "stop" || (v.flow === "idle" && v.step === "parked"));
    show("steps-start", start);
    show("steps-stop", stop);
    show("phase-progress", v !== null && v.step === "backing_up");
    if (v !== null && v.step === "backing_up") {
      el("phase-progress").value = v.progress || 0;
    }
    [
      [START_STEPS, start],
      [STOP_STEPS, stop],
    ].forEach(([order, active]) => {
      const done = step === "ready" || step === "parked";
      const index = order.indexOf(step);
      order.forEach((name, position) => {
        let state = "pending";
        if (active && (done || position < index)) {
          state = "done";
        } else if (active && position === index) {
          state = "active";
        }
        el("step-" + name).dataset.state = state;
      });
    });
  }

  function renderEta(v) {
    const terminal = v === null || ["parked", "failed", "reconciling", "ready"].indexOf(currentStep()) !== -1;
    const known = !terminal && v.eta_s !== null && v.eta_s !== undefined;
    show("eta", known);
    if (!known) {
      text("eta", "");
      return;
    }
    const basis = {
      history: " (según " + v.eta_samples + " ciclos)",
      progress: " (según el progreso del respaldo)",
      default: " (estimación sin historial)",
    };
    const amount = v.eta_s < 60 ? "menos de 1 min" : fmtDuration(v.eta_s);
    let message = "≈ " + amount + (basis[v.eta_basis] || "");
    if (v.overdue) {
      message = "Tardando más de lo habitual. " + message;
    }
    text("eta", message);
  }

  function renderError(v) {
    const error = v !== null ? v.error : null;
    show("parking-error", Boolean(error));
    const actions = error && error.actions ? error.actions : [];
    text("parking-error-title", error ? error.title : "");
    text("parking-error-detail", error ? error.detail : "");
    show("retry-start", actions.indexOf("retry_start") !== -1);
    show("reconcile-btn", actions.indexOf("reconcile") !== -1);
    el("retry-start").disabled = app.busy;
    el("reconcile-btn").disabled = app.busy;
  }

  function renderFast(v) {
    const visible = v !== null && v.can_start === true;
    show("fast-wrap", visible);
    show("fast-note", visible);
    el("fast-toggle").checked = app.fast;
    el("fast-toggle").disabled = app.busy;
    const info = app.parking && app.parking.fast_start ? app.parking.fast_start : null;
    let note = "";
    if (visible && info && app.fast) {
      note = "Inicializa los discos a " + info.rate_mibps + " MiB/s. ";
      if (info.estimated_usd !== null && info.estimated_usd !== undefined) {
        note += "Costo estimado ≈ " + fmtMoney(info.estimated_usd) + " (" + info.snapshot_gib + " GiB).";
      } else {
        note += "Tarifa no configurada: revisa el precio de EBS.";
      }
    }
    text("fast-note", note);
  }

  function renderSchedule(v) {
    show("card-schedule", v !== null);
    if (v === null) {
      return;
    }
    const info = app.parking ? app.parking.schedule : null;
    const has = Boolean(info);
    show("schedule-form", !has);
    show("schedule-cancel", has);
    el("schedule-cancel").disabled = app.busy;
    el("schedule-create").disabled = app.busy;
    if (has) {
      text(
        "schedule-current",
        "Programado para " + fmtDateTime(info.at) + (info.fast ? " con arranque rápido" : "") + " (" + info.tz + ")"
      );
    } else {
      text("schedule-current", "Sin encendido programado.");
      const limits = app.parking && app.parking.schedule_limits ? app.parking.schedule_limits : null;
      const maxDays = limits ? limits.max_days : 7;
      el("schedule-at").min = toLocalInput(new Date(Date.now() + SCHEDULE_MIN_LEAD_S * 1000));
      el("schedule-at").max = toLocalInput(new Date(Date.now() + maxDays * 86400 * 1000));
    }
  }

  function renderData(v) {
    show("card-data", v !== null);
    if (v === null) {
      return;
    }
    const info = app.parking;
    const dash = "-";
    const gib = (part) =>
      part && part.snapshot_gib !== null && part.snapshot_gib !== undefined
        ? part.snapshot_gib + " GiB de " + part.volume_gb + " GiB"
        : dash;
    const money = (value) => (value === null || value === undefined ? dash : fmtMoney(value));
    const label = STEP_LABELS[currentStep()] || "Sin ciclo de discos";
    text("data-state", v.phase ? label + " (" + v.phase + ")" : label);
    const backup = info ? info.last_backup : null;
    text("last-backup", backup && backup.at ? fmtDateTime(backup.at) : dash);
    text("data-size", backup ? gib(backup.data) : dash);
    text("root-size", backup ? gib(backup.root) : dash);
    const cost = info ? info.cost : null;
    text("cycle-cost", cost ? money(cost.session.total_usd) : dash);
    text(
      "last-cycle-cost",
      cost && cost.last_cycle ? money(cost.last_cycle.total_usd) + " (" + cost.last_cycle.hours + " h)" : dash
    );
    text("parked-monthly", cost ? money(cost.parked_monthly_usd_estimate) : dash);
    text("ready-email", info ? (info.ready_email ? "Activado" : "Sin email configurado") : dash);
  }

  function renderParking() {
    const v = vp();
    const live = rich() ? v : null;
    renderSteps(live);
    renderEta(live);
    renderError(live);
    renderFast(v);
    renderSchedule(v);
    renderData(v);
  }

  function render() {
    const s = app.status;
    if (s === null) {
      return;
    }
    text("phase", phaseLabel());
    const detail = [];
    if (app.host && app.host.health === "update_pending") {
      detail.push("El host necesita el bundle nuevo (update_pending): ejecuta make provision.");
    }
    if (app.host && app.host.health === "unhealthy" && s.phase === "runtime_starting") {
      detail.push("El runtime todavía no responde.");
    }
    if (
      rich() &&
      s.instance &&
      s.instance.state === "running" &&
      (vp().step === "booting" || vp().step === "waiting_host") &&
      s.ssm.ping !== "Online"
    ) {
      detail.push("Host encendido, esperando que SSM responda. Puedes apagarlo si tarda demasiado.");
    }
    text("phase-detail", detail.join(" "));
    text("uptime", fmtDuration(s.instance.uptime_seconds));
    text("cost", fmtMoney(s.cost.session_usd));
    renderDetail(s);
    renderParking();

    let shutdown = "-";
    let holdUntil = "-";
    if (app.host && s.phase === "runtime_starting") {
      shutdown = s.pinned ? "Sin apagado automático" : fmtDuration(app.host.shutdown_estimate_seconds);
      if (app.host.hold_until && app.host.hold_until > app.host.host_now) {
        holdUntil = fmtTime(app.host.hold_until);
      }
    }
    text("shutdown", shutdown);
    text("hold-until", holdUntil);
    show("pin-banner", s.pinned);
    const pinToggle = el("pin-toggle");
    pinToggle.disabled = app.busy;
    // While an action runs, the switch shows the user's choice; the final tick
    // of act() restores the server state.
    if (!app.busy) {
      pinToggle.checked = s.pinned;
    }
    text(
      "pin-note",
      "Costo aproximado con pin: " + fmtMoney(s.cost.pin_daily_usd) + " por día."
    );
    text(
      "hold-note",
      "El hold no evita el apagado por max uptime (" + s.limits.max_uptime_hours + " h)."
    );
    el("hold-hours").max = String(s.limits.max_hold_hours);

    const button = el("primary-btn");
    const canAct = !app.busy;
    const step = rich() ? vp().step : null;
    const hostRunning = s.instance && s.instance.state === "running";
    if (wantsStart()) {
      button.textContent = "Encender";
      button.disabled = !canAct;
    } else if (hostRunning && (step === "booting" || step === "waiting_host")) {
      // The instance bills while running: stopping stays available even if SSM never
      // answers (stopHost falls back to a confirmed forced stop), as on main.
      button.textContent = "Apagar";
      button.disabled = !canAct;
    } else if (step === "restoring" || step === "attaching" || step === "booting") {
      button.textContent = "Encendiendo…";
      button.disabled = true;
    } else if (
      step === "waiting_host" ||
      ((step === null || step === "failed") && (s.phase === "booting" || s.phase === "runtime_starting"))
    ) {
      button.textContent = "Apagar";
      button.disabled = !canAct;
    } else {
      button.textContent = s.phase === "stopping" ? "Apagando…" : "Espera…";
      button.disabled = true;
    }
    const holdOk = s.phase === "runtime_starting" && !app.busy;
    el("hold-clear").disabled = !holdOk;
    el("hold-chips")
      .querySelectorAll("button")
      .forEach((chip) => {
        chip.disabled = !holdOk;
      });
    text("version", VERSION);
    text("last-sync", new Date().toLocaleTimeString());

    const slow =
      app.startedAt > 0 &&
      !isReady() &&
      s.phase !== "stopped" &&
      Date.now() - app.startedAt > STARTUP_TIMEOUT_MS;
    show("startup-error", slow);
    if (isReady()) {
      app.startedAt = 0;
    }
  }

  function schedule(seconds) {
    window.clearTimeout(app.timer);
    app.timer = null;
    if (document.visibilityState !== "visible" || !app.authed) {
      return;
    }
    app.timer = window.setTimeout(tick, seconds * 1000);
  }

  async function refreshHost() {
    if (Date.now() - app.lastHost < HOST_EVERY_MS) {
      return;
    }
    app.lastHost = Date.now();
    const result = await api("GET", "/api/host");
    if (result.status === 200) {
      app.host = result.data;
    } else if (result.status === 401) {
      showLogin();
    } else {
      app.host = null;
    }
  }

  async function refreshParking(force) {
    if (vp() === null) {
      app.parking = null;
      return;
    }
    const step = currentStep();
    const settled = step === "parked" || step === "waiting_host" || step === "failed";
    const changed = settled && step !== app.parkingStep;
    if (!force && !changed && Date.now() - app.lastParking < PARKING_EVERY_MS) {
      return;
    }
    app.lastParking = Date.now();
    app.parkingStep = step;
    const result = await api("GET", "/api/parking");
    if (result.status === 200) {
      app.parking = result.data;
    } else if (result.status === 401) {
      showLogin();
    }
  }

  // Server hint per phase; doubles after 10 minutes without a phase change.
  function nextInterval() {
    const v = vp();
    if (v === null) {
      return BACKOFF[0];
    }
    let base = isReady() ? POLL_STABLE_READY_S : v.poll_after_s || BACKOFF[0];
    if (app.stepSince && Date.now() - app.stepSince > IDLE_BACKOFF_AFTER_MS) {
      base = Math.min(POLL_MAX_S, base * 2);
    }
    return base;
  }

  function trackStep() {
    const step = currentStep();
    if (step !== app.lastStep) {
      app.lastStep = step;
      app.stepSince = Date.now();
    }
  }

  async function tick() {
    if (document.visibilityState !== "visible") {
      return;
    }
    const seq = ++app.seq;
    try {
      const result = await api("GET", "/api/status");
      if (seq !== app.seq) {
        return; // a newer tick or an action owns rendering and scheduling
      }
      if (result.status === 401) {
        showLogin();
        return;
      }
      if (result.status !== 200) {
        throw new Error("status " + result.status);
      }
      app.status = result.data;
      if (app.status.phase === "runtime_starting") {
        await refreshHost();
        if (seq !== app.seq) {
          return;
        }
      } else {
        app.host = null;
        app.lastHost = 0;
      }
      await refreshParking(false);
      if (seq !== app.seq) {
        return;
      }
      trackStep();
      app.failures = 0;
      show("offline", false);
      render();
      schedule(nextInterval());
    } catch (error) {
      if (seq !== app.seq) {
        return;
      }
      app.failures += 1;
      show("offline", true);
      if (app.failures >= FAILURES_BEFORE_ERROR) {
        text("phase", "Error");
      }
      schedule(BACKOFF[Math.min(app.failures, BACKOFF.length - 1)]);
    }
  }

  async function act(action) {
    if (app.busy) {
      return;
    }
    app.busy = true;
    app.stepSince = Date.now();
    app.seq += 1; // discard status reads started before the action
    window.clearTimeout(app.timer);
    app.timer = null;
    setMessage("");
    render();
    try {
      await action();
    } catch (error) {
      setMessage("No se pudo completar la acción. Revisa tu conexión.");
    } finally {
      app.busy = false;
      await tick();
    }
  }

  function explain(result) {
    const messages = {
      401: "La sesión expiró.",
      403: "Solicitud rechazada.",
      409: "No disponible en este estado.",
      429: "La app está en pausa.",
      502: "Error de AWS.",
      504: "El host no respondió a tiempo.",
    };
    return messages[result.status] || "Error inesperado (" + result.status + ").";
  }

  async function startHost() {
    const v = vp();
    if (v !== null && v.start_preempts_park) {
      const message =
        v.phase === "park:verifying"
          ? "El respaldo está terminando. El host encenderá cuando termine (desde el respaldo nuevo). ¿Encender?"
          : "Hay un respaldo en curso. Encender lo cancela y vuelve a conectar los discos. ¿Encender?";
      if (!window.confirm(message)) {
        return;
      }
    }
    const result = v !== null ? await api("POST", "/api/start", { fast: app.fast }) : await api("POST", "/api/start");
    if (result.status === 401) {
      showLogin();
    } else if (result.status === 200 || result.status === 202) {
      app.startedAt = Date.now();
      app.lastParking = 0;
    } else {
      setMessage(explain(result));
    }
  }

  function scheduleMessage(message) {
    text("schedule-note", message);
    el("schedule-note").classList.toggle("error", Boolean(message));
  }

  async function createSchedule(at, tz, fast) {
    const result = await api("PUT", "/api/schedule", { at, tz, fast });
    if (result.status === 401) {
      showLogin();
    } else if (result.status === 201) {
      scheduleMessage("");
      app.lastParking = 0;
    } else if (result.status === 409 && result.data && result.data.status === "schedule_exists") {
      scheduleMessage("Ya hay un encendido programado. Cancélalo primero.");
      app.lastParking = 0;
    } else if (result.status === 400 && result.data) {
      const limits = app.parking && app.parking.schedule_limits ? app.parking.schedule_limits : { max_days: 7 };
      const reasons = {
        at_past: "La hora debe ser al menos 2 minutos en el futuro.",
        at_too_far: "Como máximo " + limits.max_days + " días.",
      };
      scheduleMessage(reasons[result.data.reason] || "Fecha inválida.");
    } else {
      scheduleMessage(explain(result));
    }
  }

  async function deleteSchedule() {
    const result = await api("DELETE", "/api/schedule");
    if (result.status === 401) {
      showLogin();
    } else if (result.status === 200) {
      scheduleMessage("");
      app.lastParking = 0;
    } else {
      scheduleMessage(explain(result));
    }
  }

  async function reconcile() {
    const result = await api("POST", "/api/reconcile", {});
    if (result.status === 401) {
      showLogin();
    } else if (result.status === 409 && result.data && result.data.status === "not_needed") {
      setMessage("No hay nada que reconciliar.");
    } else if (result.status !== 202) {
      setMessage(explain(result));
    } else {
      app.lastParking = 0;
    }
  }

  async function stopHost() {
    if (!window.confirm("¿Apagar el host? Se cerrará el runtime de forma ordenada.")) {
      return;
    }
    let result = await api("POST", "/api/stop", { force: false });
    if (result.status === 409 && result.data && result.data.hint === "force") {
      if (
        !window.confirm("SSM no responde. ¿Apagado forzado? No se ejecuta el cierre ordenado.") ||
        !window.confirm("Confirma de nuevo: el apagado forzado puede interrumpir trabajo en curso.")
      ) {
        return;
      }
      result = await api("POST", "/api/stop", { force: true });
    }
    if (result.status === 401) {
      showLogin();
    } else if (result.status !== 200 && result.status !== 202) {
      setMessage(explain(result));
    }
  }

  async function setHold(seconds) {
    const max = app.status.limits.max_hold_hours * 3600;
    if (!Number.isInteger(seconds) || seconds < 0 || seconds > max) {
      setMessage("El hold debe estar entre 0 y " + app.status.limits.max_hold_hours + " h.");
      return;
    }
    const result = await api("POST", "/api/hold", { seconds });
    if (result.status === 401) {
      showLogin();
    } else if (result.status === 409 && result.data && result.data.status === "update_pending") {
      setMessage("El host necesita el bundle nuevo: ejecuta make provision.");
    } else if (result.status !== 200) {
      setMessage(explain(result));
    } else {
      app.lastHost = 0;
    }
  }

  async function setPin(pinned) {
    if (pinned) {
      const cost = fmtMoney(app.status.cost.pin_daily_usd);
      const ok = window.confirm(
        "La máquina no se apagará sola ni por max uptime. Costo ≈ " + cost + "/día. ¿Activar pin?"
      );
      if (!ok) {
        el("pin-toggle").checked = false;
        return;
      }
    }
    const result = await api("PUT", "/api/pin", { pinned });
    if (result.status === 401) {
      showLogin();
    } else if (result.status !== 200) {
      el("pin-toggle").checked = !pinned;
      setMessage(explain(result));
    }
  }

  function commandBlock(label, command) {
    const wrap = document.createElement("div");
    const title = document.createElement("p");
    title.className = "muted";
    title.textContent = label;
    const pre = document.createElement("pre");
    pre.textContent = command;
    const copy = document.createElement("button");
    copy.type = "button";
    copy.textContent = "Copiar";
    copy.addEventListener("click", () => {
      navigator.clipboard.writeText(command).then(
        () => {
          copy.textContent = "Copiado";
        },
        () => {
          copy.textContent = "No se pudo copiar";
        }
      );
    });
    wrap.append(title, pre, copy);
    return wrap;
  }

  async function loadConnect() {
    const result = await api("GET", "/api/connect");
    const list = el("connect-list");
    list.replaceChildren();
    if (result.status === 401) {
      showLogin();
      return;
    }
    if (result.status !== 200) {
      setMessage(explain(result));
      return;
    }
    list.append(commandBlock("Sesión SSM", result.data.ssm_session));
    result.data.port_forward.forEach((command, index) => {
      list.append(commandBlock("Port forward " + (index + 1), command));
    });
    list.append(commandBlock("~/.ssh/config", result.data.ssh_config));
  }

  async function login(event) {
    event.preventDefault();
    const input = el("token");
    // Pasted tokens often carry a trailing newline or space; the server still
    // compares the exact value in constant time.
    const token = input.value.trim();
    input.value = "";
    show("login-error", false);
    try {
      const result = await api("POST", "/api/session", { token });
      if (result.status === 204) {
        showApp();
        await tick();
        maybeStartShortcut();
      } else {
        text("login-error", result.status === 401 ? "Token inválido." : explain(result));
        show("login-error", true);
      }
    } catch (error) {
      text("login-error", "Sin conexión.");
      show("login-error", true);
    }
  }

  async function logout() {
    try {
      await api("DELETE", "/api/session");
    } finally {
      window.clearTimeout(app.timer);
      app.status = null;
      app.host = null;
      showLogin();
    }
  }

  // The #start shortcut never mutates by itself: it only asks first.
  function maybeStartShortcut() {
    if (window.location.hash !== "#start") {
      return;
    }
    window.history.replaceState(null, "", window.location.pathname);
    if (app.status && app.status.phase === "stopped" && window.confirm("¿Encender el host?")) {
      act(startHost);
    }
  }

  function bind() {
    el("login-form").addEventListener("submit", login);
    el("logout").addEventListener("click", logout);
    el("primary-btn").addEventListener("click", () => {
      if (wantsStart()) {
        act(startHost);
      } else {
        act(stopHost);
      }
    });
    el("hold-chips")
      .querySelectorAll("button")
      .forEach((chip) => {
        chip.addEventListener("click", () => {
          const seconds = Number(chip.dataset.seconds);
          act(() => setHold(seconds));
        });
      });
    el("hold-form").addEventListener("submit", (event) => {
      event.preventDefault();
      const hours = Number(el("hold-hours").value);
      const minutes = Number(el("hold-minutes").value);
      act(() => setHold(hours * 3600 + minutes * 60));
    });
    el("hold-clear").addEventListener("click", () => act(() => setHold(0)));
    el("pin-toggle").addEventListener("change", (event) => {
      const want = event.target.checked; // read before act(): render() resets the switch
      act(() => setPin(want));
    });
    el("fast-toggle").addEventListener("change", (event) => {
      const want = event.target.checked; // read before render() resets the switch
      app.fast = want;
      render();
    });
    el("schedule-form").addEventListener("submit", (event) => {
      event.preventDefault();
      // Read the form before act(): render() runs first and must not reset it.
      const value = el("schedule-at").value;
      const fast = el("schedule-fast").checked;
      const at = Math.floor(new Date(value).getTime() / 1000);
      const tz = Intl.DateTimeFormat().resolvedOptions().timeZone || "UTC";
      const limits = app.parking && app.parking.schedule_limits ? app.parking.schedule_limits : { max_days: 7 };
      const now = Math.floor(Date.now() / 1000);
      if (!Number.isFinite(at) || at < now + SCHEDULE_MIN_LEAD_S) {
        scheduleMessage("La hora debe ser al menos 2 minutos en el futuro.");
        return;
      }
      if (at > now + limits.max_days * 86400) {
        scheduleMessage("Como máximo " + limits.max_days + " días.");
        return;
      }
      act(() => createSchedule(at, tz, fast));
    });
    el("schedule-cancel").addEventListener("click", () => {
      if (window.confirm("¿Cancelar el encendido programado?")) {
        act(deleteSchedule);
      }
    });
    el("retry-start").addEventListener("click", () => act(startHost));
    el("reconcile-btn").addEventListener("click", () => {
      if (window.confirm("Reconciliar revisa los discos y termina el ciclo pendiente. ¿Continuar?")) {
        act(reconcile);
      }
    });
    el("connect-load").addEventListener("click", loadConnect);
    document.addEventListener("visibilitychange", () => {
      if (document.visibilityState === "visible" && app.authed) {
        tick();
      } else {
        window.clearTimeout(app.timer);
      }
    });
  }

  async function init() {
    bind();
    text("version", VERSION);
    if ("serviceWorker" in navigator) {
      navigator.serviceWorker.register("/sw.js", { scope: "/" }).catch(() => {});
    }
    try {
      const result = await api("GET", "/api/status");
      if (result.status === 200) {
        showApp();
        app.status = result.data;
        render();
        await tick();
        maybeStartShortcut();
      } else if (result.status === 401) {
        showLogin();
      } else {
        offlineStart();
      }
    } catch (error) {
      offlineStart();
    }
  }

  // No network (or a transient server error) on open: keep the session view
  // and retry with backoff. Only a 401 sends the user to the login.
  function offlineStart() {
    showApp();
    text("phase", "Sin conexión");
    show("offline", true);
    app.failures = 1;
    schedule(BACKOFF[0]);
  }

  init();
})();
