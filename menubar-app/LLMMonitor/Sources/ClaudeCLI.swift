import Foundation

/// `llm-monitor claude sync` — map rolled Claude tokens from the token
/// directories (`ClaudeTokenFiles`) onto their accounts, right now, instead of
/// waiting for the app's next poll tick. The same code path the app and the
/// headless daemon run. Prints file names, emails, and org-id prefixes;
/// **never a token**.
///
/// `llm-monitor claude env reconcile` — give an `accounts.env` /
/// `accounts.local.env` entry that missed a rotation the seat's current key.
/// Prints file names, indices, emails and account IDs; **never a token**.
///
/// @MainActor for the same reason as `CodexCLI`: the whole CLI runs to
/// completion on the process's initial thread via `dispatchMain()`.
@MainActor
enum ClaudeCLI {
    static func main(_ args: [String]) -> Never {
        if args.first == "resets" { resetsMain(Array(args.dropFirst())) }
        if args.first == "env" { envMain(Array(args.dropFirst())) }
        guard args.first == "sync" else {
            if let first = args.first, !["--help", "-h", "help"].contains(first) {
                FileHandle.standardError.write(Data("Unknown 'claude' subcommand '\(first)'\n\n".utf8))
                printUsage()
                exit(2)
            }
            printUsage()
            exit(args.isEmpty ? 2 : 0)
        }
        var dbPath: String?
        var dirs: [String] = []
        let rest = Array(args.dropFirst())
        var i = 0
        while i < rest.count {
            switch CLIArgs.matchCommon(rest, i) {
            case .db(let value):
                dbPath = value
                i += 1
            case .help:
                printUsage()
                exit(0)
            case .notMatched:
                guard rest[i] == "--dir" else { CLIArgs.fail("Unknown option '\(rest[i])' (see --help)") }
                dirs.append((CLIArgs.requireValue(rest, i, option: "--dir") as NSString).expandingTildeInPath)
                i += 1
            }
            i += 1
        }
        let directories = dirs.isEmpty ? ClaudeTokenFiles.directories() : dirs
        let files = ClaudeTokenFiles.scan(directories: directories)
        // `abbreviatingWithTildeInPath` is macOS-only; a home path names a user,
        // so it is collapsed to `~` either way.
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        func tilde(_ p: String) -> String { p.hasPrefix(home) ? "~" + p.dropFirst(home.count) : p }
        print("Token directories: \(directories.map(tilde).joined(separator: ", "))")
        print("Token files found: \(files.count)")

        let storePath = dbPath
        let store = UsageStore(dbPath: storePath)
        store.ensureDatabase()
        let poller = OAuthPoller(dbPath: storePath)

        Task {
            let results = await poller.syncClaudeTokenFiles(directories: directories)
            if results.isEmpty {
                print("Every token file is already current. Nothing to do.")
            }
            for r in results {
                let detail = r.error ?? r.warning
                print("  \(r.success ? "ok  " : "FAIL") \(r.email)\(detail.map { " — \($0)" } ?? "")")
            }
            let failed = results.filter { !$0.success }.count
            print("Synced \(results.count - failed)/\(results.count) changed token file(s).")
            exportRanking(storePath)
            exit(failed == 0 ? 0 : 1)
        }
        dispatchMain()
    }

