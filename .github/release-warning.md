## ⚠️ The root password is `debian`

Written here rather than left for you to discover: this image ships a **known,
shared root password**, and `PermitRootLogin yes` is set. Anyone holding this
file has root on every DPU installed from it.

```
login: root
password: debian
```

It is a lab image, not a hardened one. Change the password on first boot:

```sh
passwd
```

Or build your own, which takes about three minutes on a machine that has never
built it before:

```sh
make bfb ROOT_PASSWORD='something-you-chose'
```

The build itself has no default password — it must be given. Only this published
image has one, and only so that it can be logged into at all.

## What's in it

Debian 13 (trixie) arm64 with a 6.12 kernel configured for BlueField-2, packed
into a `.bfb` alongside NVIDIA's signed boot chain. Root is mounted read-only;
`rw` and `ro` toggle it.

Flash it with [bf2-tool](https://github.com/OpenBlueField/bf2-tool):

```sh
bf2-tool flash bf2-debian13.bfb
```

Verify the download against `SHA256SUMS` first. See the README for what the
image contains and its known limitations.
