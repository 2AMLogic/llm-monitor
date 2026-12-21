import Foundation
// `signal` / `SIGPIPE` / `SIG_IGN` are POSIX, not Foundation:
// Linux's swift-corelibs-foundation does not re-export them, so the platform
// module has to be imported explicitly for the headless build.
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// The two things every `Process` in this package needs to get right, spelled
/// once (#202).
///
/// Both were previously spelled per-call-site — `AccountSyncRemote` installed
/// the SIGPIPE guard lazily "so it covers every caller of `runProcess`", which
/// was true and also beside the point, because `CodexAppServerClient` is not one
/// of those callers and writes to a child's stdin too. And both call sites
/// independently drained their child's pipes with `FileHandle.readabilityHandler`,
/// resting on an EOF contract that **does not hold on Linux** (see `PipeDrain`).
/// Keeping one shared implementation is what stops the next subprocess call site
/// from re-deriving either rule slightly wrong.
///
/// The same goes for finding the binary in the first place: `resolve` is the
/// one lookup every helper tool goes through (`codex`, `loom-daemon`, `docker`,
/// `ssh`), each via a thin wrapper in its own file.
enum SubprocessIO {
    /// Ignore SIGPIPE process-wide, exactly once.
    ///
    /// **Every code path that writes to a child's stdin must call this first.**
    /// A child that exits before reading (ssh failing fast on a refused
    /// connection; `codex` rejecting a CLI argument and exiting 2 — #184's exact
    /// shape) leaves the parent writing into a pipe with no reader, and at
    /// SIGPIPE's default disposition that *kills this process* — exit 141, no
    /// diagnostic, no `debug.log` line, nothing persisted to
    /// `oauth_credentials.last_error`. With the signal ignored the same write
    /// returns EPIPE, which the throwing `write(contentsOf:)` spellings at both
    /// call sites already surface as a catchable Swift error.
    ///
    /// Idempotent and cheap: a `static let` initializer is run-once and
    /// thread-safe, so this is a no-op after the first call.
    static func ignoreSIGPIPE() { _ = sigpipeIgnored }

