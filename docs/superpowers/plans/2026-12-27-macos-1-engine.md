# RustyRAR macOS, Part 1: Engine Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make `rustyrar-core` keep files intact, match 7-Zip's best compression, read seven more formats on macOS, and expose all of it to Swift through a C interface.

**Architecture:** One new output layer (`extract_out.rs`) does every write during extraction, so conflicts, links, permissions, dates and quarantine are handled once. 7z moves from `sevenz-rust` to `sevenz-rust2`. A new `rustyrar-ffi` static library wraps the core with JSON requests and replies.

**Tech Stack:** Rust 2024, `sevenz-rust2` 0.30, `zip` 9.10, `tar` 0.4, `xattr` 1, `sha1`/`sha2`/`md-5`, the system libarchive.

**Spec:** `docs/superpowers/specs/2026-12-27-macos-native-app-design.md`. Part 2 (`2026-12-27-macos-2-app.md`) builds the app on this.

## Global Constraints

- `rustyrar-core` is the only place that reads or writes archives.
- Windows behaviour does not change except for the shared 7z improvement; permissions and symlinks apply on macOS and Linux.
- Set-user-ID, set-group-ID and sticky bits are never restored: apply `mode & 0o777`.
- Symlinks are recreated only if they stay inside the destination. Nothing is written through a link from the archive.
- Anything skipped is reported in the result.
- New formats exist on macOS only; elsewhere they return `RustyRarError::UnsupportedFormat`.
- macOS 13 or later, arm64 and x86_64.
- Existing callers (`rustyrar-cli`, `rustyrar-native`, `desktop/src-tauri`) must still compile: check with `cargo check --workspace` and `cargo check --manifest-path crates/rustyrar-native/Cargo.toml`, run in parallel.
- Tests go in one file per topic under `crates/rustyrar-core/tests/`, so they build and run in parallel.
- Work on branch `macos-native`. Local commits only; pushing needs the owner's word.

## Settled by experiment (2026-12-27)

- `sevenz-rust2` with solid blocks, files sorted by extension, dictionary = data size rounded up to a power of two, and word size 273 gives 1,887,588 bytes on the spec's test folder; 7-Zip `-mx=9` gives 1,882,653. p7zip 17.05 tests and extracts it, with and without a password.
- The ARM64 program filter saves about 3% more, but p7zip 17.05 fails with "Unsupported Method". **Do not use it.** Use the x86 filter (BCJ_X86) for x86 executables only.

## Review Focus

1. Two archive entries whose names differ only by case, or by composed/decomposed accents, land on one file on a Mac: treat the second as a conflict, never overwrite silently (Task 2).
2. A link that is safe on paper but escapes through another link (`x -> .`, then `y -> x/..`): removed and reported (Task 2).
3. An unreadable file while compressing: the job fails naming the file, and the previous archive is untouched (Task 4).
4. A read-only folder in an archive (`0o555`) containing files: contents are still extracted, then the mode is applied (Task 3).
5. A wrong password: `InvalidPassword`, and no files left behind (Task 5 for 7Z, Task 3 for ZIP).

---

### Task 1: Make the cancel test reliable

**Files:** Modify `crates/rustyrar-core/tests/archive_roundtrip.rs` (`extraction_cancel_leaves_no_partial_files`); possibly `src/progress.rs`.

- [ ] **Step 1: Confirm the cause.** Temporarily print the callback count for the TAR case. Expected: zero callbacks with `bytes_done >= 1 MiB` before `finish()`. If callbacks do arrive, stop: it is an engine bug, so fix `tar_fmt.rs` instead.
- [ ] **Step 2: Cancel deterministically.** Start the extraction on a paused `CancelToken`, on its own thread; once the output file exists or 200 ms pass, call `cancel()`, then `resume()`. Keep every existing assertion and all seven formats.
- [ ] **Step 3: Run it 20 times.** `for i in $(seq 20); do cargo test --release -p rustyrar-core --test archive_roundtrip extraction_cancel -q || break; done`. Expected: 20 passes.
- [ ] **Step 4: Commit** `test(core): make the extraction cancel test independent of timing`

