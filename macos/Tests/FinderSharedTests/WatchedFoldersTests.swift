import FinderShared
import XCTest

final class WatchedFoldersTests: XCTestCase {
    private func paths(_ volumes: [MountedVolume]) -> [String] {
        watchedFolders(for: volumes).map(\.path).sorted()
    }

    func testBrowsableVolumesAndTheStartDisk() {
        XCTAssertEqual(paths([]), ["/"])
        XCTAssertEqual(paths([
            MountedVolume(path: "/", isBrowsable: true),
            MountedVolume(path: "/dev", isBrowsable: false),
            MountedVolume(path: "/System/Volumes/Data", isBrowsable: false),
            MountedVolume(path: "/Volumes/USB", isBrowsable: true),
            // Mounted somewhere else by the user.
            MountedVolume(path: "/Users/someone/server", isBrowsable: true),
            MountedVolume(path: "/Volumes/Recovery", isBrowsable: false),
        ]), ["/", "/Users/someone/server", "/Volumes/USB"])
    }

    func testHiddenAndSystemVolumes() {
        XCTAssertEqual(paths([
            MountedVolume(path: "/Volumes/.timemachine/ABC/2026-12-27.backup", isBrowsable: true),
            MountedVolume(path: "/Volumes/.hidden", isBrowsable: true),
            MountedVolume(path: "/System/Volumes/Update/mnt1", isBrowsable: true),
            MountedVolume(path: "/System/Volumes", isBrowsable: true),
            // Only looks like one.
            MountedVolume(path: "/System/VolumesX", isBrowsable: true),
            MountedVolume(path: "/Volumes/a.b", isBrowsable: true),
        ]), ["/", "/System/VolumesX", "/Volumes/a.b"])
    }

    func testDuplicatesAndWhatIsNoFolder() {
        XCTAssertEqual(watchedFolders(for: [
            MountedVolume(path: "/", isBrowsable: true), MountedVolume(path: "/", isBrowsable: true),
            MountedVolume(path: "/Volumes/A", isBrowsable: true), MountedVolume(path: "/Volumes/A", isBrowsable: true),
            MountedVolume(path: "/Volumes/A/", isBrowsable: true),
            MountedVolume(path: "", isBrowsable: true), MountedVolume(path: "map x", isBrowsable: true),
        ]).count, 2)
    }

    func testOddNamesKeepTheirBytes() {
        for name in ["100% #1?", "a+b & c", "\u{E4}", "a\u{308}", "\u{5BB6} 🎉", "a\nb", " ", "x:y", "Macintosh HD 1"] {
            let folders = watchedFolders(for: [MountedVolume(path: "/Volumes/" + name, isBrowsable: true)])
            let other = folders.first { $0.path != "/" }
            XCTAssertEqual(other.map { Array($0.path.utf8) }, Array(("/Volumes/" + name).utf8), name)
            XCTAssertEqual(other?.hasDirectoryPath, true)
        }
    }

    /// What this Mac says. The link to the start disk in /Volumes is not a volume of its own.
    func testMountedVolumes() throws {
        let volumes = try XCTUnwrap(mountedVolumes())
        XCTAssertTrue(volumes.contains(MountedVolume(path: "/", isBrowsable: true)))
        XCTAssertTrue(volumes.contains(MountedVolume(path: "/dev", isBrowsable: false)))
        for folder in watchedFolders(for: volumes) {
            var info = stat()
            XCTAssertEqual(lstat(folder.path, &info), 0)
            XCTAssertEqual(info.st_mode & S_IFMT, S_IFDIR)
        }
    }
}
