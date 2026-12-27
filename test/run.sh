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

# KEEP_REPLACED=0 unless a check says otherwise: older backups go as soon as the page links the new one.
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
KEEP_REPLACED=0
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

# Nightly runs over three networks. After every gcloud call test/watch-links looks for links to files that are gone:
# "linked" ones are on the page now, "seen" ones were on it at some point of this run.
nights() { # nights <bucket> [more lines]: a new bucket and a new page, with the settings a server has
  rm -rf "$T/page"; mkdir -p "$FAKE_GCS/$1"
  conf 1 "BUCKET=$1
NETWORKS=\"preview mainnet preprod\"
CONFIG_mainnet=\"$T/configs/all.config.ts\"
${2:-}"
}
night() { # night <height> [setting of the stand-ins]: one run over the three networks; sets rc
  mkdir -p "$T/watch"; rm -f "$T/watch/"*; touch "$T/watch/broken" "$T/watch/seen"
  set +e
  ( export WATCH="$T/watch" WATCH_PAGE="$T/page" FAKE_STEP="$HERE/watch-links" FAKE_HEIGHT="$1"
    if [ -n "${2:-}" ]; then export "${2?}"; fi
    backup; rc=$?; "$FAKE_STEP"; exit "$rc" )
  rc=$?
  set -e
  [ "$(wc -l < "$T/watch/steps")" -gt 10 ] || { echo "FAILED: the links were not watched"; cat "$T/out"; exit 1; }
}
broken() { { grep "^$1" "$T/watch/broken" || true; } | sort -u | tr '\n' ' '; }
heights() { # heights <bucket> <network>: of the backups in the bucket; each must have its .sha256
  local f
  for f in "$FAKE_GCS/$1/$2/"*.zst; do
    [ -f "$f.sha256" ] || echo "no-checksum:$f"
    f="${f##*/"$2"-}"; echo "${f%%-*}"
  done | sort -n | tr '\n' ' '
}
page() { # the heights on the page: preview mainnet preprod
  node -e 'const s=JSON.parse(require("fs").readFileSync(process.argv[1])).snapshots; console.log(s.preview.height, s.mainnet.height, s.preprod.height)' "$T/page/snapshots.json"
}
good_links() { # good_links <what>: no link broke, also not for a reader of an earlier page of the same run
  check "$1: every link on the page works at every step" "$(broken linked)" ""
  check "$1: so does every link that was on it during the run" "$(broken seen)" ""
}

nights kept "KEEP_REPLACED=1"
night 1000; check "night 1: status" "$rc" 0
night 1001; check "night 2: status" "$rc" 0; good_links "night 2"
check "night 2: the page" "$(page)" "1001 1001 1001"
night 1002; check "night 3: status" "$rc" 0; good_links "night 3"
for net in preview mainnet preprod; do check "night 3: $net keeps the replaced backup, not the one before" "$(heights kept $net)" "1001 1002 "; done

night 1003 FAKE_CP_FAIL=mainnet-1003; check "an upload fails: status" "$rc" 1; good_links "an upload fails"
has "an upload fails: the run names the network" "$T/out" "failed: mainnet"
check "an upload fails: the network keeps what it has" "$(heights kept mainnet)" "1001 1002 "
check "an upload fails: the others go on" "$(heights kept preprod)" "1002 1003 "
check "an upload fails: the page" "$(page)" "1003 1002 1003"

touch "$T/once"
night 1004 "FAKE_SIGN_FAIL_ONCE=$T/once"; check "one page rewrite fails: status" "$rc" 1; good_links "one page rewrite fails"
has "one page rewrite fails: the run says so" "$T/out" "failed: page"
check "one page rewrite fails: that network's older backups stay" "$(heights kept preview)" "1002 1003 1004 "
check "one page rewrite fails: the next network's go" "$(heights kept preprod)" "1003 1004 "
check "one page rewrite fails: the page" "$(page)" "1004 1004 1004"

night 1005 FAKE_SIGN_FAIL=1; check "no page rewrite works: status" "$rc" 1; good_links "no page rewrite works"
check "no page rewrite works: the page stays" "$(page)" "1004 1004 1004"
check "no page rewrite works: nothing is deleted" "$(heights kept preprod)" "1003 1004 1005 "
night 1006; check "the page works again: status" "$rc" 0; good_links "the page works again"
check "the page works again: what it linked until now stays" "$(heights kept preprod)" "1004 1005 1006 "
night 1007; check "the night after: status" "$rc" 0; good_links "the night after"
check "the night after: back to two" "$(heights kept preprod)" "1006 1007 "
night 1007; check "the same height again: status" "$rc" 0; good_links "the same height again"
check "the same height again: the replaced backup stays" "$(heights kept preprod)" "1006 1007 "
night 900; check "a lower height: status" "$rc" 0; good_links "a lower height"
check "a lower height: the page has the backup uploaded last" "$(page)" "900 900 900"