### Task 2: One output layer for extraction

**Files:** Create `crates/rustyrar-core/src/extract_out.rs`, `tests/extract_out.rs`. Modify `src/lib.rs`, `src/model.rs`, `src/ops.rs`, and the one `OperationSummary` literal in `crates/rustyrar-native/src/main.rs`.

**Interfaces, produces:**

```rust
// model.rs
pub enum ConflictChoice { Replace, KeepBoth, Skip }              // serde snake_case
pub struct SkippedEntry { pub path: String, pub reason: String }  // serde camelCase
// OperationSummary gains: #[serde(default)] pub skipped: Vec<SkippedEntry>

// extract_out.rs; every method takes &self and is thread-safe (ZIP extracts in parallel)
pub type ConflictHandler<'a> = &'a (dyn Fn(&Path) -> ConflictChoice + Sync);
#[derive(Default, Clone, Copy)]
pub struct EntryMeta { pub mode: Option<u32>, pub modified: Option<SystemTime> }
pub struct Extractor<'a> { /* private */ }
impl<'a> Extractor<'a> {
    pub fn new(dest: &Path, overwrite: bool, on_conflict: Option<ConflictHandler<'a>>,
               tracker: &'a ProgressTracker, cancel: &'a CancelToken) -> Result<Self, RustyRarError>;
    pub fn dir(&self, raw: &str, meta: EntryMeta) -> Result<(), RustyRarError>;
    pub fn file(&self, raw: &str, meta: EntryMeta) -> Result<Option<OutFile<'_>>, RustyRarError>; // None = skip
    pub fn symlink(&self, raw: &str, target: &str) -> Result<(), RustyRarError>;
    pub fn hardlink(&self, raw: &str, target: &str) -> Result<(), RustyRarError>;
    pub fn finish(self, format: ArchiveFormat, volume_count: usize) -> Result<OperationSummary, RustyRarError>;
}
pub struct OutFile<'a>;  // impl Write; fn commit(self) -> Result<(), RustyRarError>

// ops.rs; extract_archive() keeps its signature and calls this with None
pub fn extract_archive_with(opts: &ExtractOptions, threads: usize, tracker: &ProgressTracker,
    cancel: &CancelToken, on_conflict: Option<ConflictHandler<'_>>) -> Result<OperationSummary, RustyRarError>;
```

**Rules:**
- Existing target: a handler decides; else `overwrite` replaces; else `AlreadyExists`. KeepBoth uses "name 2.ext", "name 3.ext".
- `OutFile` writes to a temporary file in the target folder; `commit()` renames it. Dropping it uncommitted deletes it, so cancel and errors never damage an existing file.
- `finish()` applies, in order: hardlinks, symlinks, then folder modes and dates (deepest first).
- After creating links, canonicalise each one; remove and report any that resolves outside `dest`.

- [ ] **Step 1: Write failing tests** in `tests/extract_out.rs`: `keep_both_numbers_the_new_file` (`a.txt` stays "old", `a 2.txt` is "new"); `skip_leaves_the_old_file` (listed in `skipped`); `no_handler_and_no_overwrite_is_already_exists`; `dropped_file_leaves_old_content`; `special_bits_are_not_restored` (0o4755 gives 0o755); `contained_symlink_is_created`; `escaping_symlink_is_skipped_and_reported` (`../../etc/passwd`, `/etc/passwd`); `link_escaping_through_another_link_is_removed` (`x -> .`, `y -> x/..`); `file_below_an_archive_symlink_is_not_written_through_it`; `names_differing_only_by_case_conflict` (macOS only: `A.txt`, then `a.txt`, with a KeepBoth handler, gives two files).
- [ ] **Step 2: Run** `cargo test -p rustyrar-core --test extract_out`. Expected: compile failure.
- [ ] **Step 3: Implement** as above, using `sanitize_extract_path` for every path.
- [ ] **Step 4: Run again**, plus both `cargo check` commands. Expected: pass.
- [ ] **Step 5: Commit** `feat(core): one output layer for extraction, with conflict choices`

