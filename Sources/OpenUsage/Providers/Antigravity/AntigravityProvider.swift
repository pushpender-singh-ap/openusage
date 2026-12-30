import Foundation

/// Tracks pool quota for Antigravity (Google's Codeium/Windsurf-derived AI IDE). Quotas are
/// fraction-based and shown as up to five percent meters: the shared Gemini and non-Gemini
/// (Claude, GPT-OSS) pools each have rolling 5-hour and weekly windows, and eligible accounts
/// also report a separate Gemini 4 Argon weekly quota.
///
/// Live quotas and the plan come only from an Antigravity server already running on this Mac (see
/// `servers`), asked over loopback. OpenUsage never reads Antigravity's Google login and never calls
/// Google itself. Token usage and spend come from the local conversation databases, so they keep
/// showing while Antigravity is closed.
///
/// On each server, `RetrieveUserQuotaSummary` is tried first (the only endpoint reporting the merged
/// pools and the weekly windows); builds without it fall back to the legacy per-model endpoints,
/// which are 5h-only — the weekly meters read "No data" there.
@MainActor
final class AntigravityProvider: ProviderRuntime {
    let provider = Provider(id: "antigravity", displayName: "Antigravity", icon: .providerMark("antigravity"))

    let usageClient: AntigravityUsageClient
    let discovery: LanguageServerDiscovery
    let dbUsageScanner: AntigravityDbUsageScanner
    let now: @Sendable () -> Date
    let pricing: @Sendable () async -> ModelPricing

    private static let usageSourceNote = "From your Antigravity conversations (estimated)"

    /// The processes that serve Antigravity's quota RPC, best source first: the app's language server,
    /// the `agy` CLI (including the ACP agent T3 Code runs, `agy acp`), and that agent under its
    /// `antigravity` name, where the subcommand keeps the app's own processes from matching.
    private static let servers: [LanguageServerDiscovery.Options] = [
        .init(
            processName: "language_server",
            markers: ["antigravity", "antigravity-ide"],
            csrfFlag: "--csrf_token",
            portFlag: "--extension_server_port"
        ),
        .init(processName: "agy", markers: [], csrfFlag: "", portFlag: nil),
        .init(processName: "antigravity", markers: [], csrfFlag: "", portFlag: nil, subcommand: "acp")
    ]

    init(
        usageClient: AntigravityUsageClient = AntigravityUsageClient(),
        discovery: LanguageServerDiscovery = LanguageServerDiscovery(),
        dbUsageScanner: AntigravityDbUsageScanner = AntigravityDbUsageScanner(),
        now: @escaping @Sendable () -> Date = Date.init,
        pricing: @escaping @Sendable () async -> ModelPricing = { await ModelPricingStore.shared.current() }
    ) {
        self.usageClient = usageClient
        self.discovery = discovery
        self.dbUsageScanner = dbUsageScanner
        self.now = now
        self.pricing = pricing
    }

    var widgetDescriptors: [WidgetDescriptor] {
        [
            .percent(id: AntigravityMetric.geminiID, provider: provider, title: AntigravityMetric.sessionLabel, sessionStartSignal: .zeroUsage)
                .exportingLimit("geminiSession", unit: "percent"),
            .percent(id: AntigravityMetric.geminiWeeklyID, provider: provider, title: AntigravityMetric.weeklyLabel)
                .exportingLimit("geminiWeekly", unit: "percent"),
            .percent(id: AntigravityMetric.argonWeeklyID, provider: provider, title: AntigravityMetric.argonWeeklyLabel)
                .exportingLimit("argonWeekly", unit: "percent"),
            .percent(id: AntigravityMetric.claudeID, provider: provider, title: AntigravityMetric.claudeLabel, sessionStartSignal: .zeroUsage)
                .exportingLimit("nonGeminiSession", unit: "percent"),
            .percent(id: AntigravityMetric.claudeWeeklyID, provider: provider, title: AntigravityMetric.claudeWeeklyLabel)
                .exportingLimit("nonGeminiWeekly", unit: "percent"),
            .usageTrend(provider: provider)
                .exportingHistory(
                    scope: .machineLocal,
                    estimatedCost: true,
                    sourceNote: Self.usageSourceNote
                )
        ] + WidgetDescriptor.spendTiles(provider: provider)
    }

    /// No login is involved: `refresh()` reads only Antigravity's local stores and running servers, so
    /// finding either one means Antigravity is used on this Mac.
    func hasLocalCredentials() async -> Bool {
        if await dbUsageScanner.hasStores() { return true }
        return await loadOffMainActor { [discovery, servers = Self.servers] in
            servers.contains { !discovery.discoverAll($0).isEmpty }
        }
    }

