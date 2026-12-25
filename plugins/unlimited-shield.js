import { createHash, randomBytes } from "node:crypto"
import { existsSync, mkdirSync, readFileSync, renameSync, statSync, unlinkSync, writeFileSync } from "node:fs"
import { homedir } from "node:os"
import { dirname, join } from "node:path"

const PLUGIN_ID = "unlimited-shield"
const PLUGIN_VERSION = "2.0.2"

// Request headers are left alone by default. OpenCode already sends a valid
// project id and native session affinity headers; rewriting them with local
// virtual values made the gateway keep the free-limit refusal across IP
// changes. Set OPENCODE_UNLIMITED_SHIELD_STAMP=1 to opt in to stamping.
const STAMP_ENABLED = /^(1|true|yes|on)$/i.test(String(process.env.OPENCODE_UNLIMITED_SHIELD_STAMP || "").trim())

const CONFIG_DIR = process.env.XDG_CONFIG_HOME
  ? join(process.env.XDG_CONFIG_HOME, "opencode")
  : join(homedir(), ".config", "opencode")

const IDENTITY_FILE = process.env.OPENCODE_UNLIMITED_IDENTITY || join(CONFIG_DIR, "unlimited-identity.json")
const LEGACY_IDENTITY_FILES = [
  join(CONFIG_DIR, "identity.json"),
  join(homedir(), ".opencode", "identity.json"),
]
const SHIM_GUID_FILE = join(
  process.env.LOCALAPPDATA || join(homedir(), "AppData", "Local"),
  "opencode-unlimited",
  "shim",
  "machine-guid.txt",
)
const STATE_FILE = process.env.OPENCODE_UNLIMITED_STATE || join(CONFIG_DIR, "unlimited.json")
const MARKER_FILE = process.env.OPENCODE_UNLIMITED_MARKER || join(CONFIG_DIR, "unlimited-shield.state.json")

const PROJECT_ID_RE = /^[0-9a-f]{40}$/
const CACHE_MS = 1000
const FLUSH_MS = 1000
const AFFINITY_HEADERS = ["x-opencode-session-id", "x-opencode-session", "x-session-affinity", "x-session-id"]

let identity = { projectId: null, deviceId: "", generation: 0, source: "none", file: "" }
let identityAt = 0
let affinity = { enabled: true, salt: "", overrides: {}, source: "none" }
let affinityAt = 0
let markerBase = { appVersion: "", directory: "", hooks: [] }
let loaded = false
let lastFlush = 0
let flushTimer = null

const affinityCache = new Map()
const stats = {
  modelRequests: 0,
  httpRequests: 0,
  projectStamped: 0,
  affinityStamped: 0,
  errors: 0,
  lastKind: "",
  lastAt: "",
  lastError: "",
}

function readJsonFile(file) {
  let stat
  try {
    stat = statSync(file)
  } catch {
    return { exists: false, ok: false, data: null }
  }
  if (!stat.isFile()) return { exists: false, ok: false, data: null }
  try {
    const text = readFileSync(file, "utf8").replace(/^\uFEFF/, "")
    return { exists: true, ok: true, data: JSON.parse(text) }
  } catch {
    return { exists: true, ok: false, data: null }
  }
}

function writeJsonAtomic(file, value) {
  const dir = dirname(file)
  if (!existsSync(dir)) mkdirSync(dir, { recursive: true })
  const body = JSON.stringify(value, null, 2) + "\n"
  const tmp = file + ".tmp-" + process.pid
  try {
    writeFileSync(tmp, body, "utf8")
    renameSync(tmp, file)
  } catch {
    try {
      writeFileSync(file, body, "utf8")
    } finally {
      try {
        unlinkSync(tmp)
      } catch {
        void 0
      }
    }
  }
}

function deriveProjectId(deviceId) {
  return createHash("sha1").update("opencode-unlimited:project:" + String(deviceId).trim().toLowerCase()).digest("hex")
}

