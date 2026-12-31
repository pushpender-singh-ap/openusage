import XCTest
@testable import OpenUsage

final class AntigravityProviderTests: XCTestCase {

    // MARK: - Helpers

    private func used(_ line: MetricLine?) -> Double? {
        guard case .progress(_, let used, _, _, _, _, _)? = line else { return nil }
        return used
    }

    private func resetsAt(_ line: MetricLine?) -> Date? {
        guard case .progress(_, _, _, _, let resetsAt, _, _)? = line else { return nil }
        return resetsAt
    }

    // MARK: - Mapper: pooling

    func testBuildLinesPoolsAndOrders() {
        let configs = [
            AntigravityModelConfig(label: "Gemini 3 Pro (High)", modelID: "a", remainingFraction: 0.8, resetTime: nil),
            AntigravityModelConfig(label: "Gemini 3 Pro (Low)", modelID: "b", remainingFraction: 0.5, resetTime: nil),
            AntigravityModelConfig(label: "Gemini 3.5 Flash (Medium)", modelID: "c", remainingFraction: 1.0, resetTime: nil),
            AntigravityModelConfig(label: "Claude Sonnet 4.6 (Thinking)", modelID: "d", remainingFraction: 0.3, resetTime: nil),
            AntigravityModelConfig(label: "GPT-OSS 120B (Medium)", modelID: "e", remainingFraction: 0.9, resetTime: nil)
        ]
        let lines = AntigravityUsageMapper.buildLines(configs)

        // Pro and Flash share one pool since Antigravity's 2026-05-19 quota merge, so all Gemini
        // models collapse into a single "Session" meter (worst fraction wins across the whole pool).
        XCTAssertEqual(lines.map(\.label), ["Session", "Claude"])
        XCTAssertEqual(used(lines[0]), 50)  // worst Gemini fraction (Pro Low 0.5) -> 50% used
        XCTAssertEqual(used(lines[1]), 70)  // worst non-Gemini (Claude 0.3) -> 70% used
    }

    func testBuildLinesDedupKeepsWorstFractionAndItsReset() {
        let earlier = Date(timeIntervalSince1970: 1_000)
        let later = Date(timeIntervalSince1970: 2_000)
        let configs = [
            AntigravityModelConfig(label: "Gemini 3 Pro (High)", modelID: "a", remainingFraction: 0.9, resetTime: later),
            AntigravityModelConfig(label: "Gemini 3 Pro (Low)", modelID: "b", remainingFraction: 0.2, resetTime: earlier)
        ]
        let lines = AntigravityUsageMapper.buildLines(configs)
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(used(lines[0]), 80)              // worst fraction 0.2
        XCTAssertEqual(resetsAt(lines[0]), earlier)     // reset of the kept (worst) entry
    }

    func testBuildLinesDropsBlacklistedAndEmptyLabels() {
        let configs = [
            AntigravityModelConfig(label: "Gemini 2.5 Pro", modelID: "MODEL_GOOGLE_GEMINI_2_5_PRO", remainingFraction: 1, resetTime: nil),
            AntigravityModelConfig(label: "   ", modelID: "x", remainingFraction: 1, resetTime: nil),
            AntigravityModelConfig(label: "Gemini 3.1 Pro (High)", modelID: "ok", remainingFraction: 0.6, resetTime: nil)
        ]
        let lines = AntigravityUsageMapper.buildLines(configs)
        XCTAssertEqual(lines.map(\.label), ["Session"])
        XCTAssertEqual(used(lines[0]), 40)
    }

    func testBuildLinesClampsOutOfRangeFractions() {
        let configs = [
            AntigravityModelConfig(label: "Gemini 3 Pro", modelID: "a", remainingFraction: 1.5, resetTime: nil),
            AntigravityModelConfig(label: "Claude Opus", modelID: "b", remainingFraction: -0.2, resetTime: nil)
        ]
        let lines = AntigravityUsageMapper.buildLines(configs)
        XCTAssertEqual(used(lines.first { $0.label == "Session" }), 0)   // clamped to full
        XCTAssertEqual(used(lines.first { $0.label == "Claude" }), 100)  // clamped to empty
    }

