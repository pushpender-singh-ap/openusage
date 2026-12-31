import Foundation

@MainActor
final class ZAIProvider: ProviderRuntime {
    let provider = Provider(
        id: "zai",
        displayName: "Z.ai",
        icon: .providerMark("zai"),
        links: [
            ProviderLink(label: "Dashboard", url: "https://z.ai/manage-apikey/coding-plan/personal/my-plan"),
            ProviderLink(label: "API Keys", url: "https://z.ai/manage-apikey/apikey-list")
        ]
    )

    let authStore: ZAIAuthStore
    let usageClient: ZAIUsageClient
    let now: @Sendable () -> Date
    let pricing: @Sendable () async -> ModelPricing

    static let costEstimateNote = "Approximate API cost: all reported tokens are treated as GLM-5.3 input. "
        + "Input, output, and cached tokens are not separated. This is not your subscription bill."

    init(
        authStore: ZAIAuthStore = ZAIAuthStore(),
        usageClient: ZAIUsageClient = ZAIUsageClient(),
        now: @escaping @Sendable () -> Date = Date.init,
        pricing: @escaping @Sendable () async -> ModelPricing = { await ModelPricingStore.shared.current() }
    ) {
        self.authStore = authStore
        self.usageClient = usageClient
        self.now = now
        self.pricing = pricing
    }

    var widgetDescriptors: [WidgetDescriptor] {
        [
            .percent(id: "zai.session", provider: provider, title: "Session",
                     metricLabel: "Session")
                .exportingLimit("session", unit: "percent"),
            .percent(id: "zai.weekly", provider: provider, title: "Weekly",
                     metricLabel: "Weekly")
                .exportingLimit("weekly", unit: "percent"),
            .boundedCount(id: "zai.webSearches", provider: provider, title: "Web Searches",
                          metricLabel: "Web Searches", limit: 1000, suffix: "searches",
                          periodDurationMs: ZAIUsageMapper.monthlyPeriodMs)
                .exportingLimit("webSearches", unit: "searches")
        ] + WidgetDescriptor.spendTiles(provider: provider, valueTooltipNote: Self.costEstimateNote)
    }

    func hasLocalCredentials() async -> Bool {
        // Same source as `refresh()`: a stored or environment-exported API key.
        await loadOffMainActor { [authStore] in authStore.loadAPIKey() } != nil
    }

    func refresh() async -> ProviderSnapshot {
        let refreshedAt = now()
        guard let auth = await loadOffMainActor({ [authStore] in authStore.loadAPIKey() }) else {
            return ProviderSnapshot.error(provider: provider, error: ZAIAuthError.missingKey)
        }

        // The quota endpoint is required; the subscription endpoint is best-effort (plan name only),
        // so a failure there must not blank out the meters. Both are fetched, and whatever the quota
        // returns is mapped alongside the plan name if the subscription succeeded.
        do {
            let body = try await usageClient.fetchQuota(apiKey: auth.apiKey)
            if ZAIUsageMapper.isNoCodingPlan(body) {
                return ProviderSnapshot.error(provider: provider, error: ZAIUsageError.noCodingPlan)
            }
            let subscription: Data?
            do {
                subscription = try await usageClient.fetchSubscription(apiKey: auth.apiKey)
            } catch {
                AppLog.warn(LogTag.plugin("zai"), "Couldn't load plan name. \(error.localizedDescription)")
                subscription = nil
            }
            let mapped = try ZAIUsageMapper.map(quotaBody: body, subscriptionBody: subscription)
            let history = await loadHistory(apiKey: auth.apiKey, now: refreshedAt)
            var lines = mapped.lines
            if !history.lines.isEmpty {
                lines.removeAll { $0 == .noUsageData }
                lines += history.lines
            }
            return ProviderSnapshot.make(provider: provider, plan: mapped.plan, lines: lines,
                                         refreshedAt: refreshedAt, warning: history.warning)
        } catch {
            return ProviderSnapshot.error(provider: provider, error: error)
        }
    }

    /// History failure must explain the missing rows without hiding healthy quota meters.
    private func loadHistory(apiKey: String, now: Date) async -> (lines: [MetricLine], warning: String?) {
        do {
            let bodies = try await usageClient.fetchModelUsage(apiKey: apiKey, now: now)
            let rates = await pricing()
            let usage = try await loadOffMainActor {
                try ZAIUsageHistoryMapper.map(bodies, now: now, pricing: rates)
            }
            var lines: [MetricLine] = []
            SpendTileMapper.appendTokenUsage(usage, to: &lines, now: now, estimated: true)
            if usage.daily.contains(where: { $0.totalTokens > 0 && $0.costUSD == nil }) {
                let warning = "GLM-5.3 pricing unavailable. Showing Z.ai tokens only."
                AppLog.warn(LogTag.plugin("zai"), warning)
                return (lines, warning)
            }
            return (lines, nil)
        } catch {
            let warning = "Couldn't load Z.ai usage history. \(error.localizedDescription)"
            AppLog.warn(LogTag.plugin("zai"), warning)
            return ([], warning)
        }
    }
}

extension ZAIProvider: APIKeyManaging {
    var apiKeyStatus: APIKeyStatus { authStore.keyStatus() }
    func currentAPIKey() -> String? { authStore.currentAPIKey() }
    func saveAPIKey(_ key: String) throws { try authStore.saveAPIKey(key) }
    func deleteAPIKey() throws { try authStore.deleteAPIKey() }
}
