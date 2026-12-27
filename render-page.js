// render-page.js <folder> <when the bucket was listed, in milliseconds> <seconds the links work>
//
// Run by publish-page.sh. Reads one line per network on stdin, tab-separated:
//   <network> <file name> <height> <bytes> <uploaded, ISO time> <sha256> <link> <link of the .sha256>
// or the network's name alone when the bucket has no backup of it. Writes index.html and snapshots.json into
// the folder, each to a temporary name first, so a reader never sees half a file. A page made from a later listing
// is left as it is. Prints one line that says what it did.
// The page's title is PAGE_TITLE; PAGE_NOTE, when set, is a line of text under it.
"use strict";
const fs = require("node:fs");
const path = require("node:path");

const [folder, revisionText, secondsText] = process.argv.slice(2);
const revision = Number(revisionText);
const seconds = Number(secondsText);
if (!folder || !Number.isInteger(revision) || revision <= 0 || !Number.isInteger(seconds) || seconds <= 0) {
  console.error("usage: render-page.js <folder> <listed at, milliseconds> <seconds>");
  process.exit(2);
}
const isoSeconds = (ms) => `${new Date(ms).toISOString().slice(0, 19)}Z`;
const generated = isoSeconds(revision);
const expires = isoSeconds(revision + seconds * 1000);
const title = process.env.PAGE_TITLE || "UmbraDB snapshots";
const note = process.env.PAGE_NOTE || "";

// <network>-<height>-v<version>[-<commit>].backup.zst
function parseName(network, name) {
  const rest = name.slice(network.length + 1, -".backup.zst".length);
  const match = /^([0-9]+)-v(.*?)(?:-([0-9A-Za-z._]+))?$/.exec(rest);
  if (match === null) return { version: "", commit: "" };
  // A version such as 0.10.0-rc.1 has a hyphen of its own: the commit is the part after the last one, and
  // only when what is left still looks like a version.
  return /^[0-9]+\.[0-9]+\.[0-9]+/.test(match[2]) ? { version: match[2], commit: match[3] ?? "" } : { version: rest.replace(/^[0-9]+-v/, ""), commit: "" };
}

const snapshots = fs
  .readFileSync(0, "utf8")
  .split("\n")
  .filter((line) => line !== "")
  .map((line) => {
    const [network, name, height, bytes, uploaded, sha256, url, sha256Url] = line.split("\t");
    if (name === undefined) return { network, available: false };
    return {
      network,
      available: true,
      file: name,
      height: Number(height),
      ...parseName(network, name),
      bytes: Number(bytes),
      uploaded,
      sha256: sha256 || null,
      url,
      sha256Url: sha256Url || null,
    };
  });

const escape = (text) =>
  String(text).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]);
const size = (bytes) => {
  const units = ["B", "KB", "MB", "GB", "TB"];
  let value = bytes;
  let unit = 0;
  while (value >= 1000 && unit < units.length - 1) {
    value /= 1000;
    unit += 1;
  }
  return `${unit === 0 ? value : value.toFixed(value < 10 ? 2 : 1)} ${units[unit]}`;
};
const time = (iso) => `${iso.slice(0, 10)} ${iso.slice(11, 16)} UTC`;

function card(s) {
  if (!s.available) {
    return `<section class="card none"><h2>${escape(s.network)}</h2><p>No snapshot is available right now.</p></section>`;
  }
  const plain = s.file.slice(0, -".zst".length);
  const rows = [
    ["Block height", s.height.toLocaleString("en-US")],
    ["UmbraDB", `${escape(s.version)}${s.commit ? ` <span class="dim">(${escape(s.commit)})</span>` : ""}`],
    ["Size", `${size(s.bytes)} <span class="dim">compressed</span>`],
    ["Uploaded", time(s.uploaded)],
  ];
  if (s.sha256) rows.push(["SHA-256", `<code class="hash">${escape(s.sha256)}</code>`]);
  const steps = [
    `curl -fL -o ${s.file} '${s.url}'`,
    ...(s.sha256 ? [`echo '${s.sha256}  ${s.file}' | sha256sum -c -`] : []),
    `zstd -d ${s.file}`,
    `umbradb restore ${plain} --config <your configuration>`,
  ].join("\n");
  return `<section class="card">
  <h2>${escape(s.network)}</h2>
  <p class="file">${escape(s.file)}</p>
  <dl>${rows.map(([k, v]) => `<div><dt>${k}</dt><dd>${v}</dd></div>`).join("")}</dl>
  <p class="actions"><a class="button" href="${escape(s.url)}">Download</a>${
    s.sha256Url ? ` <a href="${escape(s.sha256Url)}">.sha256 file</a>` : ""
  }</p>
  <details><summary>Download and restore from a terminal</summary><pre>${escape(steps)}</pre></details>
</section>`;
}

