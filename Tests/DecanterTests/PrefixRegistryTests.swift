import XCTest
@testable import Decanter

/// Launch Steam used to write every game's graphics settings one `wine reg add` at a time, on every
/// launch. These pin the two things that make it fast without giving up what F4 guarantees (a setting
/// the UI shows is really on disk): one import for everything, and no write at all only when the
/// settings file, read while no Windows process runs, already says the right thing.
final class PrefixRegistryTests: XCTestCase {

    private let sekiro = #"Software\Wine\AppDefaults\sekiro.exe\DllOverrides"#

    /// Laid out as Wine writes user.reg, `#time` lines and doubled backslashes included.
    private let userReg = #"""
    WINE REGISTRY Version 2
    ;; All keys relative to REGISTRY\\User\\S-1-5-21-0-0-0-1000

    #arch=win64

    [Software\\Microsoft\\Windows\\CurrentVersion\\Run] 1785656637
    #time=1dd2252ad1d0654
    "Steam"="\"C:\\Program Files (x86)\\Steam\\steam.exe\" -silent"

    [Software\\Wine\\AppDefaults\\Caf\xe9 \x2019s.exe\\DllOverrides] 1784246679
    "d3d11"="native,builtin"

    [Software\\Wine\\AppDefaults\\popcapgame1.exe\\Direct3D] 1786588273
    #time=1dd2acbcf48efe6