    /// Where a helper binary is, spelled once for every tool this package
    /// spawns by name (#462). `/usr/bin/env <name>` is deliberately *not*
    /// used: a Finder-launched `.app` inherits launchd's minimal `PATH`
    /// (`/usr/bin:/bin:/usr/sbin:/sbin`), so the tool resolves during
    /// `swift run` and is missing inside the shipped bundle. So, in order:
    ///
    /// 1. `LLM_MONITOR_<overrideName>`, when set to a non-blank value, is the
    ///    answer whenever it is executable and nil otherwise. A broken override
    ///    never falls back to `PATH`: that is a configuration mistake worth
    ///    failing on, not something to paper over.
    /// 2. Each `PATH` entry, then each of `fallbackDirectories`. An empty
    ///    entry is skipped, and one beginning with `~/` is resolved against
    ///    `environment["HOME"]` — and skipped when `HOME` is unset or blank.
    ///
    /// The first executable `<directory>/<name>` wins. Nil when nothing does is
    /// an ordinary state for a host without the tool, never an error.
    static func resolve(
        _ name: String,
        overrideName: String,
        fallbackDirectories: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        if let override = AppPaths.environment(overrideName, in: environment)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
            return FileManager.default.isExecutableFile(atPath: override) ? override : nil
        }
        let pathDirs = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        for directory in pathDirs + fallbackDirectories {
            guard !directory.isEmpty,
                  let expanded = AppPaths.expandingHome(in: directory, environment: environment) else { continue }
            let candidate = (expanded as NSString).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    /// What a finished (or abandoned) child left behind.
    struct Captured: Sendable {
        /// The exit status, or nil when the child was killed at the deadline.
        let status: Int32?
        let stdout: Data
        let stderr: Data
        var succeeded: Bool { status == 0 }
    }

    /// Run one short-lived tool to completion and capture both streams — the
    /// spawn/drain/deadline loop a one-shot helper call needs, spelled once.
    /// `environment`, when given, is the child's whole environment; nil lets
    /// it inherit this process's. `input`, when given, is written to the
    /// child's stdin and the pipe closed; otherwise stdin is `/dev/null`. Nil
    /// only when nothing could be spawned. Suspends on `Task.sleep` rather
    /// than `waitUntilExit()` (which hangs off the main thread), and a child
    /// still running at `timeout` takes SIGTERM then SIGKILL and comes back
    /// with a nil status.
    ///
    /// A descendant can inherit the output pipes and hold them open long after
    /// the child itself is gone. `drainTimeout` bounds the wait for each
    /// stream to close; whatever was read by then is returned (#358).
    static func runCapturing(
        executable: String,
        arguments: [String],
        environment: [String: String]? = nil,
        input: Data? = nil,
        timeout: TimeInterval,
        drainTimeout: TimeInterval = 5
    ) async -> Captured? {
        ignoreSIGPIPE()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        let outPipe = Pipe()
        let errPipe = Pipe()
        let inPipe = input == nil ? nil : Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = inPipe ?? FileHandle.nullDevice
        let outDrain = PipeDrain(outPipe.fileHandleForReading)
        let errDrain = PipeDrain(errPipe.fileHandleForReading)
        do {
            try process.run()
        } catch {
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForWriting.close()
            await outDrain.finishAndClose(timeout: 1)
            await errDrain.finishAndClose(timeout: 1)
            return nil
        }
        if let input = input, let inPipe = inPipe {
            // EPIPE (the child exited without reading) is the child's failure
            // to report through its status, not ours to throw.
            try? inPipe.fileHandleForWriting.write(contentsOf: input)
            try? inPipe.fileHandleForWriting.close()
        }
        var status: Int32?
        let deadline = Date().addingTimeInterval(timeout)
        while status == nil {
            status = childExitStatusIfExited(process)
            if status == nil, Date() >= deadline {
                process.terminate()
                try? await Task.sleep(nanoseconds: 500_000_000)
                if childExitStatusIfExited(process) == nil { kill(process.processIdentifier, SIGKILL) }
                break
            }
            if status == nil { try? await Task.sleep(nanoseconds: 50_000_000) }
        }
        await outDrain.finishAndClose(timeout: drainTimeout)
        await errDrain.finishAndClose(timeout: drainTimeout)
        // An unfinished drain means a descendant still holds the pipe; what
        // was read so far is all there is to report (#234), and taking it
        // must not wait again.
        let stdout = outDrain.waitForEOF(timeout: 0).data
        let stderr = errDrain.waitForEOF(timeout: 0).data
        return Captured(status: status, stdout: stdout, stderr: stderr)
    }

    /// The child's own exit status once it has exited, or nil while it runs.
    ///
    /// On Linux, `Process.isRunning` stays true until every descendant that
    /// inherited the child's launch socket is gone — Foundation reaps only
    /// then — so a child that left one behind looked alive to the timeout
    /// loop, which held the call until the descendant exited (#358). The
    /// child is therefore asked directly: `waitid` with `WNOWAIT` reports the
    /// status without reaping (Foundation still does that, later) and
    /// `WNOHANG` keeps the poll non-blocking. Elsewhere `Process` already
    /// tracks the child itself. A status for a signalled death is the signal
    /// number, which is also what `terminationStatus` reports.
    private static func childExitStatusIfExited(_ process: Process) -> Int32? {
        #if canImport(Glibc)
        var info = siginfo_t()
        let options = WEXITED | WNOWAIT | WNOHANG
        var result = waitid(P_PID, id_t(process.processIdentifier), &info, options)
        while result == -1, errno == EINTR {
            result = waitid(P_PID, id_t(process.processIdentifier), &info, options)
        }
        if result == 0 {
            // glibc exposes `si_pid` and `si_status` only as macros over this
            // union member, which Swift cannot see.
            let child = info._sifields._sigchld
            return child.si_pid == 0 ? nil : child.si_status
        }
        #endif
        // Foundation's own answer: elsewhere it tracks the child itself, and
        // on Linux this is reached only once it has reaped the child.
        return process.isRunning ? nil : process.terminationStatus
    }

    private static let sigpipeIgnored: Bool = {
        signal(SIGPIPE, SIG_IGN)
        return true
    }()
}

/// Reads one child-process pipe to EOF on a dedicated thread.
///
/// **Why not `FileHandle.readabilityHandler`.** Both subprocess call sites used
/// to drain with a readability callback and treat the documented empty-chunk
/// callback as the EOF signal. That contract is not honoured by
/// swift-corelibs-foundation: `readabilityHandler` is backed by a libdispatch
/// read source, and when a child writes and then exits, the kernel makes the
/// data *and* the hangup available in the same epoll wakeup — the source fires
/// once with the bytes, is torn down, and **the terminating zero-byte callback
/// is never delivered**. Reduced to 15 lines and measured in a stock `swift:6.1`
/// container, a child that runs `echo hi >&2; exit 3` loses that callback on
/// roughly two runs in three; a child that writes *nothing* before exiting never
/// loses it, which is exactly why this stayed invisible for so long — the stream
/// that carries no output always completed, and only the one carrying the
/// diagnostic hung.
///
/// The cost of that was not a flaky test but a **permanent hang**: the drain's
/// `waitForEOF()` is an unbounded semaphore wait, so `accounts push` to a host
/// whose `ssh` printed an error and exited wedged the whole fan-out forever
/// (#202 — reproduced on the first iteration of a single-CPU container, on
/// iteration ~160 of an 18-CPU one, and observed on macOS never, which is why CI
/// stayed green while the documented Linux verification path could not run).
///
/// A blocking read on a thread this type owns has no such contract to get wrong:
/// `read()` returning 0 *is* EOF, on every platform, with no event source in
/// between. It is also strictly better for the ordering invariant
/// `CodexLineStream` depends on — one thread reading one fd delivers chunks in
/// byte order by construction, where the callback version depended on Foundation
/// promising serial delivery.
///
/// `@unchecked Sendable` with a named invariant: `buffer` is touched only under
/// `lock`, `handle` is immutable, and `finished` is signalled exactly once by the
/// drain thread.
final class PipeDrain: @unchecked Sendable {
    private let lock = NSLock()
    private let finished = DispatchSemaphore(value: 0)
    private let handle: FileHandle
    private let onChunk: (@Sendable (Data) -> Void)?
    private var buffer = Data()
    private var reachedEOF = false

