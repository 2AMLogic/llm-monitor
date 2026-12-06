import Foundation

/// Opt-in Codex quota readings for pooled profiles without a Loom session
/// container, taken in a minimal persistent container this app keeps per profile.
///
/// `CodexProfiles` (rollout snapshots) is only as fresh as a profile's last
/// Codex turn, and `LoomAccountsCheck` (the live check) measures only inside a
/// running Loom session container. A host with neither — operator-directed
/// Loom with no daemon, or a daemon whose reconciler could not bring the
/// sessions back after a reboot — therefore reported nothing at all until
/// someone ran Codex again. This closes that gap with one long-lived
/// container per profile:
///
/// ```
/// docker run -d --init --restart unless-stopped \
///   --name llm-monitor-codex-quota-<profile> \
///   -v <profile home>:/codex-home -e CODEX_HOME=/codex-home … <image> sleep infinity
/// ```
///
/// which idles (it runs nothing but `sleep`) and survives app restarts and
/// reboots. Each reading is one
/// `docker exec -i <id> codex -s read-only -a never app-server`, spoken to
/// by the existing `CodexAppServerClient` handshake (`ContainerLaunch`), so
/// the wire handling is the one implementation. `reconcile` manages containers
/// from the initial `docker ps -a` listing and matches an existing container
/// of ours by the reference it was created from, read with
/// `docker container inspect`. The listing's `{{.Image}}` is a display field —
/// `docker ps` renders a digest-pinned reference as a bare short digest unless
/// `--no-trunc` is passed — so it is not what "right image" means. Each probe
/// refreshes that listing before launch and uses the verified container's ID
/// for timeout cleanup.
///
/// **What this changes about ownership, deliberately.** Until now this app
/// never ran `codex` against a profile home, because Loom's session container
/// was the single user of that home's login. This is a second user, bounded
/// by three rules:
///
/// 1. **Loom owns the profile whenever its session container exists.** Even
///    a stopped session can restart and refresh the login. While its name is
///    in `docker ps -a`, leave the profile and any existing quota container alone.
/// 2. **The whole home is mounted, never `auth.json` alone.** Codex replaces
///    `auth.json` by rename and serializes writers on `auth.lock` in the same
///    directory (codex-rs `login/src/auth/storage.rs`). A single-file bind
///    mount cannot be renamed over, so a token refresh inside the container
///    would rotate the refresh token at OpenAI and then fail to save it.
///    Mounting the directory keeps a refresh durable and lock-serialized
///    against any other `codex` using that home.
/// 3. The host reads identity metadata from the profile's auth.json. Only
///    Codex inside the container uses or refreshes the login tokens. The
///    monitor checks the returned account identity before attributing usage.
///
/// Codex does write into the mounted home while it runs (its SQLite state and
/// `models_cache.json`), exactly as a session there would.
///
/// The three guards in the `CodexProfiles` entry of CLAUDE.md are unchanged:
/// `pollOpenAI` still returns to `pollCodexSnapshot` before either ladder
/// rung, `registerCodexHome` still refuses a profile path, and `codex list`
/// still prints the snapshot. This is the fourth `Process()` user on the poll
/// path and is reached only for a snapshot-mode home.
///
/// Every failure — no container runtime, runtime not answering, image not
/// built yet, a probe that errors — leaves the other two sources in charge
/// and never marks an account unhealthy. A profile *name* is logged, never a
/// home path.
///
/// Portable core: no AppKit / SwiftUI / Combine / os.Logger — builds on Linux.
struct CodexQuotaContainer: Sendable {
    // MARK: - Configuration

    /// Creating containers and using a profile's login require an explicit opt-in.
    static func isEnabled(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        environment["LLM_MONITOR_CODEX_QUOTA_CONTAINER"] == "1"
    }

    /// The Codex release baked into the built-in image. Bump it here; the tag
    /// carries it, so a new version builds a new image instead of silently
    /// reusing the old one. Move `codexReleaseSHA256` with it.
    static let codexVersion = "0.171.0"

