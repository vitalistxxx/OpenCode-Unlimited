// Minimal local stand-in for the Arman VPN local API (127.0.0.1:10820).
// Used only by the automated tests so the real VPN and service are never touched.
import http from "node:http";
import { writeFileSync } from "node:fs";

function arg(name, fallback = "") {
  const idx = process.argv.indexOf(name);
  if (idx >= 0 && idx + 1 < process.argv.length) return process.argv[idx + 1];
  return fallback;
}

const token = arg("--token", "test-token");
const port = Number(arg("--port", "0"));
const portFile = arg("--portfile", "");

function defaultState() {
  return {
    status: {
      state: { phase: "running", message: "Proxy running" },
      proxy: { listen: "127.0.0.1:10810", upstream: "mock.edge:443" },
      selection: "BG",
      selection_name: "Bulgaria",
      tun: { state: "on" },
      system_proxy: "tun",
      exit: { ipv4: "203.0.113.10", ipv6: "" },
    },
    locations: [
      { code: "BG", name: "Bulgaria", ping_ms: 30 },
      { code: "DE", name: "Germany", ping_ms: 20 },
      { code: "FR", name: "France", ping_ms: 40 },
      { code: "NL", name: "Netherlands", ping_ms: 25 },
      { code: "bad", name: "Invalid Code", ping_ms: 1 },
    ],
    pinged_at: new Date().toISOString(),
    pings: { BG: 30, DE: 20, FR: 40, NL: 25 },
    exits: { BG: "203.0.113.10", DE: "203.0.113.20", FR: "203.0.113.30", NL: "203.0.113.40" },
    exitsV6: {},
    refuseCodes: [],
    freezeCodes: [],
    switchDelayMs: 80,
    powerDelayMs: 80,
    ignorePower: false,
    pingFail: false,
    traceIp: "198.51.100.7",
    traceCountry: "DE",
    traceFail: false,
    requests: [],
    traceCalls: 0,
    pingCalls: 0,
    timers: new Set(),
  };
}

let state = defaultState();

function clone(value) {
  return JSON.parse(JSON.stringify(value));
}

function deepMerge(target, patch) {
  if (!patch || typeof patch !== "object" || Array.isArray(patch)) return patch;
  const out = target && typeof target === "object" && !Array.isArray(target) ? { ...target } : {};
  for (const [key, value] of Object.entries(patch)) {
    if (value && typeof value === "object" && !Array.isArray(value)) out[key] = deepMerge(out[key], value);
    else out[key] = value;
  }
  return out;
}

function clearTimers() {
  for (const timer of state.timers || []) clearTimeout(timer);
  if (state.timers && typeof state.timers.clear === "function") state.timers.clear();
}

function later(ms, fn) {
  const timer = setTimeout(() => {
    try {
      state.timers.delete(timer);
    } catch {
      void 0;
    }
    try {
      fn();
    } catch {
      void 0;
    }
  }, Math.max(0, Number(ms) || 0));
  state.timers.add(timer);
}

function sendJson(res, status, value) {
  const body = JSON.stringify(value);
  res.writeHead(status, { "content-type": "application/json", "content-length": Buffer.byteLength(body) });
  res.end(body);
}

function readBody(req) {
  return new Promise((resolve) => {
    const chunks = [];
    req.on("data", (chunk) => chunks.push(chunk));
    req.on("end", () => {
      const raw = Buffer.concat(chunks).toString("utf8");
      if (!raw) return resolve(null);
      try {
        resolve(JSON.parse(raw));
      } catch {
        resolve(raw);
      }
    });
    req.on("error", () => resolve(null));
  });
}

function applyConfig(patch) {
  if (!patch || typeof patch !== "object") return;
  if (Array.isArray(patch.timers)) {
    clearTimers();
  }
  if (patch.reset) {
    clearTimers();
    state = defaultState();
    return;
  }
  if (patch.status) state.status = clone(patch.status);
  if (patch.statusPatch) state.status = deepMerge(state.status, patch.statusPatch);
  if (patch.locations) state.locations = clone(patch.locations);
  for (const key of [
    "pinged_at",
    "pings",
    "exits",
    "exitsV6",
    "refuseCodes",
    "freezeCodes",
    "switchDelayMs",
    "powerDelayMs",
    "ignorePower",
    "pingFail",
    "traceIp",
    "traceCountry",
    "traceFail",
  ]) {
    if (Object.prototype.hasOwnProperty.call(patch, key)) state[key] = clone(patch[key]);
  }
  if (patch.clearRequests) {
    state.requests = [];
    state.traceCalls = 0;
    state.pingCalls = 0;
  }
}

