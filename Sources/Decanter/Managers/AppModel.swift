import Foundation
import SwiftUI
import AppKit

/// Central observable state + all user-facing actions. Views read from and call into this.
@MainActor
final class AppModel: ObservableObject {

    // MARK: Published state
    @Published var bottles: [Bottle] = []

    /// What the last `rescanInstallations()` found. Set by the model itself so that no button
    /// which triggers a rescan can silently do nothing visible.
    @Published var lastRescanMessage: String?

    @Published var installations: [WineInstallation] = []
    @Published var selectedBottleID: Bottle.ID?
    @Published var activeConsole: TaskConsole?
    @Published var isRosettaInstalled: Bool = SystemChecks.isRosettaInstalled

    /// Bottles whose game/Steam is starting up. Drives the button state and prevents a second
    /// click from spawning a duplicate before the first launch has fully come up.
    @Published private(set) var launchingBottleIDs: Set<Bottle.ID> = []

    /// Bottles whose first wineboot is running right now. A bottle is saved before its wineboot
    /// starts, so `isInitialized == false` alone can't tell "being set up" from "setup was cut
    /// short" — this can. Never persisted: after a relaunch nothing is booting, by definition.
    @Published private(set) var bootingBottleIDs: Set<Bottle.ID> = []

    func setupState(of bottle: Bottle) -> BottleSetupState {
        .of(isInitialized: bottle.isInitialized, isBooting: bootingBottleIDs.contains(bottle.id))
    }

    // MARK: Games appear by themselves

    /// Games the user deleted from the sidebar, as `AutoAddGames.key`s, so auto-adding never brings
    /// them back. Kept in UserDefaults, not bottles.json: it's a record of what NOT to show.
    private static let dismissedGamesKey = "dismissedAutoAddedGames"
    private var dismissedAutoGames: Set<String> {
        get { Set(Paths.settings.stringArray(forKey: Self.dismissedGamesKey) ?? []) }
        set { Paths.settings.set(newValue.sorted(), forKey: Self.dismissedGamesKey) }
    }
    private var isAutoAdding = false

    private func setDismissed(_ dismissed: Bool, gameOf bottle: Bottle) {
        guard let appID = resolvedGame(for: bottle)?.appID ?? bottle.settings.steamAppID else { return }
        let key = AutoAddGames.key(appID: appID, prefix: bottle.url)
        if dismissed { dismissedAutoGames.insert(key) } else { dismissedAutoGames.remove(key) }
    }

    /// Give every finished Steam game without a bottle one, so a game installed in Steam shows up
    /// in the sidebar with a Play button — no "+" step, the way CrossOver lists installed games.
    /// Called when the window appears and whenever Decanter comes back to the front, which is the
    /// moment after someone installs a game in Steam and switches back. Never changes the selection
    /// and never re-adds a game the user deleted (`AutoAddGames`).
    func addNewlyInstalledGames() async {
        guard defaultInstallation != nil, !isAutoAdding else { return }
        isAutoAdding = true
        defer { isAutoAdding = false }
        var seen = Set<String>()
        let prefixes = bottles.filter { $0.isInitialized && !$0.settings.usesDirectX12Engine }
            .map(\.url.standardizedFileURL)
            .filter { seen.insert(PrefixSharing.key(for: $0)).inserted }
        guard !prefixes.isEmpty else { return }
        let found = await Task.detached { AppModel.scanForGames(in: prefixes) }.value
        let played = Set(bottles.compactMap { resolvedGame(for: $0)?.appID ?? $0.settings.steamAppID })
        let toAdd = AutoAddGames.gamesToAdd(found, alreadyHasBottle: { self.existingBottle(for: $0) != nil },
                                            appIDsWithBottles: played, dismissed: dismissedAutoGames)
        for game in toAdd { createBottle(named: game.name, for: game, select: false) }
    }

    // MARK: Steam's first launch

