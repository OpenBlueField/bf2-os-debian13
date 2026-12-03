#!/bin/sh
# Decide where the prebuilt kernel comes from, and emit the buildx flags for it.
#
# Flags go to stdout (the Makefile splices them into $(BUILDX)); the reasoning
# goes to stderr so a human can see what happened without it corrupting the
# flags.
#
# The mechanism is a buildx named context that overrides a Dockerfile stage by
# name:
#
#   --build-context kernel-builder=docker-image://ghcr.io/.../bf2-kernel:<tag>
#
# image/Dockerfile needs no conditionals for this -- its three
# `COPY --from=kernel-builder` sites are unchanged, and when the stage is
# overridden BuildKit prunes the original entirely, so the 130 MB kernel source
# is never even fetched. (Verified: with the override in place, a kernel stage
# rigged to `exit 1` never runs and the build succeeds.)
#
#   KERNEL_FROM=auto     pull if the tag exists, else build     (default)
#   KERNEL_FROM=image    pull, and fail if the tag is missing   (CI, after publish)
#   KERNEL_FROM=source   always compile                         (offline, bisecting)
#   KERNEL_FROM=<dir>    take it from a local directory         (pull requests:
#                        `make kernel-tree` in the kernel job, handed over as a
#                        job artefact -- NOT out/kernel/, which lacks modules)
set -eu

cd "$(dirname "$0")/.."

# Registry references must be lowercase, and a GitHub org name need not be:
# this one is "OpenBlueField". A mixed-case ref does not merely fail to pull, it
# fails to *parse* -- and because an existence check treats any error as "not
# published", it would silently report a miss forever and never use a prebuilt.
REGISTRY=$(printf '%s' "${REGISTRY:-ghcr.io/openbluefield}" | tr '[:upper:]' '[:lower:]')
KERNEL_FROM="${KERNEL_FROM:-auto}"

say() { echo "$*" >&2; }

# exit 3 means "floating KERNEL_SOURCE_VERSION, no honest tag exists"
if tag=$(./scripts/kernel-tag.sh 2>/dev/null); then
    ref="${KERNEL_IMAGE:-${REGISTRY}/bf2-kernel:${tag}}"
else
    tag=""
    ref=""
fi

emit_dir() {
    [ -d "$1" ] || { say "==> kernel: ERROR: $1 is not a directory"; exit 1; }
    # It stands in for the whole kernel-builder stage, whose consumers COPY
    # /kernel-out/ and /kernel-build.txt. Checked here, because BuildKit's own
    # complaint ("failed to calculate checksum of ref ...") does not say why.
    if [ ! -d "$1/kernel-out/boot" ] || [ ! -d "$1/kernel-out/lib/modules" ] || [ ! -f "$1/kernel-build.txt" ]; then
        say "==> kernel: ERROR: $1 is not a kernel tree (no kernel-out/boot, kernel-out/lib/modules"
        say "    or kernel-build.txt) -- make one with \`make kernel-tree\`, not \`make kernel\`"
        exit 1
    fi
    say "==> kernel: using the prebuilt tree in $1"
    echo "--build-context kernel-builder=$1"
}

# A registry cannot always tell you the difference between "not published" and
# "not visible to you", and GHCR deliberately does not: a private package and a
# non-existent one both come back 403, because answering otherwise would leak
# which packages exist. So this cannot decide, and must not pretend to.
#
# What it can do is refuse to be silent. Treating an auth failure as a cache
# miss is correct -- we build from source, which always works -- but doing it
# quietly is how a caching layer degrades into "it never seems to help". GHCR
# packages are private until someone makes them public, so this is the likely
# reading of a 403 on a tag we just computed.
exists() {
    err=$(docker buildx imagetools inspect "$1" 2>&1) && return 0
    case "$err" in
        *401*|*403*|*[Uu]nauthorized*|*denied*|*"fetch anonymous token"*)
            say "    note: the registry refused access to ${1##*/} rather than"
            say "    reporting it absent. If that image does exist, this build is about"
            say "    to redo work for nothing -- make the package public, or log in with"
            say "    'docker login ghcr.io' first."
            ;;
    esac
    return 1
}

case "$KERNEL_FROM" in
    source)
        say "==> kernel: building from source (KERNEL_FROM=source)"
        ;;
    image)
        [ -n "$ref" ] || { say "==> kernel: ERROR: KERNEL_FROM=image but no tag is derivable"; exit 1; }
        exists "$ref" || { say "==> kernel: ERROR: $ref does not exist"; exit 1; }
        say "==> kernel: using prebuilt $ref"
        echo "--build-context kernel-builder=docker-image://${ref}"
        ;;
    auto)
        if [ -z "$ref" ]; then
            say "==> kernel: KERNEL_SOURCE_VERSION is floating, so no prebuilt can be"
            say "    identified -- building from source."
        elif exists "$ref"; then
            say "==> kernel: using prebuilt $ref"
            echo "--build-context kernel-builder=docker-image://${ref}"
        else
            say "==> kernel: no prebuilt for ${tag} -- building it (about 10 minutes)."
            say "    'make kernel-status' shows which input changed."
        fi
        ;;
    /*|./*)
        emit_dir "$KERNEL_FROM"
        ;;
    *)
        say "==> kernel: ERROR: KERNEL_FROM='${KERNEL_FROM}' is not auto|image|source|<dir>"
        exit 1
        ;;
esac

# --- the rootfs base -------------------------------------------------------
#
# Same idea, one difference: the kernel's consumers only COPY --from it, so a
# local directory can stand in (which is how a fork PR passes one). rootfs-base
# is used as a FROM base and has chroot run inside it, so it must be a real
# image -- there is no directory option here.
ROOTFS_FROM="${ROOTFS_FROM:-auto}"
rtag=$(./scripts/rootfs-tag.sh)
rref="${ROOTFS_IMAGE:-${REGISTRY}/bf2-rootfs-base:${rtag}}"

case "$ROOTFS_FROM" in
    source)
        say "==> rootfs: bootstrapping from scratch (ROOTFS_FROM=source)"
        ;;
    image)
        exists "$rref" || { say "==> rootfs: ERROR: $rref does not exist"; exit 1; }
        say "==> rootfs: using prebuilt $rref"
        echo "--build-context rootfs-base=docker-image://${rref}"
        ;;
    auto)
        if exists "$rref"; then
            say "==> rootfs: using prebuilt $rref"
            echo "--build-context rootfs-base=docker-image://${rref}"
        else
            say "==> rootfs: no prebuilt for ${rtag} -- bootstrapping it under"
            say "    emulation (about 10 minutes). This is the debootstrap and"
            say "    apt install; it changes only with packages.txt or the epoch."
        fi
        ;;
    *)
        say "==> rootfs: ERROR: ROOTFS_FROM='${ROOTFS_FROM}' is not auto|image|source"
        exit 1
        ;;
esac
