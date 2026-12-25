import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Writes timestamped debug lines to ~/.llm-monitor/debug.log
/// Automatically rotates when the file exceeds 1 MB.
///
/// More than one process writes this file: the menubar app or the headless
/// daemon, plus any one-shot CLI run beside it (`tokens sync`, `accounts
/// push`, `codex list`). Nothing arbitrates between them, so the file itself
/// is what keeps every line (#487):
///
/// - The log is opened `O_WRONLY | O_APPEND | O_CREAT` — never `O_TRUNC` —
///   and each line is one `write(2)`. The line lands after whatever another
///   process has written so far, where a descriptor opened once and used at
///   its own offset wrote over it. `O_CREAT` opens-or-creates in one step, so
///   two processes recreating the log after a rotation share one file rather
///   than replacing each other's.
/// - Rotation is decided from the open file's actual size, under a `flock(2)`
///   on that very file — the one inode every process still holding the
///   oversized log open can lock. The first process to take the lock
///   rotates; every other one then finds the path no longer names the file
///   it locked and adopts the new log instead of rotating again, which would
///   replace the large backup with the nearly empty file just created.
/// - Before the line is written the path's device and inode are compared
///   with the open descriptor's, and the log is reopened when they differ:
///   another process rotated it (renamed it to `debug.log.1`), replaced it
///   or deleted it, and only the rotating process used to reopen its
///   descriptor — every other kept appending to the backup. The comparison
///   is made just before the write, so a line already past it when another
///   process rotates lands in the backup: whole, and still on disk.
///
/// `@unchecked Sendable`: the descriptor is only ever touched from the
/// private serial `queue`, which is this process's sole writer; other
/// processes have their own instance and the file is all they share.
/// `echoToStdout` is set once at process startup (see `HeadlessRunner`)
/// before any concurrent logging begins, and after that is read-only from
/// `log(_:category:level:)`.
final class FileLogger: @unchecked Sendable {
    static let shared = FileLogger()

    /// The log is rotated once it is larger than this.
    static let defaultMaxBytes: UInt64 = 1_048_576 // 1 MB

    /// How the log is opened: every line goes to the file's current end, and
    /// an existing log is opened rather than truncated or replaced.
    static let appendFlags: Int32 = O_WRONLY | O_APPEND | O_CREAT

    /// When true (headless mode), every line is also printed to stdout so
    /// journald/docker logs capture it alongside the debug.log file.
    var echoToStdout = false

    private let queue = DispatchQueue(label: "com.llm-monitor.file-logger")
    private let maxBytes: UInt64
    private let logPath: String
    private let openFlags: Int32
    /// -1 when the log could not be opened: the line is dropped and the next
    /// one tries again.
    private var descriptor: Int32

    private convenience init() {
        self.init(logPath: AppPaths.path("debug.log"))
    }

