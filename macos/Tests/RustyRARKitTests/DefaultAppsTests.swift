import UniformTypeIdentifiers
import XCTest
@testable import RustyRARKit

/// Stands in for macOS. The real default apps are neither read nor changed.
@MainActor final class FakeDefaultApps: DefaultAppService {
    static let us = "dev.rustyrar.native"
    var apps: [UTType: DefaultApp] = [:]
    /// The question of macOS, for each type that is to be changed.
    var onQuestion: (UTType) async throws -> Bool = { _ in true }
    private(set) var asked: [UTType] = []
    /// Those for which macOS makes up a type.
    var undeclared: Set<String> = []
    /// Those of an app.
    var declared: [String: UTType] = [:]

    func type(for suffix: String) -> UTType? {
        if let type = declared[suffix] { return type }
        if undeclared.contains(suffix) { return UTType(filenameExtension: "rustyrar-test-" + suffix) }
        // Two names of one type, as on a real Mac.
        return UTType(importedAs: "dev.rustyrar.test." + (suffix == "tbz" ? "tbz2" : suffix))
    }

    func app(for type: UTType) -> DefaultApp? { apps[type] }

    func makeDefault(for type: UTType) async throws {
        asked.append(type)
        if try await onQuestion(type) { apps[type] = DefaultApp(identifier: Self.us, name: "RustyRAR") }
    }
}

@MainActor final class DefaultAppsTests: XCTestCase {
    private var system: FakeDefaultApps!
    private var apps: DefaultApps!

    /// Answers that take no time at all are not those of a person, unless a test says so.
    private func make(_ suffixes: [String] = ["zip", "tbz2", "tbz", "iso", "7z"], undeclared: Set<String> = [], quickest: Duration = .seconds(60)) {
        system = FakeDefaultApps()
        system.undeclared = undeclared
        for suffix in suffixes { system.apps[system.type(for: suffix)!] = DefaultApp(identifier: "com.apple.archiveutility", name: "Archive Utility") }
        apps = DefaultApps(suffixes: suffixes, identifier: FakeDefaultApps.us, system: system, quickestAnswer: quickest)
        apps.refresh()
    }

    private func row(_ suffix: String) -> DefaultApps.Row { apps.rows.first { $0.suffixes.contains(suffix) }! }

    func testRows() {
        make()
        XCTAssertEqual(apps.rows.map(\.suffixes), [["zip"], ["tbz2", "tbz"], ["iso"], ["7z"]])
        XCTAssertEqual(row("zip").appName, "Archive Utility")
        XCTAssertFalse(apps.rows.contains(where: \.isOurs))
        XCTAssertEqual(apps.rows.filter(\.isDiskImage).map(\.suffixes), [["iso"]])
        // Another copy of the app counts too, and nothing opens the last one.
        system.apps = [row("zip").type: DefaultApp(identifier: "DEV.rustyrar.native", name: "RustyRAR 2")]
        apps.refresh()
        XCTAssertTrue(row("zip").isOurs)
        XCTAssertNil(row("7z").appName)
        XCTAssertEqual(system.asked, [])
    }