### Task 3: Extract every format through it

**Files:** Modify `src/formats/{zip,tar,zstd,rar,sevenz}_fmt.rs`, `src/ops.rs`. Create `tests/keep_intact.rs`.

**Consumes:** `Extractor`, `EntryMeta`. Each `extract_*` function takes `&Extractor` in place of destination, overwrite, tracker and cancel.

- ZIP: `unix_mode()`; date from the extended timestamp field if present, else the DOS time read as local time; symlink entries hold the target as content.
- 7Z: Unix mode is `windows_attributes >> 16` when bit `0x8000` is set.
- TAR: header mode and mtime; link entries go to `symlink`/`hardlink`.
- RAR: mode from `file_attr` only for Unix-made archives; `stream_callback` must also call `cancel.wait_if_paused()`.

- [ ] **Step 1: Write failing tests** using archives made by the system tools `/usr/bin/tar`, `/usr/bin/zip -y` and `7z` (skip with a printed note if `7z` is missing). The fixture has `run.sh` at 0o755 dated 2020-01-01, `link -> run.sh`, and folder `ro/` at 0o555 holding `f.txt`. Tests `tar_gz_keeps_details`, `zip_keeps_details`, `sevenz_keeps_details` each assert mode 0o755, date within 2 s, `read_link == "run.sh"`, `ro/f.txt` exists and `ro` is 0o555. Add `wrong_zip_password_leaves_nothing`.
- [ ] **Step 2: Run** `cargo test -p rustyrar-core --test keep_intact`. Expected: FAIL.
- [ ] **Step 3: Implement** for each format; delete the duplicated conflict and cleanup code and `PartialFileGuard`.
- [ ] **Step 4: Run all core test files.** Expected: pass, including zip-slip and cancel tests.
- [ ] **Step 5: Commit** `feat(core): restore permissions, dates and links on extraction`

### Task 4: Store file details when creating

**Files:** Modify `src/formats/mod.rs`, `zip_fmt.rs`, `tar_fmt.rs`, `zstd_fmt.rs`. Extend `tests/keep_intact.rs`.

**Produces:** `InputItem` gains `pub kind: ItemKind`, `pub mode: Option<u32>`, `pub modified: Option<SystemTime>`; `pub enum ItemKind { File, Dir, Symlink(PathBuf) }` replaces `is_dir` (keep `fn is_dir(&self) -> bool`).

- [ ] **Step 1: Write failing tests:** `created_archives_keep_details` for ZIP, TAR, TAR.GZ, TAR.ZST (round trip; also extract with the system tool and compare); `folder_link_is_stored_as_a_link`; `ds_store_is_left_out`; `unreadable_input_names_the_file_and_keeps_the_old_archive` (mode 0o000).
- [ ] **Step 2: Run.** Expected: FAIL.
- [ ] **Step 3: Implement.** Use `symlink_metadata`, for top-level inputs too. ZIP: `unix_permissions`, `last_modified_time`, `add_symlink`. On Windows, links keep today's behaviour.
- [ ] **Step 4: Run.** Expected: PASS.
- [ ] **Step 5: Commit** `feat(core): store permissions, dates and links in new archives`

### Task 5: 7z on sevenz-rust2, with Ultra and advanced settings

**Files:** Modify `Cargo.toml`, `crates/rustyrar-core/Cargo.toml`, `src/model.rs`, `src/formats/sevenz_fmt.rs`, `crates/rustyrar-cli/src/main.rs`, every `CreateOptions` literal. Create `src/formats/sevenz_plan.rs`, `tests/sevenz.rs`, `scripts/bench-7z.sh`.

