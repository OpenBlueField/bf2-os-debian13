#!/bin/sh
# Put the bf2-storage daemon where an RDMA=1 build expects it.
#
# bf2-storage (NVMe storage emulation, https://github.com/OpenBlueField/bf2-storage)
# lives in its own repository and is a single static aarch64 binary, so the
# image takes it the way it takes the bf2-tool packer: as a finished binary,
# never built here. Two sources:
#
#   BF2_STORAGE_VERSION=0.1.0 scripts/fetch-bf2-storage.sh [dest-dir]
#       the pinned release, verified against that release's SHA256SUMS
#   BF2_STORAGE_BIN=/path/to/bf2-storage scripts/fetch-bf2-storage.sh [dest-dir]
#       a local build (`make build` in bf2-storage), for development
#
# Either way the result must be a static aarch64 executable: the DPU has no
# rdma-core and no dynamic loader for it to find, and an x86 binary would only
# fail on the card, as "Exec format error" in the journal.
set -eu

cd "$(dirname "$0")/.."

DEST="${1:-out/bf2-storage}"
VERSION="${BF2_STORAGE_VERSION:-}"
LOCAL="${BF2_STORAGE_BIN:-}"
ASSET="bf2-storage-linux-arm64"
BIN="${DEST}/bf2-storage"
# What was installed and from where; the fast path re-checks the bytes.
STAMP="${DEST}/.bf2-storage.sha256"
SOURCE="${DEST}/bf2-storage.source"

die() { echo "fetch-bf2-storage: $*" >&2; exit 1; }

# A static aarch64 ELF executable: class 64-bit, little endian, e_type EXEC or
# DYN (static-pie), e_machine 183 (AArch64), and no PT_INTERP program header.
check_binary() {
    f="$1"
    [ -s "$f" ] || die "$f is missing or empty"
    magic=$(od -An -tx1 -N4 "$f" | tr -d ' \n')
    [ "$magic" = 7f454c46 ] || die "$f is not an ELF file"
    hdr=$(od -An -tu1 -j4 -N2 "$f" | tr -s ' ')
    [ "$hdr" = " 2 1" ] || die "$f is not a 64-bit little-endian ELF"
    machine=$(od -An -tu2 -j18 -N2 "$f" | tr -d ' ')
    [ "$machine" = 183 ] || die "$f is not an aarch64 binary (e_machine $machine) -- build it with TARGET=aarch64-unknown-linux-gnu"
    phoff=$(od -An -tu8 -j32 -N8 "$f" | tr -d ' ')
    phentsize=$(od -An -tu2 -j54 -N2 "$f" | tr -d ' ')
    phnum=$(od -An -tu2 -j56 -N2 "$f" | tr -d ' ')
    i=0
    while [ "$i" -lt "$phnum" ]; do
        ptype=$(od -An -tu4 -j $((phoff + i * phentsize)) -N4 "$f" | tr -d ' ')
        [ "$ptype" != 3 ] || die "$f is dynamically linked (has PT_INTERP); bf2-storage must be static"
        i=$((i + 1))
    done
}

if [ -n "$LOCAL" ] && [ -n "$VERSION" ]; then
    die "set BF2_STORAGE_BIN or BF2_STORAGE_VERSION, not both"
fi
if [ -z "$LOCAL" ] && [ -z "$VERSION" ]; then
    die "RDMA=1 installs bf2-storage, so the build needs to know which one:
    make ... RDMA=1 BF2_STORAGE_VERSION=x.y.z    a release
    make ... RDMA=1 BF2_STORAGE_BIN=/path/to/bf2-storage    a local static aarch64 build"
fi

mkdir -p "$DEST"

if [ -n "$LOCAL" ]; then
    check_binary "$LOCAL"
    # Copy only when the bytes changed, so an unchanged binary keeps the build
    # cache warm (BuildKit keys the COPY on content, but not touching the file
    # also keeps the output quiet).
    if [ -f "$STAMP" ] && [ -x "$BIN" ] && cmp -s "$LOCAL" "$BIN"; then
        exit 0
    fi
    install -m 0755 "$LOCAL" "$BIN"
    sha256sum "$BIN" > "$STAMP"
    echo "local build: $(cd "$(dirname "$LOCAL")" && pwd)/$(basename "$LOCAL") sha256 $(cut -c1-16 "$STAMP")" > "$SOURCE"
    echo "==> ${BIN} (local build from ${LOCAL})"
    exit 0
fi

if [ -x "$BIN" ] && [ -f "$STAMP" ] && sha256sum --check --status "$STAMP" 2>/dev/null &&
    grep -qx "release ${VERSION}" "$SOURCE" 2>/dev/null; then
    exit 0
fi

BASE="https://github.com/OpenBlueField/bf2-storage/releases/download/v${VERSION}"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT INT TERM

echo "==> fetching bf2-storage ${VERSION}"
curl -fsSL --retry 5 --retry-all-errors -o "${tmp}/${ASSET}" "${BASE}/${ASSET}" \
    || die "could not download ${BASE}/${ASSET} (no such release? BF2_STORAGE_BIN takes a local build)"
curl -fsSL --retry 5 --retry-all-errors -o "${tmp}/SHA256SUMS" "${BASE}/SHA256SUMS" \
    || die "could not download ${BASE}/SHA256SUMS"
grep -F " ${ASSET}" "${tmp}/SHA256SUMS" > "${tmp}/expected" \
    || die "SHA256SUMS from the ${VERSION} release does not mention ${ASSET}"
( cd "$tmp" && sha256sum --check --status expected ) \
    || die "checksum mismatch for ${ASSET} -- refusing to install it"
check_binary "${tmp}/${ASSET}"

install -m 0755 "${tmp}/${ASSET}" "$BIN"
sha256sum "$BIN" > "$STAMP"
echo "release ${VERSION}" > "$SOURCE"
echo "==> ${BIN} (bf2-storage ${VERSION}, sha256 verified)"