    func testPoolLabelClassification() {
        // Pro and Flash merged into one shared Gemini pool (2026-05-19 quota restructure), shown as
        // the "Session" meter.
        XCTAssertEqual(AntigravityUsageMapper.poolLabel("Gemini 3.1 Pro"), "Session")
        XCTAssertEqual(AntigravityUsageMapper.poolLabel("Gemini 3.5 Flash"), "Session")
        XCTAssertEqual(AntigravityUsageMapper.poolLabel("Gemini 3.1 Flash Lite"), "Session")
        XCTAssertEqual(AntigravityUsageMapper.poolLabel("Claude Opus 4.6"), "Claude")
        XCTAssertEqual(AntigravityUsageMapper.poolLabel("GPT-OSS 120B"), "Claude")
        // Any Gemini model must stay in the Gemini pool, never Claude.
        XCTAssertEqual(AntigravityUsageMapper.poolLabel("Gemini Ultra"), "Session")
        XCTAssertEqual(AntigravityUsageMapper.poolLabel("gemini-3"), "Session")
    }

    func testNormalizeLabelStripsTrailingParenthetical() {
        XCTAssertEqual(AntigravityUsageMapper.normalizeLabel("Gemini 3 Pro (High)"), "Gemini 3 Pro")
        XCTAssertEqual(AntigravityUsageMapper.normalizeLabel("Claude Sonnet 4.6"), "Claude Sonnet 4.6")
    }

    // MARK: - Mapper: plan normalization

    func testFormatPlan() {
        XCTAssertEqual(AntigravityUsageMapper.formatPlan("Google AI Pro"), "Pro")
        XCTAssertEqual(AntigravityUsageMapper.formatPlan("Google AI Ultra"), "Ultra")
        XCTAssertEqual(AntigravityUsageMapper.formatPlan("Gemini Code Assist in Google One AI Pro"), "Pro")
        XCTAssertEqual(AntigravityUsageMapper.formatPlan("Gemini Code Assist"), "Gemini Code Assist")
        XCTAssertNil(AntigravityUsageMapper.formatPlan("   "))
        XCTAssertNil(AntigravityUsageMapper.formatPlan(nil))
    }

    // MARK: - Mapper: response parsing

    func testParseUserStatusPrefersUserTier() {
        let json = """
        {"userStatus":{"userTier":{"name":"Google AI Pro"},
        "planStatus":{"planInfo":{"planName":"Pro"}},
        "cascadeModelConfigData":{"clientModelConfigs":[
          {"label":"Gemini 3.1 Pro (High)","modelOrAlias":{"model":"MODEL_PLACEHOLDER_M16"},
           "quotaInfo":{"remainingFraction":0.5,"resetTime":"2026-06-26T09:37:05Z"}},
          {"label":"Claude Sonnet 4.6 (Thinking)","modelOrAlias":{"model":"MODEL_PLACEHOLDER_M35"},
           "quotaInfo":{"remainingFraction":1,"resetTime":"2026-06-26T09:47:54Z"}}
        ]}}}
        """
        let parsed = AntigravityUsageMapper.parseUserStatus(Data(json.utf8))
        XCTAssertEqual(parsed?.plan, "Pro")
        let lines = AntigravityUsageMapper.buildLines(parsed?.configs ?? [])
        XCTAssertEqual(lines.map(\.label), ["Session", "Claude"])
        XCTAssertEqual(used(lines[0]), 50)
        XCTAssertEqual(used(lines[1]), 0)
        XCTAssertNotNil(resetsAt(lines[0]))
    }

    func testParseUserStatusReturnsNilWithoutUserStatus() {
        XCTAssertNil(AntigravityUsageMapper.parseUserStatus(Data("{}".utf8)))
    }

    func testParseCommandModelConfigsTreatsMissingQuotaAsDepletedAndDropsEmptyLabels() {
        let json = #"{"clientModelConfigs":[{"label":"Gemini 3.1 Pro (High)"},{"label":" ","quotaInfo":{"remainingFraction":1}}]}"#
        let configs = AntigravityUsageMapper.parseCommandModelConfigs(Data(json.utf8))
        XCTAssertEqual(configs?.count, 1)
        XCTAssertEqual(used(AntigravityUsageMapper.buildLines(configs ?? []).first), 100)
    }

    // MARK: - Language server discovery (pure parsing)

    func testExtractFlagBothForms() {
        let command = "/bin/language_server --csrf_token ABC-123 --extension_server_port=42 --foo"
        XCTAssertEqual(LanguageServerDiscovery.extractFlag(command: command, flag: "--csrf_token"), "ABC-123")
        XCTAssertEqual(LanguageServerDiscovery.extractFlag(command: command, flag: "--extension_server_port"), "42")
        XCTAssertNil(LanguageServerDiscovery.extractFlag(command: command, flag: "--missing"))
    }

