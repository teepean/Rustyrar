/*
 * The C interface of the RustyRAR engine, for the macOS app.
 *
 * One function does everything: rr_call() takes the name of an operation and a request in JSON,
 * and returns a reply in JSON. It blocks until the work is done, so call it from a background
 * thread. rr_call_checked() is the same with one more callback. What is said here about rr_call()
 * is true for both.
 *
 * On macOS, link with -larchive -lc++ -liconv -framework CoreFoundation as well. For Swift there is
 * a module map beside this file, with the module CRustyRAR.
 *
 *
 * STRINGS
 *
 * All strings are UTF-8 and end with a zero byte.
 *
 * - The caller owns the strings that it passes in. They are only read during the call.
 * - The caller owns the reply, and frees it with rr_string_free(), not with free().
 * - A string given to a callback is valid only until the callback returns. Copy it to keep it.
 *
 * A path that is not valid UTF-8 has the replacement character U+FFFD in replies, in events and
 * for the callbacks, so it does not lead to the file.
 *
 *
 * JOBS AND THREADS
 *
 * - A job lets other threads pause and cancel a call. Make one with rr_job_new() and free it with
 *   rr_job_free(). It must not be freed while a call uses it.
 * - rr_job_cancel() and rr_job_set_paused() may be called from any thread while rr_call() runs,
 *   and from its callbacks.
 * - A job is for one call at a time. A second one gets the error `invalid_request`. Calls with
 *   different jobs, or without one, can run at the same time.
 * - A cancelled job stays cancelled, and every later call with it gives `cancelled`. Make a new
 *   job for each task. A job that is only paused can be used again, and is still paused.
 * - A cancelled or failed extraction removes what it has made, and puts back the files that links had
 *   replaced. If one cannot go back, the error has `leftFiles`, see below. A cancelled or failed creation
 *   leaves an older archive as it was, also one that is split into volumes.
 * - After a cancelled creation of a ZST, the memory of the encoder is released only when its threads
 *   have finished their current part, so several quick cancels in a row can use more memory for a
 *   while.
 * - `sevenz_defaults` and `destination` look at the job only when they start. All others can be paused
 *   and cancelled at any time, also `list`.
 *
 *
 * CALLBACKS
 *
 * - They are called on other threads than the one in rr_call(). They must not wait for that
 *   thread, and must not throw or jump out.
 * - The one for progress can run at the same time as one of the others. None runs twice at the same
 *   time, and the ones for conflicts and for replacing never run together.
 * - None is called after rr_call() has returned. It waits for one that is still running.
 *
 *
 * REPLIES
 *
 *   {"ok": <result>}
 *   {"error": {"code": "invalid_password", "message": "incorrect password for encrypted archive"}}
 *
 * An error of `extract` or `extract_entry`, whatever its code is, can also have `leftFiles`. It is there
 * only if files of the user that a link was to replace could not go back to their names, because
 * another file has the name or the folder cannot be written to. Always tell the user, also if the code
 * is `cancelled`. `path` is where a file was, and `now` where it is: beside that with a number, or with
 * a hidden name (.rustyrar-XXXXXX.tmp) if that was not possible either. If `now` is null, an empty file
 * of the extraction may be left at `path`. The message names the first 20 of them too. After a success
 * they are in `skipped` instead, and `reason` there tells both names. So is a file that a link has
 * replaced and that could not be deleted: it still takes space under its hidden name.
 *
 *   left files reply: {"error": {"code": "cancelled", "message": "operation cancelled by user (the old '/tmp/out/a' is now '/tmp/out/a 2': another file has its name)", "leftFiles": [{"path": "/tmp/out/a", "now": "/tmp/out/a 2", "reason": "another file has its name"}]}}
 *
 * The message is in English, for the user or a log, and never has a password in it. The codes:
 *
 *   password_required  The archive is encrypted, and no password was given.
 *   invalid_password   The password is wrong, and another one can help. It is `damaged` if other
 *                      entries in the same request have proved the password: then this one is damaged,
 *                      or has another password, and can be asked for alone. An entry that was not
 *                      asked for never counts. So for one entry with another password than the rest,
 *                      `extract`, `extract_entry` and a preview give `invalid_password`, and `test`
 *                      or extracting everything gives `damaged`.
 *                      A damaged entry can look like a wrong password: a RAR of the older format, a
 *                      ZIP with the old encryption and a 7Z do not store whether a password is right.
 *                      A ZIP with AES and a RAR 5 do. If their password is right and the content is
 *                      not, it is always `damaged`. So it is in an older RAR and a 7Z with encrypted
 *                      names: reading the names has proved the password, also for a preview or one
 *                      entry that is asked for alone.
 *                      Limits: a proof takes 8 bytes of content, and after a refusal at most 32 MiB
 *                      are read to look for it. In a ZIP every requested entry is asked, but
 *                      after 8 that opened and whose content was then wrong, no more content is
 *                      read, and only that can prove the password. In a RAR and a 7Z each refusal
 *                      costs a key and the reading, so the search ends after 8 of them. The smallest
 *                      entries come first, and then the order of the archive. If the limit of 8 is
 *                      reached before an entry proves the password, the answer is
 *                      `invalid_password`, as it is without a proof. Then another password or
 *                      fewer entries can help.
 *                      A wrong password gives `damaged` only by a chance that nothing else in the
 *                      request can correct. One wrong password in 65536 opens an entry of a ZIP with
 *                      AES, whose content then looks damaged. If other requested entries refuse the
 *                      password, it is `invalid_password` all the same, but not for a preview or for
 *                      that entry alone. The first of the encrypted names of an older RAR is accepted
 *                      as rarely, and what follows looks damaged. A RAR 5 entry without the value
 *                      that checks its password, which RAR itself writes, is always `damaged` with a
 *                      wrong one.
 *   cancelled          The job was cancelled.
 *   already_exists     A file is in the way, `overwrite` is false and nobody could be asked. For
 *                      `create` it can also be a volume of an older archive.
 *   unsupported        The format, or something that the archive uses, is not supported, or it
 *                      needs too much memory. The archive itself can be fine.
 *   unsafe_path        An entry would be written outside of the destination.
 *   damaged            The content of the archive is broken. If the last volume of an archive that is
 *                      split into .001, .002 and so on is missing, the archive just ends too early. Then
 *                      the message names that volume, unless the sizes of the others do not show it.
 *                      `test` also gives this for a RAR 5 whose last record is missing, such as after
 *                      an interrupted download. Other operations: see `extract`. This cannot be
 *                      noticed in older RAR formats, where that record is optional, and if the names
 *                      are encrypted. Then a RAR that ends between two entries can look complete.
 *   io                 A problem with a disk or file: no space, no permission, a file that is not
 *                      found or cannot be read. Also when the next .partN.rar of a RAR is missing.
 *   invalid_request    The operation or the request is wrong, or it names something that does not
 *                      exist: an entry or an input. Also when the first volume of a split archive or
 *                      one between others is missing, or if the password for a RAR has a zero byte.
 *                      For `create`, also when something has to be moved first.
 *   internal           Anything else: an entry that cannot be extracted alone, or a bug. The message
 *                      tells which. After a bug, stderr has its place in the source, but no data.
 *
 *
 * OPERATIONS
 *
 * Fields with a `?` can be left out or null, and all others are required. Fields that are not known
 * are ignored. An empty password is none. Sizes are in bytes. A `format` is one of "zip", "seven_z",
 * "rar", "tar", "tar_gz", "tar_zst", "gz", "zst", "bz2", "xz", "tar_bz2", "tar_xz", "iso", "cab" and
 * "lha". New archives can have the first of these except "rar", up to "zst".
 *
 * list: what is in an archive.
 *   {path, password?}
 *   In the reply, `compressedSize`, `ratio`, `modified`, `method` and `crc32` of an entry can be null.
 *   `modified` has no time zone.
 *   `sizeUnknown` is true if the archive does not tell the size of an entry reliably, as in every GZ
 *   and BZ2, and in some ZST and XZ. Then `size` means nothing, and `ratio` is null. `sizesIncomplete`
 *   is true if there is any such entry. `totalUncompressed` has their `size` in it too, so to show "at
 *   least" so much, add up the sizes that are known.
 *   `linkKind` is there only for links: "symbolic" (also a junction of Windows) or "hard". `linkTarget`
 *   is where the link leads, as the archive says, which can be anywhere: it is only a text to show. It
 *   is left out if it is not known, for example without the password, if it is very long, or if too
 *   much would have to be unpacked for it or for all links together.
 *   `unsafeEntries` has the paths, as they are in the archive, of entries that would lead outside of
 *   the destination, such as "../b.txt" or "/b.txt". They are not in `entries` and not in the counts
 *   and sums. As long as there is one, `extract`, `extract_entry` and `test` refuse the archive with
 *   `unsafe_path`. There are at most 1000 paths, and one of more than 1024 bytes has "…" instead of
 *   its middle. `unsafeEntryCount` is the number of all.
 *   `nameEncoding` is there only for a ZIP with names that are not marked as UTF-8. It is the encoding
 *   that was detected from them, such as "shift-jis".
 *   `zipBombRatio` is there only if the archive unpacks to so much more than its size that the user
 *   should be warned. Entries with an unknown size do not count, but a ZST can state a size that could
 *   not be confirmed, and that one does.
 *
 *   list request: {"path": "/tmp/a.zip", "password": "secret"}
 *   list reply: {"ok": {"archivePath": "/tmp/a.zip", "format": "zip", "formatLabel": "ZIP", "archiveSize": 450, "volumeCount": 1, "totalUncompressed": 10, "sizesIncomplete": false, "totalCompressed": 12, "entryCount": 2, "folderCount": 0, "hasEncryptedEntries": false, "entries": [{"path": "d/a.txt", "name": "a.txt", "parent": "d", "isDir": false, "size": 5, "sizeUnknown": false, "compressedSize": 7, "ratio": -40.0, "modified": "2026-12-27 10:00:00", "encrypted": false, "method": "Deflated", "crc32": 907060870}, {"path": "d/link", "name": "link", "parent": "d", "isDir": false, "size": 5, "sizeUnknown": false, "compressedSize": 5, "ratio": 0.0, "modified": "2026-12-27 10:00:00", "encrypted": false, "method": "Stored", "crc32": 3253467066, "linkKind": "symbolic", "linkTarget": "a.txt"}], "unsafeEntries": ["../b.txt"], "unsafeEntryCount": 1, "zipBombRatio": 1000}}
 *
 * extract: an archive, or the entries that are selected.
 *   {archivePath, target, password?, selectedEntries, overwrite}
 *   `target` is {"mode": "here"} for the folder of the archive, {"mode": "to_folder"} for a folder
 *   there with the name of the archive, or {"mode": "custom", "path": "/a/folder"}.
 *   `selectedEntries` has paths as `list` gives them. A folder comes with all that is in it, and an
 *   empty list means everything.
 *   `overwrite` is only used without the callback for conflicts.
 *   A file is replaced when the new one is complete, and by a link only after all other entries. That
 *   can be long after the answer that allowed it, see rr_replace_cb.
 *   If a file is kept, but its name is so long that no number fits for the new one, the new one is
 *   left out and is in `skipped`.
 *   A file that the archive is read from, also another volume or a link that leads to one, is never
 *   replaced, whoever allows it. The new file gets a number, and `skipped` tells it.
 *   Two entries can have one name here, such as "A.txt" and "a.txt" on a disk that ignores case. If
 *   nobody is asked, both are kept, whatever `overwrite` is, and `skipped` tells the number of the
 *   second one. That is no `already_exists`.
 *   Permissions from the archive are limited by the umask of the process.
 *   If any volume has the mark of a download (com.apple.quarantine), all that is extracted gets it.
 *   `unmarkedFiles` is there only if some files could not get it, and is their number. `skipped` has
 *   a note about it then.
 *   In the reply, `skipped` has everything that was left out or altered. It also has notes about the
 *   whole archive, with the name of the archive as `path`, see `test`. If a RAR 5 ends too early,
 *   what is there is extracted, and `skipped` has the name of the archive with that reason. But if
 *   something in `selectedEntries` is not there then, the error is `damaged`. `extract_entry` does
 *   the same, and `list` does not tell.
 *
 *   extract request: {"archivePath": "/tmp/a.zip", "target": {"mode": "custom", "path": "/tmp/out"}, "password": null, "selectedEntries": ["d/a.txt"], "overwrite": false}
 *   extract reply: {"ok": {"outputPath": "/tmp/out", "format": "zip", "filesProcessed": 1, "bytesProcessed": 5, "elapsedMs": 12, "averageSpeedMbS": 0.4, "volumeCount": 1, "skipped": [{"path": "d/link", "reason": "link to '/etc' leads outside the destination"}]}}
 *
 * create: a new archive.
 *   {inputs, outputPath, format, level, password?, threads, volumeSize?, advanced?, overwrite?}
 *   Two folders in `inputs` with the same name become one in the archive. Two files with the same
 *   name in the archive, or a file and a folder, are an `invalid_request` that names both.
 *   `level` is "store", "fast", "normal", "maximum" or "ultra". `threads` 0 chooses the number.
 *   `password` is for "zip" and "seven_z". `volumeSize` splits the archive into files of that size,
 *   at least 4096. `advanced` is for "seven_z", see `sevenz_defaults`, and without it the level
 *   decides.
 *   `overwrite` is true if it is left out, and then an older archive is replaced. This happens only
 *   when the new one is complete, so there must be room for both. The volumes of an older archive
 *   get hidden names first (.rustyrar-old.001.XXXXXX and so on), and are removed at the end. If the
 *   program crashes in that moment, they are still there. If some cannot be removed, `skipped` has
 *   the name of the new archive, with a reason that names them.
 *   Only .001 and what follows without a gap is replaced. Anything else with the name of a volume,
 *   such as .005 without .004, a folder, or "report.2024" for the new archive "report", can be
 *   something of its own. But it would look like a part of the new archive or be in its way, so this
 *   is an `invalid_request` that names it, before the work or when the archive is put in place. It
 *   has to be moved first.
 *   With false, a name that is taken gives `already_exists`, and what is there stays as it is. For an
 *   archive that is split, every .001, .002 and so on with this name counts, also those beyond the
 *   new archive, as they would look like a part of it. The names are looked at when the work starts,
 *   and again when the archive is put in place, so one that is taken meanwhile is safe too. Only on
 *   disks that cannot rename a file without replacing another (exFAT, FAT32, many on a network) a
 *   short gap is left: there an empty file takes the name first, and what another program writes to
 *   it just before it is replaced is lost. If it is not clear whose empty file it is, the error is
 *   `io`, and the file can be left there.
 *   If a split archive cannot be put in place, the message also names files that could not be
 *   removed or put back.
 *   With `volumeSize`, "a.7z" and "a.7z.001" as `outputPath` mean the same: a .001 at the end is taken
 *   off, and the volumes are a.7z.001, a.7z.002 and so on. A file a.7z does not matter then.
 *   In the reply, `outputPath` is the archive, or its first volume, such as a.7z.001, and `skipped`
 *   has everything that was left out or altered.
 *   It also has a note about every link that is stored, but leads to something that is not in the
 *   archive.
 *
 *   create request: {"inputs": ["/tmp/d"], "outputPath": "/tmp/a.7z", "format": "seven_z", "level": "normal", "password": "secret", "threads": 0, "volumeSize": null, "advanced": {"dictionarySize": 16777216, "wordSize": 32, "solidBlockSize": 268435456, "encryptNames": true}, "overwrite": false}
 *   create reply: {"ok": {"outputPath": "/tmp/a.7z", "format": "seven_z", "filesProcessed": 1, "bytesProcessed": 5, "elapsedMs": 12, "averageSpeedMbS": 0.4, "volumeCount": 1, "skipped": []}}
 *
 * test: read everything in an archive and compare the checksums, without writing anything.
 *   {path, password?}
 *   In the reply, `skipped` is never left out, and mostly empty. It has notes about an archive that
 *   is not damaged, each with the name of the archive as `path` and the text to show as `reason`:
 *   the UDF or the Rock Ridge part of a disc image was not read, there is other data after the end,
 *   or a TAR has no end mark. Such a TAR may be cut off, but some programs write no mark. `ok` is true
 *   all the same. `extract` and `extract_entry` have the same notes in their `skipped`.
 *
 *   test request: {"path": "/tmp/a.tar.gz"}
 *   test reply: {"ok": {"archivePath": "/tmp/a.tar.gz", "format": "tar_gz", "filesTested": 1, "bytesVerified": 5, "elapsedMs": 12, "ok": true, "skipped": [{"path": "a.tar.gz", "reason": "extra data after the end of the archive was ignored"}]}}
 *
 * extract_entry: one entry into the folder `dir`, for a preview or for dragging it out.
 *   {path, entry, password?, dir}
 *   `entry` is a path as `list` gives it, and it keeps this path below `dir`. Nothing is overwritten
 *   and nobody is asked: a file whose name is taken gets a number. In the reply, `path` is where it
 *   is, and `skipped` is as for `extract`.
 *
 *   extract_entry request: {"path": "/tmp/a.zip", "entry": "d/a.txt", "password": null, "dir": "/tmp/preview"}
 *   extract_entry reply: {"ok": {"path": "/tmp/preview/d/a.txt", "skipped": []}}
 *
 * checksum: of files, and of all files in folders.
 *   {paths, kinds}
 *   The kinds are "crc32", "md5", "sha1", "sha256" and "sha512". The values of a file are in the
 *   order of `kinds`, each as a pair of kind and value.
 *
 *   checksum request: {"paths": ["/tmp/a.txt"], "kinds": ["crc32", "md5"]}
 *   checksum reply: {"ok": [{"path": "/tmp/a.txt", "size": 3, "values": [["crc32", "352441C2"], ["md5", "900150983cd24fb0d6963f7d28e17f72"]]}]}
 *
 * sevenz_defaults: the settings of a level, for files of `totalBytes` together on this computer.
 *   {level, totalBytes}
 *
 *   sevenz_defaults request: {"level": "normal", "totalBytes": 1000000000}
 *   sevenz_defaults reply: {"ok": {"dictionarySize": 16777216, "wordSize": 32, "solidBlockSize": 268435456, "encryptNames": true}}
 *
 * destination: the folder that `extract` would use. Nothing is read or made.
 *   {path, target}
 *
 *   destination request: {"path": "/tmp/a.zip", "target": {"mode": "to_folder"}}
 *   destination reply: {"ok": {"path": "/tmp/a"}}
 */

