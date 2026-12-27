#!/usr/bin/env bash
# Back up UmbraDB databases with `umbradb backup`, compress each file with zstd, and upload it with its
# .sha256 to a Google Cloud Storage bucket.
#
#   backup-to-gcs.sh [--config FILE] [--no-upload] [--keep-local] [NETWORK ...]
#
#   --config FILE   settings file (default: backup.conf beside this script; see backup.conf.example)
#   --no-upload     stop after compressing; the files stay in WORK_DIR
#   --keep-local    upload, and keep the compressed file and its .sha256 in WORK_DIR
#   NETWORK ...     networks to back up (default: NETWORKS of the settings file)
#
# Object name: gs://BUCKET/[PREFIX/]<network>/<network>-<height>-v<umbradb version>[-<commit>].backup.zst
# The version is the one the backup's own manifest records; the commit is the build folder's git commit
# (or UMBRADB_COMMIT). Both are also written as object metadata, with the height and the sha256.
#
# Each backup runs with UMBRADB_NETWORK=<network> in its environment, for a configuration file that serves
# several networks and reads the network from there.
#
# KEEP_REMOTE=N keeps the N newest backups of a network in the bucket: once a backup is uploaded and checked,
# the older ones are deleted with their .sha256. The default, 0, deletes nothing.
#
# With PAGE_DIR set, publish-page.sh writes the download page after each network's upload, and only then are that
# network's older backups deleted. If the page cannot be written they all stay, and the run counts as failed. The
# backup that was just replaced stays until the network's next upload, for whoever read the page a moment ago or is
# downloading it: one more file a network with KEEP_REMOTE=1. KEEP_REPLACED=0 deletes it at once.
#
# A backup must hold the chain's complete data: every module of the build that stores data, recorded from block 0
# to the backup's height with no gap (check-complete.mjs). One that does not is removed and not uploaded, the
# bucket keeps what it has, and the network counts as failed. REQUIRE_COMPLETE=0 turns the check off;
# NOT_REQUIRED_MODULES names modules that may be absent.
#
# A network whose backup fails does not stop the others. Exit status: 0 all done, 1 at least one failed,
# 2 wrong usage or settings.
#
# Low priority by default, so a server's API and sync keep the machine: the script and everything it starts
# (node, pg_dump, zstd, gcloud) run at the lowest CPU priority (NICE_LEVEL=19) and, on Linux, in the idle disk
# class (IO_IDLE=1); zstd uses one thread (ZSTD_THREADS=1). The database's own side of the dump is one
# PostgreSQL backend, which the script cannot slow down.
#
# Needs: bash, node, zstd, gcloud (unless --no-upload), the PostgreSQL 18 pg_dump, sha256sum or shasum.
# Written for macOS's bash 3.2 and for Linux.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
CONF="$HERE/backup.conf"
UPLOAD=1
KEEP_LOCAL=0
ARG_NETWORKS=""

while [ $# -gt 0 ]; do
  case "$1" in
    --config) [ $# -ge 2 ] || { echo "--config needs a file" >&2; exit 2; }; CONF="$2"; shift 2 ;;
    --no-upload) UPLOAD=0; shift ;;
    --keep-local) KEEP_LOCAL=1; shift ;;
    -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "unknown option: $1" >&2; exit 2 ;;
    *) ARG_NETWORKS="$ARG_NETWORKS $1"; shift ;;
  esac
done

log() { echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') $*"; }
die() { echo "backup-to-gcs: $*" >&2; exit 2; }

[ -f "$CONF" ] || die "settings file not found: $CONF"
# shellcheck disable=SC1090
. "$CONF"

: "${UMBRADB_BUILD:?set UMBRADB_BUILD in $CONF}"
: "${WORK_DIR:?set WORK_DIR in $CONF}"
GCLOUD="${GCLOUD:-gcloud}"
ZSTD_LEVEL="${ZSTD_LEVEL:-3}"
ZSTD_THREADS="${ZSTD_THREADS:-1}"
NICE_LEVEL="${NICE_LEVEL:-19}"
IO_IDLE="${IO_IDLE:-1}"
MIN_FREE_GB="${MIN_FREE_GB:-0}"
PREFIX="${PREFIX:-}"
KEEP_REMOTE="${KEEP_REMOTE:-0}"
case "$KEEP_REMOTE" in *[!0-9]*|"") die "KEEP_REMOTE is a number of backups to keep (0 keeps all), not: $KEEP_REMOTE" ;; esac
KEEP_REPLACED="${KEEP_REPLACED:-1}"
case "$KEEP_REPLACED" in 0|1) ;; *) die "KEEP_REPLACED is 1 or 0, not: $KEEP_REPLACED" ;; esac
REQUIRE_COMPLETE="${REQUIRE_COMPLETE:-1}"
case "$REQUIRE_COMPLETE" in 0|1) ;; *) die "REQUIRE_COMPLETE is 1 or 0, not: $REQUIRE_COMPLETE" ;; esac
# confidential-holdings stores the viewing sessions of the server it runs on, not chain data.
NOT_REQUIRED_MODULES="${NOT_REQUIRED_MODULES-confidential-holdings}"
NETWORK_LIST="${ARG_NETWORKS:-${NETWORKS:-}}"
[ -n "$(echo "$NETWORK_LIST" | tr -d ' ')" ] || die "no network given, and NETWORKS is empty in $CONF"

