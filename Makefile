# BlueField-2 Debian 13 image builder.
#
# All build work happens inside Docker. Only `flash`, `console`, `ssh` and
# `host-net` touch the host, because they talk to the RShim device.

SHELL := /bin/bash
.DEFAULT_GOAL := help

# --- build inputs ----------------------------------------------------------
KERNEL_SOURCE_VERSION ?= 6.12.107-1
DOCA_REPO_VERSION     ?= 3.4.0
BSP_VERSION           ?= 4.15.0-13977
JOBS                  ?= $(shell nproc)
# mlx5 is ON by default. This card's firmware makes the Arm side the eSwitch
# manager, so a DPU image without mlx5_core also stops the HOST's ConnectX ports
# finishing firmware init -- and the DPU logs nothing about it; the symptom
# appears only in the host's dmesg. A minimal image is a deliberate choice, not
# a safe default.
MLX5                  ?= 1
# RDMA=1 adds the verbs stack (mlx5_ib, uverbs) and the bf2-storage NVMe
# emulation daemon. Off by default: Ethernet does not need it. Requires MLX5=1.
RDMA                  ?= 0
# Where RDMA=1 gets bf2-storage: a pinned release (BF2_STORAGE_VERSION), or a
# local static aarch64 build (BF2_STORAGE_BIN=path) -- see
# scripts/fetch-bf2-storage.sh.
BF2_STORAGE_VERSION   ?=
BF2_STORAGE_BIN       ?=
# The serial consoles cannot negotiate a terminal type, so the DPU has to assume
# one. systemd's fallback is vt220, which has no colours -- hence a monochrome
# htop over `bf2-tool console`. Set `linux` for a conservative 8 colours, or `vt220`
# for stock behaviour.
CONSOLE_TERM          ?= xterm-256color
ROOT_PASSWORD         ?=

# --- paths -----------------------------------------------------------------
OUT        ?= $(CURDIR)/out
CTX        := $(CURDIR)/image
# Its own builder, and its own cache-mount namespace (bf2os-*). Sharing either
# with another BlueField tree on the same machine would let one build evict the
# other's cache.
BUILDER    := bf2-os-builder
IMAGE_NAME := bf2-debian13
BFB        := $(OUT)/$(IMAGE_NAME).bfb

DOCKER := docker
BUILDX  = $(DOCKER) buildx build --builder $(BUILDER) --platform linux/arm64 \
            --build-arg KERNEL_SOURCE_VERSION=$(KERNEL_SOURCE_VERSION) \
            --build-arg KERNEL_BUILD_JOBS=$(JOBS) \
            --build-arg MLX5=$(MLX5) \
            --build-arg RDMA=$(RDMA) \
            --build-arg CONSOLE_TERM=$(CONSOLE_TERM) \
            --build-arg DOCA_REPO_VERSION=$(DOCA_REPO_VERSION) \
            --build-arg BSP_VERSION=$(BSP_VERSION) \
            --build-arg CACHEBUST=$$(printf '%s' "bf2os-v1:$$ROOT_PASSWORD" | sha256sum | cut -c1-16) \
            --build-context bf2bin=$(OUT)/bin \
            --build-context bf2storage=$(OUT)/bf2-storage \
            --build-context deps=$(CURDIR)/deps \
            --progress plain

.PHONY: help builder kernel config rootfs bfb bf2-tool bf2-storage verify report \
        bootstrap check smoke release kernel-tag kernel-image kernel-tree kernel-publish \
        rootfs-tag rootfs-publish test clean clean-cache distclean require-password

