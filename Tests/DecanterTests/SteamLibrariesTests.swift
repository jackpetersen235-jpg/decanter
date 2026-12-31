import XCTest
@testable import Decanter

/// Steam library folders beyond the prefix's own, so games moved to an external SSD with Steam's
/// Storage manager keep their sidebar entry, their Play button and their graphics DLLs (2026-12-30).
final class SteamLibrariesTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("SteamLibraries-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    /// A prefix laid out like Decanter's: `dosdevices/c:` → `../drive_c`, `z:` → `/`.
    private func makePrefix(vdf: String, extraDrive: (letter: String, target: URL)? = nil) throws -> URL {
        let prefix = root.appendingPathComponent("Bottles/Games", isDirectory: true)
        let steamapps = prefix.appendingPathComponent("drive_c/Program Files (x86)/Steam/steamapps", isDirectory: true)
        let dos = prefix.appendingPathComponent("dosdevices", isDirectory: true)
        try FileManager.default.createDirectory(at: steamapps, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dos, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: dos.appendingPathComponent("c:").path,
                                                   withDestinationPath: "../drive_c")
        try FileManager.default.createSymbolicLink(atPath: dos.appendingPathComponent("z:").path,
                                                   withDestinationPath: "/")
        if let extra = extraDrive {
            try FileManager.default.createSymbolicLink(atPath: dos.appendingPathComponent("\(extra.letter):").path,
                                                       withDestinationPath: extra.target.path)
        }
        try vdf.write(to: steamapps.appendingPathComponent("libraryfolders.vdf"), atomically: true, encoding: .utf8)
        return prefix
    }

    private func vdf(_ paths: [String]) -> String {
        var text = "\"libraryfolders\"\n{\n"
        for (i, path) in paths.enumerated() {
            let escaped = path.replacingOccurrences(of: "\\", with: "\\\\")
            text += "\t\"\(i)\"\n\t{\n\t\t\"path\"\t\t\"\(escaped)\"\n\t\t\"label\"\t\t\"\"\n\t}\n"
        }
        return text + "}\n"
    }

    func testReadsTheLibraryPathsUnescaped() {
        // Act
        let paths = SteamLibraries.libraryPaths(inVDF: vdf([#"C:\Program Files (x86)\Steam"#, #"S:\SteamLibrary"#]))

        // Assert
        XCTAssertEqual(paths, [#"C:\Program Files (x86)\Steam"#, #"S:\SteamLibrary"#])
    }

    func testAnSSDLibraryOnItsOwnDriveLetterIsFoundAfterTheBottlesOwn() throws {
        // Arrange: Steam ▸ Storage added S:\SteamLibrary, S: mapped to a folder on the SSD
        let ssd = root.appendingPathComponent("Volumes/Games/Windows Games", isDirectory: true)
        let library = ssd.appendingPathComponent("SteamLibrary/steamapps", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let prefix = try makePrefix(vdf: vdf([#"C:\Program Files (x86)\Steam"#, #"S:\SteamLibrary"#]),
                                    extraDrive: ("s", ssd))

        // Act
        let folders = SteamLibraries.steamappsFolders(prefix: prefix).map { $0.standardizedFileURL.path }

        // Assert: the bottle's own library first, once, then the SSD's
        XCTAssertEqual(folders, [
            prefix.appendingPathComponent("drive_c/Program Files (x86)/Steam/steamapps").standardizedFileURL.path,
            library.standardizedFileURL.path,
        ])
    }

    func testALibraryOnAnUnpluggedDriveIsSkipped() throws {
        // Arrange: the drive letter points at a folder that isn't there (the SSD is unplugged)
        let gone = root.appendingPathComponent("Volumes/Unplugged", isDirectory: true)
        let prefix = try makePrefix(vdf: vdf([#"C:\Program Files (x86)\Steam"#, #"S:\SteamLibrary"#]),
                                    extraDrive: ("s", gone))

        // Act
        let folders = SteamLibraries.steamappsFolders(prefix: prefix)

        // Assert
        XCTAssertEqual(folders.count, 1)
    }

    func testAZDrivePathMapsThroughTheMacRoot() throws {
        // Arrange: a library added as Z:\…, the whole Mac
        let prefix = try makePrefix(vdf: vdf([#"C:\Program Files (x86)\Steam"#]))

        // Act
        let mac = SteamLibraries.macPath(forWindowsPath: #"Z:\Volumes\Games\Lib"#, prefix: prefix)

        // Assert
        XCTAssertEqual(mac?.path, "/Volumes/Games/Lib")
    }

    func testAGameMovedToAnotherLibraryIsFoundThere() throws {
        // Arrange: JoJo's bottle stores the game's old C: location; Steam moved it to the SSD
        let ssd = root.appendingPathComponent("Volumes/Games/Windows Games", isDirectory: true)
        let moved = ssd.appendingPathComponent("SteamLibrary/steamapps/common/JoJo's Game/ASBR.exe")
        try FileManager.default.createDirectory(at: moved.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: moved.path, contents: Data())
        let prefix = try makePrefix(vdf: vdf([#"C:\Program Files (x86)\Steam"#, #"S:\SteamLibrary"#]),
                                    extraDrive: ("s", ssd))
        let old = prefix.appendingPathComponent("drive_c/Program Files (x86)/Steam/steamapps/common/JoJo's Game/ASBR.exe")

        // Act
        let found = SteamLibraries.relocated(old, prefix: prefix)

        // Assert
        XCTAssertEqual(found?.standardizedFileURL.path, moved.standardizedFileURL.path)
    }

    func testAMissingProgramOutsideASteamLibraryIsNotRelocated() throws {
        // Arrange: a program installed outside Steam, now missing
        let prefix = try makePrefix(vdf: vdf([#"C:\Program Files (x86)\Steam"#]))
        let gone = prefix.appendingPathComponent("drive_c/Games/Old/game.exe")

        // Act
        let found = SteamLibraries.relocated(gone, prefix: prefix)

        // Assert
        XCTAssertNil(found)
    }
}
