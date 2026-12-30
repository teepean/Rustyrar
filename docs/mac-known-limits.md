# Known Limits of the Mac App

How to install and set up the app is in the [README](../README.md#mac-app).

## Finder

- **The menu may be missing in iCloud Drive.** This can include Desktop and Documents if they are kept in iCloud, and folders of other cloud services. Instead, open RustyRAR and choose **File > Open…** or **File > New Archive…**.
- **Disks may show RustyRAR's icon after an update.** Nothing on the disks has changed. Relaunch Finder once: hold Option, right-click Finder in the Dock and choose **Relaunch**.
- **Older versions of macOS may show a document icon for disks.** This has been reported for macOS 15.8.3. It does not change the disks either.

- **macOS may ask again for access to your folders after an update.** This is because RustyRAR is not signed with a paid Apple certificate, so macOS can take each version for a new app. Choose **Allow** if you want to go on using RustyRAR in that folder.

## Making Archives

- **An existing archive can't be changed.** You can't add files to it or delete files from it. If `name.7z` exists, **Add to "name.7z"** makes a new archive called `name 2.7z`.
- **RAR archives can be opened, but not made.**
- **Some Mac details are not stored.** Tags and other extra information from Finder are left out. Dates, permissions and links are kept if the format can hold them.
- **A browser can't take the archive for an email.** If email opens in a web browser on your Mac, **Compress and Email** shows the archive in Finder, and you drag it into your message yourself.
- **A mail app can fail without a message.** RustyRAR waits about a minute for the mail app. If the mail app gives up later, you may not be told. Check that the message has its attachment before you send it.

## Extracting

- **Archives with unsafe paths can be looked at, but nothing can be extracted from them.** An unsafe path would put a file outside of the folder that you chose. One such item is enough.
- **Disk images can have a part that RustyRAR can't read.** Some ISO files, often those for Windows, keep their files in a part called UDF. The window of the archive says so, and RustyRAR also tells you after testing or extracting. macOS can usually open such an image itself: in Finder, choose **Open With > DiskImageMounter**.
- **A few disk images show shortened names and lose links.** This can happen to ISO files with deeply nested folders and very long names. The window of the archive says so, and RustyRAR also tells you after testing or extracting. macOS can often open such an image itself, as above.
- **Archives with an enormous number of files can't be opened.** For TAR and 7Z, the limit is about 1.3 million files if their names, with their folders, are about 100 letters long. With shorter names it can be more.
- **Some TAR.XZ and TAR.BZ2 archives from a Mac can't be opened.** They have a file with a very large custom icon, or an old font, of more than about 0.7 MB. The same files in a TAR, TAR.GZ or TAR.ZST are no problem.
- **Not every archive that unpacks to something enormous gives a warning.** GZ and BZ2 files don't tell their size, and neither does a damaged XZ file. If you don't know where such a file is from, look at the free space on your disk while it is extracted, and cancel if it gets too much.
- **An older file of yours can end up under another name.** See [below](#files-that-are-left).

## Opening Files in an Archive

- **An opened file is a temporary copy.** Changes to it are not saved into the archive. To keep it, save it in another place.
- **The copy stays for some days, without encryption, also if the archive has a password.** Another app may still be using it, so RustyRAR does not remove it when you close the window. It removes copies that are older than three days, but only when it starts. macOS may remove them sooner.
- **Where the copies are:** in folders whose names begin with `dev.rustyrar.native.opened.`, in the temporary folder of your user. To get there, choose **Go > Go to Folder…** in Finder and enter the path that the command `getconf DARWIN_USER_TEMP_DIR` prints in Terminal. You can delete these folders yourself when nothing in them is open.
- **RustyRAR asks before it opens something that could run.** This is about programs, scripts, installers, disk images, links and the like. Not every danger can be recognized: a document can have macros, and the app that opens it decides about those.
- **Quick Look shows scripts as plain text only,** and does not show programs, installers and disk images from an archive.

## Files That Are Left

**After an error or a cancel,** RustyRAR puts back an older file that it was just replacing. If that fails, for example because the disk was disconnected or something else has taken the name, the file stays under another name. This is mostly the old name with a number, such as `a 2.txt`, but it can be a hidden name from the table below. The progress window says where the file is, and **Show in Finder** shows it. If you quit before you could see this, RustyRAR stays open once to show it.

**After a crash,** nothing can tell you. If RustyRAR or the Mac stops in the middle of its work, something hidden can stay in the folder where the new files were to go.

**Look inside something hidden before you delete it. It can hold the only copy of an older file of yours that was being replaced.**

| Name | Where it comes from |
| --- | --- |
| A file like `.rustyrar-….tmp` | Extracting, or making an archive |
| A folder like `.rustyrar-…`, without `.tmp` | Dragging files out of an archive |

1. In Finder, press Command-Shift-Period to show hidden files.
2. Open the folder, or make a copy of the file and give the copy the name and ending of the file that you miss.
3. If it is your older file, move it to a safe place. If it is only an unfinished new file, you can delete it.

## Passwords

- **RustyRAR can't always tell a wrong password from a damaged archive.** So the message can name both. If you are sure of the password, get the archive again.
- **An older ZIP file can be called damaged after a wrong password.** Its encryption lets about one in 256 wrong passwords through at first. Try the password again.
- **An archive can have files with different passwords.** Then RustyRAR may ask again although your password is right for some of the files. Open the archive in its window and extract fewer files at once.
- **A password does not always hide the names of the files.** In a ZIP the names can always be read. For a 7Z, leave **Encrypt File Names** under **Advanced** selected. TAR, GZ and ZST archives can't have a password.

## Language

The app is in English only for now.
