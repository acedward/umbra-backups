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
    -h|--help) sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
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
fi

if [ -n "${UMBRADB_PG_DUMP:-}" ]; then export UMBRADB_PG_DUMP; fi
if [ -z "${PGPASSWORD:-}" ] && [ -n "${PGPASSWORD_FILE:-}" ]; then
  [ -r "$PGPASSWORD_FILE" ] || die "password file not readable: $PGPASSWORD_FILE"
  PGPASSWORD="$(cat "$PGPASSWORD_FILE")"
fi
if [ -n "${PGPASSWORD:-}" ]; then export PGPASSWORD; fi

COMMIT="${UMBRADB_COMMIT:-$(git -C "$UMBRADB_BUILD" rev-parse --short=8 HEAD 2>/dev/null || true)}"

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
trap 'rmdir "$LOCK" 2>/dev/null || true' EXIT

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
  ( cd "$(dirname "$config")" && node "$CLI" backup --out "$plain" --config "$config" )
  height="$(manifest_field "$plain" height)" || { echo "$net: no height in the backup's manifest" >&2; return 1; }
  version="$(manifest_field "$plain" umbradb)" || { echo "$net: no umbradb version in the backup's manifest" >&2; return 1; }
  name="$net-$height-v$version${COMMIT:+-$COMMIT}.backup.zst"
  object="gs://${BUCKET:-}/${PREFIX:+$PREFIX/}$net/$name"
  packed="$WORK_DIR/$name"; sum="$packed.sha256"
  log "$net: height $height, umbradb $version${COMMIT:+ ($COMMIT)}, plain $(size_of "$plain") bytes"

  if [ "$UPLOAD" = 1 ] && "$GCLOUD" storage ls "$object" >/dev/null 2>&1; then
    log "$net: $object exists already (same height and build); nothing uploaded"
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
  log "$net: uploaded $object ($bytes bytes, size checked)"
}

FAILED=""
for net in $NETWORK_LIST; do
  set +e
  ( set -e; backup_one "$net" )
  rc=$?
  set -e
  if [ "$rc" != 0 ]; then FAILED="$FAILED $net"; log "$net: FAILED (status $rc)"; fi
done

if [ -n "$FAILED" ]; then log "failed:$FAILED"; exit 1; fi
log "done: $(echo $NETWORK_LIST)"