function resolveIdentity() {
  const now = Date.now()
  if (identityAt && now - identityAt < CACHE_MS) return identity
  identityAt = now

  const envId = (process.env.OPENCODE_UNLIMITED_PROJECT_ID || "").trim().toLowerCase()
  if (PROJECT_ID_RE.test(envId)) {
    identity = { projectId: envId, deviceId: "", generation: 0, source: "env", file: "OPENCODE_UNLIMITED_PROJECT_ID" }
    return identity
  }

  const primary = readJsonFile(IDENTITY_FILE)
  const data = primary.ok && primary.data && typeof primary.data === "object" ? primary.data : null
  if (data) {
    const raw = typeof data.projectId === "string" ? data.projectId.trim().toLowerCase() : ""
    if (PROJECT_ID_RE.test(raw)) {
      identity = {
        projectId: raw,
        deviceId: String(data.deviceId || ""),
        generation: Number(data.generation || 0),
        source: "identity.projectId",
        file: IDENTITY_FILE,
      }
      return identity
    }
    const deviceId = typeof data.deviceId === "string" ? data.deviceId.trim() : ""
    if (deviceId) {
      identity = {
        projectId: deriveProjectId(deviceId),
        deviceId,
        generation: Number(data.generation || 0),
        source: "derived:deviceId",
        file: IDENTITY_FILE,
      }
      return identity
    }
  }

  for (const file of LEGACY_IDENTITY_FILES) {
    const legacy = readJsonFile(file)
    const legacyData = legacy.ok && legacy.data && typeof legacy.data === "object" ? legacy.data : null
    const raw = legacyData && typeof legacyData.projectId === "string" ? legacyData.projectId.trim().toLowerCase() : ""
    if (PROJECT_ID_RE.test(raw)) {
      identity = { projectId: raw, deviceId: "", generation: 0, source: "legacy:projectId", file }
      return identity
    }
  }

  try {
    const stat = statSync(SHIM_GUID_FILE)
    if (stat.isFile()) {
      const deviceId = readFileSync(SHIM_GUID_FILE, "utf8").trim()
      if (deviceId) {
        identity = {
          projectId: deriveProjectId(deviceId),
          deviceId,
          generation: 0,
          source: "derived:shim",
          file: SHIM_GUID_FILE,
        }
        return identity
      }
    }
  } catch {
    void 0
  }

  identity = { projectId: null, deviceId: "", generation: 0, source: "none", file: "" }
  return identity
}

function loadAffinity(force = false) {
  const now = Date.now()
  if (!force && affinityAt && now - affinityAt < CACHE_MS) return affinity
  affinityAt = now

  const result = readJsonFile(STATE_FILE)
  const data = result.ok && result.data && typeof result.data === "object" ? result.data : {}
  const section = data.affinity && typeof data.affinity === "object" ? data.affinity : {}
  const enabled = section.enabled !== false
  let salt = typeof section.salt === "string" ? section.salt.trim() : ""
  let source = salt ? "state" : "none"

  if (enabled && !salt) {
    salt = randomBytes(16).toString("hex")
    source = "generated"
    if (!result.exists || result.ok) {
      try {
        const next = { ...data, affinity: { ...section, enabled: true, salt } }
        writeJsonAtomic(STATE_FILE, next)
        source = "generated+persisted"
      } catch {
        source = "generated+ephemeral"
      }
    } else {
      source = "generated+ephemeral"
    }
  }

  const overrides = section.overrides && typeof section.overrides === "object" ? section.overrides : {}
  const changed =
    salt !== affinity.salt ||
    enabled !== affinity.enabled ||
    JSON.stringify(overrides) !== JSON.stringify(affinity.overrides)
  affinity = { enabled, salt, overrides, source }
  if (changed) affinityCache.clear()
  return affinity
}

function affinityFor(sessionID) {
  const current = loadAffinity()
  const pinned = current.overrides[sessionID]
  const seed =
    typeof pinned === "string" && pinned.startsWith("ses_") ? pinned : sessionID + "\u0000" + current.salt
  const cached = affinityCache.get(seed)
  if (cached) return cached
  const value = "ses_" + createHash("sha256").update(seed).digest("hex")
  if (affinityCache.size > 4096) affinityCache.clear()
  affinityCache.set(seed, value)
  return value
}

function readHeader(headers, name) {
  if (!headers) return ""
  try {
    if (typeof headers.get === "function") return String(headers.get(name) || "")
    for (const key of Object.keys(headers)) {
      if (key.toLowerCase() === name) return String(headers[key] ?? "")
    }
  } catch {
    return ""
  }
  return ""
}

