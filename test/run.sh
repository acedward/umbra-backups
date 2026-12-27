#!/usr/bin/env bash
# Runs the scripts against a folder that stands in for the bucket (test/fake-gcloud) and a stand-in for the
# umbradb command (test/fake-build). Needs bash, node and zstd; touches nothing outside a temporary folder.
#
#   test/run.sh
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(dirname "$HERE")"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
export FAKE_GCS="$T/gcs"
mkdir -p "$FAKE_GCS/bkt" "$T/configs"
echo '{}' > "$T/key.json"
touch "$T/configs/all.config.ts"

conf() { # conf <KEEP_REMOTE> [more lines]
  cat > "$T/backup.conf" <<CONF
BUCKET=bkt
GCLOUD="$HERE/fake-gcloud"
GCS_KEY_FILE="$T/key.json"
UMBRADB_BUILD="$HERE/fake-build"
UMBRADB_COMMIT=abc12345
WORK_DIR="$T/work"
NICE_LEVEL=0
IO_IDLE=0
KEEP_REMOTE=$1
NETWORKS="preview preprod"
CONFIG_preview="$T/configs/all.config.ts"
CONFIG_preprod="$T/configs/all.config.ts"
SIGN_REGION=us-central1
PAGE_DIR="$T/page"
LINK_DURATION=24h
${2:-}
CONF
}
backup() { "$REPO/backup-to-gcs.sh" --config "$T/backup.conf" "$@" > "$T/out" 2>&1; }
objects() { (cd "$FAKE_GCS/bkt" && find . -type f | sed 's|^\./||' | LC_ALL=C sort | tr '\n' ' '); }
PASSED=0
check() { # check <what> <actual> <expected>
  if [ "$2" = "$3" ]; then PASSED=$((PASSED + 1)); else
    printf 'FAILED: %s\n  expected: %s\n  actual:   %s\n--- last output\n' "$1" "$3" "$2"; cat "$T/out" 2>/dev/null; exit 1
  fi
}
has() { # has <what> <file> <text>
  if grep -qF -- "$3" "$2"; then PASSED=$((PASSED + 1)); else printf 'FAILED: %s\n  not in %s: %s\n' "$1" "$2" "$3"; cat "$2"; exit 1; fi
}
name() { echo "$1/$1-$2-v0.10.0-abc12345.backup.zst"; }

# An older backup of preview with its checksum, and a file that is not a backup.
mkdir -p "$FAKE_GCS/bkt/preview"
echo old > "$FAKE_GCS/bkt/$(name preview 50)"; echo "x  y" > "$FAKE_GCS/bkt/$(name preview 50).sha256"
echo keep > "$FAKE_GCS/bkt/preview/notes.txt"

conf 1
FAKE_HEIGHT=100 backup; check "first run: status" $? 0
check "first run: one backup per network, the older one gone, other files kept" "$(objects)" \
  "$(name preprod 100) $(name preprod 100).sha256 preview/notes.txt $(name preview 100) $(name preview 100).sha256 "
has "first run: the removal is logged" "$T/out" "removed gs://bkt/$(name preview 50) (KEEP_REMOTE=1)"
check "the .sha256 in the bucket is the file's" \
  "$(cut -d' ' -f1 "$FAKE_GCS/bkt/$(name preview 100).sha256")" "$(sha256sum "$FAKE_GCS/bkt/$(name preview 100)" 2>/dev/null | cut -d' ' -f1 || shasum -a 256 "$FAKE_GCS/bkt/$(name preview 100)" | cut -d' ' -f1)"
check "nothing is left in WORK_DIR" "$(ls -A "$T/work" | tr '\n' ' ')" ""
has "the page lists preview" "$T/page/index.html" "preview-100-v0.10.0-abc12345.backup.zst"
has "the page's link is signed for 24 hours" "$T/page/index.html" "x-goog-expires=86400&amp;x-goog-signature=fake"
check "snapshots.json: height, version, commit" \
  "$(node -e 'const s=require(process.argv[1]).snapshots.preprod; console.log(s.height, s.version, s.commit, s.available, typeof s.sha256, s.url.startsWith("https://bkt.storage.googleapis.com/preprod/"))' "$T/page/snapshots.json")" \
  "100 0.10.0 abc12345 true string true"

FAKE_HEIGHT=100 backup; check "same height again: status" $? 0
has "same height again: nothing uploaded" "$T/out" "exists already"
check "same height again: bucket unchanged" "$(objects)" \
  "$(name preprod 100) $(name preprod 100).sha256 preview/notes.txt $(name preview 100) $(name preview 100).sha256 "

FAKE_HEIGHT=200 backup preview; check "next height, one network: status" $? 0
check "next height: preview replaced, preprod untouched" "$(objects)" \
  "$(name preprod 100) $(name preprod 100).sha256 preview/notes.txt $(name preview 200) $(name preview 200).sha256 "

conf 2
FAKE_HEIGHT=300 backup preview
check "KEEP_REMOTE=2: the two newest stay" "$(objects)" \
  "$(name preprod 100) $(name preprod 100).sha256 preview/notes.txt $(name preview 200) $(name preview 200).sha256 $(name preview 300) $(name preview 300).sha256 "

conf 0
FAKE_HEIGHT=400 backup preview
check "KEEP_REMOTE=0: nothing is deleted" "$(objects | wc -w | tr -d ' ')" "9"