CLI="$UMBRADB_BUILD/dist/cli/main.js"
[ -f "$CLI" ] || die "no UmbraDB build at $UMBRADB_BUILD (dist/cli/main.js is missing)"
command -v node >/dev/null || die "node is not on PATH"
command -v zstd >/dev/null || die "zstd is not on PATH"

if [ "$UPLOAD" = 1 ]; then
  : "${BUCKET:?set BUCKET in $CONF}"
  command -v "$GCLOUD" >/dev/null || die "gcloud not found ($GCLOUD); set GCLOUD in $CONF"
  if [ -n "${GCS_KEY_FILE:-}" ]; then
    [ -r "$GCS_KEY_FILE" ] || die "service account key not readable: $GCS_KEY_FILE"
    # gcloud uses this key for these calls only; the machine's own gcloud login is left as it is.
    export CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE="$GCS_KEY_FILE"
  fi
  if [ -n "${GCS_IMPERSONATE:-}" ]; then
    # gcloud's own credentials act as this service account for these calls (no key file).
    export CLOUDSDK_AUTH_IMPERSONATE_SERVICE_ACCOUNT="$GCS_IMPERSONATE"
  fi
  # One object per upload: composite uploads delete their parts, which a create-only account may not do.
  export CLOUDSDK_STORAGE_PARALLEL_COMPOSITE_UPLOAD_ENABLED=False
  export CLOUDSDK_CORE_DISABLE_PROMPTS=1
  # Before any backup is made: a sign-in or permission problem ends the run here, not after the dumps. It also
  # makes the later "is this object there?" answers mean what they say.
  "$GCLOUD" storage ls "gs://$BUCKET/" >/dev/null || die "cannot list gs://$BUCKET with these credentials (above)"
fi

if [ -n "${UMBRADB_PG_DUMP:-}" ]; then export UMBRADB_PG_DUMP; fi
if [ -z "${PGPASSWORD:-}" ] && [ -n "${PGPASSWORD_FILE:-}" ]; then
  [ -r "$PGPASSWORD_FILE" ] || die "password file not readable: $PGPASSWORD_FILE"
  PGPASSWORD="$(cat "$PGPASSWORD_FILE")"
fi
if [ -n "${PGPASSWORD:-}" ]; then export PGPASSWORD; fi

COMMIT="${UMBRADB_COMMIT:-$(git -C "$UMBRADB_BUILD" rev-parse --short=8 HEAD 2>/dev/null || true)}"
case "$COMMIT" in *[!0-9A-Za-z._-]*) die "the commit goes into the object name and may hold only letters, digits, . _ and -: $COMMIT" ;; esac

sha256_of() {
  if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi
}
size_of() { wc -c < "$1" | tr -d ' '; }
free_gb() { df -Pk "$1" | awk 'NR==2 { print int($4 / 1048576) }'; }
# A field of the manifest, the JSON after "-- umbradb-backup " on the file's first line.
manifest_field() {
  head -n 1 "$1" | node -e '
    let s = ""; process.stdin.on("data", (d) => (s += d)).on("end", () => {
      const at = s.indexOf("{");
      if (!s.startsWith("-- umbradb-backup ") || at < 0) process.exit(1);
      const v = JSON.parse(s.slice(at))[process.argv[1]];
      if (typeof v !== "string" || !/^[0-9A-Za-z._-]+$/.test(v)) process.exit(1);
      process.stdout.write(v);
    });' "$2"
}

# Lower this shell's priority; every process it starts inherits it. A process may always lower its own.
if [ "$NICE_LEVEL" != 0 ]; then
  renice -n "$NICE_LEVEL" -p $$ >/dev/null 2>&1 || log "could not set CPU priority $NICE_LEVEL; going on at the normal one"
fi
if [ "$IO_IDLE" = 1 ] && command -v ionice >/dev/null 2>&1; then
  ionice -c 3 -p $$ >/dev/null 2>&1 || log "could not set the idle disk class; going on at the normal one"
fi

