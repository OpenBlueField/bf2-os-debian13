#!/bin/sh
# Reclaim disk on a GitHub-hosted runner.
#
# The spec guarantees 14 GB free. A kernel build peaks around 4-9 GB and the
# image build around 5.5 GB, so it fits -- but only just, and an ENOSPC twenty
# minutes into an emulated mkinitramfs is an unpleasant thing to diagnose from a
# log. The preinstalled toolchains below are worth ~25 GB and nothing here uses
# any of them.
#
# Safe to run anywhere: it only removes paths that exist, and it is a no-op off
# a runner.
set -eu

before=$(df --output=avail -k / | tail -1)

for d in /usr/share/dotnet /usr/local/lib/android /opt/ghc \
         /opt/hostedtoolcache/CodeQL /usr/local/share/boost /usr/share/swift; do
    [ -e "$d" ] || continue
    sudo rm -rf "$d" 2>/dev/null || rm -rf "$d" 2>/dev/null || true
done

after=$(df --output=avail -k / | tail -1)
echo "==> disk: $((before / 1024 / 1024)) GB -> $((after / 1024 / 1024)) GB available on /"

# Fail early and legibly rather than part-way through a long emulated build.
if [ "$after" -lt 10485760 ]; then
    echo "free-disk: under 10 GB available; the image build needs more" >&2
    df -h / >&2
    exit 1
fi