const html = `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex">
<title>${escape(title)}</title>
<style>
  :root { --bg: #f6f7f9; --card: #ffffff; --text: #15181d; --dim: #5d6673; --line: #dfe3e8; --accent: #1f5fd0; --accent-text: #ffffff; --warn-bg: #fff4d6; --warn-text: #6b4a00; }
  @media (prefers-color-scheme: dark) {
    :root { --bg: #111418; --card: #1a1e24; --text: #e8ebef; --dim: #9aa4b1; --line: #2c333c; --accent: #6ea0ff; --accent-text: #0b1220; --warn-bg: #3a2f10; --warn-text: #f3d98a; }
  }
  * { box-sizing: border-box; }
  body { margin: 0; background: var(--bg); color: var(--text); font: 16px/1.5 system-ui, -apple-system, "Segoe UI", Roboto, sans-serif; }
  main { max-width: 760px; margin: 0 auto; padding: 32px 16px 48px; }
  h1 { font-size: 1.6rem; margin: 0 0 4px; }
  h2 { font-size: 1.15rem; margin: 0; text-transform: capitalize; }
  p { margin: 8px 0; }
  .dim, .meta { color: var(--dim); }
  .meta { font-size: 0.9rem; }
  .card { background: var(--card); border: 1px solid var(--line); border-radius: 10px; padding: 18px 20px; margin-top: 16px; }
  .file { font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; font-size: 0.85rem; color: var(--dim); overflow-wrap: anywhere; margin-top: 2px; }
  dl { margin: 12px 0; }
  dl div { display: flex; gap: 12px; padding: 4px 0; border-top: 1px solid var(--line); }
  dt { flex: 0 0 110px; color: var(--dim); }
  dd { margin: 0; min-width: 0; overflow-wrap: anywhere; font-variant-numeric: tabular-nums; }
  code, pre { font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; font-size: 0.82rem; }
  pre { background: var(--bg); border: 1px solid var(--line); border-radius: 6px; padding: 10px 12px; overflow-x: auto; white-space: pre; }
  a { color: var(--accent); }
  .actions { display: flex; align-items: center; gap: 16px; flex-wrap: wrap; }
  .button { display: inline-block; background: var(--accent); color: var(--accent-text); text-decoration: none; font-weight: 600; padding: 8px 18px; border-radius: 6px; }
  summary { cursor: pointer; color: var(--dim); font-size: 0.9rem; }
  #expired { display: none; background: var(--warn-bg); color: var(--warn-text); border-radius: 8px; padding: 10px 14px; margin-top: 16px; }
  body.expired #expired { display: block; }
  body.expired .button { opacity: 0.45; }
</style>
</head>
<body>
<main>
  <h1>${escape(title)}</h1>
  ${note ? `<p>${escape(note)}</p>` : ""}
  <p class="meta">The newest database backup of each network. A snapshot restores into an empty database with
  <code>umbradb restore</code>; the build must have every module the snapshot's history names.</p>
  <p class="meta">Links on this page work until <time datetime="${expires}">${time(expires)}</time> and are renewed before
  that. Page written <time datetime="${generated}">${time(generated)}</time>. The same data for scripts:
  <a href="snapshots.json">snapshots.json</a>.</p>
  <p id="expired">These links have expired. Reload the page; if this message stays, the page has not been renewed.</p>
  ${snapshots.map(card).join("\n  ")}
</main>
<script>
  if (Date.now() > Date.parse(${JSON.stringify(expires)})) document.body.classList.add("expired");
</script>
</body>
</html>
`;

const json = `${JSON.stringify(
  { generated, revision, linksExpire: expires, snapshots: Object.fromEntries(snapshots.map(({ network, ...rest }) => [network, rest])) },
  null,
  2,
)}\n`;

// The revision of the page that is there; 0 when there is none, or when it lies in the future because the clock
// was set back since.
function publishedRevision() {
  try {
    const page = JSON.parse(fs.readFileSync(path.join(folder, "snapshots.json"), "utf8"));
    const at = page.revision ?? Date.parse(page.generated);
    return at <= Date.now() ? at : 0;
  } catch {
    return 0;
  }
}

// One writer at a time, so that nothing is written between the comparison and the renames. A writer holds the lock
// for a few milliseconds; one that is ten seconds old was left by a process that was killed.
const lock = path.join(folder, ".writing");
function takeLock() {
  for (;;) {
    try {
      fs.mkdirSync(lock);
      return;
    } catch (error) {
      if (error.code !== "EEXIST") throw error;
    }
    const since = fs.statSync(lock, { throwIfNoEntry: false })?.mtimeMs;
    if (since !== undefined && Math.abs(Date.now() - since) > 10_000) fs.rmSync(lock, { recursive: true, force: true });
    else Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 20);
  }
}

fs.mkdirSync(folder, { recursive: true });
const files = [
  ["snapshots.json", json],
  ["index.html", html],
].map(([name, text]) => {
  const target = path.join(folder, name);
  const temporary = `${target}.${process.pid}.tmp`;
  fs.writeFileSync(temporary, text, { mode: 0o644 });
  return { target, temporary };
});
takeLock();
try {
  if (publishedRevision() > revision) {
    for (const { temporary } of files) fs.rmSync(temporary);
    console.log(`nothing written: a page made from a later listing is there already (this one: ${generated})`);
  } else {
    for (const { target, temporary } of files) fs.renameSync(temporary, target);
    console.log(`wrote ${files.map(({ target }) => target).join(" and ")} (links work for ${seconds} seconds from ${generated})`);
  }
} finally {
  fs.rmSync(lock, { recursive: true, force: true });
}
