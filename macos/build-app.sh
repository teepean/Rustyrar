#!/usr/bin/env bash
# Builds macos/build/RustyRAR.app with its Finder extension, signed ad hoc.
#   build-app.sh              for the architecture of this Mac
#   build-app.sh --universal  for arm64 and x86_64
set -euo pipefail

MACOS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$MACOS_DIR/.." && pwd -P)"
BUILD_DIR="$MACOS_DIR/build"
APP="$BUILD_DIR/RustyRAR.app"
WORK="$BUILD_DIR/work"
APPEX="$APP/Contents/PlugIns/RustyRARFinderSync.appex"

UNIVERSAL=0
for arg in "$@"; do
  case "$arg" in
    --universal) UNIVERSAL=1 ;;
    *) echo "Usage: $0 [--universal]" >&2; exit 1 ;;
  esac
done

# Removes one of the two folders that this script makes, and nothing else.
remove_output() {
  case "$1" in
    "$MACOS_DIR/build/RustyRAR.app" | "$MACOS_DIR/build/work") ;;
    *) echo "Refusing to remove $1" >&2; exit 1 ;;
  esac
  if [[ -L "$BUILD_DIR" || -L "$1" ]]; then echo "Refusing to follow the link at $1" >&2; exit 1; fi
  rm -rf "$1"
}

