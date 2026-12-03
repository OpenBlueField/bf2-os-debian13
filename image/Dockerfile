# syntax=docker/dockerfile:1
#
# BlueField-2 Debian 13 image builder.
#
# Platform pinning is the whole performance story. Only the rootfs stages
# genuinely need to execute arm64 binaries (dpkg maintainer scripts,
# mkinitramfs). The kernel cross-compiles natively, and so do payload
# compression and BFB packing -- mlx-mkbfb is a self-contained Python script and
# the NVIDIA .debs only need `dpkg-deb --extract`.

ARG KERNEL_SOURCE_VERSION=6.12.107-1
ARG KERNEL_BUILD_JOBS=0
ARG MLX5=1
ARG RDMA=0

# Pinned by digest, not by tag. The prebuilt-kernel tag is a hash of everything
# that can change the kernel binary, and a rebuilt debian:13 -- a new gcc --
# changes it. With a floating tag the hash would keep claiming a kernel it no
# longer describes. scripts/kernel-tag.sh reads this line.
ARG KERNEL_BASE_IMAGE=debian:13@sha256:f324c7ff54321e8d9c588493a20244965938ce0aa50bbd1022d38010e9ffc4b1

# Same digest, separate knob: the rootfs half is published under its own tag, so
# it has to be able to move independently of the kernel's base.
ARG ROOTFS_BASE_IMAGE=debian:13@sha256:f324c7ff54321e8d9c588493a20244965938ce0aa50bbd1022d38010e9ffc4b1

# >>> kernel-hash-begin -- scripts/kernel-tag.sh hashes everything between the
# markers, so edits to the rootfs half of this file do not invalidate a
# perfectly good prebuilt kernel. Every kernel-* stage must live inside them.
# ===========================================================================
# Kernel -- NATIVE (x86-64), cross-compiled to arm64
# ===========================================================================
# Shared toolchain layer: apt work happens once for both the config-only and
# the full build.
FROM --platform=$BUILDPLATFORM ${KERNEL_BASE_IMAGE} AS kernel-base

ARG KERNEL_SOURCE_VERSION

ENV DEBIAN_FRONTEND=noninteractive \
    KERNEL_SOURCE_VERSION=${KERNEL_SOURCE_VERSION} \
    CCACHE_DIR=/root/.cache/ccache \
    CCACHE_MAXSIZE=1.5G \
    CCACHE_COMPRESS=1