**Produces:**

```rust
CompressionLevel::Ultra   // outside 7Z it behaves as Maximum
pub struct SevenZAdvanced { pub dictionary_size: u32, pub word_size: u32,
                            pub solid_block_size: u64, pub encrypt_names: bool } // serde camelCase
// CreateOptions gains: #[serde(default)] pub advanced: Option<SevenZAdvanced>
pub fn sevenz_defaults(level: CompressionLevel, total_bytes: u64) -> SevenZAdvanced;
pub(crate) struct Block { pub items: Vec<InputItem>, pub x86_filter: bool }
pub(crate) fn plan_blocks(items: Vec<InputItem>, solid_block_size: u64) -> Vec<Block>;
```

| Level | Encoder level | Dictionary | Word | Solid block |
| --- | --- | --- | --- | --- |
| Store | Copy | - | - | one file each |
| Fast | 1 | 1 MiB | 32 | 16 MiB |
| Normal | 5 | 16 MiB | 32 | 256 MiB |
| Maximum | 9 | 64 MiB | 64 | 512 MiB |
| Ultra | 9 | 256 MiB | 273 | 1 GiB |

- Dictionaries never exceed the total size rounded up to a power of two (minimum 1 MiB), nor 1/22 of physical memory, so the encoder (about 11x the dictionary) stays under half of it.
- Use several threads only if `11 x dictionary x threads` also stays under half of memory; Ultra defaults to one.
- Sort by extension, then name. PE, ELF and Mach-O x86 files go in their own blocks with BCJ_X86.
- Folders and empty files have no stream. Links are stored as their target text with a Unix link attribute.
- `encrypt_names` defaults to true, as today.

- [ ] **Step 1: Write failing tests** in `tests/sevenz.rs`: `blocks_are_solid_and_sorted`; `dictionary_never_exceeds_the_data` (10 MB gives 16 MiB); `ultra_beats_todays_maximum_by_15_percent` on the repository's `crates/*/src` and `desktop/src`; `seven_zip_accepts_every_level` (`7z t`, each level, with and without password); `store_does_not_compress`; `encrypted_names_need_the_password_to_list`; `wrong_password_leaves_nothing`; `details_survive_7z`; `one_file_from_a_solid_block`.
- [ ] **Step 2: Run** `cargo test --release -p rustyrar-core --test sevenz`. Expected: compile failure.
- [ ] **Step 3: Implement**, replace the dependency, and update the existing `sevenz_level_maps_to_lzma2_preset` test to the table. Progress and cancel go through `TrackedReader`.
- [ ] **Step 4: Write `scripts/bench-7z.sh`.** It copies two fixed sets to a temporary folder (source: `crates/*/src`, `desktop/src` and the CLI binary; mixed: `.github/assets`, `website`, `docs`, `design-system`), runs RustyRAR Ultra and `7z a -mx=9` at the same time, prints sizes, and exits 1 if Ultra is more than 5% larger on either. Expected: exit 0 in under a minute. If it cannot pass, stop and ask the owner about bundling 7-Zip.
- [ ] **Step 5: Add to the CLI:** `--level ultra`, `--dictionary`, `--word`, `--solid-block`, `--no-encrypt-names`.
- [ ] **Step 6: Run all core tests and both checks. Commit** `feat(core): solid 7z with an Ultra level and advanced settings`

### Task 6: Quarantine

**Files:** Modify `src/extract_out.rs`, `src/ops.rs`, core `Cargo.toml` (`xattr` for macOS only). Create `tests/quarantine.rs` (macOS only).

**Produces:** `Extractor::with_quarantine(self, value: Option<Vec<u8>>) -> Self`. `extract_archive_with` reads `com.apple.quarantine` from the archive (first volume) and applies it to each file before `commit()`, and to folders.

