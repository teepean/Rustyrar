#!/usr/bin/env bash
# Tests install.sh with stand-ins, in a new folder: no real app, /Applications or registration.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/install-test.XXXXXX")" || exit 1
FAILED=0

# Runs in a process of its own with the stand-ins, so that it can get signals.
run() { # case folder, code
  CASE="$1" CODE="$2" INSTALL="$HERE/../install.sh" /bin/bash -c '
    source "$INSTALL"
    APPLICATIONS="$CASE/Applications"
    BUILT="$CASE/build/RustyRAR.app"
    QUIT_SECONDS=3
    note() { printf "%s\n" "$*" >> "$CASE/calls"; }
    build_app() { note "build $*"; }
    launch_services() { note "launch_services $*"; }
    plugins() { note "plugins $*"; [[ "$1" != -m ]] || printf "+    dev.rustyrar.native.FinderSync(1)\tID\tdate\t%s\n" "$PLUGIN"; }
    PLUGIN="$APPLICATIONS/RustyRAR.app/Contents/PlugIns/RustyRARFinderSync.appex"
    pause() { note pause; }
    running_app() { note "running_app $*"; echo 0; }
    registered_apps() { printf "%s\n" "$APPLICATIONS/RustyRAR.app" "/old copy/RustyRAR.app"; }
    eval "$CODE"
  ' > "$1/output" 2>&1
}

app() { # path, identifier, text
  mkdir -p "$1/Contents/MacOS"
  printf '#!/bin/sh\n# %s\n' "$3" > "$1/Contents/MacOS/app"
  chmod +x "$1/Contents/MacOS/app"
  plutil -create xml1 "$1/Contents/Info.plist"
  plutil -insert CFBundleIdentifier -string "$2" "$1/Contents/Info.plist"
  plutil -insert CFBundleExecutable -string app "$1/Contents/Info.plist"
  codesign --force --sign - "$1" 2>/dev/null
}

new_case() { # name
  CASE="$ROOT/$1"
  mkdir -p "$CASE/Applications"
  app "$CASE/build/RustyRAR.app" dev.rustyrar.native new
  app "$CASE/Applications/Other.app" com.example.other other
  : > "$CASE/calls"
}

check() { # what, command...
  local what="$1"
  shift
  if "$@"; then echo "ok    $what"; else echo "FAIL  $what"; FAILED=1; sed 's/^/      /' "$CASE/output"; fi
}
said() { grep -qF -- "$1" "$CASE/output"; }
called() { grep -qF -- "$1" "$CASE/calls"; }
not() { ! "$@"; }
installed() { grep -q "# $1\$" "$CASE/Applications/RustyRAR.app/Contents/MacOS/app" 2>/dev/null; }
holds() { [[ "$(ls -A "$CASE/Applications" | tr '\n' ' ')" == "$1 " ]]; }

new_case first
run "$CASE" 'main --universal'
check "installs" installed new
check "builds for both" called "build --universal"
check "tells that there is none" said "there is none now"
check "registers its own path" called "launch_services -f $CASE/Applications/RustyRAR.app"
check "turns the menu on" called "plugins -e use -i dev.rustyrar.native.FinderSync"
check "prints the other copy" said "/old copy/RustyRAR.app"
check "says nothing about relaunching Finder" not said "relaunch Finder"
check "leaves nothing else" holds "Other.app RustyRAR.app"

new_case replace
app "$CASE/Applications/RustyRAR.app" dev.rustyrar.native old
run "$CASE" 'build_app() { said_before="$(cat "$CASE/output")"; [[ "$said_before" == *REPLACE* ]] && note told; }; main'
check "replaces" installed new
check "says so before it builds" called told
check "says when relaunching Finder helps" said "relaunch Finder"
check "asks the old one to quit" called "running_app $CASE/Applications/RustyRAR.app quit"
check "leaves nothing else" holds "Other.app RustyRAR.app"

new_case foreign
app "$CASE/Applications/RustyRAR.app" com.example.foreign foreign
run "$CASE" 'main'; code=$?
check "refuses another app" [ "$code" -ne 0 ]
check "keeps it" installed foreign
check "does nothing" [ ! -s "$CASE/calls" ]
run "$CASE" 'main uninstall'; code=$?
check "does not uninstall another app" [ "$code" -ne 0 ]
check "keeps it" installed foreign