# An empty KERNEL_SOURCE_VERSION takes whatever the archive currently offers.
# Debian rolls point releases out of trixie/main into trixie-security, so a hard
# pin eventually stops resolving; `make kernel KERNEL_SOURCE_VERSION=` recovers
# without editing this file.
RUN apt-get update && \
    if [ -n "${KERNEL_SOURCE_VERSION}" ]; then \
        source_pkg="linux-source-6.12=${KERNEL_SOURCE_VERSION}"; \
    else \
        source_pkg="linux-source-6.12"; \
    fi && \
    apt-get install -y --no-install-recommends \
        bc bison build-essential ca-certificates ccache cpio flex \
        gcc-aarch64-linux-gnu git kmod libelf-dev libssl-dev \
        "$source_pkg" \
        rsync xz-utils && \
    dpkg-query -W -f='${Version}\n' linux-source-6.12 && \
    rm -rf /var/lib/apt/lists/*

COPY kernel/ /config/
COPY scripts/build-kernel /usr/local/sbin/build-kernel
COPY scripts/build-deps /usr/local/sbin/build-deps
RUN chmod 0755 /usr/local/sbin/build-kernel /usr/local/sbin/build-deps

# Configuration only: resolves the fragments, runs both gates and the disable
# audit, then stops. Seconds instead of a full compile, which is what makes
# tuning base.config practical.
FROM kernel-base AS kernel-config-builder
ARG MLX5
ARG RDMA
ENV MLX5=${MLX5} RDMA=${RDMA} CONFIG_ONLY=1
RUN /usr/local/sbin/build-kernel

FROM scratch AS kernel-config-artifact
COPY --from=kernel-config-builder /kernel-out/ /

# Full cross-compile, plus the out-of-tree modules from deps/ -- one step.
#
# /build (the extracted source and the object tree) is a cache mount rather than
# layer content. Nothing downstream reads it: the only consumed outputs are
# /kernel-out (31 MB) and /kernel-build.txt. Left in the layer it costs 2.2-3.4
# GB *per build*, which is how the private tree's build cache reached 72 GB.
# build-kernel rm -rf's both trees on entry, so a stale mount is safe.
#
# The compile and the module build were two RUNs, which worked only because
# /build survived in the layer between them. Layer cache and mount cache are
# evicted independently, so a pruned mount plus a cached compile would leave
# build-deps with no object tree (it fails loudly -- "missing kernel build
# tree" -- but that is a confusing way to learn this). Merging removes the
# coupling, and costs nothing: deps/ is part of the kernel image's content hash,
# so a deps change already implies a new kernel.
#
# `deps` is a named build context because deps/ lives at the repo root, outside
# image/.
FROM kernel-base AS kernel-builder
ARG KERNEL_BUILD_JOBS
ARG MLX5
ARG RDMA
ENV KERNEL_BUILD_JOBS=${KERNEL_BUILD_JOBS} MLX5=${MLX5} RDMA=${RDMA}
COPY --from=deps / /deps/
RUN --mount=type=cache,id=bf2os-linux-6.12-ccache,target=/root/.cache/ccache \
    --mount=type=cache,id=bf2os-linux-6.12-tree,target=/build,sharing=locked \
    /usr/local/sbin/build-kernel && \
    /usr/local/sbin/build-deps

FROM scratch AS kernel-artifact
COPY --from=kernel-builder /kernel-out/boot/ /boot/
COPY --from=kernel-builder /kernel-build.txt /

# The publishable kernel: exactly what downstream stages consume from
# kernel-builder -- /kernel-out (31 MB: Image, modules, config, System.map) and
# /kernel-build.txt -- and nothing else. No toolchain, no source tree.
#
# This is what gets pushed to the registry, and what a --build-context
# substitutes back in for the kernel-builder stage. The paths must match what
# the three COPY --from=kernel-builder sites ask for, which is why this stage
# mirrors them rather than flattening anything.
FROM scratch AS kernel-image
COPY --from=kernel-builder /kernel-out/ /kernel-out/
COPY --from=kernel-builder /kernel-build.txt /kernel-build.txt

# >>> kernel-hash-end
# ===========================================================================
# Root filesystem -- EMULATED (arm64 under QEMU)
#
# This is the only stage that must actually execute arm64 binaries: dpkg
# maintainer scripts and initramfs-tools. Everything else stays native.
# ===========================================================================
# >>> rootfs-hash-begin -- scripts/rootfs-tag.sh hashes everything between the
# markers. Only this half is publishable: it is debootstrap plus an apt install,
# both of which depend on packages.txt and the suite and on nothing else in the
# tree. Everything below the end marker changes on most pull requests and would
# miss more often than it hit.
FROM ${ROOTFS_BASE_IMAGE} AS rootfs-base

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && \
    apt-get install -y --no-install-recommends \
        ca-certificates debootstrap file findutils xz-utils zstd && \
    rm -rf /var/lib/apt/lists/*

COPY rootfs/packages.txt /src/packages.txt
COPY rootfs/bootstrap-rootfs /usr/local/sbin/bootstrap-rootfs

# The expensive step in the whole build after the kernel: debootstrap and ~50
# packages, every one of them under emulation. It changes only when packages.txt
# or bootstrap-rootfs does, which is rarely -- so it is published and pulled
# rather than repeated.
RUN --mount=type=cache,id=bf2os-trixie-arm64-apt,target=/work/rootfs/var/cache/apt/archives,sharing=locked \
    chmod 0755 /usr/local/sbin/bootstrap-rootfs && \
    /usr/local/sbin/bootstrap-rootfs

# >>> rootfs-hash-end
#
# Note this stage is published WHOLE, unlike the kernel. The kernel's consumers
# only COPY --from it, so a scratch image holding 31 MB of output is enough.
# rootfs-builder instead uses this as its base image and runs chroot inside it,
# so it needs the debootstrap tooling and a working userspace, not just the
# filesystem. Bigger, but it is the only form that can be substituted back in.

# Everything from here changes with most edits, so it is never published.
FROM rootfs-base AS rootfs-builder

COPY --from=kernel-builder /kernel-out/ /work/kernel-out/

# The overlay mirrors the target filesystem; configure-rootfs copies it in
# wholesale. console/ and rshim/ are not part of it: 10-term.conf is a template
# expanded per tty, and boot-args-v0 is also packed into the .bfb, so it has to
# stay a single source rather than being duplicated.
COPY overlay/ /src/overlay/
COPY rootfs/console/ /src/console/
COPY rootfs/rshim/ /src/rshim/
COPY rootfs/configure-rootfs /usr/local/sbin/configure-rootfs

# MLX5 reaches the rootfs stage too: with it set, configure-rootfs installs the
# eSwitch topology service. Without it, the mlx5 overlay is not applied and
# the default image is unchanged.
ARG MLX5
ENV MLX5=${MLX5}

# RDMA=1 also installs the storage emulation daemon: the rdma overlay (mlx5_ib
# autoload, bf2-storage.service, a default config) and the bf2-storage binary.
# The binary comes in as a named build context, like the bf2-tool packer --
# fetched or copied by `make bf2-storage`, never built here. The context is
# always passed (buildx insists) and is empty unless RDMA=1.
ARG RDMA
ENV RDMA=${RDMA}
COPY --from=bf2storage / /src/bf2-storage/

# Which terminal the serial consoles should claim to be. systemd's own fallback
# is vt220, which has no colours; see the Consoles block in configure-rootfs.
ARG CONSOLE_TERM=xterm-256color
ENV CONSOLE_TERM=${CONSOLE_TERM}

RUN chmod 0755 /usr/local/sbin/configure-rootfs && \
    /usr/local/sbin/configure-rootfs

# ===========================================================================
# Root password -- EMULATED, and deliberately never cached
#
# The password arrives as a BuildKit secret so it stays out of image metadata
# and the build cache. But BuildKit also excludes secret contents from the
# layer cache KEY, so a changed password does not invalidate a cached layer:
# applying it inside the big rootfs layer above silently reships the previous
# password and produces a byte-identical artifact.
#
# CACHEBUST is a digest of the password, computed by the Makefile. A timestamp
# would also work and is what this used to be, but it re-runs the stage on every
# tick of the clock -- the requirement is only "re-run iff the password changed",
# which is exactly what a digest of it expresses. Two builds with the same
# password now hit the cache, so running `make rootfs` after `make bfb` costs
# seconds instead of repeating the emulated work.
#
# The digest never reaches image metadata (--output type=local produces no
# image), but it does land in `docker buildx history`. It is a salted hash, not
# the password, though a weak password would still be crackable offline from it;
# CI masks the value for that reason.
# ===========================================================================
FROM rootfs-builder AS rootfs-final

ARG CACHEBUST=0
COPY rootfs/set-root-password /usr/local/sbin/set-root-password

RUN --mount=type=secret,id=root_password \
    echo "cachebust ${CACHEBUST}" >/dev/null && \
    chmod 0755 /usr/local/sbin/set-root-password && \
    /usr/local/sbin/set-root-password

# ===========================================================================
# Payload compression -- NATIVE
#
# xz over a ~750 MB tree is CPU-bound and has no reason to be emulated. -T0
# uses every core; -6 is the default preset and within a few percent of -9 for
# a fraction of the time and memory.
# ===========================================================================
FROM --platform=$BUILDPLATFORM debian:13 AS payload-packer

RUN apt-get update && \
    apt-get install -y --no-install-recommends xz-utils && \
    rm -rf /var/lib/apt/lists/*

COPY --from=rootfs-final /work/rootfs/ /work/rootfs/
COPY --from=rootfs-final /work/kernel-release /work/kernel-release

# `tar ... | xz ... > file` would hide a mid-stream tar failure: xz still exits 0
# and the result is a valid .xz containing a truncated archive. That corruption
# would only surface as a failed install on the DPU. Letting tar own the
# compressor via -I means tar's exit status is the RUN's exit status.
RUN mkdir -p /work/payload && \
    echo "==> Compressing the Debian payload natively" && \
    tar -I 'xz -T0 -6' --xattrs --numeric-owner \
        -C /work/rootfs -cf /work/payload/rootfs.tar.xz . && \
    echo "==> Verifying the payload round-trips" && \
    entries=$(tar -tf /work/payload/rootfs.tar.xz | wc -l) && \
    echo "    ${entries} entries, $(stat -c %s /work/payload/rootfs.tar.xz) bytes" && \
    if [ "$entries" -lt 5000 ]; then \
        echo "ERROR: payload has only ${entries} entries; archive looks truncated" >&2; \
        exit 1; \
    fi

# ===========================================================================
# Installer initramfs -- EMULATED (needs the rootfs's own arm64 tooling)
# ===========================================================================
FROM rootfs-final AS installer-builder

COPY --from=payload-packer /work/payload/rootfs.tar.xz /work/payload/rootfs.tar.xz
COPY installer/ /src/
COPY scripts/build-installer /usr/local/sbin/build-installer

RUN chmod 0755 /usr/local/sbin/build-installer /src/initramfs-hook /src/install-rootfs && \
    /usr/local/sbin/build-installer

# ===========================================================================
# BFB packing -- NATIVE
#
# mlx-mkbfb is plain Python and the NVIDIA .debs only need extraction, so this
# never has to run under emulation.
# ===========================================================================
FROM --platform=$BUILDPLATFORM debian:13 AS bfb-packer

ARG DOCA_REPO_VERSION=3.4.0
ARG BSP_VERSION=4.15.0-13977
ARG BOOTIMAGES_URL=
ARG MLX5=1
ARG RDMA=0
ARG IMAGE_NAME=bf2-debian13

ENV DEBIAN_FRONTEND=noninteractive \
    BSP_VERSION=${BSP_VERSION} \
    MLX5=${MLX5} \
    RDMA=${RDMA} \
    IMAGE_NAME=${IMAGE_NAME}

RUN apt-get update && \
    apt-get install -y --no-install-recommends ca-certificates curl python3 && \
    rm -rf /var/lib/apt/lists/*

# Signed BlueField boot-chain blobs (default.bfb + boot_update2.cap) and the
# mlx-mkbfb packer. These arm64 .debs are only ever extracted, never installed,
# so a native stage handles them fine. Neither ends up in the installed OS.
RUN set -eu; \
    pkg=/tmp/mlxbf-bootimages-signed.deb; \
    url="${BOOTIMAGES_URL:-https://linux.mellanox.com/public/repo/doca/${DOCA_REPO_VERSION}/ubuntu22.04/dpu-arm64/mlxbf-bootimages-signed_${BSP_VERSION}_arm64.deb}"; \
    curl --fail --location --connect-timeout 30 --http1.1 \
         --retry 8 --retry-all-errors --retry-delay 2 -o "$pkg" "$url"; \
    test "$(dpkg-deb --field "$pkg" Package)" = mlxbf-bootimages-signed; \
    test "$(dpkg-deb --field "$pkg" Version)" = "${BSP_VERSION}"; \
    test "$(dpkg-deb --field "$pkg" Architecture)" = arm64; \
    mkdir -p /work/bsp; \
    dpkg-deb --extract "$pkg" /work/bsp; \
    test -s /work/bsp/lib/firmware/mellanox/boot/default.bfb; \
    test -s /work/bsp/lib/firmware/mellanox/boot/capsule/boot_update2.cap; \
    rm -f "$pkg"

# The BFB packer is bf2-tool, fetched as a pinned release and passed in as a
# named build context. mlxbf-scripts is no longer downloaded: bf2-tool pack is
# byte-compatible with mlx-mkbfb (a vendor BFB repacked with bf2-tool reproduces it
# exactly, and mlx-mkbfb validates and extracts bf2-tool output), so the last
# Mellanox executable is gone from this build.
COPY --from=bf2bin bf2-tool /usr/local/bin/bf2-tool
RUN chmod 0755 /usr/local/bin/bf2-tool && /usr/local/bin/bf2-tool --version

COPY --from=kernel-builder /kernel-out/boot/ /work/kernel-boot/
COPY --from=kernel-builder /kernel-build.txt /work/kernel-build.txt
COPY --from=installer-builder /work/installer-initramfs /work/installer-initramfs
COPY rootfs/rshim/boot-args-v0 /work/rshim-boot-args-v0
COPY rootfs/rshim/boot-args-v2 /work/rshim-boot-args-v2
COPY --from=rootfs-final /work/kernel-release /work/kernel-release
COPY scripts/pack-bfb /usr/local/sbin/pack-bfb

RUN chmod 0755 /usr/local/sbin/pack-bfb && \
    cp "/work/kernel-boot/vmlinuz-$(cat /work/kernel-release)" /work/vmlinuz && \
    /usr/local/sbin/pack-bfb && \
    cp /work/kernel-build.txt /out/kernel-build.txt && \
    cp "/work/kernel-boot/config-$(cat /work/kernel-release)" \
       "/out/kernel-config-$(cat /work/kernel-release)"

# ===========================================================================
# Exports
# ===========================================================================
# The .bfb and its checksum, plus the build report and the resolved kernel
# config for the record.
#
# There is deliberately no netboot export. UEFI network boot used to be kept as
# the way back into a card whose eMMC had no bootable OS -- but that was written
# before the image-order bug was found, when a streamed .bfb could not be relied
# on. `bf2-tool flash` streams over RShim and works precisely in that case, so
# carrying 111 MB of parallel kernel and initramfs per build bought a recovery
# path that is no longer needed.
#
# The vendor's own default.bfb goes out too, as an oracle for the hardware-free
# tests: image/tests/check-bfb-order requires NVIDIA's image sequence to be an
# ordered subsequence of ours, which stays honest by itself if a future BSP
# reorders. 7.1 MB, already downloaded by this stage, and its contents ship
# inside the .bfb regardless.
FROM scratch AS artifact
COPY --from=bfb-packer /out/ /
COPY --from=bfb-packer /work/bsp/lib/firmware/mellanox/boot/default.bfb /bsp/default.bfb

FROM scratch AS rootfs-artifact
COPY --from=payload-packer /work/payload/rootfs.tar.xz /
COPY --from=rootfs-final /work/kernel-release /
