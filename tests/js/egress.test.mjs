import test from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync, mkdirSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
const REPO = resolve(HERE, "..", "..");
const EGRESS = join(REPO, "lib", "egress.js");
let tempSeq = 0;

function makeHome() {
  return mkdtempSync(join(tmpdir(), "ocu-egress-" + ++tempSeq + "-"));
}

function statePath(home) {
  return join(home, ".config", "opencode", "unlimited-egress.json");
}

function runEgress(home, args, extraEnv = {}) {
  const env = { ...process.env, HOME: home, USERPROFILE: home };
  delete env.UNLIMITED_EGRESS_IP;
  delete env.UNLIMITED_EGRESS_COUNTRY;
  Object.assign(env, extraEnv);
  const result = spawnSync(process.execPath, [EGRESS, ...args], { env, encoding: "utf8" });
  return {
    code: result.status,
    stdout: result.stdout || "",
    stderr: result.stderr || "",
    json: result.stdout && result.stdout.trim() ? JSON.parse(result.stdout) : null,
  };
}

test("blockKey normalizes IPv4, IPv6, mapped addresses and zones", () => {
  const home = makeHome();
  try {
    const cases = [
      ["1.2.3.4", "1.2.3.4/32"],
      [" 203.0.113.10 ", "203.0.113.10/32"],
      ["2001:db8:1:2:3:4:5:6", "2001:db8:1:2::/64"],
      ["2001:DB8::1", "2001:db8:0:0::/64"],
      ["fe80::1%eth0", "fe80:0:0:0::/64"],
      ["::ffff:198.51.100.7", "198.51.100.7/32"],
      ["[2001:db8::1]", "2001:db8:0:0::/64"],
      ["", ""],
      ["not-an-ip", ""],
      ["1.2.3.999", ""],
      ["1.2.3", ""],
      ["2001:db8:::1", ""],
      ["gggg::1", ""],
    ];
    for (const [input, expected] of cases) {
      const result = runEgress(home, ["key", input]);
      assert.equal(result.code, 0, input);
      assert.equal(result.json.block, expected, input);
    }
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("same compares blocks, not individual addresses", () => {
  const home = makeHome();
  try {
    const yes = runEgress(home, ["same", "2001:db8:1:2::1", "2001:db8:1:2:ffff::9"]);
    assert.equal(yes.code, 0);
    assert.deepEqual(yes.json, { same: true, a: "2001:db8:1:2::/64", b: "2001:db8:1:2::/64" });
    const no = runEgress(home, ["same", "2001:db8:1:2::1", "2001:db8:1:3::1"]);
    assert.equal(no.json.same, false);
    const mapped = runEgress(home, ["same", "::ffff:1.2.3.4", "1.2.3.4"]);
    assert.equal(mapped.json.same, true);
    const invalid = runEgress(home, ["same", "nope", "nope"]);
    assert.deepEqual(invalid.json, { same: false, a: "", b: "" });
    const empty = runEgress(home, ["same", "", "1.2.3.4"]);
    assert.equal(empty.json.same, false);
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("record and check track open, refused, spent and hourly metadata", () => {
  const home = makeHome();
  try {
    const fresh = runEgress(home, ["check", "203.0.113.10"]);
    assert.equal(fresh.json.known, false);
    assert.equal(fresh.json.spent, false);
    assert.equal(fresh.json.block, "203.0.113.10/32");

    const open = runEgress(home, ["record", "200", "0"], {
      UNLIMITED_EGRESS_IP: "203.0.113.10",
      UNLIMITED_EGRESS_COUNTRY: "de",
    });
    assert.equal(open.code, 0);
    assert.equal(open.json.key, "203.0.113.10/32");
    assert.equal(open.json.entry.open, 1);
    assert.equal(open.json.entry.refused, 0);
    assert.equal(open.json.entry.country, "DE");
    assert.equal(open.json.entry.lastStatus, 200);
    assert.equal(open.json.entry.spent, undefined);
    assert.ok(!Number.isNaN(Date.parse(open.json.entry.firstSeen)));
    assert.ok(!Number.isNaN(Date.parse(open.json.entry.lastOkAt)));

    const errorStatus = runEgress(home, ["record", "503", "0"], {
      UNLIMITED_EGRESS_IP: "203.0.113.10",
      UNLIMITED_EGRESS_COUNTRY: "DE",
    });
    assert.equal(errorStatus.json.entry.open, 1);
    assert.equal(errorStatus.json.entry.lastStatus, 503);

    const refused = runEgress(home, ["record", "429", "60"], {
      UNLIMITED_EGRESS_IP: "203.0.113.10",
      UNLIMITED_EGRESS_COUNTRY: "DE",
    });
    assert.equal(refused.json.entry.seen, 3);
    assert.equal(refused.json.entry.refused, 1);
    assert.equal(refused.json.entry.spent, true);
    assert.equal(refused.json.entry.lastStatus, 429);
    assert.equal(refused.json.entry.retryAfter, 60);
    assert.match(refused.json.entry.resetAt, /T00:00:00\.000Z$/);

    const known = runEgress(home, ["check", "203.0.113.10"]);
    assert.equal(known.json.known, true);
    assert.equal(known.json.spent, true);
    assert.equal(known.json.country, "DE");
    assert.equal(known.json.open, 1);
    assert.equal(known.json.refused, 1);
    assert.equal(known.json.lastStatus, 429);
    assert.match(known.json.resetAt, /T00:00:00\.000Z$/);

    // a later success on the same address keeps it spent
    const sameBlock = runEgress(home, ["record", "200", "0"], {
      UNLIMITED_EGRESS_IP: "203.0.113.10",
      UNLIMITED_EGRESS_COUNTRY: "DE",
    });
    assert.equal(sameBlock.json.key, "203.0.113.10/32");
    assert.equal(sameBlock.json.entry.spent, true);
    assert.equal(sameBlock.json.entry.open, 2);

    // IPv6 is grouped by /64
    const v6a = runEgress(home, ["record", "200", "0"], {
      UNLIMITED_EGRESS_IP: "2001:db8:1:2::1",
      UNLIMITED_EGRESS_COUNTRY: "FR",
    });
    assert.equal(v6a.json.key, "2001:db8:1:2::/64");
    const v6b = runEgress(home, ["record", "429", "5"], {
      UNLIMITED_EGRESS_IP: "2001:db8:1:2:aaaa::2",
      UNLIMITED_EGRESS_COUNTRY: "FR",
    });
    assert.equal(v6b.json.key, "2001:db8:1:2::/64");
    assert.equal(v6b.json.entry.seen, 2);
    assert.equal(v6b.json.entry.spent, true);
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("show sorts spent blocks first and reports reset countdown", () => {
  const home = makeHome();
  try {
    runEgress(home, ["record", "200", "0"], { UNLIMITED_EGRESS_IP: "198.51.100.1", UNLIMITED_EGRESS_COUNTRY: "US" });
    runEgress(home, ["record", "429", "30"], { UNLIMITED_EGRESS_IP: "203.0.113.7", UNLIMITED_EGRESS_COUNTRY: "DE" });
    runEgress(home, ["record", "502", "0"], { UNLIMITED_EGRESS_IP: "2001:db8:1:2::5", UNLIMITED_EGRESS_COUNTRY: "NL" });
    const result = runEgress(home, ["show"]);
    assert.equal(result.code, 0);
    assert.equal(result.json.total, 3);
    assert.equal(result.json.spent, 1);
    assert.equal(result.json.blocks.length, 3);
    assert.equal(result.json.blocks[0].block, "203.0.113.7/32");
    assert.equal(result.json.blocks[0].spent, true);
    assert.equal(result.json.blocks[1].block, "198.51.100.1/32");
    assert.equal(result.json.blocks[1].spent, false);
    assert.equal(result.json.blocks[2].block, "2001:db8:1:2::/64");
    assert.ok(result.json.secondsToReset >= 0 && result.json.secondsToReset <= 86400);
    assert.match(result.json.nextResetUtc, /T00:00:00\.000Z$/);
    assert.match(result.json.day, /^\d{4}-\d{2}-\d{2}$/);
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("state from an earlier UTC day is discarded automatically", () => {
  const home = makeHome();
  try {
    const path = statePath(home);
    mkdirSync(dirname(path), { recursive: true });
    writeFileSync(
      path,
      JSON.stringify({ day: "2000-01-01", addresses: { "1.2.3.4/32": { ip: "1.2.3.4", spent: true, seen: 9, open: 0, refused: 9 } } }),
      "utf8",
    );
    const result = runEgress(home, ["show"]);
    assert.equal(result.json.total, 0);
    assert.equal(result.json.spent, 0);
    assert.notEqual(result.json.day, "2000-01-01");
    const check = runEgress(home, ["check", "1.2.3.4"]);
    assert.equal(check.json.known, false);
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("clear wipes today's state and record rejects missing or invalid IPs", () => {
  const home = makeHome();
  try {
    const missing = runEgress(home, ["record", "200", "0"], {});
    assert.equal(missing.code, 1);
    assert.match(missing.json.error, /record needs an ip/);
    const invalid = runEgress(home, ["record", "200", "0"], { UNLIMITED_EGRESS_IP: "not-an-ip" });
    assert.equal(invalid.code, 1);
    assert.match(invalid.json.error, /record needs an ip/);

    runEgress(home, ["record", "429", "0"], { UNLIMITED_EGRESS_IP: "203.0.113.5" });
    const cleared = runEgress(home, ["clear"]);
    assert.equal(cleared.json.cleared, true);
    const shown = runEgress(home, ["show"]);
    assert.equal(shown.json.total, 0);
    assert.equal(shown.json.spent, 0);
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("unknown CLI action exits with status 2", () => {
  const home = makeHome();
  try {
    const result = runEgress(home, ["bogus"]);
    assert.equal(result.code, 2);
    assert.deepEqual(result.json, { error: "unknown action: bogus" });
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});
