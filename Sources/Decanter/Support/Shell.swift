import Foundation

/// Outcome of running a command to completion.
struct CommandResult {
    let exitCode: Int32
    let stdout: String
    let stderr: String
    var succeeded: Bool { exitCode == 0 }
}

/// A live, cancellable handle to a running process.
final class ProcessHandle {
    private let process: Process
    init(_ process: Process) { self.process = process }
    var isRunning: Bool { process.isRunning }
    func terminate() { if process.isRunning { process.terminate() } }
}

/// One output pipe of a command, and what has come out of it.
///
/// A Windows command starts background helpers (services.exe, explorer.exe…) that inherit the pipe and
/// hold it open for about 3 s after the command is done, or for hours if Steam joins them. So "read
/// until the pipe closes" waits for THEM. That is how each registry write came to take 3.5 s too long.
/// `finish` takes only what is in the pipe already, which is everything a finished process wrote. The
/// helpers can go on writing: it is read and dropped until they close their end.
private final class OutputPipe {
    let pipe = Pipe()
    private let queue = DispatchQueue(label: "com.decanter.shell.output")
    private let source: DispatchSourceRead
    private var collected = Data()
    private var isFinished = false

    /// A pipe holds at most 64 KB, so this is more than a finished process can have left in it. It
    /// stops `finish` from reading for ever when a helper writes without end.
    private static let mostLeftInPipe = 1 << 18
    private static let chunk = 1 << 16

    init() {
        let handle = pipe.fileHandleForReading
        let descriptor = handle.fileDescriptor
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        // Strong on purpose: this object lives until the last writer closes the pipe.
        source.setEventHandler { _ = self.readChunk() }
        source.setCancelHandler { try? handle.close() }
        source.resume()
    }

    /// Everything the command wrote. Call it once its process has ended.
    func finish() -> String {
        queue.sync {
            var left = Self.mostLeftInPipe
            while left > 0 {
                let count = readChunk()
                if count <= 0 { break }
                left -= count
            }
            isFinished = true
            defer { collected = Data() }
            return String(decoding: collected, as: UTF8.self)
        }
    }

    /// The command never started, so nobody will close the pipe.
    func abandon() { source.cancel() }

    private func readChunk() -> Int {
        guard !source.isCancelled else { return 0 }
        var buffer = [UInt8](repeating: 0, count: Self.chunk)
        var count = 0
        repeat {
            count = read(Int32(source.handle), &buffer, buffer.count)
        } while count < 0 && errno == EINTR
        if count > 0, !isFinished { collected.append(contentsOf: buffer[0..<count]) }
        if count == 0 || (count < 0 && errno != EAGAIN) { source.cancel() }
        return count
    }
}

/// Thread-safe "resume this continuation exactly once" gate, same shape as `OutputPipe`'s queue.
///
/// The deadline task and the natural `terminationHandler` in `Shell.run` can BOTH try to resume
/// the same checked continuation — killing a process still ends in a real exit, which fires
/// `terminationHandler` after the deadline task has already resumed with a timeout error.
/// Resuming a checked continuation twice is a crash, not a warning. A plain captured `var` here
/// would also trip Swift 6's strict-concurrency check, since it'd be mutated from two concurrent
/// closures — wrapping it in a class with its own lock sidesteps both problems at once.
private final class ResumeGuard {
    private let lock = NSLock()
    private var done = false
    /// True the first time this is called; false on every call after.
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

/// Thrown by `Shell.run` when a process outlives its deadline.
struct ShellTimeoutError: LocalizedError {
    let command: String
    let seconds: TimeInterval
    var errorDescription: String? {
        "\(command) didn't exit within \(Int(seconds))s and was killed."
    }
}

/// Thin wrapper around `Process` for launching Wine and related tools.
enum Shell {

    /// Default grace period between SIGTERM and SIGKILL once a command outlives `timeout`.
    static let defaultKillGrace: TimeInterval = 3

    /// Run a command to completion, capturing all output. Suitable for short commands.
    ///
    /// F16 (bug-sweep): this used to have no timeout at all — its only resume path was
    /// `process.terminationHandler`, so a process that never exits hung the awaiting `Task`
    /// forever. Wedged Wine processes are a documented, recurring condition in this project (see
    /// F7), not a hypothetical: with 23 call sites across the app, one wedged `wine reg query`
    /// could freeze whatever UI action triggered it, indefinitely, with no way out but a force-quit.
    /// `timeout` defaults to something generous for a quick wine subprocess; call sites that
    /// legitimately run longer (tar extraction, the Steam installer) pass an explicit override.
    /// `killGrace` is injectable purely so tests can exercise the SIGKILL path and the near-deadline
    /// race without actually waiting out the production grace period — production call sites should
    /// never need to pass it.
    @discardableResult
    static func run(
        _ executable: URL,
        arguments: [String],
        environment: [String: String]? = nil,
        currentDirectory: URL? = nil,
        timeout: TimeInterval = 30,
        killGrace: TimeInterval = defaultKillGrace
    ) async throws -> CommandResult {
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            if let environment { process.environment = environment }
            if let currentDirectory { process.currentDirectoryURL = currentDirectory }

            let out = OutputPipe()
            let err = OutputPipe()
            process.standardOutput = out.pipe
            process.standardError = err.pipe

            let resumeGuard = ResumeGuard()

            process.terminationHandler = { proc in
                let result = CommandResult(exitCode: proc.terminationStatus,
                                           stdout: out.finish(), stderr: err.finish())
                guard resumeGuard.claim() else { return }
                continuation.resume(returning: result)
            }

            do {
                try process.run()
            } catch {
                out.abandon()
                err.abandon()
                guard resumeGuard.claim() else { return }
                continuation.resume(throwing: error)
                return
            }

            let pid = process.processIdentifier
            let commandName = executable.lastPathComponent
            Task {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard process.isRunning else { return }
                // Claim the continuation BEFORE sending any signal, not after killing. A process
                // that dies promptly from SIGTERM (plain `sleep`, unlike something that traps it)
                // can otherwise let the natural `terminationHandler` race ahead of this task's own
                // grace-period sleep and resolve the continuation as a "successful" signal-killed
                // CommandResult instead of a clear timeout error — found by the near-deadline test
                // in ShellTests.swift, not assumed.
                guard resumeGuard.claim() else { return }
                process.terminate()                              // SIGTERM — ask nicely first
                try? await Task.sleep(nanoseconds: UInt64(killGrace * 1_000_000_000))
                if process.isRunning { kill(pid, SIGKILL) }       // it didn't listen
                continuation.resume(throwing: ShellTimeoutError(command: commandName, seconds: timeout))
            }
        }
    }

    /// Launch a long-running command, streaming combined output line-chunks back on the
    /// main queue. Returns immediately with a handle you can use to terminate the process.
    @discardableResult
    static func stream(
        _ executable: URL,
        arguments: [String],
        environment: [String: String]? = nil,
        currentDirectory: URL? = nil,
        onOutput: @escaping (String) -> Void,
        onExit: @escaping (Int32) -> Void
    ) throws -> ProcessHandle {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let environment { process.environment = environment }
        if let currentDirectory { process.currentDirectoryURL = currentDirectory }

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            let text = String(decoding: data, as: UTF8.self)
            DispatchQueue.main.async { onOutput(text) }
        }

        process.terminationHandler = { proc in
            pipe.fileHandleForReading.readabilityHandler = nil
            let code = proc.terminationStatus
            DispatchQueue.main.async { onExit(code) }
        }

        try process.run()
        return ProcessHandle(process)
    }
}