    /// SHA-256 of the compressed release archive the built-in image downloads
    /// per architecture (`uname -m`), from the release's asset digests. The
    /// image verifies its download against the one for its own architecture
    /// before extracting anything, so a tampered or truncated archive fails
    /// the build instead of running against a live login (#358).
    static let codexReleaseSHA256 = (
        x86_64: "01baa2e47809f8597be5b2f8abd4e4dfe3fb5bcb6e504c2fbaaad97056c15e8d",
        aarch64: "bcf50b836385e51bd2976ab2bbe92b1b08a1cbe37712eb8dbe378aa78d24871c"
    )

    /// The image this app builds for itself when none is configured.
    static var builtInImage: String { "llm-monitor-codex-quota:\(codexVersion)" }

    /// The arguments that build the built-in image from `dockerfile` on
    /// stdin: the Codex version and both release digests as build arguments.
    static let buildArguments = [
        "build", "-q",
        "--build-arg", "CODEX_VERSION=\(codexVersion)",
        "--build-arg", "CODEX_SHA256_X86_64=\(codexReleaseSHA256.x86_64)",
        "--build-arg", "CODEX_SHA256_AARCH64=\(codexReleaseSHA256.aarch64)",
        "-t", builtInImage, "-",
    ]

    /// The image to run and whether this app is responsible for building it.
    /// `LLM_MONITOR_CODEX_QUOTA_IMAGE` names any image with `codex` on its
    /// `PATH`; an override is run as given and never built here.
    static func image(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> (name: String, isBuiltIn: Bool) {
        if let override = AppPaths.environment("CODEX_QUOTA_IMAGE", in: environment)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
            return (override, false)
        }
        return (builtInImage, true)
    }

    /// The built-in image: Alpine, CA certificates, and the static `codex`
    /// release binary for the build host's architecture. Nothing else — no
    /// shell tooling, no workspace, no git. Fed to `docker build -` on stdin,
    /// so there is no build context and nothing on disk to keep in sync.
    /// The build arguments reach `installScript` as environment variables.
    static let dockerfile = """
    FROM alpine:3.20
    ARG CODEX_VERSION
    ARG CODEX_SHA256_X86_64
    ARG CODEX_SHA256_AARCH64
    RUN \(installScript)
    ENTRYPOINT []

    """

    /// The image's one `RUN` step: install the CA certificates, download the
    /// pinned Codex release for the build's architecture, verify the archive
    /// against that architecture's digest, and only then extract it (#358).
    /// On its own so the self-test can run exactly this text.
    static let installScript = """
    set -eu; \\
    arch="$(uname -m)"; \\
    case "$arch" in \\
      aarch64) sha="$CODEX_SHA256_AARCH64" ;; \\
      x86_64) sha="$CODEX_SHA256_X86_64" ;; \\
      *) echo "unsupported architecture: $arch" >&2; exit 1 ;; \\
    esac; \\
    [ -n "$sha" ] || { echo "no release digest pinned for $arch" >&2; exit 1; }; \\
    apk add --no-cache ca-certificates; \\
    work="$(mktemp -d)"; \\
    wget -qO "$work/codex.tar.gz" "https://github.com/openai/codex/releases/download/rust-v${CODEX_VERSION}/codex-${arch}-unknown-linux-musl.tar.gz"; \\
    echo "$sha  $work/codex.tar.gz" > "$work/codex.sha256"; \\
    sha256sum -c "$work/codex.sha256"; \\
    tar -xzf "$work/codex.tar.gz" -C /usr/local/bin; \\
    rm -rf "$work"; \\
    mv "/usr/local/bin/codex-${arch}-unknown-linux-musl" /usr/local/bin/codex; \\
    chmod 0755 /usr/local/bin/codex
    """

    // MARK: - Runtime resolution

    /// Explicit override, and the seam `selftest` points at a stub. Same
    /// reason as `LLM_MONITOR_CODEX_BIN`: a Finder-launched bundle's `PATH`
    /// does not include where Docker installs its CLI.
    static let overrideEnvKey = "LLM_MONITOR_DOCKER_BIN"

    static let fallbackDirectories = [
        "/usr/local/bin",
        "/opt/homebrew/bin",
        "/Applications/Docker.app/Contents/Resources/bin",
        "~/.docker/bin",
        "/usr/bin",
    ]

