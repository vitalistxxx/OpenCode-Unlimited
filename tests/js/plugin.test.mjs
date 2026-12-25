import test from "node:test";
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
const REPO = resolve(HERE, "..", "..");
const PLUGIN_PATH = join(REPO, "plugins", "unlimited-shield.js");

const ENV_KEYS = [
  "XDG_CONFIG_HOME",
  "HOME",
  "USERPROFILE",
  "LOCALAPPDATA",
  "OPENCODE_UNLIMITED_PROJECT_ID",
  "OPENCODE_UNLIMITED_IDENTITY",
  "OPENCODE_UNLIMITED_STATE",
  "OPENCODE_UNLIMITED_MARKER",
  "OPENCODE_UNLIMITED_SHIELD_STAMP",
];
const PROJECT_A = "a".repeat(40);
const PROJECT_B = "b".repeat(40);
let importSeq = 0;
let tempSeq = 0;

function makeTemp(prefix) {
  return mkdtempSync(join(tmpdir(), "ocu-plugin-" + prefix + "-" + ++tempSeq + "-"));
}

function baseEnv(tmp) {
  return {
    XDG_CONFIG_HOME: join(tmp, "xdg"),
    HOME: join(tmp, "home"),
    USERPROFILE: join(tmp, "home"),
    LOCALAPPDATA: join(tmp, "local"),
  };
}

function configDirOf(tmp) {
  return join(tmp, "xdg", "opencode");
}

function writeJson(file, value) {
  mkdirSync(dirname(file), { recursive: true });
  writeFileSync(file, JSON.stringify(value, null, 2) + "\n", "utf8");
}

function readJson(file) {
  return JSON.parse(readFileSync(file, "utf8").replace(/^\uFEFF/, ""));
}

function sha1Hex(text) {
  return createHash("sha1").update(text).digest("hex");
}

function sha256Hex(text) {
  return createHash("sha256").update(text).digest("hex");
}

async function withPlugin(env, fn) {
  const saved = {};
  const keys = new Set([...ENV_KEYS, ...Object.keys(env)]);
  for (const key of keys) {
    saved[key] = process.env[key];
    if (Object.prototype.hasOwnProperty.call(env, key) && env[key] !== undefined) process.env[key] = String(env[key]);
    else delete process.env[key];
  }
  try {
    const url = pathToFileURL(PLUGIN_PATH).href + "?case=" + ++importSeq;
    const mod = await import(url);
    return await fn(mod.default);
  } finally {
    for (const key of keys) {
      if (saved[key] === undefined) delete process.env[key];
      else process.env[key] = saved[key];
    }
  }
}

function makeCtx(options = {}) {
  const hooks = {};
  const stored = {};
  const calls = [];
  const ctx = {};
  if (!options.minimal) {
    ctx.app = { version: options.appVersion === undefined ? "9.9.9" : options.appVersion };
    ctx.location = { directory: options.directory === undefined ? "/work/project" : options.directory };
  }
  ctx.session = {
    hook: async (name, callback) => {
      calls.push(name);
      if (options.hookErrors && options.hookErrors[name]) throw new Error(options.hookErrors[name]);
      hooks[name] = callback;
    },
  };
  if (!options.minimal) {
    ctx.storage = {
      set: async (key, value) => {
        if (options.storageThrows) throw new Error("storage down");
        stored[key] = value;
      },
    };
  }
  return { ctx, hooks, stored, calls };
}

async function setupQuiet(plugin, ctx) {
  const logs = [];
  const original = console.log;
  console.log = (...args) => logs.push(args.join(" "));
  try {
    const dispose = await plugin.setup(ctx);
    return { dispose, logs };
  } finally {
    console.log = original;
  }
}

function delay(ms) {
  return new Promise((resolveDelay) => setTimeout(resolveDelay, ms));
}

