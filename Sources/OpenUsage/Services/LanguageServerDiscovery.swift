import Foundation

/// Finds running Codeium-derived language servers (Antigravity's bundled `language_server`, the `agy`
/// CLI, or that CLI hosted as an ACP agent) and returns the loopback endpoints + CSRF tokens needed to
/// call their local Connect-RPC service.
///
/// Scans `ps` for the process, matches it by name + marker flags, and reads its listening TCP ports via
/// `lsof`. The CSRF token comes from the process's argv (`--csrf_token`) or, for builds that keep it out
/// of `ps`, from the daemon file the server publishes for each port. All work is blocking subprocess and
/// file I/O, so call `discoverAll` off the main actor (e.g. via `loadOffMainActor`).
struct LanguageServerDiscovery: Sendable {
    struct Options: Sendable {
        /// Executable name to match (e.g. `language_server`, `agy`).
        var processName: String
        /// Lowercased marker values matched against `--app_data_dir` / `--ide_name` / `--override_ide_name`
        /// (exact), falling back to a `/marker/` path substring. Empty means "match any instance".
        var markers: [String]
        /// Flag whose value is the CSRF token (e.g. `--csrf_token`). Empty means argv never carries one.
        var csrfFlag: String
        /// Optional flag carrying an HTTP fallback port (e.g. `--extension_server_port`).
        var portFlag: String?
        /// First argument the command must pass after the executable (e.g. `acp`); nil accepts any.
        var subcommand: String? = nil
    }

    /// One address a server may answer on, with the token that port expects.
    struct Endpoint: Sendable, Equatable {
        var scheme: String
        var port: Int
        /// Empty when neither argv nor a daemon file names a token: builds before `agy` 1.6.6 need none.
        var csrf: String
    }

    struct Result: Sendable {
        var pid: Int32
        /// In the order to try them.
        var endpoints: [Endpoint]
    }

    var processRunner: ProcessRunning = SystemProcessRunner()
    var files: TextFileAccessing = LocalTextFileAccessor()
    /// The Gemini home a process uses unless its argv names another.
    var geminiHome: @Sendable () -> String = { AntigravityDbUsageScanner.geminiHome }

    /// Every matching process with something to call, best marker match first. Several can run at once
    /// (a terminal `agy` beside T3 Code's agent), so callers can move on when one refuses or fails.
    func discoverAll(_ options: Options) -> [Result] {
        guard let psOutput = try? processRunner.run(
            executable: "/bin/ps",
            arguments: ["-ax", "-o", "pid=,command="],
            environment: [:],
            timeout: 5
        ), psOutput.succeeded else {
            AppLog.warn(.subprocess, "ls discover: ps failed for \(options.processName)")
            return []
        }

        let candidates = Self.rankedCandidates(psOutput: psOutput.stdout, options: options)
        guard !candidates.isEmpty else {
            AppLog.info(.subprocess, "ls discover: \(options.processName) process not found")
            return []
        }

        let lsofPath = ["/usr/sbin/lsof", "/usr/bin/lsof"].first { FileManager.default.fileExists(atPath: $0) }

        return candidates.compactMap { candidate in
            var ports: [Int] = []
            if let lsofPath, let result = try? processRunner.run(
                executable: lsofPath,
                arguments: ["-nP", "-iTCP", "-sTCP:LISTEN", "-a", "-p", String(candidate.pid)],
                environment: [:],
                timeout: 5
            ), result.succeeded {
                ports = Self.parseListeningPorts(result.stdout)
            }

            let endpoints = endpoints(pid: candidate.pid, command: candidate.command, ports: ports, options: options)
            guard !endpoints.isEmpty else { return nil }

            let csrf = endpoints.contains { !$0.csrf.isEmpty } ? "found" : "none"
            AppLog.info(.subprocess, "ls discover: found \(options.processName) pid=\(candidate.pid) ports=\(ports) csrf=\(csrf)")
            return Result(pid: candidate.pid, endpoints: endpoints)
        }
    }

    /// The addresses to try on one process: those it published in a daemon file, then every other port.
    /// HTTPS goes before HTTP where a port could be either (the LS serves a self-signed cert), and the
    /// HTTP-only extension port goes last.
    private func endpoints(pid: Int32, command: String, ports: [Int], options: Options) -> [Endpoint] {
        let argvToken = options.csrfFlag.isEmpty ? nil : Self.extractFlag(command: command, flag: options.csrfFlag)
        let defaultAppDataDir = options.processName.lowercased() == "language_server" ? "antigravity" : "antigravity-cli"
        var endpoints = argvToken == nil
            ? publishedEndpoints(pid: pid, command: command, ports: ports, defaultAppDataDir: defaultAppDataDir)
            : []

        let published = Set(endpoints.map(\.port))
        for port in ports where !published.contains(port) {
            endpoints += Self.eitherScheme(port: port, csrf: argvToken ?? "")
        }

        let extensionPort = options.portFlag
            .flatMap { Self.extractFlag(command: command, flag: $0) }
            .flatMap { Int($0) }
        if let extensionPort {
            endpoints.append(Endpoint(scheme: "http", port: extensionPort, csrf: argvToken ?? ""))
        }
        return Self.deduplicated(endpoints)
    }

