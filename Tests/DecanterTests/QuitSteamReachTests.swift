import XCTest
@testable import Decanter

/// Quit Steam used to shut down only the selected bottle's prefix. A friend (2026-12-17) made a
/// bottle with its own prefix for a new game while Steam ran in another one: Quit Steam there
/// reported "[DEC-E09] Steam is still running, but not in mycellium's prefix" and the stuck Steam
/// window stayed. Quit now also reaches the prefix Steam is actually running in.
final class QuitSteamReachTests: XCTestCase {

    private func bottle(_ name: String, prefix: String) -> Bottle {
        Bottle(name: name, url: URL(fileURLWithPath: "/tmp/home/Bottles/\(prefix)", isDirectory: true))
    }

    func testFindsTheBottleWhosePrefixRunsSteam() {
        // Arrange: Steam runs in "Games", shared by two bottles; Quit was pressed on mycellium
        let games = bottle("Games", prefix: "Games"), peggle = bottle("Peggle Deluxe", prefix: "Games")
        let mycellium = bottle("mycellium", prefix: "mycellium")

        // Act
        let owners = AppModel.bottlesToQuit(steamPrefixes: ["/tmp/home/Bottles/Games"],
                                            in: [games, peggle, mycellium], excluding: mycellium)

        // Assert: one bottle per prefix, never the one already quit
        XCTAssertEqual(owners.map(\.name), ["Games"])
    }

    func testIgnoresThePrefixAlreadyQuitAndOnesNoBottleOwns() {
        // Arrange
        let games = bottle("Games", prefix: "Games")

        // Act: Steam in the quit bottle's own prefix (case differs, as APFS allows) and in a
        // prefix Decanter doesn't manage
        let owners = AppModel.bottlesToQuit(steamPrefixes: ["/tmp/home/Bottles/GAMES", "/elsewhere/prefix"],
                                            in: [games], excluding: games)

        // Assert
        XCTAssertEqual(owners.map(\.name), [])
    }

    func testABottleWithoutSteamIsPointedAtTheOneThatHasIt() {
        // Arrange: Steam lives in "Games" (plain launcher) and its game bottles; mycellium is new
        let games = bottle("Games", prefix: "Games")
        var peggle = bottle("Peggle Deluxe", prefix: "Games")
        peggle.settings.steamArguments = "-silent -applaunch 3480"
        let mycellium = bottle("mycellium", prefix: "mycellium")
        let installed: (Bottle) -> Bool = { $0.name != "mycellium" }

        // Act
        let home = AppModel.steamHome(otherThan: mycellium, in: [peggle, games, mycellium], isSteamInstalled: installed)
        let none = AppModel.steamHome(otherThan: mycellium, in: [mycellium], isSteamInstalled: installed)

        // Assert: the plain Steam bottle, not a game bottle; nothing when no other bottle has Steam
        XCTAssertEqual(home?.name, "Games")
        XCTAssertNil(none)
    }

    /// A friend's Steam froze at "launching Steam…" and 1.2.4's Quit could not close it. Reproduced
    /// 2026-12-17 by killing a Steam's wineserver: the orphan's command line is the MACOS path to
    /// steam.exe inside the prefix, which the sweep's "C:… or wine" filter never looked at.
    func testAnOrphanedSteamWithAMacPathIsConsideredForTheSweep() {
        // Arrange
        let prefix = "/Users/x/Library/Application Support/Decanter/Bottles/Games"
        let orphan = prefix + "/drive_c/Program Files (x86)/Steam/steam.exe -no-cef-sandbox"

        // Act / Assert
        XCTAssertTrue(AppModel.mightBeWineProcess(command: orphan, prefixPath: prefix))
        XCTAssertTrue(AppModel.mightBeWineProcess(command: #"C:\windows\system32\services.exe"#, prefixPath: prefix))
        XCTAssertTrue(AppModel.mightBeWineProcess(command: "/opt/wine/bin/wineserver -p", prefixPath: prefix))
        XCTAssertFalse(AppModel.mightBeWineProcess(command: "/Applications/Safari.app/Contents/MacOS/Safari",
                                                   prefixPath: prefix))
    }

    func testSteamsInstallerIsNotCountedAsAGame() {
        XCTAssertTrue(AppModel.isWineHelper(#"C:\users\x\Downloads\SteamSetup.exe"#))
        XCTAssertTrue(AppModel.isWineHelper(#"C:\windows\system32\services.exe"#))
        XCTAssertFalse(AppModel.isWineHelper(#"C:\Program Files (x86)\Steam\steamapps\common\Mycelium\Mycelium.exe"#))
    }

    /// Steam runs its graphics checks and hardwareupdater for a second or less each while it starts
    /// (measured 2027-01-01). Play on a game with its own Steam, pressed just then, was refused with
    /// "a game or installer is still open". The others here are Steam's too, run now and then.
    func testSteamsStartupChecksAreNotCountedAsAGame() {
        let checks = ["gldriverquery.exe", "gldriverquery64.exe", "vulkandriverquery.exe",
                      "vulkandriverquery64.exe", "hardwareupdater.exe", "steamxboxutil64.exe",
                      "x64launcher.exe", "fossilize-replay64.exe"]
        for check in checks {
            XCTAssertTrue(AppModel.isWineHelper(#"C:\Program Files (x86)\Steam\bin\"# + check), check)
        }
    }
}
