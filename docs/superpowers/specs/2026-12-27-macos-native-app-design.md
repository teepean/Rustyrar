# RustyRAR for macOS: native app design

Status: approved by the owner on 2026-12-27

## Intent

The owner of this fork uses Unzip One on a Mac and finds it severely lacking. They want RustyRAR as a
real Mac app with Finder integration that can replace it. They have not said which parts of Unzip One
fall short, so nothing here claims to answer a specific complaint.

## Decided by the owner

- A **new native Mac window** (option A) on top of the existing Rust engine.
- The feature list under "What it does", approved in conversation.
- **Finder integration follows 7-Zip's Windows shell integration** (https://www.7-zip.org/).
- **The user chooses in Settings which Finder menu items appear.**
- **7z compression, including an option for maximum 7-Zip settings.**
- The guidelines in https://github.com/dickwu/apple-design-skill are a design reference.

Items marked *(call)* are the designer's choices and open to correction.

## Where the project stands (checked 2026-12-27)

- `macos/build-app.sh` builds an ad-hoc signed `RustyRAR.app` with a Finder Sync extension. It has been
  built, but not launched or tried in Finder.
- The current window (`crates/rustyrar-native`, egui) draws a Windows 11-style interface, with no app
  menus of its own and no VoiceOver support found.
- The Finder menu text is hard-coded in Traditional Chinese. "Compress" ignores the suggested output
  name and opens a dialog. Extracting several archives starts them all at once, sharing one progress
  state and one cancel token. A `+` in a path is decoded as a space.
- The engine reads and writes ZIP, 7Z, TAR, TAR.GZ, TAR.ZST, GZ and ZST, and reads RAR.
- 28 of 29 core and CLI tests pass. `extraction_cancel_leaves_no_partial_files` fails for TAR.
- **The engine loses file details.** Tested with ZIP, 7Z and TAR.GZ: executable permission and modification
  dates are not restored, and symlinks are stored as copies. Extracting a normal TAR.GZ silently drops its
  symlinks. A link to a folder makes ZIP and TAR.GZ creation fail; 7Z reports success but stores it as a
  file. Mac apps inside archives would come out broken.
- No Apple code-signing identity is installed.

## What it does

### Finder right-click menu

**Modelled on 7-Zip's Windows Explorer menu (owner's decision):** same commands, order and behaviour, with
Mac wording. In the Mac's language, falling back to English. Items that do not apply are hidden.

    RustyRAR ▸                              CRC SHA ▸
      Open Archive                            CRC-32
      Extract Files...                        MD5
      Extract Here                            SHA-1
      Extract to "holiday/"                   SHA-256
      Test Archive                            SHA-512
      ─────────────────                       All
      Add to Archive...
      Compress and Email...
      Add to "holiday.7z"
      Compress to "holiday.7z" and Email
      Add to "holiday.zip"
      Compress to "holiday.zip" and Email

- The first group appears when every selected item is an archive; Open Archive needs exactly one. For
  several archives, the folder item reads Extract to "*/" and gives each archive its own folder.
- The second group appears for any files or folders, archives included, as in 7-Zip.
- **Extract Files...** asks for the destination, what to do with existing files, and a password.
- **Add to Archive...** opens the full compress sheet.
- **Add to "name.7z" / "name.zip"** creates the file straight away beside the originals, at the Normal
  level. The name comes from the single item, or from the parent folder for several items.
- **Email** items create the archive in a temporary folder and open a new message in the default mail app
  with it attached. Nothing is sent automatically. If the default mail app cannot take an attachment (webmail, for
  example), RustyRAR says so and shows the finished archive in Finder instead. *(call)*
- **CRC SHA** is a separate menu, as in 7-Zip. It shows the checksums in a window with a Copy button.
- Which items appear is chosen in Settings (see "Finder settings").

Differences from 7-Zip *(calls)*: if "name.7z" exists, 7-Zip adds to it; the engine cannot update archives,
so RustyRAR makes "name 2.7z". The "Open archive as type" submenu is left out, since the type is detected.
Windows' right-button drag menu has no Finder equivalent.

Finder jobs show a small progress window with Pause and Cancel, not the main window. Several archives
become a queue that runs one at a time.

### Main window

Double-clicking an archive opens it in its own window, titled with the archive's name.

    ● ● ●  ‹ ›  holiday.zip         [Extract ▾] [Add] [Test]  🔍 Search
    ────────────────────────────────────────────────────────────────────
     Name                         Size       Modified
     ▸ 📁 Photos                  —          12 Dec 2026
       📄 notes.txt               4 KB       10 Dec 2026
    ────────────────────────────────────────────────────────────────────
     128 items, 240 MB

