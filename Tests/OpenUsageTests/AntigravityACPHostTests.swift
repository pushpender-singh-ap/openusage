import XCTest
@testable import OpenUsage

/// Finding Antigravity's local servers and the CSRF token each one publishes, above all the ACP agent T3
/// Code hosts (`agy acp …` / `antigravity acp …`): it serves the local quota RPC, and its token and
/// conversations live under T3 Code's own Gemini homes, not `~/.gemini`.
final class AntigravityACPHostTests: XCTestCase {
    private static let t3AgentCommand = "/Users/x/.t3/tools/antigravity-acp/darwin-arm64/versions/abc/antigravity acp "
        + "--gemini-dir /Users/x/.t3/userdata/providers/antigravity/def --app-data-dir antigravity-acp"

    private let acpOptions = LanguageServerDiscovery.Options(
        processName: "antigravity", markers: [], csrfFlag: "", portFlag: nil, subcommand: "acp"
    )

    // MARK: - Process discovery

    func testRankedCandidatesMatchTheACPAgentOnlyByItsSubcommand() {
        let agent = RunningProcess(pid: 55695, command: Self.t3AgentCommand)
        let running = [
            RunningProcess(pid: 4221, command: "/Applications/Antigravity.app/Contents/MacOS/Antigravity"),
            RunningProcess(pid: 4276, command: "/Applications/Antigravity.app/Contents/Resources/bin/language_server --standalone --override_ide_name antigravity --csrf_token tok --app_data_dir antigravity"),
            RunningProcess(pid: 4300, command: "/Users/x/.gemini/antigravity/bin/agentapi"),
            agent,
        ]
        XCTAssertEqual(LanguageServerDiscovery.rankedCandidates(among: running, options: acpOptions), [agent])
        XCTAssertEqual(LanguageServerDiscovery.firstArgument(command: Self.t3AgentCommand), "acp")
        XCTAssertNil(LanguageServerDiscovery.firstArgument(command: "/Users/x/.local/bin/agy"))

        // The earlier `language_server` and `agy` probes must not claim the ACP agent.
        let agy = LanguageServerDiscovery.Options(processName: "agy", markers: [], csrfFlag: "", portFlag: nil)
        XCTAssertTrue(LanguageServerDiscovery.rankedCandidates(among: [agent], options: agy).isEmpty)
    }

    // MARK: - Daemon files

    /// Regression: `agy` 1.6.6 began refusing calls without its CSRF token (HTTP 401), and the desktop
    /// app stopped passing its own in argv. Each server publishes the token in a file named after its
    /// port, in a folder its flags choose.
    @MainActor
    func testRefreshSendsTheTokenEachServerPublishes() async {
        let t3Home = "/Users/x/.t3/userdata/providers/antigravity/def"
        let servers: [(command: String, daemonFile: String)] = [
            ("/Users/x/.local/bin/agy", "/Users/x/.gemini/antigravity-cli/daemon/cli_60416.json"),
            ("/Users/x/.local/bin/agy acp --gemini-dir \(t3Home) --app-data-dir antigravity-acp",
             "\(t3Home)/antigravity-acp/daemon/cli_60416.json"),
            ("/Users/x/.local/bin/agy acp --gemini_dir=\(t3Home)/ --app_data_dir=antigravity-acp",
             "\(t3Home)/antigravity-acp/daemon/cli_60416.json"),
            (Self.t3AgentCommand, "\(t3Home)/antigravity-acp/daemon/cli_60416.json"),
            // `agy` resolves a relative or tilde home against the user's folder, wherever it was started.
            ("/Users/x/.local/bin/agy --gemini-dir work", "/Users/x/work/antigravity-cli/daemon/cli_60416.json"),
            ("/Users/x/.local/bin/agy --gemini-dir ~/work --app-data-dir antigravity-acp/", "/Users/x/work/antigravity-acp/daemon/cli_60416.json"),
            ("/Applications/Antigravity.app/Contents/Resources/bin/language_server --standalone --override_ide_name antigravity --subclient_type hub --app_data_dir antigravity",
             "/Users/x/.gemini/antigravity/daemon/hub_60416.json"),
            ("/opt/antigravity/bin/language_server --standalone",
             "/Users/x/.gemini/antigravity/daemon/hub_60416.json"),
        ]
        for server in servers {
            let http = antigravityServers(tokensByPort: [60416: "published"])
            let provider = makeAntigravityProvider(
                http: http,
                running: [.init(pid: 55695, command: server.command, ports: [60416])],
                daemonFiles: [server.daemonFile: antigravityDaemonFile(pid: 55695, httpPort: 60416, csrf: "published")]
            )

            let snapshot = await provider.refresh()
            XCTAssertEqual(snapshot.lines.map(\.label), ["Session", "Claude"], server.command)
            XCTAssertEqual(snapshot.plan, "Pro", server.command)
            XCTAssertNil(snapshot.warning, server.command)
            XCTAssertEqual(
                http.requests.map { "\($0.url.scheme ?? "")://\($0.url.host ?? ""):\($0.url.port ?? 0)" },
                ["http://127.0.0.1:60416", "http://127.0.0.1:60416"],
                "the file names the scheme too, so nothing is guessed: \(server.command)"
            )
        }
    }