new_case link
app "$CASE/elsewhere/RustyRAR.app" dev.rustyrar.native old
ln -s "$CASE/elsewhere/RustyRAR.app" "$CASE/Applications/RustyRAR.app"
run "$CASE" 'main'; code=$?
check "refuses a link" [ "$code" -ne 0 ]
check "keeps the link" [ -L "$CASE/Applications/RustyRAR.app" ]

for broken in 'ditto() { mkdir "$2"; return 1; }' 'codesign() { return 1; }' \
  'mv() { [[ "$2" != *.old.* ]] && command mv "$@"; }' 'mv() { [[ "$1" != *.new.* ]] && command mv "$@"; }'; do
  new_case "broken-${#broken}"
  app "$CASE/Applications/RustyRAR.app" dev.rustyrar.native old
  run "$CASE" "$broken; main"; code=$?
  check "fails: $broken" [ "$code" -ne 0 ]
  check "keeps the old app" installed old
  check "cleans up" holds "Other.app RustyRAR.app"
  check "registers nothing" not called launch_services
done

# Ctrl-C and the like, at each point of the swap.
for signal in INT TERM HUP; do
  for point in 'ditto() { command ditto "$@"; kill -SIGNAL $$; }' \
    'mv() { command mv "$@"; [[ "$2" != *.old.* ]] || kill -SIGNAL $$; }'; do
    new_case "$signal-${#point}"
    app "$CASE/Applications/RustyRAR.app" dev.rustyrar.native old
    run "$CASE" "${point/SIGNAL/$signal}; main"; code=$?
    check "stops: ${point/SIGNAL/$signal}" [ "$code" -ne 0 ]
    check "the old app is there" installed old
    check "cleans up" holds "Other.app RustyRAR.app"
    check "registers nothing" not called launch_services
  done
  new_case "$signal-late"
  app "$CASE/Applications/RustyRAR.app" dev.rustyrar.native old
  run "$CASE" "mv() { command mv \"\$@\"; [[ \"\$1\" != *.new.* ]] || kill -$signal \$\$; }; main"; code=$?
  check "$signal after the swap: the new app is there" installed new
  check "cleans up" holds "Other.app RustyRAR.app"
  new_case "$signal-uninstall"
  app "$CASE/Applications/RustyRAR.app" dev.rustyrar.native old
  run "$CASE" "mv() { command mv \"\$@\"; kill -$signal \$\$; }; main uninstall"; code=$?
  check "$signal while it uninstalls: no half app is left" holds "Other.app"
done

# While the menu is off for a moment.
for when in 'plugins -e ignore' 'plugins -e use'; do
  new_case "menu-${#when}"
  run "$CASE" 'plugins() { note "plugins $*"; [[ "plugins $*" != "'"$when"'"* ]] || kill -INT $$; }; main'; code=$?
  check "stops at: $when" [ "$code" -eq 130 ]
  check "the app is installed" installed new
  check "says that the menu may be off" said "The Finder menu may be off"
  check "says how to repair it" said "Run install.sh again"
done
new_case menu-swap
run "$CASE" 'say() { [[ "$1" != Installed* ]] || kill -INT $$; printf "%s\n" "$*"; }; main'
check "also right after the swap" said "The Finder menu may be off"
new_case menu-uninstall
app "$CASE/Applications/RustyRAR.app" dev.rustyrar.native old
run "$CASE" 'plugins() { note "plugins $*"; [[ "$1" != -r ]] || kill -INT $$; }; main uninstall'; code=$?
check "stops while it uninstalls" [ "$code" -eq 130 ]
check "the app is still there" installed old
check "says that the menu may be off" said "The Finder menu may be off"
check "says how to go on" said "install.sh uninstall"
new_case menu-early
run "$CASE" 'build_app() { kill -INT $$; }; main'
check "says nothing about the menu before that" not said "The Finder menu may be off"
check "but that it was interrupted" said "Interrupted."