- Sortable columns, multiple selection, search across the whole archive.
- Space previews the selected file with Quick Look. Double-clicking a file opens a temporary copy.
- Drag files or folders out to Finder; they are extracted on drop.
- Drop an archive on the app to open it. Drop other files to start a new archive.
- **Add** starts a new archive. It does not modify the open one: the engine cannot do that today, and
  adding it is out of scope. *(call)*
- Password, low disk space, very large extraction and zip bomb questions appear as sheets.
- With no archive open, the window offers Open and a drop area.

### Compress sheet

- Format: ZIP, 7Z, TAR, TAR.GZ, TAR.ZST. Single-file GZ and ZST only when one file is selected.
- Level: Store, Fast, Normal, Maximum, and for 7Z only, **Ultra (smallest file)**.
- Password (ZIP and 7Z), split size, and output name and folder.
- An Advanced section for 7Z, as in 7-Zip's own window: dictionary size, word size, solid block size, number of
  threads, and encrypting file names. Choosing a level fills these in. *(call)*
- Ultra shows a short note that it is slower and needs more memory.
- RAR creation through an external `rar` program is not offered in the Mac app. *(call)*

### 7z maximum compression

Measured on an 8.3 MB folder of 324 files (mostly source code plus one binary):

| Writer | Size | Peak memory |
| --- | --- | --- |
| RustyRAR Normal | 2,346,804 | 106 MB |
| RustyRAR Maximum | 2,338,221 | 731 MB |
| 7-Zip (p7zip 17.05) `-mx=9` | 1,882,653 | 99 MB |
| 7-Zip `-mx=9 -md=256m -mfb=273 -ms=on` | 1,879,941 | 99 MB |

The archives explain most of the gap: RustyRAR compresses every file separately (324 blocks, not solid).
7-Zip groups files into solid blocks and applies a filter for program code (BCJ).

- Ultra uses LZMA2 with solid blocks, files sorted by type, the largest useful dictionary (up to 256 MB,
  never larger than the data needs), the longest match length (273), and a program-code filter where the
  7z library supports it.
- Normal and Maximum also become solid for 7Z, because that is where most of the saving is. *(call)*
- **Pass mark:** on a fixed test set recorded by a script in the repository (recreating the mix above, plus
  one set of mixed documents and images), with 7-Zip measured again on it, Ultra is within 5% of 7-Zip `-mx=9`, and real 7-Zip can test and
  extract the result, with and without a password.
- Trade-off: pulling one file out of a solid archive means reading the files before it in its block, so
  blocks are capped in size.
- Ultra is also available in the command-line tool.

### More formats, for extraction

BZ2, XZ, TAR.BZ2, TAR.XZ, ISO, CAB and LHA/LZH, read through the libarchive that macOS ships. *(call)*
Path safety, cancel, overwrite and zip bomb checks apply exactly as for existing formats. On Windows and
Linux these formats keep reporting "unsupported".

### Keeping files intact *(calls)*

- Compressing and extracting preserve symlinks, permissions and modification dates, in every format that
  can hold them. Set-user-ID and similar special bits are never restored.
- Symlinks are recreated only if they stay inside the destination folder. Others are skipped and reported,
  and nothing is ever written through a link from the archive.
- Anything skipped is shown in the result. No silent losses.
- Files extracted from a downloaded archive inherit its quarantine mark, so macOS still checks them on first
  open. This covers extraction, drag out, Quick Look and temporary copies.
- `.DS_Store` files are left out of new archives, and `__MACOSX` data is hidden when reading them. Finder
  tags and other extended attributes are not stored.
- Permissions and symlinks apply on macOS and Linux; Windows behaviour does not change.

### Settings, menus and appearance

- Settings: make RustyRAR the default for chosen archive types; Finder menu status with a button to the
  right System Settings page; default format and level; what to do after extracting (nothing, or show in
  Finder). It never moves the original archive to the Trash.
- **Finder settings**, a page of its own like 7-Zip's options window:

      Finder menu:  On                      [Open System Settings...]
      [x] Show items in a RustyRAR submenu
      [x] Show icons in the menu
      Items in the menu:              [Select All] [Restore Defaults]
        [x] Open Archive              [x] Add to Archive...
        [x] Extract Files...          [x] Add to "name.7z"
        [x] Extract Here              [x] Add to "name.zip"
        [x] Extract to "name/"        [x] Compress and Email...
        [x] Test Archive              [x] Compress to "name.7z" and Email
        [x] CRC SHA                   [x] Compress to "name.zip" and Email

  Everything is on by default *(call)*. Changes apply the next time the menu opens, without restarting
  Finder. A group with no items left disappears, along with its separator. macOS alone controls whether
  the extension itself is on, so that line shows the state and links to System Settings.