help:
	@echo "BlueField-2 Debian 13 image builder"
	@echo
	@echo "Build:"
	@echo "  make config     Resolve the kernel config only (seconds, no compile)"
	@echo "  make kernel     Cross-compile the kernel only, export to out/kernel/"
	@echo "  make rootfs     Build the Debian 13 arm64 rootfs, export to out/rootfs/"
	@echo "  make bfb        Build the flashable image -> $(BFB)"
	@echo "  make verify     Validate artifacts without hardware"
	@echo "  make report     Show the build report (timings, object counts)"
	@echo
	@echo "Packer (downloaded, not built here):"
	@echo "  make bf2-tool   Fetch the pinned bf2-tool release -> $(OUT)/bin/"
	@echo "  make bf2-storage  RDMA=1 only: fetch the storage daemon -> $(OUT)/bf2-storage/"
	@echo
	@echo "Talking to the card is bf2-tool's job, not this repository's:"
	@echo "  bf2-tool flash $(BFB)"
	@echo "  bf2-tool console"
	@echo "  https://github.com/OpenBlueField/bf2-tool"
	@echo
	@echo "Cleanup:"
	@echo "  make clean        Remove rebuildable artifacts (keeps the packer)"
	@echo "  make clean-cache  Empty the buildx cache (the big one -- see docker buildx du)"
	@echo "  make distclean    All of the above, and remove the builder"
	@echo
	@echo "Options:  ROOT_PASSWORD=...  JOBS=$(JOBS)"
	@echo "          MLX5=0  build without the ConnectX datapath -- this also"
	@echo "                  takes the HOST's 25GbE ports down"
	@echo "          RDMA=1  add the RDMA/verbs stack (mlx5_ib, uverbs) and the"
	@echo "                  bf2-storage NVMe emulation daemon; needs MLX5=1 and"
	@echo "                  BF2_STORAGE_VERSION=x.y.z or BF2_STORAGE_BIN=path"

