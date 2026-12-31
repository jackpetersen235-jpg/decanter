import XCTest
@testable import Decanter

/// The bug behind `ScratchSettingsTests`, through the real `AppModel`: starting it in a scratch home
/// with no engine must leave the user's saved default engine and theme alone.
@MainActor
final class ScratchDefaultEngineTests: XCTestCase {

    private let engineKey = "defaultInstallationID"
    private let themeKey = "appTheme"

    func testStartingInAnEmptyScratchHomeKeepsTheRealDefaultEngineAndTheme() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScratchDefaultEngineTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let real = UserDefaults.standard
        let before = [engineKey: real.object(forKey: engineKey), themeKey: real.object(forKey: themeKey)]
        setenv("DECANTER_HOME", home.path, 1)
        defer {
            unsetenv("DECANTER_HOME")
            for (key, value) in before { real.set(value, forKey: key) }
            try? FileManager.default.removeItem(at: home)
        }
        real.set("/the/engine/Jack/chose", forKey: engineKey)
        real.set("chosen", forKey: themeKey)

        let model = AppModel()
        model.rescanInstallations()
        ThemeController().theme = .system

        XCTAssertEqual(real.string(forKey: engineKey), "/the/engine/Jack/chose")
        XCTAssertEqual(real.string(forKey: themeKey), "chosen")
    }
}
