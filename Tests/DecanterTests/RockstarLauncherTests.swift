import XCTest
@testable import Decanter

/// Rockstar's launcher asks Windows for a function Wine doesn't have and quits. `repairBrowser`
/// points it at one Wine does have; anything it doesn't recognise must stay exactly as it was.
final class RockstarLauncherTests: XCTestCase {

    private func makeFile(_ contents: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("RockstarLauncherTests-\(UUID().uuidString).dll")
        try contents.write(to: url)
        return url
    }

    private func bytes(_ text: String) -> Data { Data(text.utf8) }

    func testReplacesTheMissingFunctionAndKeepsEveryOtherByteInPlace() throws {
        let url = try makeFile(bytes("before\0IsWindowArranged\0after"))
        defer { try? FileManager.default.removeItem(at: url) }

        XCTAssertTrue(try RockstarLauncher.repairBrowser(at: url))

        let expected = bytes("before\0IsMenu" + String(repeating: "\0", count: 11) + "after")
        XCTAssertEqual(try Data(contentsOf: url), expected)
    }

    func testASecondRepairChangesNothing() throws {
        let url = try makeFile(bytes("before\0IsWindowArranged\0after"))
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try RockstarLauncher.repairBrowser(at: url)
        let once = try Data(contentsOf: url)

        XCTAssertFalse(try RockstarLauncher.repairBrowser(at: url))

        XCTAssertEqual(try Data(contentsOf: url), once)
    }

    func testLeavesAFileThatNamesTheFunctionTwiceAlone() throws {
        let original = bytes("\0IsWindowArranged\0 and \0IsWindowArranged\0")
        let url = try makeFile(original)
        defer { try? FileManager.default.removeItem(at: url) }

        XCTAssertThrowsError(try RockstarLauncher.repairBrowser(at: url))

        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testDoesNotMatchALongerName() throws {
        let original = bytes("\0IsWindowArrangedEx\0")
        let url = try makeFile(original)
        defer { try? FileManager.default.removeItem(at: url) }

        XCTAssertFalse(try RockstarLauncher.repairBrowser(at: url))

        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testNothingToDoWhenTheLauncherIsNotInstalled() throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).dll")

        XCTAssertFalse(try RockstarLauncher.repairBrowser(at: missing))
    }
}
