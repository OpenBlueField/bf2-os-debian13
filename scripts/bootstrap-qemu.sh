#!/bin/sh
# Register arm64 binfmt so the emulated rootfs stages can run.
#
# Only the rootfs stages need this -- dpkg maintainer scripts and mkinitramfs
# must execute arm64 binaries. The kernel and the BFB packing are native.
#
# Two things that are easy to get wrong:
#
#   - The registration does NOT survive a host reboot. Without it the builder
#     advertises no linux/arm64 platform and the build fails obscurely.
#   - It must carry the F ("fix binary") flag, or the interpreter is resolved
#     relative to the chroot that bootstrap-rootfs sets up, where it does not
#     exist. The apt-get inside that chroot then fails in a way that reads like
#     a network error. This asserts the flag rather than assuming it.
set -eu

# Pinned by digest: this runs --privileged, so "whatever is on the tag today"
# is not a good enough answer for what gets that.
BINFMT_IMAGE="tonistiigi/binfmt@sha256:400a4873b838d1b89194d982c45e5fb3cda4593fbfd7e08a02e76b03b21166f0"
REG=/proc/sys/fs/binfmt_misc/qemu-aarch64

if [ ! -e "$REG" ]; then
    echo "==> registering arm64 binfmt"
    docker run --privileged --rm "$BINFMT_IMAGE" --install arm64 >/dev/null
fi

[ -e "$REG" ] || { echo "binfmt: registration did not appear at $REG" >&2; exit 1; }

flags=$(sed -n 's/^flags: *//p' "$REG")
case "$flags" in
    *F*) echo "==> arm64 binfmt registered (flags: ${flags})" ;;
    *)   echo "binfmt: registered without the F flag (flags: '${flags}')." >&2
         echo "        Emulated binaries will not resolve inside a chroot." >&2
         echo "        Re-register with: docker run --privileged --rm ${BINFMT_IMAGE} --install arm64" >&2
         exit 1 ;;
esac
