// A stand-in for the umbradb command, for test/run.sh: "backup --out <file> --config <file>" writes a file that
// starts with a manifest line. The height is FAKE_HEIGHT; the run fails without UMBRADB_NETWORK.
const fs = require("node:fs");
const args = process.argv.slice(2);
const out = args[args.indexOf("--out") + 1];
if (args[0] !== "backup" || !out) process.exit(64);
if (!process.env.UMBRADB_NETWORK) {
  console.error("UMBRADB_NETWORK is not set");
  process.exit(1);
}
if (process.env.FAKE_BACKUP_MARK) fs.appendFileSync(process.env.FAKE_BACKUP_MARK, `${process.env.UMBRADB_NETWORK}\n`);
const manifest = { height: process.env.FAKE_HEIGHT || "1", umbradb: "0.10.0", network: process.env.UMBRADB_NETWORK };
fs.writeFileSync(out, `-- umbradb-backup ${JSON.stringify(manifest)}\n${"data of the backup\n".repeat(2000)}`);