    func refresh() async -> ProviderSnapshot {
        let live = await probe()
        let refreshedAt = now()

        var lines = live?.lines ?? []
        var usageHistory: ProviderUsageHistory?
        if let scan = await dbUsageScanner.scan(daysBack: 30, now: refreshedAt, pricing: await pricing()) {
            usageHistory = ProviderUsageHistory(
                series: scan.series,
                modelUsage: scan.modelUsage,
                unknownModelsByDay: scan.unknownModelsByDay
            )
            SpendTileMapper.appendTokenUsage(
                scan.series,
                to: &lines,
                now: refreshedAt,
                unknownModelsByDay: scan.unknownModelsByDay,
                modelUsage: scan.modelUsage,
                modelSourceNote: Self.usageSourceNote
            )
            SpendTileMapper.appendUsageTrend(
                scan.series,
                to: &lines,
                now: refreshedAt,
                note: Self.usageSourceNote
            )
        }
        // A server that reports no quotas is still an answer. Without one, there must be local usage to
        // show: a scan can also find only models it can't price, which gives no rows.
        guard live != nil || !lines.isEmpty else {
            return ProviderSnapshot.error(provider: provider, error: AntigravityError.notRunning)
        }

        return ProviderSnapshot.make(
            provider: provider,
            plan: live?.plan,
            lines: lines,
            refreshedAt: refreshedAt,
            usageHistory: usageHistory,
            // The quota rows read "No data" until a server answers; the header says how to get them back.
            warning: live == nil ? AntigravityError.notRunning.errorDescription : nil
        )
    }

    // MARK: - Language server

    private struct LiveQuotas {
        var plan: String?
        var lines: [MetricLine]
    }

    /// The first usable answer from a running server. Several can run at once (a terminal `agy` beside
    /// T3 Code's agent), so one that refuses or fails doesn't hide the next.
    private func probe() async -> LiveQuotas? {
        // T3 Code's `agy acp` matches two of the searches, since its data folder's path says "antigravity".
        var probedPIDs: Set<Int32> = []
        for options in Self.servers {
            let found = await loadOffMainActor { [discovery] in discovery.discoverAll(options) }
            for server in found where probedPIDs.insert(server.pid).inserted {
                if let quotas = await probe(server) { return quotas }
            }
        }
        if !probedPIDs.isEmpty {
            AppLog.warn(LogTag.plugin("antigravity"), "no live quotas: none of the running servers gave a usable answer (pids \(probedPIDs.sorted()))")
        }
        return nil
    }

    private func probe(_ server: LanguageServerDiscovery.Result) async -> LiveQuotas? {
        for endpoint in server.endpoints {
            // The quota summary is authoritative (merged pools + weekly windows), so it goes first.
            // A parsed summary — even one with zero usable buckets — ends the probe: the legacy
            // endpoints below fabricate "fully used" from missing quota info, so an authoritative
            // answer must never fall through to them. Empty lines render as "No data" rows.
            if let summary = await usageClient.callLS(scheme: endpoint.scheme, port: endpoint.port, csrf: endpoint.csrf, method: "RetrieveUserQuotaSummary") {
                if (200..<300).contains(summary.statusCode) {
                    if let lines = AntigravityUsageMapper.parseQuotaSummary(summary.body) {
                        // The plan comes from an independent GetUserStatus call; the summary never
                        // gates on it — a failed plan lookup just leaves the plan blank.
                        var plan: String?
                        if let status = await usageClient.callLS(scheme: endpoint.scheme, port: endpoint.port, csrf: endpoint.csrf, method: "GetUserStatus"),
                           (200..<300).contains(status.statusCode) {
                            plan = AntigravityUsageMapper.parseUserStatus(status.body)?.plan
                        }
                        return LiveQuotas(plan: plan, lines: lines)
                    }
                    // 2xx but not a summary payload — the parser warned; fall to the legacy flow.
                } else if summary.statusCode != 404 {
                    // 404 = a build without the RPC (expected; legacy is the truth there, no retry).
                    // Anything else is surprising enough to say before degrading to 5h-only data.
                    AppLog.warn(LogTag.plugin("antigravity"), "RetrieveUserQuotaSummary HTTP \(summary.statusCode) from port \(endpoint.port); falling back to legacy quota endpoints")
                }
            }

            guard let response = await usageClient.callLS(scheme: endpoint.scheme, port: endpoint.port, csrf: endpoint.csrf, method: "GetUserStatus"),
                  (200..<300).contains(response.statusCode)
            else {
                continue
            }

            if let parsed = AntigravityUsageMapper.parseUserStatus(response.body) {
                let lines = AntigravityUsageMapper.buildLines(parsed.configs)
                if !lines.isEmpty { return LiveQuotas(plan: parsed.plan, lines: lines) }
            }

            // The endpoint answered but GetUserStatus had nothing usable — try the documented fallback.
            if let fallback = await usageClient.callLS(scheme: endpoint.scheme, port: endpoint.port, csrf: endpoint.csrf, method: "GetCommandModelConfigs"),
               (200..<300).contains(fallback.statusCode),
               let configs = AntigravityUsageMapper.parseCommandModelConfigs(fallback.body) {
                let lines = AntigravityUsageMapper.buildLines(configs)
                if !lines.isEmpty { return LiveQuotas(plan: nil, lines: lines) }
            }
        }
        return nil
    }
}