- Standard menu bar, with every toolbar command also in a menu and standard shortcuts.
- System font, colours and controls, following light, dark and accent settings. Sharp icon at all sizes,
  redrawn from the existing logo.
- Interface text in English at first, plus the languages already translated in the Rust app where the
  same phrases exist. *(call)*

### Installing and updating

A script builds the app and copies it to /Applications. Before replacing an existing RustyRAR.app there,
it says so. Unzip One is left for the owner to remove. Updates are manual.

## Goals

- Everyday archive work never needs Unzip One for the formats listed here.
- Finder actions work without opening the main window.
- The app passes a review against the reference guidelines, including VoiceOver and keyboard-only use.

## Non-goals

- Mac App Store, notarization or a paid certificate. Other people's Macs will show security warnings.
- Editing existing archives, creating RAR, automatic updates.
- Every format Unzip One lists. SIT, ACE, ARJ and others stay unsupported.
- Changing how the Windows and Linux apps look or work, beyond the shared engine improvements (7z and, on
  Linux, keeping files intact).

## Anti-goals

- A window that only imitates a Mac app.
- A Finder menu offering actions that then fail.
- Losing data: no silent overwriting, no dropped links or permissions, and no deleting source files.

## Approaches considered

- **A. Native SwiftUI/AppKit window over the Rust engine (picked).** Real Mac controls, VoiceOver, Quick
  Look and dragging. More work, and a second interface to maintain. Picked because the aim is to replace
  a Mac app that disappoints.
- **B. Polish the existing egui window.** Less work and closer to the original project, but it stays an
  imitation, and accessibility and dragging need custom work.
- For 7z Ultra, bundling the 7-Zip program was considered. It would match 7-Zip by definition, but adds a
  second engine with its own licence, progress and cancel handling. It is the fallback if the pass mark
  cannot be met; ask the owner before switching to it.

## Constraints and how it fits together *(calls)*

- New Swift code under `macos/`. A new small Rust crate exposes `rustyrar-core` to Swift through a C
  interface: list, extract, create, test, preview, pause, cancel and progress. Panics must not cross it.
- `rustyrar-core` stays the only place that reads or writes archives.
- macOS 13 or later, Apple silicon and Intel. The new app replaces the egui one in the Mac bundle and
  release job; the egui app stays for Windows and Linux.
- Keep the bundle identifier `dev.rustyrar.native`.
- The engine needs additions for this: a choice per existing file (today it is only overwrite or fail), pause
  inside RAR extraction, and extracting one entry to a temporary folder for Quick Look and double-click.
- Also new in the engine: the Advanced 7Z options, checksums (only CRC-32 exists today), and their place in
  the C interface.
- The macOS SDK has no libarchive headers, so the few functions used are declared by hand.
- Overwriting: Finder and window extractions ask Replace, Keep Both or Skip when files already exist.
- The `rustyrar://` address can be opened by any app or web page. Requests that do not come from the
  app's own Finder extension must be confirmed by the user before anything is read or written.

## Risks

1. **Settled 2026-12-27:** macOS 27.3 loads an ad-hoc signed Finder extension and Finder calls it. The menu
   itself has not been tried with a real right-click yet; that is an early gate in the plan.
2. **Settled 2026-12-27:** `sevenz-rust2` reached 1,887,588 bytes on the test folder, 0.3% above 7-Zip
   `-mx=9`, and 7-Zip accepts the result. The ARM64 program filter is not used: p7zip 17.05 cannot read it.
3. **Settled 2026-12-27:** the sandboxed extension can read the app's settings.
4. Rebuilding an ad-hoc signed app can make macOS ask again for folder access.

## Testing

- Rust tests for each new format, 7z Ultra, and the C interface. Real 7-Zip checks the 7z output.
- Fix the failing TAR cancel test. Likely cause: progress is reported at most every 60 ms, and a plain TAR
  can finish before the first report, so the cancel comes too late. Confirm before changing it.
- Round trips of a real `.app` bundle: it must still launch and pass `codesign --verify` afterwards.
- Swift tests for the job queue, naming, and request parsing (including `+`, spaces and non-Latin names).
- A manual pass in Finder: every menu item, switching items on and off in Settings, several archives, drag out, double-click, passwords.
- Test suites run in parallel parts to keep them quick.

## Left to the builder

Exact layout and wording, the shape of the C interface, how the extension is recognised, the build system
for the Swift code, solid block size, and icon details.
