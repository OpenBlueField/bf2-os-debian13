#!/bin/sh
# Print the content-addressed tag for the prebuilt kernel image.
#
#   6.12.101-bf2-9f3c2a1e4b7d0561
#   \________/ \______________/
#    release     hash of every input that can change the kernel binary
#
# If that tag exists in the registry, the kernel it names was built from exactly
# this tree and can be pulled instead of compiled. That is the whole point: a
# contributor who does not touch kernel inputs never waits ten minutes for a
# compile, and neither does CI.
#
# This runs on EVERY `make` invocation (it is a $(shell ...) in the Makefile),
# so it must stay fast -- pure file hashing, tens of milliseconds. In particular
# it must NOT run `make config`: resolving the kernel config is the semantically
# truest input, but it costs 19 s. The resolved config is checked instead by
# image/tests/check-kernel-image, which compares what we pulled against what
# this tree actually describes. Fast tags, verified correctness.
set -eu

cd "$(dirname "$0")/.."

# Bump on ANY change to WHAT is hashed or HOW -- adding an input, changing the
# digest algorithm, reordering. Without it, old tags silently change meaning and
# a stale kernel gets reused for a tree it was not built from.
SCHEMA=1

: "${MLX5:=1}"
: "${RDMA:=0}"

# `-` not `:-` : an UNSET variable falls back to the Makefile default, but one
# that is explicitly empty stays empty. That distinction is the whole point --
# `make kernel KERNEL_SOURCE_VERSION=` is the documented escape hatch for when
# Debian rolls the pinned point release out of trixie/main, and it must reach
# the refusal below rather than silently getting the default's tag.
KERNEL_SOURCE_VERSION="${KERNEL_SOURCE_VERSION-$(sed -n 's/^KERNEL_SOURCE_VERSION *?*= *//p' Makefile | head -1)}"

# The Dockerfile deliberately supports an empty KERNEL_SOURCE_VERSION ("take
# whatever the archive currently offers"), because Debian rolls point releases
# out of trixie/main. That is useful and unpinnable -- the resulting kernel is
# not a function of this tree, so any tag we printed would be a lie. Exit 3 and
# let scripts/image-source.sh fall back to building from source.
if [ -z "$KERNEL_SOURCE_VERSION" ]; then
    echo "kernel-tag: KERNEL_SOURCE_VERSION is empty (floating kernel source):" \
         "no content-addressed tag is possible" >&2
    exit 3
fi

# 6.12.101-1 + CONFIG_LOCALVERSION="-bf2" -> 6.12.101-bf2, matching what
# `make kernelrelease` produces inside the build (LOCALVERSION_AUTO is off).
localversion=$(sed -n 's/^CONFIG_LOCALVERSION="\(.*\)"$/\1/p' image/kernel/base.config)
release="${KERNEL_SOURCE_VERSION%%-*}${localversion}"

# Everything that can change the resulting kernel or its out-of-tree modules.
# Note KERNEL_SOURCE_VERSION is hashed separately from `release`: 6.12.101-1 and
# 6.12.101-2 both yield release 6.12.101-bf2 but are different source trees.
hash=$(
    {
        echo "schema=${SCHEMA}"
        echo "mlx5=${MLX5}"
        echo "rdma=${RDMA}"
        echo "kernel_source_version=${KERNEL_SOURCE_VERSION}"

        # The base image is pinned by digest, so a rebuilt debian:13 -- a new
        # gcc -- produces a different tag rather than silently a different
        # kernel under the old one.
        sed -n 's/^ARG KERNEL_BASE_IMAGE=//p' image/Dockerfile

        # Config fragments, both symbol gates, the build scripts, and every
        # out-of-tree module manifest and patch.
        find image/kernel image/scripts/build-kernel image/scripts/build-deps deps \
            -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum

        # Only the kernel stages of the Dockerfile, delimited by markers, so a
        # rootfs-only edit does not invalidate the kernel. The lint job asserts
        # both markers exist and that no kernel stage is defined outside them.
        awk '/^# >>> kernel-hash-begin/,/^# >>> kernel-hash-end/' image/Dockerfile
    } | sha256sum | cut -c1-16
)

echo "${release}-${hash}"
