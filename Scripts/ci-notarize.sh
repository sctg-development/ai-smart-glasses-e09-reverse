#!/usr/bin/env bash
# Submits a zip to Apple's notary service, waits for the verdict and optionally staples the ticket.
#
# Usage:   Scripts/ci-notarize.sh <archive.zip> [<app-bundle-to-staple>]
# Inputs (environment variables, normally GitHub Actions secrets — never echoed by this script):
#   APPLE_API_KEY_P8     contents of the App Store Connect API key (AuthKey_XXXX.p8, PEM text;
#                        the same text base64-encoded is accepted too)
#   APPLE_API_KEY_ID     the key ID (10 characters, also in the .p8 file name)
#   APPLE_API_ISSUER_ID  the issuer ID (a UUID, shown above the key list in App Store Connect)
# Optional:
#   NOTARIZE_REQUIRED=1  fail the step when notarization cannot be completed. The default (0) turns
#                        every problem into a warning and exits 0, so that releases keep shipping
#                        (signed but not notarized) while the setup is being validated.
#   NOTARIZE_TIMEOUT     how long to wait for Apple, default 30m.
#
# What is notarized: the zip must contain executables that are Developer ID signed with the
# hardened runtime and a secure timestamp (Scripts/ci-codesign.sh does that). A bare executable
# cannot be stapled (only bundles, disk images and packages can); Gatekeeper then checks the ticket
# online. Pass the .app as the second argument to staple it, and re-zip it afterwards.
#
# Exit codes: 0 = notarized (and stapled if asked) OR skipped/failed in non-required mode; 1 = failed
# in required mode or misuse.
set -euo pipefail

ARCHIVE="${1:?usage: ci-notarize.sh <archive.zip> [<app-to-staple>]}"
STAPLE_TARGET="${2:-}"
REQUIRED="${NOTARIZE_REQUIRED:-0}"
TIMEOUT="${NOTARIZE_TIMEOUT:-30m}"

# Reports a problem: an error in required mode, otherwise a warning and a clean exit.
problem() {
  if [[ "$REQUIRED" == "1" ]]; then
    echo "::error::$1" >&2
    exit 1
  fi
  echo "::warning::$1 — notarization is not required, continuing with a signed but NOT notarized artifact."
  exit 0
}

[[ -f "$ARCHIVE" ]] || { echo "::error::file not found: $ARCHIVE" >&2; exit 1; }

set_count=0
for name in APPLE_API_KEY_P8 APPLE_API_KEY_ID APPLE_API_ISSUER_ID; do
  [[ -n "${!name:-}" ]] && set_count=$((set_count + 1))
done
if (( set_count == 0 )); then
  echo "::warning::No Apple notarization secrets available — skipping notarization of $ARCHIVE."
  exit 0
elif (( set_count < 3 )); then
  problem "Incomplete notarization configuration: APPLE_API_KEY_P8, APPLE_API_KEY_ID and APPLE_API_ISSUER_ID must all be set"
fi

WORK="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/notarize.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT          # the private key never outlives the step
KEY_FILE="$WORK/AuthKey.p8"

# The key must be PEM text. Accept CRLF line endings and a base64-encoded PEM.
printf '%s' "$APPLE_API_KEY_P8" | tr -d '\r' > "$KEY_FILE"
if ! grep -q "BEGIN PRIVATE KEY" "$KEY_FILE"; then
  if printf '%s' "$APPLE_API_KEY_P8" | tr -d ' \t\r\n' | base64 --decode > "$WORK/decoded.p8" 2>/dev/null \
     && grep -q "BEGIN PRIVATE KEY" "$WORK/decoded.p8"; then
    mv "$WORK/decoded.p8" "$KEY_FILE"
  else
    problem "APPLE_API_KEY_P8 is not a PEM private key (it should start with '-----BEGIN PRIVATE KEY-----')"
  fi
fi
chmod 600 "$KEY_FILE"

AUTH=(--key "$KEY_FILE" --key-id "$APPLE_API_KEY_ID" --issuer "$APPLE_API_ISSUER_ID")

echo "Submitting $ARCHIVE to the Apple notary service (waiting up to $TIMEOUT)..."
RESULT="$WORK/result.json"
# --wait blocks until Apple answers. A non-zero exit here (network, auth, timeout) is handled below
# from the JSON when there is one, otherwise from the raw output.
if ! xcrun notarytool submit "$ARCHIVE" "${AUTH[@]}" --wait --timeout "$TIMEOUT" \
      --output-format json > "$RESULT" 2> "$WORK/stderr.txt"; then
  echo "notarytool exited with an error; stderr (no secret in it):" >&2
  sed -E 's/(key-id|issuer)[^ ]*/\1 <redacted>/' "$WORK/stderr.txt" | tail -5 >&2 || true
fi

# plutil prints its parse errors on stdout, so accept only values that look like what we expect
# (an empty or non-JSON result must read as "no status", not as an error message).
status="$(plutil -extract status raw -o - "$RESULT" 2>/dev/null || true)"
[[ "$status" =~ ^[A-Za-z]+$ ]] || status=""
submission_id="$(plutil -extract id raw -o - "$RESULT" 2>/dev/null || true)"
[[ "$submission_id" =~ ^[0-9A-Fa-f-]+$ ]] || submission_id=""
echo "submission id: ${submission_id:-<none>}  status: ${status:-<none>}"

if [[ "$status" != "Accepted" ]]; then
  if [[ -n "$submission_id" ]]; then
    # The log lists every rejected file and why (unsigned binary, missing timestamp, ...).
    xcrun notarytool log "$submission_id" "${AUTH[@]}" "$WORK/log.json" >/dev/null 2>&1 || true
    if [[ -s "$WORK/log.json" ]]; then
      echo "Notary log issues:" >&2
      plutil -extract issues json -o - "$WORK/log.json" 2>/dev/null | head -c 3000 >&2 || true
      echo >&2
    fi
  fi
  problem "Apple did not accept the submission (status: ${status:-none})"
fi

if [[ -n "$STAPLE_TARGET" ]]; then
  echo "Stapling the ticket to $STAPLE_TARGET"
  # The ticket can take a few seconds to become available after "Accepted": retry briefly.
  stapled=0
  for attempt in 1 2 3 4 5; do
    if xcrun stapler staple "$STAPLE_TARGET" >/dev/null 2>&1; then stapled=1; break; fi
    sleep $((attempt * 5))
  done
  (( stapled == 1 )) || problem "notarization was accepted but stapling $STAPLE_TARGET failed"
  xcrun stapler validate "$STAPLE_TARGET"
fi
echo "Notarization OK for $ARCHIVE"
