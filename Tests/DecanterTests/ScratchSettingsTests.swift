import XCTest
@testable import Decanter

/// `DECANTER_HOME` used to redirect files but not settings. A test copy run in an empty scratch
/// folder found no Decanter engine there, "healed" the saved default engine to the first Wine on the
/// Mac (Whisky's), and saved that into the real settings. New games were then added on that engine:
/// Red Dead Redemption 2 and BioShock Infinite, found 2026-12-31.
final class ScratchSettingsTests: XCTestCase {

    private let key = "scratchSettingsTestKey"
    private var home: URL!

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScratchSettingsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        setenv("DECANTER_HOME", home.path, 1)
    }

    override func tearDownWithError() throws {
        unsetenv("DECANTER_HOME")
        UserDefaults.standard.removeObject(forKey: key)
        try? FileManager.default.removeItem(at: home)
    }

    func testAScratchHomeNeverWritesTheRealSettings() {
        UserDefaults.standard.set("real", forKey: key)
        Paths.settings.set("scratch", forKey: key)
        XCTAssertEqual(UserDefaults.standard.string(forKey: key), "real")
        XCTAssertEqual(Paths.settings.string(forKey: key), "scratch")
    }

    /// A fresh scratch home is a fresh Mac: it must not start out with the real settings either.
    func testAScratchHomeStartsWithoutTheRealSettings() {
        UserDefaults.standard.set("real", forKey: key)
        XCTAssertNil(Paths.settings.string(forKey: key))
    }

    func testEachScratchHomeHasItsOwnSettings() {
        Paths.settings.set("first", forKey: key)
        setenv("DECANTER_HOME", home.appendingPathComponent("second").path, 1)
        XCTAssertNil(Paths.settings.string(forKey: key))
    }

    func testWithoutAScratchHomeTheSettingsAreTheRealOnes() {
        unsetenv("DECANTER_HOME")
        XCTAssertTrue(Paths.settings === UserDefaults.standard)
        XCTAssertEqual(Paths.settingsDomain, Paths.bundleIdentifier)
    }

    /// Inside the folder, so deleting the scratch home deletes its settings too.
    func testScratchSettingsLiveInsideTheScratchHome() {
        XCTAssertEqual(Paths.settingsDomain, home.appendingPathComponent("Settings").path)
    }
}