- [ ] **Step 1: Failing tests:** `extracted_files_inherit_quarantine` (set `0083;00000000;Test;` on a ZIP; file and folder carry the same value); `no_mark_means_no_mark`.
- [ ] **Step 2: Run, implement, run.** Expected: FAIL, then PASS.
- [ ] **Step 3: Commit** `feat(core): pass the quarantine mark on to extracted files`

### Task 7: More formats through the system libarchive

**Files:** Create `src/formats/libarchive_fmt.rs`, `tests/more_formats.rs`. Modify `src/model.rs`, `src/detect.rs`, `src/ops.rs`, `src/formats/mod.rs`, core `Cargo.toml`.

**Produces:** `ArchiveFormat::{Bz2, Xz, TarBz2, TarXz, Iso, Cab, Lha}` with labels `BZ2, XZ, TAR.BZ2, TAR.XZ, ISO, CAB, LHA`, all `supports_create() == false`; and `list`, `extract`, `test`, `preview` taking the same arguments as `tar_fmt`'s.

- Hand-declared `extern "C"` functions with `#[link(name = "archive")]`, all in this file. Enable only the seven formats and their filters, never `support_filter_all` (it can start external programs).
- Detection by magic first: `BZh`; `FD 37 7A 58 5A 00`; `MSCF`; `-lh?-` or `-lz?-` at offset 2; `CD001` at offset 32769. Then extensions `bz2 xz tbz tbz2 txz iso cab lha lzh`. Split volumes are not supported for these.
- Add the new suffixes to `archive_folder_stem`.
- A single-stream BZ2 or XZ has one entry, named after the archive without its suffix.

- [ ] **Step 1: Failing tests:** fixtures made with `bzip2`, `tar cjf`, `tar cJf` and `hdiutil makehybrid -iso -joliet`; small CAB and LHA files committed under `tests/fixtures/`, with a note of how they were made. If no tool here can make them, take them from libarchive's own test data and record its licence. Per format: `lists_`, `extracts_`, `tests_`; plus `malicious_tar_xz_cannot_escape`, `cancel_leaves_nothing` and `truncated_archive_is_an_error`.
- [ ] **Step 2: Run, implement, run.** Expected: FAIL, then PASS.
- [ ] **Step 3: Check that non-macOS code still type-checks:** `cargo check -p rustyrar-core --target x86_64-unknown-linux-gnu`. If a C dependency blocks this on the Mac, say so in the commit message and leave it to CI.
- [ ] **Step 4: Commit** `feat(core): read BZ2, XZ, ISO, CAB and LHA on macOS`

### Task 8: Checksums and single-entry extraction

**Files:** Create `src/checksum.rs`, `tests/checksum.rs`. Modify `src/ops.rs`, `src/lib.rs`, core `Cargo.toml`.

**Produces:**

```rust
pub enum ChecksumKind { Crc32, Md5, Sha1, Sha256, Sha512 }   // serde snake_case
pub struct FileChecksums { pub path: PathBuf, pub size: u64, pub values: Vec<(ChecksumKind, String)> }
pub fn checksum_files(paths: &[PathBuf], kinds: &[ChecksumKind], tracker: &ProgressTracker,
                      cancel: &CancelToken) -> Result<Vec<FileChecksums>, RustyRarError>;
/// Extracts one entry into `dir`, with quarantine, and returns its path.
pub fn extract_entry_to(archive: &Path, entry: &str, password: Option<&str>, dir: &Path,
                        tracker: &ProgressTracker, cancel: &CancelToken) -> Result<PathBuf, RustyRarError>;
```

Hex is lowercase, except CRC-32 in uppercase as 7-Zip shows it. Folders are walked; links are not followed.

