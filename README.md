<p align="center"><img src=".github/assets/logo.png" width="104" alt="RustyRAR logo"></p>

<h1 align="center">RustyRAR</h1>

<p align="center"><b>A fast archive manager for Windows, macOS and Linux. RAR archives are extract-only: RustyRAR cannot create .rar files.</b><br>
Written in Rust. Build the <a href="#mac-app">native Mac app</a> or the <a href="#linux">native Linux app</a>.</p>

<p align="center">
  <a href="https://github.com/Sujalx77/Rustyrar/releases/latest"><img src="https://img.shields.io/github/v/release/Sujalx77/Rustyrar?label=version&color=c2410c" alt="Latest release"></a>
  <a href="https://github.com/Sujalx77/Rustyrar/releases"><img src="https://img.shields.io/github/downloads/Sujalx77/Rustyrar/total?label=downloads&color=c2410c" alt="Total downloads"></a>
  <a href="https://github.com/Sujalx77/Rustyrar/stargazers"><img src="https://img.shields.io/github/stars/Sujalx77/Rustyrar?style=flat&label=stars&color=c2410c" alt="GitHub stars"></a>
  <img src="https://img.shields.io/badge/Windows-10%20%7C%2011-c2410c" alt="Windows 10 and 11">
  <img src="https://img.shields.io/badge/Rust-Tauri%20v2-c2410c" alt="Built with Rust and Tauri v2">
  <img src="https://img.shields.io/badge/license-MIT-c2410c" alt="MIT license">
</p>

<p align="center">
  <img src=".github/assets/hero.png" alt="RustyRAR browsing a ZIP archive with compression ratios, archive scope filters, and action toolbar">
</p>

<div align="center">

### Download

