import XCTest
@testable import Decanter

/// The DirectX 12 engine is a different Wine from the tuned one, not a copy of it. A bottle made with
/// one must never be opened with the other: Wine would rewrite the prefix, and `Steam-Wine11` holds
/// most of the games. These pin every door between the two.
@MainActor
final class DirectX12EngineTests: XCTestCase {
    private var home: URL!

    override func setUp() {
        super.setUp()
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("DirectX12EngineTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        setenv("DECANTER_HOME", home.path, 1)
    }

    override func tearDown() {
        unsetenv("DECANTER_HOME")
        try? FileManager.default.removeItem(at: home)
        home = nil
        super.tearDown()
    }

    // MARK: Helpers

    private func installFakeEngine(at bin: URL) throws {
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        for name in ["wine", "wineserver"] {
            let file = bin.appendingPathComponent(name)
            try Data("#!/bin/sh\necho wine-10.0\n".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
    }

    private func bottle(_ name: String, prefix: String, profile: EngineProfile?, appID: String) -> Bottle {
        var bottle = Bottle(name: name, url: home.appendingPathComponent("Bottles/\(prefix)", isDirectory: true))
        bottle.wineBinDirectory = (profile ?? .offline).binDirectory
        bottle.isInitialized = true
        bottle.settings.engineProfile = profile
        bottle.settings.steamAppID = appID
        bottle.settings.steamArguments = "-silent -applaunch \(appID)"
        return bottle
    }

    /// A model with Red Dead on the DirectX 12 engine and Sekiro on the tuned one.
    private func makeModel(engines: [EngineProfile]) throws -> (model: AppModel, redDead: Bottle, sekiro: Bottle) {
        for profile in engines { try installFakeEngine(at: profile.binDirectory) }
        let redDead = bottle("Red Dead", prefix: "RedDead", profile: .directX12, appID: "1174180")
        let sekiro = bottle("Sekiro", prefix: "Steam-Wine11", profile: nil, appID: "814380")
        try JSONEncoder().encode([redDead, sekiro]).write(to: Paths.bottlesIndex)
        return (AppModel(), redDead, sekiro)
    }

    // MARK: Which engine runs what

    func testRunsOnItsOwnEngine() throws {
        let (model, redDead, sekiro) = try makeModel(engines: [.offline, .directX12])

        XCTAssertEqual(model.installation(for: redDead)?.binDirectory.path, Paths.directX12EngineBin.path)
        XCTAssertEqual(model.installation(for: sekiro)?.binDirectory.path, Paths.wineEngineBin.path)
    }

    func testNeverFallsBackToAnotherEngineWhenItsOwnIsMissing() throws {
        let (model, redDead, sekiro) = try makeModel(engines: [.offline])

        XCTAssertNil(model.installation(for: redDead))
        XCTAssertNotNil(model.installation(for: sekiro))
    }

    func testIsNeverTheDefaultEngineForNewBottles() throws {
        let (model, _, _) = try makeModel(engines: [.directX12])

        XCTAssertNotEqual(model.defaultInstallation?.binDirectory.path, Paths.directX12EngineBin.path)
    }

    func testRefusesToMoveABottleOntoOrOffTheEngine() async throws {
        let (model, redDead, sekiro) = try makeModel(engines: [.offline, .directX12])

        let onto = await model.setEngineProfile(.directX12, for: sekiro)
        let off = await model.setEngineProfile(.offline, for: redDead)

        XCTAssertNotNil(onto)
        XCTAssertNotNil(off)
        XCTAssertNil(model.bottles.first { $0.id == sekiro.id }?.settings.engineProfile)
        XCTAssertEqual(model.bottles.first { $0.id == redDead.id }?.settings.engineProfile, .directX12)
    }

    func testResettingEnginesCannotDeleteIt() async throws {
        let (model, _, _) = try makeModel(engines: [.offline, .directX12])

        let reset = await model.resetEngine(for: .directX12)

        XCTAssertFalse(reset)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: Paths.directX12EngineBin.appendingPathComponent("wine").path))
    }

    /// Its Steam lists every game on the shared SSD library. One added from there would open this
    /// prefix with the tuned engine.
    func testGamesAreNeverAddedFromItsPrefix() throws {
        let (model, redDead, sekiro) = try makeModel(engines: [.offline, .directX12])

        let scanned = model.scannablePrefixes.map(\.path)

        XCTAssertFalse(scanned.contains(redDead.url.standardizedFileURL.path))
        XCTAssertTrue(scanned.contains(sekiro.url.standardizedFileURL.path))
    }

    // MARK: One Steam at a time

    private func steamsInTheWay(of bottle: Bottle, running: [Bottle], all: [Bottle]) -> [String] {
        AppModel.steamsInTheWay(of: bottle, steamPrefixes: running.map(\.url.path), in: all).map(\.name)
    }

    func testEachKindOfBottleQuitsTheOthersSteamFirst() {
        let redDead = bottle("Red Dead", prefix: "RedDead", profile: .directX12, appID: "1174180")
        let sekiro = bottle("Sekiro", prefix: "Steam-Wine11", profile: nil, appID: "814380")
        let all = [redDead, sekiro]

        XCTAssertEqual(steamsInTheWay(of: redDead, running: [sekiro], all: all), ["Sekiro"])
        XCTAssertEqual(steamsInTheWay(of: sekiro, running: [redDead], all: all), ["Red Dead"])
    }

    func testItsOwnSteamIsNotInTheWay() {
        let redDead = bottle("Red Dead", prefix: "RedDead", profile: .directX12, appID: "1174180")

        XCTAssertEqual(steamsInTheWay(of: redDead, running: [redDead], all: [redDead]), [])
    }

    func testOrdinaryBottlesAreLeftAsTheyWere() {
        let sekiro = bottle("Sekiro", prefix: "Steam-Wine11", profile: nil, appID: "814380")
        let halfSword = bottle("Half Sword", prefix: "HalfSword", profile: nil, appID: "2397300")

        XCTAssertEqual(steamsInTheWay(of: sekiro, running: [halfSword], all: [sekiro, halfSword]), [])
    }

    // MARK: Environment

    func testEnvironmentPointsAtAppleAndDXMTLayersBesideTheEngine() {
        let install = WineInstallation(binDirectory: Paths.directX12EngineBin, name: "DX12")
        let libraries = Paths.directX12EngineLibraries.path

        let env = Wine.environment(for: bottle("Red Dead", prefix: "RedDead", profile: .directX12, appID: "1"),
                                   using: install)

        XCTAssertEqual(env["CX_APPLEGPTK_LIBD3DSHARED_PATH"],
                       libraries + "/renderer/d3dmetal/external/libd3dshared.dylib")
        XCTAssertEqual(env["WINEDLLPATH_D3DMETAL"], libraries + "/renderer/d3dmetal/wine")
        XCTAssertEqual(env["WINEDLLPATH_DXMT"], libraries + "/renderer/dxmt/wine")
        XCTAssertEqual(env["DYLD_FALLBACK_LIBRARY_PATH"], libraries + "/Frameworks:/usr/lib")
    }

    func testOtherEnginesGetNoneOfIt() {
        let install = WineInstallation(binDirectory: Paths.wineEngineBin, name: "Decanter")

        let env = Wine.environment(for: bottle("Sekiro", prefix: "S", profile: nil, appID: "1"), using: install)

        XCTAssertNil(env["CX_APPLEGPTK_LIBD3DSHARED_PATH"])
        XCTAssertNil(env["WINEDLLPATH_D3DMETAL"])
        XCTAssertNil(env["WINEDLLPATH_DXMT"])
    }

    func testTheChoiceSurvivesSavingAndLoading() throws {
        var settings = BottleSettings()
        settings.engineProfile = .directX12

        let loaded = try JSONDecoder().decode(BottleSettings.self, from: JSONEncoder().encode(settings))

        XCTAssertEqual(loaded.engineProfile, .directX12)
        XCTAssertTrue(loaded.usesDirectX12Engine)
    }
}
