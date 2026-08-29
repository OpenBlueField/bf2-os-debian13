#!/bin/sh
# Print the content-addressed tag for the prebuilt rootfs base.
#
#   trixie-2026-08-4b1d0f22a1c3e5d7
#   \____/ \_____/ \______________/
#    suite  epoch    hash of the inputs
#
# The rootfs base is debootstrap plus ~50 packages, every one of them executed
# under emulation. It is the most expensive step in the build after the kernel,
# and it changes only when packages.txt or bootstrap-rootfs does -- so it is
# built once and pulled thereafter, the same arrangement as the kernel.
#
# The EPOCH is what the kernel's tag does not need. An image cache in front of
# an apt install is a staleness decision: two builds a month apart with the same
# packages.txt would otherwise get the same packages, including the same
# unpatched ones, for as long as the tag survives. Rolling the epoch monthly
# makes that window a choice rather than an accident. Override ROOTFS_EPOCH to
# pin an older base deliberately, or bump it to force a refresh.
set -eu

cd "$(dirname "$0")/.."

SCHEMA=1
: "${SUITE:=trixie}"
: "${ROOTFS_EPOCH:=$(date -u +%Y-%m)}"

hash=$(
    {
        echo "schema=${SCHEMA} suite=${SUITE} epoch=${ROOTFS_EPOCH}"
        sed -n 's/^ARG ROOTFS_BASE_IMAGE=//p' image/Dockerfile
        sha256sum image/rootfs/packages.txt image/rootfs/bootstrap-rootfs
        awk '/^# >>> rootfs-hash-begin/,/^# >>> rootfs-hash-end/' image/Dockerfile
    } | sha256sum | cut -c1-16
)

echo "${SUITE}-${ROOTFS_EPOCH}-${hash}"
