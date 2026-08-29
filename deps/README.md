# `deps/` — external source we build ourselves

Code from outside this repository that has to be **compiled** into the image,
as opposed to a binary artefact we merely extract (the signed NVIDIA boot blobs
in `image/Dockerfile` are the latter and do not belong here).

Nothing is vendored. Each dependency is a **pinned upstream commit plus our
patches**, so `git log` upstream still answers "what changed and why", and our
own changes stay reviewable as a diff instead of dissolving into a copied tree.

```
deps/<name>/
  MANIFEST          URL, COMMIT, LICENCE, MODULES -- shell-sourceable
  patches/*.patch   applied in sort order with `git apply`
```

`image/scripts/build-deps` runs inside the `kernel-builder` stage, where the
configured kernel tree already exists. For each dependency it clones the pinned
commit, applies the patches, cross-compiles against that tree, and installs the
resulting modules into `lib/modules/<release>/extra/` before `depmod` runs — so
they reach the image by the same path as any in-tree module.

## Rules

1. **Pin a commit, never a branch.** A moving upstream turns a reproducible
   build into a lottery.
2. **Record the licence in MANIFEST**, and check it is compatible with shipping
   in the image. GPL-2.0 is fine; anything else needs a decision, not a guess.
3. **Patches carry a rationale.** A patch header that says only "fix build" is
   worthless the next time the kernel moves.
4. **The build asserts the module exists afterwards.** A dependency that
   silently fails to build is worse than one that fails loudly, because the
   feature disappears with no error.

## Current contents

| Name | What | Licence | Why not mainline |
|---|---|---|---|
| `ipmb-host` | IPMB master: lets the Arm side send IPMI to the on-card BMC | GPL-2.0+ | Mainline `ipmi_ipmb` needs raw I2C + slave mode; the BlueField controller is SMBus-only. |
