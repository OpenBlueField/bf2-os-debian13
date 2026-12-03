# bf2-os-debian13

Build a bootable **Debian 13 (trixie) arm64** image for the NVIDIA/Mellanox
**BlueField-2** DPU, packaged as a flashable `.bfb`.

NVIDIA's own `bfb-build` has a `debian/12/` target and no `debian/13/`. This
does what upstream does not support: a current Debian, a kernel configured for
this card rather than a generic arm64 `defconfig`, and a read-only root that
survives being power-cycled with its host.

> **⚠️ Released images have the root password `debian`.** It is written here
> rather than left to be discovered: every card flashed from a release `.bfb`
> shares it, and `PermitRootLogin yes` is set, so anyone holding the file has
> root on any DPU installed from it. A lab image, not a hardened one — change it
> on first boot, or build your own. **The build itself has no default password**
> and refuses to run without one; only the published image has a known one, and
> only so that it can be logged into at all.

## Quick start

```sh
make bootstrap                                   # builder + binfmt + packer
make bfb ROOT_PASSWORD='something-you-chose'     # -> out/bf2-debian13.bfb
make test                                        # checks that need no hardware
```

Then flash it with [bf2-tool](https://github.com/OpenBlueField/bf2-tool):

```sh
bf2-tool flash out/bf2-debian13.bfb
```

`make` on its own lists every target.

### With NVMe storage emulation

`RDMA=1` makes the DPU present an NVMe drive to the host it sits in, served by
[bf2-storage](https://github.com/OpenBlueField/bf2-storage) from RAM, image
files on `/data`, or block devices:

```sh
make bfb RDMA=1 BF2_STORAGE_VERSION=x.y.z ROOT_PASSWORD='...'       # a release
make bfb RDMA=1 BF2_STORAGE_BIN=../bf2-storage/out/bf2-storage ROOT_PASSWORD='...'  # a local build
```

The image then loads `mlx5_ib` at boot, carries `/usr/local/sbin/bf2-storage`,
and runs `bf2-storage.service` with `/etc/bf2-storage/config.yaml` -- one
controller (`nvme0`, host PCI `03:00.3`) and no namespaces until you attach a
volume:

```sh
bf2-storage volume create vm1 file path=/data/bf2-storage/vm1.img size=16G
bf2-storage attach vm1                 # the host sees /dev/nvme0n1 appear
rw; bf2-storage config save; ro        # keep it across reboots
```

The firmware side has to be switched on once with `mlxconfig`
(`NVME_EMULATION_ENABLE=1`, then a host power cycle); bf2-storage's README has
the details.

## You probably won't compile a kernel

The kernel is the expensive part — about **17 minutes** cold. It also changes
rarely, so it is built once and thereafter *pulled*.

`scripts/kernel-tag.sh` hashes everything that can change the kernel binary: the
config fragments, both symbol gates, the build scripts, `deps/`, the `MLX5`
flag, and the digest of the pinned base image. That hash names an image in the
registry. If it is published, the build fetches 11 MB instead of compiling:

```
$ make kernel-tag
6.12.107-bf2-154583008cd5252e

$ make bfb ROOT_PASSWORD=...
==> kernel: using prebuilt ghcr.io/openbluefield/bf2-kernel:6.12.107-bf2-154583008cd5252e
```

Measured on an 8-core builder:

| | |
|---|---|
| **fresh machine, empty cache, nothing to compile** | **3m 14s** |
| the same machine with nothing published — kernel compile | 17m 00s |
| — plus bootstrapping the rootfs under emulation | ~10m |
| incremental rebuild after an edit | 1m 46s |

The first line is the one that matters and it is measured, not estimated: a
builder with a completely empty cache, pulling both prebuilts, produced a
flashable `.bfb` in 3m14s having compiled nothing and bootstrapped nothing. Only
the stages that genuinely must run did: applying the overlay, compressing the
payload, and building the installer initramfs under emulation.

Without the prebuilts that same machine spends about half an hour before it
reaches the same point.

The Debian rootfs gets the same treatment. `debootstrap` plus ~50 packages, all
of it under emulation, is the other expensive step and it changes only when
`packages.txt` does:

```
$ make rootfs-tag
trixie-2026-08-6a0a0dda9cea69bb
```

Its tag carries a **month**, because an image cache in front of an apt install
is a staleness decision. Without it, two builds a month apart with the same
`packages.txt` would get the same packages — including the same unpatched ones —
for as long as the tag survived. Rolling it monthly makes that window a choice.
Set `ROOTFS_EPOCH` to pin an older base deliberately, or bump it to force a
refresh.

Change something either depends on and its hash changes, so you get a real
build — and once it is published, nobody else repeats it. Edit the rootfs and
the kernel tag is untouched, and vice versa.

```sh
make bfb KERNEL_FROM=source     # always compile, ignore the registry
make bfb KERNEL_FROM=image      # require the prebuilt; fail if absent
make bfb KERNEL_FROM=/path/dir  # use a kernel tree you already have
make bfb ROOTFS_FROM=source     # always bootstrap; same for the rootfs base
```

CI uses exactly the same script, so "works locally" and "works in CI" cannot
drift apart.

## What you need

- Docker with buildx. Everything builds in containers; the host needs no
  toolchain, no Rust and no cross-compiler.
- arm64 binfmt registration, for the emulated rootfs stages — `make bootstrap`
  handles it. It does **not** survive a reboot, so re-run it after one.
- About 6 GB of disk, and 15–20 minutes for a cold kernel.

## Layout

```
image/Dockerfile        every build stage
image/kernel/           config fragments and the required-symbol gates
image/overlay/          files that land in the image, at the path they land at
  common/                 always applied
  mlx5/                   applied when MLX5=1
  rdma/                   applied when RDMA=1 (mlx5_ib autoload, bf2-storage)
image/rootfs/           the scripts that build and configure the filesystem
image/installer/        the initramfs that partitions the eMMC and installs
image/tests/            hardware-free checks (below)
deps/                   out-of-tree modules: a pinned commit plus patches
scripts/                kernel tagging, packer and bf2-storage fetch, lint, CI helpers
```

The split in `image/` is deliberate: **the overlay places files, the scripts
act**. `overlay/common/etc/default/grub` is just that file, readable at the path
it will occupy. `configure-rootfs` keeps only what a file tree cannot express —
enabling units, running `update-initramfs` and `grub-mkconfig`, scrubbing
build-time identity, and every assertion.

### eMMC layout

The installer erases the eMMC and lays it out as:

| Partition | Label | Size | Mounted |
|---|---|---|---|
| p1 | `BF2EFI` | 256 MiB | `/boot/efi`, read-only |
| p2 | `BF2ROOT` | the rest | `/`, read-only (`rw` / `ro` to toggle) |
| p3 | `BF2DATA` | 24 GiB | `/data`, read-write |

`/data` is for what has to survive a reboot without making the root writable,
such as disk images served by [bf2-storage](https://github.com/OpenBlueField/bf2-storage).
**Every install erases it too.** On an eMMC too small for an 8 GiB root plus
the data partition, the installer leaves `/data` out and says so.

## Tests that need no hardware

Some ways of getting this wrong are invisible: the image builds, passes every
checksum, flashes without complaint, and then does not boot. `make test` covers
the ones this project has been bitten by.

| check | catches |
|---|---|
| `check-bfb-order` | image order in a BFB is **semantic**. Get it wrong and the container unpacks cleanly, passes every CRC, and UEFI silently falls through to whatever is already on the eMMC. That cost nine flash cycles to diagnose once. |
| `check-kernel-image` | a prebuilt kernel that is not the kernel this tree describes |
| `check-overlay` | an overlay file that did not reach the image, or reached it with the wrong mode; with `RDMA=1`, a missing bf2-storage binary or a service left disabled, and without it, any of that leaking in |
| `check-payload` | a root password that never arrived, or build-time SSH host keys shared by every card |
| `check-boot-args` | console and earlycon arguments drifting, or pointing at an address that is not mapped on BlueField-2 |
| `check-partitions` | partition arithmetic that only shows up on the DPU, after the eMMC is already erased. Runs the installer's own partitioning code against sparse files of the real eMMC size and of one too small for `/data`, and checks the table sfdisk writes. |
| `qemu-smoke` (`make smoke`) | a kernel that does not boot, a corrupt initramfs, an installer that panics instead of failing safe. Boots the images taken out of the `.bfb`, so there is nothing that could disagree with what ships. |

`check-bfb-order`'s oracle is deliberately *not* our own image table — checking
our ordering against the table we order by would pass happily on a corrupted
table. Instead NVIDIA's `default.bfb`, which the build already downloads, must
appear as an ordered subsequence of ours. That stays honest by itself: if a
future BSP reorders, the test says so rather than the DPU saying so later.

## Contributing

Most changes are a file drop plus a line:

- **a systemd unit, network file or script for the DPU** — drop it into
  `image/overlay/common/` at the path it should occupy in the image
  (`overlay/common/etc/systemd/system/my.service` becomes
  `/etc/systemd/system/my.service`), and add one `systemctl enable` line to
  `configure-rootfs` if it is a unit. Put it in `overlay/mlx5/` instead if it
  only makes sense when `MLX5=1`. Modes come from git's executable bit: 0755 if
  executable, 0644 otherwise.
- **a kernel option** — edit `image/kernel/base.config`. `make config` resolves
  and gates it in about 20 seconds, no compile. If you are enabling something
  that must be present, add it to `required-symbols.txt` so it cannot be lost
  again.
- **an out-of-tree module** — a new `deps/<name>/` with a `MANIFEST` pinning URL,
  commit and licence, plus `patches/`. Nothing is vendored: pin a commit, never
  a branch.

`make check` runs what CI runs. Please make sure it passes before opening a PR.

## Known limitations

- **Builds are not bit-reproducible**, and cannot be as things stand: the root
  password is applied with `chpasswd`, which re-salts on every run, so two
  builds of identical inputs differ.
- **Not everything is pinned.** The kernel source version, the BSP version and
  the base-image digest are; apt resolution inside the rootfs is not.
- **Only hardware can prove it boots.** CI checks structure, config and
  coherence — it cannot tell you the card came up.
- A DPU image **without `mlx5`** takes the host's 25GbE ports down. The DPU side
  logs nothing; the symptom appears only in the host's `dmesg`. `MLX5=1` is the
  default everywhere for that reason.
- **RDMA is opt-in.** `RDMA=1` (needs `MLX5=1`) adds `mlx5_ib` and user verbs
  (`image/kernel/rdma.config`), which device emulation needs for DEVX, and
  installs the bf2-storage daemon. It changes the kernel tag, so it is a
  separate prebuilt kernel. rdma-core is not added to the image: bf2-storage
  links it statically.

## Provenance

This is an independent build, not a fork of NVIDIA's `bfb-build`. No vendor
source is copied into it, and nothing is vendored at all: everything it needs is
fetched at build time, pinned.

Three things come from outside Debian:

- **The signed boot chain** — `default.bfb` and `boot_update2.cap`, extracted
  from NVIDIA's `mlxbf-bootimages-signed` package. The `.deb` is only ever
  unpacked, never installed, and neither file reaches the installed OS. They do
  go *inside* the `.bfb`, so a published image carries them.
- **The kernel** — Debian's own `linux-source-6.12`, used unmodified. No patches
  are applied to it. What this project contributes is the configuration:
  `image/kernel/base.config` turns off the driver zoo a generic arm64 defconfig
  carries for every other SoC, and `required-symbols.txt` asserts the ones this
  card cannot boot without.
- **One out-of-tree module** — `ipmb-host`, at a pinned commit with a patch to
  port it to Linux 6.x APIs. GPL-2.0+, fetched at build time, not vendored;
  `deps/ipmb-host/MANIFEST` records the URL, commit and licence.

With `RDMA=1` the image also carries **bf2-storage** (MIT OR Apache-2.0), a
static binary from its own repository, taken as a release or a named local
build exactly like the bf2-tool packer and never built here. It statically
links rdma-core's libibverbs and libmlx5 (GPL-2.0 OR BSD-2-Clause, used under
the BSD terms) and libnl (LGPL-2.1).

The boot chain's licences — BSD-2-Clause, BSD-2-Clause-Patent, BSD-3-Clause, MIT
and GPL-2.0+, covering EDK2 and ARM Trusted Firmware-A — carry no EULA and no
redistribution bar, and the notices NVIDIA ships with those binaries are
reproduced verbatim in [NOTICE](NOTICE). Everything else is Debian, plus the
build system here.

## Licence

Copyright (c) 2026 OpenBlueField.

Licensed under either of

- MIT ([LICENSE-MIT](LICENSE-MIT)), or
- Apache License 2.0 ([LICENSE-APACHE](LICENSE-APACHE))

at your option — `SPDX-License-Identifier: MIT OR Apache-2.0`. Unless you state
otherwise, any contribution you submit for inclusion shall be dual licensed as
above, with no additional terms.

Note that this covers the build system, not what it produces: a `.bfb` built
here also contains NVIDIA's signed boot chain and a Debian userland, under their
own terms. Third-party notices are in [NOTICE](NOTICE).