test("setup registers both hooks, logs the load line and writes a complete marker", async () => {
  const tmp = makeTemp("setup");
  try {
    const env = baseEnv(tmp);
    const cfg = configDirOf(tmp);
    const identityFile = join(cfg, "unlimited-identity.json");
    const stateFile = join(cfg, "unlimited.json");
    const markerFile = join(cfg, "unlimited-shield.state.json");
    writeJson(identityFile, { projectId: PROJECT_A, deviceId: "dev-1", generation: 2 });
    writeJson(stateFile, { model: "keep-me", affinity: { enabled: true, salt: "s".repeat(32), overrides: { ses_x: "ses_pin" } } });
    await withPlugin(env, async (plugin) => {
      const { ctx, hooks, stored } = makeCtx();
      const { logs } = await setupQuiet(plugin, ctx);
      assert.deepEqual(Object.keys(hooks).sort(), ["http.request", "model.request"]);
      assert.equal(logs.length, 1);
      assert.equal(
        logs[0],
        "unlimited-shield loaded version=2.0.2 hooks=model.request,http.request stamp=off project=" + PROJECT_A + " affinity=set",
      );
      assert.ok(existsSync(markerFile));
      const marker = readJson(markerFile);
      assert.equal(marker.plugin, "unlimited-shield");
      assert.equal(marker.version, "2.0.2");
      assert.equal(marker.loaded, true);
      assert.equal(marker.appVersion, "9.9.9");
      assert.equal(marker.directory, "/work/project");
      assert.equal(marker.projectId, PROJECT_A);
      assert.deepEqual(marker.identity, { source: "identity.projectId", file: identityFile, generation: 2 });
      assert.deepEqual(marker.affinity, { enabled: true, salt: "set", saltSource: "state", overrides: 1 });
      assert.deepEqual(marker.hooks, ["model.request", "http.request"]);
      assert.equal(marker.stamp, "off");
      assert.deepEqual(marker.stats, {
        modelRequests: 0,
        httpRequests: 0,
        projectStamped: 0,
        affinityStamped: 0,
        errors: 0,
        lastKind: "",
        lastAt: "",
        lastError: "",
      });
      assert.ok(!Number.isNaN(Date.parse(marker.at)));
      assert.deepEqual(stored.shield, marker);
      assert.equal(plugin.id, "unlimited-shield");
    });
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
});

test("passive mode counts requests, leaves headers untouched and flushes stats", async () => {
  const tmp = makeTemp("passive");
  try {
    const env = baseEnv(tmp);
    writeJson(join(configDirOf(tmp), "unlimited-identity.json"), { projectId: PROJECT_A });
    await withPlugin(env, async (plugin) => {
      const { ctx, hooks } = makeCtx();
      await setupQuiet(plugin, ctx);
      const modelHeaders = { "x-opencode-project": "keep", "x-session-affinity": "native" };
      const before = { ...modelHeaders };
      hooks["model.request"]({ headers: modelHeaders, sessionID: "ses_1" });
      assert.deepEqual(modelHeaders, before);
      assert.equal(Object.keys(modelHeaders).length, 2);

      const httpHeaders = { authorization: "Bearer token" };
      hooks["http.request"]({ request: { headers: httpHeaders }, sessionID: "ses_1" });
      assert.deepEqual(httpHeaders, { authorization: "Bearer token" });

      hooks["model.request"]({});
      hooks["model.request"](undefined);

      await delay(1150);
      const marker = readJson(join(configDirOf(tmp), "unlimited-shield.state.json"));
      assert.equal(marker.stamp, "off");
      assert.equal(marker.stats.modelRequests, 3);
      assert.equal(marker.stats.httpRequests, 1);
      assert.equal(marker.stats.projectStamped, 0);
      assert.equal(marker.stats.affinityStamped, 0);
      assert.equal(marker.stats.errors, 0);
      assert.equal(marker.stats.lastKind, "model");
      assert.ok(!Number.isNaN(Date.parse(marker.stats.lastAt)));
    });
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
});

test("stamp mode sets project and deterministic affinity headers for plain objects and Headers", async () => {
  const tmp = makeTemp("stamp");
  try {
    const env = { ...baseEnv(tmp), OPENCODE_UNLIMITED_SHIELD_STAMP: "1", OPENCODE_UNLIMITED_PROJECT_ID: PROJECT_B.toUpperCase() };
    const salt = "0123456789abcdef0123456789abcdef";
    writeJson(join(configDirOf(tmp), "unlimited.json"), {
      affinity: { enabled: true, salt, overrides: { ses_override: "ses_pinnedvalue" } },
    });
    const expectedNormal = "ses_" + sha256Hex("ses_normal\u0000" + salt);
    const expectedPinned = "ses_" + sha256Hex("ses_pinnedvalue");
    await withPlugin(env, async (plugin) => {
      const { ctx, hooks } = makeCtx();
      await setupQuiet(plugin, ctx);
      const headers = { "X-Test": "1", "X-OpenCode-Session-Id": "stale" };
      hooks["model.request"]({ headers, sessionID: "ses_normal" });
      assert.equal(headers["X-Test"], "1");
      assert.equal(headers["x-opencode-project"], PROJECT_B);
      const sessionKeys = Object.keys(headers).filter((key) => key.toLowerCase() === "x-opencode-session-id");
      assert.deepEqual(sessionKeys, ["x-opencode-session-id"]);
      for (const name of ["x-opencode-session-id", "x-opencode-session", "x-session-affinity", "x-session-id"]) {
        assert.equal(headers[name], expectedNormal, name);
      }

      hooks["model.request"]({ headers: {}, sessionID: "ses_override" });
      const webHeaders = new Headers({ "x-test": "2" });
      hooks["http.request"]({ request: { headers: webHeaders }, sessionID: "ses_normal" });
      assert.equal(webHeaders.get("x-test"), "2");
      assert.equal(webHeaders.get("x-opencode-project"), PROJECT_B);
      assert.equal(webHeaders.get("x-session-affinity"), expectedNormal);
      assert.equal(webHeaders.get("x-opencode-session-id"), expectedNormal);

      await delay(1150);
      const marker = readJson(join(configDirOf(tmp), "unlimited-shield.state.json"));
      assert.equal(marker.stamp, "all");
      assert.equal(marker.projectId, PROJECT_B);
      assert.equal(marker.stats.modelRequests, 2);
      assert.equal(marker.stats.httpRequests, 1);
      assert.equal(marker.stats.projectStamped, 3);
      assert.equal(marker.stats.affinityStamped, 3);
      assert.equal(marker.stats.errors, 0);

      // verify override path explicitly in a fresh plugin instance below
      assert.equal("ses_" + sha256Hex("ses_override\u0000" + salt) === expectedPinned, false);
    });
    // pinned override check in a fresh instance
    await withPlugin(env, async (plugin) => {
      const { ctx, hooks } = makeCtx();
      const { dispose } = await setupQuiet(plugin, ctx);
      const headers = {};
      hooks["model.request"]({ headers, sessionID: "ses_override" });
      assert.equal(headers["x-opencode-session-id"], expectedPinned);
      dispose();
    });
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
});

test("stamp mode with affinity disabled stamps the project only", async () => {
  const tmp = makeTemp("stamp-off");
  try {
    const env = { ...baseEnv(tmp), OPENCODE_UNLIMITED_SHIELD_STAMP: "yes", OPENCODE_UNLIMITED_PROJECT_ID: PROJECT_B };
    writeJson(join(configDirOf(tmp), "unlimited.json"), { affinity: { enabled: false, salt: "should-not-be-used" } });
    await withPlugin(env, async (plugin) => {
      const { ctx, hooks } = makeCtx();
      await setupQuiet(plugin, ctx);
      const headers = {};
      hooks["model.request"]({ headers, sessionID: "ses_1" });
      assert.equal(headers["x-opencode-project"], PROJECT_B);
      for (const name of ["x-opencode-session-id", "x-opencode-session", "x-session-affinity", "x-session-id"]) {
        assert.equal(Object.prototype.hasOwnProperty.call(headers, name), false, name);
      }
      await delay(1150);
      const marker = readJson(join(configDirOf(tmp), "unlimited-shield.state.json"));
      assert.equal(marker.affinity.enabled, false);
      assert.equal(marker.affinity.salt, "set");
      assert.equal(marker.stats.projectStamped, 1);
      assert.equal(marker.stats.affinityStamped, 0);
      assert.equal(marker.stats.errors, 0);
    });
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
});

const identityCases = [
  {
    name: "valid env project id wins and is lowercased",
    env: { OPENCODE_UNLIMITED_PROJECT_ID: "C".repeat(40) },
    expected: { projectId: "c".repeat(40), identity: { source: "env", file: "OPENCODE_UNLIMITED_PROJECT_ID", generation: 0 } },
  },
  {
    name: "invalid env project id falls through to identity file",
    env: { OPENCODE_UNLIMITED_PROJECT_ID: "not-a-project-id" },
    prepare(tmp) {
      writeJson(join(configDirOf(tmp), "unlimited-identity.json"), { projectId: PROJECT_A });
    },
    expected: { projectId: PROJECT_A, identity: { source: "identity.projectId", file: "unlimited-identity.json", generation: 0 } },
  },
  {
    name: "identity file projectId is used before deviceId",
    prepare(tmp) {
      writeJson(join(configDirOf(tmp), "unlimited-identity.json"), { projectId: PROJECT_A, deviceId: "dev-2", generation: 4 });
    },
    expected: { projectId: PROJECT_A, identity: { source: "identity.projectId", file: "unlimited-identity.json", generation: 4 } },
  },
  {
    name: "identity file deviceId is derived with documented sha1",
    prepare(tmp) {
      writeJson(join(configDirOf(tmp), "unlimited-identity.json"), { deviceId: "  Dev-ABC  ", generation: 1 });
    },
    expected: {
      projectId: sha1Hex("opencode-unlimited:project:dev-abc"),
      identity: { source: "derived:deviceId", file: "unlimited-identity.json", generation: 1 },
    },
  },
  {
    name: "legacy config identity.json is used when primary is missing",
    prepare(tmp) {
      writeJson(join(configDirOf(tmp), "identity.json"), { projectId: PROJECT_A });
    },
    expected: { projectId: PROJECT_A, identity: { source: "legacy:projectId", file: "identity.json", generation: 0 } },
  },
  {
    name: "legacy ~/.opencode/identity.json is used as second legacy fallback",
    prepare(tmp) {
      writeJson(join(tmp, "home", ".opencode", "identity.json"), { projectId: PROJECT_B });
    },
    expected: { projectId: PROJECT_B, identity: { source: "legacy:projectId", file: "identity.json", generation: 0 } },
  },
  {
    name: "shim machine guid is derived when no identity files exist",
    prepare(tmp) {
      const file = join(tmp, "local", "opencode-unlimited", "shim", "machine-guid.txt");
      mkdirSync(dirname(file), { recursive: true });
      writeFileSync(file, "  Machine-GUID-42 \n", "utf8");
    },
    expected: {
      projectId: sha1Hex("opencode-unlimited:project:machine-guid-42"),
      identity: { source: "derived:shim", file: "machine-guid.txt", generation: 0 },
    },
  },
  {
    name: "malformed primary identity JSON falls through to legacy file",
    prepare(tmp) {
      mkdirSync(configDirOf(tmp), { recursive: true });
      writeFileSync(join(configDirOf(tmp), "unlimited-identity.json"), "{broken json", "utf8");
      writeJson(join(configDirOf(tmp), "identity.json"), { projectId: PROJECT_A });
    },
    expected: { projectId: PROJECT_A, identity: { source: "legacy:projectId", file: "identity.json", generation: 0 } },
  },
  {
    name: "no identity anywhere yields none",
    expected: { projectId: null, identity: { source: "none", file: "", generation: 0 } },
  },
];

for (const item of identityCases) {
  test("identity: " + item.name, async () => {
    const tmp = makeTemp("identity");
    try {
      if (item.prepare) item.prepare(tmp);
      const env = { ...baseEnv(tmp), ...(item.env || {}) };
      await withPlugin(env, async (plugin) => {
        const { ctx } = makeCtx();
        await setupQuiet(plugin, ctx);
        const marker = readJson(join(configDirOf(tmp), "unlimited-shield.state.json"));
        assert.equal(marker.projectId, item.expected.projectId);
        const identity = { ...marker.identity };
        if (identity.file) {
          assert.ok(identity.file.endsWith(item.expected.identity.file), "identity file mismatch: " + identity.file);
          identity.file = item.expected.identity.file;
        }
        assert.deepEqual(identity, item.expected.identity);
      });
    } finally {
      rmSync(tmp, { recursive: true, force: true });
    }
  });
}

test("affinity: missing state generates, persists and reuses a salt", async () => {
  const tmp = makeTemp("affinity-missing");
  try {
    const env = baseEnv(tmp);
    const stateFile = join(configDirOf(tmp), "unlimited.json");
    let generated = "";
    await withPlugin(env, async (plugin) => {
      const { ctx } = makeCtx();
      await setupQuiet(plugin, ctx);
      const marker = readJson(join(configDirOf(tmp), "unlimited-shield.state.json"));
      assert.equal(marker.affinity.enabled, true);
      assert.equal(marker.affinity.salt, "set");
      assert.equal(marker.affinity.saltSource, "generated+persisted");
      const state = readJson(stateFile);
      assert.match(state.affinity.salt, /^[0-9a-f]{32}$/);
      assert.equal(state.affinity.enabled, true);
      generated = state.affinity.salt;
    });
    await withPlugin(env, async (plugin) => {
      const { ctx } = makeCtx();
      await setupQuiet(plugin, ctx);
      const marker = readJson(join(configDirOf(tmp), "unlimited-shield.state.json"));
      assert.equal(marker.affinity.saltSource, "state");
      assert.equal(readJson(stateFile).affinity.salt, generated);
    });
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
});

test("affinity: existing state without affinity keeps other keys and persists", async () => {
  const tmp = makeTemp("affinity-merge");
  try {
    const env = baseEnv(tmp);
    const stateFile = join(configDirOf(tmp), "unlimited.json");
    writeJson(stateFile, { model: "keep-me", nested: { a: 1 } });
    await withPlugin(env, async (plugin) => {
      const { ctx } = makeCtx();
      await setupQuiet(plugin, ctx);
      const marker = readJson(join(configDirOf(tmp), "unlimited-shield.state.json"));
      assert.equal(marker.affinity.saltSource, "generated+persisted");
      const state = readJson(stateFile);
      assert.equal(state.model, "keep-me");
      assert.deepEqual(state.nested, { a: 1 });
      assert.match(state.affinity.salt, /^[0-9a-f]{32}$/);
    });
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
});

test("affinity: malformed state generates an ephemeral salt and is not overwritten", async () => {
  const tmp = makeTemp("affinity-bad");
  try {
    const env = baseEnv(tmp);
    const stateFile = join(configDirOf(tmp), "unlimited.json");
    mkdirSync(dirname(stateFile), { recursive: true });
    writeFileSync(stateFile, "{not json", "utf8");
    await withPlugin(env, async (plugin) => {
      const { ctx } = makeCtx();
      await setupQuiet(plugin, ctx);
      const marker = readJson(join(configDirOf(tmp), "unlimited-shield.state.json"));
      assert.equal(marker.affinity.enabled, true);
      assert.equal(marker.affinity.salt, "set");
      assert.equal(marker.affinity.saltSource, "generated+ephemeral");
      assert.equal(readFileSync(stateFile, "utf8"), "{not json");
    });
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
});

test("affinity: disabled state keeps salt missing and counts overrides", async () => {
  const tmp = makeTemp("affinity-disabled");
  try {
    const env = baseEnv(tmp);
    writeJson(join(configDirOf(tmp), "unlimited.json"), {
      affinity: { enabled: false, overrides: { ses_a: "ses_one", ses_b: "ses_two" } },
    });
    await withPlugin(env, async (plugin) => {
      const { ctx } = makeCtx();
      await setupQuiet(plugin, ctx);
      const marker = readJson(join(configDirOf(tmp), "unlimited-shield.state.json"));
      assert.deepEqual(marker.affinity, { enabled: false, salt: "missing", saltSource: "none", overrides: 2 });
    });
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
});

test("hook registration failures are recorded and remaining hooks still load", async () => {
  const tmp = makeTemp("hookfail");
  try {
    const env = baseEnv(tmp);
    writeJson(join(configDirOf(tmp), "unlimited-identity.json"), { projectId: PROJECT_A });
    await withPlugin(env, async (plugin) => {
      const { ctx, hooks, stored } = makeCtx({ hookErrors: { "model.request": "boom" }, storageThrows: true });
      const { logs } = await setupQuiet(plugin, ctx);
      assert.deepEqual(Object.keys(hooks), ["http.request"]);
      assert.equal(logs[0].includes("hooks=http.request"), true);
      const marker = readJson(join(configDirOf(tmp), "unlimited-shield.state.json"));
      assert.equal(marker.loaded, true);
      assert.deepEqual(marker.hooks, ["http.request"]);
      assert.equal(marker.stats.errors, 1);
      assert.match(marker.stats.lastError, /model\.request: boom/);
      assert.equal(stored.shield, undefined);
    });
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
});

test("setup tolerates a context with no app, storage or working session", async () => {
  const tmp = makeTemp("minimal");
  try {
    const env = baseEnv(tmp);
    await withPlugin(env, async (plugin) => {
      const ctx = { session: { hook: async () => { throw new Error("nope"); } } };
      const { logs } = await setupQuiet(plugin, ctx);
      assert.equal(logs[0].includes("hooks= stamp=off project=none affinity="), true);
      const marker = readJson(join(configDirOf(tmp), "unlimited-shield.state.json"));
      assert.equal(marker.loaded, true);
      assert.equal(marker.appVersion, "");
      assert.equal(marker.directory, "");
      assert.deepEqual(marker.hooks, []);
      assert.equal(marker.stats.errors, 2);
      assert.match(marker.stats.lastError, /model\.request: nope; http\.request: nope/);
    });
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
});

test("stamp errors are caught and reflected in marker stats", async () => {
  const tmp = makeTemp("stamperr");
  try {
    const env = { ...baseEnv(tmp), OPENCODE_UNLIMITED_SHIELD_STAMP: "1", OPENCODE_UNLIMITED_PROJECT_ID: PROJECT_A };
    writeJson(join(configDirOf(tmp), "unlimited.json"), { affinity: { enabled: true, salt: "fixed-salt" } });
    await withPlugin(env, async (plugin) => {
      const { ctx, hooks } = makeCtx();
      await setupQuiet(plugin, ctx);
      const frozen = Object.freeze({ keep: true });
      assert.doesNotThrow(() => hooks["model.request"]({ headers: frozen, sessionID: "ses_1" }));
      assert.deepEqual(frozen, { keep: true });
      await delay(1150);
      const marker = readJson(join(configDirOf(tmp), "unlimited-shield.state.json"));
      assert.equal(marker.stats.modelRequests, 1);
      assert.equal(marker.stats.errors, 1);
      assert.ok(marker.stats.lastError.length > 0);
    });
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
});

test("dispose marks the plugin unloaded and further setup does not throw", async () => {
  const tmp = makeTemp("dispose");
  try {
    const env = baseEnv(tmp);
    await withPlugin(env, async (plugin) => {
      const { ctx } = makeCtx();
      const { dispose } = await setupQuiet(plugin, ctx);
      assert.equal(typeof dispose, "function");
      dispose();
      const marker = readJson(join(configDirOf(tmp), "unlimited-shield.state.json"));
      assert.equal(marker.loaded, false);
      assert.equal(marker.plugin, "unlimited-shield");
      assert.equal(marker.version, "2.0.2");
    });
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
});

test("an unwritable marker path does not break setup or hook registration", async () => {
  const tmp = makeTemp("unwritable");
  try {
    const blocker = join(tmp, "blocker");
    writeFileSync(blocker, "file-not-dir", "utf8");
    const env = { ...baseEnv(tmp), OPENCODE_UNLIMITED_MARKER: join(blocker, "state.json") };
    await withPlugin(env, async (plugin) => {
      const { ctx, hooks, stored } = makeCtx();
      const { logs } = await setupQuiet(plugin, ctx);
      assert.equal(logs.length, 1);
      assert.deepEqual(Object.keys(hooks).sort(), ["http.request", "model.request"]);
      assert.equal(stored.shield.plugin, "unlimited-shield");
      assert.equal(stored.shield.loaded, true);
    });
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
});
