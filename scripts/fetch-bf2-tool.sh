#!/bin/sh
# Fetch the pinned bf2-tool release binary, verified against that release's
# SHA256SUMS, and install it where the build expects it.
#
# The .bfb container is assembled by `bf2-tool pack`, which lives in its own
# repository. Depending on a released, checksummed binary rather than building
# it here keeps the version boundary explicit, needs no Rust toolchain, and
# means a bf2-tool release that regresses `pack` is caught by this repository's
# CI rather than discovered on a card.
#
#   BF2_TOOL_VERSION=1.0.3 scripts/fetch-bf2-tool.sh [dest-dir]
set -eu

cd "$(dirname "$0")/.."

VERSION="${BF2_TOOL_VERSION:-1.0.3}"
DEST="${1:-out/bin}"
ASSET="bf2-tool-linux-amd64"
BASE="https://github.com/OpenBlueField/bf2-tool/releases/download/v${VERSION}"
BIN="${DEST}/bf2-tool"
# Records the checksum we verified at download time, so the fast path below can
# re-check the bytes rather than trusting the file to still be what we fetched.
STAMP="${DEST}/.bf2-tool-${VERSION}.sha256"

die() { echo "fetch-bf2-tool: $*" >&2; exit 1; }

# Already have the right binary? Say nothing and exit -- this runs from `make`.
#
# Verify the CHECKSUM, not just `--version`. A binary corrupted in place still
# prints its version quite happily (measured: flipping a byte at offset 1000
# leaves `--version` intact), so a version check alone would hand a damaged
# packer to the build. Hashing 1.3 MB costs a few milliseconds.
if [ -x "$BIN" ] && [ -f "$STAMP" ] && sha256sum --check --status "$STAMP" 2>/dev/null; then
    exit 0
fi

mkdir -p "$DEST"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT INT TERM

echo "==> fetching bf2-tool ${VERSION}"
curl -fsSL --retry 5 --retry-all-errors -o "${tmp}/${ASSET}" "${BASE}/${ASSET}" \
    || die "could not download ${BASE}/${ASSET}"
curl -fsSL --retry 5 --retry-all-errors -o "${tmp}/SHA256SUMS" "${BASE}/SHA256SUMS" \
    || die "could not download ${BASE}/SHA256SUMS"

# Verify against the release's own manifest, and check the manifest actually
# covers this asset -- an empty grep would otherwise make sha256sum a no-op that
# exits 0 and verifies nothing.
grep -F " ${ASSET}" "${tmp}/SHA256SUMS" > "${tmp}/expected" \
    || die "SHA256SUMS from the ${VERSION} release does not mention ${ASSET}"
( cd "$tmp" && sha256sum --check --status expected ) \
    || die "checksum mismatch for ${ASSET} -- refusing to install it"

install -D -m 0755 "${tmp}/${ASSET}" "$BIN"

# The binary reports its own version; if that disagrees with the tag we asked
# for, the release is mislabelled and every artefact built with it would record
# the wrong provenance.
got=$("$BIN" --version 2>/dev/null) || die "${BIN} does not run"
[ "$got" = "bf2-tool ${VERSION}" ] \
    || die "asked for ${VERSION} but the binary reports '${got}'"

sha256sum "$BIN" > "$STAMP"

echo "==> ${BIN} (bf2-tool ${VERSION}, sha256 verified)"