    func testEachDeclaredTypeHasARow() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("App/Info.plist")
        let info = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil) as? [String: Any])
        let suffixes = DefaultApps.declaredSuffixes(in: info)
        XCTAssertEqual(suffixes.count, 22)
        XCTAssertTrue(Set(["zip", "7z", "rar", "iso", "001", "r00"]).isSubset(of: suffixes))
        make(suffixes)
        XCTAssertEqual(apps.rows.flatMap(\.suffixes).sorted(), suffixes.sorted())
        XCTAssertEqual(DefaultApps.declaredSuffixes(in: nil), [])
    }

    private func info() throws -> [String: Any] {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("App/Info.plist")
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil) as? [String: Any])
    }

    /// macOS makes up a type for the others, and may not let the user choose an app for that.
    func testTypesThatMacOSDoesNotDeclare() async throws {
        let info = try info()
        var types: [String: String] = [:]
        for type in info["UTImportedTypeDeclarations"] as? [[String: Any]] ?? [] {
            let id = try XCTUnwrap(type["UTTypeIdentifier"] as? String)
            XCTAssertTrue(Set(["public.data", "public.archive"]).isSubset(of: type["UTTypeConformsTo"] as? [String] ?? []), id)
            XCTAssertFalse((type["UTTypeDescription"] as? String ?? "").isEmpty, id)
            // Nothing here gives any file an icon.
            XCTAssertEqual(Set(type.keys), ["UTTypeIdentifier", "UTTypeConformsTo", "UTTypeDescription", "UTTypeTagSpecification"])
            for suffix in (type["UTTypeTagSpecification"] as? [String: Any])?["public.filename-extension"] as? [String] ?? [] {
                XCTAssertNil(types.updateValue(id, forKey: suffix), suffix)
            }
        }
        XCTAssertEqual(Set(types.keys), ["zst", "tzst", "zstd", "lha", "lzh", "rar", "r00", "001"])
        let suffixes = DefaultApps.declaredSuffixes(in: info)
        for suffix in suffixes where types[suffix] == nil { XCTAssertTrue(UTType(filenameExtension: suffix)?.isDeclared ?? false, suffix) }
        // Settings with these types.
        make([])
        system.declared = types.mapValues { UTType(importedAs: $0, conformingTo: .archive) }
        apps = DefaultApps(suffixes: suffixes.filter { types[$0] != nil }, identifier: FakeDefaultApps.us, system: system, quickestAnswer: .seconds(60))
        XCTAssertEqual(apps.rows.map(\.suffixes), [["rar"], ["tzst"], ["zst", "zstd"], ["lha", "lzh"], ["001"], ["r00"]])
        XCTAssertFalse(apps.rows.contains { $0.type.isDynamic })
        let result = await apps.useAll()
        XCTAssertEqual(result.changed, 6)
        XCTAssertTrue(apps.rows.allSatisfy(\.isOurs))
    }

    /// The names that the Finder menu takes for archives.
    func testEachNameOfTheFinderMenuIsAType() throws {
        let suffixes = DefaultApps.declaredSuffixes(in: try info())
        for name in ["gzip", "bz", "zip", "7z", "rar", "tar", "gz", "zst", "bz2", "xz", "iso", "cab", "lha", "lzh", "tgz", "tzst", "tbz2", "tbz", "txz", "zstd", "001", "r00"] {
            XCTAssertTrue(suffixes.contains(name), name)
        }
    }

    /// Without it, Finder shows external disks with the icon of RustyRAR.
    func testTheIconForDisks() throws {
        let icons = try info()["CFBundleIcons"] as? [String: Any]
        XCTAssertEqual((icons?["CFBundlePrimaryIcon"] as? [String: String]), ["CFBundleSymbolName": "externaldrive"])
    }

    func testTicking() async {
        make()
        let answer = Signal(), asking = Signal()
        system.onQuestion = { _ in asking.set(); await answer.wait(); return true }
        let ticking = Task { await apps.use(row("zip")) }
        await asking.wait()
        // Ticked while macOS asks, and a second click changes nothing.
        XCTAssertTrue(row("zip").isTicked)
        XCTAssertFalse(row("zip").isOurs)
        await apps.use(row("zip"))
        answer.set()
        await ticking.value
        XCTAssertTrue(row("zip").isOurs)
        XCTAssertEqual(row("zip").appName, "RustyRAR")
        XCTAssertNil(row("zip").note)
        XCTAssertEqual(system.asked.count, 1)
        XCTAssertFalse(row("7z").isTicked)
    }

    /// macOS tells it with an error, or perhaps not at all.
    func testADeclinedQuestion() async {
        for error in [nil, CocoaError(.userCancelled)] {
            make(quickest: .zero)
            system.onQuestion = { _ in if let error { throw error } else { return false } }
            await apps.use(row("zip"))
            XCTAssertFalse(row("zip").isTicked)
            XCTAssertEqual(row("zip").appName, "Archive Utility")
            XCTAssertEqual(row("zip").note, .notChanged)
            // The next try begins anew.
            system.onQuestion = { _ in true }
            await apps.use(row("zip"))
            XCTAssertTrue(row("zip").isTicked)
            XCTAssertNil(row("zip").note)
        }
    }

    /// macOS can't take a default app back.
    func testUntickingExplains() async {
        make()
        await apps.use(row("zip"))
        apps.explain(row("zip"))
        XCTAssertTrue(row("zip").isTicked)
        XCTAssertEqual(row("zip").note, .chooseInFinder)
        XCTAssertEqual(system.asked.count, 1)
        // The user has done it in Finder.
        system.apps[row("zip").type] = DefaultApp(identifier: "com.apple.archiveutility", name: "Archive Utility")
        apps.refresh()
        XCTAssertFalse(row("zip").isTicked)
        XCTAssertNil(row("zip").note)
    }

    func testAllLeavesDiskImagesOut() async {
        make()
        await apps.use(row("7z"))
        XCTAssertTrue(apps.canUseAll)
        await apps.useAll()
        XCTAssertEqual(system.asked, [row("7z"), row("zip"), row("tbz2")].map(\.type))
        XCTAssertFalse(row("iso").isTicked)
        XCTAssertFalse(apps.canUseAll)
        // Only on its own.
        await apps.use(row("iso"))
        XCTAssertTrue(row("iso").isOurs)
    }

    /// Whoever says no once is not asked for all the others.
    func testAllStopsAtNo() async {
        let cancel = NSError(domain: NSOSStatusErrorDomain, code: -128)
        let errors: [Error?] = [CocoaError(.userCancelled), cancel, NSError(domain: "x", code: 1, userInfo: [NSUnderlyingErrorKey: cancel])]
        for error in errors {
            make()
            system.onQuestion = { [unowned self] type in if type == row("tbz2").type, let error { throw error } else { return true } }
            let result = await apps.useAll()
            XCTAssertEqual(system.asked, [row("zip"), row("tbz2")].map(\.type))
            XCTAssertTrue(row("zip").isOurs)
            XCTAssertFalse(row("7z").isTicked)
            XCTAssertEqual(row("tbz2").note, .notChanged)
            XCTAssertFalse(apps.isAsking)
            XCTAssertEqual(result, .init(changed: 1, failed: [row("tbz2")], isStopped: true))
        }
    }

    /// macOS promises no certain error for a No. If somebody may have answered, there is no next question.
    func testAllStopsAtAnUnclearAnswer() async {
        for error in [nil, NSError(domain: NSOSStatusErrorDomain, code: -54)] {
            make(quickest: .milliseconds(20))
            system.onQuestion = { [unowned self] type in
                guard type == row("tbz2").type else { return true }
                try await Task.sleep(for: .milliseconds(40))
                if let error { throw error } else { return false }
            }
            await apps.useAll()
            XCTAssertEqual(system.asked.count, 2)
            XCTAssertEqual(row("tbz2").note, .notChanged)
        }
    }

    /// Nobody was asked, so the others can still work.
    func testAllGoesOnAfterATechnicalFailure() async {
        make()
        system.onQuestion = { [unowned self] type in
            if type == row("tbz2").type { throw NSError(domain: NSOSStatusErrorDomain, code: -54) }
            return true
        }
        let result = await apps.useAll()
        XCTAssertEqual(system.asked, [row("zip"), row("tbz2"), row("7z")].map(\.type))
        XCTAssertTrue(row("zip").isOurs && row("7z").isOurs)
        XCTAssertEqual(row("tbz2").note, .failed("NSOSStatusErrorDomain -54"))
        XCTAssertEqual(result, .init(changed: 2, failed: [row("tbz2")], isStopped: false))
    }

    /// As on a Mac without an app that declares TZST.
    func testDeclaredTypesComeFirst() async {
        make(["zip", "tzst", "zst", "bz2", "cab"], undeclared: ["tzst", "zst"])
        XCTAssertTrue(row("tzst").type.isDynamic)
        system.onQuestion = { if $0.isDynamic { throw NSError(domain: NSOSStatusErrorDomain, code: -50) } else { return true } }
        await apps.useAll()
        XCTAssertEqual(system.asked, ["zip", "bz2", "cab", "tzst", "zst"].map { row($0).type })
        XCTAssertEqual(apps.rows.filter(\.isOurs).flatMap(\.suffixes), ["zip", "bz2", "cab"])
    }

    /// A type that stopped it before does not stop it at the same place again.
    func testTheNextTryBeginsWithTheOthers() async {
        make()
        system.onQuestion = { [unowned self] type in if type == row("zip").type { throw CocoaError(.userCancelled) } else { return true } }
        await apps.useAll()
        await apps.useAll()
        XCTAssertEqual(system.asked, [row("zip"), row("tbz2"), row("7z"), row("zip")].map(\.type))
        XCTAssertTrue(row("tbz2").isOurs && row("7z").isOurs)
    }

    /// Also after types that only macOS makes up and that were not tried yet.
    func testWhatFailedComesLastOfAll() async {
        make(["zip", "tzst", "zst", "7z"], undeclared: ["tzst", "zst"])
        system.onQuestion = { [unowned self] type in if type == row("zip").type { throw CocoaError(.userCancelled) } else { return true } }
        await apps.useAll()
        XCTAssertEqual(system.asked, [row("zip").type])
        await apps.useAll()
        XCTAssertEqual(system.asked.dropFirst(), ["7z", "tzst", "zst", "zip"].map { row($0).type }[...])
    }

    func testAllStopsWhenTheWindowCloses() async {
        make()
        let asking = Signal(), answer = Signal()
        system.onQuestion = { _ in asking.set(); await answer.wait(); return true }
        let all = Task { _ = await apps.useAll() }
        await asking.wait()
        XCTAssertTrue(apps.isAsking)
        XCTAssertFalse(apps.canUseAll)
        all.cancel()
        answer.set()
        await all.value
        XCTAssertEqual(system.asked.count, 1)
        XCTAssertTrue(row("zip").isOurs)
    }

    func testATickDuringAll() async {
        make()
        let asking = Signal(), answer = Signal()
        system.onQuestion = { _ in asking.set(); await answer.wait(); return true }
        let all = Task { _ = await apps.useAll() }
        await asking.wait()
        let tick = Task { await apps.use(row("tbz2")) }
        while !row("tbz2").isAsking { await Task.yield() }
        answer.set()
        await all.value
        await tick.value
        XCTAssertEqual(apps.rows.filter(\.isOurs).map(\.suffixes), [["zip"], ["tbz2", "tbz"], ["7z"]])
        XCTAssertEqual(system.asked.count, 3)
    }

    /// One question of macOS at a time.
    func testTwoTicks() async {
        make()
        let open = Shared(0), most = Shared(0)
        system.onQuestion = { _ in
            let now = open.change { $0 += 1; return $0 }
            most.change { $0 = max($0, now) }
            try await Task.sleep(for: .milliseconds(20))
            open.change { $0 -= 1 }
            return true
        }
        async let first: Void = apps.use(row("zip"))
        async let second: Void = apps.use(row("7z"))
        _ = await (first, second)
        XCTAssertEqual(most.value, 1)
        XCTAssertTrue(row("zip").isOurs && row("7z").isOurs)
    }
}