    /// Keep the first endpoint for each `(scheme, port)` so published daemon entries win over fallback
    /// guesses and overlapping files or `--extension_server_port` flags aren't probed twice.
    private static func deduplicated(_ endpoints: [Endpoint]) -> [Endpoint] {
        var seen = Set<String>()
        return endpoints.filter { seen.insert("\($0.scheme):\($0.port)").inserted }
    }

    private static func eitherScheme(port: Int, csrf: String) -> [Endpoint] {
        ["https", "http"].map { Endpoint(scheme: $0, port: port, csrf: csrf) }
    }

    // MARK: - Daemon files

    /// The addresses `pid` published, each with its own token. Only ports `lsof` saw it listening on
    /// count, so a token never goes to a port the process doesn't own.
    private func publishedEndpoints(
        pid: Int32,
        command: String,
        ports: [Int],
        defaultAppDataDir: String
    ) -> [Endpoint] {
        let directory = daemonDirectory(command: command, defaultAppDataDir: defaultAppDataDir)
        return ports.flatMap { port -> [Endpoint] in
            guard let file = daemonFile(in: directory, pid: pid, port: port) else { return [] }
            let csrf = file.csrfToken ?? ""
            // A scheme the server doesn't serve has port 0, which never matches a listening port.
            var endpoints: [Endpoint] = []
            if let httpsPort = file.httpsPort, ports.contains(httpsPort) {
                endpoints.append(Endpoint(scheme: "https", port: httpsPort, csrf: csrf))
            }
            if let httpPort = file.httpPort, ports.contains(httpPort) {
                endpoints.append(Endpoint(scheme: "http", port: httpPort, csrf: csrf))
            }
            if let localHttpPort = file.localHttpPort, ports.contains(localHttpPort) {
                endpoints.append(Endpoint(scheme: "http", port: localHttpPort, csrf: csrf))
            }
            return endpoints.isEmpty ? Self.eitherScheme(port: port, csrf: csrf) : endpoints
        }
    }

    /// What a running server publishes about itself. It deletes the file on a clean exit.
    private struct DaemonFile: Decodable {
        let pid: Int32
        let httpsPort: Int?
        let httpPort: Int?
        let localHttpPort: Int?
        let csrfToken: String?
    }

    /// `<gemini dir>/<app data dir>/daemon`, from the process's own flags. The CLI accepts both spellings
    /// of each flag and resolves a relative or tilde Gemini dir against the home folder, not its working
    /// directory.
    private func daemonDirectory(command: String, defaultAppDataDir: String) -> String {
        let geminiHome = geminiHome()
        let userHome = (geminiHome as NSString).deletingLastPathComponent.trimmingTrailingSlashes
        var geminiDir = Self.extractFlag(command: command, flag: "--gemini-dir")
            ?? Self.extractFlag(command: command, flag: "--gemini_dir")
            ?? geminiHome
        if geminiDir == "~" {
            geminiDir = userHome
        } else if geminiDir.hasPrefix("~/") {
            geminiDir = userHome + "/" + geminiDir.dropFirst(2)
        } else if !geminiDir.hasPrefix("/") {
            geminiDir = userHome + "/" + geminiDir
        }
        let rawAppDataDir = Self.extractFlag(command: command, flag: "--app-data-dir")
            ?? Self.extractFlag(command: command, flag: "--app_data_dir")
            ?? defaultAppDataDir
        let appDataDir = rawAppDataDir.trimmingCharacters(in: CharacterSet(charactersIn: "/")).nilIfEmpty
            ?? defaultAppDataDir
        return "\(geminiDir.trimmingTrailingSlashes)/\(appDataDir)/daemon"
    }

    /// The file `pid` published for one of its ports: `cli_<port>.json` from `agy` and its ACP agent,
    /// `hub_<port>.json` from the desktop app's server. One naming another pid was left behind by a
    /// crashed process that had the same port, so its token is no use here.
    private func daemonFile(in directory: String, pid: Int32, port: Int) -> DaemonFile? {
        for prefix in ["cli", "hub"] {
            let path = "\(directory)/\(prefix)_\(port).json"
            do {
                guard let text = try files.readTextIfPresent(path) else { continue }
                let file = try JSONDecoder().decode(DaemonFile.self, from: Data(text.utf8))
                if file.pid == pid { return file }
                AppLog.info(.subprocess, "ls discover: ignoring stale \(path) (pid \(file.pid), expected \(pid))")
            } catch {
                // Name the file only: its content holds the token.
                AppLog.warn(.subprocess, "ls discover: couldn't read \(path): \(error.localizedDescription)")
            }
        }
        return nil
    }

    // MARK: - Pure helpers (port of the Rust host logic; unit-tested directly)