    /// How far Steam's first-launch self-download has got for this bottle, as (done, total) bytes;
    /// nil before Steam has queued anything. Read fresh on every call — the bottle view polls it
    /// while Steam is starting (`SteamBootstrapProgress` explains where the numbers come from).
    func steamBootstrapProgress(for bottle: Bottle) -> (done: Int64, total: Int64)? {
        let steam = bottle.driveC.appendingPathComponent("Program Files (x86)/Steam", isDirectory: true)
        guard let data = try? Data(contentsOf: steam.appendingPathComponent("logs/bootstrap_log.txt"))
        else { return nil }
        let packages = SteamBootstrapProgress.pendingPackages(inLog: String(decoding: data, as: UTF8.self))
        let folder = steam.appendingPathComponent("package", isDirectory: true)
        let progress = SteamBootstrapProgress.progress(of: packages) { name in
            let attributes = try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(name).path)
            return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        }
        return progress.total > 0 ? progress : nil
    }

    // MARK: Updates

    /// A newer release found by the quiet check at launch. The sidebar shows an "Update to …"
    /// button while this is set — an offer in place, not an alert when the app starts (HIG).
    @Published private(set) var availableUpdate: UpdateCheck.Release?

    /// At launch: look once, say nothing unless there's something newer. A failed check (offline,
    /// GitHub down) stays silent here; Check for Updates… reports it.
    func checkForUpdatesQuietly() async {
        availableUpdate = try? await Updater.check()
    }

    /// Decanter ▸ Check for Updates…: always answers, and asks before installing anything.
    func checkForUpdatesInteractively() async {
        let release: UpdateCheck.Release?
        do { release = try await Updater.check() } catch {
            let console = openConsole(title: "Check for Updates")
            console.append("Couldn't check for updates: \(error.localizedDescription)")
            console.append("Check your internet connection and try again.")
            console.finish(1)
            return
        }
        availableUpdate = release
        guard let release else {
            let console = openConsole(title: "Check for Updates")
            console.append("Decanter \(Updater.currentVersion) is the newest version.")
            console.finish(0)
            return
        }
        let alert = NSAlert()
        alert.messageText = "Decanter \(release.version) is available"
        let notes = UpdateCheck.summary(ofNotes: release.notes)
        alert.informativeText = "You have \(Updater.currentVersion). Your bottles, games and saves "
            + "stay as they are." + (notes.isEmpty ? "" : "\n\n" + notes)
        alert.addButton(withTitle: "Install and Reopen")
        alert.addButton(withTitle: "Later")
        if alert.runModal() == .alertFirstButtonReturn { await installUpdate(release) }
    }

    func installUpdate(_ release: UpdateCheck.Release) async {
        let console = openConsole(title: "Updating Decanter")
        do { try await Updater.install(release, console: console) } catch {
            console.append("Couldn't update: \(error.localizedDescription)")
            console.finish(1)
        }
    }

    /// Bottles whose game launch Decanter is HOLDING until Steam signs in — the request exists
    /// only in this process until then, so quitting Decanter drops it (see `LaunchWait`). Drives
    /// the "keep Decanter open" caption under Play and the quit confirmation.
    @Published private(set) var launchesWaitingForSteam: Set<Bottle.ID> = []
    /// Shown under Play while a launch runs: why Steam is being restarted for it, or why it wasn't
    /// (`restartSteamIfItsSettingsDiffer`).
    @Published private(set) var steamSettingsNotes: [Bottle.ID: String] = [:]

    /// True while the first-run setup wizard is actively running its steps. Keeps the wizard
    /// mounted (see ContentView) so creating the first bottle — which makes `bottles` non-empty —
    /// doesn't yank the wizard out from under the automation mid-way.
    @Published var isSettingUp = false

    /// User-added Wine `bin` directories, persisted across launches.
    @Published var extraWineDirectories: [URL] = [] {
        didSet { persistExtraDirectories() }
    }

    /// Identifier of the preferred Wine build for new bottles.
    @Published var defaultInstallationID: String? {
        didSet { Paths.settings.set(defaultInstallationID, forKey: Keys.defaultInstallation) }
    }

    private enum Keys {
        static let defaultInstallation = "defaultInstallationID"
        static let extraDirectories = "extraWineDirectories"
    }

    // MARK: Lifecycle

    init() {
        Paths.ensureDirectories()
        loadExtraDirectories()
        defaultInstallationID = Paths.settings.string(forKey: Keys.defaultInstallation)
        loadBottles()
        rescanInstallations()

        // Allow a headless one-shot import: `open Decanter.app --args --import-crossover`.
        if CommandLine.arguments.contains("--import-crossover") {
            importCrossOverBottles()
        }
        // Headless engine install (used for testing the first-run path, and handy for support):
        //   Decanter.app/Contents/MacOS/Decanter --install-engine
        //
        // F15 (bug-sweep): this and --run-setup below used to never print, never exit, never set
        // a status — the only two headless flags in this whole dispatch that didn't. A failure
        // (no network, bad download) looked identical to success: nothing, forever.
        if CommandLine.arguments.contains("--install-engine") {
            Task {
                let ok = await installEngine()
                FileHandle.standardError.write("engine install: \(ok ? "ready" : "FAILED")\n".data(using: .utf8)!)
                exit(ok ? 0 : 1)
            }
        }
        // Headless full guided setup, for end-to-end testing without the GUI:
        //   Decanter.app/Contents/MacOS/Decanter --run-setup
        if CommandLine.arguments.contains("--run-setup") {
            Task {
                let failure = await runGuidedSetup()
                FileHandle.standardError.write(
                    "setup: \(failure.map { "FAILED — \($0)" } ?? "complete")\n".data(using: .utf8)!)
                exit(failure == nil ? 0 : 1)
            }
        }
        // Headless engine-toggle check, so the offline/online switch can be verified without the
        // GUI:  Decanter.app/Contents/MacOS/Decanter --engine offline|online
        // Headless reset, to verify the restore path without the GUI:
        //   Decanter.app/Contents/MacOS/Decanter --reset-online
        // Headless bottle creation, for testing that a FAILED create cleans up after itself:
        //   Decanter.app/Contents/MacOS/Decanter --create-bottle "name"
        if let i = CommandLine.arguments.firstIndex(of: "--create-bottle"),
           i + 1 < CommandLine.arguments.count {
            let wanted = CommandLine.arguments[i + 1]
            Task {
                let before = bottles.count
                let id = await createBottleForSetup(name: wanted)
                FileHandle.standardError.write("""
                    created: \(id != nil ? "yes" : "NO")
                    bottles: \(before) -> \(bottles.count)\(id == nil && bottles.count == before ? "  (cleaned up correctly)" : "")

                    """.data(using: .utf8)!)
                exit(id == nil ? 1 : 0)
            }
        }
        // Create or restore a non-default engine:  --reset-engine legacy | online
        if let i = CommandLine.arguments.firstIndex(of: "--reset-engine"),
           i + 1 < CommandLine.arguments.count,
           let profile = EngineProfile(rawValue: CommandLine.arguments[i + 1]) {
            Task {
                let console = TaskConsole(title: "engine")
                let ok = await resetEngine(for: profile, console: console)
                FileHandle.standardError.write(
                    "\(profile.rawValue) engine: \(ok ? "ready" : "FAILED")\n".data(using: .utf8)!)
                exit(ok ? 0 : 1)
            }
        }
        // Apply each bottle's settings to its prefix (registry writes) without the GUI.
        if CommandLine.arguments.contains("--apply-settings") {
            Task {
                let console = TaskConsole(title: "apply")
                for bottle in bottles {
                    await applyRegistry(bottleID: bottle.id, console: console, finish: false)
                }
                FileHandle.standardError.write("applied settings to \(bottles.count) bottle(s)\n".data(using: .utf8)!)
                exit(0)
            }
        }
        if CommandLine.arguments.contains("--reset-online") {
            Task {
                let console = TaskConsole(title: "reset")
                let ok = await resetOnlineEngine(console: console)
                FileHandle.standardError.write("reset online engine: \(ok ? "OK" : "FAILED")\n".data(using: .utf8)!)
                exit(ok ? 0 : 1)
            }
        }
        if let i = CommandLine.arguments.firstIndex(of: "--engine"),
           i + 1 < CommandLine.arguments.count,
           let profile = EngineProfile(rawValue: CommandLine.arguments[i + 1]) {
            Task {
                var out = ""
                for bottle in bottles {
                    let err = await setEngineProfile(profile, for: bottle)
                    let now = bottles.first { $0.id == bottle.id }
                    let engine = installation(for: now ?? bottle)?.binDirectory
                        .deletingLastPathComponent().deletingLastPathComponent()
                        .deletingLastPathComponent().lastPathComponent ?? "?"
                    out += "  \(bottle.name.prefix(34)) -> \(now?.settings.engineProfile?.rawValue ?? "offline")"
                        + "  engine=\(engine)\(err.map { "  ERROR: \($0)" } ?? "")\n"
                }
                FileHandle.standardError.write(out.data(using: .utf8)!)
                exit(0)
            }
        }
        // Headless per-game graphics install, so the payload path can be verified without the GUI:
        //   Decanter.app/Contents/MacOS/Decanter --install-gfx
        // Read-only: for every game Steam starts, which of its settings the Steam now running in its
        // prefix would override (what Play restarts Steam for). Changes nothing:
        //   Decanter.app/Contents/MacOS/Decanter --steam-settings-check
        if CommandLine.arguments.contains("--steam-settings-check") {
            Task {
                var out = ""
                for bottle in bottles where bottle.settings.steamArguments.contains("-applaunch") {
                    if let env = await runningSteamEnvironment(for: bottle) {
                        let differing = SteamInheritedSettings.differing(game: bottle.settings,
                                                                         steamEnvironment: env)
                        out += "\(bottle.name): " + (differing.isEmpty
                            ? "matches the running Steam\n"
                            : "Play would restart Steam (\(differing.joined(separator: ", ")))\n")
                    } else {
                        out += "\(bottle.name): no Steam running in its prefix\n"
                    }
                }
                FileHandle.standardError.write(out.data(using: .utf8)!)
                exit(0)
            }
        }
        if CommandLine.arguments.contains("--install-gfx") {
            Task {
                for bottle in bottles {
                    let games = detectedSteamGames(in: bottle)
                    FileHandle.standardError.write(
                        "bottle \(bottle.name): \(games.count) game(s) detected\n".data(using: .utf8)!)
                    for g in games {
                        FileHandle.standardError.write(
                            "  \(g.folder.lastPathComponent) -> \(g.exe)\n".data(using: .utf8)!)
                    }
                    let n = await installGraphicsDriver(in: bottle)
                    FileHandle.standardError.write("  installed into \(n)\n".data(using: .utf8)!)
                }
                exit(0)
            }
        }
        // Headless exercise of the exact SAME entry point the sidebar calls on a real click, so
        // warm-start Steam (userSelectedBottle) can be verified end-to-end without driving the GUI
        // and without handing anyone a manual step to run:
        //   Decanter.app/Contents/MacOS/Decanter --warm-start-test "<bottle name>"
        if let i = CommandLine.arguments.firstIndex(of: "--warm-start-test"),
           i + 1 < CommandLine.arguments.count {
            let name = CommandLine.arguments[i + 1]
            Task {
                guard let bottle = bottles.first(where: { $0.name == name }) else {
                    FileHandle.standardError.write("no such bottle: \(name)\n".data(using: .utf8)!)
                    exit(1)
                }
                let prefixKey = PrefixSharing.key(for: bottle.url)
                userSelectedBottle(bottle.id)
                // Poll rather than sleep a fixed guess: the debounce is 400ms, the logon wait can
                // run up to 150s. Bail out once neither the warming set nor the task map still
                // reference this prefix — i.e. the warm-start (if any) has actually finished.
                for _ in 0..<80 {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    if !warmingPrefixKeys.contains(prefixKey) && warmStartTasks[prefixKey] == nil {
                        break
                    }
                }
                let steamRunning = await isSteamRunning()
                let report = "warmed=\(warmStartedPrefixKeys.contains(prefixKey)) "
                    + "steamRunning=\(steamRunning)\n"
                FileHandle.standardError.write(report.data(using: .utf8)!)
                exit(0)
            }
        }
        // Headless exercise of a plain Steam launch that waits for BOOTSTRAP — `steamui.dll`
        // landing on disk — not login. `Bottle.isSteamBootstrapped` is a pure filesystem check
        // (see its doc comment), so this needs no credentials and can run fully unattended: it
        // may sit at Steam's own login screen when it returns, but never touches it. Built for
        // the pre-release debug plan's Phase 2 "Steam bootstrap interrupted" row, which needed a
        // way to reach that window at all — nothing else in this dispatch launches Steam and
        // waits past the point `-skipinitialbootstrap` becomes safe to use.
        //
        // Goes through `launchSteam(in:)` itself, not a hand-rolled `wine steam.exe` invocation —
        // the exact same args (including the fresh-install `-skipinitialbootstrap` guard), the
        // exact same launch-guard and warm-start plumbing a real click would hit. Reproducing that
        // by hand here would risk quietly drifting from what a user's click actually does, which
        // is the same class of guessing this project's CLAUDE.md gotchas warn against repeatedly.
        //   Decanter.app/Contents/MacOS/Decanter --bootstrap-steam-test "<bottle name>" [timeoutSeconds]
        if let i = CommandLine.arguments.firstIndex(of: "--bootstrap-steam-test"),
           i + 1 < CommandLine.arguments.count {
            let name = CommandLine.arguments[i + 1]
            let timeout = CommandLine.arguments.count > i + 2
                ? (Int(CommandLine.arguments[i + 2]) ?? 300) : 300
            Task {
                guard let bottle = bottles.first(where: { $0.name == name }) else {
                    FileHandle.standardError.write("no such bottle: \(name)\n".data(using: .utf8)!)
                    exit(1)
                }
                guard bottle.isSteamInstalled else {
                    FileHandle.standardError.write(
                        "steam.exe not installed in bottle: \(name)\n".data(using: .utf8)!)
                    exit(1)
                }
                if bottle.isSteamBootstrapped {
                    FileHandle.standardError.write("already bootstrapped\n".data(using: .utf8)!)
                    exit(0)
                }
                launchSteam(in: bottle)
                for _ in 0..<(timeout / 2) {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    if bottle.isSteamBootstrapped { break }
                }
                let bootstrapped = bottle.isSteamBootstrapped
                // Clean up regardless of outcome — a scratch DECANTER_HOME run typically gets
                // deleted right after this, and a Steam left pointed at a now-vanished prefix is
                // exactly the kind of stray process this project's own gotchas warn about.
                _ = await quitSteam(in: bottle)
                let report = "bootstrapped=\(bootstrapped)\n"
                FileHandle.standardError.write(report.data(using: .utf8)!)
                exit(bootstrapped ? 0 : 1)
            }
        }
        // Headless exercise of the exact SAME entry point Play calls on a real click —
        // `launchSteam(in:)` — so "does this bottle launch correctly" can be verified without
        // driving the GUI. Built for the pre-release debug plan's Phase 3: a launch-correctness
        // check, not a gameplay check. It never presses further than confirming the launch itself
        // succeeded.
        //
        // Observes exactly what a user staring at the Play button sees, not a bottle-specific
        // process-name guess: `launchingBottleIDs` clearing is "Opening…" going away,
        // `lastLaunchFailure` becoming non-nil is the visible failure banner. This is deliberately
        // generic across every launch shape in this codebase (a plain Steam launcher, an
        // `-applaunch` game, a direct-exe game) without needing to special-case any of them here —
        // and it sidesteps the Peggle DRM-wrapper trap entirely (CLAUDE.md: polling for a
        // resolved exe like `Peggle.exe` can report "didn't start" WHILE THE GAME IS RUNNING,
        // because it unpacks and exits). The actual game process, once confirmed launched, is left
        // for the caller to inspect and stop — this flag does not touch it.
        //   Decanter.app/Contents/MacOS/Decanter --play-test "<bottle name>" [ceilingSeconds]
        if let i = CommandLine.arguments.firstIndex(of: "--play-test"),
           i + 1 < CommandLine.arguments.count {
            let name = CommandLine.arguments[i + 1]
            let ceiling = CommandLine.arguments.count > i + 2
                ? (Int(CommandLine.arguments[i + 2]) ?? 60) : 60
            Task {
                guard let bottle = bottles.first(where: { $0.name == name }) else {
                    FileHandle.standardError.write("no such bottle: \(name)\n".data(using: .utf8)!)
                    exit(1)
                }
                // Clear any stale failure from a previous session — otherwise a leftover value
                // would make THIS run look like it failed before it even started.
                lastLaunchFailure = nil
                launchSteam(in: bottle)
                for _ in 0..<(ceiling / 2) {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    if !launchingBottleIDs.contains(bottle.id) { break }
                }
                let stillOpening = launchingBottleIDs.contains(bottle.id)
                let failure = lastLaunchFailure
                let report = "stillOpening=\(stillOpening) failure=\(failure ?? "none")\n"
                FileHandle.standardError.write(report.data(using: .utf8)!)
                exit((stillOpening || failure != nil) ? 1 : 0)
            }
        }
        // Headless replay of the 2026-10-21 four-minute launch (GAMING-STACK.md §7e): Quit Steam,
        // select the bottle 3 s later (warm-start), press Play 4 s after that — the sequence the
        // unified log recorded — then wait for the GAME, not just Steam, which is all
        // `--play-test` can see. Quits Steam in the bottle's prefix and leaves the game running.
        //   Decanter.app/Contents/MacOS/Decanter --quit-then-play-test "<bottle name>" [ceilingSeconds]
        if let i = CommandLine.arguments.firstIndex(of: "--quit-then-play-test"),
           i + 1 < CommandLine.arguments.count {
            let name = CommandLine.arguments[i + 1]
            let ceiling = CommandLine.arguments.count > i + 2
                ? (Int(CommandLine.arguments[i + 2]) ?? 240) : 240
            Task {
                guard let bottle = bottles.first(where: { $0.name == name }) else {
                    FileHandle.standardError.write("no such bottle: \(name)\n".data(using: .utf8)!)
                    exit(1)
                }
                let start = Date()
                func say(_ line: String) {
                    let t = Int(Date().timeIntervalSince(start))
                    FileHandle.standardError.write("[+\(t)s] \(line)\n".data(using: .utf8)!)
                }
                let quit = Task { await quitSteam(in: bottle) }
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                say("select \(name)")
                userSelectedBottle(bottle.id)
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                say("play")
                launchSteam(in: bottle)
                say("quit finished — Steam stopped: \(await quit.value)")
                for _ in 0..<(ceiling / 2) {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    if await isAnyGameRunning() { say("game running"); exit(0) }
                }
                say("no game after \(ceiling)s")
                exit(1)
            }
        }
        // The `--trace-steam-launch` diagnostic used for the 2026-08-26 cold-login-stall
        // investigation (WINEDEBUG=+winsock, then +ntdll, against the real Steam-Wine11 prefix)
        // was intentionally temporary and has been removed. Findings are recorded in CLAUDE.md.
        // F5 (bug-sweep): list what's reclaimable in Bottles/ and ShaderCache/. LIST ONLY —
        // prints candidates with sizes and a reason each; deletes nothing. The user runs any `rm`
        // themselves. Two hard exclusions, both because "unreferenced by bottles.json" is not a
        // safe definition of orphan on this machine:
        //   - `ShaderCache/Sekiro` and `/ASBR` are live via hand-made launchers
        //     (~/Applications/Sekiro.app, /JJBA All-Star Battle.app) that set
        //     DXMT_SHADER_CACHE_PATH directly and are structurally invisible to Decanter's own
        //     model — this is why the launcher scan below exists at all.
        //   - `Backups/` (~17 GB on this machine) holds the rollback material
        //     RESTORE-*.sh depends on (see F21) — reclaiming it is how that script's failure mode
        //     becomes self-inflicted. Never scanned, not merely filtered: it's not in scope for
        //     this flag to look at, the same way OrphanReclaim never walks the filesystem itself.
        //   Decanter.app/Contents/MacOS/Decanter --reclaim
        if CommandLine.arguments.contains("--reclaim") {
            let out = reclaimReport()
            FileHandle.standardError.write(out.data(using: .utf8)!)
            exit(0)
        }
        // LIST ONLY, same shape as --reclaim — prints what "Uninstall Decanter…" would remove
        // and each item's size, deletes nothing. Deliberately no headless flag that actually
        // executes an uninstall: this dispatch has no DECANTER_HOME safety net of its own, and a
        // hidden CLI flag that can silently erase 25+ GB of real bottles on a mistyped command is
        // a worse risk than the inconvenience of testing `Uninstaller.execute()` only against a
        // scratch DECANTER_HOME in UninstallerTests.swift, where a mistake costs nothing.
        //   Decanter.app/Contents/MacOS/Decanter --uninstall-plan
        if CommandLine.arguments.contains("--uninstall-plan") {
            let items = Uninstaller.plan()
            var out = "\n=== Decanter uninstall plan — LIST ONLY, nothing removed ===\n\n"
            if items.isEmpty {
                out += "Nothing to remove — no Decanter data found.\n"
            } else {
                for item in items {
                    out += "  \(item.label)  —  \(ByteCountFormatter.string(fromByteCount: Int64(item.bytes), countStyle: .file))\n"
                }
                let total = items.reduce(0) { $0 + $1.bytes }
                out += "\nTotal: \(ByteCountFormatter.string(fromByteCount: Int64(total), countStyle: .file))\n"
            }
            FileHandle.standardError.write(out.data(using: .utf8)!)
            exit(0)
        }
        // Headless exercise of the "Export Diagnostics…" menu item, so the bundle it produces
        // can be verified without driving the GUI. Does NOT reveal in Finder (that call is
        // `@MainActor` AppKit and has no place to go headless) — just builds the zip and prints
        // where it landed.
        //   Decanter.app/Contents/MacOS/Decanter --export-diagnostics
        if CommandLine.arguments.contains("--export-diagnostics") {
            Task {
                do {
                    let zipURL = try await DiagnosticsExporter.export(model: self)
                    FileHandle.standardError.write("exported: \(zipURL.path)\n".data(using: .utf8)!)
                    exit(0)
                } catch {
                    FileHandle.standardError.write(
                        "FAILED: \(error.localizedDescription)\n".data(using: .utf8)!)
                    exit(1)
                }
            }
        }
        // Phase 5 of the pre-release debug plan: the regression net. "Does first run still work"
        // used to mean a manual DECANTER_HOME choreography typed by hand each time — see the
        // real one this was extracted from, in SelfTest.swift's doc comment. Run this before
        // every release build.
        //
        // ⚠️ Needs NO Steam process running ANYWHERE on the Mac when you run it — `isSteamRunning`
        // (used by `launchSteam`, which `--bootstrap-steam-test` goes through) does a global
        // `pgrep -f steam.exe`, not scoped to any one prefix. Confirmed live during Phase 5: a
        // real Steam session left running from earlier testing made the bootstrap step for a
        // completely unrelated SCRATCH bottle silently short-circuit — `launchSteam` believed
        // Steam was "already running" (true, just for the wrong bottle) and never launched the
        // scratch one at all, so its own poll loop timed out waiting for a bootstrap that never
        // started. Same class of gap as `isAnyGameRunning` (CLAUDE.md), already investigated and
        // accepted as a deliberate limitation there — not something this flag works around.
        //   Decanter.app/Contents/MacOS/Decanter --selftest
        if CommandLine.arguments.contains("--selftest") {
            Task {
                let (ok, results, scratchDir) = await SelfTest.run()
                var out = "\n=== Decanter self-test ===\n\n"
                for step in results {
                    out += "  \(step.ok ? "PASS" : "FAIL") \(step.name)"
                    out += step.detail.isEmpty ? "\n" : "  —  \(step.detail)\n"
                }
                out += ok
                    ? "\nAll steps passed.\n"
                    : "\n\(results.filter { !$0.ok }.count) step(s) failed. "
                      + "Scratch install left for inspection at \(scratchDir.path)\n"
                FileHandle.standardError.write(out.data(using: .utf8)!)
                exit(ok ? 0 : 1)
            }
        }
        // Full health check: is the RIGHT engine installed, and is everything loaded?
        //
        // Deeper than `doctor.sh` can go from the shell, because it uses the app's own probes —
        // notably `supportsFastSync`, which reads the ntdll for `WINEMSYNC`/`WINEESYNC` rather than
        // trusting a version number. A wine 10 without msync looks identical from outside and is
        // the difference between smooth play and frame spikes.
        //   Decanter.app/Contents/MacOS/Decanter --verify
        if CommandLine.arguments.contains("--verify") {
          Task {
            let (out, problems) = await verifyReport()
            FileHandle.standardError.write(out.data(using: .utf8)!)
            exit(problems.isEmpty ? 0 : 1)
          }
        }
        // The link Help ▸ Report a Problem… opens, printed instead of opened — for a helper whose
        // browser won't open it, and for checking the redacted report without a window.
        //   Decanter.app/Contents/MacOS/Decanter --problem-report
        if CommandLine.arguments.contains("--problem-report") {
          Task {
            print(await problemReportURL().absoluteString)
            exit(0)
          }
        }
        // Update this copy from the latest GitHub release with no window: the same check and
        // install as Decanter ▸ Check for Updates…, for a helper fixing a friend's Mac (and for
        // testing the swap end to end — `DECANTER_UPDATE_API` can point it at a local release).
        //   Decanter.app/Contents/MacOS/Decanter --update
        if CommandLine.arguments.contains("--update") {
          Task {
            func say(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }
            do {
                guard let release = try await Updater.check() else {
                    say("Decanter \(Updater.currentVersion) is the newest version."); exit(0)
                }
                say("Updating Decanter \(Updater.currentVersion) → \(release.version)…")
                try await Updater.install(release, console: TaskConsole(title: "update"), quit: { exit(0) })
            } catch {
                say("Update failed: \(error.localizedDescription)"); exit(1)
            }
          }
        }
        // What the New Bottle picker will offer.
        //   Decanter.app/Contents/MacOS/Decanter --scan-games
        if CommandLine.arguments.contains("--scan-games") {
            let started = Date()
            let games = AppModel.scanForGames(in: scannablePrefixes)
            var out = "\nfound \(games.count) game(s) in \(String(format: "%.1f", -started.timeIntervalSinceNow))s\n"
            for g in games {
                out += "  \(g.name)\n"
                out += "      exe   \(g.executable.lastPathComponent)  (\(g.displaySize))\n"
                out += "      appid \(g.appID ?? "-")   prefix \(g.prefix.lastPathComponent)\n"
            }
            FileHandle.standardError.write(out.data(using: .utf8)!)
            exit(0)
        }
        // Install Steam into ONE named bottle. `--run-setup` only ever targets the setup bottle,
        // so there was no way to provision a second one without the GUI.
        //   Decanter.app/Contents/MacOS/Decanter --install-steam "Half Sword"
        if let i = CommandLine.arguments.firstIndex(of: "--install-steam"),
           i + 1 < CommandLine.arguments.count {
            let wanted = CommandLine.arguments[i + 1]
            Task {
                guard let bottle = bottles.first(where: { $0.name == wanted }) else {
                    FileHandle.standardError.write(
                        "no bottle named \"\(wanted)\"\n".data(using: .utf8)!)
                    exit(1)
                }
                let ok = await performSteamInstall(in: bottle, console: nil)
                let now = bottles.first { $0.id == bottle.id } ?? bottle
                FileHandle.standardError.write("""
                    install: \(ok ? "OK" : "FAILED")
                    steam.exe present: \(now.isSteamInstalled)
                    bootstrapped:      \(now.isSteamBootstrapped)

                    """.data(using: .utf8)!)
                exit(ok ? 0 : 1)
            }
        }
        // Escape hatch for a Steam that will not stay quit, and the headless test for quitSteam.
        //   Decanter.app/Contents/MacOS/Decanter --quit-steam
        // `--quit-steam "<bottle>"` quits from that one bottle only, exactly as its Quit Steam button.
        if let q = CommandLine.arguments.firstIndex(of: "--quit-steam") {
            let only = CommandLine.arguments.count > q + 1 && !CommandLine.arguments[q + 1].hasPrefix("--")
                ? CommandLine.arguments[q + 1] : nil
            Task {
                var any = false
                for bottle in bottles where only.map({ $0 == bottle.name }) ?? bottle.isSteamInstalled {
                    let ok = await quitSteam(in: bottle)
                    var line = "  \(bottle.name.prefix(40)): \(ok ? "stopped" : "STILL RUNNING")"
                    if !ok, let detail = lastQuitSteamFailure { line += " — \(detail)" }
                    FileHandle.standardError.write((line + "\n").data(using: .utf8)!)
                    any = true
                }
                if !any { FileHandle.standardError.write("no Steam bottles\n".data(using: .utf8)!) }
                exit(0)
            }
        }
        // Support hook. "Failed to load steamui.dll" has two completely different causes — an
        // engine too old to run Steam, and a Steam that never finished downloading itself — and
        // the error text is identical for both. This prints which one a machine is actually in,
        // so a remote user can paste one block instead of describing symptoms.
        //   Decanter.app/Contents/MacOS/Decanter --diagnose
        if CommandLine.arguments.contains("--diagnose") {
            Task {
            var out = "\n=== Decanter diagnosis ===\n"
            out += "engine usable: \(hasUsableEngine)\n"
            out += "steam running: \(await isSteamRunning())\n"
            out += "game running (any bottle): \(await isAnyGameRunning())\n"
            for bottle in bottles {
                let inst = installation(for: bottle)
                out += "\nbottle: \(bottle.name)\n"
                out += "  engine:       \(inst?.name ?? "NONE") \(inst?.version ?? "?")\n"
                out += "  steam-capable engine: \(inst?.isSteamCapable.description ?? "n/a")\n"
                out += "  initialized:  \(bottle.isInitialized)\n"
                out += "  steam.exe:    \(bottle.isSteamInstalled)\n"
                out += "  bootstrapped: \(bottle.isSteamBootstrapped)\n"
                out += "  game:         \(resolvedGame(for: bottle)?.executable.path ?? "none")\n"
                let direct = directLaunchTarget(for: bottle)
                if !direct.isEmpty { out += "  starts:       \(direct) (directly, not through Steam)\n" }
                if bottle.isSteamInstalled && !bottle.isSteamBootstrapped {
                    out += "  >> Steam has not downloaded its client yet. Launch Steam and LEAVE IT\n"
                    out += "     RUNNING until the login window appears (several minutes).\n"
                }
                if let inst, !inst.isSteamCapable {
                    out += "  >> This engine cannot run Steam. Run the Setup Assistant.\n"
                }
            }
            FileHandle.standardError.write(out.data(using: .utf8)!)
            exit(0)
            }
        }
    }

    /// The complete first-run automation, exercised headlessly via `--run-setup` for end-to-end
    /// testing without the GUI. Steps self-skip if already done.
    ///
    /// NOT shared code with `SetupWizard.runAll()`, despite this function's steps mirroring the
    /// wizard's — F15 (bug-sweep). The doc comment used to say this was "factored out of the
    /// wizard view"; it never was. `SetupWizard` reimplements the same four steps independently,
    /// with its own per-step UI (progress bars, checkmarks, tailored error text a first-time user
    /// can act on), and the two had already drifted: the wizard gained per-step error reporting in
    /// review-findings-4-6, this function didn't, until this same fix. Correcting the comment
    /// rather than merging the two — this function exists purely for headless testing, and forcing
    /// the wizard through it would risk its tuned first-run UX for no real gain.
    ///
    /// Returns nil on success, or a reason on failure — `--run-setup`'s dispatch used to discard
    /// this entirely (four silent exits, never printed, never set an exit code, unlike every other
    /// headless flag).
    @discardableResult
    func runGuidedSetup() async -> String? {
        guard SystemChecks.isAppleSilicon else {
            return FailureCode.unsupportedMac.tag(SystemChecks.unsupportedMacMessage)
        }
        isSettingUp = true
        defer { isSettingUp = false }

        guard await ensureRosetta() else {                       // 1. Rosetta
            return FailureCode.rosetta.tag("Rosetta 2 installation failed or was declined.")
        }

        if !hasUsableEngine {                                    // 2. Engine
            guard await installEngine() else {
                return FailureCode.engineInstall.tag("The Windows engine failed to install.")
            }
            adoptDecanterEngine()
        }
        guard hasUsableEngine else {
            return FailureCode.engineMissing.tag("No usable Windows engine is available after installation.")
        }

        // A bottle built on an engine that can't run Steam does not count as done — see
        // `hasUsableEngine`. Such a user needs a NEW bottle, not a skipped step.
        if !bottles.contains(where: { installation(for: $0)?.isSteamCapable == true }) {  // 3. Bottle
            guard await createBottleForSetup(name: "Games") != nil else {
                return FailureCode.bottleCreate.tag("Couldn't create a game bottle.")
            }
        }

        if let bottle = bottles.first(where: { installation(for: $0)?.isSteamCapable == true }),
           !bottle.isSteamInstalled {                            // 4. Steam
            guard await performSteamInstall(in: bottle, console: nil) else {
                return FailureCode.steamInstall.tag("Steam installation failed.")
            }
        }
        return nil
    }

    // MARK: Derived

    /// The Wine build to use when creating new bottles.
    var defaultInstallation: WineInstallation? {
        if let id = defaultInstallationID, let match = installations.first(where: { $0.id == id }) {
            return match
        }
        return defaultCandidates.first
    }

    /// The Wine builds that can be the default for new bottles: all but the DirectX 12 engine, which
    /// only runs bottles made for it.
    var defaultCandidates: [WineInstallation] {
        installations.filter { !DirectX12Engine.isEngine($0) }
    }

    /// Decanter's own downloaded engine, if it is actually on disk.
    var decanterEngine: WineInstallation? {
        installations.first {
            $0.binDirectory.standardizedFileURL == Paths.wineEngineBin.standardizedFileURL
        }
    }

    /// Does the build that new bottles would use actually run modern Steam?
    ///
    /// THE SETUP WIZARD MUST GATE ON THIS, NOT ON `defaultInstallation != nil`. Discovery finds
    /// ANY wine, including Whisky's wine-7.7, which cannot load modern Steam ("Failed to load
    /// steamui.dll"). Gating on non-nil made every step of the wizard report DONE on such a Mac:
    /// engine "done" because some wine existed, bottle "done" because one existed, Steam "done"
    /// because Steam was installed in it. The wizard then showed "Start using Decanter" with NO
    /// setup button at all — the user could not run setup even though nothing worked. Reported
    /// by a first-time user on 2026-07-27.
    ///
    /// Deliberately CONSERVATIVE where `WineInstallation.isSteamCapable` is lenient: an unknown
    /// version counts as unusable here. Version labels are filled in asynchronously, so treating
    /// "not known yet" as "fine" would let the same skip happen as a race. The cost of being
    /// wrong in this direction is one download of an engine that works; in the other direction
    /// it is a user with no path forward.
    ///
    /// ⚠️ FOUND during the pre-release debug plan's Phase 2 (2026-08-29): Decanter's own engine
    /// used to count as usable the instant ANY wine binary existed at `Paths.wineEngineBin` —
    /// true the moment the base bundle finishes extracting, a full minute or more before
    /// `installMsyncEngine()`'s overlay step even starts. `runGuidedSetup`'s step 2 is
    /// `if !hasUsableEngine { installEngine() }`, so an install interrupted between those two
    /// steps (app quit, crash, sleep, a network drop) left a genuinely Steam-capable but UNTUNED
    /// stock engine on disk — and every later re-run of Setup Assistant, headless or GUI, saw
    /// `hasUsableEngine == true` and skipped step 2 ENTIRELY, forever. `--run-setup` reported
    /// `exit 0` / "setup: complete" a second time over an engine with no msync and no DXMT graft
    /// — the exact frame-spike engine this project spent real time solving, permanently, with no
    /// warning anywhere `--run-setup`'s own output looks. `--verify` did catch it, but nothing
    /// prompts a first-time user to run `--verify` after being told setup succeeded. Reproduced
    /// live: killed a scratch `DECANTER_HOME` run right after the base-bundle tar extraction
    /// finished, confirmed `wine-11.0`/no-msync/no-DXMT on disk, then watched a second
    /// `--run-setup` report "complete" in 36s having done nothing but create the bottle and
    /// install Steam — zero engine work.
    ///
    /// Fixed by checking the tuned build's actual signature for OUR OWN engine path, not just its
    /// presence — the same probe the msync graft is already verified with (F17,
    /// `WineInstaller.installMsyncEngine`). A stock base bundle is real, valid, Steam-capable wine
    /// and this check would happily call it "usable" for anyone else's engine; it is specifically
    /// disqualified here because THIS path is one we know we always overlay, so its absence means
    /// our own install is incomplete, not that the engine is bad.
    var hasUsableEngine: Bool {
        guard let inst = defaultInstallation else { return false }
        if inst.binDirectory.standardizedFileURL == Paths.wineEngineBin.standardizedFileURL {
            return WineInstallation.probeFastSync(binDirectory: inst.binDirectory)
        }
        guard inst.version != nil else { return false }
        return inst.isSteamCapable
    }

    /// Rescan, then make Decanter's own engine the default if it is now present.
    ///
    /// Rescanning alone is NOT enough: `defaultInstallationID` is persisted in UserDefaults and is
    /// set to whatever was found first on the very first launch. On a Mac with Whisky that is
    /// wine-7.7, so `defaultInstallation` keeps returning 7.7 even after the good engine downloads,
    /// and the bottle we then create is built on the broken build again.
    func adoptDecanterEngine() {
        rescanInstallations()
        if let engine = decanterEngine { defaultInstallationID = engine.id }
    }

    /// The Wine build associated with a specific bottle (falls back to the default).
    ///
    /// `engineProfile` wins when set, because it is the user's explicit offline/online choice and
    /// must override the `wineBinDirectory` recorded when the bottle was first created — otherwise
    /// flipping the toggle would change the label and nothing else.
    func installation(for bottle: Bottle) -> WineInstallation? {
        if let profile = bottle.settings.engineProfile,
           let match = installations.first(where: {
               $0.binDirectory.standardizedFileURL == profile.binDirectory.standardizedFileURL
           }) {
            return match
        }
        // Its Windows setup was made by a different Wine, which no other engine may open.
        if bottle.settings.usesDirectX12Engine { return nil }
        if let dir = bottle.wineBinDirectory,
           let match = installations.first(where: { $0.binDirectory == dir }) {
            return match
        }
        return defaultInstallation
    }

    /// Switch a bottle between the offline and online engines.
    ///
    /// Safe with the game running? No — Wine holds the engine open, so this refuses while anything
    /// is up. Both engines are clones of the same Wine version, so the prefix, saves, Steam install
    /// and games are unaffected by the switch itself.
    @discardableResult
    func setEngineProfile(_ profile: EngineProfile, for bottle: Bottle) async -> String? {
        if (bottle.settings.engineProfile ?? .offline) == profile { return nil }   // nothing to do
        if profile == .directX12 || bottle.settings.usesDirectX12Engine {
            return "The DirectX 12 engine is a different Wine with its own Windows setup, so a bottle "
                + "can't be moved onto or off it."
        }
        // Wine holds the engine tree open; swapping underneath a live process is asking for a
        // half-loaded DLL set. Refuse rather than produce a confusing crash later.
        // Both are async, so evaluate them separately — `||` takes an autoclosure and cannot await.
        let steamUp = await isSteamRunning()
        let gameUp = await isAnyGameRunning()
        if steamUp || gameUp {
            return "Quit Steam and any running game first, then switch."
        }
        // Create the engine on demand for ANY non-offline profile, not just online.
        //
        // This was hardcoded to `.online`, so `.legacy` was only ever usable on a machine where
        // someone had cloned it by hand. Everywhere else, selecting Legacy fell through to the
        // installations check and failed with "That engine isn't available" — and Rescan could not
        // help, because there was no engine on disk to find. Adding a profile must not mean
        // remembering to add a second special case here; that is how the third one would break too.
        if profile != .offline, !isEngineInstalled(profile) {
            guard await cloneEngine(for: profile) else {
                return "Could not create the \(profile.shortName) engine."
            }
            rescanInstallations()   // the clone is new on disk; discovery has not seen it yet
        }
        guard installations.contains(where: {
            $0.binDirectory.standardizedFileURL == profile.binDirectory.standardizedFileURL
        }) else {
            rescanInstallations()
            guard installations.contains(where: {
                $0.binDirectory.standardizedFileURL == profile.binDirectory.standardizedFileURL
            }) else { return "That engine isn't available." }
            return applyProfile(profile, to: bottle)
        }
        return applyProfile(profile, to: bottle)
    }

    private func applyProfile(_ profile: EngineProfile, to bottle: Bottle) -> String? {
        guard var updated = bottles.first(where: { $0.id == bottle.id }) else { return "Bottle not found." }
        updated.settings.engineProfile = profile
        // Keep wineBinDirectory in step so anything reading it directly agrees with the profile.
        updated.wineBinDirectory = profile.binDirectory
        update(updated)
        return nil
    }

    /// A two-way binding into the stored bottle so config views can edit it live.
    func binding(for bottle: Bottle) -> Binding<Bottle> {
        Binding(
            get: { self.bottles.first(where: { $0.id == bottle.id }) ?? bottle },
            set: { self.update($0) }
        )
    }

    // MARK: Installation discovery

    func rescanInstallations() {
        installations = Wine.discover(extraDirectories: extraWineDirectories)
        // Report from HERE, not from each call site. `rescanSummary()` had exactly one caller
        // (Settings), so the sidebar's Rescan and View ▸ Rescan stayed completely silent — the
        // "users conclude the button is dead" bug, fixed in one place out of three. A published
        // message means every present and future caller reports by default.
        defer { lastRescanMessage = rescanSummary() }

        // SELF-HEAL A STALE DEFAULT.
        //
        // `defaultInstallationID` is persisted in UserDefaults, so it survives the engine it names
        // being moved, renamed or deleted. The old test was `== nil`, which a stale id is not — so
        // the default kept pointing at nothing, `defaultInstallation` stayed nil, the UI kept
        // saying "No Wine build", and pressing Rescan changed nothing. That is precisely the state
        // the button exists to get you out of.
        let resolves = defaultInstallationID.map { id in
            installations.contains { $0.id == id }
        } ?? false
        if !resolves {
            // Prefer Decanter's own engine over whatever happens to be discovered first: on a Mac
            // with Whisky installed, "first" is wine-7.7, which cannot run modern Steam.
            defaultInstallationID = decanterEngine?.id ?? defaultCandidates.first?.id
        }
        isRosettaInstalled = SystemChecks.isRosettaInstalled
        // Best-effort version labels in the background.
        Task { await enrichVersions() }
    }

    /// Fill in version labels in the background.
    ///
    /// Must re-find each installation by id after every `await` instead of writing back a snapshot:
    /// each `wine --version` shells out, and a `rescanInstallations()` (or an added directory) can
    /// land in that window. Assigning a stale snapshot back over `installations` silently discarded
    /// those changes.
    private func enrichVersions() async {
        for installation in installations where installation.version == nil {
            let version = await Wine.version(of: installation)
            guard let index = installations.firstIndex(where: { $0.id == installation.id }),
                  installations[index].version == nil else { continue }
            installations[index].version = version
        }
    }

    func addWineDirectory(_ url: URL) {
        // Accept any of the three things a user plausibly picks:
        //   1. the `bin` directory itself
        //   2. the `wine` binary inside it
        //   3. an engine ROOT that contains `bin/wine` (e.g. …/Wine10-msync, …/wswine.bundle)
        // Case 3 used to silently resolve to the engine's PARENT directory, which never validates.
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        let exists = fm.fileExists(atPath: url.path, isDirectory: &isDirectory)
        let dir: URL
        if exists, isDirectory.boolValue {
            if url.lastPathComponent == "bin" {
                dir = url
            } else if fm.isExecutableFile(atPath: url.appendingPathComponent("bin/wine").path) {
                dir = url.appendingPathComponent("bin")
            } else {
                dir = url            // let WineInstallation.isValid reject it
            }
        } else {
            dir = url.deletingLastPathComponent()   // a binary was picked
        }
        guard !extraWineDirectories.contains(dir) else { return }
        extraWineDirectories.append(dir)
        rescanInstallations()
    }

    // MARK: Bottle CRUD

    func createBottle(name: String) {
        guard let installation = defaultInstallation else { return }
        let (bottle, _) = makeBottle(name: name, installation: installation)
        bottles.append(bottle)
        selectedBottleID = bottle.id
        saveBottles()

        let console = openConsole(title: "Creating “\(bottle.name)”")
        bootingBottleIDs.insert(bottle.id)
        console.handle = Wine.bootPrefix(bottle, using: installation, console: console) { [weak self] code in
            guard let self else { return }
            self.bootingBottleIDs.remove(bottle.id)
            if code == 0 {
                self.markInitialized(bottle.id)
                Task { await self.applyRegistry(bottleID: bottle.id, console: console, finish: true) }
            } else {
                self.failBottleCreation(bottle, console: console, code: code)
            }
        }
        // `bootPrefix` returns nil when Wine couldn't even be started (`Shell.stream` under
        // `try?`), and then `onExit` never runs: the bottle sat "Setting up…" forever and was never
        // cleaned up. Finish it here as a failed setup — `createBottleForSetup` already does.
        if console.handle == nil {
            bootingBottleIDs.remove(bottle.id)
            failBottleCreation(bottle, console: console, code: -1)
        }
    }

    private func failBottleCreation(_ bottle: Bottle, console: TaskConsole, code: Int32) {
        // Remove the failed bottle rather than leaving it in the sidebar. It was appended and saved
        // before wineboot ran, so a failure otherwise leaves an entry that looks real, can never
        // launch anything, and gives the user no clue why — the state the missing-wine.inf bug
        // produced, which had to be cleaned up by editing bottles.json by hand.
        console.append("")
        console.append("Setup failed, so this bottle was removed. Nothing else was changed.")
        // F23 (bug-sweep): named the repo path, which doesn't exist in a friend-zip install —
        // package-for-friend.sh ships this same script renamed to doctor.command. Name the tool,
        // not a path only a git checkout has.
        console.append("If this keeps happening, run Doctor (doctor.command, included "
                       + "with Decanter — Scripts/doctor.sh in the repo) — a missing "
                       + "engine file is the usual cause.")
        deleteBottle(bottle, removeFiles: true)
        console.finish(code)
    }

    /// Build a bottle value with a collision-free prefix folder. Does not persist.
    private func makeBottle(name: String, installation: WineInstallation) -> (Bottle, URL) {
        let safeName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = safeName.isEmpty ? "Bottle-\(UUID().uuidString.prefix(6))" : diskSafe(safeName)
        let folderName = uniqueBottleFolder(from: base)
        let prefixURL = Paths.bottlesRoot.appendingPathComponent(folderName, isDirectory: true)
        var bottle = Bottle(name: safeName.isEmpty ? folderName : safeName, url: prefixURL)
        bottle.wineBinDirectory = installation.binDirectory
        // Store a sync mode the engine can actually honour, so the config UI isn't misleading.
        // (Wine.environment also strips these vars for builds without fast sync, so it's belt-and-braces.)
        bottle.settings.syncMode = installation.supportsFastSync ? .msync : .none
        return (bottle, prefixURL)
    }

    /// A prefix folder name not already taken on disk or by another bottle — so two bottles named
    /// the same never share a WINEPREFIX (which would corrupt both).
    private func uniqueBottleFolder(from base: String) -> String {
        let fm = FileManager.default
        var candidate = base
        var n = 2
        while fm.fileExists(atPath: Paths.bottlesRoot.appendingPathComponent(candidate).path)
                || bottles.contains(where: { $0.url.lastPathComponent == candidate }) {
            candidate = "\(base) \(n)"
            n += 1
        }
        return candidate
    }

    /// Create a bottle and wait for it to finish initializing, WITHOUT popping a console sheet.
    /// Used by the setup wizard so a first-timer never sees raw wineboot logs. Returns the id
    /// once the prefix is ready, or nil on failure.
    @discardableResult
    func createBottleForSetup(name: String) async -> Bottle.ID? {
        guard let installation = defaultInstallation else { return nil }
        let (bottle, _) = makeBottle(name: name, installation: installation)
        bottles.append(bottle)
        selectedBottleID = bottle.id
        saveBottles()

        let hidden = TaskConsole(title: "setup")   // deliberately not shown as activeConsole
        bootingBottleIDs.insert(bottle.id)
        let code: Int32 = await withCheckedContinuation { continuation in
            let handle = Wine.bootPrefix(bottle, using: installation, console: hidden) { code in
                continuation.resume(returning: code)
            }
            if handle == nil { continuation.resume(returning: -1) }   // never started
        }
        bootingBottleIDs.remove(bottle.id)
        guard code == 0 else {
            // CLEAN UP THE CORPSE. The bottle was appended and saved before booting, so a failed
            // wineboot used to leave a permanently broken entry in the list: it appears in the
            // sidebar, can never launch anything, and the user has no way to tell why. That is
            // exactly what the missing-wine.inf bug produced on 2026-07-30 — the dead bottle had
            // to be removed by hand-editing bottles.json.
            //
            // Remove the entry and the half-made prefix. `deleteBottle` already refuses to touch
            // anything outside Decanter's own bottles root or still referenced by another bottle.
            deleteBottle(bottle, removeFiles: true)
            return nil
        }
        markInitialized(bottle.id)
        await applyRegistry(bottleID: bottle.id, console: hidden, finish: false)
        return bottle.id
    }

    // MARK: Online play (isolated from the single-player setup)

    /// True once the separate online engine exists on disk.
    var isOnlineEngineInstalled: Bool {
        FileManager.default.fileExists(atPath: Paths.onlineEngineBin.appendingPathComponent("wine").path)
    }

    /// Clone the installed engine into an independent copy for online bottles.
    ///
    /// `cp -Rc` is an APFS clone: blocks are shared until a file is written, so this is effectively
    /// free (measured: 1.0 s, 2 MB consumed for a 719 MB tree) while still giving the online setup
    /// its own engine files, DLL overrides and `winemetal`. A plain `cp -R` would cost 719 MB and a
    /// symlink would defeat the entire point by re-sharing the tree.
    /// Root directory backing a profile. `offline` is the source everything else is cloned from.
    static func engineRoot(for profile: EngineProfile) -> URL {
        switch profile {
        case .offline: return Paths.wineEngineRoot
        case .online:  return Paths.onlineEngineRoot
        case .legacy:  return Paths.legacyEngineRoot
        case .directX12: return Paths.directX12EngineRoot
        }
    }

    /// One line describing what a Rescan found — and what it deliberately did NOT find.
    ///
    /// A bare count is worse than it looks. Rescan only *discovers* engines that already exist, but
    /// Online and Legacy are created on demand when a bottle selects them, so a machine that has
    /// never used them truthfully reports "Found 2" forever. Reported as "even when I click rescan
    /// it doesn't show anything new" — the button was doing its job and saying nothing about the
    /// one thing the person was actually waiting for.
    func rescanSummary() -> String {
        if installations.isEmpty {
            return "No Wine builds found. Use View ▸ Setup Assistant to install one."
        }
        let n = installations.count
        let found = "Found \(n) Wine build\(n == 1 ? "" : "s")."
        let missing = [EngineProfile.online, .legacy].filter { !isEngineInstalled($0) }
        guard !missing.isEmpty else { return found }
        let names = missing.map(\.shortName).joined(separator: " and ")
        return found + " The \(names) engine\(missing.count == 1 ? "" : "s") "
            + "build\(missing.count == 1 ? "s" : "") automatically when you pick "
            + "\(missing.count == 1 ? "it" : "one") in a bottle's Configuration ▸ Engine — "
            + "Rescan can't create \(missing.count == 1 ? "it" : "them")."
    }

    /// Gives every engine Decanter installed the movie decoders its games need (`VideoSupport`). Runs
    /// when the app opens and before each launch, which is how an engine set up by an older Decanter
    /// gets them. Other people's Wine builds (Whisky, CrossOver) are left alone.
    func ensureVideoSupport() async {
        guard let bundle = Paths.bundledVideoSupport else { return }
        let engines = EngineProfile.switchable.filter(isEngineInstalled)   // the DirectX 12 one has its own
            .map { Self.engineRoot(for: $0).appendingPathComponent("Libraries", isDirectory: true) }
        for (_, problem) in await VideoSupport.ensureInstalled(from: bundle, inEngines: engines) {
            TaskConsole(title: "Movies").append(
                "Movies in games may not play, and a game that opens with one may stay black. \(problem)")
        }
    }

    /// Is this profile's engine present?
    func isEngineInstalled(_ profile: EngineProfile) -> Bool {
        FileManager.default.fileExists(
            atPath: profile.binDirectory.appendingPathComponent("wine").path)
    }

    /// Clone the tuned engine into an independent copy for `profile`.
    ///
    /// Written once and parameterised rather than copied per profile. Three near-identical
    /// functions is how the picker and the launcher resolver drifted apart earlier in this project,
    /// and a third engine makes that risk concrete rather than theoretical.
    @discardableResult
    func cloneEngine(for profile: EngineProfile, console: TaskConsole? = nil) async -> Bool {
        guard profile != .offline else { return true }        // offline IS the source
        guard EngineProfile.switchable.contains(profile) else {
            console?.append("The \(profile.label) engine isn't a copy of the main one, so Decanter can't make it.")
            return false
        }
        if isEngineInstalled(profile) {
            console?.append("\(profile.label) engine already present."); return true
        }
        guard isEngineInstalled(.offline) else {
            console?.append("The main engine is not installed yet — run Setup Assistant first.")
            return false
        }
        let dest = Self.engineRoot(for: profile)
        console?.append("Cloning the engine (APFS clone — instant, uses almost no disk)…")
        try? FileManager.default.removeItem(at: dest)
        let result = try? await Shell.run(
            URL(fileURLWithPath: "/bin/cp"),
            arguments: ["-Rc", Paths.wineEngineRoot.path, dest.path],
            environment: ProcessInfo.processInfo.environment)
        guard result?.exitCode == 0, isEngineInstalled(profile) else {
            console?.append("Clone failed: \(result?.stderr ?? "unknown error")")
            return false
        }
        rescanInstallations()
        console?.append("\(profile.label) engine ready at \(dest.lastPathComponent).")
        return true
    }

    @discardableResult
    func cloneEngineForOnline(console: TaskConsole? = nil) async -> Bool {
        await cloneEngine(for: .online, console: console)
    }

    /// Throw away the online engine and re-clone it from the offline one.
    ///
    /// This is what makes the isolation worth having: experiment freely on the online engine, and
    /// if it ends up broken, restore a known-good copy in about a second instead of re-downloading
    /// 480 MB. The offline engine is only ever read from, never written to.
    /// Throw a profile's engine away and re-clone it from the tuned one.
    ///
    /// This is what makes the isolation worth having: break the legacy or online engine freely, and
    /// restore a known-good copy in about a second rather than re-downloading 480 MB. The offline
    /// engine is only ever read from.
    @discardableResult
    func resetEngine(for profile: EngineProfile, console: TaskConsole? = nil) async -> Bool {
        guard profile != .offline else {
            console?.append("The tuned engine is the source — reinstall it via Setup Assistant instead.")
            return false
        }
        // Resetting deletes first. This one can't be made again from the main engine.
        guard EngineProfile.switchable.contains(profile) else {
            console?.append("The \(profile.label) engine was set up by hand and can't be reset.")
            return false
        }
        // Awaited separately: `||` short-circuits through an autoclosure, which cannot carry an
        // async call. Both checks are wanted anyway.
        let steamUp = await isSteamRunning()
        let gameUp = await isAnyGameRunning()
        if steamUp || gameUp {
            console?.append("Quit Steam and any running game first.")
            return false
        }
        console?.append("Removing the \(profile.label) engine…")
        try? FileManager.default.removeItem(at: Self.engineRoot(for: profile))
        rescanInstallations()
        return await cloneEngine(for: profile, console: console)
    }

    @discardableResult
    func resetOnlineEngine(console: TaskConsole? = nil) async -> Bool {
        await resetEngine(for: .online, console: console)
    }

    /// The discovered installation backing the online engine, if it exists.
    var onlineInstallation: WineInstallation? {
        installations.first {
            $0.binDirectory.standardizedFileURL == Paths.onlineEngineBin.standardizedFileURL
        }
    }

    // MARK: Per-game graphics driver (DXMT)

    /// Choose, for one game's executable only, whose copy of each DLL Wine loads.
    private func setDLLOverrides(_ dlls: [String], to value: String, forExecutable exe: String,
                                 installation: WineInstallation, env: [String: String],
                                 console: TaskConsole?) async {
        // NOTE THE TRAILING BACKSLASH. Written without it this concatenates to
        // `…\AppDefaultsPeggle.exe\DllOverrides` — a key that does not exist, so every write
        // "succeeds" against the wrong key. That exact typo shipped once already in the software-2D
        // writer; both were introduced by a heredoc eating the final backslash, and both looked
        // correct in review.
        let key = #"HKCU\Software\Wine\AppDefaults\"# + exe + #"\DllOverrides"#
        var appliedAll = true
        for dll in dlls {
            // Check the result — a failure that passes as success is the whole reason the
            // registry-vs-DLL-files bug (F4) survived as long as it did.
            let r = try? await Shell.run(installation.loader,
                                         arguments: ["reg", "add", key, "/v", dll,
                                                     "/t", "REG_SZ", "/d", value, "/f"],
                                         environment: env)
            if r?.succeeded != true { appliedAll = false }
        }
        if !appliedAll { console?.append("Could not set overrides for \(exe).") }
    }

    /// Games found under this bottle's Steam library, as (folder, main .exe name).
    ///
    /// Steam lays every title out as `steamapps/common/<Title>/`. The main executable is picked as
    /// the largest top-level `.exe`, which beats guessing from the folder name: launchers and
    /// crash handlers ship alongside the game and are invariably much smaller.
    func detectedSteamGames(in bottle: Bottle) -> [(folder: URL, exe: String)] {
        let fm = FileManager.default
        var found: [(folder: URL, exe: String)] = []
        // Every library Steam knows (SteamLibraries), so a game moved to an SSD keeps its DLLs.
        for steamapps in SteamLibraries.steamappsFolders(prefix: bottle.url) {
        let common = steamapps.appendingPathComponent("common", isDirectory: true)
        guard let dirs = try? fm.contentsOfDirectory(at: common, includingPropertiesForKeys: nil) else { continue }
        let dirKey: Set<URLResourceKey> = [.isDirectoryKey]
        for dir in dirs where (try? dir.resourceValues(forKeys: dirKey))?.isDirectory == true {
            let sizeKeys: Set<URLResourceKey> = [.fileSizeKey]
            guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(sizeKeys))
            else { continue }
            func bytes(_ u: URL) -> Int { (try? u.resourceValues(forKeys: sizeKeys).fileSize) ?? 0 }
            let exes = files.filter { $0.pathExtension.lowercased() == "exe" }
            guard let biggest = exes.max(by: { bytes($0) < bytes($1) }) else { continue }
            found.append((dir, biggest.lastPathComponent))
        }
        }
        return found
    }

    // MARK: Generated game launchers

    /// Non-game Steam app ids. Defined once in `GameScanner` because the picker and the launcher
    /// resolver must agree: the same id (228980, Steamworks Common Redistributables) both made a
    /// one-game prefix look ambiguous here and listed itself as a game there.
    private static var nonGameAppIDs: Set<String> { GameScanner.nonGameAppIDs }

    /// Which single game does this bottle represent?
    ///
    /// Resolution order matters. `directExecutable` is an explicit choice by the user (it exists
    /// because some titles' Steam entry point is an anti-cheat shim that cannot work under Wine),
    /// so it wins outright. Otherwise the Steam app id is resolved through the appmanifest, which
    /// names the install folder exactly — far better than guessing at the biggest folder, because
    /// one prefix here holds Sekiro, JJBA and Half Sword at once.
    ///
    /// Returns nil for a plain Steam launcher bottle, which correctly has no game app.
    func resolvedGame(for bottle: Bottle) -> GameAppBuilder.Game? {
        let fm = FileManager.default
        let steamRoot = bottle.driveC.appendingPathComponent("Program Files (x86)/Steam", isDirectory: true)
        let appID = steamAppID(for: bottle)

        let direct = (bottle.settings.directExecutable ?? "").trimmingCharacters(in: .whitespaces)
        // A bottle pointed at Steam's own installer or client (made from the "+" picker before it
        // filtered those) has no game: it is a Steam launcher, and Play must not run the installer.
        // Checked before the single-manifest fallback below, which would hand it someone's game.
        if GameScanner.isSteamItself(direct) { return nil }
        if !direct.isEmpty {
            if let exe = Self.movedExecutable(direct, prefix: bottle.url, driveC: bottle.driveC)
                ?? Self.resolveStoredExecutable(direct, driveC: bottle.driveC),
               fm.fileExists(atPath: exe.path) {
                return GameAppBuilder.Game(name: bottle.name,
                                           folder: exe.deletingLastPathComponent(),
                                           executable: exe,
                                           appID: appID,
                                           prefersDirectLaunch: true)
            }
        }

        // No app id configured? Fall back to what is actually installed in the prefix.
        //
        // A bottle created straight from "New Bottle" has no `-applaunch` and no steamAppID, so
        // requiring one meant a prefix containing exactly one game produced no launcher at all —
        // which is precisely the case a user expects to just work (hit on the Half Sword bottle).
        //
        // Only when there is EXACTLY ONE manifest. A prefix holding several games (this project's
        // Steam-Wine11 holds three) is a launcher bottle, and guessing which of them it "means"
        // would produce a launcher for the wrong title.
        let resolvedID: String
        let libraries = SteamLibraries.steamappsFolders(prefix: bottle.url)
        if let appID, !appID.isEmpty {
            resolvedID = appID
        } else {
            let ids = libraries.flatMap { (try? fm.contentsOfDirectory(atPath: $0.path)) ?? [] }
                .filter { $0.hasPrefix("appmanifest_") && $0.hasSuffix(".acf") }
                .map { $0.replacingOccurrences(of: "appmanifest_", with: "")
                         .replacingOccurrences(of: ".acf", with: "") }
                .filter { !Self.nonGameAppIDs.contains($0) }
            guard ids.count == 1, let only = ids.first else { return nil }
            resolvedID = only
        }

        // Whichever library holds the game: the bottle's own, or one on another drive.
        guard let library = libraries.first(where: {
            fm.fileExists(atPath: $0.appendingPathComponent("appmanifest_\(resolvedID).acf").path)
        }) else { return nil }
        let manifest = library.appendingPathComponent("appmanifest_\(resolvedID).acf")
        guard let text = try? String(contentsOf: manifest, encoding: .utf8),
              let installDir = acfValue("installdir", in: text)
        else { return nil }

        let folder = library.appendingPathComponent("common/\(installDir)", isDirectory: true)
        guard let exe = GameScanner.largestExecutable(in: folder) else { return nil }
        return GameAppBuilder.Game(name: acfValue("name", in: text) ?? bottle.name,
                                   folder: folder, executable: exe, appID: appID)
    }

    /// Turn a stored executable path into a real macOS URL.
    ///
    /// `directExecutable` is written by whatever produced it, and in practice that is a **quoted
    /// Windows path**: `"C:\Program Files (x86)\Steam\steamapps\common\…\ASBR.exe"`. The
    /// original code only handled macOS paths — anything not starting with `/` was appended to
    /// `drive_c` verbatim, quotes and backslashes and all, producing a path that can never exist.
    ///
    /// So `directExecutable` never resolved for ANY bottle. JJBA appeared to work only because it
    /// fell through to the app-id branch; the setting that exists precisely to bypass Steam was
    /// silently doing nothing.
    ///
    /// Handles, in order: surrounding quotes, absolute macOS paths, `X:\…` drive letters, and
    /// backslash-separated relative paths.
    static func resolveStoredExecutable(_ raw: String, driveC: URL) -> URL? {
        var s = raw.trimmingCharacters(in: .whitespaces)
        if s.count >= 2, s.hasPrefix("\""), s.hasSuffix("\"") { s = String(s.dropFirst().dropLast()) }
        guard !s.isEmpty else { return nil }

        if s.hasPrefix("/") { return URL(fileURLWithPath: s) }

        // Drive letter: "C:\rest" or "C:/rest". Everything after the colon-separator is relative
        // to drive_c — Decanter only ever maps one drive.
        let chars = Array(s)
        if chars.count > 2, chars[1] == ":" {
            var rest = String(chars.dropFirst(2))
            while rest.hasPrefix("\\") || rest.hasPrefix("/") { rest = String(rest.dropFirst()) }
            return driveC.appendingPathComponent(rest.replacingOccurrences(of: "\\", with: "/"))
        }
        return driveC.appendingPathComponent(s.replacingOccurrences(of: "\\", with: "/"))
    }

    /// A stored game path whose file Steam has since moved to another library (Steam ▸ Settings ▸
    /// Storage ▸ Move), resolved to where it is now. Nil when the stored file is still there, or
    /// when it isn't in any library: callers then keep the stored path as it was.
    static func movedExecutable(_ stored: String, prefix: URL, driveC: URL) -> URL? {
        guard let exe = resolveStoredExecutable(stored, driveC: driveC),
              !FileManager.default.fileExists(atPath: exe.path) else { return nil }
        return SteamLibraries.relocated(exe, prefix: prefix)
    }

    /// The bottle's Steam app id, from the explicit setting or parsed out of `-applaunch <id>`.
    private func steamAppID(for bottle: Bottle) -> String? {
        let explicit = (bottle.settings.steamAppID ?? "").trimmingCharacters(in: .whitespaces)
        if !explicit.isEmpty { return explicit }
        guard let r = bottle.settings.steamArguments.range(of: "-applaunch ") else { return nil }
        let id = bottle.settings.steamArguments[r.upperBound...].prefix(while: { $0.isNumber })
        return id.isEmpty ? nil : String(id)
    }

    // Executable selection lives in `GameScanner.largestExecutable`, shared with the new-bottle
    // picker so the list a user chooses from and the binary the launcher runs can never disagree.

    /// The distinct prefixes to scan.
    ///
    /// Distinct, not per-bottle: three of this project's bottles share `Steam-Wine11`, so scanning
    /// per bottle listed every game three times.
    ///
    /// Without the DirectX 12 setups: their Steam lists every game on a shared drive, and a game
    /// added from there would be opened with the wrong engine.
    var scannablePrefixes: [URL] {
        var seen = Set<String>()
        return bottles.filter { !$0.settings.usesDirectX12Engine }.compactMap { bottle in
            let prefix = bottle.url.standardizedFileURL
            return seen.insert(prefix.path).inserted ? prefix : nil
        }
    }

    /// Every game found across the prefixes Decanter knows about.
    ///
    /// `nonisolated` and taking the prefixes as a parameter ON PURPOSE. `AppModel` is `@MainActor`,
    /// so a main-actor method called from `Task.detached` simply hops back and does the work on the
    /// main actor anyway — the first version of this claimed to scan off the main thread and did
    /// not. Keeping the file walk out of the actor is what actually stops the sheet freezing.
    nonisolated static func scanForGames(in prefixes: [URL]) -> [GameScanner.FoundGame] {
        prefixes.flatMap { GameScanner.scan(prefix: $0) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// A bottle name not already taken.
    ///
    /// Originally required because the generated launcher's path was derived from the name, so two
    /// bottles sharing one silently overwrote each other's `.app`. That generator is gone, but
    /// duplicate names are still worth avoiding: the sidebar becomes ambiguous and every message
    /// naming a bottle stops identifying which. Numbering keeps it readable.
    func uniqueBottleName(_ wanted: String) -> String {
        let base = wanted.trimmingCharacters(in: .whitespaces)
        guard !base.isEmpty else { return uniqueBottleName("Bottle") }
        let taken = Set(bottles.map { $0.name })
        guard taken.contains(base) else { return base }
        var n = 2
        while taken.contains("\(base) \(n)") { n += 1 }
        return "\(base) \(n)"
    }

    /// Does a bottle already exist for this game? Used to mark it in the picker rather than
    /// silently creating a near-duplicate.
    ///
    /// Delegates to `resolvedGame` rather than re-deriving the answer from `steamAppID` /
    /// `directExecutable`. The first version did re-derive it and was wrong: a bottle created
    /// straight from "New Bottle" has NEITHER field set and resolves its game through the
    /// single-manifest fallback, so the Half Sword bottle went unmarked while genuinely owning
    /// that game. Comparing resolved executables makes the badge mean exactly what the Play button
    /// will do, and keeps the two from drifting apart again.
    func existingBottle(for game: GameScanner.FoundGame) -> Bottle? {
        bottles.first { bottle in
            // A DirectX 12 bottle plays the same files from a Windows setup of its own.
            guard bottle.url.standardizedFileURL.path == game.prefix.path
                    || bottle.settings.usesDirectX12Engine else { return false }
            return resolvedGame(for: bottle)?.executable.path == game.executable.path
        }
    }

    /// Create a bottle already configured to play `game`.
    ///
    /// Reuses the game's EXISTING prefix rather than booting a fresh one. A new prefix would mean
    /// reinstalling Steam and re-downloading the game for no benefit — the same reasoning the
    /// hand-written JJBA launcher records for sharing Sekiro's prefix.
    @discardableResult
    func createBottle(named name: String, for game: GameScanner.FoundGame,
                      select: Bool = true) -> Bottle.ID? {
        guard let installation = defaultInstallation else { return nil }
        var bottle = Bottle(name: uniqueBottleName(name.isEmpty ? game.name : name), url: game.prefix)
        bottle.wineBinDirectory = installation.binDirectory
        // A program picked by hand out of a DirectX 12 setup stays on that setup's engine.
        if bottles.contains(where: { $0.settings.usesDirectX12Engine
            && PrefixSharing.key(for: $0.url) == PrefixSharing.key(for: bottle.url) }) {
            bottle.settings.engineProfile = .directX12
            bottle.settings.graphics = .d3dmetal
            bottle.wineBinDirectory = Paths.directX12EngineBin
        }
        bottle.isInitialized = true          // the prefix already exists and is booted
        if let id = game.appID {
            bottle.settings.steamAppID = id
            bottle.settings.steamArguments = "-silent -no-cef-sandbox -skipinitialbootstrap -applaunch \(id)"
        } else {
            // No Steam id: point straight at the binary, which is the only way to start a
            // non-Steam title.
            bottle.settings.directExecutable = game.executable.path
        }
        bottles.append(bottle)
        if select { selectedBottleID = bottle.id }      // auto-added games don't steal the selection
        setDismissed(false, gameOf: bottle)             // re-adding by hand un-hides it for good
        saveBottles()

        // No launcher bundle is generated. Decanter used to write a `.app` per game into
        // ~/Applications and route Play through it; removed as "a useless extra step that just
        // gets in the way". Play now launches the game directly via `launchSteam`, which already
        // waits for Steam, honours direct-exe bottles and installs the graphics driver first —
        // everything the generated script was doing.
        return bottle.id
    }

    /// Help ▸ Report a Problem…: GitHub's bug form, pre-filled with this version, this Mac and the
    /// `--verify` report — home folder redacted, since GitHub issues are public. See `ProblemReport`.
    func problemReportURL() async -> URL {
        let report = await verifyReport().text
        return ProblemReport.issueURL(version: ProblemReport.appVersion(), mac: ProblemReport.thisMac(),
                                      report: ProblemReport.redactingHome(report, home: NSHomeDirectory()))
    }

    /// Full health check: is the RIGHT engine installed, and is everything loaded? Deeper than
    /// `doctor.sh` can go from the shell, because it uses the app's own probes — notably
    /// `supportsFastSync`, which reads the ntdll for `WINEMSYNC`/`WINEESYNC` rather than trusting
    /// a version number. A wine 10 without msync looks identical from outside and is the
    /// difference between smooth play and frame spikes.
    ///
    /// Extracted from the inline `--verify` dispatch during Phase 4 of the pre-release debug plan
    /// so "Export Diagnostics" can embed the exact same report a support session would ask for,
    /// rather than reimplementing it — same reasoning as `reclaimReport()` existing as its own
    /// function below. Returns the printable text and the list of failing labels (empty means
    /// "everything checks out"); the caller decides what to do with either.
    func verifyReport() async -> (text: String, problems: [String]) {
        var out = "\n=== Decanter verification ===\n\n"
        var problems: [String] = []
        func line(_ ok: Bool, _ label: String, _ detail: String = "") {
            out += "  \(ok ? "OK  " : "FAIL") \(label)\(detail.isEmpty ? "" : "  —  \(detail)")\n"
            if !ok { problems.append(label) }
        }

        out += "SYSTEM\n"
        line(isRosettaInstalled, "Rosetta 2 installed",
             isRosettaInstalled ? "" : "run: softwareupdate --install-rosetta")

        out += "\nENGINE\n"
        if let engine = defaultInstallation {
            // Ask the engine directly rather than reading `engine.version`. That field is
            // filled in ASYNCHRONOUSLY after discovery, so a synchronous check sees nil and
            // reports a perfectly good engine as incomplete — which this hook did on its first
            // run. A health check that invents problems is worse than no health check.
            let reportedVersion = await Wine.version(of: engine)
            line(true, "Engine found", "\(engine.name) \(reportedVersion ?? "version unknown")")
            line(reportedVersion != nil, "Engine version readable",
                 reportedVersion ?? "wine --version returned nothing; the engine may be incomplete")
            line(engine.isSteamCapable, "New enough for Steam",
                 engine.isSteamCapable ? "" : "too old — Steam will fail to start")
            // The check that matters most and is invisible from outside.
            line(engine.supportsFastSync, "Fast sync (msync) present",
                 engine.supportsFastSync
                    ? "this is the tuned build"
                    : "WRONG BUILD — plays with frame spikes; reinstall via Setup Assistant")
            line(FileManager.default.isExecutableFile(atPath: engine.loader.path),
                 "wine binary is executable", engine.loader.path)
        } else {
            line(false, "Engine found", "none — run the Setup Assistant")
        }
        line(Paths.bundledDXMT != nil, "DXMT graphics payload bundled",
             Paths.bundledDXMT == nil ? "games will fall back to the slow renderer" : "")
        if let bundle = Paths.bundledVideoSupport, isEngineInstalled(.offline) {
            let installed = VideoSupport.isInstalled(from: bundle, inEngine: Paths.wineEngineLibraries)
            let works = installed ? await VideoSupport.check(engine: Paths.wineEngineLibraries) : false
            line(works, "Movies in games can play",
                 works ? "" : installed ? "the decoders are installed but won't load"
                                        : "decoders not installed — open Decanter once to add them")
        }

        out += "\nBOTTLES (\(bottles.count))\n"
        if bottles.isEmpty { line(false, "At least one bottle", "none yet — press the setup button") }
        for bottle in bottles {
            out += "\n  [\(bottle.name)]\n"
            // F20 (bug-sweep): `isInitialized` is a STORED property, set once at creation and
            // never invalidated if the prefix later disappears (moved support dir, a partial
            // restore, a hand-deleted prefix). Every other line in --verify probes live state;
            // this one trusted persisted metadata inside the exact tool whose job is checking
            // reality — and this is the tool this project's own docs point people to when
            // already confused, so a wrong answer here costs more than its size. Print the live
            // check FIRST so the root cause shows before any downstream Steam checks that would
            // otherwise misattribute the failure.
            let prefixExists = FileManager.default.fileExists(atPath: bottle.url.path)
            line(prefixExists, "  prefix present", prefixExists ? "" : bottle.url.path)
            line(bottle.isInitialized, "  prefix initialised")
            line(bottle.isSteamInstalled, "  Steam installed")
            line(bottle.isSteamBootstrapped, "  Steam client downloaded",
                 bottle.isSteamBootstrapped ? "" : "launch Steam once and WAIT — it downloads itself")
            if let game = resolvedGame(for: bottle) {
                line(FileManager.default.fileExists(atPath: game.executable.path),
                     "  game executable present", game.executable.lastPathComponent)
            } else {
                out += "       --  no game (this is a launcher bottle)\n"
            }
        }

        out += problems.isEmpty
            ? "\nEverything checks out.\n"
            : "\n\(problems.count) problem(s): \(problems.map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: ", "))\n"
        return (out, problems)
    }

    /// Make the prefix's registry match `software2D` before launching.
    ///
    /// F5 (bug-sweep): build the printable report for `--reclaim`. Gathers what's actually on
    /// disk, what bottles.json references, and what `~/Applications/*.app` launchers reference,
    /// then hands the classification to `OrphanReclaim` — this function does I/O, `OrphanReclaim`
    /// does none, so the "is this actually orphaned" logic stays unit-testable.
    private func reclaimReport() -> String {
        let fm = FileManager.default
        func names(in dir: URL) -> [String] {
            (try? fm.contentsOfDirectory(atPath: dir.path))?
                .filter { !$0.hasPrefix(".") } ?? []
        }
        func size(_ url: URL) -> Int {
            guard let e = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey],
                                        options: [.skipsHiddenFiles]) else { return 0 }
            var total = 0
            for case let u as URL in e {
                total += (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            }
            return total
        }
        func human(_ bytes: Int) -> String {
            ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        }

        // Every hand-made launcher's shader-cache path, so a directory unreferenced by
        // bottles.json but referenced HERE is correctly kept, not reported reclaimable.
        var referencedByLaunchers = Set<String>()
        let appsDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
        if let apps = try? fm.contentsOfDirectory(at: appsDir, includingPropertiesForKeys: nil) {
            for app in apps where app.pathExtension == "app" {
                let macOSDir = app.appendingPathComponent("Contents/MacOS")
                guard let bins = try? fm.contentsOfDirectory(at: macOSDir, includingPropertiesForKeys: nil) else { continue }
                for bin in bins {
                    guard let text = try? String(contentsOf: bin, encoding: .utf8) else { continue }
                    for line in text.split(separator: "\n") where line.contains("ShaderCache/") {
                        if let range = line.range(of: "ShaderCache/") {
                            let rest = line[range.upperBound...]
                            let name = rest.prefix { $0 != "\"" && $0 != "/" && $0 != "'" }
                            if !name.isEmpty { referencedByLaunchers.insert(String(name)) }
                        }
                    }
                }
            }
        }

        // Both the PREFIX name (the old, only scoping) and each bottle's own resolved per-game
        // key (see `shaderCacheOverride`) — a per-game cache dir Decanter creates for a title with
        // no external hand-tuned launcher (Half Sword, Peggle, any future game) has no OTHER
        // reference anywhere, and without this it would be reported reclaimable the very first
        // time `--reclaim` ran after this feature shipped.
        let referencedByBottles = Set(bottles.flatMap { bottle -> [String] in
            var keys = [bottle.url.lastPathComponent]
            if let gameKey = shaderCacheGameKey(for: bottle) { keys.append(gameKey) }
            return keys
        })
        let bottleOrphans = OrphanReclaim.orphanedBottleDirs(
            present: names(in: Paths.bottlesRoot), referencedByBottles: referencedByBottles)
        let cacheOrphans = OrphanReclaim.orphanedShaderCacheDirs(
            present: names(in: Paths.shaderCacheRoot), referencedByBottles: referencedByBottles,
            referencedByLaunchers: referencedByLaunchers)

        var out = "\n=== Decanter reclaim report — LIST ONLY, nothing deleted ===\n\n"
        out += "Backups/ was not scanned — it holds RESTORE-*.sh's rollback material and is "
             + "never in scope for this report.\n"
        if referencedByLaunchers.isEmpty {
            out += "No ~/Applications launcher shader-cache references found.\n"
        } else {
            out += "Launcher-referenced shader caches (excluded): \(referencedByLaunchers.sorted().joined(separator: ", "))\n"
        }

        out += "\nBOTTLES/ (\(bottleOrphans.count) reclaimable)\n"
        for item in bottleOrphans {
            let bytes = size(Paths.bottlesRoot.appendingPathComponent(item.name))
            out += "  \(item.name)  —  \(human(bytes))  —  \(item.reason)\n"
        }

        out += "\nSHADERCACHE/ (\(cacheOrphans.count) reclaimable)\n"
        for item in cacheOrphans {
            let bytes = size(Paths.shaderCacheRoot.appendingPathComponent(item.name))
            out += "  \(item.name)  —  \(human(bytes))  —  \(item.reason)\n"
        }
        out += "\nNothing was deleted. Review the list above and remove anything yourself if you "
             + "want the space back.\n"
        return out
    }

    /// ⚠️ THE SETTING USED TO DO NOTHING UNLESS YOU PRESSED "Apply to Prefix". `applySoftware2D`
    /// was reachable only from `applyRegistry`, so toggling it on and pressing Play changed
    /// nothing at all — reported as "I turned the 2D game thing on and it's still slow", and it
    /// was a design fault, not user error. A per-game override that the game must be launched
    /// with has to be written ON LAUNCH, not on a button the user has no reason to press.
    func ensureSoftware2D(for bottle: Bottle) async {
        guard let installation = installation(for: bottle) else { return }
        let console = TaskConsole(title: "2D")
        await applySoftware2D(bottle, installation: installation,
                              env: Wine.environment(for: bottle, using: installation),
                              console: console)
    }

    /// Same shape and same reason as `ensureSoftware2D` immediately above — a per-game registry
    /// setting the game must already have when it launches has to be written ON LAUNCH, applied
    /// fresh every time (not once, by hand) so a changed display or resolution is picked up
    /// automatically.
    func ensureBorderlessFullscreen(for bottle: Bottle) async {
        guard let installation = installation(for: bottle) else { return }
        let console = TaskConsole(title: "Fullscreen")
        await applyBorderlessFullscreen(bottle, installation: installation,
                                        env: Wine.environment(for: bottle, using: installation),
                                        console: console)
    }

    /// Launch the bundled GPU keep-alive helper for `bottle`'s resolved game, if
    /// `BottleSettings.gpuKeepAlive` is on. No-op when the setting is off, no game resolves, the
    /// bundle doesn't carry the helper (a dev build via `swift run`, not `Scripts/make_app.sh`),
    /// or an instance is already running — `gpukeepalive` itself never checks whether another copy
    /// is already active (that guard lived in the external launcher's shell script, as a plain
    /// `pgrep -f gpukeepalive` before spawning); it has to happen here instead now.
    ///
    /// Fire-and-forget by design, matching `Sources/GPUKeepalive/main.swift`'s own "NO REAPER
    /// HERE" choice: the helper self-manages its lifetime (exits once the watched exe has been
    /// seen and gone away, or if it never appears within its own 10-minute grace period) — a
    /// supervising reaper on the launcher side failed twice during the original investigation
    /// (2026-07-19) and silently invalidated two validation sessions before anyone noticed.
    private func launchGPUKeepAliveIfNeeded(for bottle: Bottle) async {
        guard bottle.settings.gpuKeepAlive,
              let helper = Paths.bundledGPUKeepalive,
              let exeName = resolvedGame(for: bottle)?.executable.lastPathComponent
        else { return }
        guard await !isProcessRunning(named: "gpukeepalive") else { return }
        _ = try? Shell.stream(helper, arguments: ["50000", exeName],
                              onOutput: { _ in }, onExit: { _ in })
    }

    /// Configures a per-app Wine virtual desktop for `bottle`'s resolved game, sized to the main
    /// screen's own point resolution — a borderless window that fills the screen (Direct
    /// presentation) while remaining a real window, so Cmd+Tab and the Dock still work. See
    /// `BottleSettings.borderlessFullscreen`'s doc comment for how this gap was found.
    ///
    /// Scoped to ONE executable, never prefix-wide: the leading `reg delete` clears any GLOBAL
    /// `HKCU\Software\Wine\Explorer\Desktop` value defensively, so this can never put Steam itself
    /// (or a sibling bottle sharing this prefix) into windowed/virtual-desktop mode by accident.
    ///
    /// Deliberately does NOT run `wineserver -k` the way the external launcher this was found
    /// against does — that kills every wine process in the PREFIX, and `Steam-Wine11` is shared
    /// by three other bottles that could be mid-session. The registry write still takes effect on
    /// THIS launch's own fresh process; forcing an immediate reload for every bottle sharing the
    /// prefix is not worth that risk.
    private func applyBorderlessFullscreen(_ bottle: Bottle, installation: WineInstallation,
                                           env: [String: String], console: TaskConsole) async {
        // `nativeWindow` is the opposite trade (a real window instead of a borderless desktop);
        // when a bottle has both on, it wins — `ensureNativeWindow` undoes what this would write.
        guard bottle.settings.borderlessFullscreen, !nativeWindowApplies(to: bottle),
              let exe = resolvedGame(for: bottle)?.executable.lastPathComponent
        else { return }

        let size = NSScreen.main?.frame.size ?? CGSize(width: 1920, height: 1080)
        let resolution = "\(Int(size.width))x\(Int(size.height))"

        _ = try? await Shell.run(installation.loader,
                                 arguments: ["reg", "delete", #"HKCU\Software\Wine\Explorer"#,
                                            "/v", "Desktop", "/f"],
                                 environment: env)
        let appKey = #"HKCU\Software\Wine\AppDefaults\"# + exe + #"\Explorer"#
        let r1 = try? await Shell.run(installation.loader,
                                      arguments: ["reg", "add", appKey, "/v", "Desktop",
                                                 "/t", "REG_SZ", "/d", "Default", "/f"],
                                      environment: env)
        let r2 = try? await Shell.run(installation.loader,
                                      arguments: ["reg", "add",
                                                 #"HKCU\Software\Wine\Explorer\Desktops"#,
                                                 "/v", "Default", "/t", "REG_SZ", "/d", resolution, "/f"],
                                      environment: env)
        if r1?.succeeded == true && r2?.succeeded == true {
            console.append("Borderless fullscreen configured for \(exe) at \(resolution).")
        } else {
            console.append("Could not configure borderless fullscreen for \(exe).")
        }

        if exe.lowercased() == "sekiro.exe" {
            let width = Int(size.width), height = Int(size.height)
            patchSekiroGraphicsConfig(bottle: bottle,
                                      values: SekiroGraphicsConfig.fullscreenValues(width: width, height: height),
                                      summary: "\(width)×\(height), fullscreen", console: console)
        }
    }

    /// Same shape as `ensureBorderlessFullscreen`: settings the game must already have when it
    /// starts are written fresh on every launch. For a "Real game window" bottle that means:
    ///   - remove the per-app virtual desktop a borderless session may have left on this exe —
    ///     otherwise Wine puts the game straight back inside a borderless desktop window;
    ///   - for Sekiro, switch its own config to windowed at the screen's FULLSCREEN content size.
    ///     The game renders at its window size and the window does not grow when macOS takes it
    ///     fullscreen, so any smaller size means black bars in fullscreen.
    func ensureNativeWindow(for bottle: Bottle) async {
        guard nativeWindowApplies(to: bottle),
              let installation = installation(for: bottle),
              let exe = resolvedGame(for: bottle)?.executable.lastPathComponent
        else { return }
        let console = TaskConsole(title: "Window")
        let env = Wine.environment(for: bottle, using: installation)
        let appKey = #"HKCU\Software\Wine\AppDefaults\"# + exe + #"\Explorer"#
        // Fails harmlessly ("value not found") when there was no desktop to remove.
        _ = try? await Shell.run(installation.loader,
                                 arguments: ["reg", "delete", appKey, "/v", "Desktop", "/f"],
                                 environment: env)

        guard exe.lowercased() == "sekiro.exe" else { return }
        guard let size = NativeWindow.currentFullscreenContentSize() else {
            console.append("No screen found — left Sekiro's window size as it was.")
            return
        }
        let width = Int(size.width), height = Int(size.height)
        patchSekiroGraphicsConfig(bottle: bottle,
                                  values: SekiroGraphicsConfig.windowedValues(width: width, height: height),
                                  summary: "\(width)×\(height), windowed", console: console)
    }

    /// Sekiro keeps its OWN window mode and resolution in `GraphicsConfig.xml`, which outranks
    /// anything Wine does with the window — see `SekiroGraphicsConfig` for the file's quirks.
    /// Same settings-parity audit finding: only ever fixed by hand, via a one-time external
    /// script edit to this exact file — nothing in Decanter's own code knew this file existed.
    /// Silently does nothing if the file doesn't exist yet (the game's first run writes it).
    private func patchSekiroGraphicsConfig(bottle: Bottle, values: [String: String],
                                           summary: String, console: TaskConsole) {
        let path = SekiroGraphicsConfig.file(in: bottle)
        guard let data = try? Data(contentsOf: path),
              let text = String(data: data, encoding: .utf16LittleEndian),
              let patched = SekiroGraphicsConfig.patched(text, values: values),
              let newData = patched.data(using: .utf16LittleEndian)
        else { return }
        do {
            try newData.write(to: path)
            console.append("Sekiro's own graphics config updated to match (\(summary)).")
        } catch {
            console.append("Could not update Sekiro's graphics config: \(error.localizedDescription)")
        }
    }

    /// If `game` sits at the standard Unreal Engine `<Module>/Binaries/Win64` (or `Win32`) path,
    /// returns the top-level `<Module>.exe` redirector Steam actually launches — the target a
    /// per-exe graphics fix (DXMT DLLs, registry overrides) needs to use INSTEAD of the nested
    /// binary `largestExecutable` correctly identifies as "the game." Returns nil for any game
    /// that doesn't match this exact, extremely common packaging layout.
    nonisolated static func unrealRedirectorTarget(for game: (folder: URL, exe: String)) -> (folder: URL, exe: String)? {
        let binariesDir = game.folder
        let platform = binariesDir.lastPathComponent.lowercased()
        guard platform == "win64" || platform == "win32",
              binariesDir.deletingLastPathComponent().lastPathComponent.lowercased() == "binaries"
        else { return nil }
        let moduleDir = binariesDir.deletingLastPathComponent().deletingLastPathComponent()
        let redirector = moduleDir.deletingLastPathComponent()
            .appendingPathComponent("\(moduleDir.lastPathComponent).exe")
        guard FileManager.default.fileExists(atPath: redirector.path) else { return nil }
        return (folder: redirector.deletingLastPathComponent(), exe: redirector.lastPathComponent)
    }

    /// Hand-made launchers in ~/Applications (Sekiro.app, JJBA All-Star Battle.app) whose script runs
    /// a game from `folder` — matched on the path below `drive_c/`, since the scripts build the prefix
    /// part from a variable. A trailing slash keeps "common/Sekiro/" from matching "Sekiro-Inbetween".
    nonisolated static func externalLaunchers(using folder: URL, applications: URL? = nil) -> [String] {
        let path = folder.standardizedFileURL.path
        guard let range = path.range(of: "/drive_c/") else { return [] }
        let tail = String(path[range.upperBound...]) + "/"
        let dir = applications ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
        let apps = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return apps.filter { $0.pathExtension == "app" }.compactMap { app -> String? in
            let macOS = app.appendingPathComponent("Contents/MacOS")
            let files = (try? FileManager.default.contentsOfDirectory(at: macOS, includingPropertiesForKeys: [.fileSizeKey])) ?? []
            let uses = files.contains { file in
                guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 512_000,
                      let text = try? String(contentsOf: file, encoding: .utf8), text.hasPrefix("#!") else { return false }
                return text.contains(tail)
            }
            return uses ? app.deletingPathExtension().lastPathComponent : nil
        }
    }

    /// True when `folder` already holds exactly `source`'s DXMT DLLs. Sizes first (cheap), then
    /// contents: a rebuilt DLL can keep its exact size — the self-enabling frame-generation
    /// d3d11.dll is as long as the build it replaced — and a size-only check never installed it.
    nonisolated static func dxmtDLLsMatch(in folder: URL, source: URL) -> Bool {
        let fm = FileManager.default
        return Paths.dxmtDLLs.allSatisfy { dll in
            let installed = folder.appendingPathComponent(dll), wanted = source.appendingPathComponent(dll)
            let a = (try? installed.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1
            let b = (try? wanted.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -2
            return a == b && fm.contentsEqual(atPath: installed.path, andPath: wanted.path)
        }
    }

    /// The frame-generation DXMT has only ever run on macOS 26 and later. Its shaders come from
    /// Xcode 26's Metal compiler (AIR v26) and it carries a Metal 4 library, unlike the regular
    /// DXMT's Xcode 16.1 build, so it is not offered on older systems (Sequoia is untested).
    nonisolated static var frameGenerationOSSupported: Bool {
        ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0))
    }

    /// Why the Frame generation switch can't take effect for `bottle`, or nil when it can. The
    /// switch is disabled with this as its explanation: before, a game that another launcher runs
    /// (Sekiro, JoJo) showed a working switch that never did anything.
    func frameGenerationUnavailableReason(for bottle: Bottle) -> String? {
        if bottle.settings.graphics != .dxmt { return "Works with DXMT graphics only." }
        if !Self.frameGenerationOSSupported { return "Needs macOS 26 or later." }
        if Paths.bundledDXMTInbetween == nil { return "This build of Decanter doesn't include it." }
        if let game = resolvedGame(for: bottle) {
            let launchers = Self.externalLaunchers(using: game.folder)
            if !launchers.isEmpty {
                return launchers.joined(separator: " and ") + " runs this game from the same folder, "
                    + "so frame generation stays off here. It needs a launcher of its own, as "
                    + "Sekiro (Inbetween).app has."
            }
        }
        return nil
    }

    /// Copy the bundled DXMT DLLs into each detected game and register the per-game DLL overrides.
    ///
    /// PER-GAME, NEVER PREFIX-WIDE. A prefix-wide d3d11/dxgi override routes Steam's own CEF UI
    /// through DXMT and black-screens the client (GAMING-STACK.md section 6), so the override is
    /// scoped to `AppDefaults\<exe>` and the DLLs are dropped beside the game rather than into
    /// system32.
    @discardableResult
    func installGraphicsDriver(in bottle: Bottle, console: TaskConsole? = nil) async -> Int {
        guard let installation = installation(for: bottle) else {
            console?.append("No Wine installation available for this bottle.")
            return 0
        }

        // SCOPE TO THIS BOTTLE'S OWN GAME.
        //
        // `detectedSteamGames` lists every game in the PREFIX, and three bottles here share
        // `Steam-Wine11`. Applying a per-bottle graphics choice to all of them means the Peggle
        // bottle set to WineD3D strips Sekiro's DXMT overrides — and then the Sekiro bottle puts
        // them back on the next pass, so the setting appears to do nothing while quietly fighting
        // its neighbours. Observed exactly that: WineD3D cleared 4 games, DXMT bottles re-added 4.
        //
        // A bottle that resolves a game touches ONLY that game. A launcher bottle (plain Steam,
        // resolves nothing) keeps the prefix-wide behaviour, which is what patches a whole fresh
        // Steam library in one go.
        var scoped: [(folder: URL, exe: String)]
        if let mine = resolvedGame(for: bottle) {
            let exeName = mine.executable.lastPathComponent
            scoped = detectedSteamGames(in: bottle).filter { $0.exe.lowercased() == exeName.lowercased() }
            // ⚠️ FOUND during a settings-parity audit (2026-08-29), and more fundamental than it
            // looks: `detectedSteamGames` only scans ONE level deep
            // (`steamapps/common/<Folder>/*.exe`), while `resolvedGame` (GameScanner's
            // `largestExecutable`) searches several levels down — bounded, but real. For a game
            // whose actual binary sits nested (every Unreal Engine title:
            // `<Module>/Binaries/Win64/<Module>-Win64-Shipping.exe`), the two functions report
            // DIFFERENT exe names for the SAME game, and the filter above silently returns EMPTY.
            // Confirmed live on Half Sword: this made `installGraphicsDriver` a complete no-op for
            // that bottle — not "targeting the wrong exe", literally doing nothing, ever. The
            // working DXMT install there existed purely from a one-time hand-applied fix that
            // Decanter's own code had no path to ever re-touch, verify, or reproduce.
            //
            // Falls back to `resolvedGame`'s own folder+exe directly when the filter finds
            // nothing, instead of silently scoping to zero games.
            if scoped.isEmpty {
                scoped = [(folder: mine.executable.deletingLastPathComponent(), exe: exeName)]
            }
        } else {
            scoped = detectedSteamGames(in: bottle)
        }
        // ⚠️ FOUND during a settings-parity audit (2026-08-29): standard Unreal Engine packaging
        // ALWAYS creates both a tiny top-level `<Name>.exe` redirector — what Steam actually
        // launches — and the real, huge engine binary nested at
        // `<Name>/Binaries/Win64/<Name>-Win64-Shipping.exe`. GameScanner's `largestExecutable`
        // correctly finds the nested binary for GAME IDENTIFICATION (it's the right answer to
        // "what game is this"), but DXMT's intercept DLLs have to sit beside whichever PROCESS
        // Direct3D calls actually happen in — the top-level redirector, not the one found by
        // size. Half Sword's DXMT install was WORKING only because someone had, by hand, copied
        // the DLLs and set the registry override on `HalfSwordUE5.exe` (confirmed live: the DLLs
        // existed ONLY there, not beside the resolved `HalfSwordUE5-Win64-Shipping.exe`). A fresh
        // Half Sword install, or any other Unreal Engine game added later, would have silently
        // installed to the wrong location and never taken effect. General on purpose, not
        // hardcoded to Half Sword — same fix for any game following this extremely common layout.
        // `for game in scoped` snapshots the array at loop start (Swift arrays are value types),
        // so appending to `scoped` inside the loop is safe — it does not extend this iteration.
        for game in scoped {
            if let wrapper = Self.unrealRedirectorTarget(for: game),
               !scoped.contains(where: { $0.exe.lowercased() == wrapper.exe.lowercased() }) {
                scoped.append(wrapper)
            }
        }

        // The DirectX 12 engine draws through Wine's own DLLs, whatever the picker was left on.
        if DirectX12Engine.isEngine(installation) {
            let env = Wine.environment(for: bottle, using: installation)
            for game in scoped {
                await setDLLOverrides(DirectX12Engine.gameDLLs, to: "builtin", forExecutable: game.exe,
                                      installation: installation, env: env, console: console)
            }
            return scoped.count
        }

        // HONOUR THE BACKEND THE USER PICKED.
        //
        // This used to install DXMT unconditionally, so 3 of the 4 options in Configuration ▸
        // Graphics ▸ Backend did nothing at all: `settings.graphics` was read only by the picker
        // that set it and by the label that displayed it back. Picking DXVK installed DXMT.
        switch bottle.settings.graphics {
        case .dxmt:
            break                                   // handled below

        case .wined3d:
            // F14 (bug-sweep): this used to just DELETE the per-exe override and rely on Wine's
            // override-absent default, which happens to be builtin for these DLLs (proven by a
            // scratch-prefix experiment: a same-directory native DLL was ignored with no override
            // configured at all). That's what `BottleSettings.derivedEnvironment`'s old
            // `WINEDLLOVERRIDES=...=b` was compensating for — except it did it PREFIX-WIDE, via the
            // environment of whatever process this bottle used to start Steam. Since Steam's own
            // launch environment is inherited by every `-applaunch` game afterward (see
            // Wine.swift's `derivedEnvironment` merge), that env var leaked WineD3D's builtin-only
            // override onto every OTHER bottle sharing the same Steam session — silently disabling
            // DXMT for a game like Sekiro if Peggle (set to WineD3D) happened to start Steam first.
            //
            // The fix is to make WineD3D symmetric with the other three backends: write an
            // EXPLICIT per-exe override instead of relying on absence-of-override, exactly like
            // DXMT does below. `derivedEnvironment` no longer sets the global env var at all.
            var applied = 0
            let env = Wine.environment(for: bottle, using: installation)
            for game in scoped {
                await setDLLOverrides(["d3d11", "dxgi", "d3d10core"], to: "builtin",
                                      forExecutable: game.exe, installation: installation,
                                      env: env, console: console)
                applied += 1
            }
            console?.append("WineD3D selected — set per-game graphics overrides for \(applied) game(s).")
            return applied

        case .dxvk:
            // NOT SHIPPED COMPLETE. The engine carries `DXVK/x64/{d3d11,d3d10core}.dll` and **no
            // `dxgi.dll`**. DXVK 1.10.3 needs its own dxgi: pairing it with Wine's builtin fails at
            // device creation with "D3D11CoreCreateDevice: Adapter is not a DXVK adapter", observed
            // directly on this machine. Installing the incomplete pair would swap one silent
            // failure for another, so say so instead.
            console?.append("DXVK isn't available in this build — the engine ships d3d11 and "
                            + "d3d10core but no matching dxgi.dll, and DXVK refuses to create a "
                            + "device without it. Use DXMT, or WineD3D for older games.")
            return 0

        case .d3dmetal:
            // Comes from CrossOver / Game Porting Toolkit, not from Decanter. Bottles imported from
            // CrossOver are set to this because THEIR engine provides it; Decanter's does not.
            console?.append("D3DMetal comes with CrossOver or the Game Porting Toolkit and isn't "
                            + "part of Decanter's engine. Use DXMT unless this bottle runs on a "
                            + "CrossOver engine that provides it.")
            return 0
        }

        guard let src = Paths.bundledDXMT else {
            console?.append("This build of Decanter ships no DXMT payload.")
            return 0
        }
        let frameGenOS = Self.frameGenerationOSSupported
        let inbetween = bottle.settings.frameGeneration && frameGenOS ? Paths.bundledDXMTInbetween : nil
        if bottle.settings.frameGeneration && inbetween == nil {
            console?.append(frameGenOS
                ? "Frame generation is on, but this build of Decanter ships no frame-generation "
                    + "DXMT (Assets/DXMT-Inbetween), so the regular DXMT is installed."
                : "Frame generation needs macOS 26 or later, so the regular DXMT is installed.")
        }
        let games = scoped
        if games.isEmpty { console?.append("No games found for this bottle yet.") }

        let fm = FileManager.default
        let env = Wine.environment(for: bottle, using: installation)
        var done = 0
        for game in games {
            // Skip COPYING the DLLs when they already match — this is what makes the call cheap
            // enough to run on every Steam launch. Size comparison is sufficient: the patched DLLs
            // are a different size from both stock DXMT and whatever the game itself shipped.
            //
            // ⚠️ F4 (bug-sweep, 2026-08-22): this used to be `if already { continue }` — skipping
            // the DLL copy ALSO skipped the registry-override write below, unconditionally. A game
            // whose DLLs matched but whose override had been cleared by something else (this
            // project has one concrete way that happens: switching a bottle to WineD3D and back —
            // WineD3D's branch clears the override but never touches the DLL files, so the very
            // next DXMT install call sees `already == true` and walks straight past restoring it)
            // silently stayed on WineD3D forever, while Configuration kept reporting DXMT as
            // active. REPRODUCED LIVE before this fix: cleared Peggle's DllOverrides key by hand,
            // re-ran `installGraphicsDriver` with DLLs already matching, and the key stayed absent.
            //
            // The fix is to make DLL-copying and override-writing two independent steps: skipping
            // one must never skip the other.
            // Frame generation: the Inbetween DLLs, unless another launcher runs this same folder
            // (Sekiro.app does Sekiro's): it would then get them too, unasked.
            var source = src
            if let inbetween {
                let others = Self.externalLaunchers(using: game.folder)
                if others.isEmpty {
                    source = inbetween
                } else {
                    console?.append("Frame generation left off for \(game.folder.lastPathComponent): "
                                    + others.joined(separator: ", ") + " runs this game from the same "
                                    + "folder and would get the frame-generation DXMT too. Give that game "
                                    + "a launcher of its own (as Sekiro (Inbetween).app does).")
                }
            }
            let already = Self.dxmtDLLsMatch(in: game.folder, source: source)

            var copied = true
            if !already {
                for dll in Paths.dxmtDLLs {
                    let dst = game.folder.appendingPathComponent(dll)
                    // Keep one backup of whatever was there first, so this is reversible by hand.
                    let backup = game.folder.appendingPathComponent(dll + ".decanter-orig")
                    if fm.fileExists(atPath: dst.path), !fm.fileExists(atPath: backup.path) {
                        try? fm.copyItem(at: dst, to: backup)
                    }
                    try? fm.removeItem(at: dst)
                    do { try fm.copyItem(at: source.appendingPathComponent(dll), to: dst) }
                    catch { console?.append("Could not write \(dll) into \(game.folder.lastPathComponent): \(error.localizedDescription)"); copied = false }
                }
            }
            guard copied else { continue }

            // ALWAYS check/re-assert the registry writes, even when the DLL copy above was
            // skipped. Copying the DLLs is only half the job — without the override Wine ignores
            // them entirely and the game falls back to WineD3D, which is precisely the slow path
            // this feature exists to avoid. Discarding the result meant a silent failure would
            // still be reported as "installed", and the user would be left wondering why a game
            // that Decanter said was patched still ran badly.
            let key = #"HKCU\Software\Wine\AppDefaults\"# + game.exe + #"\DllOverrides"#
            var overridesOK = true
            for dll in ["d3d11", "dxgi", "d3d10core"] {
                let args = ["reg", "add", key, "/v", dll, "/t", "REG_SZ", "/d", "native,builtin", "/f"]
                let result = try? await Shell.run(installation.loader, arguments: args, environment: env)
                if result?.succeeded != true { overridesOK = false }
            }
            guard overridesOK else {
                console?.append("Copied the graphics DLLs for \(game.folder.lastPathComponent), "
                                + "but could not set the Wine override — the game will still use "
                                + "the slow renderer. Try again once nothing is running.")
                continue
            }
            console?.append("Graphics driver installed for \(game.folder.lastPathComponent) (\(game.exe)).")
            done += 1
        }
        return done
    }

    func deleteBottle(_ bottle: Bottle, removeFiles: Bool) {
        setDismissed(true, gameOf: bottle)      // deleted on purpose: auto-adding must not undo it
        bottles.removeAll { $0.id == bottle.id }
        if selectedBottleID == bottle.id { selectedBottleID = bottles.first?.id }
        saveBottles()
        guard removeFiles else { return }

        // Only ever delete a prefix Decanter itself created, and only when no remaining bottle
        // still points at it. Both guards matter:
        //  * Imported CrossOver bottles live OUTSIDE Decanter (~/Library/Application Support/
        //    CrossOver/Bottles). Deleting there would destroy the user's CrossOver install.
        //  * `importCrossOverBottles` registers SEVERAL bottles against the SAME prefix (a base
        //    one plus one per installed game), so removing a single game bottle must not take the
        //    shared prefix — and its siblings — with it.
        let ourRoot = Paths.bottlesRoot.standardizedFileURL.path
        let target = bottle.url.standardizedFileURL.path
        let isOurs = target.hasPrefix(ourRoot + "/")
        // F18 (bug-sweep): this used to compare `.standardizedFileURL ==`, which is case-SENSITIVE
        // — APFS is case-insensitive by default, so two bottles whose stored `url` differed only in
        // case (e.g. an imported CrossOver bottle) would both point at the SAME real directory while
        // comparing as different, and this guard would delete a prefix a sibling bottle still used.
        // `PrefixSharing` exists precisely to be the one place that answers "which bottles share
        // this prefix" — this was a second, less correct opinion. `bottle` was already removed from
        // `bottles` above, so `group` (not `others`) is right here: anything it finds IS a different
        // bottle on the same prefix.
        let stillReferenced = !PrefixSharing.group(of: bottle, in: bottles).isEmpty
        guard isOurs, !stillReferenced else { return }
        try? FileManager.default.removeItem(at: bottle.url)
    }

    /// "Delete Bottle (keep files)", with Edit ▸ Undo. It only drops the list entry — the prefix
    /// stays on disk — so it can be reversed exactly, and the HIG prefers undo to a confirmation.
    /// Delete-WITH-files stays behind its confirmation instead: that one erases saves for good.
    func removeBottleKeepingFiles(_ bottle: Bottle, undoManager: UndoManager?) {
        guard let index = bottles.firstIndex(where: { $0.id == bottle.id }) else { return }
        deleteBottle(bottle, removeFiles: false)
        undoManager?.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated { model.restoreBottle(bottle, at: index, undoManager: undoManager) }
        }
        undoManager?.setActionName("Delete “\(bottle.name)”")
    }

    /// The undo of `removeBottleKeepingFiles`. Registers the redo, so ⇧⌘Z deletes it again.
    func restoreBottle(_ bottle: Bottle, at index: Int, undoManager: UndoManager?) {
        bottles = BottleList.restoring(bottle, at: index, in: bottles)
        setDismissed(false, gameOf: bottle)
        selectedBottleID = bottle.id        // programmatic, so it never warm-starts Steam
        saveBottles()
        undoManager?.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated { model.removeBottleKeepingFiles(bottle, undoManager: undoManager) }
        }
        undoManager?.setActionName("Delete “\(bottle.name)”")
    }

    func update(_ bottle: Bottle) {
        guard let index = bottles.firstIndex(where: { $0.id == bottle.id }) else { return }
        bottles[index] = bottle
        saveBottles()
    }

    private func markInitialized(_ id: Bottle.ID) {
        guard let index = bottles.firstIndex(where: { $0.id == id }) else { return }
        bottles[index].isInitialized = true
        saveBottles()
    }

    /// Turn a user-supplied bottle name into something safe to use as a folder name.
    ///
    /// Replaces anything outside `[A-Za-z0-9-_ ]`, which also neutralises path traversal:
    /// `../../etc/passwd` becomes `------etc-passwd`, and `.`/`..` become `-`/`--`.
    ///
    /// TRUNCATED to 120 characters. macOS caps a filename at 255 bytes, and without a limit a long
    /// name produced a folder name the filesystem refused outright — `mkdir` failed with "File name
    /// too long", wineboot then failed, and the user was left with a bottle that could never work.
    /// 120 leaves room for the " 2", " 3" suffixes `uniqueBottleFolder` appends, and for multi-byte
    /// characters that occupy more than one byte each.
    private func diskSafe(_ name: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_ "))
        let mapped = String(name.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
        return String(mapped.prefix(120))
    }

    // MARK: CrossOver import

    struct DetectedSteamGame { let appid: String; let name: String }

    /// Adopt existing CrossOver bottles (and their installed Steam games) as Decanter
    /// bottles. Non-destructive: it only *registers* the prefixes — it never re-runs
    /// wineboot or touches the CrossOver prefix, so nothing already installed breaks.
    @discardableResult
    func importCrossOverBottles() -> Int {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let coBinCandidates = [
            home.appendingPathComponent("Applications/CrossOver.app/Contents/SharedSupport/CrossOver/bin"),
            URL(fileURLWithPath: "/Applications/CrossOver.app/Contents/SharedSupport/CrossOver/bin"),
        ]
        let coBin = coBinCandidates.first {
            FileManager.default.isExecutableFile(atPath: $0.appendingPathComponent("wine").path)
        }

        let bottlesDir = home.appendingPathComponent("Library/Application Support/CrossOver/Bottles")
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: bottlesDir, includingPropertiesForKeys: nil) else { return 0 }

        var added = 0
        var firstNew: Bottle.ID?

        for prefix in entries {
            // Only real Wine prefixes.
            guard FileManager.default.fileExists(atPath: prefix.appendingPathComponent("drive_c").path),
                  FileManager.default.fileExists(atPath: prefix.appendingPathComponent("system.reg").path)
            else { continue }

            // The prefix itself → a "Steam"/base bottle.
            if let id = addImportedBottle(name: prefix.lastPathComponent, prefix: prefix, wineBin: coBin) {
                added += 1; firstNew = firstNew ?? id
            }
            // Each installed Steam game → its own bottle that boots straight into the game.
            // `-silent` belongs ONLY here: Steam is just a DRM host for a game bottle, so its
            // window is unwanted. Never put -silent on a launcher bottle — Steam then starts
            // with no window and the user has to click Launch twice to see it.
            for game in installedSteamGames(in: prefix) {
                let args = "-silent -no-cef-sandbox -skipinitialbootstrap -applaunch \(game.appid)"
                if let id = addImportedBottle(name: game.name, prefix: prefix, wineBin: coBin, steamArgs: args) {
                    added += 1; firstNew = firstNew ?? id
                }
            }
        }

        if added > 0 {
            saveBottles()
            rescanInstallations()
            if let firstNew { selectedBottleID = firstNew }
        }
        return added
    }

    /// Register one existing prefix as a bottle. Returns its id if newly added, else nil.
    @discardableResult
    private func addImportedBottle(name: String, prefix: URL, wineBin: URL?, steamArgs: String? = nil) -> Bottle.ID? {
        // Idempotent: same name + same prefix means we already imported it.
        //
        // F18 (bug-sweep): raw `URL ==`, not even standardized, is case-sensitive — the same
        // comparator gap as the delete guard above, lower stakes here (a spurious duplicate bottle
        // registered, not data loss) but the same missing PrefixSharing comparator.
        if bottles.contains(where: { $0.name == name && PrefixSharing.key(for: $0.url) == PrefixSharing.key(for: prefix) }) {
            return nil
        }
        var bottle = Bottle(name: name, url: prefix)
        bottle.wineBinDirectory = wineBin
        bottle.isInitialized = true                 // already set up by CrossOver
        bottle.settings.graphics = .d3dmetal        // CrossOver runs these with D3DMetal
        bottle.settings.syncMode = .msync
        if let steamArgs { bottle.settings.steamArguments = steamArgs }
        bottles.append(bottle)
        return bottle.id
    }

    /// Parse `steamapps/appmanifest_*.acf` to list installed games (skips redistributables).
    private func installedSteamGames(in prefix: URL) -> [DetectedSteamGame] {
        let files = SteamLibraries.steamappsFolders(prefix: prefix).flatMap {
            (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? []
        }

        var games: [DetectedSteamGame] = []
        for file in files where file.lastPathComponent.hasPrefix("appmanifest_") && file.pathExtension == "acf" {
            guard let text = try? String(contentsOf: file, encoding: .utf8),
                  let appid = acfValue("appid", in: text),
                  let name = acfValue("name", in: text) else { continue }
            if name.range(of: "Redistributable", options: .caseInsensitive) != nil { continue }
            games.append(DetectedSteamGame(appid: appid, name: name))
        }
        return games
    }

    private func acfValue(_ key: String, in text: String) -> String? {
        let pattern = "\"\(key)\"\\s*\"([^\"]*)\""
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges >= 2,
              let r = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }

    // MARK: Actions

    /// Write the bottle's settings into its prefix registry.
    func applySettings(_ bottle: Bottle) {
        let console = openConsole(title: "Applying settings — \(bottle.name)")
        Task { await applyRegistry(bottleID: bottle.id, console: console, finish: true) }
    }

    private func applyRegistry(bottleID: Bottle.ID, console: TaskConsole, finish: Bool) async {
        guard let bottle = bottles.first(where: { $0.id == bottleID }),
              let installation = installation(for: bottle) else {
            console.append("No Wine installation available.")
            console.finish()
            return
        }
        let env = Wine.environment(for: bottle, using: installation)
        for (exe, args) in Wine.registrySteps(for: bottle, using: installation) {
            console.append("$ wine \(args.joined(separator: " "))")
            do {
                let result = try await Shell.run(exe, arguments: args, environment: env)
                if !result.stdout.isEmpty { console.append(result.stdout) }
                if !result.succeeded { console.append(result.stderr) }
            } catch {
                console.append("error: \(error.localizedDescription)")
            }
        }
        await applySoftware2D(bottle, installation: installation, env: env, console: console)
        if finish { console.finish() }
    }

    /// Write (or clear) the per-executable "no 3D" override that forces an old 2D game to use its
    /// software renderer. See `BottleSettings.software2D` for why this is a speed-up.
    ///
    /// Per-EXECUTABLE deliberately: `HKCU\Software\Wine\AppDefaults\<exe>\Direct3D`. A
    /// prefix-wide `renderer=no3d` would hit every game sharing the prefix — Sekiro and JJBA share
    /// this one — and strip 3D from titles that need it.
    private func applySoftware2D(_ bottle: Bottle, installation: WineInstallation,
                                 env: [String: String], console: TaskConsole) async {
        // NOT gated on resolving a game: a plain Steam bottle plays everything and resolves
        // nothing, yet it is exactly where an old 2D title gets launched from. The PopCap sweep
        // below still finds the unpacked binary, so the setting works there too.
        let exe = resolvedGame(for: bottle)?.executable.lastPathComponent
        // The resolved exe is often a DRM WRAPPER that unpacks and runs the real binary somewhere
        // else — Peggle's `Peggle.exe` extracts `C:\ProgramData\PopCap Games\Peggle\popcapgame1.exe`
        // and it is the UNPACKED process that renders. An override on the wrapper alone does
        // nothing at all. Cover both. (Same trap as aiming DLL overrides at `Peggle.exe`.)
        var targets: Set<String> = exe.map { [$0] } ?? []

        // ⚠️ ONLY widen the target list when TURNING THIS ON. Bottles share prefixes here — Steam,
        // Sekiro and JJBA all live in `Steam-Wine11` — so if a bottle with the setting OFF also
        // swept for extra executables, it would DELETE the override a different bottle just wrote
        // for the same prefix. That happened: `popcapgame1.exe` was cleared moments after being
        // set, by a bottle that has nothing to do with Peggle. Turning it off touches only the
        // executable this bottle itself resolves to.
        guard bottle.settings.software2D else {
            // Don't clear an override a SIBLING bottle still wants ON for this same executable.
            //
            // Two bottles can independently resolve to one exe — the New Bottle picker explicitly
            // allows a second "Peggle Deluxe" bottle, flagging it "Added" rather than refusing it —
            // and this bottle turning off must not silently undo what the other one asked for.
            // Bug-sweep F8: proven with `PrefixSharingTests.testSoftware2DIsWantedIfAnyBottle…`.
            let group = bottlesSharingPrefix(with: bottle)
            for target in targets.sorted() {
                if PrefixSharing.software2DWanted(forExe: target, in: group,
                                                  resolve: { self.resolvedGame(for: $0)?.executable.lastPathComponent }) {
                    console.append("Software 2D left ON for \(target) — another bottle sharing "
                                   + "this prefix still wants it.")
                    continue
                }
                let key = #"HKCU\Software\Wine\AppDefaults\"# + target + #"\Direct3D"#
                console.append("Software 2D off for \(target)")
                _ = try? await Shell.run(installation.loader,
                                         arguments: ["reg", "delete", key, "/v", "renderer", "/f"],
                                         environment: env)
            }

            // Deferred item, released 2026-08-23: the ON path adds `popcapgame1.exe` by name (the
            // DRM-wrapper case — the unpacked process is the one that actually renders), but this
            // OFF path never did, so turning software rendering off for a Peggle bottle left the
            // unwrapped process's override in place. Widening this symmetrically.
            //
            // Can't reuse `software2DWanted` for this one the way the loop above does: that check
            // works by asking whether a sibling's own RESOLVED exe (e.g. "Peggle.exe") wants the
            // setting, but no bottle ever resolves to "popcapgame1.exe" itself — it only appears
            // via the ProgramData scan the ON path does, which the resolve closure can't answer
            // for. So this check is coarser and deliberately conservative: if ANY other bottle
            // sharing this prefix has software2D on at all, leave popcapgame1.exe untouched rather
            // than risk clearing an override some other PopCap bottle in the same prefix depends
            // on. Same "over-cautious is the safe direction" rule as `quitSteamBlockReason`.
            if PrefixSharing.others(of: bottle, in: bottles).contains(where: { $0.settings.software2D }) {
                console.append("popcapgame1.exe left untouched — another bottle sharing this "
                               + "prefix has software rendering on and may depend on it.")
            } else {
                let key = #"HKCU\Software\Wine\AppDefaults\popcapgame1.exe\Direct3D"#
                console.append("Software 2D off for popcapgame1.exe")
                _ = try? await Shell.run(installation.loader,
                                         arguments: ["reg", "delete", key, "/v", "renderer", "/f"],
                                         environment: env)
            }
            return
        }

        // PopCap/SexyAppFramework Steam releases all unpack to this one name, and the wrapper
        // DELETES it on exit — so a filesystem sweep only finds it while the game is running,
        // which is never when settings are applied. Include it by name: an override on an
        // executable that does not exist costs nothing, and this is the binary that renders.
        targets.insert("popcapgame1.exe")
        let popcap = bottle.driveC.appendingPathComponent("ProgramData/PopCap Games", isDirectory: true)
        let fm = FileManager.default
        for dir in (try? fm.contentsOfDirectory(at: popcap, includingPropertiesForKeys: nil)) ?? [] {
            for file in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            where file.pathExtension.lowercased() == "exe" {
                targets.insert(file.lastPathComponent)
            }
        }

        if targets.isEmpty {
            if bottle.settings.software2D { console.append("Software 2D: no target executable found.") }
            return
        }
        for target in targets.sorted() {
            let key = #"HKCU\Software\Wine\AppDefaults\"# + target + #"\Direct3D"#
            let args = ["reg", "add", key, "/v", "renderer", "/t", "REG_SZ", "/d", "no3d", "/f"]
            console.append("Software 2D ON for \(target)")
            _ = try? await Shell.run(installation.loader, arguments: args, environment: env)
        }
    }

    /// Launch one of Wine's built-in tools (winecfg, regedit, …).
    func runTool(_ tool: Wine.Tool, in bottle: Bottle) {
        launch(title: "\(tool.title) — \(bottle.name)", bottle: bottle, arguments: tool.arguments)
    }

    /// Run an arbitrary Windows executable inside a bottle.
    func runExecutable(_ exe: URL, in bottle: Bottle, extraArguments: [String] = []) {
        launch(title: "\(exe.lastPathComponent) — \(bottle.name)", bottle: bottle,
               arguments: [exe.path] + extraArguments)
    }

    /// Reveal the bottle's C: drive in Finder.
    func openCDrive(_ bottle: Bottle) {
        NSWorkspace.shared.open(bottle.driveC)
    }

    /// Download + install Decanter's own Wine engine, streaming progress into a console.
    /// Used by `runGuidedSetup` and by `--install-engine`.
    ///
    /// Returns whether it actually succeeded — F15 (bug-sweep). This always knew the answer
    /// (`installer.phase` below), it just never told its caller; `--install-engine` had no way to
    /// report failure other than the console, which nobody headless is watching.
    @discardableResult
    func installEngine() async -> Bool {
        let console = openConsole(title: "Installing the Windows engine")
        console.append("Downloading the Windows engine (~317 MB)…")
        console.append("Then upgrading it to the msync build (faster; removes frame spikes)…")
        let installer = WineInstaller()
        var lastReported = -1
        let ticker = Task { @MainActor in
            while !Task.isCancelled {
                if case .downloading(let p) = installer.phase {
                    let pct = Int(p * 100)
                    if pct >= lastReported + 10 { lastReported = pct; console.append("… \(pct)%") }
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        await installer.install()
        ticker.cancel()
        switch installer.phase {
        case .done(let version):
            console.append("Installed: \(version)")
            console.append("Location: \(Paths.wineEngineBin.path)")
            rescanInstallations()
            console.finish(0)
            return true
        case .failed(let message):
            console.append("Failed: \(message)")
            console.finish(1)
            return false
        default:
            console.finish()
            return false
        }
    }

    /// Kick off the Rosetta 2 installer (prompts for admin rights on its own).
    func installRosetta() {
        let console = openConsole(title: "Installing Rosetta 2")
        console.append("$ \(SystemChecks.rosettaInstallCommand)")
        console.handle = try? Shell.stream(
            URL(fileURLWithPath: "/usr/sbin/softwareupdate"),
            arguments: ["--install-rosetta", "--agree-to-license"],
            environment: ProcessInfo.processInfo.environment,
            onOutput: { console.append($0) },
            onExit: { [weak self] code in
                self?.isRosettaInstalled = SystemChecks.isRosettaInstalled
                console.finish(code)
            }
        )
    }

    /// Download (if needed) and silently install Steam into the bottle, showing a console.
    func installSteam(in bottle: Bottle) {
        let console = openConsole(title: "Installing Steam — \(bottle.name)")
        Task { await performSteamInstall(in: bottle, console: console) }
    }

    /// Core Steam install. Pass a console to show a log (manual "Install Steam"), or nil to run
    /// quietly (setup wizard). Returns whether Steam ended up installed.
    @discardableResult
    func performSteamInstall(in bottle: Bottle, console: TaskConsole?) async -> Bool {
        guard let installation = installation(for: bottle) else {
            console?.append("No Wine build available."); console?.finish(); return false
        }
        do {
            console?.append("Downloading Steam…")
            let installer = try await Steam.downloadInstaller { _ in }
            console?.append("Installing Steam into the bottle…")
            let env = Wine.environment(for: bottle, using: installation)
            // Explicit longer timeout: a real installer run, not a quick reg query. See Shell.run's
            // F16 doc comment.
            let result = try await Shell.run(installation.loader,
                                             arguments: Steam.installArguments(installerPath: installer),
                                             environment: env, timeout: 180)
            if let console, !result.stderr.isEmpty { console.append(result.stderr) }
            let installed = bottle.isSteamInstalled
            console?.append(installed ? "Steam installed." : "Installer finished.")
            console?.finish(result.exitCode)
            objectWillChange.send()   // isSteamInstalled is filesystem-derived; refresh the UI
            return installed
        } catch {
            console?.append("error: \(error.localizedDescription)"); console?.finish(); return false
        }
    }

    /// Install Rosetta 2 and wait for it to actually finish. Returns whether it's present after.
    /// On macOS 26 `softwareupdate --install-rosetta --agree-to-license` runs without admin
    /// (verified); a future OS that needs elevation will simply return false and the wizard shows
    /// clear guidance rather than silently continuing into a broken state.
    func ensureRosetta() async -> Bool {
        if SystemChecks.isRosettaInstalled { isRosettaInstalled = true; return true }
        // F22 (bug-sweep): missing explicit timeout, so this inherited F16's 30s default — a
        // several-hundred-MB download-plus-install that does not finish in 30s. On a machine that
        // ALREADY has Rosetta (every dev machine this was built on) the guard above short-circuits
        // and this call never even runs, which is exactly why it shipped unnoticed: it only fires
        // on a clean Mac, on someone's actual first run.
        _ = try? await Shell.run(URL(fileURLWithPath: "/usr/sbin/softwareupdate"),
                                 arguments: ["--install-rosetta", "--agree-to-license"], timeout: 600)
        isRosettaInstalled = SystemChecks.isRosettaInstalled
        return isRosettaInstalled
    }

    // MARK: Warm-start — bring Steam up while the user is still choosing a game

    /// Prefix keys (via `PrefixSharing.key`) with a warm-start currently in flight. Published so
    /// the UI can show "Preparing Steam…" — never used to gate Play, which must stay pressable and
    /// simply join the in-flight warm-up (see `launchSteam`) rather than wait on this.
    @Published var warmingPrefixKeys: Set<String> = []

    /// The actual in-flight task per prefix, so `launchSteam` can AWAIT it instead of racing it.
    /// Keyed separately from `warmingPrefixKeys` because the dictionary must survive exactly as
    /// long as the task itself; the published Set exists only for the UI to read.
    private var warmStartTasks: [String: Task<Void, Never>] = [:]

    /// Prefixes whose Steam THIS warm-start brought up, and which no game has claimed for reaping
    /// yet. Consumed (removed) the moment a real `launchSteam` call picks it up, so a warm start
    /// hands off reaping responsibility to the first real game session and no other bottle
    /// mistakenly inherits it later.
    private var warmStartedPrefixKeys: Set<String> = []

    /// The pending debounce timer between a selection change and actually committing to a Steam
    /// boot. Arrow-keying through the sidebar must not spawn a warm-start per row.
    private var pendingWarmStartTask: Task<Void, Never>?

    /// Call this from the sidebar's OWN selection binding — never assign `selectedBottleID`
    /// directly and expect this to fire. `selectedBottleID` is `@Published` and reassigned
    /// programmatically in several places (after a delete, after a create, after CrossOver import)
    /// that are not user intent; a plain `.onChange(of: selectedBottleID)` would warm-start Steam
    /// after every one of those, including right after the bottle it just warmed was deleted. This
    /// is the one place "the user actually chose this" is asserted.
    func userSelectedBottle(_ id: Bottle.ID?) {
        selectedBottleID = id
        pendingWarmStartTask?.cancel()
        guard let id, let bottle = bottles.first(where: { $0.id == id }),
              bottle.settings.steamArguments.contains("-applaunch"),
              // Its Steam would sign the usual one out. That has to wait for Play (`makeWayForSteam`).
              !bottle.settings.usesDirectX12Engine else { return }
        let prefixKey = PrefixSharing.key(for: bottle.url)
        pendingWarmStartTask = Task {
            // Debounce: give arrow-key browsing a moment to settle before committing to a boot
            // that can run 30+ seconds. Cancelled outright by the next call to this function, so
            // moving off this row before the debounce elapses starts nothing.
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            await warmStartSteam(for: bottle, prefixKey: prefixKey)
        }
    }

    /// Start Steam for `bottle`'s prefix in the background and wait for it to log on, so it's
    /// ready before the user presses Play. Never starts a SECOND client — the exact F27 regression
    /// ("missing its steam interface") came from a launch landing on top of one already in flight.
    private func warmStartSteam(for bottle: Bottle, prefixKey: String) async {
        guard warmStartTasks[prefixKey] == nil else { return }   // already warming this prefix
        let task = Task {
            // Selecting a bottle right after Quit Steam must not start Steam inside the quit — see
            // `quitSteam` for the four-minute launch that cost.
            await waitForSteamQuit(in: bottle)
            defer { warmStartTasks[prefixKey] = nil }
            guard await !isSteamRunning(), !Task.isCancelled else { return }   // already up — nothing to warm
            warmingPrefixKeys.insert(prefixKey)
            defer { warmingPrefixKeys.remove(prefixKey) }

            let flags = bottle.isSteamBootstrapped
                ? "-silent -no-cef-sandbox -skipinitialbootstrap"
                : "-no-cef-sandbox"
            let steamArgs = [bottle.steamExecutable.path] + Steam.launchArguments(from: flags)
            launchQuietly(bottle: bottle, arguments: steamArgs)
            if await waitForSteamLogon(in: bottle, timeout: 150) {
                // Only claim ownership if logon actually landed. A timed-out warm-start still left
                // a Steam process running, but we can't vouch for its state — better to let the
                // eventual `launchSteam` call re-derive `startedSteamForGame` fresh than to claim
                // reaping responsibility for something that never proved it came up correctly.
                warmStartedPrefixKeys.insert(prefixKey)
            }
        }
        warmStartTasks[prefixKey] = task
        await task.value
    }

    // MARK: DirectX 12 engine

    /// Bottles whose Steam, running or being started, has to close before `bottle`'s can start.
    private func steamsInTheWay(of bottle: Bottle) async -> [Bottle] {
        guard bottles.contains(where: \.settings.usesDirectX12Engine) else { return [] }
        let warming = bottles.filter { warmStartTasks[PrefixSharing.key(for: $0.url)] != nil }
        return Self.steamsInTheWay(of: bottle,
                                   steamPrefixes: await runningSteamPrefixes() + warming.map(\.url.path),
                                   in: bottles)
    }

    /// Steam allows one sign-in per account at a time, and a DirectX 12 bottle has a Steam of its
    /// own, so starting either signs the other out. Two bottles of Decanter's usual kind are left
    /// to the launch code, as before.
    nonisolated static func steamsInTheWay(of bottle: Bottle, steamPrefixes: [String],
                                           in bottles: [Bottle]) -> [Bottle] {
        bottlesToQuit(steamPrefixes: steamPrefixes, in: bottles, excluding: bottle)
            .filter { bottle.settings.usesDirectX12Engine || $0.settings.usesDirectX12Engine }
    }

    /// Everything a launch needs when the DirectX 12 engine is involved on either side. Returns why
    /// the launch can't go ahead, or nil when it can, which is at once if no bottle uses that engine.
    private func prepareDirectX12Launch(of bottle: Bottle) async -> String? {
        if bottle.settings.usesDirectX12Engine, installation(for: bottle) == nil {
            return "The DirectX 12 engine isn't installed. It belongs in "
                + "\(Paths.directX12EngineRoot.path)."
        }
        if let reason = await makeWayForSteam(of: bottle) { return reason }
        if bottle.settings.usesDirectX12Engine { await repairRockstarLauncher(in: bottle) }
        return nil
    }

    /// Quit the Steam that would be signed out, unless a game is open in it.
    private func makeWayForSteam(of bottle: Bottle) async -> String? {
        for other in await steamsInTheWay(of: bottle) {
            let separate = bottle.settings.usesDirectX12Engine ? bottle.name : other.name
            if await isAnyGameRunning() {
                return "A game or installer is still open, and Steam is running in \(other.name). Close the "
                    + "game first, then press Play again. \(separate) has a Steam of its own, and only one "
                    + "can be signed in at a time."
            }
            let key = PrefixSharing.key(for: other.url)
            await waitForCloudSaves(prefixKey: key)
            pendingWarmStartTask?.cancel()
            warmStartTasks[key]?.cancel()
            warmStartedPrefixKeys.remove(key)
            TaskConsole(title: "Steam").append(
                "Quitting Steam in \(other.name): \(separate) has a Steam of its own, and only one can be "
                + "signed in at a time.")
            guard await quitSteam(in: other) else {
                return lastQuitSteamFailure ?? "Steam in \(other.name) didn't quit."
            }
        }
        return nil
    }

    /// A game that has just closed may still be uploading its saves, which `reapSteamAfterGame` is
    /// waiting for. Quitting Steam now would lose them. Capped, because it also waits for games that
    /// never opened.
    private func waitForCloudSaves(prefixKey: String) async {
        for _ in 0..<12 {
            let isReaping = bottles.contains {
                reapingBottleIDs.contains($0.id) && PrefixSharing.key(for: $0.url) == prefixKey
            }
            guard isReaping else { return }
            try? await Task.sleep(nanoseconds: 5_000_000_000)
        }
    }

    private func repairRockstarLauncher(in bottle: Bottle) async {
        let library = RockstarLauncher.browserLibrary(inDriveC: bottle.driveC)
        do {
            let repaired = try await Task.detached { try RockstarLauncher.repairBrowser(at: library) }.value
            if repaired { TaskConsole(title: "Rockstar").append("Repaired Rockstar's launcher after an update.") }
        } catch {
            TaskConsole(title: "Rockstar").append(
                "Rockstar's launcher may not open: \(error.localizedDescription)")
        }
    }

    /// Launch the Steam client already installed in the bottle.
    func launchSteam(in bottle: Bottle) {
        // A bottle with `-applaunch` launches a *game*: if Steam is already up, running
        // `steam.exe -applaunch <id>` just tells the running client to start the game, which is
        // exactly right — so we must NOT skip it. Only a plain Steam launcher should short-circuit.
        let isGameLauncher = bottle.settings.steamArguments.contains("-applaunch")
        Task {
            // GUARD FIRST — nothing may `await` before the check-and-claim below.
            //
            // `ensureSoftware2D` used to run here, and it spawns a Wine subprocess against the
            // prefix: an await of roughly a second sitting between the click and the guard. Two
            // clicks inside that window both saw an empty `launchingBottleIDs` and both launched.
            // The check and the `insert` that claims it must be reached with no suspension point
            // between them, which on @MainActor makes them atomic with respect to other clicks.
            if launchingBottleIDs.contains(bottle.id) {
                activateRunningGame()
                return
            }
            // For a plain Steam launcher, a second click while Steam runs should just focus it —
            // this is what fixes "every click reopens Steam".
            if !isGameLauncher, await isSteamRunning(), await steamsInTheWay(of: bottle).isEmpty {
                // Steam's PROCESS existing is not the same as Steam being usable. After a crash or
                // a hard kill, steam.exe can linger for hours with no window — and focusing
                // nothing made Decanter look broken ("Steam won't launch") while it was in fact
                // behaving as designed. If there is nothing to focus, treat the prefix as wedged,
                // shut it down cleanly and fall through to a fresh launch.
                if activateRunningGame() { return }
                await shutdownPrefix(for: bottle)
            }
            launchingBottleIDs.insert(bottle.id)

            // Safe here: the launch is claimed, so a second click short-circuits above.
            if let reason = await holdingLaunch(of: bottle, { await prepareDirectX12Launch(of: bottle) }) {
                launchingBottleIDs.remove(bottle.id)
                lastLaunchFailure = FailureCode.launch.tag(reason)
                return
            }
            // Nothing may touch the prefix while a Quit Steam is still tearing it down.
            await waitForSteamQuit(in: bottle)
            await ensureVideoSupport()
            await ensureSoftware2D(for: bottle)
            await ensureBorderlessFullscreen(for: bottle)
            await ensureNativeWindow(for: bottle)
            await launchGPUKeepAliveIfNeeded(for: bottle)

            // Make sure anything newly installed has the patched graphics driver BEFORE it runs.
            // Doing it here rather than only in the wizard is what removes the last manual step: a
            // fresh Steam library has no games at setup time, so a game installed later would
            // otherwise fall back to the slow WineD3D renderer until someone pressed a button. The
            // call returns immediately for games already carrying these DLLs.
            await installGraphicsDriver(in: bottle)

            // DIRECT-EXE bottles: run the game binary itself rather than `steam.exe -applaunch`.
            // Needed for titles whose Steam entry point is an anti-cheat shim (EAC does not work
            // under Wine on macOS), and for every "Real game window" bottle (see
            // `directLaunchTarget`). Steam must still be up first for steam_api64 to connect.
            if bottle.settings.nativeWindow, let reason = nativeWindowUnavailableReason(for: bottle) {
                TaskConsole(title: "Window").append(reason)
            }
            let direct = directLaunchTarget(for: bottle)
            if !direct.isEmpty {
                // JOIN AN IN-FLIGHT WARM-START FIRST — it owns Steam's launch AND its logon wait.
                //
                // FOUND live 2026-10-21 ("decanter isn't working"): selecting a bottle warm-starts
                // Steam; Play pressed seconds later found that Steam "running" (the process
                // existed) but not yet logged on, so this branch skipped the logon wait and
                // launched the game straight into it. Three Peggle clicks landed inside a 69-second
                // cold login, and every one died to its DRM. The -applaunch path below has joined
                // the warm-start since F27; this branch never did. Also covers the worse case: a
                // warm-start that hasn't spawned Steam YET would otherwise see "not running" and
                // start a SECOND client on top of it — the F27 collision itself.
                let prefixKey = PrefixSharing.key(for: bottle.url)
                if let warmTask = warmStartTasks[prefixKey] {
                    await holdingLaunch(of: bottle) { await warmTask.value }
                }
                // Did WE start Steam for this session? Only then may we shut it down afterwards —
                // a Steam the user already had open is theirs, not ours to close. A warm-start that
                // logged this prefix on counts as ours (same rule as the -applaunch path).
                var weStartedSteam = warmStartedPrefixKeys.remove(prefixKey) != nil
                if await !isSteamRunning() {
                    weStartedSteam = true
                    // Same bootstrap rule as the plain-Steam path below: skipping the initial
                    // bootstrap on a Steam that has never downloaded its client leaves it unable
                    // to start at all. `-silent` is also dropped in that case — the first-run
                    // download takes minutes and a hidden window looks like nothing happening.
                    let flags = bottle.isSteamBootstrapped
                        ? "-silent -no-cef-sandbox -skipinitialbootstrap"
                        : "-no-cef-sandbox"
                    let steamArgs = [bottle.steamExecutable.path] + Steam.launchArguments(from: flags)
                    launchQuietly(bottle: bottle, arguments: steamArgs)
                    // WAIT FOR THE ACTUAL LOGON, don't guess at a duration.
                    //
                    // This used to sleep a flat 25 s. A cold Steam login regularly takes longer,
                    // and when it does the game starts before steam_api64 can talk to the client
                    // and simply dies — presenting as "the game won't launch" with nothing in any
                    // log. The bundled Sekiro launcher already polls connection_log.txt for this
                    // reason; this brings the app in line with it.
                    await holdingLaunch(of: bottle) { await waitForSteamLogon(in: bottle, timeout: 150) }
                } else if await !isSteamLoggedOn(in: bottle) {
                    // Running but still signing in, and not a warm-start we could join — started
                    // by hand, or a warm-start that timed out. `waitForSteamLogon` can't be used
                    // here: it waits for a NEW logon line, and one that already landed would make
                    // it sit out its whole timeout.
                    TaskConsole(title: "Steam").append(
                        "Waiting for Steam to finish signing in before starting the game…")
                    await holdingLaunch(of: bottle) { await waitUntilSteamLoggedOn(in: bottle, timeout: 150) }
                }
                // ⚠️ ALSO FOUND live during the same Phase 3 pass, from an actual JJBA launch: with
                // no `currentDirectory` set, the child process inherits DECANTER'S OWN working
                // directory, not the game's. Reproduced concretely — ASBR.exe wrote its keybinding
                // `config.ini` into this repo's checkout, because that happened to be this
                // session's cwd when Decanter itself was launched from Terminal. A user who instead
                // opens Decanter normally (Finder/Dock/Spotlight) gets whatever cwd macOS hands a
                // GUI-launched app, not the game's folder either — so the failure mode for a real
                // user is a config/save write landing somewhere wrong or failing outright, not a
                // stray file in a repo. `resolveStoredExecutable` already computes the right real
                // folder for `resolvedGame(for:)` above; this just wires the same folder through to
                // the actual launch, which never used it.
                let gameFolder = Self.resolveStoredExecutable(direct, driveC: bottle.driveC)?
                    .deletingLastPathComponent()
                var directExtraEnv = steamAppEnvironment(for: bottle)
                for (k, v) in shaderCacheOverride(for: bottle) { directExtraEnv[k] = v }
                if nativeWindowApplies(to: bottle) {
                    await launchNativeWindowGame(bottle: bottle, arguments: [direct],
                                                 extraEnvironment: directExtraEnv,
                                                 currentDirectory: gameFolder)
                } else {
                    launchQuietly(bottle: bottle, arguments: [direct],
                                  extraEnvironment: directExtraEnv,
                                  currentDirectory: gameFolder)
                }
                suppressWineSystray(bottle: bottle, isGameLauncher: true)
                reapSteamAfterGame(in: bottle, weStartedSteam: weStartedSteam)
                // ⚠️ FOUND live during the pre-release debug plan's Phase 3 (2026-08-29):
                // `URL(fileURLWithPath: direct).lastPathComponent` only recognizes `/` as a path
                // separator — `direct` is a WINDOWS path (`C:\...\ASBR.exe`), so on a Mac with no
                // `/` in it anywhere, `lastPathComponent` returned the ENTIRE path unchanged. That
                // got compared against `isProcessRunning`'s bare `ps` process name and could never
                // match, so this branch reported `lastLaunchFailure` for EVERY direct-exe launch,
                // permanently — deterministic, not a timing race. Reproduced live: launched JJBA,
                // confirmed `ASBR.exe` genuinely running via `ps`, and Decanter reported "didn't
                // start" anyway. Same class of gap as `isAnyGameRunning`'s documented `comm`-
                // splitting gotcha (CLAUDE.md) — just never applied to this call site. Fixed with
                // the same split-on-both-separators helper `isProcessRunning` already uses below.
                let exeName = windowsPathLastComponent(direct)
                clearLaunchGuard(for: bottle) { await self.isProcessRunning(named: exeName) }
                return
            }

            // DROP -skipinitialbootstrap UNTIL STEAM HAS ACTUALLY BOOTSTRAPPED.
            //
            // That flag exists to stop Steam re-exec'ing itself and leaving two Dock tiles, and it
            // is harmless on an installation whose client files are already present. On a FRESH
            // install it is fatal: the "initial bootstrap" it skips is the first-launch download
            // that fetches steamui.dll, so Steam starts, cannot find its own UI, and dies with
            // "Failed to load steamui.dll" — indistinguishable from the too-old-engine failure and
            // reported by the first person to install this from scratch (2026-07-31).
            //
            // The original note recorded it as "verified: still logs in, still self-updates" — but
            // that verification only ever ran against an already-bootstrapped Steam, which is the
            // one state where the flag cannot hurt.
            var steamArgs = Steam.launchArguments(from: bottle.settings.steamArguments)
            if !bottle.isSteamBootstrapped {
                steamArgs.removeAll { $0 == "-skipinitialbootstrap" }
            }
            let args = [bottle.steamExecutable.path] + steamArgs

            // Join, don't race, a warm-start for this same prefix (see `userSelectedBottle`).
            // Without this, `startedSteamForGame` below could sample Steam mid-launch — the
            // process may not exist yet, briefly, right as the warm-start's own `launchQuietly`
            // call is executing — and Play would start a SECOND Steam client on top of it. That
            // collision is exactly the F27 regression ("missing its steam interface").
            //
            // The `-applaunch` below is sent only AFTER the warm-start finishes, so until then the
            // launch exists only in this process — `holdingLaunch` is what tells the user to keep
            // Decanter open (2026-10-21: quit 22 s before Steam signed in, Peggle never started).
            let prefixKey = PrefixSharing.key(for: bottle.url)
            if let warmTask = warmStartTasks[prefixKey] {
                await holdingLaunch(of: bottle) { await warmTask.value }
            }
            // Did WE bring Steam up? Only then may we shut it down when the game exits — a Steam
            // the user already had open is theirs. Checked BEFORE launching, or the answer is
            // always "yes" a moment later.
            //
            // A warm-start that successfully logged this prefix on counts as "we brought it up"
            // too, even though a different code path did it — Decanter still owns the lifecycle,
            // and reaping must not silently stop happening just because Steam was already running
            // by the time Play was pressed. Consumed (removed), not just read: only the game
            // session that actually claims it inherits reaping, so a later Play on a sibling
            // bottle sharing this prefix doesn't ALSO try to reap the same Steam a second time.
            //
            // Kept SEPARATE from the cold-boot logon wait below on purpose: `steamWasAlreadyUp` is
            // what that wait must gate on. A warm-started Steam is already logged on by the time
            // Play is pressed, so `waitForSteamLogon` would find no NEW "Logged On," line to see —
            // it would wait out the full 150s timeout for an event that already happened, instead
            // of returning immediately. `startedSteamForGame` folds the warm-start flag in for
            // reaping; the wait condition below deliberately does not.
            var steamWasAlreadyUp = await isSteamRunning()
            // The game will get the RUNNING Steam's environment. Started before a setting changed
            // (the sidebar warm-starts it the moment the game is selected) or by another bottle,
            // that is not this game's settings — so restart it first (2026-11-16).
            steamSettingsNotes[bottle.id] = nil
            if steamWasAlreadyUp, isGameLauncher, await restartSteamIfItsSettingsDiffer(for: bottle) {
                steamWasAlreadyUp = await isSteamRunning()
            }
            let weWarmStartedThisPrefix = warmStartedPrefixKeys.remove(prefixKey) != nil
            let startedSteamForGame = !steamWasAlreadyUp || weWarmStartedThisPrefix
            // Quiet: no console sheet pops over Decanter (which made the first click look like a
            // no-op). Steam just opens on its own.
            //
            // The shader-cache override is safe to pass even for a bare plain-Steam launch with no
            // resolved game (`shaderCacheOverride` returns `[:]` in that case) — Steam's own CEF UI
            // never touches DXMT, so there is nothing to scope either way.
            launchQuietly(bottle: bottle, arguments: args, extraEnvironment: shaderCacheOverride(for: bottle))
            suppressWineSystray(bottle: bottle, isGameLauncher: isGameLauncher)
            // Reap after the game exits — this path (`steam.exe -applaunch <id>`) is how nearly
            // every game starts, and it had no cleanup at all: only the direct-exe branch above
            // called this, so Steam was left running after Peggle, Sekiro or Half Sword quit.
            if isGameLauncher {
                reapSteamAfterGame(in: bottle, weStartedSteam: startedSteamForGame)
            }

            // F27 (bug-sweep, reported directly by Jack: "I'll click play and it won't work and
            // then when the button turns blue again when I click it peggle loads").
            //
            // ⚠️ CORRECTED 2026-08-25, after a live regression Jack hit on the first version of
            // this fix. The original diagnosis here claimed the cold-boot `-applaunch` gets
            // DROPPED, and "fixed" it by re-issuing the same launch command after
            // `waitForSteamLogon` succeeded. Steam's own `console_log.txt` proves that diagnosis
            // wrong: the `-applaunch` is NOT dropped — Steam processes its own command line ~2s
            // after logon and drives the FULL `GameAction` sequence through `CreatingProcess` on
            // its own. The real bug was only ever `clearLaunchGuard` below, which checked
            // `isSteamRunning()` — true the instant the process exists, not once logged in — so
            // Play re-enabled after ~2s and told Jack the launch had finished when Steam was still
            // ~35s into a cold boot. Jack clicking again mid-boot is what looked like "the launch
            // needed two clicks"; the launch itself was already going to work on its own.
            //
            // The re-issue made this WORSE: a `launchQuietly` call while the first Steam client is
            // still initializing does not forward-and-exit against the running client the way a
            // click against an IDLE client does — the log shows a SECOND FULL Steam client
            // (`Client version` / `Loaded SDL` / `ComputeStartupMode`) starting during
            // `CreatingProcess`, colliding with the in-flight `GameAction`, and the sequence never
            // reaching `Completed`. Peggle opened "missing its steam interface." The 17
            // historical successful re-deliveries this section used to cite as evidence of safety
            // were ALL against an idle, already-started Steam — a fundamentally different
            // situation from landing mid-launch, and citing them as proof this was safe was wrong.
            //
            // Fix, corrected: WAIT for logon, and do nothing else. Steam takes it from there.
            //
            // Gated on `steamWasAlreadyUp`, NOT `startedSteamForGame` — see the comment where
            // `startedSteamForGame` is computed above. A warm-started prefix is already logged on
            // by now, so there is nothing new to wait for; only a genuinely fresh cold boot (Steam
            // not running at the moment this call checked, warm-start or no) needs this wait.
            if isGameLauncher, !steamWasAlreadyUp {
                _ = await waitForSteamLogon(in: bottle, timeout: 150)
            }

            // Hold the guard until Steam is confirmed up. If Steam was already running before this
            // call, `isSteamRunning()` is true on the very first check, so the guard clears almost
            // immediately — correct, since -applaunch on an already-running Steam is near-instant
            // and there's nothing more we can wait for (see clearLaunchGuard). On a cold boot, the
            // logon wait above already ran to completion first, so this only ever adds the usual
            // fast confirmation on top, not a second long wait.
            //
            // F11 (bug-sweep): the practical effect is that `lastLaunchFailure` structurally CANNOT
            // fire on this path when Steam is already running — which is the common case, since
            // this is "how nearly every game starts" per the comment above. A game that silently
            // fails to start (not installed, or the steam_api64 race the direct-exe branch's
            // comment above documents) reports nothing here.
            //
            // DO NOT fix this by polling for the launched game's own exe instead of Steam. The
            // resolved exe can be a DRM WRAPPER that unpacks a different process and exits — Peggle
            // launches as `Peggle.exe`, which unpacks `popcapgame1.exe` and quits (see "Peggle
            // SOLVED" in CLAUDE.md). Polling for `Peggle.exe` would report "didn't start" WHILE
            // PEGGLE IS RUNNING. A false failure on a working launch is worse than this silence.
            // There is no cheap, safe success signal for this path; documenting the gap is the fix.
            clearLaunchGuard(for: bottle) { await self.isSteamRunning() }
        }
    }

    /// True if a Steam *client* process is running in any bottle.
    ///
    /// Matched on each process's EXECUTABLE (`ps -o comm=`), never its arguments — see
    /// `Steam.isClient`. This was `pgrep -f /steam\.exe`, itself a fix: a bare `steam\.exe` also
    /// hit webhelpers (`-steampath=…\steam.exe`), orphans that outlive Steam for hours and made
    /// Launch silently do nothing (GAMING-STACK.md §10). But any argument match still counted a
    /// Wine launch of Steam that hung before it ever became Steam (`…/bin/wine …/Steam/steam.exe`)
    /// — found live 2026-10-21 (GAMING-STACK.md §7e).
    /// The environment of every running Steam client, whatever prefix it runs in (one per Steam).
    private func runningSteamEnvironments() async -> [[String: String]] {
        guard let result = try? await Shell.run(URL(fileURLWithPath: "/bin/ps"),
                                                 arguments: ["-Ao", "pid=,comm="]) else { return [] }
        return result.stdout.split(separator: "\n").compactMap { line in
            let fields = line.trimmingCharacters(in: .whitespaces)
            guard let space = fields.firstIndex(of: " "), let pid = pid_t(fields[..<space]),
                  Steam.isClient(comm: fields[space...].trimmingCharacters(in: .whitespaces))
            else { return nil }
            return ProcessEnvironment.of(pid: pid)
        }
    }

    /// The environment of the Steam client running in `bottle`'s prefix, or nil when none runs there
    /// or it can't be read. A Steam-started game inherits exactly this (`SteamInheritedSettings`).
    private func runningSteamEnvironment(for bottle: Bottle) async -> [String: String]? {
        let prefix = bottle.url.standardizedFileURL.path
        return await runningSteamEnvironments().first { env in
            guard let steamPrefix = env["WINEPREFIX"] else { return false }
            return URL(fileURLWithPath: steamPrefix).standardizedFileURL.path == prefix
        }
    }

    /// The prefixes Steam clients are running in right now.
    private func runningSteamPrefixes() async -> [String] {
        await runningSteamEnvironments().compactMap { $0["WINEPREFIX"] }
    }

    /// Where Steam already lives, for a bottle that has none: a bottle in ANOTHER prefix with Steam
    /// installed, preferring the plain Steam bottle over a game's. A friend made a new bottle for a
    /// new game (2026-12-17) and got a separate, empty Windows setup; this lets the bottle point
    /// back at the Steam the game should be installed from.
    nonisolated static func steamHome(otherThan bottle: Bottle, in bottles: [Bottle],
                                      isSteamInstalled: (Bottle) -> Bool) -> Bottle? {
        let own = PrefixSharing.key(for: bottle.url)
        let candidates = bottles.filter { PrefixSharing.key(for: $0.url) != own && isSteamInstalled($0) }
        return candidates.first { !$0.settings.steamArguments.contains("-applaunch") } ?? candidates.first
    }

    func steamHome(otherThan bottle: Bottle) -> Bottle? {
        Self.steamHome(otherThan: bottle, in: bottles, isSteamInstalled: { $0.isSteamInstalled })
    }

    /// Shuts Steam down when the one running in this bottle's prefix would hand the game settings
    /// that differ from its own, so the launch that follows starts a fresh Steam with the right ones.
    /// Not while any game is open — quitting Steam would close it — and then says why instead.
    /// Returns true when Steam was shut down.
    private func restartSteamIfItsSettingsDiffer(for bottle: Bottle) async -> Bool {
        guard let steamEnv = await runningSteamEnvironment(for: bottle) else { return false }
        let differing = SteamInheritedSettings.differing(game: bottle.settings, steamEnvironment: steamEnv)
        guard !differing.isEmpty else { return false }
        let names = differing.joined(separator: ", ")
        let note: String
        let restart = await !isAnyGameRunning()
        if restart {
            note = "Restarting Steam so \(bottle.name) gets its own settings (\(names))."
        } else {
            note = "Steam is running with other settings (\(names)) and a game is open, so "
                + "\(bottle.name) starts with Steam's. Quit Steam, then press Play to use its own."
        }
        steamSettingsNotes[bottle.id] = note
        TaskConsole(title: "Steam").append(note)
        if restart { await shutdownPrefix(for: bottle) }
        return restart
    }

    private func isSteamRunning() async -> Bool {
        guard let result = try? await Shell.run(URL(fileURLWithPath: "/bin/ps"),
                                                 arguments: ["-Ao", "comm="]) else { return false }
        return result.stdout.split(separator: "\n").contains { Steam.isClient(comm: String($0)) }
    }

    /// Bring the already-running game/Steam window to the front (best effort).
    /// Focus an already-running Steam/game window. Returns FALSE if there was no such window to
    /// focus — which is the signal that a `steam.exe` process exists but has no GUI presence, i.e.
    /// a wedged prefix. See `launchSteam`.
    @discardableResult
    private func activateRunningGame() -> Bool {
        var activated = false
        for app in NSWorkspace.shared.runningApplications
        where app.localizedName == "wine" || app.localizedName == "Steam" {
            app.activate()
            activated = true
        }
        return activated
    }

    /// Finds every process that belongs to `prefixPath` but that the OLD straggler sweep missed —
    /// Wine helper processes (`winedevice.exe`, `explorer.exe`, `steamservice.exe`, an orphaned
    /// `steamwebhelper.exe`) report ONLY Windows command lines, so `argv` never contains the macOS
    /// prefix path an `argv`-matching sweep needs. Worse: `wineserver -k` only reaps processes
    /// tracked by the CURRENT wineserver — a straggler left behind by an EARLIER wineserver
    /// generation (already exited) is invisible to it too, and outlives every "shut this prefix
    /// down" attempt that assumes one live wineserver is the whole story.
    ///
    /// FOUND live (2026-08-30): reported directly — "windows steam isn't closing". `--quit-steam`
    /// stopped the main Steam process but left `winedevice.exe` and `steamservice.exe` running,
    /// one of which ignored `SIGTERM` outright. Root-caused with `lsof -p`, which asks a SPECIFIC
    /// process what it has open rather than guessing from `argv` — and unlike `lsof +D <prefix>`
    /// (tried once before, in the investigation that closed `quitSteamBlockReason`'s over-block as
    /// WONTFIX, and found to miss a process known to be running), `lsof -p <pid>` interrogates one
    /// process directly rather than scanning a directory for open handles, which is a different,
    /// more reliable operation. Verified against 11 real processes across TWO SIMULTANEOUSLY
    /// running prefixes before trusting this for anything that kills processes: zero misses, zero
    /// false matches, including every class the old sweep couldn't see.
    ///
    /// Scoped to Wine-shaped candidates only — a Windows command line, or a known Wine binary name
    /// — so this never runs `lsof` against every process on the Mac; only the handful that could
    /// plausibly belong to a prefix at all.
    private func processesBelongingToPrefix(_ prefixPath: String) async -> [(pid: Int32, command: String)] {
        guard let ps = try? await Shell.run(URL(fileURLWithPath: "/bin/ps"),
                                            arguments: ["-Ao", "pid=,command="]) else { return [] }
        let candidates: [(pid: Int32, command: String)] = ps.stdout
            .split(separator: "\n", omittingEmptySubsequences: true)
            .compactMap { rawLine in
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                guard let spaceIdx = line.firstIndex(of: " ") else { return nil }
                let pidPart = line[line.startIndex..<spaceIdx]
                let command = String(line[line.index(after: spaceIdx)...])
                guard Self.mightBeWineProcess(command: command, prefixPath: prefixPath),
                      let pid = Int32(pidPart) else { return nil }
                return (pid, command)
            }

        var matches: [(pid: Int32, command: String)] = []
        for candidate in candidates {
            guard let lsof = try? await Shell.run(URL(fileURLWithPath: "/usr/sbin/lsof"),
                                                  arguments: ["-p", String(candidate.pid)], timeout: 10),
                  lsof.stdout.contains(prefixPath)
            else { continue }
            matches.append(candidate)
        }
        return matches
    }

    /// Sends SIGTERM to every PID, waits a short grace period, then SIGKILLs whatever is still
    /// alive. Same escalation shape as `Shell.run`'s own timeout handling — a process that ignores
    /// a polite signal (confirmed to happen: `steamservice.exe` did, live, in the report this was
    /// built from) still needs to actually go.
    private func terminateThenKillIfNeeded(_ pids: [Int32]) async {
        guard !pids.isEmpty else { return }
        for pid in pids { kill(pid, SIGTERM) }
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        let stillAlive = pids.filter { kill($0, 0) == 0 }
        for pid in stillAlive { kill(pid, SIGKILL) }
    }

    /// Shut a bottle's prefix down cleanly with `wineserver -k`, then sweep the stragglers.
    ///
    /// `wineserver -k` FIRST is not optional. Killing wineserver directly orphans its children —
    /// `services.exe`, `winedevice.exe`, `explorer.exe` survive for hours, accumulate across
    /// launches, and eventually wedge the prefix so no new Steam can start. That is exactly the
    /// failure this function exists to recover from, so it must not cause it.
    private func shutdownPrefix(for bottle: Bottle) async {
        guard let installation = installation(for: bottle) else { return }
        let env = Wine.environment(for: bottle, using: installation)
        let server = installation.loader.deletingLastPathComponent()
            .appendingPathComponent("wineserver")
        if FileManager.default.isExecutableFile(atPath: server.path) {
            _ = try? await Shell.run(server, arguments: ["-k"], environment: env)
            try? await Task.sleep(nanoseconds: 3_000_000_000)
        }
        // SCOPED to this prefix. This used to be `pkill -f steam\.exe` (plus six more patterns),
        // which had two problems:
        //   1. NOT per-bottle. It killed Steam and Wine helpers in EVERY prefix, so shutting one
        //      bottle down would take out a game running in another — or in the separate online
        //      engine — despite the function being named `shutdownPrefix(for:)`.
        //   2. It matched COMMAND LINES, so any shell or script whose arguments merely mentioned
        //      one of those names was a kill target. Same class as the pgrep self-matches, but
        //      destructive instead of merely wrong.
        // `wineserver -k` above is the real mechanism and handles Wine's own services; this only
        // needs to catch stragglers, and now only ones demonstrably belonging to THIS prefix —
        // via `processesBelongingToPrefix`, not `argv`, which is what used to miss every Wine
        // helper (see that function's doc comment for the live report this replaced).
        let prefixPath = bottle.url.standardizedFileURL.path
        let stragglers = await processesBelongingToPrefix(prefixPath)
        if !stragglers.isEmpty {
            await terminateThenKillIfNeeded(stragglers.map(\.pid))
        }
        try? await Task.sleep(nanoseconds: 2_000_000_000)
    }

    /// Bottles whose post-game Steam reaper is already running, so a second Launch can't start two.
    private var reapingBottleIDs: Set<UUID> = []

    /// Shut down the Steam we started for a direct-exe game once that game exits.
    ///
    /// The direct-exe path starts Steam only as a DRM host for `steam_api64.dll`, with `-silent`
    /// so its window never steals focus from the game. Nothing then stopped it: after the game
    /// quit, a windowless Steam stayed resident indefinitely (measured 7h37m), and because
    /// `-silent` means "in the tray", the user could not quit it from Steam's own UI either.
    ///
    /// Deliberately does NOT trust a process-exit callback. Under Wine the loader can return while
    /// the title is still up, so this watches for the game to actually appear and actually go away.
    /// If the game never appears at all, Steam is still reaped — a headless Steam left over from a
    /// game that failed to start is the exact problem being fixed.
    /// Seconds Steam is left alive after the game exits, so Steam Cloud can upload saves.
    /// Generous on purpose: the cost of waiting is a background process for a few more seconds;
    /// the cost of being too quick is someone's lost progress.
    private var cloudSyncGrace: Int { 25 }

    private func reapSteamAfterGame(in bottle: Bottle, weStartedSteam: Bool) {
        guard weStartedSteam, !reapingBottleIDs.contains(bottle.id) else { return }
        reapingBottleIDs.insert(bottle.id)
        Task {
            defer { reapingBottleIDs.remove(bottle.id) }

            // Phase 1 — wait for the game to show up (cold starts behind a shader cache are slow).
            var appeared = false
            for _ in 0..<60 {                                  // up to 5 min
                if await isAnyGameRunning() { appeared = true; break }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }

            // Phase 2 — wait for it to be gone, and stay gone. `isAnyGameRunning` is global, not
            // per-prefix, so a game launched in ANY bottle keeps this waiting: conservative on
            // purpose, since the failure mode of reaping too early is killing someone's session.
            //
            // F7 (bug-sweep): this loop had no ceiling. A game running indefinitely in an unrelated
            // bottle held it open forever, and because the whole Task never returned, the `defer`
            // above never ran either — `reapingBottleIDs` for THIS bottle stayed set for the rest of
            // the session, silently. Capped generously (an hour) so a genuinely long session
            // elsewhere isn't cut short, but the task now always finishes one way or another.
            if appeared {
                var clearStreak = 0
                var elapsed = 0
                let giveUpAfter = 3600                          // 1h — see comment above
                while clearStreak < 3 && elapsed < giveUpAfter { // ~15 s of quiet before believing it
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    elapsed += 5
                    clearStreak = await isAnyGameRunning() ? 0 : clearStreak + 1
                }
                guard clearStreak >= 3 else {
                    NSLog("Decanter: gave up reaping Steam for \(bottle.name) after "
                          + "\(giveUpAfter / 60) min — another game was still reported running "
                          + "elsewhere. Steam was left open rather than risk killing it.")
                    return
                }
            }

            // Phase 3 — LET STEAM SAVE YOUR PROGRESS BEFORE KILLING IT.
            //
            // Steam Cloud uploads a game's saves when the game exits, and `quitSteam` ends with
            // `wineserver -k`, which is not a polite request — it takes the whole prefix down. Kill
            // Steam too early and the sync is simply lost, silently, which is far worse than
            // leaving Steam running. Steam is still up throughout this wait, which is what makes
            // the sync possible at all.
            if appeared {
                try? await Task.sleep(nanoseconds: UInt64(cloudSyncGrace) * 1_000_000_000)
            }

            // Phase 4 — if the user has meanwhile started using Steam directly, leave it alone.
            guard launchingBottleIDs.isEmpty else { return }
            await quitSteam(in: bottle)
        }
    }

    /// Remove Steam's auto-start entry from the prefix's `Run` key.
    ///
    /// Steam writes itself into `HKCU\Software\Microsoft\Windows\CurrentVersion\Run` — as
    /// `steam.exe -silent`, its "run Steam when my computer starts" setting, which is on by
    /// default. In a Wine prefix that setting is actively harmful: there is no boot, so it fires
    /// whenever *anything* brings the prefix up, and it brings Steam back **windowless**. Found by
    /// accident here — a bare `wine wineboot` started Steam with no other prompting.
    ///
    /// Without this, quitting Steam is temporary: the next launch of any program in the bottle
    /// silently resurrects it, which is the other half of "Steam reopens every time I quit it".
    /// Run BEFORE the shutdown, while the prefix is already up, so this doesn't have to start one.
    /// Steam rewrites the value whenever it runs, so this is re-applied on every quit by design.
    private func disableSteamAutoStart(in bottle: Bottle) async {
        guard let installation = installation(for: bottle) else { return }
        _ = try? await Shell.run(
            installation.loader,
            arguments: ["reg", "delete", #"HKCU\Software\Microsoft\Windows\CurrentVersion\Run"#,
                        "/v", "Steam", "/f"],
            environment: Wine.environment(for: bottle, using: installation))
    }

    /// Stop Steam and everything else running in this bottle.
    ///
    /// Decanter could start Steam but never stop it, and on a direct-exe bottle it starts Steam
    /// with `-silent` — straight to the tray, no window — then leaves it running after the game
    /// exits. Measured on 2026-08-02: one such steam.exe had been resident for 7h37m across four
    /// attempts to quit it. From tray mode, closing Steam's window returns it to the tray instead
    /// of exiting, so the client stays up and respawns its webhelper UI; the user sees "Steam
    /// reopens every time I quit it" and has no way to win, because the app's only shutdown path
    /// was a side effect of pressing Launch on a *plain* Steam bottle — which a game bottle never
    /// reaches (`isGameLauncher` skips that branch).
    ///
    /// Retries once: `wineserver -k` is asynchronous and the straggler sweep can run before every
    // MARK: Shared-prefix awareness (bug-sweep F1/F2/F8)
    //
    // Several bottles can point at the SAME WINEPREFIX (Steam, Sekiro, JJBA and Peggle all share
    // `Steam-Wine11` here), which several parts of the app used to treat as though each bottle were
    // isolated. `PrefixSharing` is the one place that answers "which bottles share this prefix";
    // these are thin wrappers so views never re-derive the answer themselves — the same discipline
    // as `resolvedGame`, and for the same reason: a second opinion about shared state is how the
    // picker and the launcher resolver drifted apart earlier in this project.

    /// Every bottle sharing `bottle`'s prefix, `bottle` itself included.
    func bottlesSharingPrefix(with bottle: Bottle) -> [Bottle] { PrefixSharing.group(of: bottle, in: bottles) }

    /// The OTHER bottles sharing `bottle`'s prefix — what a confirmation dialog names.
    func otherBottlesSharingPrefix(with bottle: Bottle) -> [Bottle] { PrefixSharing.others(of: bottle, in: bottles) }

    /// Why "Quit Steam" must not proceed right now, or nil if it's safe to ask for confirmation.
    ///
    /// ⚠️ IMPRECISE BY NECESSITY — documented rather than hidden. This can only ask "is ANY game
    /// running anywhere" (`isAnyGameRunning`, itself flagged separately as inheriting a global,
    /// unscoped check) because nothing here — and no cheap macOS API — attributes a running process
    /// to the specific bottle/prefix that launched it. macOS has no `/proc`-equivalent for reading
    /// another process's environment (verified: `ps -Eww` does not expose it the way Linux's
    /// `/proc/PID/environ` does), so telling "a game in THIS prefix" from "a game in some other
    /// prefix entirely" would need new process-to-prefix attribution — real work belonging to that
    /// other fix, not this one.
    ///
    /// So this only engages when `bottle` actually shares its prefix with others: an isolated
    /// bottle (Half Sword, today) is unaffected, because `wineserver -k` there can only ever hit its
    /// OWN game, which the existing confirmation dialog already discloses. For a SHARED bottle it
    /// takes the safe direction — OVER-refuse (may block even when the live game belongs to some
    /// unrelated prefix) rather than under-refuse (silently kill a sibling bottle's game). The
    /// escape hatch is quitting Steam from the bottle that actually owns the running game, not a
    /// bypass added here.
    func quitSteamBlockReason(for bottle: Bottle) async -> String? {
        let siblings = otherBottlesSharingPrefix(with: bottle)
        guard !siblings.isEmpty else { return nil }
        // ⚠️ PREFIX-UNAWARE CHECK, READ THIS BEFORE TRUSTING THE RESULT. `isAnyGameRunning()` is
        // `ps -Ao comm=` over the WHOLE MACHINE — it cannot tell "something is running in a
        // sibling bottle sharing THIS prefix" from "something is running in a totally unrelated
        // bottle, or a different prefix entirely". Concrete failure case: Half Sword (its own
        // separate prefix) is playing, Steam-Wine11 is completely idle — Quit Steam on the Peggle
        // bottle will still refuse here, citing Sekiro/JJBA/Steam as at risk when none of them are
        // doing anything. That is a known, accepted over-block, not a bug to silently rely on being
        // absent: see "quitSteamBlockReason over-blocks on unrelated-prefix activity" in
        // CLAUDE.md's spotted-not-fixed list. Real per-prefix attribution would mean mapping a
        // running PID to its WINEPREFIX — nothing in this codebase does that, and `ps` alone
        // cannot give it without walking each process's environment, which is exactly the kind of
        // attribution this project has been burned by guessing at before (comm-path splitting, the
        // systray sweep, the helper allowlist). Not attempted here; over-blocking is the safe
        // direction, so the imprecision is left in rather than built around.
        guard await isAnyGameRunning() else { return nil }
        let names = siblings.map(\.name).joined(separator: ", ")
        return "This prefix is also used by \(names). A game appears to be running somewhere — "
             + "quitting Steam here could close it. Quit Steam from the bottle that's actually "
             + "playing it instead."
    }

    /// Failure detail for `quitSteam` — same shape as `lastLaunchFailure`/`lastSaveFailure`, so a
    /// "Steam did not shut down" failure NAMES what's actually still alive instead of leaving the
    /// user to guess and retry blind. Built on `processesBelongingToPrefix`, the same lsof-based
    /// attribution `shutdownPrefix`'s straggler sweep uses — see that function's doc comment for
    /// the live "windows steam isn't closing" report this whole mechanism traces back to.
    @Published var lastQuitSteamFailure: String?

    /// Ask Steam to quit, then confirm rather than assume: disable auto-start so it can't just
    /// relaunch itself, shut the prefix down (twice — the first `wineserver -k` sometimes only
    /// clears the initial refusal), and only report success once the Steam process has gone.
    /// Reports whether Steam is actually gone rather than assuming.
    ///
    /// One quit per prefix at a time, and anything that STARTS Steam waits for it
    /// (`waitForSteamQuit`). A quit takes several seconds — `wineserver -k`, a 3 s pause, then a
    /// sweep that kills whatever process it finds in the prefix — and a launch landing inside that
    /// window gets swept with the rest. Found live 2026-10-21: Quit Steam, then selecting Peggle
    /// three seconds later. The warm-start's Wine loader lost its wineserver to the sweep and hung
    /// for good, Play waited out the warm-start's full 150 s for it, then needed a 66 s cold start:
    /// four minutes from click to game (GAMING-STACK.md §7e).
    @discardableResult
    func quitSteam(in bottle: Bottle) async -> Bool {
        let key = PrefixSharing.key(for: bottle.url)
        if let inFlight = steamQuitTasks[key] { return await inFlight.value }
        let quit = Task { await performQuitSteam(in: bottle) }
        steamQuitTasks[key] = quit
        let stopped = await quit.value
        steamQuitTasks[key] = nil
        return stopped
    }

    /// `quitSteam` calls still running, by prefix (`PrefixSharing.key`).
    private var steamQuitTasks: [String: Task<Bool, Never>] = [:]

    /// Let a `quitSteam` still tearing down `bottle`'s prefix finish before starting anything in it.
    private func waitForSteamQuit(in bottle: Bottle) async {
        if let quit = steamQuitTasks[PrefixSharing.key(for: bottle.url)] { _ = await quit.value }
    }

    private func performQuitSteam(in bottle: Bottle) async -> Bool {
        await disableSteamAutoStart(in: bottle)
        await shutdownPrefix(for: bottle)
        if await isSteamRunning() { await shutdownPrefix(for: bottle) }
        // Still running: then it's in ANOTHER bottle's prefix (a bottle made for a new game has its
        // own). Quit it there too, unless a game is open — that would close the game. Before
        // Decanter could read which prefix a process runs in, this stopped at DEC-E09 and a
        // friend's stuck "launching Steam…" window could not be closed at all (2026-12-17).
        var leftForAGame: [Bottle] = []
        if await isSteamRunning() {
            let others = Self.bottlesToQuit(steamPrefixes: await runningSteamPrefixes(),
                                            in: bottles, excluding: bottle)
            for other in others {
                if await isAnyGameRunning() { leftForAGame.append(other); continue }
                await disableSteamAutoStart(in: other)
                await shutdownPrefix(for: other)
            }
        }
        let stopped = await !isSteamRunning()
        if stopped {
            // The menu-bar icon outlives Steam; clear it now that nothing is running.
            reapOrphanedSystray()
            lastQuitSteamFailure = nil
        } else {
            let prefixPath = bottle.url.standardizedFileURL.path
            let survivors = await processesBelongingToPrefix(prefixPath)
            if let other = leftForAGame.first {
                lastQuitSteamFailure = FailureCode.quit.tag(
                    "Steam is running in \(other.name), and a game is open, so it was left running. "
                    + "Quit the game first, then press Quit Steam again.")
            } else if survivors.isEmpty {
                // Nothing left in this bottle's prefix, and no other bottle's prefix runs Steam:
                // it was started outside Decanter's bottles (a hand-made launcher such as
                // Sekiro.app runs its own Wine).
                lastQuitSteamFailure = FailureCode.quit.tag(
                    "Steam is still running, but not from any of Decanter's bottles. Quit it from the "
                    + "app that started it, or restart your Mac.")
            } else {
                var names: [String] = []
                for survivor in survivors {
                    let name = windowsPathLastComponent(survivor.command)
                    if !names.contains(name) { names.append(name) }
                }
                lastQuitSteamFailure = FailureCode.quit.tag(
                    "Steam did not fully shut down — still running: \(names.joined(separator: ", "))."
                    + " Try again, or restart your Mac.")
            }
        }
        return stopped
    }

    /// Per-game shader-cache key: the resolved game's own executable name, extension stripped —
    /// e.g. `sekiro.exe` → `sekiro`, `ASBR.exe` → `ASBR`. `nil` when `resolvedGame` can't identify
    /// a single game for this bottle (a bare Steam-launcher bottle backing several manifests), in
    /// which case the caller should leave the shader cache at its prefix-level default.
    ///
    /// This deliberately reuses `resolvedGame`'s own resolution (appID → manifest → installdir →
    /// `GameScanner.largestExecutable`, or the direct-exe path) rather than re-parsing anything —
    /// two resolvers disagreeing on a game's identity is exactly the class of bug F5's Half Sword
    /// no-op was (see `unrealRedirectorTarget`'s doc comment).
    private func shaderCacheGameKey(for bottle: Bottle) -> String? {
        guard let name = resolvedGame(for: bottle)?.executable.lastPathComponent else { return nil }
        guard name.lowercased().hasSuffix(".exe") else { return name }
        return String(name.dropLast(4))
    }

    /// `DXMT_SHADER_CACHE_PATH` override, scoped to the bottle's resolved GAME rather than its
    /// PREFIX — merge into `launchQuietly`'s `extraEnvironment` at any call site that launches a
    /// specific game (never for a bare Steam warm-start/bootstrap, where nothing renders yet and
    /// the prefix-level default from `Wine.environment` is harmless).
    ///
    /// FOUND missing entirely during the second settings-parity audit (2026-09-01): several games
    /// can share one Wine prefix (Sekiro, JJBA and Peggle all share `Steam-Wine11` here), and
    /// without this override every one of them funneled its shader cache into ONE directory keyed
    /// by the PREFIX's name — silently colliding their caches together, and never touching the
    /// separate, already-warm `ShaderCache/Sekiro` / `ShaderCache/ASBR` directories the hand-tuned
    /// external launchers (Sekiro.app, JJBA All-Star Battle.app) had been building up over months
    /// of real play. `shaderCacheGameKey` reusing the same exe-name convention those directories
    /// already use means this repoints Decanter's own Play button at the SAME warm caches — on a
    /// default (case-insensitive) APFS volume, `"sekiro"` and the existing `"Sekiro"` directory are
    /// the same folder, so nothing has to migrate.
    private func shaderCacheOverride(for bottle: Bottle) -> [String: String] {
        guard let key = shaderCacheGameKey(for: bottle) else { return [:] }
        let cache = Paths.shaderCache(for: bottle, gameKey: key)
        try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        return ["DXMT_SHADER_CACHE_PATH": cache.path]
    }

    /// Why "Real game window" can't apply to `bottle`'s game, or nil when it can. Shown under the
    /// toggle and logged at launch — the game then launches through Steam as usual instead of
    /// failing, which is what happened before this existed: three Peggle clicks on 2026-10-21 each
    /// reported "Started Peggle.exe as its own app" while its DRM put up "STEAM ERROR".
    func nativeWindowUnavailableReason(for bottle: Bottle) -> String? {
        guard let game = resolvedGame(for: bottle),
              NativeWindow.requiresSteamToLaunch(gameFolder: game.folder)
        else { return nil }
        return "\(game.name)'s copy protection only runs when Steam starts it, so Decanter "
             + "launches it through Steam as usual — Real game window can't apply to it."
    }

    /// The setting is on AND the game can actually be launched the way it needs.
    private func nativeWindowApplies(to bottle: Bottle) -> Bool {
        bottle.settings.nativeWindow && nativeWindowUnavailableReason(for: bottle) == nil
    }

    /// What the direct-exe branch of `launchSteam` should run — empty means "launch through
    /// Steam's `-applaunch` as usual".
    ///
    /// An explicit `directExecutable` always wins (JJBA: Steam's entry point is an anti-cheat
    /// shim). Otherwise a "Real game window" bottle launches its resolved game directly too: Steam
    /// spawns `-applaunch` games itself, with an environment it builds from scratch, so neither
    /// the window hook nor the games-category identity Game Mode needs could reach the game.
    /// Steam still runs alongside — `launchSteam` starts it first — for steam_api64's DRM check.
    private func directLaunchTarget(for bottle: Bottle) -> String {
        let stored = (bottle.settings.directExecutable ?? "").trimmingCharacters(in: .whitespaces)
        // Steam's own installer or client is not a game to run directly (see resolvedGame): such a
        // bottle launches Steam the ordinary way.
        if GameScanner.isSteamItself(stored) { return "" }
        if !stored.isEmpty {
            return Self.movedExecutable(stored, prefix: bottle.url, driveC: bottle.driveC)?.path ?? stored
        }
        guard nativeWindowApplies(to: bottle),
              let exe = resolvedGame(for: bottle)?.executable
        else { return "" }
        return exe.path
    }

    /// Launch a "Real game window" game through "Decanter Game.app" so it gets a games-category
    /// app identity (Game Mode) and the window hook (resizable window → working green button).
    /// See `BottleSettings.nativeWindow` for why each piece is needed.
    ///
    /// Opened through LaunchServices rather than spawned: only a LaunchServices launch registers
    /// the process as that app — a plain child process of Decanter stays anonymous. One new
    /// instance per game, so two games can each have their own.
    ///
    /// Degrades rather than fails: with no bundled host (a `swift run` dev build) or if
    /// LaunchServices refuses it (e.g. Gatekeeper on a quarantined copy), the game still launches
    /// the ordinary way with the hook injected — the window and green button work, Game Mode
    /// doesn't — and the console says so.
    private func launchNativeWindowGame(bottle: Bottle, arguments: [String],
                                        extraEnvironment: [String: String],
                                        currentDirectory: URL?) async {
        guard let installation = installation(for: bottle) else { return }
        let console = TaskConsole(title: "Window")
        let gameName = arguments.first.map { windowsPathLastComponent($0) } ?? "the game"
        var hook = Paths.bundledWindowHook?.path
        if let template = Paths.bundledWindowHook {
            do {
                hook = try NativeWindow.installWindowHook(template: template,
                                                          destination: Paths.installedWindowHook).path
            } catch {
                console.append("Couldn't set up the window helper (\(error.localizedDescription)). "
                               + "Using the copy inside Decanter instead.")
            }
        }
        if hook == nil {
            console.append("Window hook not bundled — \(gameName) will open in a normal window, "
                           + "but the green button may stay greyed out.")
        }

        var base = Wine.environment(for: bottle, using: installation)
        for (k, v) in extraEnvironment { base[k] = v }

        var installedHost: URL?
        if let template = Paths.bundledGameHostTemplate {
            do {
                installedHost = try NativeWindow.installGameHost(template: template,
                                                                 destination: Paths.installedGameHost)
            } catch {
                console.append("Couldn't install Decanter Game.app (\(error.localizedDescription)).")
            }
        }

        if let host = installedHost {
            let config = NSWorkspace.OpenConfiguration()
            config.arguments = arguments
            config.environment = NativeWindow.hostEnvironment(
                base: base, loader: installation.loader.path,
                workingDirectory: currentDirectory?.path, windowHook: hook)
            config.createsNewApplicationInstance = true
            config.activates = true
            do {
                _ = try await NSWorkspace.shared.openApplication(at: host, configuration: config)
                console.append("Started \(gameName) as its own app — real window, green button "
                               + "for fullscreen, Game Mode in fullscreen.")
                return
            } catch {
                console.append("Couldn't start \(gameName) through Decanter Game.app "
                               + "(\(error.localizedDescription)). Starting it directly instead — "
                               + "the window works, but Game Mode won't engage.")
            }
        } else {
            console.append("Decanter Game.app isn't available (dev build, or the install above "
                           + "failed) — starting \(gameName) directly. The window works, but Game "
                           + "Mode won't engage.")
        }

        var fallback = extraEnvironment
        let inserts = NativeWindow.insertLibraries(windowHook: hook, base: base)
        if !inserts.isEmpty { fallback["DYLD_INSERT_LIBRARIES"] = inserts.joined(separator: ":") }
        launchQuietly(bottle: bottle, arguments: arguments, extraEnvironment: fallback,
                      currentDirectory: currentDirectory)
    }

    /// Launch a long-lived program without popping a console sheet. Used for games/Steam, where
    /// the user just wants the app to open — not a log window.
    /// `currentDirectory` defaults to nil, meaning the launched process inherits DECANTER'S OWN
    /// working directory — not the game's. That default is deliberately unsafe for anything that
    /// might write relative to "here" (a config file, a save, a log) and callers that launch a
    /// game process directly should pass the game's real folder explicitly. See the direct-exe
    /// call site below for the bug this gap caused.
    private func launchQuietly(bottle: Bottle, arguments: [String],
                               extraEnvironment: [String: String] = [:],
                               currentDirectory: URL? = nil) {
        guard let installation = installation(for: bottle) else { return }
        var env = Wine.environment(for: bottle, using: installation)
        for (k, v) in extraEnvironment { env[k] = v }
        _ = try? Shell.stream(installation.loader, arguments: arguments, environment: env,
                              currentDirectory: currentDirectory,
                              onOutput: { _ in }, onExit: { _ in })
    }

    /// Remove Steam's macOS menu-bar (systray) icon by killing Wine's `explorer.exe`.
    ///
    /// Wine's `explorer.exe` bridges a Windows systray icon to an `NSStatusItem` in the menu bar.
    /// Killing explorer drops it; explorer does not respawn and Steam keeps running fine (verified).
    ///
    /// NOT done for game-launcher bottles. On those, `explorer.exe` is also the per-app virtual
    /// desktop that produces the borderless-fullscreen window, and GAMING-STACK.md §7 is explicit
    /// that killing it too early *prevents that window from ever being created*. The game's own
    /// launcher (`Scripts/sekiro/sekiro-launcher.sh`) handles this correctly — it waits for
    /// `sekiro.exe` to exist and only then sweeps. A blind 15s timer here raced that and broke
    /// fullscreen.
    ///
    /// CAVEAT: `pkill -f explorer.exe` is process-wide — Wine gives no way to scope it to one
    /// prefix from argv (the prefix lives in the env, not the command line). So this also kills
    /// explorer in *other* running bottles. That's why it's limited to the plain-Steam case,
    /// where the only cost is losing a tray icon.
    /// `SteamAppId`/`SteamGameId` for a direct-exe launch. Steam is not spawning the process, so
    /// `steam_api64.dll` has no other way to know which app it belongs to. Falls back to parsing
    /// `-applaunch <id>` out of the Steam arguments if the field is blank.
    /// Block until Steam reports a completed logon, or `timeout` seconds pass.
    ///
    /// Counts NEW "Logged On," lines rather than checking for any, because the log is cumulative:
    /// a client that logged on yesterday would otherwise look ready the instant it is launched.
    /// Returns true if a logon landed; a timeout still lets the caller proceed, since a slow login
    /// beats refusing to start.
    @discardableResult
    private func waitForSteamLogon(in bottle: Bottle, timeout: Int) async -> Bool {
        let log = bottle.driveC
            .appendingPathComponent("Program Files (x86)/Steam/logs/connection_log.txt")
        func logons() -> Int {
            guard let text = try? String(contentsOf: log, encoding: .utf8) else { return 0 }
            return text.components(separatedBy: "Logged On,").count - 1
        }
        let baseline = logons()
        for _ in 0..<(timeout / 2) {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if Task.isCancelled { return false }
            if logons() > baseline {
                // The client logs on slightly before it is ready to answer the game.
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                return true
            }
        }
        return false
    }

    /// When `bottle`'s own steam.exe process started, or nil if it can't be found. Matched on a
    /// command line that BEGINS with the bottle's steam.exe path, which scopes it to this prefix
    /// (`Steam.clientStartDate`). `LC_ALL=C` keeps `lstart` in English on any Mac.
    private func steamProcessStart(in bottle: Bottle) async -> Date? {
        guard let ps = try? await Shell.run(URL(fileURLWithPath: "/bin/ps"),
                                            arguments: ["-Ao", "lstart=,command="],
                                            environment: ["LC_ALL": "C", "PATH": "/usr/bin:/bin"])
        else { return nil }
        return Steam.clientStartDate(ps: ps.stdout, steamExecutable: bottle.steamExecutable.path)
    }

    /// True when Steam's own log says this prefix's CURRENT client is logged on — not merely that
    /// a steam.exe process exists, which is all `isSteamRunning` can tell.
    private func isSteamLoggedOn(in bottle: Bottle) async -> Bool {
        let log = bottle.driveC.appendingPathComponent("Program Files (x86)/Steam/logs/connection_log.txt")
        guard let text = try? String(contentsOf: log, encoding: .utf8) else { return false }
        return Steam.isLoggedOn(connectionLog: text, since: await steamProcessStart(in: bottle))
    }

    /// Poll Steam's log until the running client reports "Logged On", or `timeout` seconds pass.
    /// Returns whether it did. Same 5-second grace as `waitForSteamLogon` once it lands: the client
    /// logs on slightly before it is ready to answer a game.
    @discardableResult
    private func waitUntilSteamLoggedOn(in bottle: Bottle, timeout: Int) async -> Bool {
        let log = bottle.driveC.appendingPathComponent("Program Files (x86)/Steam/logs/connection_log.txt")
        let since = await steamProcessStart(in: bottle)
        for _ in 0..<(timeout / 2) {
            if let text = try? String(contentsOf: log, encoding: .utf8),
               Steam.isLoggedOn(connectionLog: text, since: since) {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                return true
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        return false
    }

    /// Run `wait` with `bottle` marked as a launch Decanter is holding for Steam. Only for waits
    /// that end with Decanter itself sending the launch — not for a cold `-applaunch` start, where
    /// Steam already has the request in its own command line and survives Decanter quitting.
    @discardableResult
    private func holdingLaunch<T>(of bottle: Bottle, _ wait: () async -> T) async -> T {
        launchesWaitingForSteam.insert(bottle.id)
        defer { launchesWaitingForSteam.remove(bottle.id) }
        return await wait()
    }

    /// What to ask before quitting while a launch is held, or nil to quit straight away.
    func quitWarning() -> (title: String, message: String)? {
        LaunchWait.quitWarning(gameNames: bottles.filter { launchesWaitingForSteam.contains($0.id) }
                                                 .map(\.name),
                               isSettingUp: isSettingUp)
    }

    /// Play stayed disabled — surfaces a launch that never produced anything, instead of the
    /// button quietly re-enabling with no explanation. F6 (bug-sweep).
    @Published var lastLaunchFailure: String?

    /// Release `launchingBottleIDs` as soon as `success` goes true, or after `ceiling` seconds,
    /// whichever comes first — instead of always waiting out a flat duration regardless of outcome.
    /// Publishes `lastLaunchFailure` if the ceiling passes with nothing to show for it. F6
    /// (bug-sweep). Same poll-then-sleep shape as `waitForSteamLogon`, but checks BEFORE the first
    /// sleep too: if the evidence is already true (e.g. Steam was already running), the guard
    /// should clear immediately rather than waiting a pointless 2s.
    private func clearLaunchGuard(for bottle: Bottle, ceiling: Int = 30,
                                  success: @escaping () async -> Bool) {
        Task {
            var launched = await success()
            var waited = 0
            while !launched && waited < ceiling {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                waited += 2
                launched = await success()
            }
            launchingBottleIDs.remove(bottle.id)
            if !launched {
                lastLaunchFailure = FailureCode.launch.tag(
                    "\(bottle.name) didn't start. Check that Steam is installed "
                    + "and logged in, then try again.")
            }
        }
    }

    /// True if a process named `exeName` (matched case-insensitively on the final path component,
    /// same split rule as `isAnyGameRunning`) is currently running. F6's success signal for a
    /// direct-exe launch — the specific binary just started, not "some game or other."
    private func isProcessRunning(named exeName: String) async -> Bool {
        guard let result = try? await Shell.run(URL(fileURLWithPath: "/bin/ps"),
                                                 arguments: ["-Ao", "comm="]) else { return false }
        let target = exeName.lowercased()
        return result.stdout.split(separator: "\n").contains { line in
            windowsPathLastComponent(String(line)).lowercased() == target
        }
    }

    /// The final path component of a path that may use WINDOWS separators (`\`) —
    /// `URL(fileURLWithPath:).lastPathComponent` only recognizes `/`, so on a Mac it treats an
    /// entire backslash-only path (e.g. `C:\Program Files\Steam\...\ASBR.exe`) as ONE component,
    /// unchanged. Same split rule `isAnyGameRunning` already uses (CLAUDE.md gotcha), factored
    /// out here after it turned out `isProcessRunning`'s caller needed it too — see the doc
    /// comment where `exeName` is derived from a direct-exe bottle's `directExecutable` for the
    /// bug this fixes.
    private func windowsPathLastComponent(_ path: String) -> String {
        String(path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last ?? Substring(path))
    }

    private func steamAppEnvironment(for bottle: Bottle) -> [String: String] {
        var id = (bottle.settings.steamAppID ?? "").trimmingCharacters(in: .whitespaces)
        if id.isEmpty, let r = bottle.settings.steamArguments.range(of: "-applaunch ") {
            id = bottle.settings.steamArguments[r.upperBound...]
                .prefix(while: { $0.isNumber }).description
        }
        guard !id.isEmpty else { return [:] }
        return ["SteamAppId": id, "SteamGameId": id]
    }

    /// Remove Steam's macOS menu-bar (systray) icon a short while after a launch. Wine's
    /// `explorer.exe` bridges a Windows systray icon to an `NSStatusItem` in the menu bar; killing
    /// it drops the icon and explorer does not respawn — but the timing matters for a bottle using
    /// `borderlessFullscreen` (see `applyBorderlessFullscreen`): its game runs in a per-app Wine
    /// virtual desktop that explorer.exe itself hosts while it's being CREATED, so killing explorer
    /// too early there prevents that window from ever forming (GAMING-STACK.md §7).
    ///
    /// This used to mean the sweep was skipped ENTIRELY for every game-launcher bottle — treating
    /// "is this a game launcher" as the risky condition, when the actual risk is narrower: only
    /// borderless-fullscreen bottles ever repurpose explorer as a window host. The result was a
    /// stray Steam icon sitting in the menu bar for the whole play session on EVERY game launched
    /// from Decanter's own Play button — found during the second settings-parity audit
    /// (2026-09-01) by reading `Sekiro.app`'s hand-tuned launcher, which proved the actual safe
    /// rule instead of just avoiding the problem: wait for the game's own exe to be running, wait
    /// 18s more for its window to finish forming, THEN sweep — by then the window is owned by
    /// `winemac.drv`, not explorer, and SURVIVES explorer being killed (verified live, 2026-07-19).
    ///
    /// A bottle NOT using borderless fullscreen never repurposes explorer in the first place
    /// (JJBA/ASBR's own external launcher never waits before sweeping either — it has no sweep at
    /// all), so it keeps the original, simpler timing below.
    private func suppressWineSystray(bottle: Bottle, isGameLauncher: Bool) {
        guard !isGameLauncher else {
            guard bottle.settings.borderlessFullscreen,
                  let exeName = resolvedGame(for: bottle)?.executable.lastPathComponent
            else { return }
            Task {
                for _ in 0..<75 {                                    // up to 150s for the exe to appear
                    if await isProcessRunning(named: exeName) { break }
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }
                try? await Task.sleep(nanoseconds: 18_000_000_000)   // let the fullscreen window finish forming
                for _ in 0..<6 {                                      // then sweep ~24s for the tray icon
                    _ = try? await Shell.run(URL(fileURLWithPath: "/usr/bin/pkill"),
                                             arguments: ["-f", "explorer.exe"])
                    try? await Task.sleep(nanoseconds: 4_000_000_000)
                }
            }
            return
        }
        Task {
            try? await Task.sleep(nanoseconds: 15_000_000_000)     // let the window come up first
            for _ in 0..<12 {                                       // then sweep ~48s for the tray icon
                _ = try? await Shell.run(URL(fileURLWithPath: "/usr/bin/pkill"),
                                         arguments: ["-f", "explorer.exe"])
                try? await Task.sleep(nanoseconds: 4_000_000_000)
            }
        }
    }

    /// Remove a Steam menu-bar icon that OUTLIVES Steam itself.
    ///
    /// `suppressWineSystray` only sweeps for ~48s after a launch, so it cannot help here: when
    /// Steam is quit later, Wine's `explorer.exe` survives (it is not a child of steam.exe) and
    /// keeps its `NSStatusItem` in the menu bar indefinitely — a stale icon for a Steam that is
    /// gone. Killing explorer is safe: game windows are owned by `winemac.drv`, not explorer, and
    /// explorer does not respawn.
    ///
    /// Only fires when NOTHING is running in any bottle, so it can never kill the per-app virtual
    /// desktop a running game depends on.
    func reapOrphanedSystray() {
        Task {
            guard await !isSteamRunning(), await !isAnyGameRunning() else { return }
            _ = try? await Shell.run(URL(fileURLWithPath: "/usr/bin/pkill"),
                                     arguments: ["-f", "explorer.exe"])
        }
    }

    /// True if any Windows game process is running in a bottle (not Steam itself).
    /// Is a Windows game (as opposed to Wine's own helpers) currently running?
    ///
    /// USES `comm=`, NOT `command=`. `command=` is the full argument list, so ANY process that
    /// merely mentions a .exe path — a shell running a script, a grep, an installer — was counted
    /// as a running game. That made the app refuse perfectly safe operations with "quit the game
    /// first" when nothing was running. `comm=` is the executable itself, which a shell cannot
    /// spoof: it reads `/bin/zsh`, never `something.exe`.
    ///
    /// Wine's own service processes are excluded by name; they run constantly in any live prefix
    /// and are not games.
    private func isAnyGameRunning() async -> Bool {
        guard let result = try? await Shell.run(URL(fileURLWithPath: "/bin/ps"),
                                                arguments: ["-Ao", "comm="]) else { return false }
        // The helper list is `wineHelperNames` (below), shared with Quit Steam's game guard.
        // SPLIT ON BOTH SEPARATORS. Wine reports `comm` as a WINDOWS path —
        // `C:\windows\system32\services.exe` — so splitting on "/" alone leaves the whole string,
        // the allowlist above never matches, and every Wine helper counts as a running game.
        // Verified live: 6 of 7 helpers misclassified, only the bare `start.exe` matched.
        //
        // That made this return true for hours after any Wine use (services/winedevice/plugplay
        // outlive their prefix), which silently disabled everything gated on it: the stale
        // menu-bar sweep never ran, and the engine switch always refused with "Quit Steam and any
        // running game first".
        return result.stdout.split(separator: "\n").contains { line in
            let name = String(line).split(whereSeparator: { $0 == "/" || $0 == "\\" }).last
                .map { String($0).lowercased() } ?? ""
            return name.hasSuffix(".exe") && !Self.isWineHelper(name)
        }
    }

    /// Wine's own background programs and Steam's: never "a game". Steam's are added from
    /// `GameScanner.steamOwnExecutables` so its installer counts as Steam too — while SteamSetup.exe
    /// ran, a game seemed to be open and Quit Steam refused to close anything.
    nonisolated static let wineHelperNames: Set<String> = Set([
        "steam.exe", "explorer.exe", "services.exe", "winedevice.exe", "svchost.exe", "rpcss.exe",
        "plugplay.exe", "steamwebhelper.exe", "conhost.exe", "wineboot.exe", "start.exe", "tabtip.exe",
        "steamsysinfo.exe", "steamerrorreporter64.exe", "steamservice.exe", "steamerrorreporter.exe",
        "gameoverlayui.exe", "gameoverlayui64.exe", "winemenubuilder.exe", "wineconsole.exe",
        "rundll32.exe",
    ]).union(GameScanner.steamOwnExecutables)

    /// Whether a process might be Wine's, before `lsof` confirms it has the prefix open. Windows
    /// paths and Wine's own binaries, and also any command that points INTO the prefix or runs a
    /// Windows `.exe`: a Steam whose wineserver died shows the macOS path to steam.exe, and the old
    /// "C:… or wine" test skipped it, so Quit Steam left a friend's frozen updater window for good
    /// (reproduced 2026-12-17 by killing a scratch Steam's wineserver).
    nonisolated static func mightBeWineProcess(command: String, prefixPath: String) -> Bool {
        let lower = command.lowercased()
        return lower.hasPrefix("c:") || command.contains("wineserver") || command.hasSuffix("/wine")
            || command.contains("/wine ") || command.contains(prefixPath)
            || lower.hasSuffix(".exe") || lower.contains(".exe ")
    }

    /// True for a Wine or Steam helper, given a process name or a Windows/macOS path.
    nonisolated static func isWineHelper(_ comm: String) -> Bool {
        let name = comm.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? comm
        return wineHelperNames.contains(name.lowercased())
    }

    /// The bottles to quit Steam in besides `excluding`: one per prefix in `steamPrefixes` that a
    /// bottle owns. Prefixes compare case-insensitively (`PrefixSharing.key`), as APFS does; a
    /// prefix no bottle owns is someone else's Wine and is left alone.
    nonisolated static func bottlesToQuit(steamPrefixes: [String], in bottles: [Bottle],
                                          excluding: Bottle) -> [Bottle] {
        let skip = PrefixSharing.key(for: excluding.url)
        var seen = Set<String>()
        return steamPrefixes.compactMap { path in
            let key = PrefixSharing.key(for: URL(fileURLWithPath: path, isDirectory: true))
            guard key != skip, seen.insert(key).inserted else { return nil }
            return bottles.first { PrefixSharing.key(for: $0.url) == key }
        }
    }

    // MARK: Console plumbing

    /// Internal rather than private: menu commands have nowhere inline to show a result, so they
    /// report through this. Keeping it private is what left ⇧⌘R and Import CrossOver silent.
    @discardableResult
    func openConsole(title: String) -> TaskConsole {
        let console = TaskConsole(title: title)
        activeConsole = console
        return console
    }

    /// Stream a single long-lived Wine process into a fresh console.
    private func launch(title: String, bottle: Bottle, arguments: [String]) {
        guard let installation = installation(for: bottle) else {
            let console = openConsole(title: title)
            console.append("No Wine installation available. Add one in Setup.")
            console.finish()
            return
        }
        let env = Wine.environment(for: bottle, using: installation)
        let console = openConsole(title: title)
        console.append("$ wine \(arguments.joined(separator: " "))")
        console.handle = try? Shell.stream(
            installation.loader,
            arguments: arguments,
            environment: env,
            onOutput: { console.append($0) },
            onExit: { code in console.finish(code) }
        )
    }

    // MARK: Persistence

    /// Set when `loadBottles` had to salvage — i.e. `bottles.json` did not decode as a whole and
    /// at least one entry was dropped rather than merely reordered. nil the rest of the time.
    ///
    /// F3 (bug-sweep, 2026-08-22): this recovery path existed and worked, but said so only via
    /// `NSLog` — invisible to anyone not attached to Console.app. Every one of the 5 times this has
    /// fired on this machine to date dropped only test fixtures, never a real bottle, so there is
    /// no live damage this is recovering FROM here — but the failure mode is real (see the doc
    /// comment on `loadBottles`: a single unknown-shape entry used to drop the WHOLE list, and the
    /// very next save would have overwritten the original file with the empty result). The banner
    /// is for the case that has not happened yet on this machine, not evidence that it has.
    @Published var bottleSalvageWarning: String?

    /// F13 (bug-sweep) — surfaces a failed `saveBottles()` write, which used to be NSLog-only
    /// despite that function's own doc comment saying failures shouldn't be silent.
    @Published var lastSaveFailure: String?

    /// Load the bottle index, surviving a single corrupt or out-of-date entry.
    ///
    /// The naive version — decode `[Bottle]` and silently give up — turns a recoverable problem
    /// into permanent data loss. Decoding is all-or-nothing, so ONE bottle carrying an unknown
    /// shape drops the whole list; `bottles` stays empty; the app shows first-run setup as though
    /// nothing were installed; and then the next `saveBottles()` (creating a bottle, or changing
    /// any setting) writes that empty array straight over the file. The user's bottles are gone.
    ///
    /// That very nearly happened on 2026-07-27, when adding a non-optional property made every
    /// previously-saved bottle undecodable.
    ///
    /// So: try the whole array, and on failure fall back to decoding entry by entry, keeping
    /// whatever survives — and back the original file up untouched before anything can overwrite
    /// it.
    private func loadBottles() {
        guard let data = try? Data(contentsOf: Paths.bottlesIndex) else { return }
        let decoder = JSONDecoder()

        if let decoded = try? decoder.decode([Bottle].self, from: data) {
            bottles = decoded
            selectedBottleID = bottles.first?.id
            return
        }

        // Preserve the file BEFORE any save can clobber it. This is the only copy of the user's
        // bottle list, and it is still intact on disk at this point.
        let backup = Paths.appSupport
            .appendingPathComponent("bottles.corrupt-\(Int(Date().timeIntervalSince1970)).json")
        try? data.write(to: backup)

        // Per-entry salvage: re-encode each element on its own and decode it in isolation.
        //
        // F12 (bug-sweep): this guard used to `return` bare on failure — reached when the file
        // isn't valid JSON at all (truncated by a force-quit or full disk) or decodes to something
        // other than a top-level array. The backup above is still written, so nothing is lost, but
        // `bottles` stays empty, the user lands on first-run setup with no explanation, and the
        // very NEXT `saveBottles()` call overwrites the corrupt file with `[]` — silently, since
        // nothing here ever told anyone the original was unreadable. That's the exact scenario this
        // function's own salvage path exists to prevent; it just didn't cover this specific exit.
        guard let raw = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            NSLog("Decanter: bottles.json unreadable (not a JSON array) — nothing to salvage. Original saved to \(backup.lastPathComponent)")
            let message = FailureCode.salvage.tag(
                "Your bottle list couldn't be read at all and had to be reset. "
                + "Nothing was deleted — the original file was saved as \(backup.lastPathComponent) "
                + "in ~/Library/Application Support/Decanter before anything was changed.")
            // Same deferral as the partial-salvage case below — `loadBottles` runs inside
            // `AppModel.init()`, before ContentView exists to observe the false→true transition.
            DispatchQueue.main.async { self.bottleSalvageWarning = message }
            return
        }
        var salvaged: [Bottle] = []
        for element in raw {
            guard let itemData = try? JSONSerialization.data(withJSONObject: element),
                  let bottle = try? decoder.decode(Bottle.self, from: itemData) else { continue }
            salvaged.append(bottle)
        }
        bottles = salvaged
        selectedBottleID = bottles.first?.id
        let dropped = raw.count - salvaged.count
        NSLog("Decanter: bottles.json partially unreadable — salvaged \(salvaged.count) of \(raw.count). Original saved to \(backup.lastPathComponent)")
        // User-visible counterpart to the NSLog above — that line is invisible to anyone not
        // attached to Console.app, which is how this went unnoticed as a gap rather than a bug:
        // the mechanism worked, nobody could see it working. Names the backup file explicitly so
        // whoever sees this (the user, or an AI helper following DEBUGGING-GUIDE.md) can find and
        // inspect exactly what didn't make it, rather than being told only a count.
        //
        // ⚠️ MUST BE DEFERRED TO THE NEXT RUN LOOP TICK, not set synchronously here. `loadBottles`
        // runs inside `AppModel.init()`, which completes BEFORE SwiftUI ever constructs
        // `ContentView` — so setting the property directly makes `bottleSalvageWarning` already
        // `true` on ContentView's very FIRST render. `.alert(isPresented:)` needs an OBSERVED
        // false→true transition while the view is live; a binding that starts true never fires
        // it. REPRODUCED LIVE: injected a malformed entry, confirmed via the corrupt-*.json
        // timestamp and the in-memory bottle count that salvage genuinely ran — and no alert ever
        // appeared. `DispatchQueue.main.async` pushes the write to the tick after `init()`
        // returns, by which point ContentView exists and is observing, so the transition is real.
        if dropped > 0 {
            let message = FailureCode.salvage.tag(
                "\(dropped) bottle\(dropped == 1 ? "" : "s") couldn't be read "
                + "and \(dropped == 1 ? "was" : "were") skipped. Nothing was deleted — the original "
                + "file was saved as \(backup.lastPathComponent) in "
                + "~/Library/Application Support/Decanter before anything was changed.")
            DispatchQueue.main.async { self.bottleSalvageWarning = message }
        }
    }

    /// Persist the bottle index atomically.
    ///
    /// `.atomic` writes to a temporary file and renames it into place, so the index is either the
    /// old contents or the new ones and never a half-written mixture. The plain `write(to:)` this
    /// replaced could leave a truncated file if the app was force-quit, crashed, or hit a full
    /// disk mid-write — producing exactly the corruption `loadBottles` now has to salvage.
    ///
    /// Failures are logged rather than swallowed: silently not saving looks identical to saving,
    /// and the user only discovers it after losing work.
    ///
    /// F13 (bug-sweep): that sentence above described intent, not what the code did — the NSLog
    /// below was the only signal, invisible outside Console.app. Same gap F12 just closed for
    /// salvage, still open on save until now. `lastSaveFailure` reuses the exact plumbing built for
    /// `bottleSalvageWarning`/`lastLaunchFailure`: called from a normal (already-main-actor) code
    /// path, not `init()`, so it needs no dispatch deferral.
    private func saveBottles() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(bottles)
            try data.write(to: Paths.bottlesIndex, options: .atomic)
        } catch {
            NSLog("Decanter: FAILED to save bottles.json — \(error.localizedDescription)")
            lastSaveFailure = FailureCode.save.tag(
                "Your changes couldn't be saved: \(error.localizedDescription). "
                + "Check that ~/Library/Application Support/Decanter is writable and has free "
                + "space, then try again.")
        }
    }

    private func persistExtraDirectories() {
        let paths = extraWineDirectories.map(\.path)
        Paths.settings.set(paths, forKey: Keys.extraDirectories)
    }

    private func loadExtraDirectories() {
        let paths = Paths.settings.stringArray(forKey: Keys.extraDirectories) ?? []
        extraWineDirectories = paths.map { URL(fileURLWithPath: $0) }
    }
}