mkdir -p "$WORK_DIR"
LOCK="$WORK_DIR/.lock"
mkdir "$LOCK" 2>/dev/null || die "another run holds $LOCK (remove it if no run is in progress)"
IN_BUCKET="$WORK_DIR/.in-bucket"
PAGE_AT_START="$WORK_DIR/.page-at-start"
trap 'rm -f "$IN_BUCKET" "$PAGE_AT_START"; rmdir "$LOCK" 2>/dev/null || true' EXIT

remote_folder() { echo "gs://${BUCKET:-}/${PREFIX:+$PREFIX/}$1"; }

# linked <network> <snapshots.json>: the backup that file links; nothing when there is no such file or no link.
linked() {
  node -e '
    let s;
    try { s = JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8")).snapshots[process.argv[2]]; } catch {}
    if (s && s.available) process.stdout.write(s.file);' "$2" "$1"
}

publish_page() { "$HERE/publish-page.sh" --config "$CONF" || { log "page: FAILED"; return 1; }; }

# prune_remote <network> <this run's backup>: with KEEP_REMOTE=N, deletes the network's backups in the bucket, each
# with its .sha256, except
#   - this run's, and the N-1 highest of the others;
#   - with a page, the one it links now;
#   - with a page and KEEP_REPLACED=1, the last one uploaded before this run's, and the one the page linked when the
#     run began with all uploaded after it (an older one only when the page could not be written the last time).
# Called only once this run's backup is in the bucket and checked, and the page, if there is one, is written.
prune_remote() {
  local net="$1" current="$2" folder now="" before="" spare=0 list keep url name
  [ "$KEEP_REMOTE" -gt 0 ] || return 0
  folder="$(remote_folder "$net")"
  if [ -n "${PAGE_DIR:-}" ]; then
    now="$(linked "$net" "$PAGE_DIR/snapshots.json")"
    before="$(linked "$net" "$PAGE_AT_START")"
    spare="$KEEP_REPLACED"
  fi
  list="$("$GCLOUD" storage ls -l "$folder/")"
  # In: "<height> <upload time> <name>", the highest first. Out: the names to keep.
  keep="$(printf '%s\n' "$list" \
    | sed -n "s|^ *[0-9][0-9]*  *\([^ ]*\)  *$folder/\($net-\([0-9][0-9]*\)-v[^/]*\.backup\.zst\)\$|\3 \1 \2|p" \
    | sort -rn | awk -v current="$current" -v now="$now" -v before="$before" -v n="$KEEP_REMOTE" -v spare="$spare" '
      { name[NR] = $3; time[$3] = $2 }
      END {
        for (i = 1; i <= NR; i++) if (name[i] != current && (last == "" || time[name[i]] > time[last])) last = name[i]
        for (i = 1; i <= NR; i++) {
          b = name[i]
          if (b == current || ++others < n || b == now) print b
          else if (spare && (b == last || ((before in time) && time[b] >= time[before]))) print b
        }
      }')"
  while read -r _ _ url; do
    name="${url##*/}"
    case "$name" in "$net"-[0-9]*-v*.backup.zst|"$net"-[0-9]*-v*.backup.zst.sha256) ;; *) continue ;; esac
    if printf '%s\n' "$keep" | grep -qxF "${name%.sha256}"; then continue; fi
    "$GCLOUD" storage rm "$url" </dev/null >/dev/null \
      || { echo "$net: this run's backup is in the bucket, but $url could not be removed" >&2; return 1; }
    log "$net: removed $url (KEEP_REMOTE=$KEEP_REMOTE)"
  done <<LIST
$list
LIST
}