    func testDaemonFileOfAnotherProcessOrWithBrokenContentIsIgnored() {
        for content in [
            // A crashed process left its file behind, and this one got the same port.
            antigravityDaemonFile(pid: 111, httpPort: 60416, csrf: "stale"),
            "{ not json",
            #"{"httpPort":60416,"csrfToken":"no pid"}"#
        ] {
            let found = discover(
                "/Users/x/.local/bin/agy", ports: [60416],
                daemonFiles: ["/Users/x/.gemini/antigravity-cli/daemon/cli_60416.json": content]
            )
            XCTAssertEqual(found.map(\.endpoints), [Self.withoutToken(port: 60416)], content)
        }
    }

    /// Older `agy` and `antigravity acp` builds need no token and publish no file.
    @MainActor
    func testServersWithoutADaemonFileAreCalledWithoutAToken() async {
        for command in ["/Users/x/.local/bin/agy", Self.t3AgentCommand] {
            let http = antigravityServers(tokensByPort: [60416: ""])
            let provider = makeAntigravityProvider(
                http: http, running: [.init(pid: 55695, command: command, ports: [60416])]
            )

            let snapshot = await provider.refresh()
            XCTAssertEqual(snapshot.lines.map(\.label), ["Session", "Claude"], command)
            XCTAssertEqual(Set(http.requests.map { $0.headers["x-codeium-csrf-token"] }), [""], command)
        }
    }

    func testEachPortGetsItsOwnToken() {
        let daemon = "/Users/x/.gemini/antigravity-cli/daemon"
        let found = discover("/Users/x/.local/bin/agy", ports: [4400, 5001, 5002, 5003], daemonFiles: [
            "\(daemon)/cli_5002.json": antigravityDaemonFile(pid: 55695, httpsPort: 5001, httpPort: 5002, csrf: "first"),
            // It names a port this process doesn't listen on, which must not be sent the token.
            "\(daemon)/cli_5003.json": antigravityDaemonFile(pid: 55695, httpsPort: 9999, httpPort: 5003, csrf: "second"),
        ])
        XCTAssertEqual(found.map(\.endpoints), [[
            .init(scheme: "https", port: 5001, csrf: "first"),
            .init(scheme: "http", port: 5002, csrf: "first"),
            .init(scheme: "http", port: 5003, csrf: "second"),
        ] + Self.withoutToken(port: 4400)], "published ports go first; the rest are guesses")
    }

