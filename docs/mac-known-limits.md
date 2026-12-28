# Known Limits of the Mac App

How to install and set up the app is in the [README](../README.md#mac-app).

## Finder

- **The menu may be missing in iCloud Drive.** This can include Desktop and Documents if they are kept in iCloud, and folders of other cloud services. Instead, open RustyRAR and choose **File > Open…** or **File > New Archive…**.
- **Disks may show RustyRAR's icon after an update.** Nothing on the disks has changed. Relaunch Finder once: hold Option, right-click Finder in the Dock and choose **Relaunch**.
- **Older versions of macOS may show a document icon for disks.** This has been reported for macOS 15.8.3. It does not change the disks either.

## Making Archives

- **An existing archive can't be changed.** You can't add files to it or delete files from it. If `name.7z` exists, **Add to "name.7z"** makes a new archive called `name 2.7z`.
- **RAR archives can be opened, but not made.**
- **Some Mac details are not stored.** Tags and other extra information from Finder are left out. Dates, permissions and links are kept if the format can hold them.
- **A mail app can fail without a message.** RustyRAR waits about a minute for the mail app. If the mail app gives up later, you may not be told. Check that the message has its attachment before you send it.

## Extracting

- **Archives with unsafe paths can be looked at, but nothing can be extracted from them.** An unsafe path would put a file outside of the folder that you chose. One such item is enough.
- **Disk images can have a part that RustyRAR can't read.** Some ISO files, often those for Windows, keep their files in a part called UDF. RustyRAR tells you if it finds one. macOS can usually open such an image itself: in Finder, choose **Open With > DiskImageMounter**.
- **Hidden files can be left after a crash.** If RustyRAR or the Mac stops in the middle of an extraction, the folder can still have a file with a name like `.rustyrar-….tmp`. It can be an unfinished file, or an older file of yours that was about to be replaced. Press Command-Shift-Period in Finder to show hidden files. Look at the file before you delete it. To get an older file back, give it its old name.

## Passwords

- **RustyRAR can't always tell a wrong password from a damaged archive.** So the message can name both. If you are sure of the password, get the archive again.
- **An older ZIP file can be called damaged after a wrong password.** Its encryption lets about one in 256 wrong passwords through at first. Try the password again.
- **An archive can have files with different passwords.** Then RustyRAR may ask again although your password is right for some of the files. Open the archive in its window and extract fewer files at once.
- **A password does not always hide the names of the files.** In a ZIP the names can always be read. For a 7Z, leave **Encrypt File Names** under **Advanced** selected. TAR, GZ and ZST archives can't have a password.

## Language

The app is in English only for now.