VERSION="$(sed -n 's/^version = "\([^"]*\)"/\1/p' "$REPO_ROOT/crates/rustyrar-native/Cargo.toml" | head -n 1)"
[[ -n "$VERSION" ]] || { echo "No version in crates/rustyrar-native/Cargo.toml" >&2; exit 1; }
HOST="$(uname -m)"
export MACOSX_DEPLOYMENT_TARGET=13.0

# Before anything is removed or compiled.
LANGUAGES="$(/usr/bin/python3 -I "$REPO_ROOT/scripts/export-strings.py" --check 2>&1)" || {
  printf '%s\n' "$LANGUAGES" "Run scripts/export-strings.py, and build again." >&2
  exit 1
}
# The logo of the project, a square with 256 pixels. The icons are made from it.
LOGO="$REPO_ROOT/.github/assets/logo.png"
[[ -f "$LOGO" ]] || { echo "The logo $LOGO is missing. The icons of the app are made from it." >&2; exit 1; }
LOGO_SIZE="$(sips -g pixelWidth -g pixelHeight "$LOGO" | awk '/pixel/ { print $2 }' | xargs)"
[[ "$LOGO_SIZE" == "256 256" ]] || { echo "The logo $LOGO must have 256 x 256 pixels, not ${LOGO_SIZE:-an unknown size}." >&2; exit 1; }

remove_output "$APP"
remove_output "$WORK"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" \
  "$APPEX/Contents/MacOS" "$APPEX/Contents/Resources" "$WORK"

# The zstd library leaves this out when it is built for x86_64 on another architecture.
add_missing_assembly() { # library
  local asm crate
  crate="$(cargo metadata --format-version 1 --manifest-path "$REPO_ROOT/Cargo.toml" --filter-platform x86_64-apple-darwin |
    /usr/bin/python3 -I -c 'import json, sys
print(next(p["manifest_path"] for p in json.load(sys.stdin)["packages"] if p["name"] == "libzstd-rs-sys"))')"
  asm="$(dirname "$crate")/lib/decompress/huf_decompress_amd64.S"
  clang -arch x86_64 -mmacosx-version-min="$MACOSX_DEPLOYMENT_TARGET" -c "$asm" -o "$WORK/huf_decompress_amd64.o"
  libtool -static -no_warning_for_no_symbols -o "$1.new" "$1" "$WORK/huf_decompress_amd64.o"
  mv "$1.new" "$1"
}

# Leaves the two programs for one architecture in $WORK/<arch>.
build() { # arch
  local arch="$1" rust="$1" bin
  [[ "$arch" == arm64 ]] && rust=aarch64
  mkdir "$WORK/$arch" "$WORK/$arch/lib"
  echo "==> Engine ($arch)"
  cargo build --release --manifest-path "$REPO_ROOT/Cargo.toml" -p rustyrar-ffi --target "$rust-apple-darwin"
  cp "$REPO_ROOT/target/$rust-apple-darwin/release/librustyrar_ffi.a" "$WORK/$arch/lib/"
  if [[ "$arch" == x86_64 && "$HOST" != x86_64 ]]; then
    add_missing_assembly "$WORK/$arch/lib/librustyrar_ffi.a"
  fi
  echo "==> App and Finder extension ($arch)"
  # Kept between builds, apart from those of `swift test`, which use another library.
  local swift=(swift build --package-path "$MACOS_DIR" --scratch-path "$MACOS_DIR/.build/app-$arch" -c release --arch "$arch")
  RUSTYRAR_LIB_DIR="$WORK/$arch/lib" "${swift[@]}" --product RustyRAR
  RUSTYRAR_LIB_DIR="$WORK/$arch/lib" "${swift[@]}" --product RustyRARFinderSync
  bin="$(RUSTYRAR_LIB_DIR="$WORK/$arch/lib" "${swift[@]}" --show-bin-path)"
  cp "$bin/RustyRAR" "$bin/RustyRARFinderSync" "$WORK/$arch/"
}

if [[ "$UNIVERSAL" -eq 1 ]]; then ARCHS=(arm64 x86_64); else ARCHS=("$HOST"); fi
for arch in "${ARCHS[@]}"; do build "$arch"; done

echo "==> $APP"
combine() { # program, output
  local inputs=() arch
  for arch in "${ARCHS[@]}"; do inputs+=("$WORK/$arch/$1"); done
  lipo -create "${inputs[@]}" -output "$2"
  strip -x "$2"
  chmod 755 "$2"
}
combine RustyRAR "$APP/Contents/MacOS/RustyRAR"
combine RustyRARFinderSync "$APPEX/Contents/MacOS/RustyRARFinderSync"
sed "s/__VERSION__/$VERSION/g" "$MACOS_DIR/App/Info.plist" > "$APP/Contents/Info.plist"
sed "s/__VERSION__/$VERSION/g" "$MACOS_DIR/FinderSync/Info.plist" > "$APPEX/Contents/Info.plist"

scaled_logo() { sips -z "$1" "$1" "$LOGO" --out "$2" > /dev/null; } # pixels, output
# Not 16 and 32 pixels: macOS 27 puts a grey plate behind images that small, whatever their shape.
# Without them it makes them from the larger ones, and then there is none.
ICONS="$WORK/RustyRAR.iconset"
mkdir "$ICONS"
scaled_logo 64 "$ICONS/icon_32x32@2x.png"
scaled_logo 128 "$ICONS/icon_128x128.png"
cp "$LOGO" "$ICONS/icon_128x128@2x.png"
cp "$LOGO" "$ICONS/icon_256x256.png"
iconutil -c icns "$ICONS" -o "$APP/Contents/Resources/RustyRAR.icns"
# For the menu in Finder, which shows it with 16 points.
scaled_logo 32 "$APPEX/Contents/Resources/MenuIcon.png"
# The licences of the libraries in the app. About RustyRAR shows them.
if [[ -f "$REPO_ROOT/THIRD-PARTY-NOTICES.md" ]]; then
  cp "$REPO_ROOT/THIRD-PARTY-NOTICES.md" "$APP/Contents/Resources/THIRD-PARTY-NOTICES.md"
fi

# The app and its extension each look for texts in their own Resources.
for language in "$MACOS_DIR/Resources/"*.lproj; do
  cp -R "$language" "$APP/Contents/Resources/"
  cp -R "$language" "$APPEX/Contents/Resources/"
done

# From the inside out, as the signature of the app covers the extension.
codesign --force --sign - --entitlements "$MACOS_DIR/FinderSync/FinderSync.entitlements" "$APPEX"
codesign --force --sign - "$APP"
codesign --verify --deep --strict "$APP"
remove_output "$WORK"
echo "==> Done: $APP ($VERSION, ${ARCHS[*]})"