    func testMarkerRankExactFlagBeatsPathSubstring() {
        let withFlag = "/x/language_server --app_data_dir antigravity --csrf_token z"
        XCTAssertEqual(LanguageServerDiscovery.markerRank(command: withFlag, markersLower: ["antigravity"]), 0)

        let withHyphenFlag = "/x/language_server --app-data-dir antigravity"
        XCTAssertEqual(LanguageServerDiscovery.markerRank(command: withHyphenFlag, markersLower: ["antigravity"]), 0)

        let hyphenMismatch = "/opt/antigravity/bin/language_server --app-data-dir windsurf"
        XCTAssertNil(LanguageServerDiscovery.markerRank(command: hyphenMismatch, markersLower: ["antigravity"]))

        let pathOnly = "/opt/antigravity/bin/language_server --standalone"
        XCTAssertEqual(LanguageServerDiscovery.markerRank(command: pathOnly, markersLower: ["antigravity"]), 1)

        let mismatch = "/x/language_server --app_data_dir windsurf"
        XCTAssertNil(LanguageServerDiscovery.markerRank(command: mismatch, markersLower: ["antigravity"]))

        XCTAssertEqual(LanguageServerDiscovery.markerRank(command: "anything", markersLower: []), 0)
    }

    func testCommandMatchesProcess() {
        let ls = "/Applications/Antigravity.app/Contents/Resources/bin/language_server --standalone"
        XCTAssertTrue(LanguageServerDiscovery.commandMatchesProcess(command: ls, processNameLower: "language_server"))
        let agy = "/Users/x/.local/bin/agy"
        XCTAssertTrue(LanguageServerDiscovery.commandMatchesProcess(command: agy, processNameLower: "agy"))
        XCTAssertFalse(LanguageServerDiscovery.commandMatchesProcess(command: ls, processNameLower: "agy"))
        let app = "/Applications/Antigravity.app/Contents/MacOS/Antigravity"
        XCTAssertTrue(LanguageServerDiscovery.commandMatchesProcess(command: app, processNameLower: "antigravity"))
    }

    func testRankedCandidatesFindsLanguageServer() {
        let running = [
            RunningProcess(pid: 4221, command: "/Applications/Antigravity.app/Contents/MacOS/Antigravity"),
            RunningProcess(pid: 4276, command: "/Applications/Antigravity.app/Contents/Resources/bin/language_server --standalone --override_ide_name antigravity --csrf_token tok --app_data_dir antigravity"),
            RunningProcess(pid: 4278, command: "/Applications/Antigravity.app/Contents/Frameworks/Antigravity Helper (Renderer).app/Contents/MacOS/Antigravity Helper (Renderer) --type=renderer"),
        ]
        let options = LanguageServerDiscovery.Options(
            processName: "language_server",
            markers: ["antigravity", "antigravity-ide"],
            csrfFlag: "--csrf_token",
            portFlag: "--extension_server_port"
        )
        let candidates = LanguageServerDiscovery.rankedCandidates(among: running, options: options)
        XCTAssertEqual(candidates.map(\.pid), [4276])
    }

    // MARK: - Several local servers

    /// Regression: only the first matching process was ever asked, so one `agy` that refused the call hid
    /// another that would have answered.
    @MainActor
    func testTriesTheNextServerWhenOneRefusesOrFails() async {
        for (firstToken, reason) in [("rotated", "refuses the token"), (nil, "doesn't answer")] {
            let http = antigravityServers(tokensByPort: [5001: firstToken, 5002: "good"].compactMapValues { $0 })
            let provider = makeAntigravityProvider(
                http: http,
                running: [
                    .init(pid: 101, command: "/Users/x/.local/bin/agy", ports: [5001]),
                    .init(pid: 102, command: "/Users/x/.local/bin/agy --gemini-dir /Users/x/work", ports: [5002]),
                ],
                daemonFiles: [
                    "/Users/x/.gemini/antigravity-cli/daemon/cli_5001.json": antigravityDaemonFile(pid: 101, httpPort: 5001, csrf: "old"),
                    "/Users/x/work/antigravity-cli/daemon/cli_5002.json": antigravityDaemonFile(pid: 102, httpPort: 5002, csrf: "good"),
                ]
            )

            let snapshot = await provider.refresh()
            XCTAssertEqual(snapshot.lines.map(\.label), ["Session", "Claude"], reason)
            XCTAssertNil(snapshot.warning, reason)
            XCTAssertEqual(http.requests.first?.url.port, 5001, reason)
        }
    }

