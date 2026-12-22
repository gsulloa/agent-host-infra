"use strict";
(function () {
  const VERSION = "4";
  const BACKOFF = [5, 10, 20, 60];
  const HOST_EVERY_MS = 15000;
  const FAILURES_BEFORE_ERROR = 3;
  const STARTUP_TIMEOUT_MS = 10 * 60 * 1000;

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

  function phaseLabel() {
    const phase = app.status.phase;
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
    text("phase-detail", detail.join(" "));
    text("uptime", fmtDuration(s.instance.uptime_seconds));
    text("cost", fmtMoney(s.cost.session_usd));
    renderDetail(s);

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
    if (s.phase === "stopped") {
      button.textContent = "Encender";
      button.disabled = !canAct;
    } else if (s.phase === "booting" || s.phase === "runtime_starting") {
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
      app.failures = 0;
      show("offline", false);
      render();
      schedule(BACKOFF[0]);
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
    const result = await api("POST", "/api/start");
    if (result.status === 401) {
      showLogin();
    } else if (result.status === 200 || result.status === 202) {
      app.startedAt = Date.now();
    } else {
      setMessage(explain(result));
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
      if (app.status.phase === "stopped") {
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
