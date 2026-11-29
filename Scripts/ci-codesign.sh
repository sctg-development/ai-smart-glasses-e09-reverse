#!/usr/bin/env bash
# Signs a macOS executable in CI with a Developer ID certificate imported into a throw-away keychain.
#
# Usage:   Scripts/ci-codesign.sh <path-to-executable>
# Inputs (environment variables, normally GitHub Actions secrets — never echoed by this script):
#   MACOS_CODESIGN_IDENTITY  certificate common name, e.g. "Developer ID Application: Name (TEAMID)"
#   MACOS_P12_BASE64         the .p12 export of certificate + private key, base64-encoded
#   MACOS_P12_PASSWORD       the .p12 password
# Optional:
#   CODESIGN_TIMESTAMP_ARGS  defaults to "--timestamp" (Apple's secure timestamp service, required
#                            for notarization); tests may set it to "--timestamp=none" when offline.
#
# Behaviour:
#   - none of the three variables set  -> prints a warning and exits 0 (forks and pull requests
#     have no access to secrets; the binary is then simply left unsigned);
#   - only some of them set            -> exits 1 (a half-configured signing setup is a mistake that
#     should fail the release rather than silently publish an unsigned binary);
#   - all set                          -> signs with the hardened runtime and verifies the result.
#
# Why a temporary keychain: the runner's login keychain is interactive and may prompt for a
# password; a fresh keychain with a random password is unlocked non-interactively and deleted on
# exit (also on failure), so the private key never outlives the job.
set -euo pipefail

BINARY="${1:?usage: ci-codesign.sh <executable>}"
[[ -f "$BINARY" ]] || { echo "::error::file not found: $BINARY" >&2; exit 1; }

set_count=0
for name in MACOS_CODESIGN_IDENTITY MACOS_P12_BASE64 MACOS_P12_PASSWORD; do
  [[ -n "${!name:-}" ]] && set_count=$((set_count + 1))
done
if (( set_count == 0 )); then
  echo "::warning::No macOS signing secrets available — leaving $BINARY unsigned."
  exit 0
elif (( set_count < 3 )); then
  echo "::error::Incomplete signing configuration: MACOS_CODESIGN_IDENTITY, MACOS_P12_BASE64 and MACOS_P12_PASSWORD must all be set." >&2
  exit 1
fi

WORK="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/codesign.XXXXXX")"
KEYCHAIN="$WORK/signing.keychain-db"
KEYCHAIN_PASSWORD="$(uuidgen)"
ORIGINAL_KEYCHAINS="$(security list-keychains -d user | tr -d '"' | tr -s ' \n' ' ')"

