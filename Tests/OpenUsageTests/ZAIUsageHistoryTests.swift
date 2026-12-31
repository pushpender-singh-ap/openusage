import XCTest
@testable import OpenUsage

private func historyBody(_ json: String) -> Data { Data(json.utf8) }

private func historyResponse(_ json: String, status: Int = 200) -> HTTPResponse {
    HTTPResponse(statusCode: status, headers: [:], body: historyBody(json))
}

private func hourlyJSON(_ samples: [(time: String, tokens: Int)], includeRollups: Bool = true) -> String {
    let times = samples.map { "\"\($0.time)\"" }.joined(separator: ",")
    let counts = samples.map { String($0.tokens) }.joined(separator: ",")
    if !includeRollups {
        return #"{"code":200,"success":true,"data":{"x_time":[\#(times)],"tokensUsage":[\#(counts)]}}"#
    }
    let total = samples.reduce(0) { $0 + $1.tokens }
    return """
    {"code":200,"success":true,"data":{
      "granularity":"hourly",
      "x_time":[\(times)],
      "tokensUsage":[\(counts)],
      "totalUsage":{"totalTokensUsage":\(total)},
      "modelDataList":[{"modelName":"GLM-5.3","tokensUsage":[\(counts)]}]
    }}
    """
}

private func requestWindow(_ request: HTTPRequest) throws -> (start: String, end: String) {
    let items = try XCTUnwrap(URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems)
    return (try XCTUnwrap(items.first { $0.name == "startTime" }?.value),
            try XCTUnwrap(items.first { $0.name == "endTime" }?.value))
}

/// Same shape as the verified hourly endpoint; values are synthetic. The nested totals and per-model
/// counts must not be added to the already aggregated hourly series.
private let olderHourlyHistory = hourlyJSON([
    ("2026-09-28 07:00", 9_000),   // 2026-09-27 23:00 UTC (outside window)
    ("2026-09-28 08:00", 40_000),  // 2026-09-28 00:00 UTC
    ("2026-09-28 09:00", 60_000),  // 2026-09-28 01:00 UTC
    ("2026-10-27 18:00", 120_000), // 2026-10-27 10:00 UTC
])

private let newerHourlyHistory = hourlyJSON([
    ("2026-10-28 07:00", 80_000),  // 2026-10-27 23:00 UTC (same local day as 2026-10-27 18:00 UTC+8)
    ("2026-10-28 08:00", 80_000),  // 2026-10-28 00:00 UTC
    ("2026-10-28 20:00", 220_000), // 2026-10-28 12:00 UTC (exact now)
    ("2026-10-28 21:00", 5_000),   // 2026-10-28 13:00 UTC (future same day)
    ("2026-10-29 08:00", 9_000),   // 2026-10-29 00:00 UTC (future next day)
])

private let historyPricing = ModelPricing(
    supplement: PricingSupplement(pricing: [
        "glm-5.3": ModelRates(inputPerMillion: 1.4, outputPerMillion: 4.4,
                              cacheWritePerMillion: 1.4, cacheReadPerMillion: 0.26,
                              inputAbove200kPerMillion: 99)
    ]),
    primary: PricingCatalog(), secondary: PricingCatalog()
)