    /// Parse `ps -ax -o pid=,command=` output into the candidates that match the process + markers,
    /// sorted by marker rank (exact flag match before path-substring match).
    static func rankedCandidates(psOutput: String, options: Options) -> [(pid: Int32, command: String)] {
        let processNameLower = options.processName.lowercased()
        let markersLower = options.markers
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty }

        var ranked: [(rank: Int, pid: Int32, command: String)] = []
        for rawLine in psOutput.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty,
                  let spaceIndex = line.firstIndex(where: { $0 == " " || $0 == "\t" })
            else { continue }
            let pidString = String(line[..<spaceIndex])
            let command = String(line[line.index(after: spaceIndex)...]).trimmingCharacters(in: .whitespaces)
            guard let pid = Int32(pidString),
                  commandMatchesProcess(command: command, processNameLower: processNameLower),
                  options.subcommand.map({ firstArgument(command: command) == $0 }) ?? true,
                  let rank = markerRank(command: command, markersLower: markersLower)
            else { continue }
            ranked.append((rank, pid, command))
        }

        return ranked
            .sorted { $0.rank < $1.rank }
            .map { (pid: $0.pid, command: $0.command) }
    }

    /// Extract the value of a CLI flag from a command string. Handles `--flag value` and `--flag=value`.
    static func extractFlag(command: String, flag: String) -> String? {
        let parts = command.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        let flagEq = flag + "="
        for (index, part) in parts.enumerated() {
            if part == flag {
                if index + 1 < parts.count { return parts[index + 1] }
            } else if part.hasPrefix(flagEq) {
                return String(part.dropFirst(flagEq.count))
            }
        }
        return nil
    }

    /// The first argument after the executable (the `acp` in `…/antigravity acp --gemini-dir …`). Splits
    /// on spaces like `extractFlag`, since `ps` doesn't quote an executable path.
    static func firstArgument(command: String) -> String? {
        command.split(whereSeparator: { $0 == " " || $0 == "\t" }).dropFirst().first.map(String.init)
    }

    /// Marker match priority: exact `--ide_name` / `--override_ide_name` / `--app_data_dir` value (rank 0,
    /// prevents "antigravity" matching "antigravity-next"); else `/marker/` path substring (rank 1). No
    /// markers means match any instance (rank 0). Returns nil when nothing matches.
    static func markerRank(command: String, markersLower: [String]) -> Int? {
        if markersLower.isEmpty { return 0 }

        let ideName = extractFlag(command: command, flag: "--ide_name")?.lowercased()
        let overrideIdeName = extractFlag(command: command, flag: "--override_ide_name")?.lowercased()
        let appData = (extractFlag(command: command, flag: "--app_data_dir")
            ?? extractFlag(command: command, flag: "--app-data-dir"))?.lowercased()
        if ideName != nil || overrideIdeName != nil || appData != nil {
            let matches = markersLower.contains { marker in
                ideName == marker || overrideIdeName == marker || appData == marker
            }
            return matches ? 0 : nil
        }

        let commandLower = command.lowercased()
        let matches = markersLower.contains { commandLower.contains("/\($0)/") }
        return matches ? 1 : nil
    }

    /// First argv token, honoring a quoted executable path.
    static func argv0(command: String) -> String {
        let trimmed = command.drop { $0 == " " || $0 == "\t" }
        guard let quote = trimmed.first, quote == "\"" || quote == "'" else {
            return trimmed.split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
        }
        let rest = trimmed.dropFirst()
        if let end = rest.firstIndex(of: quote) {
            return String(rest[..<end])
        }
        return trimmed.split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
    }

    static func commandMatchesProcess(command: String, processNameLower: String) -> Bool {
        guard !processNameLower.isEmpty else { return false }

        let exeName = (argv0(command: command) as NSString).lastPathComponent.lowercased()
        if exeName == processNameLower { return true }

        let commandLower = command.lowercased()
        if processNameLower.count >= 8 {
            return exeName.hasPrefix("\(processNameLower)_") || commandLower.contains(processNameLower)
        }
        return commandLower.hasSuffix("/\(processNameLower)")
            || commandLower.contains("/\(processNameLower) ")
            || commandLower.contains("/\(processNameLower)\t")
    }

    /// Parse listening port numbers from `lsof -nP -iTCP -sTCP:LISTEN` output (deduped, ascending).
    static func parseListeningPorts(_ output: String) -> [Int] {
        var ports = Set<Int>()
        for line in output.split(whereSeparator: \.isNewline) {
            guard line.contains("LISTEN") else { continue }
            // e.g. "... TCP 127.0.0.1:52168 (LISTEN)" — scan tokens in reverse for the address:port.
            for token in line.split(separator: " ").reversed() {
                if let colon = token.lastIndex(of: ":"),
                   let port = Int(token[token.index(after: colon)...]),
                   port > 0, port < 65_536 {
                    ports.insert(port)
                    break
                }
            }
        }
        return ports.sorted()
    }
}
