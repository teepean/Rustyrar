#!/usr/bin/env bash
# Builds RustyRAR, puts it in /Applications and turns on its Finder menu, for this user only.
#   install.sh [--universal]  build and install, replacing an older RustyRAR
#   install.sh uninstall      remove what was installed
set -euo pipefail

MACOS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
APP_ID="dev.rustyrar.native"
EXTENSION_ID="$APP_ID.FinderSync"
BUILT="$MACOS_DIR/build/RustyRAR.app"
APPLICATIONS="/Applications"
QUIT_SECONDS=60

# ---- What touches the system. The tests replace these. ----

build_app() { "$MACOS_DIR/build-app.sh" "$@"; }

launch_services() {
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister "$@"
}

plugins() { /usr/bin/pluginkit "$@"; }

pause() { sleep "$1"; }

# Prints how many running apps are exactly the one at the path. With "quit", first asks them to
# quit, as the Dock does: the app can still ask the user, or refuse.
running_app() { # path [quit]
  /usr/bin/osascript -l JavaScript - "$APP_ID" "$@" <<'JXA'
ObjC.import("AppKit")
function run([id, path, quit]) {
  const real = p => $(p).stringByResolvingSymlinksInPath.js
  const apps = ObjC.unwrap($.NSRunningApplication.runningApplicationsWithBundleIdentifier(id))
    .filter(app => !app.bundleURL.isNil() && real(app.bundleURL.path) === real(path))
  if (quit) apps.forEach(app => app.terminate)
  return String(apps.length)
}
JXA
}

# Prints the path of every app that macOS knows with this identifier.
registered_apps() {
  /usr/bin/osascript -l JavaScript - "$APP_ID" <<'JXA'
ObjC.import("AppKit")
function run([id]) {
  return ObjC.unwrap($.NSWorkspace.sharedWorkspace.URLsForApplicationsWithBundleIdentifier(id))
    .map(url => url.path.js).join("\n")
}
JXA
}

# ---- Steps ----

say() { printf '%s\n' "$*"; }
fail() { printf 'Error: %s\n' "$*" >&2; exit 1; }

bundle_id() { /usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$1/Contents/Info.plist" 2>/dev/null || true; }

exists() { [[ -e "$1" || -L "$1" ]]; }

# Stops unless the item at the path is really RustyRAR.
require_ours() {
  [[ ! -L "$1" && -d "$1" ]] || fail "$1 is not an app folder. Nothing was changed."
  [[ "$(bundle_id "$1")" == "$APP_ID" ]] || fail "$1 is another app. Nothing was changed."
}

# Removes one bundle that this script has moved aside or copied, and nothing else.
remove_own() {
  case "$1" in
    "$APPLICATIONS/.RustyRAR.new.$$" | "$APPLICATIONS/.RustyRAR.old.$$") ;;
    *) fail "refusing to remove $1" ;;
  esac
  [[ ! -L "$1" ]] || fail "refusing to remove the link $1"
  if [[ -e "$1" ]]; then rm -rf "$1"; fi
}

# For Ctrl-C and the like: the old app comes back, or, once the new one is in place, goes away.
UNINSTALLING=0
# Set while the Finder menu may be off, although the app is there.
MENU_UNSURE=0
interrupted() {
  trap '' INT TERM HUP
  local target="$APPLICATIONS/RustyRAR.app" new="$APPLICATIONS/.RustyRAR.new.$$" old="$APPLICATIONS/.RustyRAR.old.$$"
  if exists "$old"; then
    if [[ "$UNINSTALLING" == 1 ]] || exists "$target"; then
      remove_own "$old"
    else
      mv "$old" "$target" || say "The old app is at $old."
    fi
  fi
  remove_own "$new"
  say "Interrupted."
  if [[ "$MENU_UNSURE" == 1 ]] && exists "$target"; then
    say "The Finder menu may be off now. Run install.sh again to turn it on."
    if [[ "$UNINSTALLING" == 1 ]]; then say "Or run install.sh uninstall again to remove RustyRAR."; fi
  fi
  exit 130
}

# What an earlier run could not clean up. It may hold the only copy of an app, so it stays.
print_leftovers() {
  local item
  for item in "$APPLICATIONS"/.RustyRAR.old.* "$APPLICATIONS"/.RustyRAR.new.*; do
    if exists "$item"; then say "Left over from an earlier run, and not touched: $item"; fi
  done
}

quit_app() { # path
  local count waited=0
  count="$(running_app "$1" quit)" || fail "could not find out whether RustyRAR is running. Nothing was changed."
  [[ "$count" != 0 ]] || return 0
  say "Asked RustyRAR to quit. If it asks you something, please answer."
  while [[ "$(running_app "$1")" != 0 ]]; do
    if ((waited >= QUIT_SECONDS)); then fail "RustyRAR is still running. Quit it and try again. Nothing was changed."; fi
    pause 1
    waited=$((waited + 1))
  done
}

