import test from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { appendFileSync, mkdirSync, mkdtempSync, rmSync, statSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
const REPO = resolve(HERE, "..", "..");
const WATCH = join(REPO, "lib", "log-watch.js");
let tempSeq = 0;

function makeHome() {
  const home = mkdtempSync(join(tmpdir(), "ocu-watch-" + ++tempSeq + "-"));
  return home;
}

function logDir(home) {
  return join(home, ".local", "share", "opencode", "log");
}

function stateFile(home) {
  return join(home, ".config", "opencode", "unlimited-watch.json");
}

function runWatch(home, args) {
  const result = spawnSync(process.execPath, [WATCH, ...args], {
    env: { ...process.env, HOME: home, USERPROFILE: home },
    encoding: "utf8",
  });
  return {
    code: result.status,
    stdout: result.stdout || "",
    stderr: result.stderr || "",
    json: result.stdout && result.stdout.trim() ? JSON.parse(result.stdout) : null,
  };
}

function line(timestamp, level, message, run) {
  return `timestamp=${timestamp} level=${level} message="${message}"${run ? " run=" + run : ""}\n`;
}

test("path and scan report the per-user locations and handle a missing log directory", () => {
  const home = makeHome();
  try {
    const pathResult = runWatch(home, ["path"]);
    assert.equal(pathResult.code, 0);
    assert.equal(pathResult.json.dir, logDir(home));
    assert.equal(pathResult.json.file, "");
    assert.equal(pathResult.json.stateFile, stateFile(home));

    const scanResult = runWatch(home, ["scan"]);
    assert.equal(scanResult.code, 0);
    assert.equal(scanResult.json.error, "no log file");
    assert.equal(scanResult.json.file, "");
    assert.deepEqual(scanResult.json.events, []);
    assert.deepEqual(scanResult.json.counts, { rotate: 0, ask: 0, noop: 0 });
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("latestLog selects the newest .log file and ignores other extensions", () => {
  const home = makeHome();
  try {
    const dir = logDir(home);
    mkdirSync(dir, { recursive: true });
    const older = join(dir, "older.log");
    const newest = join(dir, "newest.log");
    const ignored = join(dir, "newest.txt");
    const dirDecoy = join(dir, "decoy.log");
    writeFileSync(older, line("2026-01-01T00:00:00.000Z", "ERROR", "free usage limit", "aa"), "utf8");
    writeFileSync(newest, line("2026-01-02T00:00:00.000Z", "ERROR", "free usage limit", "bb"), "utf8");
    writeFileSync(ignored, line("2026-01-03T00:00:00.000Z", "ERROR", "free usage limit", "cc"), "utf8");
    mkdirSync(dirDecoy);
    const past = new Date(Date.now() - 60000);
    const future = new Date(Date.now() + 60000);
    const later = new Date(Date.now() + 120000);
    utimesSync(older, past, past);
    utimesSync(newest, future, future);
    utimesSync(ignored, later, later);
    utimesSync(dirDecoy, later, later);
    const pathResult = runWatch(home, ["path"]);
    assert.equal(pathResult.json.file, newest);
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("parseLines classifies rotate, ask, noop and ignores non-error lines", () => {
  const home = makeHome();
  try {
    const dir = logDir(home);
    mkdirSync(dir, { recursive: true });
    const file = join(dir, "opencode.log");
    const lines = [
      line("2026-12-25T10:00:00.000Z", "ERROR", "free usage limit reached", "abc123"),
      line("2026-12-25T10:00:01.000Z", "ERROR", "rate limit exceeded", "abc124"),
      line("2026-12-25T10:00:02.000Z", "ERROR", "Too Many Requests", "abc125"),
      line("2026-12-25T10:00:03.000Z", "ERROR", "HTTP 429 from gateway", "abc126"),
      line("2026-12-25T10:00:04.000Z", "ERROR", "socket hang up", "abc127"),
      line("2026-12-25T10:00:05.000Z", "INFO", "usage limit reached", "abc128"),
      line("2026-12-25T10:00:06.000Z", "ERROR", "quota exceeded for free plan", "abc129"),
      "not a log line at all\n",
      "\n",
    ];
    writeFileSync(file, lines.join(""), "utf8");
    const result = runWatch(home, ["scan", "--file", file, "--reset"]);
    assert.equal(result.code, 0);
    assert.equal(result.json.file, file);
    assert.deepEqual(result.json.counts, { rotate: 2, ask: 3, noop: 1 });
    assert.equal(result.json.events.length, 5);
    const [first, second, third, fourth, fifth] = result.json.events;
    assert.equal(first.kind, "rotate");
    assert.equal(first.at, "2026-12-25T10:00:00.000Z");
    assert.equal(first.run, "abc123");
    assert.equal(first.message, "free usage limit reached");
    assert.equal(first.reason, "free usage limit");
    assert.ok(first.text.startsWith("timestamp=2026-12-25T10:00:00.000Z"));

    assert.equal(second.kind, "ask");
    assert.equal(second.reason, "rate limit");
    assert.equal(third.kind, "ask");
    assert.equal(third.reason, "Too Many Requests");
    assert.equal(fourth.kind, "ask");
    assert.equal(fourth.reason, "429");
    assert.equal(fifth.kind, "rotate");
    assert.equal(fifth.run, "abc129");
    assert.equal(fifth.reason, "quota exceeded");
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("rotate patterns win when a line mentions both rotate and ask keywords", () => {
  const home = makeHome();
  try {
    const dir = logDir(home);
    mkdirSync(dir, { recursive: true });
    const file = join(dir, "opencode.log");
    writeFileSync(file, line("2026-12-25T10:00:00.000Z", "ERROR", "429 usage limit reached", "ab"), "utf8");
    const result = runWatch(home, ["scan", "--file", file, "--reset"]);
    assert.equal(result.json.events.length, 1);
    assert.equal(result.json.events[0].kind, "rotate");
    assert.equal(result.json.counts.rotate, 1);
    assert.equal(result.json.counts.ask, 0);
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("MAX_EVENTS keeps only the last 50 events while counts remain complete", () => {
  const home = makeHome();
  try {
    const dir = logDir(home);
    mkdirSync(dir, { recursive: true });
    const file = join(dir, "opencode.log");
    let text = "";
    for (let i = 0; i < 60; i += 1) {
      const run = String(i).padStart(2, "0");
      text += line("2026-12-25T10:00:00.000Z", "ERROR", "free usage limit", run);
    }
    writeFileSync(file, text, "utf8");
    const result = runWatch(home, ["scan", "--file", file, "--reset"]);
    assert.equal(result.json.counts.rotate, 60);
    assert.equal(result.json.events.length, 50);
    assert.equal(result.json.events[0].run, "10");
    assert.equal(result.json.events[49].run, "59");
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("long event lines are truncated in text but keep parsed metadata", () => {
  const home = makeHome();
  try {
    const dir = logDir(home);
    mkdirSync(dir, { recursive: true });
    const file = join(dir, "opencode.log");
    const longMessage = "free usage limit " + "x".repeat(500);
    writeFileSync(file, line("2026-12-25T10:00:00.000Z", "ERROR", longMessage, "abcdef"), "utf8");
    const result = runWatch(home, ["scan", "--file", file, "--reset"]);
    const event = result.json.events[0];
    assert.equal(event.run, "abcdef");
    assert.equal(event.message, longMessage);
    assert.equal(event.text.length, 324);
    assert.ok(event.text.endsWith(" ..."));
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("first scan starts at end-of-file; later scans consume only complete new lines", () => {
  const home = makeHome();
  try {
    const dir = logDir(home);
    mkdirSync(dir, { recursive: true });
    const file = join(dir, "opencode.log");
    const history = line("2026-12-25T09:00:00.000Z", "ERROR", "free usage limit", "aa");
    writeFileSync(file, history, "utf8");

    const first = runWatch(home, ["scan"]);
    assert.equal(first.code, 0);
    assert.equal(first.json.events.length, 0);
    assert.equal(first.json.from, Buffer.byteLength(history));
    assert.equal(first.json.offset, Buffer.byteLength(history));
    assert.equal(first.json.size, Buffer.byteLength(history));
    const saved = JSON.parse(spawnSync(process.execPath, ["-e", "console.log(require('fs').readFileSync(process.argv[1],'utf8'))", stateFile(home)], { encoding: "utf8" }).stdout);
    assert.equal(saved.file, file);
    assert.equal(saved.offset, Buffer.byteLength(history));

    const lineA = line("2026-12-25T09:00:01.000Z", "ERROR", "free usage limit", "bb");
    const lineB = line("2026-12-25T09:00:02.000Z", "ERROR", "free usage limit", "cc");
    appendFileSync(file, lineA + lineB.slice(0, 20), "utf8");
    const second = runWatch(home, ["scan"]);
    assert.equal(second.json.events.length, 1);
    assert.equal(second.json.events[0].run, "bb");
    assert.equal(second.json.offset, Buffer.byteLength(history + lineA));
    assert.equal(second.json.size, statSync(file).size);

    appendFileSync(file, lineB.slice(20), "utf8");
    const third = runWatch(home, ["scan"]);
    assert.equal(third.json.events.length, 1);
    assert.equal(third.json.events[0].run, "cc");
    assert.equal(third.json.offset, statSync(file).size);
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("a byte without a trailing newline stays unconsumed until the line is completed", () => {
  const home = makeHome();
  try {
    const dir = logDir(home);
    mkdirSync(dir, { recursive: true });
    const file = join(dir, "opencode.log");
    writeFileSync(file, "", "utf8");
    runWatch(home, ["scan"]);
    const text = line("2026-12-25T10:00:00.000Z", "ERROR", "rate limit", "ab");
    appendFileSync(file, text.slice(0, -1), "utf8");
    const pending = runWatch(home, ["scan"]);
    assert.equal(pending.json.events.length, 0);
    assert.equal(pending.json.offset, 0);
    appendFileSync(file, "\n", "utf8");
    const complete = runWatch(home, ["scan"]);
    assert.equal(complete.json.events.length, 1);
    assert.equal(complete.json.events[0].kind, "ask");
    assert.equal(complete.json.offset, Buffer.byteLength(text));
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("switching to a newer log file replays that file from offset zero", () => {
  const home = makeHome();
  try {
    const dir = logDir(home);
    mkdirSync(dir, { recursive: true });
    const firstFile = join(dir, "old.log");
    writeFileSync(firstFile, line("2026-12-25T09:00:00.000Z", "ERROR", "free usage limit", "aa"), "utf8");
    runWatch(home, ["scan"]);
    const secondFile = join(dir, "new.log");
    writeFileSync(secondFile, line("2026-12-25T09:05:00.000Z", "ERROR", "free usage limit", "bb"), "utf8");
    const past = new Date(Date.now() - 60000);
    const future = new Date(Date.now() + 60000);
    utimesSync(firstFile, past, past);
    utimesSync(secondFile, future, future);
    const result = runWatch(home, ["scan"]);
    assert.equal(result.json.file, secondFile);
    assert.equal(result.json.from, 0);
    assert.equal(result.json.events.length, 1);
    assert.equal(result.json.events[0].run, "bb");
    assert.equal(result.json.offset, statSync(secondFile).size);
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("a truncated log resets the offset to the beginning", () => {
  const home = makeHome();
  try {
    const dir = logDir(home);
    mkdirSync(dir, { recursive: true });
    const file = join(dir, "opencode.log");
    const longHistory = line("2026-12-25T09:00:00.000Z", "ERROR", "free usage limit with a very long message", "aa");
    writeFileSync(file, longHistory, "utf8");
    runWatch(home, ["scan"]);
    const shortLine = line("2026-12-25T09:01:00.000Z", "ERROR", "quota exceeded", "bb");
    assert.ok(Buffer.byteLength(shortLine) < Buffer.byteLength(longHistory));
    writeFileSync(file, shortLine, "utf8");
    const result = runWatch(home, ["scan"]);
    assert.equal(result.json.events.length, 1);
    assert.equal(result.json.events[0].reason, "quota exceeded");
    assert.equal(result.json.offset, Buffer.byteLength(shortLine));
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("reset clears state; the next scan starts at end-of-file again", () => {
  const home = makeHome();
  try {
    const dir = logDir(home);
    mkdirSync(dir, { recursive: true });
    const file = join(dir, "opencode.log");
    writeFileSync(file, line("2026-12-25T09:00:00.000Z", "ERROR", "free usage limit", "aa"), "utf8");
    runWatch(home, ["scan"]);
    const reset = runWatch(home, ["reset"]);
    assert.equal(reset.code, 0);
    assert.equal(reset.json.reset, true);
    assert.equal(reset.json.stateFile, stateFile(home));
    const state = JSON.parse(spawnSync(process.execPath, ["-e", "console.log(require('fs').readFileSync(process.argv[1],'utf8'))", stateFile(home)], { encoding: "utf8" }).stdout);
    assert.deepEqual(state, { file: "", offset: 0 });
    const afterReset = runWatch(home, ["scan"]);
    assert.equal(afterReset.json.events.length, 0);
    assert.equal(afterReset.json.offset, statSync(file).size);
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("scan does not rewrite the state file when nothing new was appended", () => {
  const home = makeHome();
  try {
    const dir = logDir(home);
    mkdirSync(dir, { recursive: true });
    const file = join(dir, "opencode.log");
    writeFileSync(file, line("2026-12-25T09:00:00.000Z", "ERROR", "free usage limit", "aa"), "utf8");
    runWatch(home, ["scan"]);
    const full = statSync(file).size;
    const statePath = stateFile(home);
    const old = new Date(Date.now() - 3600000);
    utimesSync(statePath, old, old);
    const before = statSync(statePath).mtimeMs;

    const unchanged = runWatch(home, ["scan"]);
    assert.equal(unchanged.json.offset, full);
    assert.equal(unchanged.json.events.length, 0);
    assert.equal(statSync(statePath).mtimeMs, before);

    appendFileSync(file, "timestamp=2026-12-25T09:00:01.000Z level=ERROR message=\"free usage li", "utf8");
    const partial = runWatch(home, ["scan"]);
    assert.equal(partial.json.offset, full);
    assert.equal(partial.json.events.length, 0);
    assert.equal(statSync(statePath).mtimeMs, before);

    appendFileSync(file, "mit\" run=bb\n", "utf8");
    const completed = runWatch(home, ["scan"]);
    assert.equal(completed.json.events.length, 1);
    assert.equal(completed.json.events[0].run, "bb");
    assert.ok(statSync(statePath).mtimeMs > before);
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("unknown CLI action exits with status 2 and a JSON error", () => {
  const home = makeHome();
  try {
    const result = runWatch(home, ["bogus"]);
    assert.equal(result.code, 2);
    assert.deepEqual(result.json, { error: "unknown action: bogus" });
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});