new_case leftovers
mkdir "$CASE/Applications/.RustyRAR.old.1" "$CASE/Applications/.RustyRAR.new.2"
run "$CASE" 'main'
check "names an old leftover" said "$CASE/Applications/.RustyRAR.old.1"
check "names a new leftover" said "$CASE/Applications/.RustyRAR.new.2"
check "does not delete them" holds ".RustyRAR.new.2 .RustyRAR.old.1 Other.app RustyRAR.app"
check "installs all the same" installed new

new_case busy
app "$CASE/Applications/RustyRAR.app" dev.rustyrar.native old
run "$CASE" 'running_app() { echo 1; }; main'; code=$?
check "gives up if the app stays open" [ "$code" -ne 0 ]
check "keeps the old app" installed old

new_case off
run "$CASE" 'plugins() { note "plugins $*"; }; main'; code=$?
check "still installs if the menu stays off" installed new
check "tells where to turn it on" said "System Settings"
check "ends well" [ "$code" -eq 0 ]

new_case older-extension
run "$CASE" 'PLUGIN="/old copy/x.appex"; main'
check "sees that the menu is that of another copy" not said "The Finder menu is on."
check "prints which" said "/old copy/x.appex"

new_case stuck
app "$CASE/Applications/RustyRAR.app" dev.rustyrar.native old
run "$CASE" 'mv() { return 1; }; main uninstall'; code=$?
check "fails if it can't be removed" [ "$code" -ne 0 ]
check "keeps it" installed old
check "turns it on again" called "launch_services -f"

new_case uninstall
app "$CASE/Applications/RustyRAR.app" dev.rustyrar.native old
run "$CASE" 'main uninstall'; code=$?
check "uninstalls" holds "Other.app"
check "ends well" [ "$code" -eq 0 ]
check "names the settings that stay" said "~/Library/Preferences/dev.rustyrar.native.plist"
check "names the archives for emails" said "~/Library/Application Support/dev.rustyrar.native"
check "names the temporary copies" said "/dev.rustyrar.native.*"
check "names the folder of the Finder extension" said "~/Library/Containers/dev.rustyrar.native.FinderSync"
check "names its folder for scripts" said "~/Library/Application Scripts/dev.rustyrar.native.FinderSync"
check "unregisters its own path" called "launch_services -u $CASE/Applications/RustyRAR.app"
run "$CASE" 'main uninstall'; code=$?
check "a second time is fine" [ "$code" -eq 0 ]
check "then it still names what stays" said "~/Library/Containers/dev.rustyrar.native.FinderSync"
check "and the settings" said "~/Library/Preferences/dev.rustyrar.native.plist"

new_case guard
mkdir "$CASE/Applications/.RustyRAR.new.1"
run "$CASE" 'remove_own "$APPLICATIONS/Other.app"'; code=$?
check "removes only its own names" [ "$code" -ne 0 ]
check "keeps the rest" [ -d "$CASE/Applications/Other.app" ]

new_case usage
run "$CASE" 'main --force'; code=$?
check "unknown options do nothing" [ "$code" -ne 0 ]
check "no calls" [ ! -s "$CASE/calls" ]

# The two questions to macOS that only read, with an app that is not there.
real="$(source "$HERE/../install.sh"; APP_ID=dev.rustyrar.not-there; running_app /nowhere/X.app)"
check "counts running apps" [ "$real" = 0 ]
real="$(source "$HERE/../install.sh"; APP_ID=com.apple.finder; registered_apps)"
check "finds registered apps" [ "$real" = /System/Library/CoreServices/Finder.app ]
real="$(source "$HERE/../install.sh"; APP_ID=com.apple.finder; running_app /System/Library/CoreServices/Finder.app)"
check "finds a running app by its path" [ "$real" = 1 ]
real="$(source "$HERE/../install.sh"; APP_ID=com.apple.finder; running_app /Applications/Finder.app)"
check "not one elsewhere" [ "$real" = 0 ]

case "$ROOT" in */install-test.??????) rm -rf "$ROOT" ;; esac
[[ "$FAILED" == 0 ]] && echo "All passed." || { echo "Some failed."; exit 1; }
