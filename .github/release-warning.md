## ⚠️ This image has a known root password

Every card flashed from this `.bfb` has the **same root password**, and
`PermitRootLogin yes` is set. Anyone holding this file has root on any DPU
installed from it. It is a lab image, not a hardened one.

Change it on first boot, or build your own:

```sh
make bfb ROOT_PASSWORD='something-you-chose'
```

There is deliberately no default password in the build itself — it must be
given.

## What's in it

Debian 13 (trixie) arm64 with a 6.12 kernel configured for BlueField-2, packed
into a `.bfb` alongside NVIDIA's signed boot chain. Flash it with
[bf2-tool](https://github.com/OpenBlueField/bf2-tool):

```sh
bf2-tool flash bf2-debian13.bfb
```

Verify the download against `SHA256SUMS` first. See the README for what the
image contains and the known limitations.