    @MainActor
    func testAsksTheAppsServerBeforeTheCLIWhicheverStartedFirst() async {
        let http = antigravityServers(tokensByPort: [5001: "", 5002: ""])
        let provider = makeAntigravityProvider(http: http, running: [
            .init(pid: 101, command: "/Users/x/.local/bin/agy", ports: [5001]),
            .init(pid: 102, command: "/opt/antigravity/bin/language_server --standalone", ports: [5002]),
        ])

        let snapshot = await provider.refresh()
        XCTAssertNil(snapshot.warning)
        XCTAssertEqual(Set(http.requests.map(\.url.port)), [5002])
    }

    /// T3 Code's `agy acp` also matches the `antigravity acp` search: its data folder's path says so.
    @MainActor
    func testAServerThatRefusesIsAskedOnlyOnce() async {
        let http = antigravityServers(tokensByPort: [5001: "other"])
        let command = "/Users/x/.local/bin/agy acp --gemini-dir /Users/x/.t3/userdata/providers/antigravity/def --app-data-dir antigravity-acp"
        let provider = makeAntigravityProvider(http: http, running: [.init(pid: 101, command: command, ports: [5001])])

        let snapshot = await provider.refresh()
        XCTAssertEqual(snapshot.errorCategory, .notLoggedIn)
        XCTAssertEqual(
            http.requests.filter { $0.url.scheme == "http" }.map(\.url.lastPathComponent),
            ["RetrieveUserQuotaSummary", "GetUserStatus"]
        )
    }

    // MARK: - Antigravity closed

    /// A scanner over one conversation database with an hour-old generation in it.
    private func makeScannerWithUsage(model: String = "gemini-3.6-flash") throws -> AntigravityDbUsageScanner {
        let fixture = try makeAntigravityDatabaseDirectory(for: self)
        let blob = antigravityGenerationBlob(
            model: model, input: 1_000_000, output: 500_000,
            timestamp: UInt64(antigravityNow.timeIntervalSince1970) - 3_600
        )
        let sqlite = AntigravityFakeSQLite(rowsByPath: [fixture.paths[0]: [.init(index: 0, blob: blob)]])
        return AntigravityDbUsageScanner(sqlite: sqlite, conversationsDirectories: { [fixture.url.path] })
    }