final class ZAIUsageHistoryMapperTests: XCTestCase {
    private var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }
    private var now: Date { utcCalendar.date(from: DateComponents(year: 2026, month: 10, day: 28, hour: 12))! }

    func testHourlySeriesAggregatesAcrossBodiesWithoutInventingCostClipsWindowAndTrimsFuture() throws {
        // Pass chunks out of order to ensure sorting and cross-body same-day aggregation do not depend on order.
        let series = try ZAIUsageHistoryMapper.map(
            [historyBody(newerHourlyHistory), historyBody(olderHourlyHistory)],
            now: now,
            calendar: utcCalendar
        )
        XCTAssertEqual(series.daily.map(\.date), ["2026-09-28", "2026-10-27", "2026-10-28"])
        XCTAssertEqual(series.daily.map(\.totalTokens), [100_000, 200_000, 300_000])
        XCTAssertTrue(series.daily.allSatisfy { $0.costUSD == nil })
    }

    func testDec31IST2242IncludesJan1AndPriorDayServerHours() throws {
        var ist = Calendar(identifier: .gregorian)
        ist.timeZone = TimeZone(identifier: "Asia/Kolkata")!
        let istNow = try XCTUnwrap(
            ist.date(from: DateComponents(year: 2026, month: 12, day: 31, hour: 22, minute: 42))
        )
        let body = hourlyJSON([
            ("2026-12-30 02:00", 10_000), // 2026-12-29 23:30 IST
            ("2026-12-30 03:00", 20_000), // 2026-12-30 00:30 IST
            ("2026-12-31 02:00", 30_000), // 2026-12-30 23:30 IST
            ("2026-12-31 03:00", 40_000), // 2026-12-31 00:30 IST
            ("2027-01-01 00:00", 50_000), // 2026-12-31 21:30 IST
            ("2027-01-01 01:00", 60_000), // 2026-12-31 22:30 IST
            ("2027-01-01 02:00", 70_000), // 2026-12-31 23:30 IST (future)
            ("2027-01-01 03:00", 80_000), // 2027-01-01 00:30 IST (future)
        ])

        let series = try ZAIUsageHistoryMapper.map([historyBody(body)], now: istNow, calendar: ist)
        XCTAssertEqual(series.daily.map(\.date), ["2026-12-29", "2026-12-30", "2026-12-31"])
        XCTAssertEqual(series.daily.map(\.totalTokens), [10_000, 50_000, 150_000])
    }

    func testLocalMidnightAndDSTFallBackMapServerHoursToLocalDay() throws {
        var la = Calendar(identifier: .gregorian)
        la.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let laNow = try XCTUnwrap(
            la.date(from: DateComponents(year: 2026, month: 11, day: 2, hour: 1, minute: 30))
        )
        let body = hourlyJSON([
            ("2026-11-01 14:00", 1_000),   // 2026-10-31 23:00 PDT
            ("2026-11-01 15:00", 2_000),   // 2026-11-01 00:00 PDT
            ("2026-11-01 16:00", 4_000),   // 2026-11-01 01:00 PDT (repeated local hour, distinct UTC+8)
            ("2026-11-01 17:00", 8_000),   // 2026-11-01 01:00 PST
            ("2026-11-02 15:00", 16_000),  // 2026-11-01 23:00 PST
            ("2026-11-02 16:00", 32_000),  // 2026-11-02 00:00 PST
            ("2026-11-02 17:00", 64_000),  // 2026-11-02 01:00 PST
            ("2026-11-02 18:00", 128_000), // 2026-11-02 02:00 PST (future)
        ])

        let series = try ZAIUsageHistoryMapper.map([historyBody(body)], now: laNow, calendar: la)
        XCTAssertEqual(series.daily.map(\.date), ["2026-10-31", "2026-11-01", "2026-11-02"])
        XCTAssertEqual(series.daily.map(\.totalTokens), [1_000, 30_000, 96_000])
    }

    func testInvalidHistoriesFailInsteadOfShowingZeroOrPartialTotals() {
        let invalidSingle = [
            "not-json",
            #"{"data":{"granularity":"daily","x_time":[],"tokensUsage":[]}}"#,
            "{}",
            #"{"success":false,"data":{"x_time":[],"tokensUsage":[]}}"#,
            #"{"data":{"x_time":["2026-10-28 12:00"],"tokensUsage":[]}}"#,
            #"{"data":{"x_time":["2026-10-28 12:00"],"tokensUsage":[null]}}"#,
            #"{"data":{"x_time":["2026-10-28 12:00"],"tokensUsage":[true]}}"#,
            #"{"data":{"x_time":["2026-10-28 12:00"],"tokensUsage":[-1]}}"#,
            #"{"data":{"x_time":["2026-10-28 12:00"],"tokensUsage":[1.5]}}"#,
            #"{"data":{"x_time":["2026-10-28 12:00"],"tokensUsage":[1e30]}}"#,
            #"{"data":{"x_time":["2026-10-28 12:00","2026-10-28 13:00"],"tokensUsage":[9e18,9e18]}}"#,
            #"{"data":{"x_time":["2026-10-28 12:00","2026-10-28 12:00"],"tokensUsage":[1,2]}}"#,
            #"{"data":{"x_time":["2026-02-30 12:00"],"tokensUsage":[1]}}"#,
            #"{"data":{"x_time":["2026-10-28 24:00"],"tokensUsage":[1]}}"#,
            #"{"data":{"x_time":["2026-10-28"],"tokensUsage":[1]}}"#,
            #"{"data":{"x_time":["2026-10-28 12:30"],"tokensUsage":[1]}}"#,
            #"{"data":{"x_time":["2026-10-28 12:00:00"],"tokensUsage":[1]}}"#,
            #"{"data":{"x_time":["2026-10-28 12:00+08:00"],"tokensUsage":[1]}}"#,
        ]
        for json in invalidSingle {
            XCTAssertThrowsError(
                try ZAIUsageHistoryMapper.map([historyBody(json)], now: now, calendar: utcCalendar), json
            ) {
                XCTAssertEqual($0 as? ZAIUsageError, .invalidResponse, json)
            }
        }

        let large = historyBody(#"{"data":{"x_time":["2026-10-28 12:00"],"tokensUsage":[9e18]}}"#)
        let overflow = historyBody(#"{"data":{"x_time":["2026-10-28 13:00"],"tokensUsage":[9e18]}}"#)
        for second in [large, overflow, historyBody("{}")] {
            XCTAssertThrowsError(try ZAIUsageHistoryMapper.map([large, second], now: now, calendar: utcCalendar)) {
                XCTAssertEqual($0 as? ZAIUsageError, .invalidResponse)
            }
        }
    }

    func testApprovedGLMInputApproximationUsesSharedRatesWithoutDailyLongContextSurcharge() throws {
        let series = try ZAIUsageHistoryMapper.map(
            [historyBody(olderHourlyHistory), historyBody(newerHourlyHistory)],
            now: now,
            calendar: utcCalendar,
            pricing: historyPricing
        )
        for (entry, expected) in zip(series.daily, [0.14, 0.28, 0.42]) {
            XCTAssertEqual(try XCTUnwrap(entry.costUSD), expected, accuracy: 0.000001)
        }
    }

    func testExplicitEmptyAndIdleSeriesAreValidWithoutFabricatedSpend() throws {
        for json in [
            hourlyJSON([], includeRollups: false),
            hourlyJSON([("2026-10-28 12:00", 0)], includeRollups: false),
        ] {
            let series = try ZAIUsageHistoryMapper.map([historyBody(json)], now: now, calendar: utcCalendar)
            var lines: [MetricLine] = []
            SpendTileMapper.appendTokenUsage(series, to: &lines, now: now, estimated: false)
            XCTAssertTrue(lines.isEmpty)
        }
    }
}

@MainActor
final class ZAIUsageHistoryProviderTests: XCTestCase {
    private var now: Date { Calendar.current.date(from: DateComponents(year: 2026, month: 10, day: 28, hour: 12))! }

    private func makeDynamicHistoryHandler() -> @Sendable (HTTPRequest) async throws -> HTTPResponse {
        // Generate whole reporting hours in the local morning, independent of the host time zone.
        let formatter = ZAIUsageClient.reportingFormatter("yyyy-MM-dd HH:mm")
        let samples = [(-30, 100_000), (-1, 200_000), (0, 300_000)].map { offset, tokens in
            let date = Calendar.current.date(byAdding: .day, value: offset, to: now)!
            let hour = ZAIUsageClient.reportingCalendar.dateInterval(of: .hour, for: date)!.start
            return (formatter.string(from: hour), tokens)
        }
        return { request in
            let window = try requestWindow(request)
            return historyResponse(hourlyJSON(samples.filter { (window.start...window.end).contains($0.0 + ":00") }))
        }
    }

    func testRefreshAddsAllThreeTokenRowsAndKeepsQuotaMeters() async throws {
        let snapshot = await provider(history: makeDynamicHistoryHandler()).refresh()
        XCTAssertNil(snapshot.warning)
        XCTAssertNil(snapshot.errorCategory)
        XCTAssertNotNil(snapshot.line(label: "Session"))
        XCTAssertEqual(snapshot.refreshedAt, now)
        for (label, expected) in [("Today", 300_000.0), ("Yesterday", 200_000.0), ("Last 30 Days", 600_000.0)] {
            guard case .values(_, let values, _, _, _, _) = snapshot.line(label: label) else {
                return XCTFail("Missing \(label)")
            }
            XCTAssertEqual(values.count, 2)
            let tokens = try XCTUnwrap(values.first { $0.kind == .count })
            let cost = try XCTUnwrap(values.first { $0.kind == .dollars })
            XCTAssertEqual(tokens.number, expected)
            XCTAssertEqual(tokens.label, "tokens")
            XCTAssertFalse(tokens.estimated)
            XCTAssertEqual(cost.number, expected * 1.4 / 1_000_000, accuracy: 0.000001)
            XCTAssertTrue(cost.estimated)
        }
        XCTAssertNil(snapshot.usageHistory, "Account totals must not enter machine-local history sync")
    }

    func testHistoryFailuresWarnWithoutHidingQuotaMeters() async {
        let responses = [
            historyResponse("{}", status: 401), historyResponse("{}", status: 403),
            historyResponse("{}", status: 500), historyResponse("{}"),
            historyResponse(#"{"success":false,"data":{"x_time":[],"tokensUsage":[]}}"#),
        ]
        for response in responses {
            let snapshot = await provider(history: { _ in response }).refresh()
            XCTAssertNotNil(snapshot.line(label: "Session"))
            XCTAssertNil(snapshot.errorCategory)
            XCTAssertTrue(snapshot.warning?.hasPrefix("Couldn't load Z.ai usage history.") == true)
            XCTAssertNil(snapshot.line(label: "Today"))
            XCTAssertNil(snapshot.line(label: "Last 30 Days"))
        }

        let targetEnd = ZAIUsageClient.reportingFormatter("yyyy-MM-dd HH:mm:ss").string(from: now)
        let validHistory = makeDynamicHistoryHandler()
        let partialFailure = await provider(history: { request in
            let window = try requestWindow(request)
            if window.end == targetEnd {
                return historyResponse("{}", status: 500)
            }
            return try await validHistory(request)
        }).refresh()
        XCTAssertNotNil(partialFailure.line(label: "Session"))
        XCTAssertNil(partialFailure.errorCategory)
        XCTAssertTrue(partialFailure.warning?.hasPrefix("Couldn't load Z.ai usage history.") == true)
        XCTAssertNil(partialFailure.line(label: "Today"))
        XCTAssertNil(partialFailure.line(label: "Last 30 Days"))

        let snapshot = await provider(history: { _ in throw URLError(.notConnectedToInternet) }).refresh()
        XCTAssertNotNil(snapshot.line(label: "Session"))
        XCTAssertNotNil(snapshot.warning)
    }

    func testRegisteredZAIHistoryFeedsTopChartAndKeepsEstimateExplanation() async throws {
        let runtime = provider(history: makeDynamicHistoryHandler())
        let registry = WidgetRegistry.from([runtime])
        let suite = "ZAITotalChartTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let layout = LayoutStore(registry: registry, defaults: defaults, storageKey: "layout")
        let store = WidgetDataStore(registry: registry, providers: [runtime],
                                    cache: ProviderSnapshotCache(userDefaults: defaults), defaults: defaults)
        await store.refreshAll()
        XCTAssertEqual(layout.spendCapableProviders.map(\.id), ["zai"])
        for (period, expected) in [(TotalSpendPeriod.today, 300_000.0), (.yesterday, 200_000.0), (.last30, 600_000.0)] {
            let total = TotalSpendAggregator.total(for: period, providers: layout.spendCapableProviders,
                                                   snapshots: store.snapshots)
            XCTAssertEqual(total.projection(for: .tokens).slices.map(\.id), ["zai"])
            XCTAssertEqual(total.projection(for: .tokens).centerValue, expected)
            XCTAssertFalse(total.projection(for: .tokens).isEstimated)
            XCTAssertEqual(total.projection(for: .cost).centerValue, expected * 1.4 / 1_000_000, accuracy: 0.000001)
            XCTAssertEqual(total.projection(for: .costPerMtok).centerValue, 1.4, accuracy: 0.000001)
            XCTAssertTrue(total.projection(for: .cost).isEstimated)
        }
        let descriptor = try XCTUnwrap(registry.descriptor(id: "zai.last30"))
        XCTAssertEqual(store.data(for: descriptor).infoNote, ZAIProvider.costEstimateNote)
        XCTAssertTrue(store.data(for: descriptor).unboundedValueTooltip?.contains("GLM-5.3 input") == true)
        for id in ["zai.today", "zai.yesterday", "zai.last30"] { layout.setMetricEnabled(id, false) }
        XCTAssertEqual(layout.spendCapableProviders.map(\.id), ["zai"], "Hiding rows must not drop chart totals")
        XCTAssertNil(registry.historyDescriptorsByProvider["zai"], "Account totals are not machine-local sync data")
    }

    func testMissingPricingKeepsZAIInTokensChartAndWarnsWithoutInventingCost() async throws {
        let runtime = provider(pricing: .empty, history: makeDynamicHistoryHandler())
        let snapshot = await runtime.refresh()
        XCTAssertEqual(snapshot.warning, "GLM-5.3 pricing unavailable. Showing Z.ai tokens only.")
        let total = TotalSpendAggregator.total(for: .last30, providers: [runtime.provider], snapshots: ["zai": snapshot])
        XCTAssertEqual(total.projection(for: .tokens).centerValue, 600_000)
        XCTAssertTrue(total.projection(for: .cost).isEmpty)
        XCTAssertTrue(total.projection(for: .costPerMtok).isEmpty)
    }

    func testHistoryReplacesNoDataBadgeWhenQuotasAreEmpty() async {
        let snapshot = await provider(
            quota: #"{"data":{"limits":[]}}"#,
            history: makeDynamicHistoryHandler()
        ).refresh()
        XCTAssertNotNil(snapshot.line(label: "Today"))
        XCTAssertNil(snapshot.line(label: "Status"))
    }

    func testClientRequestsHourlyWindowsAcrossNewYearAndDST() async throws {
        let cases = [
            ("Asia/Kolkata", DateComponents(year: 2026, month: 12, day: 31, hour: 22, minute: 42),
             "2026-12-01 02:00:00", "2027-01-01 01:12:00"),
            ("America/Los_Angeles", DateComponents(year: 2026, month: 11, day: 2, hour: 0, minute: 5),
             "2026-10-03 15:00:00", "2026-11-02 16:05:00")
        ]
        for (zone, components, start, end) in cases {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = try XCTUnwrap(TimeZone(identifier: zone))
            let date = try XCTUnwrap(calendar.date(from: components))
            let http = RoutingHTTPClient { request in
                XCTAssertEqual(request.method, "GET")
                XCTAssertEqual(request.url.host, "api.z.ai")
                XCTAssertEqual(request.url.path, ZAIUsageClient.modelUsageURL.path)
                XCTAssertEqual(request.headers["Authorization"], "Bearer test-zai-key")
                return historyResponse(try requestWindow(request).start)
            }
            let bodies = try await ZAIUsageClient(http: http).fetchModelUsage(
                apiKey: "test-zai-key", now: date, calendar: calendar
            )
            let windows = try http.requests.map(requestWindow).sorted { $0.start < $1.start }
            XCTAssertEqual(windows.count, 5)
            XCTAssertEqual(windows.first?.start, start)
            XCTAssertEqual(windows.last?.end, end)
            XCTAssertEqual(Set(bodies), Set(windows.map { historyBody($0.start) }))
            let formatter = ZAIUsageClient.reportingFormatter("yyyy-MM-dd HH:mm:ss")
            for (window, next) in zip(windows, windows.dropFirst()) {
                let from = try XCTUnwrap(formatter.date(from: window.start))
                let through = try XCTUnwrap(formatter.date(from: window.end))
                XCTAssertEqual(through.timeIntervalSince(from), 168 * 3600 - 1)
                XCTAssertEqual(formatter.string(from: through.addingTimeInterval(1)), next.start)
            }
        }
    }

    func testApprovedDefaultsSeedOnDemandOnFreshAndExistingLayoutsWithoutChangingPins() throws {
        let provider = ZAIProvider()
        let registry = WidgetRegistry(providers: [provider.provider], descriptors: provider.widgetDescriptors)
        for existing in [false, true] {
            let suite = "ZAIUsageHistoryTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            if existing {
                let persistence = LayoutPersistence(defaults: defaults, storageKey: "layout")
                persistence.savePlaced([PlacedWidget(descriptorID: "zai.session")])
                persistence.saveSeededDefaults(["zai.session", "zai.weekly", "zai.webSearches"])
                persistence.savePins(["zai.session"])
            }
            let store = LayoutStore(registry: registry, defaults: defaults, storageKey: "layout")
            let historyIDs = ["zai.today", "zai.yesterday", "zai.last30"]
            XCTAssertEqual(Array(store.orderedSupportedMetrics(for: "zai").map(\.id).suffix(4)),
                           ["zai.webSearches"] + historyIDs)
            for id in historyIDs {
                XCTAssertTrue(store.isMetricEnabled(id))
                XCTAssertTrue(store.expandedMetricIDs.contains(id))
                XCTAssertFalse(store.isPinned(id))
            }
            XCTAssertFalse(store.expandedMetricIDs.contains("zai.session"))
            XCTAssertEqual(store.spendCapableProviders.map(\.id), ["zai"])
            if existing {
                XCTAssertEqual(store.pinnedMetricIDs, ["zai.session"])
                XCTAssertFalse(store.isMetricEnabled("zai.weekly"), "Preserve previous opt-outs")
            }
            store.setMetricEnabled("zai.today", false)
            let reloaded = LayoutStore(registry: registry, defaults: defaults, storageKey: "layout")
            XCTAssertFalse(reloaded.isMetricEnabled("zai.today"), "Seed once, then respect customization")
        }
    }

    private func provider(
        quota: String = #"{"data":{"limits":[{"type":"CREDIT_LIMIT","unit":3,"number":5,"percentage":25}]}}"#,
        pricing: ModelPricing = historyPricing,
        history: @escaping @Sendable (HTTPRequest) async throws -> HTTPResponse
    ) -> ZAIProvider {
        let date = now
        return ZAIProvider(
            authStore: ZAIAuthStore(files: FakeFiles(), environment: FakeEnvironment(["ZAI_API_KEY": "test-zai-key"])),
            usageClient: ZAIUsageClient(http: RoutingHTTPClient { request in
                switch request.url.path {
                case ZAIUsageClient.quotaURL.path: return historyResponse(quota)
                case ZAIUsageClient.subscriptionURL.path: return historyResponse(#"{"data":[]}"#)
                case ZAIUsageClient.modelUsageURL.path: return try await history(request)
                default: XCTFail("Unexpected endpoint"); return historyResponse("{}", status: 404)
                }
            }),
            now: { date },
            pricing: { pricing }
        )
    }
}
