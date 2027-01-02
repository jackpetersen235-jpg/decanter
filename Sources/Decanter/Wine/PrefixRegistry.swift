import Foundation

/// One change under HKEY_CURRENT_USER: a string value to set, or a value to delete.
struct RegistryEdit: Equatable {
    /// The key below HKEY_CURRENT_USER, single backslashes: `Software\Wine\Explorer`.
    let key: String
    let name: String
    /// nil deletes the value.
    let value: String?

    static func set(_ key: String, _ name: String, _ value: String) -> RegistryEdit {
        RegistryEdit(key: key, name: name, value: value)
    }
    static func delete(_ key: String, _ name: String) -> RegistryEdit {
        RegistryEdit(key: key, name: name, value: nil)
    }
}

/// Puts per-game settings into a prefix's registry, as little as it can get away with.
///
/// Every launch re-asserts them (F4: what the UI shows must really be on disk), and that was one
/// `wine reg add` per value: 22 of them, about 95 seconds, before Steam even started on a prefix with
/// seven games (2027-01-01). Now:
///   - nothing runs when the settings file already says the right thing. Only `user.reg` itself is
///     trusted for that, and only while no wineserver runs in the prefix. `reg query` is not (F10:
///     it was caught lying), and neither is the file while a server runs, which keeps its own copy;
///   - otherwise everything that differs goes in with ONE `reg import`.
enum PrefixRegistry {

    private static let header = "WINE REGISTRY Version 2"

    /// Makes `edits` true in `bottle`'s prefix. Returns whether they are.
    static func apply(_ edits: [RegistryEdit], to bottle: Bottle,
                      using installation: WineInstallation, environment: [String: String]) async -> Bool {
        let needed = needed(edits, prefix: bottle.url, isCrossOver: installation.isCrossOver)
        guard !needed.isEmpty else { return true }

        // Inside C: so that Windows can find it whatever drives the prefix maps.
        let name = "decanter-\(UUID().uuidString).reg"
        let folder = bottle.driveC.appendingPathComponent("windows/temp", isDirectory: true)
        let file = folder.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try importFile(for: needed).write(to: file)
        } catch {
            NSLog("Decanter: couldn't write \(file.path): \(error.localizedDescription)")
            return false
        }
        defer { try? FileManager.default.removeItem(at: file) }
        let result = try? await Shell.run(installation.loader,
                                          arguments: ["reg", "import", #"C:\windows\temp\"# + name],
                                          environment: environment)
        return result?.succeeded == true
    }

    /// The edits that still have to be written. All of them unless the file can be trusted.
    private static func needed(_ edits: [RegistryEdit], prefix: URL, isCrossOver: Bool) -> [RegistryEdit] {
        // CrossOver keeps its server's folder elsewhere, so there is no telling whether it runs.
        guard !isCrossOver, !isServerRunning(prefix: prefix),
              let data = try? Data(contentsOf: prefix.appendingPathComponent("user.reg")) else { return edits }
        return pending(edits, inUserReg: data)
    }

    // MARK: Per-game keys

    /// Wine's settings for one program only. ⚠️ Never the prefix-wide key: Steam shares the prefix.
    static func appKey(_ executable: String, _ subkey: String) -> String {
        ["Software", "Wine", "AppDefaults", executable, subkey].joined(separator: "\\")
    }

    /// Whose copy of each DLL Wine loads, for one game's executable only.
    static func dllOverrides(_ dlls: [String], to value: String, forExecutable executable: String) -> [RegistryEdit] {
        dlls.map { .set(appKey(executable, "DllOverrides"), $0, value) }
    }

    // MARK: Is a wineserver running?

    /// wineserver locks `/tmp/.wine-<uid>/server-<device>-<inode>/lock` while it runs, and saves the
    /// registry before it lets go. It is how Wine itself tells.
    static func isServerRunning(prefix: URL,
                                serverRoot: URL = URL(fileURLWithPath: "/tmp/.wine-\(getuid())")) -> Bool {
        var info = stat()
        guard stat(prefix.path, &info) == 0 else { return false }
        let folder = "server-" + String(UInt32(bitPattern: info.st_dev), radix: 16)
            + "-" + String(info.st_ino, radix: 16)
        let lockFile = serverRoot.appendingPathComponent(folder).appendingPathComponent("lock")
        let descriptor = open(lockFile.path, O_RDWR)
        guard descriptor >= 0 else { return errno != ENOENT }   // no folder: never ran since the Mac started
        defer { close(descriptor) }
        var lock = flock(l_start: 0, l_len: 1, l_pid: 0, l_type: Int16(F_WRLCK), l_whence: Int16(SEEK_SET))
        guard fcntl(descriptor, F_GETLK, &lock) == 0 else { return true }
        return lock.l_type != Int16(F_UNLCK)
    }