    /// A logger on `logPath`. `openFlags` exists so a test can open the log
    /// read-only and prove a failed write drops the line instead of ending
    /// the process (#487); production always passes `appendFlags`.
    init(logPath: String,
         maxBytes: UInt64 = FileLogger.defaultMaxBytes,
         openFlags: Int32 = FileLogger.appendFlags) {
        self.logPath = logPath
        self.maxBytes = maxBytes
        self.openFlags = openFlags
        descriptor = -1
        try? FileManager.default.createDirectory(
            atPath: (logPath as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true)
        descriptor = openLog()
    }

    deinit {
        closeLog()
    }

    // MARK: - Public API

    func log(_ message: String, category: String = "App", level: Level = .info) {
        let ts = Self.formatter.string(from: Date())
        let line = "\(ts) [\(level.rawValue)] [\(category)] \(message)\n"
        if echoToStdout {
            print(line, terminator: "")
            // Flush every open output stream rather than naming `stdout`
            // directly: Linux's Glibc overlay (unlike Darwin's) doesn't mark
            // that C global Sendable, so referencing it at all is flagged
            // under Swift 6 mode. `fflush(nil)` is the portable equivalent
            // for the "make sure this just-printed line reaches
            // journald/docker logs immediately" intent here.
            fflush(nil)
        }
        queue.async { [weak self] in
            self?.writeLine(line)
        }
    }

    func info(_ message: String, category: String = "App") {
        log(message, category: category, level: .info)
    }

    func warning(_ message: String, category: String = "App") {
        log(message, category: category, level: .warn)
    }

    func error(_ message: String, category: String = "App") {
        log(message, category: category, level: .error)
    }

    /// Blocks until every write enqueued before this call has been written to
    /// disk. Writes happen on the private serial `queue`, so a no-op task
    /// submitted to that same queue only returns once everything ahead of it
    /// has run.
    ///
    /// Test-only synchronization seam (see `SelfTest.testCodexSnapshotOfflinePathWritesNoLog`,
    /// #116): proves a code path enqueued *no* write by flushing, then
    /// comparing file size, without racing the background queue or padding
    /// the user's real `debug.log` with a marker line just to observe it.
    func sync() {
        queue.sync {}
    }

    enum Level: String {
        case info = "INFO"
        case warn = "WARN"
        case error = "ERROR"
    }

    // MARK: - Internal

    private func writeLine(_ line: String) {
        guard let bytes = line.data(using: .utf8) else { return }
        rotateIfOversized()
        reopenIfReplaced()
        writeAll(bytes)
    }

    /// Reopens the log when `logPath` no longer names the open file. Another
    /// process may have replaced or deleted it since it was opened, and this
    /// process would otherwise keep writing to whatever it held open.
    private func reopenIfReplaced() {
        guard descriptor >= 0,
              let namedInfo = Self.statPath(logPath),
              let openInfo = Self.statDescriptor(descriptor),
              Self.sameFile(namedInfo, openInfo) else {
            closeLog()
            descriptor = openLog()
            return
        }
    }

    /// Renames the log to `<logPath>.1` once it is larger than `maxBytes`.
    ///
    /// The lock is taken on the oversized file itself, and the decision is
    /// made again under it: a process that waited for the lock may find the
    /// file it holds was rotated meanwhile, and a process that did not write
    /// for a while may be holding a file another one rotated in that time.
    /// Either way it only adopts the new log.
    /// The lock is advisory and best effort — on a filesystem without `flock`
    /// the rotation still happens, without the exclusion.
    private func rotateIfOversized() {
        guard descriptor >= 0,
              let openInfo = Self.statDescriptor(descriptor),
              UInt64(max(openInfo.st_size, 0)) > maxBytes else { return }

        let locked = descriptor
        _ = flock(locked, LOCK_EX)
        let stillNamed = Self.statPath(logPath).map { Self.sameFile($0, openInfo) } ?? false
        let rotated = stillNamed && rename(logPath, logPath + ".1") == 0
        flock(locked, LOCK_UN)

        guard rotated || !stillNamed else { return }
        // The open file is no longer the log, whether this process rotated
        // it or another did: adopt whatever is at the path now, creating it
        // when the other process has not got there yet.
        closeLog()
        descriptor = openLog()
    }

    /// One `write(2)` for the whole line, which `O_APPEND` places after
    /// everything written so far. A short write or `EINTR` resumes with the
    /// remainder; any other failure drops it, because a line of debug logging
    /// must never end the process.
    private func writeAll(_ bytes: Data) {
        let fd = descriptor
        guard fd >= 0, !bytes.isEmpty else { return }
        bytes.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            var written = 0
            while written < buffer.count {
                let count = write(fd, buffer.baseAddress! + written, buffer.count - written)
                if count > 0 {
                    written += count
                    continue
                }
                guard count < 0 && errno == EINTR else { return }
            }
        }
    }

    private func openLog() -> Int32 {
        // O_CLOEXEC: a child we spawn (ssh, codex, docker) must not inherit
        // the descriptor. An inherited copy keeps the rotated file open — and
        // the rotation lock with it — after this process has let go of it.
        open(logPath, openFlags | O_CLOEXEC, 0o644)
    }

    private func closeLog() {
        guard descriptor >= 0 else { return }
        close(descriptor)
        descriptor = -1
    }

    private static func statPath(_ path: String) -> stat? {
        var info = stat()
        return stat(path, &info) == 0 ? info : nil
    }

    private static func statDescriptor(_ fd: Int32) -> stat? {
        var info = stat()
        return fstat(fd, &info) == 0 ? info : nil
    }

    private static func sameFile(_ lhs: stat, _ rhs: stat) -> Bool {
        lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino
    }

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()
}
