import Foundation

/// Finds installed Windows games inside a Wine prefix's `drive_c`.
///
/// Exists so that turning an installed game into its own bottle is a click rather than a research
/// task. Before this, a per-game bottle meant knowing the Steam app id or the exact path to the
/// shipping binary and typing one of them into Configuration by hand.
///
/// Scanning is deliberately shallow and bounded. A `drive_c` with a Steam library in it holds
/// hundreds of thousands of files, so this walks a fixed set of roots two levels deep rather than
/// enumerating the tree.
enum GameScanner {

    struct FoundGame: Identifiable, Hashable {
        /// The executable path — unique per game and stable across scans.
        var id: String { executable.path }
        let name: String
        let folder: URL
        let executable: URL
        let sizeBytes: Int
        /// Present only for Steam titles, read from the appmanifest.
        let appID: String?
        /// The prefix this game lives in, so a new bottle can point at the right one.
        let prefix: URL
        /// False while Steam is still downloading or updating it (its manifest's StateFlags lack
        /// the "fully installed" bit). The folder and even the .exe exist mid-download, so the
        /// scan finds such a game; auto-adding waits for this. Always true for non-Steam games.
        var isFullyInstalled: Bool = true

        var displaySize: String {
            ByteCountFormatter.string(fromByteCount: Int64(sizeBytes), countStyle: .file)
        }
    }

    // MARK: Exclusions

    /// Steam app ids that appear in `steamapps` but are not games.
    ///
    /// 228980 is "Steamworks Common Redistributables", installed beside almost every title. It has
    /// its own folder and a 187 MB `VC_redist.x64.exe`, so a size-based filter does not catch it —
    /// it listed as a game in the picker, twice, until named here. Shared with
    /// `AppModel.resolvedGame`, where the same id made a one-game prefix look ambiguous.
    static let nonGameAppIDs: Set<String> = [
        "228980",                                    // Steamworks Common Redistributables
        "1070560", "1391110", "1628350",             // Steam Linux Runtime
        "858280", "961940",                          // Proton
    ]

    /// Folders under `Program Files*` that are Windows itself, not games.
    private static let systemFolders: Set<String> = [
        "windows", "windows nt", "common files", "internet explorer", "windows defender",
        "windows mail", "windows media player", "windows photo viewer", "windows portable devices",
        "windowspowershell", "modifiablewindowsapps", "uninstall information", "msbuild",
        "reference assemblies", "microsoft", "microsoft.net", "dotnet", "application verifier",
        "steam",            // the CLIENT dir; steamapps/common is scanned separately
    ]

    /// Executables that ship beside games but are not the game.
    private static let noiseExecutables: [String] = [
        "unins", "setup", "vcredist", "dxsetup", "prereq", "redist", "dotnet", "oalinst",
        "crashreport", "crashpad", "launcher_installer", "directx", "installer", "uninstall",
        "reporter", "helper", "handler", "vc_redist", "ueprereqsetup", "easyanticheat",
    ]

    /// Folders inside a game that hold installers for other software. Not searched at all: Red Dead
    /// Redemption 2's `Redistributables` has a 110 MB Rockstar-Games-Launcher.exe, bigger than the
    /// 90 MB RDR2.exe and matching none of the names above, so Decanter took it for the game.
    private static let installerFolders: [String] = ["redist", "prereq", "__installer"]

    private static func isInstallerFolder(_ url: URL) -> Bool {
        let n = url.lastPathComponent.lowercased()
        return installerFolders.contains { n.contains($0) }
    }

