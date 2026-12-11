#!/usr/bin/env bash
#
# Fetch signing material + App Store Connect credentials from the 1Password
# `Schrift` vault into <dir> and export them as environment variables.
#
#   CI:     bash scripts/fetch-signing.sh "$RUNNER_TEMP/signing"   (writes $GITHUB_ENV)
#   local:  eval "$(scripts/fetch-signing.sh "$(mktemp -d)")"      (prints exports)
#
# FETCH_MAC_SIGNING=1 also fetches the Mac items (testflight.yml's `mac` job only), so
# a Mac item problem can't stop the iOS release.
#
# Needs the `op` CLI, signed in (locally) or OP_SERVICE_ACCOUNT_TOKEN (CI).
# Item names are fixed; see docs/testflight-setup.md. Values are never echoed.

set -euo pipefail
umask 077

dir="${1:?usage: fetch-signing.sh <dir>}"
vault="${OP_VAULT:-Schrift}"
mkdir -p "$dir"
dir="$(cd "$dir" && pwd)"

op document get "Schrift Distribution Certificate" --vault "$vault" --out-file "$dir/distribution.p12" --force >/dev/null
op document get "Schrift App Store Profile" --vault "$vault" --out-file "$dir/appstore.mobileprovision" --force >/dev/null
op document get "Schrift Watch App Store Profile" --vault "$vault" --out-file "$dir/watch-appstore.mobileprovision" --force >/dev/null
op read --force --out-file "$dir/AuthKey.p8" "op://$vault/Schrift App Store Connect API Key/AuthKey.p8" >/dev/null

key="Schrift App Store Connect API Key"
ASC_KEY_ID="$(op read "op://$vault/$key/key_id")"
ASC_ISSUER_ID="$(op read "op://$vault/$key/issuer_id")"
DEVELOPER_TEAM_ID="$(op read "op://$vault/$key/team_id")"
DIST_CERT_PASSWORD="$(op read "op://$vault/Schrift Distribution Certificate Password/password")"

DIST_CERT_P12="$dir/distribution.p12"
PROVISIONING_PROFILE="$dir/appstore.mobileprovision"
WATCH_PROVISIONING_PROFILE="$dir/watch-appstore.mobileprovision"
ASC_KEY_P8="$dir/AuthKey.p8"
names="DIST_CERT_P12 DIST_CERT_PASSWORD PROVISIONING_PROFILE WATCH_PROVISIONING_PROFILE ASC_KEY_P8 ASC_KEY_ID ASC_ISSUER_ID DEVELOPER_TEAM_ID"

if [ "${FETCH_MAC_SIGNING:-}" = 1 ]; then
  op document get "Schrift Mac App Store Profile" --vault "$vault" --out-file "$dir/mac-appstore.provisionprofile" --force >/dev/null
  op document get "Schrift Mac Installer Certificate" --vault "$vault" --out-file "$dir/mac-installer.p12" --force >/dev/null
  MAC_INSTALLER_PASSWORD="$(op read "op://$vault/Schrift Mac Installer Certificate Password/password")"
  MAC_PROVISIONING_PROFILE="$dir/mac-appstore.provisionprofile"
  MAC_INSTALLER_P12="$dir/mac-installer.p12"
  names="$names MAC_PROVISIONING_PROFILE MAC_INSTALLER_P12 MAC_INSTALLER_PASSWORD"
fi

for name in $names; do
  value="${!name}"
  case "$value" in *$'\n'* | *$'\r'*) echo "error: $name contains a newline" >&2; exit 1 ;; esac
  if [ -n "${GITHUB_ENV:-}" ]; then
    case "$name" in
      DIST_CERT_P12 | PROVISIONING_PROFILE | WATCH_PROVISIONING_PROFILE | MAC_PROVISIONING_PROFILE | MAC_INSTALLER_P12 | ASC_KEY_P8) ;;
      *) [ -z "$value" ] || echo "::add-mask::$value" ;;
    esac
    printf '%s=%s\n' "$name" "$value" >> "$GITHUB_ENV"
  else
    printf 'export %s=%q\n' "$name" "$value"
  fi
done
