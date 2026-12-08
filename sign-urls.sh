#!/usr/bin/env bash
# Print a signed download link for every backup file in the bucket (or under one network's folder).
# Anyone holding a link can download that file, with no Google account, until the link expires.
#
#   sign-urls.sh [--config FILE] [--duration 7d] [NETWORK ...]
#
# Output: one line per file, "<object path><TAB><url>". Seven days is the longest Google allows.
#
# Signs as the service account SIGN_AS of the settings file, through gcloud's own login. That login needs the
# role "Service Account Token Creator" on the service account, the service account needs it on itself, and
# the project needs the IAM Credentials API (iamcredentials.googleapis.com) enabled.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
CONF="$HERE/backup.conf"
DURATION=7d
NETS=""
while [ $# -gt 0 ]; do
  case "$1" in
    --config) CONF="$2"; shift 2 ;;
    --duration) DURATION="$2"; shift 2 ;;
    -h|--help) sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "unknown option: $1" >&2; exit 2 ;;
    *) NETS="$NETS $1"; shift ;;
  esac
done
# shellcheck disable=SC1090
. "$CONF"
: "${BUCKET:?set BUCKET in $CONF}"
: "${SIGN_AS:?set SIGN_AS (the signing service account) in $CONF}"
GCLOUD="${GCLOUD:-gcloud}"
ROOT="gs://$BUCKET/${PREFIX:+$PREFIX/}"
REGION="${SIGN_REGION:-$("$GCLOUD" storage buckets describe "gs://$BUCKET" --format='value(location)' | tr '[:upper:]' '[:lower:]')}"

if [ -z "$NETS" ]; then PATTERNS="$ROOT**"; else PATTERNS=""; for n in $NETS; do PATTERNS="$PATTERNS $ROOT$n/**"; done; fi
# shellcheck disable=SC2086
"$GCLOUD" storage ls $PATTERNS | sort | while read -r object; do
  case "$object" in */) continue ;; esac
  url="$("$GCLOUD" storage sign-url "$object" --duration="$DURATION" --region="$REGION" \
    --impersonate-service-account="$SIGN_AS" --format='value(signed_url)' 2>/dev/null)"
  printf '%s\t%s\n' "${object#gs://"$BUCKET"/}" "$url"
done