    /// Steam's own programs. Never a game, not even as the fallback when a folder holds nothing
    /// else: a friend's sidebar (2026-11-16) had "steam" and "SteamSetup" bottles pointed at
    /// SteamSetup.exe, whose Play — and Launch Steam — waited minutes for a Steam sign-in and then
    /// ran Steam's installer.
    static let steamOwnExecutables: Set<String> = [
        "steam.exe", "steamsetup.exe", "steamwebhelper.exe", "steamservice.exe",
        "steamerrorreporter.exe", "steamerrorreporter64.exe", "steamsysinfo.exe",
        "gameoverlayui.exe", "gameoverlayui64.exe",
        // In Steam\bin: short checks it runs while starting, and helpers it runs beside a game.
        "gldriverquery.exe", "gldriverquery64.exe", "vulkandriverquery.exe",
        "vulkandriverquery64.exe", "hardwareupdater.exe", "steamxboxutil.exe",
        "steamxboxutil64.exe", "steam_monitor.exe", "x86launcher.exe", "x64launcher.exe",
        "fossilize-replay.exe", "fossilize-replay64.exe", "writeminidump.exe",
    ]

    /// True for one of `steamOwnExecutables`, given a Windows (`C:\…`) or macOS path.
    static func isSteamItself(_ path: String) -> Bool {
        let name = path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
        return steamOwnExecutables.contains(name.lowercased())
    }

    private static func isNoise(_ url: URL) -> Bool {
        let n = url.lastPathComponent.lowercased()
        return noiseExecutables.contains { n.contains($0) }
    }

    // MARK: Executable selection

    /// The largest `.exe` in a game folder, searched a bounded distance down.
    ///
    /// Shared with `AppModel.resolvedGame` so the picker and the launcher builder can never
    /// disagree about which binary a game means. Unreal titles ship a small shim at the top level
    /// beside the real one — Half Sword's is a 0.3 MB stub next to a 300 MB
    /// `Binaries/Win64/…-Shipping.exe` — so a top-level-only search picks wrong.
    ///
    /// BREADTH-FIRST, so the `fileLimit` budget is spent nearest the top, where executables live.
    /// It was a depth-first `FileManager.enumerator`, which visits entries in whatever order the
    /// directory lists them — on APFS that's hash order, not alphabetical. Resident Evil HD
    /// REMASTER (2026-10-27) lists its 5,339-entry `nativePC/` before the top-level `bhd.exe`, so
    /// the whole budget went into data files, no executable was found, and New Bottle silently
    /// left the game out (`GameScannerTests`).
    static func largestExecutable(in folder: URL, fileLimit: Int = 4000) -> URL? {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.fileSizeKey, .isDirectoryKey, .isPackageKey]
        func size(_ u: URL) -> Int { (try? u.resourceValues(forKeys: keys).fileSize) ?? 0 }