    /// - Parameters:
    ///   - handle: the *read* end of the pipe. This object keeps it alive for
    ///     the lifetime of the drain thread, so the fd cannot be closed out from
    ///     under a blocked `read()` by a `FileHandle` deinit elsewhere.
    ///   - onChunk: called on the drain thread with each non-empty chunk in
    ///     arrival order, then exactly once with an empty `Data` marking EOF —
    ///     the same shape the readability callback promised, now actually
    ///     guaranteed. Pass `nil` to accumulate instead and read the result from
    ///     `waitForEOF()`.
    init(_ handle: FileHandle, onChunk: (@Sendable (Data) -> Void)? = nil) {
        self.handle = handle
        self.onChunk = onChunk
        let thread = Thread { [self] in drainToEOF() }
        thread.name = "llm-monitor.pipe-drain"
        // Well above what a read loop needs; Foundation's default for a `Thread`
        // varies by platform and a 512 KiB floor keeps that from mattering.
        thread.stackSize = 512 * 1024
        thread.start()
    }

    private func drainToEOF() {
        while true {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            if let onChunk = onChunk {
                onChunk(chunk)
            } else {
                lock.lock()
                buffer.append(chunk)
                lock.unlock()
            }
        }
        onChunk?(Data())
        lock.lock()
        reachedEOF = true
        lock.unlock()
        finished.signal()
    }

    /// True once the drain thread has seen EOF and handed over everything it read.
    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return reachedEOF
    }

    /// Snapshot of everything read so far, without waiting. Complete once
    /// `isFinished`; for a caller that has already observed `isFinished`
    /// (e.g. via `finishAndClose`) this is the full output and costs no
    /// blocking — the main-actor-safe way to capture a short-lived tool's
    /// text where `waitForEOF`'s semaphore wait would pin the thread.
    var dataSoFar: Data {
        lock.lock()
        defer { lock.unlock() }
        return buffer
    }

    /// Blocks the calling thread until the child closed this pipe. Returns
    /// everything read, or empty when a chunk handler consumed it instead.
    ///
    /// Unbounded on purpose at the `accounts push` call site: the child is
    /// always waited on right afterwards, and the *previous* bug was precisely
    /// that this could never return. It now returns as soon as the write end is
    /// gone, which the kernel guarantees once the child exits.
    @discardableResult
    func waitForEOF() -> Data {
        finished.wait()
        lock.lock()
        defer { lock.unlock() }
        return buffer
    }

    /// Bounded, **synchronous** variant of `waitForEOF()`, for a caller that has
    /// a deadline and no `async` context to await `finishAndClose` from.
    ///
    /// Needed because killing a wedged child is not by itself enough to make the
    /// unbounded `waitForEOF()` return: a *grandchild* inherits the same pipe
    /// write ends, so the fd stays open after the direct child is reaped and the
    /// drain never sees EOF. That is exactly the shape of #234's runaway chain —
    /// every level held its parent's pipes — so the one caller with a timeout
    /// (`AccountSyncRemote.runProcess`) must be able to give up on the drain too,
    /// not merely on the child.
    ///
    /// Returns everything read so far either way; `timedOut` says which happened,
    /// so a caller can report "the child was killed and its output is partial"
    /// rather than silently presenting a truncated stream as complete. The fd is
    /// deliberately **not** closed on timeout, for the reason spelled out in
    /// `finishAndClose` below: closing an fd another thread is blocked reading is
    /// undefined behaviour, so a stuck drain keeps ownership of it and the fd is
    /// released when that thread finally returns.
    func waitForEOF(timeout: TimeInterval) -> (data: Data, timedOut: Bool) {
        let timedOut = finished.wait(timeout: .now() + timeout) == .timedOut
        lock.lock()
        defer { lock.unlock() }
        return (buffer, timedOut)
    }

    /// Bounded wait, then release the fd — the teardown form for a caller that
    /// has already killed the child and must not be pinned by a pathological one.
    ///
    /// **The handle is closed only if the drain finished.** Closing an fd that
    /// another thread is blocked reading is undefined behaviour (the number can
    /// be recycled under it), so a timed-out drain keeps ownership and the fd is
    /// released when its thread finally returns and the last reference drops.
    ///
    /// `async` and polling rather than a semaphore wait, for the same reason
    /// `CodexAppServerClient.waitForExit` polls: the caller is a Swift
    /// concurrency-pool thread, and parking one on a blocking wait is what this
    /// package spent an earlier bug learning not to do. In practice the child is
    /// already gone by the first check and this returns without suspending.
    func finishAndClose(timeout: TimeInterval) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !isFinished {
            if Date() >= deadline { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        try? handle.close()
    }
}
