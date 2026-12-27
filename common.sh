# Shared by sign-urls.sh and publish-page.sh. Sourced after the settings file, not run.

GCLOUD="${GCLOUD:-gcloud}"
: "${BUCKET:?set BUCKET in the settings file}"
ROOT="gs://$BUCKET/${PREFIX:+$PREFIX/}"

# The same sign-in as backup-to-gcs.sh, for listing and reading the bucket.
if [ -n "${GCS_KEY_FILE:-}" ]; then
  [ -r "$GCS_KEY_FILE" ] || { echo "service account key not readable: $GCS_KEY_FILE" >&2; exit 2; }
  export CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE="$GCS_KEY_FILE"
fi
if [ -n "${GCS_IMPERSONATE:-}" ]; then export CLOUDSDK_AUTH_IMPERSONATE_SERVICE_ACCOUNT="$GCS_IMPERSONATE"; fi
export CLOUDSDK_CORE_DISABLE_PROMPTS=1

# How links are signed. A key file signs on this machine, for up to seven days. Without one, gcloud's login signs
# as the service account SIGN_AS through Google, which allows twelve hours at most.
SIGN_KEY="${SIGN_KEY_FILE:-}"
if [ -z "$SIGN_KEY" ] && [ -z "${SIGN_AS:-}" ]; then SIGN_KEY="${GCS_KEY_FILE:-}"; fi
if [ -n "$SIGN_KEY" ]; then
  [ -r "$SIGN_KEY" ] || { echo "signing key not readable: $SIGN_KEY" >&2; exit 2; }
elif [ -z "${SIGN_AS:-}" ]; then
  echo "nothing to sign links with: set SIGN_KEY_FILE (or GCS_KEY_FILE), or SIGN_AS" >&2; exit 2
fi

# duration_seconds <30m|12h|1d|90s|3600>: the duration in seconds.
duration_seconds() {
  local n="${1%[smhd]}"
  case "$n" in *[!0-9]*|"") echo "not a duration (use 30m, 24h, 7d): $1" >&2; return 2 ;; esac
  case "$1" in
    *d) echo $((n * 86400)) ;;
    *h) echo $((n * 3600)) ;;
    *m) echo $((n * 60)) ;;
    *) echo "$n" ;;
  esac
}

# The bucket's region is part of what is signed. Reading it from the bucket needs a permission that the
# object roles do not have, so SIGN_REGION is the dependable way.
sign_region() {
  if [ -z "${SIGN_REGION:-}" ]; then
    SIGN_REGION="$("$GCLOUD" storage buckets describe "gs://$BUCKET" --format='value(location)' | tr '[:upper:]' '[:lower:]')"
    [ -n "$SIGN_REGION" ] || { echo "could not read the region of gs://$BUCKET: set SIGN_REGION" >&2; return 1; }
  fi
}

# sign_url <gs:// object> <seconds>: prints the link. Fails, with gcloud's own message, when it cannot sign.
sign_url() {
  local url
  if [ -n "$SIGN_KEY" ]; then
    url="$("$GCLOUD" storage sign-url "$1" --duration="${2}s" --region="$SIGN_REGION" \
      --private-key-file="$SIGN_KEY" --format='value(signed_url)')" || return 1
  else
    url="$("$GCLOUD" storage sign-url "$1" --duration="${2}s" --region="$SIGN_REGION" \
      --impersonate-service-account="$SIGN_AS" --format='value(signed_url)')" || return 1
  fi
  case "$url" in https://*) printf '%s\n' "$url" ;; *) echo "no link was signed for $1" >&2; return 1 ;; esac
}