- [ ] **Step 1: Failing tests:** for `abc`: CRC-32 `352441C2`, MD5 `900150983cd24fb0d6963f7d28e17f72`, SHA-1 `a9993e364706816aba3e25717850c26c9cd0d89d`, SHA-256 `ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad`, and SHA-512 equal to `shasum -a 512`; `folder_lists_every_file`; `single_entry_keeps_details` for each format.
- [ ] **Step 2: Run, implement, run. Commit** `feat(core): checksums and single-entry extraction`

### Task 9: C interface

**Files:** Create `crates/rustyrar-ffi/{Cargo.toml,src/lib.rs,include/rustyrar.h,tests/ffi.rs}`. Modify the workspace `Cargo.toml`.

**Produces** (`crate-type = ["staticlib", "rlib"]`):

```c
typedef struct rr_job rr_job;
typedef void (*rr_progress_cb)(void *ctx, const char *event_json);
typedef int32_t (*rr_conflict_cb)(void *ctx, const char *path); /* 0 replace, 1 keep both, 2 skip */
rr_job *rr_job_new(void);
void rr_job_cancel(rr_job *);
void rr_job_set_paused(rr_job *, bool);
void rr_job_free(rr_job *);
char *rr_call(const char *op, const char *request_json, rr_job *, rr_progress_cb, rr_conflict_cb, void *ctx);
void rr_string_free(char *);
```

- `rr_call` blocks and may run on any thread; callbacks arrive on a worker thread and may be NULL.
- Reply: `{"ok": <result>}` or `{"error": {"code": "...", "message": "..."}}`. Codes: `password_required`, `invalid_password`, `cancelled`, `already_exists`, `unsupported`, `unsafe_path`, `io`, `invalid_request`, `internal`.
- Every entry point uses `catch_unwind`; a panic becomes `internal`.

| op | Request | ok |
| --- | --- | --- |
| `list` | `{path, password?}` | `ArchiveListing` plus `zipBombRatio?` |
| `extract` | `ExtractOptions` | `OperationSummary` |
| `create` | `CreateOptions` | `OperationSummary` |
| `test` | `{path, password?}` | `TestSummary` |
| `extract_entry` | `{path, entry, password?, dir}` | `{path}` |
| `checksum` | `{paths, kinds}` | `[FileChecksums]` |
| `sevenz_defaults` | `{level, totalBytes}` | `SevenZAdvanced` |
| `destination` | `{path, target}` | `{path}` |

- [ ] **Step 1: Failing tests** through the C functions: `list_round_trip`; `wrong_password_code`; `bad_json_is_invalid_request`; `null_arguments_do_not_crash`; `cancel_from_another_thread`; `conflict_callback_is_used`; `panic_becomes_internal` (through a test-only op `__panic`).
- [ ] **Step 2: Run, implement, run.** `cargo test -p rustyrar-ffi`. Expected: FAIL, then PASS.
- [ ] **Step 3: Check both architectures:** `cargo build --release -p rustyrar-ffi --target` with `aarch64-apple-darwin` and `x86_64-apple-darwin`. Expected: two `librustyrar_ffi.a` files. If the x86_64 link misses the zstd assembly, reuse the workaround in `macos/build-app.sh`.
- [ ] **Step 4: Commit** `feat(ffi): C interface for the macOS app`

### Task 10: A real app survives the trip

**Files:** Create `scripts/check-app-roundtrip.sh`.

- [ ] **Step 1: Write the script.** It picks an app under 50 MB from `/Applications` or `/System/Applications/Utilities` whose bundle contains a symlink and passes `codesign --verify --deep --strict`, then compresses and extracts it with the CLI as ZIP, 7Z and TAR.GZ in parallel, in a temporary folder. For each it requires `codesign --verify --deep --strict` to pass and `diff -r` to be empty.
- [ ] **Step 2: Run it.** Expected: three passes. If signatures live in extended attributes, note the app and choose another; the spec leaves those out.
- [ ] **Step 3: Update README** (formats, Ultra, new CLI options). **Commit** `test: check that Mac apps survive a round trip`