    [Software\\Wine\\AppDefaults\\sekiro.exe\\DllOverrides] 1784246679
    #time=1dd157fdc303f04
    "d3d10core"="native,builtin"
    "d3d11"="native,builtin"
    "dxgi"="builtin"
    "LogPixels"=dword:00000060
    """#

    private func pending(_ edits: [RegistryEdit]) -> [RegistryEdit] {
        PrefixRegistry.pending(edits, inUserReg: Data(userReg.utf8))
    }

    // MARK: What is already right

    func testAValueThatIsAlreadyRightNeedsNoWrite() {
        XCTAssertEqual(pending([.set(sekiro, "d3d11", "native,builtin")]), [])
    }

    func testKeyAndValueNamesIgnoreCaseAsWindowsDoes() {
        XCTAssertEqual(pending([.set(#"SOFTWARE\wine\AppDefaults\Sekiro.EXE\DllOverrides"#, "D3D11", "native,builtin")]), [])
    }

    func testAnotherValueAMissingValueAndAMissingKeyAreAllWritten() {
        let edits: [RegistryEdit] = [
            .set(sekiro, "dxgi", "native,builtin"),
            .set(sekiro, "d3d12", "builtin"),
            .set(#"Software\Wine\AppDefaults\new.exe\DllOverrides"#, "dxgi", "native,builtin"),
            .set(sekiro, "LogPixels", "96"),
        ]
        XCTAssertEqual(pending(edits), edits)
    }

    func testOnlyAValueThatIsThereNeedsDeleting() {
        let run = #"Software\Microsoft\Windows\CurrentVersion\Run"#
        XCTAssertEqual(pending([.delete(run, "Steam")]), [.delete(run, "Steam")])
        XCTAssertEqual(pending([.delete(run, "Other"),
                                .delete(#"Software\Wine\AppDefaults\popcapgame1.exe\Direct3D"#, "renderer"),
                                .delete(#"Software\Wine\Explorer"#, "Desktop")]), [])
    }

    func testNamesWithAccentsAndQuotesAreReadAsWineEscapesThem() {
        XCTAssertEqual(pending([.set("Software\\Wine\\AppDefaults\\Caf\u{e9} \u{2019}s.exe\\DllOverrides",
                                     "d3d11", "native,builtin")]), [])
        XCTAssertEqual(pending([.set(#"Software\Microsoft\Windows\CurrentVersion\Run"#, "Steam",
                                     #""C:\Program Files (x86)\Steam\steam.exe" -silent"#)]), [])
    }

    /// Not being able to read the file must mean "write", never "nothing to do".
    func testAnUnreadableFileMeansWriteEverything() {
        let edits: [RegistryEdit] = [.set(sekiro, "d3d11", "native,builtin"), .delete(sekiro, "nothing")]
        for data in [Data(), Data("something else".utf8), Data([0xff, 0xfe, 0x00])] {
            XCTAssertEqual(PrefixRegistry.pending(edits, inUserReg: data), edits)
        }
    }

    // MARK: The one import

    func testAllEditsGoIntoOneFileGroupedByKey() throws {
        let file = PrefixRegistry.importFile(for: [
            .set(sekiro, "d3d11", "native,builtin"),
            .delete(#"Software\Wine\Explorer"#, "Desktop"),
            .set(sekiro, "dxgi", #"a\b "c""#),
        ])
        XCTAssertEqual(Array(file.prefix(2)), [0xff, 0xfe])
        let text = try XCTUnwrap(String(data: file.dropFirst(2), encoding: .utf16LittleEndian))
        XCTAssertEqual(text, [
            "Windows Registry Editor Version 5.00", "",
            #"[HKEY_CURRENT_USER\Software\Wine\AppDefaults\sekiro.exe\DllOverrides]"#,
            #""d3d11"="native,builtin""#, #""dxgi"="a\\b \"c\"""#, "",
            #"[HKEY_CURRENT_USER\Software\Wine\Explorer]"#, #""Desktop"=-"#, "", "",
        ].joined(separator: "\r\n"))
    }

    /// The backslash between AppDefaults and the program went missing twice before, each time writing
    /// to a key nothing reads while reporting success.
    func testGraphicsOverridesGoToTheGamesOwnKey() {
        XCTAssertEqual(PrefixRegistry.dllOverrides(["d3d11", "dxgi"], to: "builtin", forExecutable: "Peggle.exe"), [
            .set(#"Software\Wine\AppDefaults\Peggle.exe\DllOverrides"#, "d3d11", "builtin"),
            .set(#"Software\Wine\AppDefaults\Peggle.exe\DllOverrides"#, "dxgi", "builtin"),
        ])
    }

    // MARK: Is Windows running in this prefix?

    /// wineserver holds a lock on `/tmp/.wine-<uid>/server-<device>-<inode>/lock` for as long as it
    /// runs, and writes user.reg before it lets go. Only then is the file the whole truth.
    func testAPrefixWhoseServerLockIsHeldIsRunning() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrefixRegistryTests-\(UUID().uuidString)", isDirectory: true)
        let prefix = root.appendingPathComponent("prefix", isDirectory: true)
        try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertFalse(PrefixRegistry.isServerRunning(prefix: prefix, serverRoot: root))

        var info = stat()
        XCTAssertEqual(stat(prefix.path, &info), 0)
        let folder = root.appendingPathComponent(String(format: "server-%lx-%lx", Int(info.st_dev), Int(info.st_ino)))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let lock = folder.appendingPathComponent("lock")
        try Data().write(to: lock)
        XCTAssertFalse(PrefixRegistry.isServerRunning(prefix: prefix, serverRoot: root), "a stale lock file")

        // A process never sees its OWN fcntl locks, so another one has to hold it, as wineserver does.
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        holder.arguments = ["-e", """
            use Fcntl; open(my $f, '+<', $ARGV[0]) or die;
            my $l = pack('q q i s s', 0, 1, 0, F_WRLCK, 0); fcntl($f, F_SETLK, $l) or die "$!";
            $| = 1; print "held\\n"; sleep 30;
            """, lock.path]
        let pipe = Pipe()
        holder.standardOutput = pipe
        try holder.run()
        defer { holder.terminate() }
        XCTAssertEqual(String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self), "held\n")
        XCTAssertTrue(PrefixRegistry.isServerRunning(prefix: prefix, serverRoot: root))
    }
}