conf 1
FAKE_HEIGHT=250 backup preview
check "KEEP_REMOTE=1 after a lower height: only this run's backup stays" "$(objects)" \
  "$(name preprod 100) $(name preprod 100).sha256 preview/notes.txt $(name preview 250) $(name preview 250).sha256 "

# A backup without the chain's complete data is refused, and the bucket keeps what it has.
entry() { printf '{"id":"%s","start":"%s","stop":%s}' "$1" "$2" "${3:-null}"; }
refused() { # refused <what> <history> <line the run prints>
  before="$(objects)"
  set +e; FAKE_HISTORY="$2" FAKE_HEIGHT=450 backup preview; rc=$?; set -e
  check "$1: status" "$rc" 1
  check "$1: the bucket is unchanged" "$(objects)" "$before"
  check "$1: nothing is left in WORK_DIR" "$(ls -A "$T/work" | tr '\n' ' ')" ""
  has "$1: the reason" "$T/out" "$3"
}
CORE="$(entry core 0),$(entry blocks-table 0)"
refused "a module that never ran" "[$CORE]" "states-table: not recorded"
refused "a module added later" "[$CORE,$(entry states-table 101)]" "states-table: no data for blocks 0 to 100"
refused "a module taken out" "[$CORE,$(entry states-table 0 '"400"')]" "states-table: no data for blocks 401 to 450"
refused "a module out for a while" "[$CORE,$(entry states-table 301),$(entry states-table 0 '"200"')]" "states-table: no data for blocks 201 to 300"
refused "no core" "[$(entry blocks-table 0),$(entry states-table 0)]" "core: not recorded"
FAKE_START=5 refused "a database that starts later" "[$CORE,$(entry states-table 0)]" "the database starts at block 5, not at 0"

FAKE_HISTORY="[$CORE,$(entry states-table 0 '"200"'),$(entry states-table 201)]" FAKE_HEIGHT=250 backup preview
check "a new version of a module from the next block on is no gap: status" $? 0
has "a complete backup says so" "$T/out" "complete: 3 modules from block 0 to 250"

conf 1 'NOT_REQUIRED_MODULES="confidential-holdings states-table"'
FAKE_HISTORY="[$CORE]" FAKE_HEIGHT=250 backup preview; check "NOT_REQUIRED_MODULES: status" $? 0
conf 1 'NOT_REQUIRED_MODULES=""'
set +e; FAKE_HEIGHT=250 backup preview; rc=$?; set -e
check "an empty NOT_REQUIRED_MODULES requires all: status" "$rc" 1
has "an empty NOT_REQUIRED_MODULES requires all" "$T/out" "confidential-holdings: not recorded"
conf 1 'REQUIRE_COMPLETE=0'
FAKE_HISTORY="[]" FAKE_HEIGHT=250 backup preview; check "REQUIRE_COMPLETE=0: status" $? 0
conf 1

# No access to the bucket: the run ends before any backup is made.
set +e; FAKE_GCS_DENY=1 FAKE_BACKUP_MARK="$T/mark" FAKE_HEIGHT=500 backup; rc=$?; set -e
check "no access: status 2" "$rc" 2
check "no access: no backup was started" "$(cat "$T/mark" 2>/dev/null)" ""

# A failed page run leaves the page that is there.
before="$(cat "$T/page/index.html")"
set +e; FAKE_SIGN_FAIL=1 "$REPO/publish-page.sh" --config "$T/backup.conf" > "$T/out" 2>&1; rc=$?; set -e
check "page: a signing failure fails the run" "$([ "$rc" != 0 ] && echo failed)" "failed"
check "page: the old page stays" "$(cat "$T/page/index.html")" "$before"
set +e; FAKE_GCS_DENY=1 "$REPO/publish-page.sh" --config "$T/backup.conf" > "$T/out" 2>&1; rc=$?; set -e
check "page: a listing failure fails the run" "$([ "$rc" != 0 ] && echo failed)" "failed"
check "page: the old page still stays" "$(cat "$T/page/index.html")" "$before"

# A network with no backup is shown as such.
conf 1 'NETWORKS="preview preprod mainnet"'
"$REPO/publish-page.sh" --config "$T/backup.conf" --duration 6h > "$T/out" 2>&1
check "page: a network without a backup" \
  "$(node -e 'const j=require(process.argv[1]); console.log(j.snapshots.mainnet.available, j.snapshots.preview.height, (Date.parse(j.linksExpire)-Date.parse(j.generated))/3600000)' "$T/page/snapshots.json")" "false 250 6"
has "page: says so" "$T/page/index.html" "No snapshot is available right now."

"$REPO/sign-urls.sh" --config "$T/backup.conf" --duration 1d preprod > "$T/out" 2>&1
check "sign-urls: one line per file of the network" "$(cut -f1 "$T/out" | tr '\n' ' ')" "$(name preprod 100) $(name preprod 100).sha256 "
has "sign-urls: one day" "$T/out" "x-goog-expires=86400"

# Without UMBRADB_NETWORK the stand-in refuses: the script must have set it.
conf 1
FAKE_BACKUP_MARK="$T/mark" FAKE_HEIGHT=600 backup
check "each backup ran with its own UMBRADB_NETWORK" "$(tr '\n' ' ' < "$T/mark")" "preview preprod "

echo "all $PASSED checks passed"