    func testTokenInArgvWinsOverADaemonFile() {
        let command = "/Applications/Antigravity.app/Contents/Resources/bin/language_server --csrf_token argv "
            + "--extension_server_port 7000 --app_data_dir antigravity"
        let found = discover(
            command, ports: [60416],
            daemonFiles: ["/Users/x/.gemini/antigravity/daemon/hub_60416.json": antigravityDaemonFile(pid: 55695, httpPort: 60416, csrf: "file")],
            options: .init(processName: "language_server", markers: ["antigravity"], csrfFlag: "--csrf_token", portFlag: "--extension_server_port")
        )
        XCTAssertEqual(found.map(\.endpoints), [[
            .init(scheme: "https", port: 60416, csrf: "argv"),
            .init(scheme: "http", port: 60416, csrf: "argv"),
            .init(scheme: "http", port: 7000, csrf: "argv"),
        ]])
    }

    func testEndpointsDeduplicateOverlappingDaemonFilesAndExtensionPort() {
        let daemon = "/Users/x/.gemini/antigravity/daemon"
        let lsOptions = LanguageServerDiscovery.Options(
            processName: "language_server",
            markers: ["antigravity"],
            csrfFlag: "--csrf_token",
            portFlag: "--extension_server_port"
        )
        let hubJSON = #"{"pid":55695,"httpsPort":5001,"httpPort":5002,"localHttpPort":5003,"csrfToken":"hub-tok"}"#
        let found = discover(
            "/Applications/Antigravity.app/Contents/Resources/bin/language_server --app-data-dir antigravity --extension_server_port 5002",
            ports: [5001, 5002, 5003],
            daemonFiles: [
                "\(daemon)/hub_5001.json": hubJSON,
                "\(daemon)/hub_5002.json": hubJSON,
            ],
            options: lsOptions
        )
        XCTAssertEqual(found.map(\.endpoints), [[
            .init(scheme: "https", port: 5001, csrf: "hub-tok"),
            .init(scheme: "http", port: 5002, csrf: "hub-tok"),
            .init(scheme: "http", port: 5003, csrf: "hub-tok"),
        ]])
    }

    /// A terminal `agy` that serves nothing itself (it attaches to a shared server) is not a server.
    func testProcessesWithoutAListeningPortAreSkipped() {
        XCTAssertTrue(discover("/Users/x/.local/bin/agy", ports: []).isEmpty)
    }

    private func discover(
        _ command: String,
        ports: [Int],
        daemonFiles: [String: String] = [:],
        options: LanguageServerDiscovery.Options = .init(processName: "agy", markers: [], csrfFlag: "", portFlag: nil)
    ) -> [LanguageServerDiscovery.Result] {
        LanguageServerDiscovery(
            processes: AntigravityProcesses(running: [.init(pid: 55695, command: command, ports: ports)]),
            files: FakeFiles(daemonFiles),
            geminiHome: { "/Users/x/.gemini" }
        ).discoverAll([options])
    }

    private static func withoutToken(port: Int) -> [LanguageServerDiscovery.Endpoint] {
        [.init(scheme: "https", port: port, csrf: ""), .init(scheme: "http", port: port, csrf: "")]
    }

    // MARK: - Conversation stores

    func testDiscoversConversationStoresUnderT3CodeGeminiHomes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        for path in ["def/antigravity-acp/conversations", "def/antigravity-cli", "def/config", "abc/antigravity-acp/conversations"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        try Data().write(to: root.appendingPathComponent(".DS_Store"))
        try Data().write(to: root.appendingPathComponent("def/antigravity-unified-session"))
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let homes = try AntigravityDbUsageScanner.geminiHomes(underT3Root: root.path)
        XCTAssertEqual(homes, [root.path + "/abc", root.path + "/def"], "a stray file is neither a Gemini home nor a store")
        XCTAssertEqual(
            try homes.flatMap { try AntigravityDbUsageScanner.conversationsDirectories(underGeminiHome: $0) },
            [
                root.path + "/abc/antigravity-acp/conversations",
                root.path + "/def/antigravity-acp/conversations",
                root.path + "/def/antigravity-cli/conversations",
            ]
        )
        XCTAssertEqual(try AntigravityDbUsageScanner.geminiHomes(underT3Root: "/nonexistent-\(UUID().uuidString)"), [])
    }
}