#ifndef RUSTYRAR_H
#define RUSTYRAR_H

#include <stdbool.h>
#include <stdint.h>

/* Swift reads these to know which pointers are optional. */
#ifdef __clang__
#define RR_NULLABLE _Nullable
#define RR_NONNULL _Nonnull
#else
#define RR_NULLABLE
#define RR_NONNULL
#endif

/* Swift must not think that a callback belongs to the main thread, where it may be written. */
#if defined(__has_attribute)
#if __has_attribute(swift_attr)
#define RR_SENDABLE __attribute__((swift_attr("@Sendable")))
#endif
#endif
#ifndef RR_SENDABLE
#define RR_SENDABLE
#endif

#ifdef __cplusplus
extern "C" {
#endif

typedef struct rr_job rr_job;

/*
 * Told how far `extract`, `create`, `test`, `extract_entry` and `checksum` are, about 13 times a
 * second, also while the job is paused or a question is open. Once the work has started, there is
 * always a last event when it has ended, whether it succeeded or not.
 *
 * `phase` is there only while something other than the main work is done. The only one so far is
 * "checking_password": before an extraction, encrypted content is read to be sure of the password,
 * and the numbers stand still. `currentFile` can be empty, `etaMs` can be null, and totals are 0
 * while they are not known. Use `percent` for a progress bar: for some archives it also moves when
 * the bytes do not.
 *
 *   event: {"operation": "extract", "currentFile": "d/a.txt", "filesDone": 0, "filesTotal": 1, "bytesDone": 0, "bytesTotal": 5, "elapsedMs": 80, "etaMs": null, "speedMbS": 0.0, "percent": 0.0, "paused": false, "phase": "checking_password"}
 */
typedef void (*RR_SENDABLE rr_progress_cb)(void *RR_NULLABLE ctx, const char *RR_NONNULL event_json);

/* The answers of rr_conflict_cb. With Clang they have its type, also in Swift. */
#ifdef __clang__
enum : int32_t {
#else
enum {
#endif
    /* Replace the file that is there. If the archive is read from it, this means to keep both. */
    RR_CONFLICT_REPLACE = 0,
    /* Keep both. The new file gets a number. */
    RR_CONFLICT_KEEP_BOTH = 1,
    /* Leave the entry out. */
    RR_CONFLICT_SKIP = 2
};

/*
 * Asked by `extract` what to do when `path` exists already. The answer is one of RR_CONFLICT_*, and
 * everything else skips the entry too.
 *
 * The extraction waits for the answer. Cancelling does not interrupt the callback, but takes effect
 * as soon as it returns, whatever the answer is.
 *
 * If the file changes while the question is open, or before the new one is complete, that answer does not
 * count. Without rr_replace_cb the question comes once more, and if the file changes again, both are kept
 * without a third one. With it, both are kept at once.
 */
typedef int32_t (*RR_SENDABLE rr_conflict_cb)(void *RR_NULLABLE ctx, const char *RR_NONNULL path);

/*
 * Asked by `extract` immediately before the file or link at `path` is replaced, by a file, a symbolic
 * link or a hard link: may it still be replaced? The answer to rr_conflict_cb can be old by then, and
 * the user may have started to use the file. It is also asked if `overwrite` allowed the replacement,
 * and before a file that this extraction has made is replaced, as when an archive has a name twice.
 *
 * True replaces the file at once, so from this answer on it must be treated as gone. False keeps the
 * file, and the new one gets a number, as with RR_CONFLICT_KEEP_BOTH. It is not in `skipped` then.
 * If the archive has an entry with that numbered name too, that one gets another number, and nobody
 * is asked about it.
 *
 * An app that starts to use files at the same time has to answer in this order, or a file can be lost
 * between the look at it and the replacement:
 *
 * 1. Under a lock that is only held for a moment, note `path` and its inode as being replaced.
 * 2. Without the lock, look at the disk: is it one of the files that are needed, or a volume of one,
 *    whichever of the two is found from the other?
 * 3. Under the lock again: if the list of needed files has changed since step 2 began, repeat step 2
 *    with the new list. If the file is needed, withdraw the note and answer false. Otherwise keep
 *    the note and answer true.
 *
 * What starts to use a file puts it in the list first, and then looks at the notes, for its volumes
 * too. If there is one, it tries again later. It must never wait for the note, or for this callback.
 *
 * The replacement is over, whether it was done or not, as soon as rr_replace_cb or rr_conflict_cb is
 * called again by the same call, or that returns. Then the note can go. Progress events do not tell
 * this. A file that a link had replaced can still get its name back before the call returns, if the
 * call fails or if the link turns out to lead outside of the destination.
 *
 * It is called on a thread of the engine, like rr_conflict_cb, and the extraction waits for it. It must
 * answer quickly. A look at the disk is fine, but it must not ask the user and must not wait for the
 * main thread. A pause takes effect before the question or after the replacement, never between them.
 * Cancelling, also from the callback, takes effect when it returns, and then nothing is replaced,
 * whatever the answer is.
 *
 * `path` is spelled as the destination and the archive have it. On a disk that ignores case, or below
 * a link, the file can be known by another path, so compare the device and inode, not the text. For the
 * notes too: the file at `path` has another inode after the replacement.
 *
 * With this callback, a file that has taken the place of the one that rr_conflict_cb was asked about
 * (another device or inode), or was changed since (another length or date), is kept as if the answer
 * were false, without asking anybody. That is also so if it happens during this callback.
 *
 * Without it, the first answer stands. rr_conflict_cb is asked again about a file that is not the same
 * any more, and if there is only `overwrite`, that file is replaced too.
 */
typedef bool (*RR_SENDABLE rr_replace_cb)(void *RR_NULLABLE ctx, const char *RR_NONNULL path);

/* A new job. Free it with rr_job_free(). NULL only if something is badly wrong. */
rr_job *RR_NULLABLE rr_job_new(void);

/* Cancel the call that uses the job, and all later ones. Does not wait until it has ended. */
void rr_job_cancel(rr_job *RR_NULLABLE job);

/* Pause the call that uses the job, or let it go on. */
void rr_job_set_paused(rr_job *RR_NULLABLE job, bool paused);

/* Free a job that no call uses. */
void rr_job_free(rr_job *RR_NULLABLE job);

/*
 * Do the operation `op` and return the reply, to be freed with rr_string_free(). See above.
 *
 * `job` and the callbacks can be NULL. `ctx` is passed on to the callbacks as it is. If `op` or
 * `request_json` is NULL, the reply is an error.
 */
char *RR_NONNULL rr_call(const char *RR_NULLABLE op, const char *RR_NULLABLE request_json,
                         rr_job *RR_NULLABLE job, rr_progress_cb RR_NULLABLE on_progress,
                         rr_conflict_cb RR_NULLABLE on_conflict, void *RR_NULLABLE ctx);

/*
 * Like rr_call(), which is the same with NULL for `on_replace`. Only `extract` uses it.
 */
char *RR_NONNULL rr_call_checked(const char *RR_NULLABLE op, const char *RR_NULLABLE request_json,
                                 rr_job *RR_NULLABLE job, rr_progress_cb RR_NULLABLE on_progress,
                                 rr_conflict_cb RR_NULLABLE on_conflict,
                                 rr_replace_cb RR_NULLABLE on_replace, void *RR_NULLABLE ctx);

/* Free a reply of rr_call() or rr_call_checked(). */
void rr_string_free(char *RR_NULLABLE string);

#ifdef __cplusplus
}
#endif

#endif
