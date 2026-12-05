// node check.js BUNDLE CASES: run every case of CASES (written by web_check.exe) in the
// JavaScript build BUNDLE and compare the MD5 of its result with the native build's.
const fs = require("fs");
const crypto = require("crypto");
const [bundle, casesFile] = process.argv.slice(2);
// js_of_ocaml exports to module.exports under node, and to the global object in a browser
const loaded = require(require("path").resolve(bundle));
const pemu = loaded.pemu || globalThis.pemu;
const lines = fs.readFileSync(casesFile, "utf8").split("\n").filter((l) => l.trim());
let same = 0, cycles = 0;
const t0 = Date.now();
for (const line of lines) {
  const c = JSON.parse(line);
  const text = pemu.runText(c.words, c.fabric, c.crcPoly, c.crcInit, c.host, c.mode, c.value, c.cycles);
  const md5 = crypto.createHash("md5").update(text).digest("hex");
  cycles += c.cycles;
  if (md5 === c.md5) same++;
  else console.log("DIFFERS:", c.name);
}
const s = (Date.now() - t0) / 1000;
console.log(`${same} of ${lines.length} cases give the same pins, pushed words and registers in every cycle (${cycles} cycles, ${s.toFixed(1)} s)`);
process.exit(same === lines.length ? 0 : 1);