nights kept-default
sed '/^KEEP_REPLACED=/d' "$T/backup.conf" > "$T/c" && mv "$T/c" "$T/backup.conf"
night 1000; night 1001; night 1002
check "KEEP_REPLACED is on by default" "$(heights kept-default preview)" "1001 1002 "

nights single
night 1000; night 1001; check "KEEP_REPLACED=0: status" "$rc" 0
check "KEEP_REPLACED=0: every link on the page works at every step" "$(broken linked)" ""
check "KEEP_REPLACED=0: one backup a network" "$(heights single preview)$(heights single mainnet)$(heights single preprod)" "1001 1001 1001 "
night 1002 FAKE_CP_FAIL=preprod-1002; check "KEEP_REPLACED=0, an upload fails: status" "$rc" 1
check "KEEP_REPLACED=0, an upload fails: links" "$(broken linked)" ""
night 1003 FAKE_SIGN_FAIL=1; check "KEEP_REPLACED=0, no page rewrite: status" "$rc" 1
check "KEEP_REPLACED=0, no page rewrite: links" "$(broken linked)" ""
check "KEEP_REPLACED=0, no page rewrite: the older backup stays" "$(heights single preview)" "1002 1003 "
night 1004; check "KEEP_REPLACED=0, the page works again: links" "$(broken linked)" ""
check "KEEP_REPLACED=0, the page works again: one backup" "$(heights single preview)" "1004 "

# With no page to break, an older backup goes right after its network's upload, whatever KEEP_REPLACED says.
nights no-page "PAGE_DIR=
KEEP_REPLACED=1"
night 1000; night 1001; check "no page: status" "$rc" 0
check "no page: one backup a network" "$(heights no-page preview)$(heights no-page mainnet)$(heights no-page preprod)" "1001 1001 1001 "
check "no page: none is written" "$(ls "$T/page" 2>/dev/null)" ""

# --no-upload touches neither the bucket nor the page.
nights single
"$REPO/publish-page.sh" --config "$T/backup.conf" > "$T/out" 2>&1
before="$(cat "$T/page/snapshots.json")$(find "$FAKE_GCS/single" | sort)"
FAKE_HEIGHT=1005 backup --no-upload preview; check "--no-upload: status" $? 0
check "--no-upload: the bucket and the page stay" "$(cat "$T/page/snapshots.json")$(find "$FAKE_GCS/single" | sort)" "$before"
rm -f "$T/work/"*

# The timer's rewrite lists the bucket, a whole run goes by, and only then the timer goes on: too late.
overlap() { # overlap <height>: sets rc to the status of the timer's rewrite
  rm -f "$T/go" "$T/go.waiting"
  FAKE_SIGN_WAIT="$T/go" "$REPO/publish-page.sh" --config "$T/backup.conf" > "$T/timer" 2>&1 & timer=$!
  until [ -e "$T/go.waiting" ]; do sleep 0.05; done
  FAKE_HEIGHT="$1" backup
  touch "$T/go"; set +e; wait "$timer"; rc=$?; set -e
}
# The timer's files may be gone by then, which ends its rewrite with a failure; the page is the run's either way.
overlap 1006; check "KEEP_REPLACED=0, overlap: the page stays the run's" "$(page)" "1006 1006 1006"
nights kept "KEEP_REPLACED=1"
overlap 1100; check "overlap: the page stays the run's" "$(page)" "1100 1100 1100"
check "overlap: the late rewrite is no failure" "$rc" 0
has "overlap: it says why it wrote nothing" "$T/timer" "a page made from a later listing is there already"

# Rewrites that finish at the same moment: the one with the latest listing is what stays, and no page is half written.
rm -rf "$T/page"; now="$(node -p 'Date.now()')"; pids=""
for n in 5 2 9 1 7 3 8 4 6; do
  printf 'preview\tpreview-%s-v0.10.0-abc12345.backup.zst\t%s\t1\t2026-12-08T00:00:00Z\t\thttps://bkt.storage.googleapis.com/x\t\n' "$n" "$n" \
    | node "$REPO/render-page.js" "$T/page" "$((now - 1000 + n))" 3600 >> "$T/out" 2>&1 & pids="$pids $!"
done
for p in $pids; do wait "$p"; done
check "nine rewrites at once: the latest listing stays" \
  "$(node -p 'JSON.parse(require("fs").readFileSync(process.argv[1])).snapshots.preview.height' "$T/page/snapshots.json")" "9"
has "nine rewrites at once: index.html is the same" "$T/page/index.html" "preview-9-v0.10.0"
check "nine rewrites at once: nothing else is left" "$(cd "$T/page" && find . -mindepth 1 | sort | tr '\n' ' ')" "./index.html ./snapshots.json "
mkdir "$T/page/.writing"; touch -t 202601010000 "$T/page/.writing"
"$REPO/publish-page.sh" --config "$T/backup.conf" > "$T/out" 2>&1; check "a killed rewrite does not block the next: status" $? 0
check "a killed rewrite does not block the next" "$(page)" "1100 1100 1100"

echo "all $PASSED checks passed"
