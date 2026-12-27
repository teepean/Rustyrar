#!/bin/bash
# Check that a signed Mac app survives being archived as ZIP, 7Z and TAR.GZ: what RustyRAR and
# the system tools extract must pass codesign and have the same files, links and permissions.
# Usage: check-app-roundtrip.sh [path/to/Some.app]
set -euo pipefail

die() { echo "$*" >&2; exit 2; }

verified() { /usr/bin/codesign --verify --deep --strict "$1"; }
# Signatures of some nested files live in extended attributes, which archives leave out.
signed_in_xattrs() { [ -n "$(xattr -r "$1" 2>/dev/null | grep 'com\.apple\.cs\.')" ]; }

work=""
cleanup() {
    if [ -n "$work" ] && [ -d "$work" ]; then
        chmod -R u+w "$work"
        rm -rf "$work"
    fi
}
trap cleanup EXIT
work=$(mktemp -d "${TMPDIR:-/tmp}/rustyrar-roundtrip.XXXXXX")

# Some of Apple's own apps verify only where the system installed them, so that a plain copy
# already fails. Such an app says nothing about RustyRAR.
survives_copy() {
    local copy
    copy=$(mktemp -d "$work/copy.XXXXXX")
    cp -R "$1" "$copy/" && verified "$copy/$(basename "$1")"
}

# The first app under 50 MB that contains a symlink and has a signature that can be checked.
pick_app() {
    local a
    for a in /Applications/*.app /System/Applications/Utilities/*.app; do
        [ -d "$a" ] && [ ! -L "$a" ] || continue
        [ -n "$(find "$a" -type l 2>/dev/null)" ] || continue
        [ "$(du -sk "$a" 2>/dev/null | cut -f1)" -lt 51200 ] || continue
        signed_in_xattrs "$a" && continue
        verified "$a" >/dev/null 2>&1 || continue
        survives_copy "$a" >/dev/null 2>&1 || continue
        echo "$a"
        return
    done
    return 1
}

[ "$(uname)" = Darwin ] || die "this check needs macOS"
if [ $# -gt 0 ]; then
    app=$(cd "$1" && pwd -P) || die "$1: no such app"
    verified "$app" || die "$app: its signature is not valid before archiving"
    ! signed_in_xattrs "$app" || die "$app: signed in extended attributes; choose another app"
    survives_copy "$app" || die "$app: a plain copy fails codesign already; choose another app"
else
    app=$(pick_app) || die "no suitable app found; give one as the argument"
fi
name=$(basename "$app")
echo "app: $app ($(du -sh "$app" | cut -f1 | tr -d ' '), $(find "$app" -type l | wc -l | tr -d ' ') symlinks)"

cd "$(dirname "$0")/.."
cargo build --release --quiet -p rustyrar-cli
rustyrar="$PWD/target/release/rustyrar"

# `diff -r` follows links and ignores modes, so both are listed separately.
links() { (cd "$1" && find . -type l -exec stat -f '%N -> %Y' {} + | LC_ALL=C sort); }
modes() { (cd "$1" && find . ! -type l -exec stat -f '%Lp %N' {} + | LC_ALL=C sort); }
links "$app" >"$work/links"
modes "$app" >"$work/modes"

fail() { echo "FAIL: $*"; exit 1; }

# check <who extracted> <folder it extracted into>
check() {
    local copy="$2/$name"
    [ -d "$copy" ] || fail "$1: $name was not extracted"
    verified "$copy" || fail "$1: codesign rejects the extracted app"
    diff -r "$app" "$copy" || fail "$1: the contents differ"
    links "$copy" >"$2.links"
    diff "$work/links" "$2.links" || fail "$1: the symlinks differ"
    modes "$copy" >"$2.modes"
    diff "$work/modes" "$2.modes" || fail "$1: the permissions differ"
    echo "ok: $1"
}

# RustyRAR reports what it leaves out; nothing of an app may be left out.
ours() {
    "$rustyrar" "$@" >"$dir/cli.log" 2>&1 || { cat "$dir/cli.log"; fail "rustyrar $1 failed"; }
    if grep '^note: ' "$dir/cli.log"; then fail "rustyrar $1 left something out"; fi
}

roundtrip() {
    local ext=$1 dir="$work/$1"
    local archive="$dir/app.$ext"
    mkdir -p "$dir/rustyrar"
    ours create "$archive" "$app"
    ours extract "$archive" --output "$dir/rustyrar"
    check rustyrar "$dir/rustyrar"

    # Other people open these archives with other tools.
    case $ext in
    zip)
        mkdir "$dir/ditto" "$dir/unzip"
        /usr/bin/ditto -x -k "$archive" "$dir/ditto" || fail "ditto cannot extract it"
        check ditto "$dir/ditto"
        /usr/bin/unzip -q "$archive" -d "$dir/unzip" || fail "unzip cannot extract it"
        check unzip "$dir/unzip"
        ;;
    tar.gz)
        mkdir "$dir/tar"
        /usr/bin/tar -xpzf "$archive" -C "$dir/tar" || fail "tar cannot extract it"
        check tar "$dir/tar"
        ;;
    7z)
        if ! command -v 7z >/dev/null; then
            echo "skipped: 7z is not installed"
            return
        fi
        mkdir "$dir/7z"
        7z x -o"$dir/7z" "$archive" >"$dir/7z.log" 2>&1 || { cat "$dir/7z.log"; fail "7z cannot extract it"; }
        check 7z "$dir/7z"
        ;;
    esac
}

formats="zip 7z tar.gz"
jobs=""
for format in $formats; do
    roundtrip "$format" >"$work/$format.log" 2>&1 &
    jobs="$jobs $format:$!"
done

result=0
for job in $jobs; do
    format=${job%:*}
    if wait "${job##*:}"; then verdict=PASS; else verdict=FAIL; result=1; fi
    echo "== $format: $verdict"
    tail -n 40 "$work/$format.log"
done
exit $result
