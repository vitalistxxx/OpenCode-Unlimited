// Stand-in for Wireshark's mergecap.exe used by capture tests.
import { readFileSync, writeFileSync, appendFileSync } from "node:fs";

const args = process.argv.slice(2);
const log = process.env.OPENCODE_UNLIMITED_FAKE_MERGE_LOG || "";
if (log) {
  appendFileSync(log, args.join(" ") + "\n", "utf8");
}
if (process.env.OPENCODE_UNLIMITED_FAKE_MERGE_FAIL === "1") {
  process.stderr.write("fake mergecap failure\n");
  process.exit(2);
}
const outIndex = args.indexOf("-w");
if (outIndex < 0 || !args[outIndex + 1]) {
  process.stderr.write("fake mergecap: missing -w\n");
  process.exit(3);
}
const outPath = args[outIndex + 1];
const inputs = args.slice(outIndex + 2);
const chunks = [];
for (const input of inputs) {
  chunks.push(readFileSync(input));
}
writeFileSync(outPath, Buffer.concat(chunks));
process.exit(0);
