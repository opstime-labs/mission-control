#!/usr/bin/env bash
# Verify a release evidence bundle (MCO-65), the way an auditor would:
#   1. the zip's checksum manifest is signed by the pinned release-blob key, names this zip,
#      and matches the zip's SHA-256 (verify-release.sh: same SHA256SUMS pattern as the raw release)
#   2. every file inside matches evidence/SHA256SUMS, and nothing is in the zip that the list omits
# Usage: verify-evidence-bundle.sh <bundle.zip> <bundle.zip.sha256> <bundle.zip.sha256.sig> <public-key.pem>
#        verify-evidence-bundle.sh --unsigned <bundle.zip> <bundle.zip.sha256>   (checksums only:
#        integrity, NOT origin; for runs that do not sign, e.g. Jenkins)
# Exit:  0 = verified, non-zero = do not trust this bundle
set -euo pipefail
DIR="$(cd "$(dirname "$0")/.." && pwd)"
UNSIGNED=no
[ "${1:-}" = "--unsigned" ] && { UNSIGNED=yes; shift; }
ZIP="${1:?usage: verify-evidence-bundle.sh [--unsigned] <zip> <zip.sha256> [<zip.sha256.sig> <pubkey>]}"
MANIFEST="${2:?missing manifest}"
[ -s "$ZIP" ] || { echo "VERIFY FAILED: missing or empty: $ZIP" >&2; exit 2; }

if [ "$UNSIGNED" = yes ]; then
  read -r WANT NAME < "$MANIFEST"
  [ "${NAME#\*}" = "$(basename "$ZIP")" ] || { echo "VERIFY FAILED: manifest is for '${NAME#\*}'" >&2; exit 1; }
  [ "$(sha256sum "$ZIP" | cut -d' ' -f1)" = "$WANT" ] || { echo "VERIFY FAILED: zip hash does not match its manifest" >&2; exit 1; }
  echo "CHECKSUM OK (UNSIGNED: integrity only, origin not proven): $(basename "$ZIP")"
else
  "$DIR/verify/verify-release.sh" "$ZIP" "$MANIFEST" "${3:?missing signature}" "${4:?missing public key}"
fi

# Inner check: extract to a temp dir (refusing any path that escapes it) and run sha256sum -c.
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT INT TERM
python3 -I - "$ZIP" "$WORK" <<'PY'
import os, sys, zipfile
zpath, out = sys.argv[1], os.path.realpath(sys.argv[2])
with zipfile.ZipFile(zpath) as z:
    names = z.namelist()
    for n in names:
        dest = os.path.realpath(os.path.join(out, n))
        if not n.startswith("evidence/") or not dest.startswith(out + os.sep):
            sys.exit(f"VERIFY FAILED: unexpected path in bundle: {n!r}")
    z.extractall(out)
PY
[ -s "$WORK/evidence/SHA256SUMS" ] || { echo "VERIFY FAILED: bundle has no evidence/SHA256SUMS" >&2; exit 1; }
( cd "$WORK/evidence" && sha256sum --quiet -c SHA256SUMS ) \
  || { echo "VERIFY FAILED: a file in the bundle does not match SHA256SUMS" >&2; exit 1; }
LISTED="$(cut -d' ' -f3- "$WORK/evidence/SHA256SUMS" | LC_ALL=C sort)"
PRESENT="$(cd "$WORK/evidence" && find . -type f ! -name SHA256SUMS -printf '%P\n' | LC_ALL=C sort)"
[ "$LISTED" = "$PRESENT" ] || { echo "VERIFY FAILED: bundle holds files that SHA256SUMS does not list" >&2; exit 1; }
echo "VERIFIED: $(basename "$ZIP"): $(wc -l < "$WORK/evidence/SHA256SUMS") files match SHA256SUMS"
