import Foundation

/// Puts the movie decoders games need into Decanter's Wine engines.
///
/// Wine hands every movie a game plays (.wmv, .mp4, .avi, .mpg …) to GStreamer. The engine Decanter
/// downloads has the bridge (`winegstreamer.so`) but not GStreamer, so a game that opens with a movie
/// waited on a black window forever: Resident Evil HD Remaster, 2026-12-31, fixed at first by
/// installing the official 738 MB package by hand. Decanter now carries the ~45 MB of it Wine uses
/// (`Scripts/build-video-support.sh`) and unpacks it into the engine, where every way of starting a
/// game finds it: no environment variable that a running Steam wouldn't pass on.
///
/// Layout, relative to an engine's `Libraries/Wine/lib`:
///   - `gstreamer/` holds everything, apart from the engine's own libraries on purpose: four of its
///     files (libz, libbz2, libffi, libintl) share a name with something Wine or macOS has.
///   - `wine/x86_64-unix/` gets links to only what the bridge itself links to. That folder is the
///     first place the bridge looks, ahead of a GStreamer installed on the Mac, and macOS follows the
///     links, so GStreamer finds the rest and its plugins beside the real files.
@MainActor
enum VideoSupport {
    nonisolated static let archiveName = "gstreamer.tar.xz"
    nonisolated static let versionName = "VERSION.txt"
    nonisolated static let registryName = "registry.bin"
    nonisolated static let stagingName = ".gstreamer.installing"
    /// What `otool -L winegstreamer.so` lists.
    nonisolated static let bridgeLibraries = [
        "libglib-2.0.0.dylib", "libgobject-2.0.0.dylib", "libgstaudio-1.0.0.dylib",
        "libgstbase-1.0.0.dylib", "libgstreamer-1.0.0.dylib", "libgsttag-1.0.0.dylib",
        "libgstvideo-1.0.0.dylib", "libintl.8.dylib",
    ]
    /// The Windows Media Video decoder: in the last plugin to load, behind the biggest libraries.
    private nonisolated static let decoderToCheck = "avdec_wmv3"

    private static let unpackTimeout: TimeInterval = 120
    /// The first load makes Rosetta translate every library: 18 s on an M5, longer on older Macs.
    private static let checkTimeout: TimeInterval = 180

    nonisolated static func folder(inWineLib lib: URL) -> URL {
        lib.appendingPathComponent("gstreamer", isDirectory: true)
    }

    private nonisolated static func wineLib(ofEngine libraries: URL) -> URL {
        libraries.appendingPathComponent("Wine/lib", isDirectory: true)
    }

    private nonisolated static func bridgeFolder(ofEngine libraries: URL) -> URL {
        wineLib(ofEngine: libraries).appendingPathComponent("wine/x86_64-unix", isDirectory: true)
    }

    /// False for an engine without Wine's GStreamer bridge: there is nothing to install for.
    nonisolated static func isSupported(engine libraries: URL) -> Bool {
        FileManager.default.fileExists(
            atPath: bridgeFolder(ofEngine: libraries).appendingPathComponent("winegstreamer.so").path)
    }

    /// True when `engine` has the same build as `bundle` and every link the bridge needs works.
    nonisolated static func isInstalled(from bundle: URL, inEngine libraries: URL) -> Bool {
        let installed = folder(inWineLib: wineLib(ofEngine: libraries)).appendingPathComponent(versionName)
        let bridge = bridgeFolder(ofEngine: libraries)
        return FileManager.default.contentsEqual(
            atPath: bundle.appendingPathComponent(versionName).path, andPath: installed.path)
            // `fileExists` follows links, so a dangling one counts as missing.
            && bridgeLibraries.allSatisfy {
                FileManager.default.fileExists(atPath: bridge.appendingPathComponent($0).path)
            }
    }

    /// Unpacks `bundle` into `engine`, replacing an older copy. Unpacks beside the destination and
    /// swaps it in, so a failure never leaves half of it behind.
    static func install(from bundle: URL, intoEngine libraries: URL) async throws {
        let fm = FileManager.default
        let lib = wineLib(ofEngine: libraries)
        // One fixed name, cleared first: Decanter may have been quit halfway through the last try.
        let staging = lib.appendingPathComponent(stagingName, isDirectory: true)
        if fm.fileExists(atPath: staging.path) { try fm.removeItem(at: staging) }
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        let result = try await Shell.run(
            URL(fileURLWithPath: "/usr/bin/tar"),
            arguments: ["-xJf", bundle.appendingPathComponent(archiveName).path, "-C", staging.path],
            timeout: unpackTimeout)
        guard result.succeeded else { throw VideoSupportError.unpack(result.stderr) }

        let unpacked = folder(inWineLib: staging)
        for name in bridgeLibraries where !fm.fileExists(atPath: unpacked.appendingPathComponent(name).path) {
            throw VideoSupportError.incomplete(name)
        }
        // A downloaded Decanter is quarantined, and so is what it unpacks; macOS would refuse to load it.
        try Quarantine.strip(unpacked)

        let destination = folder(inWineLib: lib)
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        try fm.moveItem(at: unpacked, to: destination)

        let bridge = bridgeFolder(ofEngine: libraries)
        for name in bridgeLibraries {
            let link = bridge.appendingPathComponent(name)
            // Not `fileExists`: it says no for a dangling link, which would then block the new one.
            if (try? fm.attributesOfItem(atPath: link.path)) != nil { try fm.removeItem(at: link) }
            try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "../../gstreamer/\(name)")
        }
    }

    /// Loads the installed decoders once and says whether they work on this Mac. Also does the slow
    /// first-time work, so the first movie doesn't open on a long black screen.
    static func check(engine libraries: URL) async -> Bool {
        let gstreamer = folder(inWineLib: wineLib(ofEngine: libraries))
        let environment = ProcessInfo.processInfo.environment.merging(
            ["GST_REGISTRY_1_0": gstreamer.appendingPathComponent(registryName).path]) { $1 }
        let result = try? await Shell.run(gstreamer.appendingPathComponent("gst-inspect-1.0"),
                                          arguments: ["--exists", decoderToCheck],
                                          environment: environment, timeout: checkTimeout)
        return result?.succeeded == true
    }

    private static var installing: Task<[URL: String], Never>?

    /// Installs into every engine in `engines` that needs it, and returns what went wrong, by engine.
    /// Quick when there is nothing to do, so it can run before every launch: that is how an engine
    /// set up by an older Decanter gets its decoders. A second caller waits for the first.
    static func ensureInstalled(from bundle: URL, inEngines engines: [URL]) async -> [URL: String] {
        if let installing { return await installing.value }
        let pending = engines.filter { isSupported(engine: $0) && !isInstalled(from: bundle, inEngine: $0) }
        guard !pending.isEmpty else { return [:] }

        let task = Task { () -> [URL: String] in
            var failures: [URL: String] = [:]
            for engine in pending {
                do { try await install(from: bundle, intoEngine: engine) }
                catch { failures[engine] = error.localizedDescription }
            }
            return failures
        }
        installing = task
        let failures = await task.value
        installing = nil

        // Not awaited: a game may start meanwhile, and its first movie is then only slower to open.
        for engine in pending where failures[engine] == nil { Task { await check(engine: engine) } }
        return failures
    }
}

enum VideoSupportError: LocalizedError {
    case unpack(String)
    case incomplete(String)

    var errorDescription: String? {
        switch self {
        case .unpack(let detail): return "Couldn't unpack the movie decoders. \(detail)"
        case .incomplete(let name): return "Decanter's copy of the movie decoders is missing \(name)."
        }
    }
}