    /// `llm-monitor claude env reconcile --account <id|email> [--file <name> --index <N>] [--dir <path>]... [--db <path>]`
    /// (#420). Offline: the key it writes is the one the last sync stored.
    private static func envMain(_ args: [String]) -> Never {
        guard args.first == "reconcile" else {
            if args.first == "--help" || args.first == "-h" { printUsage(); exit(0) }
            if let first = args.first {
                FileHandle.standardError.write(Data("Unknown 'claude env' subcommand '\(first)'\n\n".utf8))
            }
            printUsage()
            exit(2)
        }
        var dbPath: String?
        var dirs: [String] = []
        var account: String?
        var file: String?
        var index: String?
        let rest = Array(args.dropFirst())
        var i = 0
        while i < rest.count {
            switch CLIArgs.matchCommon(rest, i) {
            case .db(let value):
                dbPath = value
                i += 1
            case .help:
                printUsage()
                exit(0)
            case .notMatched:
                switch rest[i] {
                case "--account":
                    account = CLIArgs.requireValue(rest, i, option: "--account")
                    i += 1
                case "--file":
                    file = CLIArgs.requireValue(rest, i, option: "--file")
                    i += 1
                case "--index":
                    index = CLIArgs.requireValue(rest, i, option: "--index")
                    i += 1
                case "--dir":
                    dirs.append((CLIArgs.requireValue(rest, i, option: "--dir") as NSString).expandingTildeInPath)
                    i += 1
                default:
                    CLIArgs.fail("Unknown option '\(rest[i])' (see --help)")
                }
            }
            i += 1
        }
        guard let account = account else { CLIArgs.fail("claude env reconcile needs --account <id|email>") }
        // A selection names one entry, and the same index can occur in both
        // files, so the file and the index come together or not at all.
        var selection: ClaudeTokenFiles.EnvEntryRef?
        switch (file, index) {
        case (nil, nil):
            break
        case (let file?, let index?):
            guard ClaudeTokenFiles.EnvEntryRef.files.contains(file) else {
                CLIArgs.fail("--file must be accounts.env or accounts.local.env")
            }
            guard ClaudeTokenFiles.isEnvIndex(index) else {
                CLIArgs.fail("--index must be the entry's number as written in the file, e.g. 3")
            }
            selection = ClaudeTokenFiles.EnvEntryRef(file: file, index: index)
        default:
            CLIArgs.fail("--file and --index select one entry; pass both or neither")
        }

        let report: OAuthPoller.RecoveryReport
        do {
            report = try OAuthPoller(dbPath: dbPath).reconcileClaudeEnvEntry(
                matching: account, selection: selection,
                directories: dirs.isEmpty ? ClaudeTokenFiles.directories() : dirs)
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
        if !report.unresolved.isEmpty {
            let entries = report.unresolved.map(\.label).joined(separator: ", ")
            let message = "Unresolved entries for \(report.email): \(entries). Nothing changed. "
                + "Select one with --file <name> --index <N>."
            FileHandle.standardError.write(Data((message + "\n").utf8))
            exit(1)
        }
        for entry in report.recovered {
            print("Recovered \(entry.label) for \(report.email).")
        }
        for entry in report.current where report.recovered.isEmpty {
            print("\(entry.label) already holds the current key for \(report.email). Nothing to do.")
        }
        if report.recovered.isEmpty && report.current.isEmpty {
            print("No Anthropic entry for \(report.email) needs recovery. Nothing to do.")
        }
        exit(0)
    }

    /// `llm-monitor claude resets import --account <id|email> [--db] <file|->`
    /// (#285). Offline and read-only: parses a pasted `cedar_ember` body and
    /// stores the latest reading; never fetches, spends, or stores identity.
    private static func resetsMain(_ args: [String]) -> Never {
        guard args.first == "import" else {
            if args.first == "--help" || args.first == "-h" { printUsage(); exit(0) }
            CLIArgs.fail("Usage: llm-monitor claude resets import --account <id|email> [--db <path>] <file|->")
        }
        var dbPath: String?
        var account: String?
        var input: String?
        let rest = Array(args.dropFirst())
        var i = 0
        while i < rest.count {
            switch CLIArgs.matchCommon(rest, i) {
            case .db(let value):
                dbPath = value
                i += 1
            case .help:
                printUsage()
                exit(0)
            case .notMatched:
                if rest[i] == "--account" {
                    account = CLIArgs.requireValue(rest, i, option: "--account")
                    i += 1
                } else if input == nil, rest[i] == "-" || !rest[i].hasPrefix("-") {
                    input = rest[i]
                } else {
                    CLIArgs.fail("Unknown option '\(rest[i])' (see --help)")
                }
            }
            i += 1
        }
        guard let account = account, let input = input else {
            CLIArgs.fail("claude resets import needs --account <id|email> and a <file|->")
        }
        let data: Data
        if input == "-" {
            data = FileHandle.standardInput.readDataToEndOfFile()
        } else {
            guard let d = FileManager.default.contents(atPath: (input as NSString).expandingTildeInPath) else {
                CLIArgs.fail("Could not read '\(input)'")
            }
            data = d
        }
        let grants: [ClaudeResetCredits.Grant]
        do {
            switch try ClaudeResetCredits.parse(data) {
            case .noResetData:
                FileHandle.standardError.write(Data(
                    "No reset data in the body (cedar_ember is null or absent; fetch with ?cedar_ember=1). Nothing stored.\n".utf8))
                exit(1)
            case .grants(let g):
                grants = g
            }
        } catch ClaudeResetCredits.ParseError.malformedGrants(let malformed) {
            // Refused before the store is opened, so the previous reading and
            // ranking.json stay exactly as the last good import left them.
            CLIArgs.fail("Malformed grant list: \(ClaudeResetCredits.describe(malformed)). "
                + "Every element of grants must be an object. Nothing stored; any previous reading is unchanged.")
        } catch {
            CLIArgs.fail("The input is not a JSON object")
        }
        let resolvedDBPath = dbPath ?? AppPaths.databasePath
        guard FileManager.default.fileExists(atPath: resolvedDBPath) else {
            CLIArgs.fail("No database at \(resolvedDBPath). Launch the app (or run the headless daemon) once first.")
        }
        let store = UsageStore(dbPath: resolvedDBPath)
        store.ensureDatabase()
        do {
            try store.saveClaudeResets(matching: account, grants: grants, observedAt: Date())
        } catch UsageStore.ClaudeResetImportError.accountNotFound {
            CLIArgs.fail("No Claude account matches '\(account)'. Nothing stored.")
        } catch UsageStore.ClaudeResetImportError.ambiguousAccount(let ids) {
            CLIArgs.fail("Multiple Claude accounts match '\(account)'. Use an account ID from \(ids.joined(separator: ", ")).")
        } catch {
            CLIArgs.fail("Could not store the reading.")
        }
        exportRanking(dbPath)
        let held = grants.reduce(0) { $0 + ($1.resetsLeft ?? 0) }
        print("Stored \(grants.count) grant(s), \(held) reset(s) held, for \(account).")
        exit(0)
    }

    private static func exportRanking(_ storePath: String?) {
        if let storePath = storePath {
            let outputPath = URL(fileURLWithPath: storePath)
                .deletingLastPathComponent()
                .appendingPathComponent("ranking.json")
                .path
            RankingExporter.exportNow(dbPath: storePath, outputPath: outputPath)
        } else {
            RankingExporter.exportNow()
        }
    }

    private static func printUsage() {
        print("""
            Usage: llm-monitor claude sync [--dir <path>]... [--db <path>]
                   llm-monitor claude env reconcile --account <id|email> [--file <name> --index <N>] [--dir <path>]... [--db <path>]
                   llm-monitor claude resets import --account <id|email> [--db <path>] <file|->

            sync: map rolled Claude OAuth tokens onto their accounts now. Reads every
            <name>.token in the token directories (default: ~/.claude-oauth, then the
            Loom pool ~/.loom/tokens; override with LLM_MONITOR_CLAUDE_TOKEN_DIRS or
            --dir; LOOM_SHARED_TOKENS_DIR replaces only the pool entry, empty disables
            it). Each changed token is pinged and stored on the account whose org id
            it reports, keeping history; a row stored under the wrong id is re-keyed.
            accounts.env entries for rolled accounts are updated. The app and the
            headless daemon do this automatically on every poll tick.

            env reconcile: give an accounts.env / accounts.local.env entry that missed
            a token rotation the seat's current key, read from the database (no
            network call). Sync rewrites an entry only while it still holds the
            previously stored key. The entry must be an Anthropic entry for the seat's
            email and must not hold another seat's current or retired key. A stored
            401 or organization mismatch prevents recovery. Without --file and
            --index, an entry is recovered only when it is the only entry for that
            email holding an unrecognized key in either file and the seat has
            retired that key; otherwise nothing changes and each is listed as <file>:<index>.

            resets import: store a pasted claude.ai/OAuth usage body's cedar_ember
            limit-reset grants for one account (read-only; the app never fetches or
            spends resets, and keeps no org id or token from the body). A grants
            array holding anything but objects is refused and nothing is stored.

            Options:
              --account <id|email>  The seat to recover (env reconcile, resets import)
              --file <name>         accounts.env or accounts.local.env, with --index
              --index <N>           The entry to recover, with --file
              --dir <path>          Token directory (repeatable; replaces the default list)
              --db <path>           Use this database instead of ~/.llm-monitor/usage.db
                                    (and the accounts.env files beside it)
              -h, --help            Show this help
            """)
    }
}