| | Windows x64 | macOS (Universal) |
| --- | --- | --- |
| **Installer (Recommended)** | [RustyRAR-windows-x64-setup.exe](https://github.com/Sujalx77/Rustyrar/releases/latest/download/RustyRAR-windows-x64-setup.exe) | [RustyRAR-macos-universal.dmg](https://github.com/Sujalx77/Rustyrar/releases/latest/download/RustyRAR-macos-universal.dmg) |

[All releases](https://github.com/Sujalx77/Rustyrar/releases) · [SHA-256 checksums](https://github.com/Sujalx77/Rustyrar/releases/latest/download/SHA256SUMS.txt)

</div>

> [!IMPORTANT]
> RustyRAR is published only here on [GitHub Releases](https://github.com/Sujalx77/Rustyrar/releases). The installer runs per-user without requiring administrator privileges, adds Start Menu shortcuts, registers **"Open with RustyRAR"** in Windows Explorer, and supports **in-app one-click updates**.

<table align="center">
  <tr>
    <td align="center" width="25%"><h3>8+</h3>archive formats<br><sub>ZIP, RAR, 7Z, TAR, GZ, ZST</sub></td>
    <td align="center" width="25%"><h3>1 MB</h3>buffered ZIP I/O<br><sub>+ Rayon &amp; multi-threaded Zstd</sub></td>
    <td align="center" width="25%"><h3>AES-256</h3>encrypted archives<br><sub>create &amp; extract safely</sub></td>
    <td align="center" width="25%"><h3>0</h3>ads, popups, or telemetry<br><sub>free and open source</sub></td>
  </tr>
</table>

## Standalone Extraction Box

Right-click any archive in Windows Explorer and choose **Extract Here**, **Extract to Folder**, or **Compress with RustyRAR** to launch a compact, WinRAR-style progress box without opening the full window — complete with **Elapsed time**, **Time left (ETA)**, live **Speed**, **Background**, **Pause / Resume**, and **Cancel**.

<p align="center">
  <img src=".github/assets/extract-box.png" width="44%" alt="RustyRAR standalone compact extraction progress window">
  &nbsp;&nbsp;
  <img src=".github/assets/extract-done.png" width="44%" alt="RustyRAR standalone extraction completed window">
</p>

## Why RustyRAR

- **Clean, non-freezing UI.** Compression, extraction, previews, and integrity checks run off the UI thread with instant **Pause / Resume** and cooperative **Cancel**.
- **Built-in one-click updates.** RustyRAR checks GitHub Releases silently on startup, notifies you in the title bar when a new version is available, and updates itself in-place from **Settings -> Updates**.
- **Supported archives only.** The disk browser hides unrelated files (images, videos, etc.) so folders stay focused on archives you can open and extract.
- **Quick Look preview.** Inspect text, source code, images, or binary hex dumps right inside an archive before extracting.
- **Drag and drop both ways.** Drop archives to open them, drop files/folders to compress them, or drag selected archive entries straight out to Windows Explorer.
- **Zip-Slip protection.** Every extracted path is strictly sanitized against `..`, drive letters, UNC paths, NUL bytes, Windows reserved device names, and escaping symlinks.
- **Native Windows shell integration.** Reversible per-user (HKCU) right-click menu entries (**Open with RustyRAR**, **Extract Here**, **Extract to Folder**, **Compress with RustyRAR**) plus registration inside Windows' native **Open with...** dialog.

## Supported Formats

| Format | Browse & Preview | Extract | Create | AES-256 Encryption |
| --- | :---: | :---: | :---: | :---: |
| `.zip` | Yes | Yes | Yes | Create & Extract |
| `.7z` | Yes | Yes | Yes | Create & Extract |
| `.rar` | Yes | Yes | Extract-only* | Extract |
| `.tar` | Yes | Yes | Yes | - |
| `.tar.gz` / `.tgz` | Yes | Yes | Yes | - |
| `.tar.zst` / `.tzst` | Yes | Yes | Yes | - |
| `.gz` | Yes | Yes | Yes | - |
| `.zst` | Yes | Yes | Yes | - |
| `.bz2`† | Yes | Yes | Extract-only | - |
| `.xz`† | Yes | Yes | Extract-only | - |
| `.tar.bz2` / `.tbz2` / `.tbz`† | Yes | Yes | Extract-only | - |
| `.tar.xz` / `.txz`† | Yes | Yes | Extract-only | - |
| `.iso`† | Yes | Yes | Extract-only | - |
| `.cab`† | Yes | Yes | Extract-only | - |
| `.lha` / `.lzh`† | Yes | Yes | Extract-only | - |

<sub>*RAR creation uses a proprietary format; RustyRAR cannot create .rar files and uses the bundled UnRAR library (C/C++) to extract them. Use `.7z` or `.zip` when creating archives.</sub><br>
<sub>†Read-only, and on macOS only.</sub>

## Mac App

The Mac app opens an archive in a window of its own. There you can look at files with Quick Look, search, test the archive, and drag files out to Finder. It extracts all the formats above. It makes ZIP, 7Z, TAR, TAR.GZ and TAR.ZST archives, and GZ and ZST for a single file.

It also adds a menu to Finder, much like the one that 7-Zip has on Windows. Right-click files or archives, choose **RustyRAR** and then what to do: extract, test, compress or email. Checksums are in a menu of their own, **CRC SHA**.

### What You Need

- To use the app: macOS 13 or later, on a Mac with Apple silicon or an Intel processor.
- To build it: [Rust](https://rustup.rs/), and Xcode 16 or later or its Command Line Tools. Xcode 16 needs macOS 14.5 or later, so for an older Mac, build the app on a newer one.

### Build and Install

In Terminal, go to the folder with the source code of RustyRAR and run:

```sh
macos/install.sh
```

The script builds the app, puts it in the Applications folder and turns on the Finder menu. If RustyRAR is there already, the script says so, asks it to quit, and replaces it. Other apps are not touched. To update, get the new source code and run the script again. The app does not look for updates.

`macos/install.sh uninstall` removes the app. Your settings and some copies of files can stay, and the script says where they are.

### Install from a Release

Some [releases](https://github.com/Sujalx77/Rustyrar/releases) have a file for the Mac, with a name that ends in `-macos-universal.dmg`. The files up to version 0.3.21 hold an older app that works differently from the one described here. For later versions:

1. Open the file and drag RustyRAR to Applications. If macOS asks whether to replace an older RustyRAR, quit that one first.
2. Open RustyRAR from the Applications folder. macOS will probably refuse, see [If macOS Refuses to Open the App](#if-macos-refuses-to-open-the-app).
3. Turn on the Finder menu yourself, as described next.

### Turn On the Finder Menu

`macos/install.sh` normally does this for you. After an installation from a release, or if the menu is missing:

1. Open RustyRAR and choose **Help > Set Up the Finder Menu…**. The page shows whether the menu is on.
2. Click **Open System Settings…** and turn on RustyRAR in the list.

You can also go there yourself. On macOS 15 and later, open **System Settings > General > Login Items & Extensions**. RustyRAR can be under **File Providers** or **Finder**, depending on the version of macOS. On macOS 13 and 14, open **System Settings > Privacy & Security > Extensions**.

To choose what the menu shows, open **RustyRAR > Settings…** and click **Finder Menu**. Changes count from the next time you open the menu.

### Open Archives with a Double-Click

Open **RustyRAR > Settings…**, click **File Types**, and select the types that RustyRAR should open. macOS may ask you to confirm.

To give a type back to another app, select such a file in Finder and choose **File > Get Info**. Choose the app under **Open with** and click **Change All**.

### If macOS Refuses to Open the App

This happens with an app from a release, or one that was built on another Mac. The app has no signature from a developer known to Apple, and Apple has not checked it (it is not "notarized").

Apple warns that apps like this can be harmful. Go on only if you trust the place you got the app from, or build it yourself.

1. Put RustyRAR in the Applications folder and try to open it once. Close the warning.
2. Open **System Settings > Privacy & Security** and scroll down to **Security**.
3. Click **Open Anyway**. The button is there for about an hour after you tried to open the app.
4. Confirm, and enter your login password if macOS asks for it.

A new version can need this again. Apple describes it in [Open a Mac app from an unknown developer](https://support.apple.com/guide/mac-help/open-a-mac-app-from-an-unknown-developer-mh40616/mac). The security settings of your Mac can stay as they are.

### Known Limits

See [Known limits of the Mac app](docs/mac-known-limits.md), for example if the menu is missing in iCloud Drive or your disks have the wrong icon.

## Files That Can Be Left

RustyRAR writes a new archive, or a new version of one, beside its final place and moves it there when it is complete. After an error or a cancel the unfinished file is removed. If RustyRAR or the computer stops in the middle, a hidden file with a name like **`.rustyrar-….tmp`** can stay in the folder of the archive. Its size can be that of the whole archive, and RustyRAR never removes it later.

- **After adding to an archive:** the archive is as it was before, and you can delete the file.
- **In any other case:** look inside before you delete it. It can hold the only copy of an older file of yours that was being replaced.

If you add to an archive that has a second name through a hard link, only the name that you used gets the new version.

## Desktop vs CLI

Both executables share the same Rust engine (`rustyrar-core`):

- **`rustyrar-desktop.exe`** — Visual desktop explorer, preview pane, drag-and-drop, standalone extraction box, themes (Light / Dark / Soft Gray), and built-in updater.
- **`rustyrar.exe`** — Fast terminal CLI for scripts and automation (no extra runtime when built with the MSVC toolchain; GNU-toolchain builds need `libwinpthread-1.dll`, which the installer bundles).

```powershell
rustyrar.exe list bundle.zip
rustyrar.exe create backup.zip .\folder --level maximum --password "secret"
rustyrar.exe extract bundle.7z --to-folder
rustyrar.exe extract bundle.rar --here
rustyrar.exe test bundle.zip
rustyrar.exe list old.zip --encoding shift-jis
rustyrar.exe utf8-names old.zip new.zip
```

`--level ultra` makes the smallest `.7z`, slower and with more memory; other formats treat it like `maximum`. These `create` options are for 7Z only, and what you leave out comes from the level:

| Option | Meaning |
| --- | --- |
| `--dictionary <SIZE>` | Dictionary size, from 64K to 768M |
| `--word <LENGTH>` | Word size, from 8 to 273 |
| `--solid-block <SIZE>` | How much is compressed together (e.g. 256M); 0 compresses every file on its own |
| `--no-encrypt-names` | Leave the file names readable when a password is set |

```powershell
rustyrar.exe create small.7z .\folder --level ultra
rustyrar.exe create small.7z .\folder --dictionary 128M --word 128 --solid-block 1G
```

## Workspace Layout

```text
crates/rustyrar-core   Standalone Rust archive, encryption & security engine
crates/rustyrar-cli    Standalone command-line tool (rustyrar.exe)
crates/rustyrar-ffi    C interface to the engine, for the Mac app
macos/                 Native Mac app and Finder menu, in Swift
desktop/               Tauri v2 + React + TypeScript + Tailwind + shadcn/ui + GSAP GUI
scripts/               NSIS Windows installer & HKCU context menu scripts
scripts/bench-7z.sh    Compare Ultra 7Z sizes with 7-Zip's best (needs 7z)
scripts/check-app-roundtrip.sh   macOS: check that a signed app survives ZIP, 7Z and TAR.GZ
design-system/         Color, spacing, and typography tokens
docs/                  Brand guidelines
```

## Building from Source

### macOS

`macos/install.sh` builds and installs the app, see [Mac App](#mac-app). To only build it, run
`macos/build-app.sh`, or `macos/build-app.sh --universal` for both Apple silicon and Intel. The
result is `macos/build/RustyRAR.app`. The tests need Xcode:

```sh
MACOSX_DEPLOYMENT_TARGET=13.0 cargo build --release -p rustyrar-ffi
swift test --package-path macos
```

Some tests compare with 7-Zip. They need the `7z` command from Homebrew's `p7zip` and are skipped
without it.

### Linux

The native desktop app uses eframe on Wayland or X11. It has its own Cargo
workspace. Build it from the repository root with stable Rust, a C/C++ toolchain,
pkg-config and the development files for bzip2 and xkbcommon. At runtime use
an OpenGL driver and xdg-desktop-portal with a file chooser backend (e.g.
xdg-desktop-portal-kde on Plasma). Windows Explorer integration and the Windows
installer updater are unavailable on Linux.

```sh
cargo build --release --locked --manifest-path crates/rustyrar-native/Cargo.toml
cargo build --release --locked -p rustyrar-cli
crates/rustyrar-native/target/release/rustyrar-desktop
```

For optional desktop integration, ensure `~/.local/bin` is on your desktop
session's PATH. These commands add a launcher and an **Open With** entry.

```sh
install -Dm755 crates/rustyrar-native/target/release/rustyrar-desktop ~/.local/bin/rustyrar-desktop
install -Dm755 target/release/rustyrar ~/.local/bin/rustyrar
install -Dm644 desktop/src-tauri/icons/128x128.png ~/.local/share/icons/hicolor/128x128/apps/dev.rustyrar.app.png
install -Dm644 scripts/dev.rustyrar.app.desktop ~/.local/share/applications/dev.rustyrar.app.desktop
update-desktop-database ~/.local/share/applications
```

Run the core tests and, in a graphical session, the native ZIP round-trip test.
The latter opens and closes two progress windows.

```sh
cargo test --locked -p rustyrar-core -p rustyrar-cli
cargo test --release --locked --manifest-path crates/rustyrar-native/Cargo.toml --test linux -- --ignored
```

### Windows (Tauri)

Requires Windows 10/11, Rust (stable), Node.js, and optionally NSIS 3.x for the installer:

```powershell
cd desktop
npm install
npm run build
cd ..
cargo test --workspace
cargo build --release -p rustyrar-cli -p rustyrar-desktop -p rustyrar-shell
makensis scripts\installer.nsi
```

Keep `rustyrar_shell.dll` beside `rustyrar-desktop.exe` for the dynamic
Extract to Folder menu label. The installer registers the DLL when the
Explorer context menu component is selected.

Builds made with the GNU toolchain (`x86_64-pc-windows-gnu`) may need
`libwinpthread-1.dll`. The installer script detects this and bundles the DLL.
Copy it from the `bin` folder of the MinGW toolchain you built with to
`target\release` first, or pass its full path:

```powershell
makensis "/DWINPTHREAD_DLL=C:\msys64\ucrt64\bin\libwinpthread-1.dll" scripts\installer.nsi
```

## Star History

<a href="https://www.star-history.com/?repos=sujalx77%2Frustyrar&type=date&legend=top-left">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=sujalx77/rustyrar&type=date&theme=dark&legend=top-left" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=sujalx77/rustyrar&type=date&legend=top-left" />
   <img alt="Star History Chart" src="https://api.star-history.com/chart?repos=sujalx77/rustyrar&type=date&legend=top-left" />
 </picture>
</a>

## Privacy

RustyRAR runs 100% offline with zero accounts, analytics, or telemetry. It connects online only to check `github.com/Sujalx77/Rustyrar/releases/latest` for updates (and to download the official installer when you click **Update now**). The Mac app does not check for updates and makes no connections.

## Acknowledgements

UI structure, spacing rhythm, and surface tokens are inspired by [Arke](https://github.com/Koimsurai/Arke). Built with Rust, Tauri v2, React, Tailwind CSS, shadcn/ui, GSAP, `zip`, `flate2`, `tar`, `sevenz-rust2`, `zstd`, `unrar`, and `rayon`.

## Author & License

- **Author:** [Sujalx7](https://github.com/Sujalx77)
- **License:** MIT
