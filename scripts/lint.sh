#!/bin/sh
# Repository hygiene gates. Runs on every push and pull request, forks included,
# because none of it needs a secret or a build.
#
# Most of these exist because the private tree this was extracted from is 405 MB
# of which 368 KB is source, and the rest includes NVIDIA's cloned repositories,
# a Microsoft-signed EFI binary, and two release bundles that each embed a root
# password hash. A stray `git add -A` in a working tree that also holds that
# material is the single most likely way this repository gets something it
# should not have.
set -eu

cd "$(dirname "$0")/.."

fail=0
note() { echo "  FAIL: $*" >&2; fail=1; }
ok()   { echo "  ok  $*"; }

echo "==> tracked-file size"
# No source file here is close to 1 MB. Anything that big is an artefact.
big=$(git ls-files -z | xargs -0 -r ls -l 2>/dev/null | awk '$5 > 1048576 {print $5" "$9}')
if [ -n "$big" ]; then
    echo "$big" | while read -r line; do note "tracked file over 1 MB: $line"; done
    fail=1
else
    ok "no tracked file exceeds 1 MB"
fi

echo "==> forbidden paths"
# research/ is eight cloned NVIDIA repositories, each with its own .git.
# dist/ and dpu.tar.gz embed a root password hash and the signed boot chain.
for pat in 'research/' 'dist/' 'tftp/' 'dpu\.tar\.gz' 'KNOWLEDGE\.md' '\.bfb$'; do
    hits=$(git ls-files | grep -E "$pat" || true)
    [ -z "$hits" ] || note "path matching '${pat}' is tracked: $(echo "$hits" | head -3 | tr '\n' ' ')"
done
[ "$fail" = 1 ] || ok "no forbidden path is tracked"

echo "==> hash markers"
# scripts/kernel-tag.sh hashes only what lies between these markers, so a kernel
# stage defined outside them would not invalidate the tag when it changed --
# meaning a stale kernel could be reused for a tree that no longer describes it.
grep -q '^# >>> kernel-hash-begin' image/Dockerfile || note "kernel-hash-begin marker missing"
grep -q '^# >>> kernel-hash-end'   image/Dockerfile || note "kernel-hash-end marker missing"
outside=$(awk '
    /^# >>> kernel-hash-begin/ { inside = 1 }
    /^# >>> kernel-hash-end/   { inside = 0 }
    /^FROM .* AS kernel-/      { if (!inside) print FNR": "$0 }
' image/Dockerfile)
[ -z "$outside" ] || note "kernel stage defined outside the hash markers: ${outside}"
# Same for the rootfs half. A rootfs-base stage defined outside its markers
# would not invalidate the published base when it changed.
grep -q '^# >>> rootfs-hash-begin' image/Dockerfile || note "rootfs-hash-begin marker missing"
grep -q '^# >>> rootfs-hash-end'   image/Dockerfile || note "rootfs-hash-end marker missing"
outside_rootfs=$(awk '
    /^# >>> rootfs-hash-begin/ { inside = 1 }
    /^# >>> rootfs-hash-end/   { inside = 0 }
    /^FROM .* AS rootfs-base/  { if (!inside) print FNR": "$0 }
' image/Dockerfile)
[ -z "$outside_rootfs" ] || note "rootfs-base stage defined outside the hash markers: ${outside_rootfs}"
[ "$fail" = 1 ] || ok "kernel and rootfs stages are all inside their hash markers"

echo "==> Makefile targets"
# A .PHONY entry with no rule is not an error to make: it is simply considered
# up to date, so a target that quietly disappears becomes a silent no-op. That
# happened here -- a section edit removed `require-password`, and `make bfb`
# stopped refusing to build without a password instead of failing loudly.
orphans=$(sed -n '/^\.PHONY:/,/^$/p' Makefile | tr ' \\' '\n\n' \
    | grep -vE '^\.PHONY:|^$' | sort -u | while read -r t; do
        grep -q "^${t}:" Makefile || echo "$t"
    done)
[ -z "$orphans" ] || note ".PHONY names a target with no rule: $(echo "$orphans" | tr '\n' ' ')"

# Every prerequisite of every rule must itself be a rule or a real file.
missing=$(awk -F: '/^[a-z][a-z0-9-]*:/ { print $2 }' Makefile | tr ' ' '\n' \
    | grep -vE '^$|\$' | sort -u | while read -r d; do
        grep -q "^${d}:" Makefile || [ -e "$d" ] || echo "$d"
    done)
[ -z "$missing" ] || note "prerequisite with no rule and no file: $(echo "$missing" | tr '\n' ' ')"
[ "$fail" = 1 ] || ok "every .PHONY target has a rule, every prerequisite resolves"

echo "==> prebuilt resolution"
# Every recipe that builds a stage which CONSUMES the kernel or the rootfs base
# must resolve them first, or it silently rebuilds both from source. `make
# rootfs` did exactly that: `make bfb` pulled in three minutes and the `rootfs`
# beside it in the same CI step spent twenty rebuilding what had just been
# pulled, which read as "the image job is slow" rather than as a bug.
for t in bfb rootfs; do
    recipe=$(awk -v t="^${t}: " '$0 ~ t {f=1} f && /^\t/ {print} f && !/^\t/ && !($0 ~ t) {exit}' Makefile)
    case "$recipe" in
        *image-source.sh*) ;;
        *) note "the '${t}' recipe does not resolve prebuilts (scripts/image-source.sh)" ;;
    esac
done
[ "$fail" = 1 ] || ok "bfb and rootfs both resolve prebuilt images"

echo "==> one artifact export"
# One export path for the image. A second --target artifact would mean two
# buildx invocations producing artefacts, and the password stage re-salts on
# every run, so the two would silently describe different systems.
n=$(grep -c -- '--target artifact' Makefile || true)
[ "$n" = 1 ] || note "expected exactly one '--target artifact' in the Makefile, found ${n}"
[ "$n" = 1 ] && ok "exactly one artifact export"

echo "==> shell scripts"
scripts=$(git ls-files | while read -r f; do
    case "$f" in *.sh) echo "$f" ;; esac
    head -c2 "$f" 2>/dev/null | grep -q '^#!' && head -1 "$f" | grep -qE '(ba)?sh$' && echo "$f"
done | sort -u)
if command -v shellcheck >/dev/null 2>&1; then
    # shellcheck disable=SC2086
    if shellcheck -S warning $scripts; then
        ok "shellcheck clean ($(echo "$scripts" | wc -l) files)"
    else
        note "shellcheck reported problems"
    fi
else
    echo "  --  shellcheck not installed; syntax-checking only"
    for f in $scripts; do
        # Check against the interpreter the shebang NAMES. Falling back from
        # `sh -n` to `bash -n` would quietly accept a bashism in a #!/bin/sh
        # script, which then fails at runtime on a dash /bin/sh -- exactly the
        # bug this used to miss.
        case "$(head -1 "$f")" in
            *bash) bash -n "$f" || note "bash syntax error in $f" ;;
            *sh)   sh   -n "$f" || note "POSIX sh syntax error in $f (a bashism?)" ;;
            *)     sh   -n "$f" 2>/dev/null || bash -n "$f" || note "syntax error in $f" ;;
        esac
    done
    ok "shell syntax clean ($(echo "$scripts" | wc -l) files)"
fi

echo
[ "$fail" = 0 ] && { echo "lint: OK"; exit 0; }
echo "lint: FAILED" >&2
exit 1