    /// First executable `docker` among the override, `PATH`, then
    /// `fallbackDirectories`. Nil is the ordinary state of a host without a
    /// container runtime, never an error.
    static func resolveDocker(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> String? {
        if let override = AppPaths.environment("DOCKER_BIN", in: environment)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
            return fileManager.isExecutableFile(atPath: override) ? override : nil
        }
        let home = environment["HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let pathDirs = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        for directory in pathDirs + fallbackDirectories {
            guard !directory.isEmpty else { continue }
            var expanded = directory
            if expanded.hasPrefix("~/") {
                guard let home = home, !home.isEmpty else { continue }
                expanded = (home as NSString).appendingPathComponent(String(expanded.dropFirst(2)))
            }
            let candidate = (expanded as NSString).appendingPathComponent("docker")
            if fileManager.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    // MARK: - Names and arguments

    /// Where the profile is mounted inside the container.
    static let containerHome = "/codex-home"

    /// A registry alias can name the session independently of the profile directory.
    /// Check both names at planning time and again against each probe's fresh listing.
    private static func loomSessionIsAbsent(home: String, containers: [String: ContainerInfo]) -> Bool {
        let directory = URL(fileURLWithPath: home, isDirectory: true)
        guard containers["loom-codex-session-\(directory.lastPathComponent)"] == nil else { return false }
        do {
            let data = try Data(contentsOf: directory.appendingPathComponent(".session-managed.json"))
            let marker = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            guard let owner = marker?["container_name"] as? String, !owner.isEmpty else { return false }
            return containers[owner] == nil
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return true // With no marker, only the conventional name applies.
        } catch {
            return false // An unreadable marker leaves ownership unknown.
        }
    }

    /// An installation owns the containers it stamped with its persistent ID.
    /// Older containers without an owner label must be treated as occupied.
    let ownerID: UUID
    static let ownerLabel = "llm-monitor.quota-owner"

    static func installation(in directory: URL) -> Self? {
        let file = directory.appendingPathComponent("codex-quota-owner")
        if !FileManager.default.fileExists(atPath: file.path) {
            // Exclusive creation lets simultaneous first polls share the winner's ID.
            let candidate = UUID().uuidString
            try? Data(candidate.utf8).write(to: file, options: .withoutOverwriting)
        }
        guard let text = try? String(contentsOf: file, encoding: .utf8),
              let id = UUID(uuidString: text), text == id.uuidString else { return nil }
        return Self(ownerID: id)
    }

    private func owns(_ container: ContainerInfo) -> Bool {
        container.owner == ownerID.uuidString && container.name.hasPrefix(Self.containerNamePrefix)
            && !container.home.isEmpty
    }

    static let containerNamePrefix = "llm-monitor-codex-quota-"

    /// Label recording which host directory a container mounts, so a profile
    /// root that moved is noticed and the container replaced.
    static let homeLabel = "llm-monitor.codex-home"

    /// This app's container for a profile, or nil for a profile name with no
    /// characters a container name may carry. `plan` checks for collisions
    /// across registered homes before using this name.
    static func containerName(profile: String) -> String? {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
        let cleaned = String(profile.map { allowed.contains($0) ? $0 : "-" })
        guard cleaned.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
        return containerNamePrefix + cleaned
    }

    /// The argv that creates a profile's persistent container, spelled once
    /// so the self-test and the poll path cannot disagree.
    ///
    /// The container gets the profile and nothing else: no workspace, no
    /// other credential, a read-only root with a private `/tmp`, every
    /// capability dropped. It runs as the invoking user so anything Codex
    /// writes into the home stays owned by that user on a Linux host.
    /// `--restart unless-stopped` brings it back after a reboot or a runtime
    /// restart; `--init` makes the idle `sleep` stop promptly.
    func createArguments(
        name: String, home: String, image: String, uid: UInt32, gid: UInt32
    ) -> [String] {
        [
            "run", "-d", "--init",
            "--restart", "unless-stopped",
            "--name", name,
            "--label", "\(Self.homeLabel)=\(home)",
            "--label", "\(Self.ownerLabel)=\(ownerID.uuidString)",
            "--user", "\(uid):\(gid)",
            "--cap-drop", "ALL",
            "--security-opt", "no-new-privileges",
            "--read-only", "--tmpfs", "/tmp",
            "-e", "HOME=/tmp",
            "-e", "CODEX_HOME=\(Self.containerHome)",
            "-v", "\(home):\(Self.containerHome)",
            image, "sleep", "infinity",
        ]
    }

    /// Everything between the runtime binary and `codex …` for one reading.
    static func execArguments(containerID: String) -> [String] { ["exec", "-i", containerID] }

    // MARK: - Runtime queries

    /// One row of `docker ps -a`.
    struct ContainerInfo: Sendable, Equatable {
        let id: String
        let name: String
        /// `running`, `exited`, `created`, `paused`, `restarting`, `dead`.
        let state: String
        /// The image as the listing displays it. That is a display field:
        /// `docker ps` renders a digest-pinned reference as a short digest
        /// (`6cbf5a8e1a8a`) unless `--no-trunc` is passed. It is never
        /// compared with the configured image — `action` reads the reference
        /// the container was created from (`created(from:)`).
        let image: String
        let home: String
        let owner: String
        var isRunning: Bool { state == "running" }

        /// The same container, carrying the reference it was created from
        /// in place of the listing's display field. That is the row
        /// `action` compares.
        func created(from reference: String) -> ContainerInfo {
            ContainerInfo(id: id, name: name, state: state, image: reference, home: home, owner: owner)
        }
    }

    static let listArguments = [
        "ps", "-a", "--no-trunc", "--format",
        "{{.ID}}\t{{.Names}}\t{{.State}}\t{{.Image}}\t{{.Label \"\(homeLabel)\"}}\t{{.Label \"\(ownerLabel)\"}}",
    ]

    /// Parse `listArguments` output. Pure, for the self-test.
    static func parseContainerList(_ text: String) -> [String: ContainerInfo]? {
        var out: [String: ContainerInfo] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: "\t", maxSplits: 5, omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 4, !fields[0].isEmpty, !fields[1].isEmpty else { return nil }
            let info = ContainerInfo(id: fields[0], name: fields[1], state: fields[2],
                                     image: fields[3], home: fields.count >= 5 ? fields[4] : "",
                                     owner: fields.count == 6 ? fields[5] : "")
            out[info.name] = info
        }
        return out
    }

    /// Every container, running or not, by name — or nil when the runtime did
    /// not answer (not installed, daemon down, timed out), which the caller
    /// must read as "cannot tell whether a Loom session exists", so
    /// nothing is created or probed.
    static func listContainers(docker: String, timeout: TimeInterval = 15) async -> [String: ContainerInfo]? {
        guard let result = await SubprocessIO.runCapturing(
            executable: docker, arguments: listArguments, timeout: timeout
        ), result.succeeded else { return nil }
        return parseContainerList(String(decoding: result.stdout, as: UTF8.self))
    }

    /// Asks a container, by its listed ID, for the reference it was created
    /// from. `Config.Image` keeps that reference whole, where the listing's
    /// display field may not.
    static func inspectArguments(id: String) -> [String] {
        ["container", "inspect", "--format", "{{.Config.Image}}", id]
    }

    /// Parse `inspectArguments` output. Pure, for the self-test.
    static func parseCreatedImage(_ text: String) -> String? {
        let reference = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return reference.isEmpty ? nil : reference
    }

    /// The reference an existing container was created from, or nil when the
    /// runtime did not answer or the container is gone. Called only for a
    /// container of this installation, since only those are compared.
    static func createdImage(docker: String, id: String, timeout: TimeInterval = 15) async -> String? {
        guard let result = await SubprocessIO.runCapturing(
            executable: docker, arguments: inspectArguments(id: id), timeout: timeout
        ), result.succeeded else { return nil }
        return parseCreatedImage(String(decoding: result.stdout, as: UTF8.self))
    }

    static func imageExists(docker: String, image: String, timeout: TimeInterval = 15) async -> Bool {
        let result = await SubprocessIO.runCapturing(
            executable: docker, arguments: ["image", "inspect", "--format", "{{.Id}}", image],
            timeout: timeout
        )
        return result?.succeeded ?? false
    }

    /// Build the built-in image. Returns nil on success, else a short reason
    /// (the tail of the builder's stderr, home paths collapsed).
    static func buildImage(docker: String, timeout: TimeInterval = 600) async -> String? {
        guard let result = await SubprocessIO.runCapturing(
            executable: docker, arguments: buildArguments,
            input: Data(dockerfile.utf8), timeout: timeout
        ) else { return "could not start the container runtime" }
        if result.succeeded { return nil }
        guard result.status != nil else { return "timed out" }
        return failureText(result)
    }

    private static func failureText(_ result: SubprocessIO.Captured) -> String {
        guard let status = result.status else { return "timed out" }
        let tail = String(decoding: result.stderr.suffix(400), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return redactHomePaths(inText: tail.isEmpty ? "exit \(status)" : tail)
    }

    // MARK: - Built-in image build schedule

    /// Whether the built-in image needs building, and when a failed build may
    /// be tried again (#358).
    ///
    /// The build downloads the Codex release, so most failures are transient
    /// — DNS, a GitHub 5xx, a proxy. One failure used to leave the feature
    /// off until the app restarted. A failed build is now retried after 30
    /// minutes, doubling per consecutive failure up to six hours: a broken
    /// release costs at most four builds a day, and a hiccup heals by itself.
    /// At most one build runs at a time. Every method takes `now`, so the
    /// schedule is pure and the self-test drives it with fixed times.
    struct ImageBuildState: Equatable, Sendable {
        /// Wait before the first retry; doubled per consecutive failure.
        static let firstRetryDelay: TimeInterval = 30 * 60
        static let maximumRetryDelay: TimeInterval = 6 * 60 * 60

        /// What a poll does about the built-in image.
        enum Inspection: Equatable, Sendable {
            /// Use the image — found now, or at an earlier poll.
            case useImage
            /// Start a build in the background; `attempt` is 1 for the first.
            case build(attempt: Int)
            /// A build is running, or a failed one's backoff has not run out.
            case wait
        }

        /// The image was found or built. It is not looked for again.
        private(set) var isReady = false
        /// A background build has started and not yet finished.
        private(set) var isBuilding = false
        /// Consecutive builds that failed since the image was last built or found.
        private(set) var failures = 0
        /// Earliest start of the next build; nil when none is pending.
        private(set) var retryAt: Date?

        /// Delay before the retry that follows `failures` consecutive failures.
        static func retryDelay(afterFailures failures: Int) -> TimeInterval {
            guard failures >= 1 else { return 0 }
            let doublings = min(failures - 1, 4)
            return min(firstRetryDelay * Double(1 << doublings), maximumRetryDelay)
        }

        /// Decide a poll's next step. `imageExists` is what the runtime just
        /// answered for the image.
        mutating func inspect(imageExists: Bool, at now: Date) -> Inspection {
            if isReady || imageExists {
                self = ImageBuildState(isReady: true)
                return .useImage
            }
            if isBuilding { return .wait }
            if let retryAt, now < retryAt { return .wait }
            isBuilding = true
            return .build(attempt: failures + 1)
        }

        /// Record how the build that `inspect` started has ended.
        mutating func recordBuild(failed: Bool, at now: Date) {
            isBuilding = false
            if failed {
                failures += 1
                retryAt = now.addingTimeInterval(Self.retryDelay(afterFailures: failures))
            } else {
                self = ImageBuildState(isReady: true)
            }
        }
    }

    // MARK: - Reconciling the persistent containers

    /// What one profile's container needs to match what is wanted.
    enum Action: Sendable, Equatable {
        /// Running, right image, right mount.
        case none
        /// Present and correct but not running.
        case start(String)
        /// Another container occupies this name.
        case occupied
        /// Absent.
        case create
        /// Present with the wrong image or mount (a Codex version bump, a
        /// moved profile root) — removed and created again.
        case replace(String)
    }

    /// Pure decision for one profile, for the self-test. `ensureContainer`
    /// hands an existing container of ours over as `created(from:)`, so
    /// `image` is compared against the reference it was created from and a
    /// digest-pinned container matches.
    func action(existing: ContainerInfo?, home: String, image: String) -> Action {
        guard let existing = existing else { return .create }
        guard owns(existing) else { return .occupied }
        guard existing.image == image, existing.home.utf8.elementsEqual(home.utf8) else { return .replace(existing.id) }
        return existing.isRunning ? .none : .start(existing.id)
    }

    /// A Loom session reserves its profile even while stopped, since Loom can restart it.
    /// Keep any quota container for that profile idle and skip its login check.
    struct ReconciliationPlan {
        let eligibleHomes: [String]
        let orphanIDs: [String]
    }

    func plan(
        homes: [String], containers: [String: ContainerInfo],
        isLoggedIn: (String) -> Bool = { CodexAuth.accountId(inHome: $0) != nil }
    ) -> ReconciliationPlan {
        let homesByName = Dictionary(grouping: homes) { home in
            Self.containerName(profile: (home as NSString).lastPathComponent)
        }
        var eligible: [String] = []
        var wanted = Set<String>()
        for (name, candidates) in homesByName {
            guard let name, let home = candidates.first else { continue }
            // Linux paths can be byte-distinct even when Swift strings compare equal.
            let uniqueHome = candidates.dropFirst().allSatisfy { $0.utf8.elementsEqual(home.utf8) }
            if uniqueHome, containers[name].map(owns) != false,
               Self.loomSessionIsAbsent(home: home, containers: containers) {
                guard isLoggedIn(home) else { continue }
                eligible.append(home)
            }
            // Reserve shared names and Loom-owned profiles from orphan cleanup.
            wanted.insert(name)
        }
        // An empty pool of managed profiles can be temporary. Leave containers in place.
        guard !wanted.isEmpty else { return ReconciliationPlan(eligibleHomes: [], orphanIDs: []) }
        let orphans = containers.values.filter { owns($0) && !wanted.contains($0.name) }
        return ReconciliationPlan(eligibleHomes: eligible.sorted(), orphanIDs: orphans.map(\.id).sorted())
    }

    /// Bring one profile's container to the wanted state. Nil on success,
    /// else a short reason.
    func ensureContainer(
        docker: String, name: String, home: String, image: String, existing: ContainerInfo?
    ) async -> String? {
        var existing = existing
        // A container of ours is matched by the reference it was created
        // from, not by what the listing displays. Without an answer it is
        // left alone for this cycle rather than replaced on a guess.
        if let listed = existing, owns(listed) {
            guard let created = await Self.createdImage(docker: docker, id: listed.id) else {
                return "could not read the existing container's image"
            }
            existing = listed.created(from: created)
        }
        switch action(existing: existing, home: home, image: image) {
        case .none: return nil
        case .occupied: return "quota container name already in use"
        case .start(let id):
            if let started = await SubprocessIO.runCapturing(
                executable: docker, arguments: ["start", id], timeout: 30), started.succeeded {
                return nil
            }
            fallthrough // Replace the same container if it could not be started.
        case .replace(let id):
            _ = await SubprocessIO.runCapturing(executable: docker, arguments: ["rm", "-f", id], timeout: 30)
        case .create: break
        }
        guard let created = await SubprocessIO.runCapturing(
            executable: docker,
            arguments: createArguments(name: name, home: home, image: image, uid: getuid(), gid: getgid()),
            timeout: 120
        ) else { return "could not start the container runtime" }
        return created.succeeded ? nil : Self.failureText(created)
    }

    /// One `reconcile` pass: every eligible profile gets a running quota container,
    /// and containers of ours for profiles that are gone are removed.
    /// Returns the homes whose container is up, and a reason per home that
    /// could not be brought up.
    func reconcile(
        docker: String, image: String, plan: ReconciliationPlan, containers: [String: ContainerInfo]
    ) async -> (ready: [String], failures: [String: String]) {
        var ready: [String] = []
        var failures: [String: String] = [:]
        for home in plan.eligibleHomes {
            guard let name = Self.containerName(profile: (home as NSString).lastPathComponent) else { continue }
            if let failure = await ensureContainer(
                docker: docker, name: name, home: home, image: image, existing: containers[name]) {
                failures[home] = failure
            } else {
                ready.append(home)
            }
        }
        for id in plan.orphanIDs {
            _ = await SubprocessIO.runCapturing(executable: docker, arguments: ["rm", "-f", id], timeout: 30)
        }
        return (ready, failures)
    }

    // MARK: - Probing

    /// One profile's measurement.
    struct Reading: Sendable {
        /// When the probe ran — the timestamp any row written from it carries.
        let observedAt: Date
        let accountId: String
        let email: String?
        var rateLimit: RateLimitSnapshot
        let plan: String?

        /// A cached observation can outlive one or both primary windows.
        func current(at now: Date) -> Self? {
            func active(_ window: RateLimitWindow) -> Bool { window.resetAt.map { $0 > now } ?? true }
            var reading = self
            reading.rateLimit.session = rateLimit.session.flatMap { active($0) ? $0 : nil }
            reading.rateLimit.weekly = rateLimit.weekly.flatMap { active($0) ? $0 : nil }
            reading.rateLimit.named = rateLimit.named.filter { active($0.value) }
            return reading.rateLimit.isEmpty ? nil : reading
        }
    }

    enum ProbeResult: Sendable {
        case reading(Reading)
        /// Why nothing was measured; already free of home paths.
        case failed(String)
    }

    /// Read one profile's rate limits by `exec` in its persistent container.
    ///
    /// A probe that **timed out** removes the container: killing the
    /// runtime's CLI at a deadline does not stop the `codex` it started
    /// inside, and the next `reconcile` creates a clean one. Any other
    /// failure leaves the container alone — recreating it would not help.
    func probe(
        docker: String, home: String,
        timeouts: CodexAppServerClient.Timeouts = CodexAppServerClient.Timeouts()
    ) async -> ProbeResult {
        let profile = (home as NSString).lastPathComponent
        guard let name = Self.containerName(profile: profile) else {
            return .failed("profile name cannot name a container")
        }
        // Provisioning and earlier probe batches may have taken time. Recheck
        // Loom ownership and bind the exec and its timeout cleanup to the
        // exact container that was provisioned for this home.
        guard let containers = await Self.listContainers(docker: docker) else {
            return .failed("could not verify container ownership")
        }
        guard Self.loomSessionIsAbsent(home: home, containers: containers) else {
            return .failed("could not rule out a Loom session for this profile")
        }
        guard let quota = containers[name], owns(quota), quota.isRunning, quota.home.utf8.elementsEqual(home.utf8) else {
            return .failed("running quota container for this home could not be verified")
        }
        guard let accountId = CodexAuth.accountId(inHome: home) else { return .failed("no profile login") }
        let client = CodexAppServerClient(
            codexHome: home, timeouts: timeouts,
            containerLaunch: .init(executable: docker, arguments: Self.execArguments(containerID: quota.id))
        )
        do {
            let usage = try await client.fetchUsage()
            guard CodexAuth.accountId(inHome: home) == accountId else {
                return .failed("profile login changed during probe")
            }
            let now = Date()
            let reading = Reading(observedAt: now, accountId: accountId, email: usage.email,
                                  rateLimit: usage.rateLimit, plan: usage.plan)
            guard let current = reading.current(at: now) else { return .failed("no current rate-limit window") }
            return .reading(current)
        } catch {
            if case CodexAppServerError.timedOut = error {
                _ = await SubprocessIO.runCapturing(executable: docker, arguments: ["rm", "-f", quota.id], timeout: 30)
            }
            return .failed(redactHomePaths(inText: error.localizedDescription))
        }
    }

    /// Probe several homes, at most `concurrency` at a time, keyed by home.
    func probeAll(
        docker: String, homes: [String], concurrency: Int = 4
    ) async -> [String: ProbeResult] {
        var results: [String: ProbeResult] = [:]
        var index = 0
        while index < homes.count {
            let batch = Array(homes[index..<min(index + max(1, concurrency), homes.count)])
            index += batch.count
            await withTaskGroup(of: (String, ProbeResult).self) { group in
                for home in batch {
                    group.addTask { (home, await probe(docker: docker, home: home)) }
                }
                for await (home, result) in group { results[home] = result }
            }
        }
        return results
    }
}