# --- builder ---------------------------------------------------------------
builder:
	@$(DOCKER) buildx inspect $(BUILDER) >/dev/null 2>&1 || \
	    $(DOCKER) buildx create --name $(BUILDER) --driver docker-container >/dev/null
	@if [ ! -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]; then \
	    echo "==> Registering arm64 binfmt support"; \
	    $(DOCKER) run --privileged --rm tonistiigi/binfmt --install arm64 >/dev/null; \
	fi
	@$(DOCKER) buildx inspect $(BUILDER) --bootstrap >/dev/null
	@# buildx validates every --build-context, including ones the chosen target
	@# never reads. bf2bin is only consumed by the bfb-packer stage, but without
	@# the directory `make config` fails on a fresh clone with "failed to get
	@# build context bf2bin". An empty directory satisfies the validation; the
	@# bfb target depends on bf2-tool, which fills it. bf2storage likewise, and
	@# it must be EMPTY unless RDMA=1, so a daemon fetched for an earlier RDMA
	@# build cannot ride along into one without it.
	@mkdir -p $(OUT)/bin $(OUT)/bf2-storage
	@if [ "$(RDMA)" != 1 ]; then rm -f $(OUT)/bf2-storage/*; fi

# --- kernel ----------------------------------------------------------------
kernel: builder
	@mkdir -p $(OUT)/kernel
	$(BUILDX) --target kernel-artifact --output type=local,dest=$(OUT)/kernel $(CTX)
	@echo
	@cat $(OUT)/kernel/kernel-build.txt

# --- kernel configuration only (fast iteration on base.config) -------------
config: builder
	@mkdir -p $(OUT)/config
	$(BUILDX) --target kernel-config-artifact --output type=local,dest=$(OUT)/config $(CTX)
	@echo
	@cat $(OUT)/config/kernel-build.txt
	@if [ -s $(OUT)/config/disable-audit.txt ]; then \
	    echo; echo "Disables overridden by a kconfig select:"; \
	    cat $(OUT)/config/disable-audit.txt; \
	fi

# --- rootfs (diagnostic) ---------------------------------------------------
rootfs: builder bf2-tool $(if $(filter 1,$(RDMA)),bf2-storage) require-password
	@mkdir -p $(OUT)/rootfs
	@export ROOT_PASSWORD='$(ROOT_PASSWORD)'; \
	ctx=$$(scripts/image-source.sh) || exit 1; \
	$(BUILDX) $$ctx --target rootfs-artifact \
	    --secret id=root_password,env=ROOT_PASSWORD \
	    --output type=local,dest=$(OUT)/rootfs $(CTX)
	@ls -lh $(OUT)/rootfs

# --- the image -------------------------------------------------------------
bfb: builder bf2-tool $(if $(filter 1,$(RDMA)),bf2-storage) require-password
	@mkdir -p $(OUT)
	@export ROOT_PASSWORD='$(ROOT_PASSWORD)'; \
	ctx=$$(scripts/image-source.sh) || exit 1; \
	start=$$(date +%s); \
	$(BUILDX) $$ctx --target artifact \
	    --secret id=root_password,env=ROOT_PASSWORD \
	    --build-arg IMAGE_NAME=$(IMAGE_NAME) \
	    --output type=local,dest=$(OUT) $(CTX) && \
	echo "Total wall clock: $$(( $$(date +%s) - start ))s" >> $(OUT)/kernel-build.txt
	@echo
	@ls -lh $(BFB)
	@cat $(OUT)/$(IMAGE_NAME).bfb.sha256

# The password has no default, and must not acquire one: the first attempt at
# this project shipped 'debian' silently, and images built from it are still out
# there. Refuse up front rather than failing later inside the build.
require-password:
	@if [ -z "$(ROOT_PASSWORD)" ]; then \
	    echo "ERROR: ROOT_PASSWORD is not set."; \
	    echo "       There is deliberately no default -- the first attempt shipped"; \
	    echo "       'debian' silently and that image is still reachable over SSH."; \
	    echo; \
	    echo "  make $(MAKECMDGOALS) ROOT_PASSWORD='something-you-chose'"; \
	    exit 1; \
	fi

# --- verification ----------------------------------------------------------
verify:
	@fail=0; \
	echo "==> Artifacts"; \
	for f in $(BFB) $(OUT)/$(IMAGE_NAME).bfb.sha256 $(OUT)/kernel-build.txt; do \
	    if [ -s "$$f" ]; then echo "  ok    $$f"; else echo "  MISSING $$f"; fail=1; fi; \
	done; \
	echo "==> Checksum"; \
	( cd $(OUT) && sha256sum --check --status $(IMAGE_NAME).bfb.sha256 \
	    && echo "  ok    sha256 matches" ) || { echo "  FAILED sha256"; fail=1; }; \
	echo "==> BFB header"; \
	python3 -c "import struct,sys; \
w0,w1,w2=struct.unpack('<QQQ', open(sys.argv[1],'rb').read(24)); \
m=w0 & 0xFFFFFFFF; \
print('  ok    magic 0x%08x' % m) if m==0x13026642 else sys.exit('  FAILED magic 0x%08x' % m)" \
	    $(BFB) || fail=1; \
	echo "==> Kernel configuration"; \
	cfg=$$(ls $(OUT)/kernel-config-* 2>/dev/null | head -1); \
	if [ -n "$$cfg" ]; then \
	    miss=0; \
	    while read -r line; do \
	        grep -Fqx "$$line" "$$cfg" || { echo "  MISSING $$line"; miss=1; }; \
	    done < <(grep -E '^CONFIG_' $(CTX)/kernel/required-symbols.txt); \
	    [ $$miss -eq 0 ] && echo "  ok    all required symbols present"; \
	    [ $$miss -eq 0 ] || fail=1; \
	else echo "  MISSING exported kernel config"; fail=1; fi; \
	echo; \
	[ $$fail -eq 0 ] && echo "verify: PASS" || { echo "verify: FAIL"; exit 1; }

report:
	@cat $(OUT)/kernel-build.txt 2>/dev/null \
	  || cat $(OUT)/kernel/kernel-build.txt 2>/dev/null \
	  || echo "No build report yet; run make kernel or make bfb"

# --- one-time setup --------------------------------------------------------
# Everything a fresh clone needs before it can build: the buildx builder, arm64
# binfmt for the emulated rootfs stages, and the pinned bf2-tool packer.
bootstrap: builder bf2-tool
	@scripts/bootstrap-qemu.sh
	@echo
	@echo "Ready. Next:  make bfb ROOT_PASSWORD='something-you-chose'"

# What CI runs, minus the build itself: hygiene gates plus the kernel config
# gates. Fast enough to run before every push.
check:
	@scripts/lint.sh
	@$(MAKE) --no-print-directory config
	@echo
	@echo "check: OK -- lint and both kernel symbol gates pass"

# --- the prebuilt kernel ---------------------------------------------------
# The kernel is the expensive part of this build (about ten minutes cold), and
# it changes rarely. scripts/kernel-tag.sh names it by a hash of every input
# that can change it, so it is built once and then pulled -- by CI and by
# contributors alike.
KERNEL_TAG    ?= $(shell scripts/kernel-tag.sh)
# Lowercased on use: registry references must be, and a GitHub org name need
# not be (this one is "OpenBlueField"). A mixed-case ref fails to parse.
REGISTRY_RAW  ?= ghcr.io/openbluefield
REGISTRY       = $(shell printf '%s' '$(REGISTRY_RAW)' | tr '[:upper:]' '[:lower:]')
KERNEL_IMAGE  ?= $(REGISTRY)/bf2-kernel:$(KERNEL_TAG)

kernel-tag:
	@echo $(KERNEL_TAG)

# Build the publishable kernel and load it into the local docker daemon, so the
# pull path can be exercised without a registry.
kernel-image: builder
	$(BUILDX) --target kernel-image -t $(KERNEL_IMAGE) --load $(CTX)
	@docker image inspect $(KERNEL_IMAGE) --format '  {{.Id}}  {{.Size}} bytes'

# The same stage as a plain directory, for KERNEL_FROM=<dir>: what a pull
# request's CI hands from the kernel job to the image job, which cannot push.
# Not out/kernel/ -- that is the kernel-artifact export (boot/ only, no modules),
# and a KERNEL_FROM directory has to stand in for all of kernel-builder.
kernel-tree: builder
	@rm -rf $(OUT)/kernel-tree
	$(BUILDX) --target kernel-image --output type=local,dest=$(OUT)/kernel-tree $(CTX)

kernel-publish: builder
	$(BUILDX) --target kernel-image -t $(KERNEL_IMAGE) \
	    --label org.opencontainers.image.source=https://github.com/OpenBlueField/bf2-os-debian13 \
	    --push $(CTX)

# --- the prebuilt rootfs base ----------------------------------------------
# debootstrap plus ~50 packages, all of it emulated. The other expensive step,
# and like the kernel it changes rarely -- so it is published and pulled.
#
# Unlike the kernel it is published WHOLE: rootfs-builder uses it as its base
# image and runs chroot inside it, so it needs a working userspace rather than
# just the resulting filesystem.
ROOTFS_TAG    ?= $(shell scripts/rootfs-tag.sh)
ROOTFS_IMAGE  ?= $(REGISTRY)/bf2-rootfs-base:$(ROOTFS_TAG)

rootfs-tag:
	@echo $(ROOTFS_TAG)

rootfs-publish: builder
	$(BUILDX) --target rootfs-base -t $(ROOTFS_IMAGE) \
	    --label org.opencontainers.image.source=https://github.com/OpenBlueField/bf2-os-debian13 \
	    --push $(CTX)

# --- the bf2-tool packer ---------------------------------------------------
# The .bfb is assembled by `bf2-tool pack`, which lives in its own repository.
# We depend on a released, checksummed binary rather than building it here: the
# version boundary stays explicit, the host needs no Rust toolchain, and a
# bf2-tool release that regresses `pack` is caught by this repository's CI.
bf2-tool:
	@scripts/fetch-bf2-tool.sh $(OUT)/bin

# The storage emulation daemon RDMA=1 installs. Like the packer it lives in its
# own repository and arrives as a static binary: a pinned, checksummed release,
# or -- while developing it -- a local build named by BF2_STORAGE_BIN.
bf2-storage: builder
	@BF2_STORAGE_VERSION='$(BF2_STORAGE_VERSION)' BF2_STORAGE_BIN='$(BF2_STORAGE_BIN)' \
	    scripts/fetch-bf2-storage.sh $(OUT)/bf2-storage

# --- releasing -------------------------------------------------------------
# The tag is the version -- nothing here records one -- so a release is a tag
# push. This checks the things a bare `git tag && git push` does not.
release:
	@scripts/release.sh $(VERSION)

# --- hardware-free checks --------------------------------------------------
# Everything CI runs against a built image; none of it needs a DPU. `verify`
# checks the artifacts exist and the kernel config gates hold. `test` checks the
# properties a .bfb can violate while still looking perfectly healthy.
test:
	@fail=0; \
	image/tests/check-bfb-order $(BFB) $(OUT)/bsp/default.bfb || fail=1; \
	image/tests/check-boot-args image/rootfs || fail=1; \
	image/tests/check-partitions image/installer/install-rootfs || fail=1; \
	if [ -s $(OUT)/rootfs/rootfs.tar.xz ]; then \
	    image/tests/check-overlay image/overlay $(OUT)/rootfs/rootfs.tar.xz $(MLX5) $(RDMA) || fail=1; \
	    image/tests/check-payload $(OUT)/rootfs/rootfs.tar.xz || fail=1; \
	else \
	    echo "  --  out/rootfs absent; 'make rootfs' enables check-overlay and check-payload"; \
	fi; \
	if [ -s $(OUT)/config/config ]; then \
	    image/tests/check-kernel-image $(OUT)/kernel $(OUT)/config/config || fail=1; \
	else \
	    echo "  --  out/config/config absent; 'make config' enables check-kernel-image"; \
	fi; \
	if [ $$fail = 0 ]; then echo "tests: OK"; else echo "tests: FAILED" >&2; exit 1; fi

# Separate from `test` because it boots a kernel under emulation and takes a
# couple of minutes, where everything in `test` is seconds. It is the only check
# here that runs the artefacts rather than inspecting them.
smoke:
	@image/tests/qemu-smoke $(BFB) $(OUT)/bin/bf2-tool

# --- cleanup ---------------------------------------------------------------
# Deliberately not one command, because the largest thing by far is not in
# out/ at all: the buildx cache lives in a Docker volume, so `du` on this tree
# never shows it and `make clean` never touches it.
#
#   clean        rebuildable artifacts -- keeps the downloaded packer
#   clean-cache  the buildx cache      -- next build recompiles the kernel
#   distclean    both, and removes the builder

clean:
	rm -rf $(BFB) $(OUT)/$(IMAGE_NAME).bfb.sha256 $(OUT)/bsp \
	       $(OUT)/kernel $(OUT)/config $(OUT)/rootfs \
	       $(OUT)/kernel-build.txt $(OUT)/kernel-config-*
	@echo
	@echo "Kept: $(OUT)/bin/ (the downloaded bf2-tool packer)."
	@echo "The build cache is separate and is usually the biggest item: make clean-cache"

clean-cache:
	@$(DOCKER) buildx du --builder $(BUILDER) 2>/dev/null | tail -2 || true
	$(DOCKER) buildx prune --builder $(BUILDER) --all --force
	@echo
	@echo "Next build recompiles the kernel from scratch (~10 min)."
	@echo "To prune only what is old instead:"
	@echo "  $(DOCKER) buildx prune --builder $(BUILDER) --force --filter until=168h"

# Removing the builder drops its state volume, which is where the cache lives --
# so this reclaims it without a separate prune.
distclean: clean
	rm -rf $(OUT)/bin
	-$(DOCKER) buildx rm $(BUILDER)
	-@rmdir $(OUT) 2>/dev/null; true
