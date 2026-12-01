#!/usr/bin/env bash

# Sync the build from this checkout into a new repository, and check the sync and its drift check.
#
#   test/sync-test.sh

set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
repo=$(mktemp -d)
fresh=$(mktemp -d)
trap 'rm -rf "$repo" "$fresh"' EXIT

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

# a repository with the build's files, and tools overriding those the build provides: older, the
# same and newer than the build's, and one only the repository uses
mkdir -p "$repo/build/scripts" "$repo/tools"
# an older copy of the script, the sync replaces it while it runs, and runs the release's copy to do
# the update, the older copy would record the wrong version
# shellcheck disable=SC2016
sed -e '2i\
# an older version, longer than the version synced, bash would continue reading it at the wrong place
' -e 's|^echo "\$version" > build/VERSION$|echo older > build/VERSION|' \
    "$root/build/scripts/update-build.sh" > "$repo/build/scripts/update-build.sh"
grep -qxF 'echo older > build/VERSION' "$repo/build/scripts/update-build.sh" || fail "unable to make an older copy of the script"
chmod +x "$repo/build/scripts/update-build.sh"
# the workflow of the build before it moved into build/, with the repository's current version
mkdir -p "$repo/.github/workflows"
cat > "$repo/.github/workflows/bump-version.yaml" <<'YAML'
        default: "9.9.9-dev" # the current version, kept current by scripts/bump-version.sh
YAML
provided() {
    sed -n "s/^$1 = \"=\(.*\)\"$/\1/p" "$root/build/tools/Cargo.toml"
}
wkg_version=$(provided wkg)
cat > "$repo/tools/Cargo.toml" <<TOML
[package.metadata.bins]
wac-cli = ["wac"]
wasm-tools = ["wasm-tools"]
wasmtime-cli = ["wasmtime"]
wkg = ["wkg"]

[dependencies]
wac-cli = "=0.0.1"
wasm-tools = "=999.0.0"
wasmtime-cli = "=1.0.0"
wkg = "=${wkg_version}"
TOML