    /// What a signed-out server answers (desktop app 2.43.1). The older quota calls count a model without
    /// quota info as used up, so these replies must not turn into rows that say so.
    private func signedOutServer() -> RoutingHTTPClient {
        RoutingHTTPClient { request in
            let reason = "error getting token source: You are not logged into Antigravity."
            let (status, body) = switch request.url.lastPathComponent {
            case "RetrieveUserQuotaSummary": (500, #"{"code":"internal","message":"\#(reason)"}"#)
            case "GetUserStatus": (200, #"{"userStatus":{"cascadeModelConfigData":{"errorMessage":"\#(reason)"}}}"#)
            default: (404, "404 page not found")
            }
            return HTTPResponse(statusCode: status, headers: [:], body: Data(body.utf8))
        }
    }

    @MainActor
    func testLocalUsageStaysVisibleWithANoticeWhenNoServerAnswers() async throws {
        let server = AntigravityProcesses.Process(pid: 101, command: "/Users/x/.local/bin/agy", ports: [5001])
        let refusing = antigravityServers(tokensByPort: [5001: "other"])
        for (http, running, reason) in [
            (refusing, [], "none running"), (refusing, [server], "refuses the token"), (signedOutServer(), [server], "signed out"),
        ] {
            let snapshot = await makeAntigravityProvider(http: http, running: running, scanner: try makeScannerWithUsage()).refresh()
            XCTAssertEqual(snapshot.lines.map(\.label), ["Today", "Last 30 Days", "Usage Trend"], reason)
            XCTAssertEqual(snapshot.usageHistory?.series.daily.first?.totalTokens, 1_500_000, reason)
            XCTAssertEqual(snapshot.warning, "Start Antigravity or run `agy` to see live quotas.", reason)
            XCTAssertNil(snapshot.plan, reason)
            XCTAssertNil(snapshot.errorCategory, reason)
        }
    }

    /// An error keeps the last good rows on screen. Usage that can't be priced yields no row either, so it
    /// must not replace them with an empty card.
    @MainActor
    func testRefreshErrorsWhenNoServerRunsAndThereIsNoLocalUsageToShow() async throws {
        let empty = AntigravityDbUsageScanner(conversationsDirectories: { [] })
        for scanner in [empty, try makeScannerWithUsage(model: "gemini-9-mystery")] {
            let snapshot = await makeAntigravityProvider(http: antigravityServers(tokensByPort: [:]), scanner: scanner).refresh()
            XCTAssertTrue(snapshot.lines.contains { $0.isError })
            XCTAssertEqual(snapshot.errorCategory, .notLoggedIn)
            XCTAssertNil(snapshot.warning)
        }
    }

    // MARK: - Detection

    @MainActor
    func testDetectionFindsAStoreOrARunningServer() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        let stores = AntigravityDbUsageScanner(conversationsDirectories: {
            try AntigravityDbUsageScanner.conversationsDirectories(underGeminiHome: home.path)
        })
        let http = antigravityServers(tokensByPort: [:])
        func detected(running: [AntigravityProcesses.Process] = []) async -> Bool {
            await makeAntigravityProvider(http: http, running: running, scanner: stores).hasLocalCredentials()
        }

        var isDetected = await detected()
        XCTAssertFalse(isDetected, "no Gemini home at all")

        try FileManager.default.createDirectory(at: home.appendingPathComponent("tmp"), withIntermediateDirectories: true)
        try Data().write(to: home.appendingPathComponent("antigravity-unified-session"))
        isDetected = await detected()
        XCTAssertFalse(isDetected, "the Gemini CLI alone, or a stray file, is not Antigravity")

        for command in ["/Users/x/.local/bin/agy", "/opt/antigravity acp",
                        "/Applications/Antigravity.app/Contents/Resources/bin/language_server --app_data_dir antigravity"] {
            isDetected = await detected(running: [.init(pid: 101, command: command, ports: [5001])])
            XCTAssertTrue(isDetected, command)
        }

        try FileManager.default.createDirectory(at: home.appendingPathComponent("antigravity-cli"), withIntermediateDirectories: true)
        isDetected = await detected()
        XCTAssertTrue(isDetected, "a store counts before it holds any conversation")
        XCTAssertTrue(http.requests.isEmpty, "detection never calls a server")
    }

    /// Detection runs once, so a home that can't be listed must not read as "Antigravity isn't here".
    @MainActor
    func testDetectionKeepsTheProviderWhenStoresCannotBeListed() async {
        let unlistable = AntigravityDbUsageScanner(conversationsDirectories: { throw CocoaError(.fileReadNoPermission) })
        let provider = makeAntigravityProvider(http: antigravityServers(tokensByPort: [:]), scanner: unlistable)
        let isDetected = await provider.hasLocalCredentials()
        XCTAssertTrue(isDetected)
    }

    // MARK: - Loopback only

    /// OpenUsage must never call Google for Antigravity, whatever the local servers do.
    @MainActor
    func testRequestsNeverLeaveThisMac() async throws {
        let server: AntigravityProcesses.Process = .init(pid: 101, command: "/Users/x/.local/bin/agy", ports: [5001])
        for status in [200, 401, 403, 404, 500, 503] {
            let http = RoutingHTTPClient { _ in HTTPResponse(statusCode: status, headers: [:], body: Data("{}".utf8)) }
            _ = await makeAntigravityProvider(http: http, running: [server], scanner: try makeScannerWithUsage()).refresh()
            XCTAssertFalse(http.requests.isEmpty)
            XCTAssertEqual(Set(http.requests.map(\.url.host)), ["127.0.0.1"], "HTTP \(status)")
        }

        let http = RoutingHTTPClient { _ in throw URLError(.notConnectedToInternet) }
        _ = await makeAntigravityProvider(http: http).refresh()
        XCTAssertTrue(http.requests.isEmpty, "with no server running there is nobody to ask")
    }
}

/// Serial call counter for routing handlers that must vary their response across requests.
final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int {
        lock.lock(); defer { lock.unlock() }
        defer { value += 1 }
        return value
    }
}
