#!/usr/bin/env bash
# Write the download page: index.html and snapshots.json, listing the newest backup of every network in the
# bucket with a signed download link. A web server serves the folder as it is; the files themselves are
# downloaded from Google, not from that server.
#
#   publish-page.sh [--config FILE] [--out DIR] [--duration 24h]
#
#   --config FILE    settings file (default: backup.conf beside this script)
#   --out DIR        where the two files go (default: PAGE_DIR of the settings file)
#   --duration D     how long the links work (default: LINK_DURATION of the settings file, or 24h)
#
# Links expire, so the page is written again before they do: run this more often than the duration, for
# example every 6 hours for 24-hour links. backup-to-gcs.sh also runs it after each upload when PAGE_DIR is set.
#
# A link that lasts more than twelve hours needs a key file to sign with; see sign-urls.sh and the README.
#
# The page is replaced only when the whole listing and every signature worked: on any failure the page that is
# there stays. A network with no backup in the bucket is shown as such. The newest backup is the one uploaded last.
#
# Two of these may run at the same time: a page made from an earlier listing never replaces one made from a later
# listing, and the run that comes too late ends with status 0.
#
# Needs: bash, node, gcloud.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
CONF="$HERE/backup.conf"
OUT=""
DURATION=""
while [ $# -gt 0 ]; do
  case "$1" in
    --config) [ $# -ge 2 ] || { echo "--config needs a file" >&2; exit 2; }; CONF="$2"; shift 2 ;;
    --out) [ $# -ge 2 ] || { echo "--out needs a folder" >&2; exit 2; }; OUT="$2"; shift 2 ;;
    --duration) [ $# -ge 2 ] || { echo "--duration needs a value, as 24h" >&2; exit 2; }; DURATION="$2"; shift 2 ;;
    -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
[ -f "$CONF" ] || { echo "settings file not found: $CONF" >&2; exit 2; }
# shellcheck disable=SC1090
. "$CONF"
# shellcheck source=common.sh
. "$HERE/common.sh"

OUT="${OUT:-${PAGE_DIR:-}}"
[ -n "$OUT" ] || { echo "no folder for the page: set PAGE_DIR in $CONF, or give --out" >&2; exit 2; }
[ -n "$(echo "${NETWORKS:-}" | tr -d ' ')" ] || { echo "NETWORKS is empty in $CONF" >&2; exit 2; }
command -v node >/dev/null || { echo "node is not on PATH" >&2; exit 2; }
SECONDS_VALID="$(duration_seconds "${DURATION:-${LINK_DURATION:-24h}}")"
sign_region

log() { echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') page: $*"; }
TAB="$(printf '\t')"

# Every object of the bucket: "<bytes>  <time>  <gs:// address>" lines. One listing, so that a failure is a
# failure of the run and never reads as "this network has no backup". The time (in milliseconds) is taken before it:
# the listing has everything that was uploaded until then.
LISTED="$(node -p 'Date.now()')"
LISTING="$("$GCLOUD" storage ls -l -r "gs://$BUCKET/")"

ROWS=""
for net in $NETWORKS; do
  # "<upload time> <height> <bytes> <address>" of the network's backups, the last uploaded first.
  newest="$(printf '%s\n' "$LISTING" | awk -v dir="$ROOT$net/" -v net="$net" '
    NF == 3 && index($3, dir) == 1 {
      name = substr($3, length(dir) + 1)
      if (name ~ ("^" net "-[0-9]+-v[^/]*\\.backup\\.zst$")) {
        height = substr(name, length(net) + 2); sub(/-.*/, "", height)
        print $2, height, $1, $3
      }
    }' | LC_ALL=C sort -k1,1r -k2,2nr | head -n 1)"
  if [ -z "$newest" ]; then
    log "$net: no backup in $ROOT$net/"
    ROWS="$ROWS$net
"
    continue
  fi
  # shellcheck disable=SC2086
  set -- $newest
  created="$1"; height="$2"; bytes="$3"; object="$4"
  name="${object##*/}"
  hash=""; hash_url=""
  if printf '%s\n' "$LISTING" | awk -v o="$object.sha256" 'NF == 3 && $3 == o { found = 1 } END { exit !found }'; then
    hash="$("$GCLOUD" storage cat "$object.sha256" | awk 'NR == 1 { print $1 }')"
    case "$hash" in *[!0-9a-f]*|"") echo "$object.sha256 does not hold a checksum" >&2; exit 1 ;; esac
    hash_url="$(sign_url "$object.sha256" "$SECONDS_VALID")"
  fi
  url="$(sign_url "$object" "$SECONDS_VALID")"
  ROWS="$ROWS$net$TAB$name$TAB$height$TAB$bytes$TAB$created$TAB$hash$TAB$url$TAB$hash_url
"
  log "$net: $name"
done

mkdir -p "$OUT"
RESULT="$(printf '%s' "$ROWS" | PAGE_TITLE="${PAGE_TITLE:-UmbraDB snapshots}" PAGE_NOTE="${PAGE_NOTE:-}" \
  node "$HERE/render-page.js" "$OUT" "$LISTED" "$SECONDS_VALID")"
log "$RESULT"
