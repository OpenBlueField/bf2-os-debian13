> [!CAUTION]
> This image is compiled using a well-known default root password `debian`.
> After flashing, take immediate action and change the password!
> Also take note that the OpenSSH configuration `PermitRootLogin` is set to `yes`

## What's in it

The firmware image (.bfb) contains a Debian 13 (Trixie) arm64 build
with a 6.12 kernel and NVIDIA's signed boot chain included.

By default the file system is in read only to keep the eMMC healthy as long as possible.

Switching between read-write / read-only is possible using the command `rw` and `ro`

Flash the image with [bf2-tool](https://github.com/OpenBlueField/bf2-tool):

```sh
bf2-tool flash bf2-debian13.bfb
```

Verify the download against `SHA256SUMS` first. See the README for what the
image contains and its known limitations.
