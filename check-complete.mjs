// check-complete.mjs <backup file> <UmbraDB build folder> [<module id not required> ...]
//
// Run by backup-to-gcs.sh. Reads the backup's manifest (the JSON on its first line) and checks that the backup
// holds the chain's complete data: every module of the build that stores data (it has migrations), and the core,
// is recorded from block 0 to the backup's height, with no gap. A module added to a database later starts at the
// height of that moment, and one that was taken out stops: both leave blocks without that module's data.
//
// Exit status: 0 complete; 1 not complete, with one line per module on stderr; 2 wrong usage, or a manifest or
// build that cannot be read.
import { open } from "node:fs/promises";
import { join, resolve } from "node:path";
import { pathToFileURL } from "node:url";

const PREFIX = "-- umbradb-backup ";
const [file, build, ...notRequired] = process.argv.slice(2);

function refuse(status, ...lines) {
  for (const line of lines) console.error(`check-complete: ${line}`);
  process.exit(status);
}

/** The first line of `path`; a file whose first line is longer than 16 MiB has no manifest. */
async function firstLine(path) {
  const handle = await open(path);
  try {
    const parts = [];
    for (let read = 0; read < 16 * 1024 * 1024; ) {
      const { bytesRead, buffer } = await handle.read(Buffer.alloc(65536), 0, 65536, read);
      if (bytesRead === 0) break;
      const end = buffer.subarray(0, bytesRead).indexOf(10);
      parts.push(buffer.subarray(0, end < 0 ? bytesRead : end));
      if (end >= 0) return Buffer.concat(parts).toString("utf8");
      read += bytesRead;
    }
    throw new Error("its first line does not end");
  } finally {
    await handle.close();
  }
}

/** The ids of the build's modules that have migrations, so tables of their own. */
async function storingModules(folder) {
  const exported = await import(pathToFileURL(resolve(join(folder, "dist", "index.js"))).href);
  const modules = Object.values(exported).filter((value) => typeof value?.entry === "function" && typeof value.id === "string");
  return new Set(modules.filter(({ migrations }) => migrations?.length > 0).map(({ id }) => id));
}

/** What is missing of blocks 0 to `height` in one module's revisions (a revision covers start to stop, both included). */
function missing(revisions, height) {
  const found = [];
  let next = 0n;
  for (const { start, stop } of [...revisions].sort((a, b) => (a.start < b.start ? -1 : a.start > b.start ? 1 : 0))) {
    if (start > next) found.push([next, start - 1n]);
    if (stop === null) return found;
    if (stop + 1n > next) next = stop + 1n;
  }
  if (next <= height) found.push([next, height]);
  return found;
}

if (!file || !build) refuse(2, "usage: check-complete.mjs <backup file> <UmbraDB build folder> [<module id not required> ...]");

let start, height, history;
try {
  const line = await firstLine(file);
  if (!line.startsWith(PREFIX)) throw new Error("its first line is not a manifest");
  const manifest = JSON.parse(line.slice(PREFIX.length));
  start = BigInt(manifest.start);
  height = BigInt(manifest.height);
  history = manifest.history.map(({ id, start: from, stop }) => ({ id, start: BigInt(from), stop: stop == null ? null : BigInt(stop) }));
} catch (error) {
  refuse(2, `cannot read the manifest of ${file}: ${error.message}`);
}

let required;
try {
  required = await storingModules(build);
  if (required.size === 0) throw new Error("it exports no module that stores data");
} catch (error) {
  refuse(2, `cannot read the modules of the build ${build}: ${error.message}`);
}
required.add("core");
for (const id of notRequired) required.delete(id);

const problems = [];
if (start !== 0n) problems.push(`the database starts at block ${start}, not at 0`);
for (const id of [...required].sort()) {
  const revisions = history.filter((revision) => revision.id === id);
  if (revisions.length === 0) problems.push(`${id}: not recorded`);
  else for (const [from, to] of missing(revisions, height)) problems.push(`${id}: no data for blocks ${from} to ${to}`);
}
if (problems.length > 0) refuse(1, `not complete at height ${height}:`, ...problems.map((problem) => `  ${problem}`));
console.log(`complete: ${required.size} modules from block 0 to ${height}`);
process.exit(0);
