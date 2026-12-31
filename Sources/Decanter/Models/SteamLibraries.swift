import Foundation

/// The Steam library folders a prefix's Steam uses: its own `C:\Program Files (x86)\Steam`, plus any
/// added in Steam ▸ Settings ▸ Storage (an external SSD, say), read from `libraryfolders.vdf` and
/// mapped to macOS paths through the prefix's drive letters (`dosdevices`).
///
/// Decanter used to look only in the prefix's own library, so a game moved to an SSD with Steam's
/// Storage manager lost its sidebar entry, its Play button and its DXMT DLLs (2026-12-30). Only
/// libraries that are present count: one on an unplugged drive is skipped, as Steam itself shows it
/// as unavailable.
enum SteamLibraries {
    /// Each library's `steamapps` folder that exists right now, the prefix's own first.
    static func steamappsFolders(prefix: URL) -> [URL] {
        let own = prefix.appendingPathComponent("drive_c/Program Files (x86)/Steam/steamapps", isDirectory: true)
        var folders = [own]
        func key(_ url: URL) -> String { url.standardizedFileURL.resolvingSymlinksInPath().path.lowercased() }
        let vdf = own.appendingPathComponent("libraryfolders.vdf")
        if let text = try? String(contentsOf: vdf, encoding: .utf8) {
            for windowsPath in libraryPaths(inVDF: text) {
                guard let mac = macPath(forWindowsPath: windowsPath, prefix: prefix) else { continue }
                let steamapps = mac.appendingPathComponent("steamapps", isDirectory: true)
                guard !folders.contains(where: { key($0) == key(steamapps) }) else { continue }
                folders.append(steamapps)
            }
        }
        return folders.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// The `"path"` values in a libraryfolders.vdf, unescaped (VDF writes `\` as `\\`).
    static func libraryPaths(inVDF text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #""path"\s+"((?:[^"\\]|\\.)*)""#) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            Range(match.range(at: 1), in: text).map { text[$0].replacingOccurrences(of: "\\\\", with: "\\") }
        }
    }

    /// Where a game that Steam's Storage manager moved now lives: a missing
    /// `…/steamapps/common/<game>/…` path is looked up in every library that is present. A bottle
    /// stores its game file's location (JoJo's starts ASBR.exe directly, past the anti-cheat), and
    /// that stored C: path went stale when the game moved to the SSD (2026-12-31). Nil for a path
    /// outside a Steam library, or when no library has the game.
    static func relocated(_ executable: URL, prefix: URL) -> URL? {
        let parts = executable.standardizedFileURL.pathComponents
        let lower = parts.map { $0.lowercased() }
        guard let i = lower.indices.dropLast().last(where: { lower[$0] == "steamapps" && lower[$0 + 1] == "common" }),
              i + 2 < parts.count else { return nil }
        let inLibrary = parts[(i + 2)...]
        return steamappsFolders(prefix: prefix)
            .map { inLibrary.reduce($0.appendingPathComponent("common", isDirectory: true)) { $0.appendingPathComponent($1) } }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// `S:\SteamLibrary` → the macOS folder, through `<prefix>/dosdevices/s:` (a symlink, absolute or
    /// relative to `dosdevices`). Nil when that drive letter isn't mapped.
    static func macPath(forWindowsPath path: String, prefix: URL) -> URL? {
        let chars = Array(path)
        guard chars.count >= 2, chars[1] == ":", chars[0].isLetter else { return nil }
        let dosdevices = prefix.appendingPathComponent("dosdevices", isDirectory: true)
        let link = dosdevices.appendingPathComponent("\(chars[0].lowercased()):")
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path) else { return nil }
        let base = target.hasPrefix("/") ? URL(fileURLWithPath: target, isDirectory: true)
                                         : dosdevices.appendingPathComponent(target, isDirectory: true)
        let parts = String(chars.dropFirst(2)).split(separator: "\\").map(String.init)
        return parts.reduce(base.standardizedFileURL) { $0.appendingPathComponent($1, isDirectory: true) }
    }
}
