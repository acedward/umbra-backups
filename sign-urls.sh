#!/usr/bin/env bash
# Print a signed download link for every backup file in the bucket (or under one network's folder).
# Anyone holding a link can download that file, with no Google account, until the link expires.
#
#   sign-urls.sh [--config FILE] [--duration 7d] [NETWORK ...]
#
# Output: one line per file, "<object path><TAB><url>".
#
# Signs with a service account's key file when the settings file has one (SIGN_KEY_FILE, or GCS_KEY_FILE when
# SIGN_AS is not set): on this machine, for up to seven days, the longest Google allows.
# Otherwise it signs as the service account SIGN_AS through gcloud's own login, for up to twelve hours. That
# login needs the role "Service Account Token Creator" on the service account, the service account needs it on
# itself, and the project needs the IAM Credentials API (iamcredentials.googleapis.com) enabled.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
CONF="$HERE/backup.conf"
DURATION=""
NETS=""
while [ $# -gt 0 ]; do
  case "$1" in
    --config) [ $# -ge 2 ] || { echo "--config needs a file" >&2; exit 2; }; CONF="$2"; shift 2 ;;
    --duration) [ $# -ge 2 ] || { echo "--duration needs a value, as 12h or 7d" >&2; exit 2; }; DURATION="$2"; shift 2 ;;
    -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "unknown option: $1" >&2; exit 2 ;;
    *) NETS="$NETS $1"; shift ;;
  esac
done
[ -f "$CONF" ] || { echo "settings file not found: $CONF" >&2; exit 2; }
# shellcheck disable=SC1090
. "$CONF"
# shellcheck source=common.sh
. "$HERE/common.sh"

if [ -z "$DURATION" ]; then if [ -n "$SIGN_KEY" ]; then DURATION=7d; else DURATION=12h; fi; fi
SECONDS_VALID="$(duration_seconds "$DURATION")"
sign_region

if [ -z "$NETS" ]; then PATTERNS="$ROOT**"; else PATTERNS=""; for n in $NETS; do PATTERNS="$PATTERNS $ROOT$n/**"; done; fi
# shellcheck disable=SC2086
OBJECTS="$("$GCLOUD" storage ls $PATTERNS | sort)"
for object in $OBJECTS; do
  case "$object" in */) continue ;; esac
  url="$(sign_url "$object" "$SECONDS_VALID")"
  printf '%s\t%s\n' "${object#gs://"$BUCKET"/}" "$url"
done
