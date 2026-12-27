#!/usr/bin/env bash
#
# Bump the pinned Sandstorm bundle to the newest build on the release channel.
#
#   bash nix/update-pin.sh           # rewrite nix/package.nix if a newer build exists
#   bash nix/update-pin.sh --check   # change nothing; exit 1 if a newer build exists
#
# Needs `curl` and `nix` on PATH (with nix-command enabled). Run it from
# anywhere; it works on the repository that contains it. This is what
# .github/workflows/update-sandstorm.yml runs on a schedule.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
pkg="$root/nix/package.nix"
channel="${SANDSTORM_CHANNEL:-https://install.sandstorm.org/dev?from=0&type=install_v2}"

check_only=false
if [ "${1:-}" = "--check" ]; then
  check_only=true
fi

current=$(sed -n 's/^  sandstormBuild = \([0-9][0-9]*\);$/\1/p' "$pkg")
if [ -z "$current" ]; then
  echo "update-pin: cannot find 'sandstormBuild = <n>;' in $pkg" >&2
  exit 1
fi

# The same lookup upstream's installer performs: the channel answers with a
# bare build number.
build=$(curl -fsS --max-time 30 "$channel" | tr -d '[:space:]')
case "$build" in
  '' | *[!0-9]*)
    echo "update-pin: channel returned '$build', which is not a build number" >&2
    exit 1
    ;;
esac

echo "update-pin: pinned build $current, channel build $build"

if [ "$build" -le "$current" ]; then
  echo "update-pin: already current"
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    echo "updated=false" >>"$GITHUB_OUTPUT"
  fi
  exit 0
fi

if [ "$check_only" = true ]; then
  echo "update-pin: a newer build ($build) is available" >&2
  exit 1
fi

url="https://dl.sandstorm.org/sandstorm-$build.tar.xz"
echo "update-pin: prefetching $url"
hash=$(nix store prefetch-file --json "$url" | sed -n 's/.*"hash": *"\([^"]*\)".*/\1/p')
if [ -z "$hash" ]; then
  echo "update-pin: could not compute a hash for $url" >&2
  exit 1
fi

sed -i \
  -e "s/^  version = \"[0-9][0-9]*\";$/  version = \"$build\";/" \
  -e "s/^  sandstormBuild = [0-9][0-9]*;$/  sandstormBuild = $build;/" \
  -e "s|^    hash = \"sha256-[^\"]*\";$|    hash = \"$hash\";|" \
  "$pkg"

# A silent non-match would be worse than a failed run.
grep -q "version = \"$build\";" "$pkg"
grep -q "sandstormBuild = $build;" "$pkg"
grep -q "$hash" "$pkg"

echo "update-pin: $current -> $build ($hash)"

if [ -n "${GITHUB_OUTPUT:-}" ]; then
  {
    echo "updated=true"
    echo "build=$build"
    echo "previous=$current"
  } >>"$GITHUB_OUTPUT"
fi
