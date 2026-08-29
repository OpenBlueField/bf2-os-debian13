#!/bin/sh
# Cut a release.
#
# Simpler than the same script in bf2-tool, because there is no version to keep
# in sync: nothing in this repository records one, so the tag IS the version and
# a release is a tag push. What this adds is the checking that a bare
# `git tag && git push` does not do.
#
#   scripts/release.sh 1.0.2
#
#   -y, --yes        do not prompt before pushing
#       --skip-check do not run `make check` first (not recommended)
#
# Pushing the tag is what publishes. Everything before it is local and
# reversible; the script says exactly what it will do and asks first.
set -eu

cd "$(dirname "$0")/.."

BRANCH=main
yes=0
skip_check=0
version=""

while [ $# -gt 0 ]; do
    case "$1" in
        -y|--yes)      yes=1 ;;
        --skip-check)  skip_check=1 ;;
        -h|--help)     awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next }
                            NR > 1 { exit }' "$0"; exit 0 ;;
        -*)            echo "unknown option: $1" >&2; exit 1 ;;
        *)             version="$1" ;;
    esac
    shift
done

die() { echo "release: $*" >&2; exit 1; }

[ -n "$version" ] || die "no version given

Usage: scripts/release.sh <version>     e.g. scripts/release.sh 1.0.2"

# Semver-ish. Rejects a leading "v" so the tag is unambiguously derived here.
echo "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.-]+)?$' \
    || die "'$version' is not a version like 1.2.3 (do not include a leading 'v')"

tag="v$version"

# --- refuse to release from a state that would produce a confusing tag -------
git rev-parse --git-dir >/dev/null 2>&1 || die "not a git repository"

branch=$(git rev-parse --abbrev-ref HEAD)
[ "$branch" = "$BRANCH" ] || die "on branch '$branch', expected '$BRANCH'"

[ -z "$(git status --porcelain)" ] \
    || die "working tree is dirty -- commit or stash first:
$(git status --short | sed 's/^/       /')"

if git rev-parse -q --verify "refs/tags/$tag" >/dev/null; then
    die "tag $tag already exists locally"
fi
[ -z "$(git ls-remote --tags origin "refs/tags/$tag" 2>/dev/null)" ] \
    || die "tag $tag already exists on origin"

# Unlike bf2-tool's version, this does NOT push the branch: there is no release
# commit to carry, so main should already be published. Tagging a commit that
# origin has not seen would push the commit with the tag and leave main pointing
# somewhere behind it.
git fetch --quiet origin "$BRANCH" 2>/dev/null || true
if git rev-parse -q --verify "origin/$BRANCH" >/dev/null; then
    behind=$(git rev-list --count "HEAD..origin/$BRANCH")
    ahead=$(git rev-list --count "origin/$BRANCH..HEAD")
    [ "$behind" = 0 ] || die "$BRANCH is $behind commit(s) behind origin -- pull first"
    [ "$ahead" = 0 ] || die "$BRANCH is $ahead commit(s) ahead of origin.
       Push them first, so the tag names a commit origin already has:
           git push origin $BRANCH"
fi

# --- do not tag something that does not pass its own gates ------------------
if [ "$skip_check" = 0 ]; then
    echo "==> make check"
    make check || die "check failed -- nothing was tagged"
fi

# --- say exactly what will happen, then do it -------------------------------
commit=$(git rev-parse --short HEAD)
subject=$(git log -1 --format=%s)

echo
echo "about to release $tag:"
echo "  - tag $commit ($subject)"
echo "  - push $tag to origin  <- this publishes"
echo
echo "CI will then build an image and publish it as a GitHub release."
echo "That image has the root password 'debian', documented in the release"
echo "notes. Anyone who downloads it has root on every card flashed from it."
echo

if [ "$yes" = 0 ]; then
    [ -t 0 ] || die "not a terminal; pass -y to release without prompting"
    printf "Type %s to continue: " "$tag"
    read -r answer
    [ "$answer" = "$tag" ] || die "aborted"
fi

git tag -a "$tag" -m "bf2-debian13 $tag"
git push origin "$tag"

echo
echo "pushed $tag. Watch it build and publish at:"
echo "  https://github.com/OpenBlueField/bf2-os-debian13/actions"
echo "  https://github.com/OpenBlueField/bf2-os-debian13/releases/tag/$tag"