    // MARK: Reading user.reg

    /// The edits `userReg` doesn't already show. Anything that can't be read counts as not there yet.
    static func pending(_ edits: [RegistryEdit], inUserReg userReg: Data) -> [RegistryEdit] {
        guard let text = String(data: userReg, encoding: .utf8), text.hasPrefix(header) else { return edits }
        let keys = Set(edits.map { $0.key.lowercased() })
        let current = values(in: text, ofKeys: keys)
        return edits.filter { edit in
            let found = current[edit.key.lowercased()]?[edit.name.lowercased()]
            guard let value = edit.value else { return found != nil }
            return found != .string(value)
        }
    }

    private enum Found: Equatable {
        case string(String)
        /// A number, binary data or an expandable string. Never equal to what is being set.
        case other
    }

    /// The values of `keys`, all names lowercased. The file is a list of `[key] timestamp` lines, each
    /// followed by its `"name"=value` lines.
    private static func values(in text: String, ofKeys keys: Set<String>) -> [String: [String: Found]] {
        var result: [String: [String: Found]] = [:]
        var currentKey: String?
        for line in text.split(whereSeparator: \.isNewline) {
            if line.first == "[" {
                let key = unescape(line.dropFirst(), until: "]").text.lowercased()
                currentKey = keys.contains(key) ? key : nil
            } else if let currentKey, line.first == "\"" {
                let name = unescape(line.dropFirst(), until: "\"")
                let value = name.rest.dropFirst()                       // the "="
                let found: Found = value.first == "\""
                    ? .string(unescape(value.dropFirst(), until: "\"").text) : .other
                result[currentKey, default: [:]][name.text.lowercased()] = found
            }
        }
        return result
    }

    /// Undoes Wine's escaping (`\\`, `\"`, `\]`, `\x2019`, `\n`…) up to an unescaped `end`.
    private static func unescape(_ text: Substring, until end: Character) -> (text: String, rest: Substring) {
        var units: [UInt16] = []
        var index = text.startIndex
        while index < text.endIndex, text[index] != end {
            let character = text[index]
            index = text.index(after: index)
            guard character == "\\", index < text.endIndex else {
                units.append(contentsOf: String(character).utf16)
                continue
            }
            let escaped = text[index]
            index = text.index(after: index)
            switch escaped {
            case "x":
                let digits = text[index...].prefix(4).prefix { $0.isHexDigit }
                units.append(UInt16(digits, radix: 16) ?? 0)
                index = digits.endIndex
            case "n": units.append(10)
            case "r": units.append(13)
            case "t": units.append(9)
            default: units.append(contentsOf: String(escaped).utf16)
            }
        }
        let rest = index < text.endIndex ? text[text.index(after: index)...] : text[index...]
        return (String(decoding: units, as: UTF16.self), rest)
    }

    // MARK: Writing the import

    /// A `.reg` file, in the encoding Windows' own registry editor saves (so accents survive).
    static func importFile(for edits: [RegistryEdit]) -> Data {
        var lines = ["Windows Registry Editor Version 5.00", ""]
        var keys: [String] = []
        for edit in edits where !keys.contains(edit.key) { keys.append(edit.key) }
        for key in keys {
            lines.append("[HKEY_CURRENT_USER\\\(key)]")
            for edit in edits where edit.key == key {
                lines.append(quoted(edit.name) + "=" + (edit.value.map(quoted) ?? "-"))
            }
            lines.append("")
        }
        lines.append("")
        let text = lines.joined(separator: "\r\n")
        return Data([0xff, 0xfe]) + text.utf16.flatMap { [UInt8($0 & 0xff), UInt8($0 >> 8)] }
    }

    private static func quoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}