echo "--- sync"
BUILD_SOURCE="$root" "$repo/build/scripts/update-build.sh" v0.0.0-test
[[ "$(cat "$repo/build/VERSION")" == v0.0.0-test ]] || fail "build/VERSION is not the version synced"
while read -r path; do
    # compared but for the repository's current version below
    [[ -z "$path" || "$path" == \#* || "$path" == .github/workflows/bump-version.yaml ]] && continue
    diff -r -x VERSION -x MANIFEST -x actions.lock "$root/$path" "$repo/$path" > /dev/null || fail "$path differs from the build"
done < "$root/SYNC"
[[ -x "$repo/build/scripts/check-build.sh" ]] || fail "the scripts are not executable"
# each synced file says near its top that it's managed by the build, to discourage editing a copy
while read -r _ path; do
    head -n 5 "$repo/$path" | grep -qF 'Managed by componentized/build' || fail "$path is missing the 'Managed by componentized/build' header"
done < "$repo/build/MANIFEST"
if grep -q '^wac-cli = ' "$repo/tools/Cargo.toml"; then fail "an override older than the build's was kept"; fi
if grep -q '^wkg = ' "$repo/tools/Cargo.toml"; then fail "an override the same as the build's was kept"; fi
grep -qxF 'wasm-tools = "=999.0.0"' "$repo/tools/Cargo.toml" || fail "an override newer than the build's was removed"
grep -qxF 'wasm-tools = ["wasm-tools"]' "$repo/tools/Cargo.toml" || fail "the binaries of an override newer than the build's were removed"
grep -qxF 'wasmtime-cli = "=1.0.0"' "$repo/tools/Cargo.toml" || fail "a tool the build doesn't provide was removed"

workflow=.github/workflows/bump-version.yaml
default_re='^ *default: "%s" # the current version, kept current by build/scripts/bump-version.sh$'
# shellcheck disable=SC2059
grep -qE "$(printf "$default_re" '9\.9\.9-dev')" "$repo/$workflow" || fail "the repository's current version was not carried forward"
diff <(sed -E 's/default: "[^"]*"/default: ""/' "$root/$workflow") <(sed -E 's/default: "[^"]*"/default: ""/' "$repo/$workflow") > /dev/null || fail "$workflow differs from the build, but for the current version"

echo "--- check"
"$repo/build/scripts/check-build.sh" || fail "the check failed after a sync"

echo "--- check a bumped current version"
sed -i.bak 's/default: "9.9.9-dev"/default: "9.9.9"/' "$repo/$workflow" && rm "$repo/$workflow.bak"
"$repo/build/scripts/check-build.sh" || fail "the check failed after bumping the current version"
BUILD_SOURCE="$root" "$repo/build/scripts/update-build.sh" v0.0.0-test > /dev/null
# shellcheck disable=SC2059
grep -qE "$(printf "$default_re" '9\.9\.9')" "$repo/$workflow" || fail "the bumped version was not carried forward"
"$repo/build/scripts/check-build.sh" || fail "the check failed after syncing a bumped version"

echo "--- check a change to the workflow other than its current version"
echo "# changed" >> "$repo/$workflow"
if "$repo/build/scripts/check-build.sh" > /dev/null; then fail "the check passed with a changed workflow"; fi
BUILD_SOURCE="$root" "$repo/build/scripts/update-build.sh" v0.0.0-test > /dev/null

echo "--- sync a repository without the workflow, its interface version is the current version"
mkdir -p "$fresh/build/scripts" "$fresh/wit"
cp "$root/build/scripts/update-build.sh" "$fresh/build/scripts/"
echo "package componentized:fresh@2.0.0-dev;" > "$fresh/wit/worlds.wit"
BUILD_SOURCE="$root" "$fresh/build/scripts/update-build.sh" v0.0.0-test > /dev/null
# shellcheck disable=SC2059
grep -qE "$(printf "$default_re" '2\.0\.0-dev')" "$fresh/$workflow" || fail "the interface version is not the current version"
"$fresh/build/scripts/check-build.sh" || fail "the check failed in a repository without the workflow before"

echo "--- check a changed file"
echo "# changed" >> "$repo/build/build.mk"
if "$repo/build/scripts/check-build.sh"; then fail "the check passed with a changed file"; fi

echo "--- check an added file"
BUILD_SOURCE="$root" "$repo/build/scripts/update-build.sh" v0.0.0-test > /dev/null
"$repo/build/scripts/check-build.sh" || fail "the check failed after syncing again"
touch "$repo/build/local.mk"
if "$repo/build/scripts/check-build.sh"; then fail "the check passed with an added file"; fi
rm "$repo/build/local.mk"

echo "--- sync removes the files the build no longer has"
echo "0000000000000000000000000000000000000000000000000000000000000000  build/removed.mk" >> "$repo/build/MANIFEST"
touch "$repo/build/removed.mk"
BUILD_SOURCE="$root" "$repo/build/scripts/update-build.sh" v0.0.0-test > /dev/null
[[ ! -e "$repo/build/removed.mk" ]] || fail "a file the build no longer has was kept"
"$repo/build/scripts/check-build.sh" || fail "the check failed after removing a file"

echo "--- sync the lockfile entries of the synced workflows"
lockfile=.github/workflows/actions.lock
synced_workflows() {
    grep -E '^\.github/workflows/[^/]+\.ya?ml$' "$root/SYNC"
}
[[ -f "$root/$lockfile" ]] || fail "the build has no $lockfile"
# each synced workflow is locked by the build, extract fails for one that isn't
synced_workflows | xargs "$root/build/scripts/actions-lock.pl" extract "$root/$lockfile" > "$repo/expected.lock" || fail "a synced workflow is not locked in $lockfile"
# the lockfile is printed as `gh actions-lock` writes it
sed -n "s/^    '\(.*\)':.*$/\1/p" "$root/$lockfile" | grep '^\.github/workflows/' \
    | xargs "$root/build/scripts/actions-lock.pl" extract "$root/$lockfile" \
    | cmp -s - "$root/$lockfile" || fail "the build's $lockfile is not printed as it is"
grep -v "^#" "$repo/build/actions.lock" | cmp -s <(grep -v "^#" "$repo/expected.lock") - || fail "build/actions.lock is not the build's entries of the synced workflows"
[[ ! -e "$repo/$lockfile" ]] || fail "$lockfile was created in a repository without one"
"$repo/build/scripts/check-build.sh" > /dev/null || fail "the check failed in a repository without a lockfile"

echo "--- sync the lockfile entries into the repository's lockfile, keeping those of its own workflows"
# the build's own lint workflow is one of the repository's own, locked by it, and a workflow synced
# from the previous build that this one doesn't sync
sed "s|\.github/workflows/lint\.yaml|.github/workflows/removed.yaml|" "$root/$lockfile" > "$repo/removed.lock"
"$root/build/scripts/actions-lock.pl" extract "$repo/removed.lock" .github/workflows/removed.yaml > "$repo/removed-only.lock"
"$root/build/scripts/actions-lock.pl" extract "$root/$lockfile" .github/workflows/lint.yaml > "$repo/own.lock"
"$root/build/scripts/actions-lock.pl" merge "$repo/own.lock" "$repo/removed-only.lock" > "$repo/$lockfile"
touch "$repo/.github/workflows/removed.yaml"
echo "0000000000000000000000000000000000000000000000000000000000000000  .github/workflows/removed.yaml" >> "$repo/build/MANIFEST"
BUILD_SOURCE="$root" "$repo/build/scripts/update-build.sh" v0.0.0-test > /dev/null
grep -qF "'.github/workflows/lint.yaml':" "$repo/$lockfile" || fail "the entries of the repository's own workflow were removed"
grep -qF "removed.yaml" "$repo/$lockfile" && fail "the entries of a workflow the build no longer syncs were kept"
synced_workflows | xargs "$root/build/scripts/actions-lock.pl" extract "$repo/$lockfile" | cmp -s - "$repo/expected.lock" \
    || fail "$lockfile doesn't have the build's entries of the synced workflows"
"$repo/build/scripts/check-build.sh" || fail "the check failed with the repository's own workflow locked"
"$root/build/scripts/actions-lock.pl" extract "$repo/$lockfile" .github/workflows/lint.yaml \
    | cmp -s - <("$root/build/scripts/actions-lock.pl" extract "$root/$lockfile" .github/workflows/lint.yaml) \
    || fail "the entries of the repository's own workflow changed"

echo "--- check a changed lockfile entry of a synced workflow"
sed -i.bak "s/^\(        commit: 'sha1-\)[0-9a-f]/\10/" "$repo/$lockfile" && rm "$repo/$lockfile.bak"
if "$repo/build/scripts/check-build.sh" > /dev/null; then fail "the check passed with a changed lockfile entry"; fi
BUILD_SOURCE="$root" "$repo/build/scripts/update-build.sh" v0.0.0-test > /dev/null
"$repo/build/scripts/check-build.sh" || fail "the check failed after syncing the lockfile again"

echo "--- sync refuses paths outside the repository"
echo "0000000000000000000000000000000000000000000000000000000000000000  ../outside" >> "$repo/build/MANIFEST"
if BUILD_SOURCE="$root" "$repo/build/scripts/update-build.sh" v0.0.0-test > /dev/null 2>&1; then fail "a path outside the repository was synced"; fi

echo "PASS"