cleanup() {
  # Restore the previous keychain search list, then drop the temporary keychain and the key file.
  # shellcheck disable=SC2086  # the list is intentionally word-split into separate arguments
  security list-keychains -d user -s $ORIGINAL_KEYCHAINS >/dev/null 2>&1 || true
  security delete-keychain "$KEYCHAIN" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
security set-keychain-settings -lut 3600 "$KEYCHAIN"          # stay unlocked for 1 hour at most
security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"

# Decode the certificate. printf avoids echo's escape handling and keeps the secret out of argv;
# whitespace is stripped first because a secret pasted from a wrapped (76-column) base64 dump, or
# saved with CRLF line endings, is still the same certificate.
printf '%s' "$MACOS_P12_BASE64" | tr -d ' \t\r\n' > "$WORK/p12.b64"
# Observed in the field: the secret held the SAME base64 value twice, back to back (two '=' padding
# characters, the first exactly at the half). Keep one copy and warn; the secret should be re-saved.
b64="$(cat "$WORK/p12.b64")"
half=$(( ${#b64} / 2 ))
if (( ${#b64} % 2 == 0 && half > 0 )) && [[ "${b64:0:half}" == "${b64:half}" ]]; then
  echo "::warning::MACOS_P12_BASE64 contains the same value twice; using one copy. Re-save the secret with a single copy."
  printf '%s' "${b64:0:half}" > "$WORK/p12.b64"
fi
if ! base64 --decode < "$WORK/p12.b64" > "$WORK/cert.p12" 2>/dev/null || [[ ! -s "$WORK/cert.p12" ]]; then
  # Report only non-sensitive facts about the secret so that a wrong value can be diagnosed from the
  # job log: a valid .p12 in base64 starts with "MII" (ASN.1 SEQUENCE); "TUlJ" means it was
  # base64-encoded twice; characters such as "-" or "_" mean the URL-safe alphabet.
  length="$(wc -c < "$WORK/p12.b64" | tr -d ' ')"
  invalid="$(tr -d 'A-Za-z0-9+/=' < "$WORK/p12.b64" | wc -c | tr -d ' ')"
  head3="$(head -c 3 "$WORK/p12.b64")"
  hint="unknown"
  [[ "$head3" == "MII" ]] && hint="starts with MII (looks like a .p12)"
  [[ "$head3" == "TUl" ]] && hint="starts with TUl (looks base64-encoded twice)"
  # "=" is only legal as the last 1-2 characters. One in the middle means several base64 blobs were
  # concatenated (e.g. two certificates saved into the same secret).
  equals="$(tr -cd '=' < "$WORK/p12.b64" | wc -c | tr -d ' ')"
  first_equals="$(tr -d '\n' < "$WORK/p12.b64" | awk '{ print index($0, "=") }')"
  echo "::error::MACOS_P12_BASE64 is not valid base64: length $length (mod 4 = $((length % 4))), $invalid character(s) outside the base64 alphabet, $equals '=' character(s) (first at position $first_equals of $length), $hint." >&2
  exit 1
fi
# A .p12 is binary (DER); if the decoded bytes still read "MII" in ASCII, the secret was
# base64-encoded twice (e.g. `base64 cert.p12 | base64`): decode one more time.
if [[ "$(head -c 3 "$WORK/cert.p12")" == "MII" ]]; then
  echo "::warning::MACOS_P12_BASE64 was base64-encoded twice; decoding it once more. Re-save the secret with a single encoding."
  tr -d ' \t\r\n' < "$WORK/cert.p12" | base64 --decode > "$WORK/cert2.p12"
  mv "$WORK/cert2.p12" "$WORK/cert.p12"
fi
if ! security import "$WORK/cert.p12" -k "$KEYCHAIN" -P "$MACOS_P12_PASSWORD" \
  -T /usr/bin/codesign -T /usr/bin/security >/dev/null; then
  # Report only structural facts, never content: the size, the first four bytes (a PKCS#12 starts
  # with the DER header 30 82 xx xx), whether the DER length matches the file, and the top-level
  # ASN.1 lines (version and object identifiers, no key material).
  size="$(wc -c < "$WORK/cert.p12" | tr -d ' ')"
  head4="$(head -c 4 "$WORK/cert.p12" | xxd -p)"
  echo "::error::Could not import the certificate: decoded $size bytes, first bytes $head4 (a .p12 starts with 3082), ASN.1 top level:" >&2
  openssl asn1parse -inform DER -in "$WORK/cert.p12" 2>&1 | head -4 | cut -c1-100 >&2 || true
  exit 1
fi

# Allow codesign to use the private key without a GUI prompt (otherwise the job hangs).
security set-key-partition-list -S apple-tool:,apple: -s -k "$KEYCHAIN_PASSWORD" "$KEYCHAIN" >/dev/null

# Make the temporary keychain visible to codesign, ahead of the existing ones.
# shellcheck disable=SC2086
security list-keychains -d user -s "$KEYCHAIN" $ORIGINAL_KEYCHAINS >/dev/null

echo "Signing $BINARY"
# --options runtime: hardened runtime, required for notarization and harmless for this tool.
# shellcheck disable=SC2086  # CODESIGN_TIMESTAMP_ARGS is intentionally word-split
codesign --force --options runtime ${CODESIGN_TIMESTAMP_ARGS:---timestamp} \
  --keychain "$KEYCHAIN" --sign "$MACOS_CODESIGN_IDENTITY" "$BINARY"

# Fail the job if the signature is not valid, then show who signed (no secret in this output).
codesign --verify --strict --verbose=2 "$BINARY"
codesign -dv --verbose=2 "$BINARY" 2>&1 | grep -E "^(Identifier|Format|Authority|TeamIdentifier|Timestamp|flags)" || true