function summary() {
  return {
    status: state.status,
    locations: state.locations,
    pinged_at: state.pinged_at,
    pings: state.pings,
    exits: state.exits,
    refuseCodes: state.refuseCodes,
    freezeCodes: state.freezeCodes,
    ignorePower: state.ignorePower,
    pingFail: state.pingFail,
    traceIp: state.traceIp,
    traceCountry: state.traceCountry,
    traceFail: state.traceFail,
    requests: state.requests,
    traceCalls: state.traceCalls,
    pingCalls: state.pingCalls,
  };
}

const server = http.createServer(async (req, res) => {
  const url = new URL(req.url || "/", "http://127.0.0.1");
  const path = url.pathname;
  const method = (req.method || "GET").toUpperCase();
  const body = method === "GET" || method === "HEAD" ? null : await readBody(req);

  if (path === "/__config" && method === "POST") {
    applyConfig(body);
    return sendJson(res, 200, { ok: true, state: summary() });
  }
  if (path === "/__reset" && method === "POST") {
    clearTimers();
    state = defaultState();
    return sendJson(res, 200, { ok: true });
  }
  if (path === "/__state" && method === "GET") {
    return sendJson(res, 200, summary());
  }
  if (path === "/trace") {
    state.traceCalls += 1;
    if (state.traceFail) {
      res.writeHead(500, { "content-type": "text/plain" });
      return res.end("trace unavailable\n");
    }
    const text = "ip=" + state.traceIp + "\nloc=" + state.traceCountry + "\nwarp=off\ncolo=TEST\n";
    res.writeHead(200, { "content-type": "text/plain", "content-length": Buffer.byteLength(text) });
    return res.end(text);
  }

  const auth = String(req.headers.authorization || "");
  const authorized = auth === "Bearer " + token;
  if (path.startsWith("/api/")) {
    state.requests.push({ method, path, authorized, body: body === null ? null : clone(body) });
  }
  if (!path.startsWith("/api/")) {
    return sendJson(res, 404, { error: "not found" });
  }
  if (!authorized) {
    return sendJson(res, 401, { error: "unauthorized" });
  }

  if (path === "/api/status" && method === "GET") {
    return sendJson(res, 200, clone(state.status));
  }
  if (path === "/api/locations" && method === "GET") {
    return sendJson(res, 200, { locations: clone(state.locations), pinged_at: state.pinged_at });
  }
  if (path === "/api/locations/ping" && method === "POST") {
    state.pingCalls += 1;
    if (state.pingFail) return sendJson(res, 500, { error: "ping failed" });
    const codes = Array.isArray(body && body.codes) ? body.codes : [];
    for (const code of codes) {
      const item = state.locations.find((loc) => loc.code === code);
      if (!item) continue;
      const value = Number(state.pings[code]);
      item.ping_ms = Number.isFinite(value) && value > 0 ? value : 99;
    }
    state.pinged_at = new Date().toISOString();
    return sendJson(res, 200, { ok: true });
  }
  if (path === "/api/location" && method === "POST") {
    const code = String((body && body.country) || "").toUpperCase();
    if (state.refuseCodes.includes(code)) return sendJson(res, 400, { error: "refused " + code });
    if (!state.freezeCodes.includes(code)) {
      later(state.switchDelayMs, () => {
        const item = state.locations.find((loc) => loc.code === code);
        state.status.selection = code;
        state.status.selection_name = item ? item.name : code;
        const nextV4 = state.exits[code] || "203.0.113." + ((code.charCodeAt(0) + code.charCodeAt(1)) % 200 + 1);
        const nextV6 = state.exitsV6[code] || "";
        state.status.exit = { ipv4: nextV4, ipv6: nextV6 };
      });
    }
    return sendJson(res, 200, { ok: true, country: code });
  }
  if (path === "/api/power" && method === "POST") {
    const on = !(body && body.on === false);
    if (!state.ignorePower) {
      later(state.powerDelayMs, () => {
        if (on) {
          state.status.state = { phase: "running", message: "Proxy running" };
          state.status.tun = { state: "on" };
          state.status.system_proxy = "tun";
          if (!state.status.exit) state.status.exit = { ipv4: "203.0.113.10", ipv6: "" };
        } else {
          state.status.state = { phase: "stopped", message: "Proxy stopped" };
          state.status.tun = { state: "off" };
          state.status.system_proxy = "";
        }
      });
    }
    return sendJson(res, 200, { ok: true, on });
  }
  return sendJson(res, 404, { error: "unknown api path" });
});

server.listen(port, "127.0.0.1", () => {
  const address = server.address();
  if (portFile) {
    writeFileSync(portFile, JSON.stringify({ port: address.port, url: "http://127.0.0.1:" + address.port }), "utf8");
  }
  process.stdout.write("mock-arman listening on http://127.0.0.1:" + address.port + "\n");
});

function shutdown() {
  clearTimers();
  server.close(() => process.exit(0));
  setTimeout(() => process.exit(0), 500).unref();
}
process.on("SIGTERM", shutdown);
process.on("SIGINT", shutdown);