        var candidates: [URL] = []
        var level = [folder]
        var scanned = 0
        walk: while !level.isEmpty {
            var nextLevel: [URL] = []
            for dir in level {
                let items = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(keys),
                                                         options: [.skipsHiddenFiles])) ?? []
                for u in items {
                    scanned += 1
                    if scanned > fileLimit { break walk }
                    let values = try? u.resourceValues(forKeys: keys)
                    if values?.isDirectory == true {
                        if values?.isPackage != true, !isInstallerFolder(u) { nextLevel.append(u) }
                    } else if u.pathExtension.lowercased() == "exe", !isSteamItself(u.path) {
                        candidates.append(u)
                    }
                }
            }
            level = nextLevel
        }
        let real = candidates.filter { !isNoise($0) }
        return (real.isEmpty ? candidates : real).max(by: { size($0) < size($1) })
    }

    // MARK: Scanning

    /// Every game found in one prefix.
    static func scan(prefix: URL, steamAppIDs: [String: String] = [:]) -> [FoundGame] {
        let driveC = prefix.appendingPathComponent("drive_c", isDirectory: true)
        var results: [FoundGame] = []
        var seenFolders = Set<String>()

        // 1. Steam libraries — these carry real titles and app ids in their manifests.
        // Every library Steam knows, the prefix's own and any added on another drive.
        for steamApps in SteamLibraries.steamappsFolders(prefix: prefix) {
        let manifestNames = manifestIndex(at: steamApps)
        let common = steamApps.appendingPathComponent("common", isDirectory: true)
        for folder in subdirectories(of: common) {
            guard seenFolders.insert(folder.path).inserted else { continue }
            guard let exe = largestExecutable(in: folder) else { continue }
            let installDir = folder.lastPathComponent
            let match = manifestNames.first { $0.value.installDir == installDir }
            if let id = match?.key, nonGameAppIDs.contains(id) { continue }
            results.append(FoundGame(name: match?.value.name ?? installDir,
                                     folder: folder, executable: exe,
                                     sizeBytes: folderSize(folder),
                                     appID: match?.key, prefix: prefix,
                                     isFullyInstalled: match?.value.isFullyInstalled ?? true))
        }
        }

        // 2. Everything else a Windows installer might have used.
        let otherRoots = ["Program Files", "Program Files (x86)", "GOG Games", "Games",
                          "Epic Games", "Riot Games"]
        for root in otherRoots {
            let dir = driveC.appendingPathComponent(root, isDirectory: true)
            for folder in subdirectories(of: dir) {
                let lower = folder.lastPathComponent.lowercased()
                guard !systemFolders.contains(lower) else { continue }
                guard seenFolders.insert(folder.path).inserted else { continue }
                guard let exe = largestExecutable(in: folder, fileLimit: 1500) else { continue }
                // A game is not 2 MB. This is the main filter that keeps utilities and bundled
                // runtimes out of the list without needing to name every one of them.
                let bytes = folderSize(folder)
                guard bytes > 64 * 1024 * 1024 else { continue }
                results.append(FoundGame(name: folder.lastPathComponent, folder: folder,
                                         executable: exe, sizeBytes: bytes,
                                         appID: nil, prefix: prefix))
            }
        }

        return results.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    // MARK: Helpers

    private static func subdirectories(of url: URL) -> [URL] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey]
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]) else { return [] }
        return items.filter { (try? $0.resourceValues(forKeys: keys))?.isDirectory == true }
    }

    /// appid -> (installdir, name, fully installed?), read from every `appmanifest_*.acf` in a
    /// steamapps folder. "Fully installed" is bit 4 of `StateFlags`; a download or update in
    /// progress clears it (e.g. 1026), and a manifest without the field counts as installed.
    private static func manifestIndex(at steamApps: URL)
        -> [String: (installDir: String, name: String, isFullyInstalled: Bool)] {
        var out: [String: (String, String, Bool)] = [:]
        let names = (try? FileManager.default.contentsOfDirectory(atPath: steamApps.path)) ?? []
        for file in names where file.hasPrefix("appmanifest_") && file.hasSuffix(".acf") {
            let id = file.replacingOccurrences(of: "appmanifest_", with: "")
                .replacingOccurrences(of: ".acf", with: "")
            guard let text = try? String(contentsOf: steamApps.appendingPathComponent(file),
                                         encoding: .utf8) else { continue }
            let installDir = value("installdir", in: text) ?? ""
            let name = value("name", in: text) ?? installDir
            let installed = value("StateFlags", in: text).flatMap(Int.init).map { $0 & 4 != 0 } ?? true
            if !installDir.isEmpty { out[id] = (installDir, name, installed) }
        }
        return out
    }

    private static func value(_ key: String, in text: String) -> String? {
        let pattern = "\"\(key)\"\\s*\"([^\"]*)\""
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let m = regex.firstMatch(in: text, range: range), m.numberOfRanges >= 2,
              let r = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }

    /// Approximate folder size. Bounded like everything else here — a full walk of a 24 GB Steam
    /// library per candidate would make the picker unusable.
    private static func folderSize(_ url: URL, fileLimit: Int = 3000) -> Int {
        let keys: Set<URLResourceKey> = [.fileSizeKey]
        guard let e = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return 0 }
        var total = 0, scanned = 0
        for case let u as URL in e {
            scanned += 1
            if scanned > fileLimit { break }
            total += (try? u.resourceValues(forKeys: keys).fileSize) ?? 0
        }
        return total
    }
}