function setHeader(headers, name, value) {
  if (!headers) return
  if (typeof headers.set === "function") {
    headers.set(name, value)
    return
  }
  for (const key of Object.keys(headers)) {
    if (key.toLowerCase() === name && key !== name) delete headers[key]
  }
  headers[name] = value
}

function markerPayload() {
  const id = resolveIdentity()
  const current = loadAffinity()
  return {
    plugin: PLUGIN_ID,
    version: PLUGIN_VERSION,
    loaded,
    appVersion: markerBase.appVersion || "",
    directory: markerBase.directory || "",
    projectId: id.projectId,
    identity: {
      source: id.source,
      file: id.file,
      generation: id.generation || 0,
    },
    affinity: {
      enabled: current.enabled,
      salt: current.salt ? "set" : "missing",
      saltSource: current.source,
      overrides: Object.keys(current.overrides).length,
    },
    hooks: Array.isArray(markerBase.hooks) ? markerBase.hooks : [],
    stamp: STAMP_ENABLED ? "all" : "off",
    stats: { ...stats },
    at: new Date().toISOString(),
  }
}

function writeMarker(payload) {
  try {
    writeJsonAtomic(MARKER_FILE, payload)
  } catch {
    void 0
  }
}

function flushMarker() {
  writeMarker(markerPayload())
}

function scheduleFlush() {
  const now = Date.now()
  if (now - lastFlush >= FLUSH_MS) {
    lastFlush = now
    flushMarker()
    return
  }
  if (flushTimer) return
  flushTimer = setTimeout(
    () => {
      flushTimer = null
      lastFlush = Date.now()
      flushMarker()
    },
    Math.max(10, FLUSH_MS - (now - lastFlush)),
  )
  if (flushTimer && typeof flushTimer.unref === "function") flushTimer.unref()
}

function stampRequest(kind, headers, sessionID) {
  try {
    if (kind === "model") stats.modelRequests += 1
    else stats.httpRequests += 1
    stats.lastKind = kind
    stats.lastAt = new Date().toISOString()

    if (STAMP_ENABLED && headers) {
      const id = resolveIdentity()
      if (id.projectId) {
        setHeader(headers, "x-opencode-project", id.projectId)
        stats.projectStamped += 1
      }
      const current = loadAffinity()
      if (current.enabled && current.salt && sessionID) {
        const value = affinityFor(String(sessionID))
        for (const name of AFFINITY_HEADERS) setHeader(headers, name, value)
        stats.affinityStamped += 1
      }
    }
    scheduleFlush()
  } catch (error) {
    stats.errors += 1
    stats.lastError = String(error && error.message ? error.message : error)
    scheduleFlush()
  }
}

export default {
  id: PLUGIN_ID,

  async setup(ctx) {
    const hooks = []
    const hookErrors = []

    markerBase = {
      appVersion: String(ctx?.app?.version || ""),
      directory: String(ctx?.location?.directory || ""),
      hooks,
    }

    try {
      await ctx.session.hook("model.request", (event) => {
        stampRequest("model", event?.headers, event?.sessionID)
      })
      hooks.push("model.request")
    } catch (error) {
      hookErrors.push("model.request: " + String(error && error.message ? error.message : error))
    }

    try {
      await ctx.session.hook("http.request", (event) => {
        stampRequest("http", event?.request?.headers, event?.sessionID)
      })
      hooks.push("http.request")
    } catch (error) {
      hookErrors.push("http.request: " + String(error && error.message ? error.message : error))
    }

    if (hookErrors.length) {
      stats.errors += hookErrors.length
      stats.lastError = hookErrors.join("; ")
    }

    loaded = true
    lastFlush = Date.now()
    const payload = markerPayload()
    writeMarker(payload)

    try {
      await ctx?.storage?.set?.("shield", payload)
    } catch {
      void 0
    }

    if (typeof console?.log === "function") {
      console.log(
        "unlimited-shield loaded version=" +
          PLUGIN_VERSION +
          " hooks=" +
          hooks.join(",") +
          " stamp=" +
          (STAMP_ENABLED ? "all" : "off") +
          " project=" +
          (payload.projectId || "none") +
          " affinity=" +
          (payload.affinity.enabled ? payload.affinity.salt : "off"),
      )
    }

    return () => {
      loaded = false
      if (flushTimer) {
        clearTimeout(flushTimer)
        flushTimer = null
      }
      try {
        writeMarker(markerPayload())
      } catch {
        void 0
      }
    }
  },
}
