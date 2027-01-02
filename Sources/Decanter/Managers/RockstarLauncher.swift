import Foundation

/// Rockstar's launcher, which Red Dead Redemption 2 starts through, draws its windows with a copy of
/// Chrome that needs `IsWindowArranged`, a Windows function Wine 10 doesn't have. Windows programs
/// don't start at all with a needed function missing, so the launcher closed without a word.
enum RockstarLauncher {

    enum RepairError: LocalizedError {
        case unexpectedLayout(URL)
        var errorDescription: String? {
            switch self {
            case .unexpectedLayout(let url):
                return "\(url.lastPathComponent) isn't laid out as expected, so it was left alone."
            }
        }
    }

    private static let missing = Data("IsWindowArranged\0".utf8)
    /// A function Wine does have, and that gives the harmless answer "no" when asked about a window:
    /// it takes one handle and returns true only for a menu. Padded so nothing else in the file moves.
    private static let replacement: Data = {
        let name = Data("IsMenu".utf8)
        return name + Data(count: missing.count - name.count)
    }()

    static func browserLibrary(inDriveC driveC: URL) -> URL {
        driveC.appendingPathComponent("Program Files/Rockstar Games/Social Club/libcef.dll")
    }

    /// Point the launcher's browser at a function Wine has. Returns false when there was nothing to
    /// do. Called before every launch, because the launcher updates itself and brings the original back.
    static func repairBrowser(at url: URL) throws -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        let contents = try Data(contentsOf: url, options: .mappedIfSafe)
        guard let found = contents.range(of: missing) else { return false }
        guard contents.range(of: missing, in: found.upperBound..<contents.endIndex) == nil else {
            throw RepairError.unexpectedLayout(url)
        }
        let file = try FileHandle(forUpdating: url)
        defer { try? file.close() }
        try file.seek(toOffset: UInt64(found.lowerBound - contents.startIndex))
        try file.write(contentsOf: replacement)
        return true
    }
}
