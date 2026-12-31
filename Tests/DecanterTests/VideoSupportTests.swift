import XCTest
@testable import Decanter

/// `VideoSupport` against a stand-in engine folder and small stand-in archives, plus one test of the
/// real archive in Assets/, which is what catches a rebuild that leaves out something Wine links to.
@MainActor
final class VideoSupportTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!
    private var engine: URL { root.appendingPathComponent("engine/Libraries", isDirectory: true) }
    private var lib: URL { engine.appendingPathComponent("Wine/lib", isDirectory: true) }
    private var bridge: URL { lib.appendingPathComponent("wine/x86_64-unix", isDirectory: true) }

    override func setUp() async throws {
        root = fm.temporaryDirectory.appendingPathComponent("VideoSupportTests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: bridge, withIntermediateDirectories: true)
        try Data().write(to: bridge.appendingPathComponent("winegstreamer.so"))
    }

    override func tearDown() async throws { try? fm.removeItem(at: root) }

    private func makeBundle(version: String, leavingOut missing: String? = nil) async throws -> URL {
        let bundle = root.appendingPathComponent("bundle-\(version)", isDirectory: true)
        let content = bundle.appendingPathComponent("gstreamer", isDirectory: true)
        try fm.createDirectory(at: content, withIntermediateDirectories: true)
        for name in VideoSupport.bridgeLibraries where name != missing {
            try Data("\(name) \(version)".utf8).write(to: content.appendingPathComponent(name))
        }
        for folder in [bundle, content] {
            try Data(version.utf8).write(to: folder.appendingPathComponent(VideoSupport.versionName))
        }
        let tar = try await Shell.run(URL(fileURLWithPath: "/usr/bin/tar"), arguments: [
            "-cJf", bundle.appendingPathComponent(VideoSupport.archiveName).path, "-C", bundle.path, "gstreamer"])
        XCTAssertTrue(tar.succeeded, tar.stderr)
        return bundle
    }

    private func bridgeCopy(of name: String) throws -> String {
        try String(contentsOf: bridge.appendingPathComponent(name), encoding: .utf8)
    }

    func testInstallsEveryLibraryTheBridgeLinksToWhereItLooksFirst() async throws {
        let bundle = try await makeBundle(version: "1")
        XCTAssertFalse(VideoSupport.isInstalled(from: bundle, inEngine: engine))

        try await VideoSupport.install(from: bundle, intoEngine: engine)

        XCTAssertTrue(VideoSupport.isInstalled(from: bundle, inEngine: engine))
        for name in VideoSupport.bridgeLibraries { XCTAssertEqual(try bridgeCopy(of: name), "\(name) 1") }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: lib.path).sorted(), ["gstreamer", "wine"])
    }

    /// Engines are cloned (Online, Legacy) by copying the folder, so a link must not name the original.
    func testACopiedEngineUsesItsOwnFiles() async throws {
        let bundle = try await makeBundle(version: "1")
        try await VideoSupport.install(from: bundle, intoEngine: engine)
        let copy = root.appendingPathComponent("copy/Libraries", isDirectory: true)
        try fm.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: engine, to: copy)

        try fm.removeItem(at: engine)

        XCTAssertTrue(VideoSupport.isInstalled(from: bundle, inEngine: copy))
    }

    func testANewerBuildReplacesTheOldOne() async throws {
        try await VideoSupport.install(from: try await makeBundle(version: "1"), intoEngine: engine)
        let newer = try await makeBundle(version: "2")
        XCTAssertFalse(VideoSupport.isInstalled(from: newer, inEngine: engine))

        let failures = await VideoSupport.ensureInstalled(from: newer, inEngines: [engine])

        XCTAssertTrue(failures.isEmpty)
        XCTAssertEqual(try bridgeCopy(of: "libgstreamer-1.0.0.dylib"), "libgstreamer-1.0.0.dylib 2")
    }

    func testRepairsAnInstallThatLostItsLibraries() async throws {
        let bundle = try await makeBundle(version: "1")
        try await VideoSupport.install(from: bundle, intoEngine: engine)
        try fm.removeItem(at: lib.appendingPathComponent("gstreamer/libglib-2.0.0.dylib"))   // link now dangles
        XCTAssertFalse(VideoSupport.isInstalled(from: bundle, inEngine: engine))

        let failures = await VideoSupport.ensureInstalled(from: bundle, inEngines: [engine])

        XCTAssertTrue(failures.isEmpty)
        XCTAssertTrue(VideoSupport.isInstalled(from: bundle, inEngine: engine))
    }

    func testAnIncompleteArchiveIsReportedAndLeavesTheOldInstallWorking() async throws {
        let good = try await makeBundle(version: "1")
        try await VideoSupport.install(from: good, intoEngine: engine)
        let bad = try await makeBundle(version: "2", leavingOut: "libgsttag-1.0.0.dylib")

        let failures = await VideoSupport.ensureInstalled(from: bad, inEngines: [engine])

        XCTAssertEqual(failures[engine]?.contains("libgsttag-1.0.0.dylib"), true)
        XCTAssertTrue(VideoSupport.isInstalled(from: good, inEngine: engine))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: lib.path).sorted(), ["gstreamer", "wine"])
    }

    func testClearsWhatAnInterruptedInstallLeftBehind() async throws {
        let leftover = lib.appendingPathComponent("\(VideoSupport.stagingName)/gstreamer", isDirectory: true)
        try fm.createDirectory(at: leftover, withIntermediateDirectories: true)
        try Data("half".utf8).write(to: leftover.appendingPathComponent("libglib-2.0.0.dylib"))
        let bundle = try await makeBundle(version: "1")

        try await VideoSupport.install(from: bundle, intoEngine: engine)

        XCTAssertEqual(try fm.contentsOfDirectory(atPath: lib.path).sorted(), ["gstreamer", "wine"])
        XCTAssertEqual(try bridgeCopy(of: "libglib-2.0.0.dylib"), "libglib-2.0.0.dylib 1")
    }

    func testAnEngineWithoutTheBridgeIsLeftAlone() async throws {
        try fm.removeItem(at: bridge.appendingPathComponent("winegstreamer.so"))
        let bundle = try await makeBundle(version: "1")

        let failures = await VideoSupport.ensureInstalled(from: bundle, inEngines: [engine])

        XCTAssertTrue(failures.isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: lib.appendingPathComponent("gstreamer").path))
    }

    func testTheRealArchiveInstallsAndMatchesItsVersionFile() async throws {
        let assets = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Assets/VideoSupport", isDirectory: true)

        try await VideoSupport.install(from: assets, intoEngine: engine)

        XCTAssertTrue(VideoSupport.isInstalled(from: assets, inEngine: engine))
        for plugin in ["libgstlibav", "libgstasf", "libgstisomp4", "libgstplayback"] {
            let file = lib.appendingPathComponent("gstreamer/gstreamer-1.0/\(plugin).dylib")
            XCTAssertTrue(fm.fileExists(atPath: file.path), plugin)
        }
        XCTAssertTrue(fm.fileExists(atPath: lib.appendingPathComponent("gstreamer/licenses/LGPL-2.1.txt").path))
    }
}