# Puts the bundle at its place. Until the last moment the old one stays there, and it comes back if
# the new one can't take its place.
place_app() { # from, to
  local new="$APPLICATIONS/.RustyRAR.new.$$" old="$APPLICATIONS/.RustyRAR.old.$$"
  if exists "$new" || exists "$old"; then fail "$new or $old is in the way. Nothing was changed."; fi
  if ! { ditto "$1" "$new" && codesign --verify --deep --strict "$new"; }; then
    remove_own "$new"
    fail "the copy did not work. Nothing was changed."
  fi
  if exists "$2"; then
    # Again, as time has passed since the first check.
    if [[ -L "$2" || "$(bundle_id "$2")" != "$APP_ID" ]]; then
      remove_own "$new"
      fail "$2 has changed. Nothing was changed."
    fi
    if ! mv "$2" "$old"; then
      remove_own "$new"
      fail "the old app could not be moved. Nothing was changed."
    fi
  fi
  if ! mv "$new" "$2"; then
    if [[ -e "$old" ]]; then mv "$old" "$2" || say "The old app is at $old."; fi
    remove_own "$new"
    fail "the new app could not be put in place."
  fi
  # The new one is not registered yet.
  MENU_UNSURE=1
  remove_own "$old" || say "The old app could not be removed. It is at $old."
}

# Whether macOS uses this extension, and not one with the same identifier in another copy.
is_extension_on() { # extension
  local line
  line="$(plugins -m -v -i "$EXTENSION_ID")" || return 1
  [[ "$line" =~ ^[[:space:]]*\+ && "$line" == *"$1"* ]]
}

enable_extension() { # app
  local extension="$1/Contents/PlugIns/RustyRARFinderSync.appex" try
  MENU_UNSURE=1
  launch_services -f "$1" || say "The app could not be registered. Open it once instead."
  plugins -a "$extension" || true
  # Off and on, so that Finder does not go on with the extension of an older version.
  plugins -e ignore -i "$EXTENSION_ID" || true
  for try in 1 2 3 4 5 6 7 8 9 10; do
    plugins -e use -i "$EXTENSION_ID" || true
    if is_extension_on "$extension"; then
      MENU_UNSURE=0
      say "The Finder menu is on."
      return 0
    fi
    pause 1
  done
  say "The Finder menu could not be turned on here. Turn on RustyRAR in System Settings, under"
  say "General > Login Items & Extensions. What macOS knows now:"
  plugins -m -v -i "$EXTENSION_ID" || true
  # The user has been told.
  MENU_UNSURE=0
}

print_other_copies() { # app
  local path found=0
  while IFS= read -r path; do
    [[ -n "$path" && "$path" != "$1" ]] || continue
    if ((found == 0)); then say "macOS also knows these copies of RustyRAR. They are left alone:"; fi
    found=1
    say "  $path"
  done <<<"$(registered_apps || say "")"
}

install_app() {
  local target="$APPLICATIONS/RustyRAR.app" replaced=0
  say "This will:"
  say "  1. build $BUILT"
  if exists "$target"; then
    require_ours "$target"
    say "  2. quit RustyRAR if it is running"
    say "  3. REPLACE the RustyRAR that is at $target"
  else
    say "  2. copy it to $target (there is none now)"
  fi
  say "  then register it and turn on its Finder menu for you ($(id -un))"
  say ""
  build_app "$@"
  require_ours "$BUILT"
  if exists "$target"; then
    require_ours "$target"
    quit_app "$target"
    replaced=1
  fi
  place_app "$BUILT" "$target"
  say "Installed $target"
  enable_extension "$target"
  if [[ "$replaced" == 1 ]]; then
    say "If your disks have the icon of RustyRAR in Finder now, relaunch Finder once: hold Option,"
    say "right-click Finder in the Dock and choose Relaunch."
  fi
  print_other_copies "$target"
}

# With a slash at the end. The copies of files that were opened from archives are there.
temporary_folder() { getconf DARWIN_USER_TEMP_DIR 2>/dev/null || printf '%s\n' "${TMPDIR:-/tmp}/"; }

# Only names them. macOS makes the two folders of the Finder extension.
print_what_stays() {
  say "These stay if they are there. You can delete them yourself if you don't need them:"
  say "  settings:             ~/Library/Preferences/$APP_ID.plist"
  say "  archives for emails:  ~/Library/Application Support/$APP_ID"
  say "  temporary copies:     $(temporary_folder)$APP_ID.*"
  say "  Finder extension:     ~/Library/Containers/$EXTENSION_ID"
  say "                        ~/Library/Application Scripts/$EXTENSION_ID"
}

uninstall_app() {
  local target="$APPLICATIONS/RustyRAR.app" old="$APPLICATIONS/.RustyRAR.old.$$"
  if ! exists "$target"; then
    say "There is no $target. Nothing to do."
    print_what_stays
    return 0
  fi
  require_ours "$target"
  say "This will:"
  say "  1. quit RustyRAR if it is running"
  say "  2. turn off and unregister its Finder menu"
  say "  3. remove $target"
  print_what_stays
  say ""
  quit_app "$target"
  if exists "$old"; then fail "$old is in the way. Nothing was changed."; fi
  UNINSTALLING=1
  MENU_UNSURE=1
  # While it is still there, because both look at the path.
  plugins -e default -i "$EXTENSION_ID" || true
  plugins -r "$target/Contents/PlugIns/RustyRARFinderSync.appex" || true
  launch_services -u "$target" || true
  if ! mv "$target" "$old"; then
    enable_extension "$target"
    fail "the app could not be moved, so it is still installed."
  fi
  remove_own "$old"
  say "Removed $target"
  print_other_copies "$target"
}

main() {
  trap interrupted INT TERM HUP
  case "${1:-}" in
    "" | --universal) [[ $# -le 1 ]] || fail "too many options"; print_leftovers; install_app "$@" ;;
    uninstall) [[ $# -eq 1 ]] || fail "too many options"; print_leftovers; uninstall_app ;;
    *) say "Usage: $0 [--universal | uninstall]" >&2; exit 1 ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