# Makes, checks and uploads one network's backup. Its name goes into $IN_BUCKET once it is in the bucket.
backup_one() {
  net="$1"
  case "$net" in *[!a-z0-9-]*|"") echo "bad network name: $net" >&2; return 2 ;; esac
  var="CONFIG_$(echo "$net" | tr '-' '_')"
  config="${!var:-}"
  [ -n "$config" ] || { echo "no $var in $CONF" >&2; return 2; }
  [ -f "$config" ] || { echo "$var: file not found: $config" >&2; return 2; }

  free="$(free_gb "$WORK_DIR")"
  if [ "$free" -lt "$MIN_FREE_GB" ]; then
    echo "$net: $free GB free in $WORK_DIR, fewer than MIN_FREE_GB=$MIN_FREE_GB" >&2; return 1
  fi

  plain="$WORK_DIR/$net.backup"
  packed=""; sum=""
  cleanup() {
    rm -f "$plain"
    if [ "$KEEP_LOCAL" = 0 ] && [ "$UPLOAD" = 1 ]; then rm -f "$packed" "$sum"; fi
  }
  trap cleanup EXIT
  rm -f "$plain"

  log "$net: backup starts ($free GB free)"
  # From the configuration's folder: its history file path is relative to it.
  ( cd "$(dirname "$config")" && UMBRADB_NETWORK="$net" node "$CLI" backup --out "$plain" --config "$config" )
  height="$(manifest_field "$plain" height)" || { echo "$net: no height in the backup's manifest" >&2; return 1; }
  version="$(manifest_field "$plain" umbradb)" || { echo "$net: no umbradb version in the backup's manifest" >&2; return 1; }
  if [ "$REQUIRE_COMPLETE" = 1 ]; then
    # shellcheck disable=SC2086 # one argument per module id
    complete="$(node "$HERE/check-complete.mjs" "$plain" "$UMBRADB_BUILD" $NOT_REQUIRED_MODULES)" \
      || { echo "$net: the backup is not complete, or that could not be checked (above); nothing is kept or uploaded" >&2; return 1; }
    log "$net: $complete"
  fi
  name="$net-$height-v$version${COMMIT:+-$COMMIT}.backup.zst"
  object="$(remote_folder "$net")/$name"
  packed="$WORK_DIR/$name"; sum="$packed.sha256"
  log "$net: height $height, umbradb $version${COMMIT:+ ($COMMIT)}, plain $(size_of "$plain") bytes"

  # The run's first step listed the bucket with these credentials, so a failure here means "not there".
  if [ "$UPLOAD" = 1 ] && "$GCLOUD" storage ls "$object" >/dev/null 2>&1; then
    log "$net: $object exists already (same height and build); nothing uploaded"
    echo "$name" > "$IN_BUCKET"
    return 0
  fi

  rm -f "$packed" "$sum"
  zstd -q "-T$ZSTD_THREADS" "-$ZSTD_LEVEL" --rm -o "$packed" "$plain"
  hash="$(sha256_of "$packed")"
  echo "$hash  $name" > "$sum"
  bytes="$(size_of "$packed")"
  log "$net: compressed to $bytes bytes, sha256 $hash"

  if [ "$UPLOAD" = 0 ]; then log "$net: kept $packed (--no-upload)"; return 0; fi

  "$GCLOUD" storage cp --no-clobber \
    --custom-metadata="network=$net,height=$height,umbradb-version=$version,umbradb-commit=${COMMIT:-unknown},sha256=$hash" \
    "$packed" "$object"
  "$GCLOUD" storage cp --no-clobber "$sum" "$object.sha256"
  remote="$("$GCLOUD" storage objects describe "$object" --format='value(size)')"
  if [ "$remote" != "$bytes" ]; then
    echo "$net: $object holds $remote bytes, the local file $bytes" >&2; return 1
  fi
  # --no-clobber leaves a .sha256 that was already there: it must be this file's.
  if [ "$("$GCLOUD" storage cat "$object.sha256")" != "$hash  $name" ]; then
    echo "$net: $object.sha256 does not hold this file's checksum ($hash)" >&2; return 1
  fi
  log "$net: uploaded $object ($bytes bytes, size and .sha256 checked)"
  echo "$name" > "$IN_BUCKET"
}

FAILED=""
PAGE_FAILED=0
PAGE_WRITTEN=0
# What the page links before the first network: each rewrite below also renews the links of the other networks.
rm -f "$PAGE_AT_START"
if [ -f "${PAGE_DIR:-}/snapshots.json" ]; then cp "$PAGE_DIR/snapshots.json" "$PAGE_AT_START"; fi
for net in $NETWORK_LIST; do
  rm -f "$IN_BUCKET"
  set +e
  ( set -e; backup_one "$net" )
  rc=$?
  set -e
  if [ "$rc" != 0 ]; then FAILED="$FAILED $net"; log "$net: FAILED (status $rc)"; continue; fi
  [ -f "$IN_BUCKET" ] || continue # --no-upload
  name="$(cat "$IN_BUCKET")"

  # The page first, then the deletion: the page never links a file that is gone.
  if [ -n "${PAGE_DIR:-}" ]; then
    if publish_page; then PAGE_WRITTEN=1; else
      PAGE_WRITTEN=0; PAGE_FAILED=1
      log "$net: the page was not written with the new backup; no older one is deleted"
      continue
    fi
  fi
  set +e
  ( set -e; prune_remote "$net" "$name" )
  rc=$?
  set -e
  if [ "$rc" != 0 ]; then FAILED="$FAILED $net"; log "$net: FAILED (status $rc)"; fi
done

# Every run that uploads renews the page's links, also one in which every network failed. When the last attempt
# above failed, this is a second one.
if [ "$UPLOAD" = 1 ] && [ -n "${PAGE_DIR:-}" ] && [ "$PAGE_WRITTEN" = 0 ]; then publish_page || PAGE_FAILED=1; fi
if [ "$PAGE_FAILED" = 1 ]; then FAILED="$FAILED page"; fi

if [ -n "$FAILED" ]; then log "failed:$FAILED"; exit 1; fi
log "done: $(echo $NETWORK_LIST)"
