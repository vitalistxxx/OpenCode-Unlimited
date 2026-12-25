// Stand-in for the `opencode` CLI used by watcher / service-refresh tests.
// It never touches a real service; state lives in OPENCODE_UNLIMITED_FAKE_STATE.
import { readFileSync, writeFileSync, appendFileSync, mkdirSync } from "node:fs";
import { join } from "node:path";

const dir = process.env.OPENCODE_UNLIMITED_FAKE_STATE || "";
if (!dir) {
  process.stderr.write("fake-opencode: OPENCODE_UNLIMITED_FAKE_STATE is not set\n");
  process.exit(2);
}
mkdirSync(dir, { recursive: true });
const pidFile = join(dir, "pid.txt");
const callLog = join(dir, "calls.log");
const args = process.argv.slice(2);

function nodePid() {
  return typeof process.pid === "number" ? process.pid : 0;
}

function readPid() {
  try {
    const value = Number(readFileSync(pidFile, "utf8").trim());
    return Number.isFinite(value) && value > 0 ? value : nodePid();
  } catch {
    return nodePid();
  }
}

function writePid(value) {
  writeFileSync(pidFile, String(value) + "\n", "utf8");
}

function logCall(line) {
  appendFileSync(callLog, line + "\n", "utf8");
}

if (args[0] === "service" && args[1] === "restart") {
  const next = readPid() + 1;
  writePid(next);
  logCall("restart " + next);
  process.stdout.write("restarted " + next + "\n");
  process.exit(0);
}

if (args[0] === "service" && (args[1] === "set" || args[1] === "unset")) {
  logCall(args.join(" "));
  process.exit(0);
}

if (args[0] === "api" && args[1] === "get" && args[2] === "/api/info") {
  const pid = readPid();
  process.stdout.write(JSON.stringify({ pid, version: "9.9.9", urls: ["http://127.0.0.1:4096"] }) + "\n");
  process.exit(0);
}

if (args[0] === "--version" || args[0] === "version") {
  process.stdout.write("9.9.9\n");
  process.exit(0);
}

logCall("other " + args.join(" "));
process.exit(0);
