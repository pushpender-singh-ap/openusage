import XCTest
@testable import OpenUsage

/// Combine Token Usage: every Claude account's Today, Yesterday, Last 30 Days, and Usage Trend on one
/// card (the personal account by default), hidden on the other Claude cards; off shows each account's
/// own usage again. Limits never combine.
@MainActor
final class WidgetDataStoreClaudeCombineTests: XCTestCase {
    private let personalID = "claude"
    private let teamID = "claude@abcd1234"

    func testCombinedUsageShowsOnThePersonalCardOnly() async throws {
        let fixture = makeFixture()
        await fixture.store.refreshAll()
        XCTAssertEqual(todayTokens(fixture.store, teamID), 600)
        XCTAssertEqual(todayTokens(fixture.store, personalID), 1_000)
        let separateTotal = totalSpend(fixture)

        fixture.store.combinesClaudeAccounts = true

        XCTAssertEqual(fixture.store.combinedClaudeTarget, personalID, "the Max plan is the personal account")
        XCTAssertEqual(todayTokens(fixture.store, personalID), 1_600)
        XCTAssertEqual(last30Tokens(fixture.store, personalID), 1_600 + 2_000 + 300)
        XCTAssertNil(fixture.store.snapshots[teamID]?.line(label: "Today"), "Team's tokens moved to Personal")
        XCTAssertNil(fixture.store.snapshots[teamID]?.line(label: "Usage Trend"))
        XCTAssertNotNil(fixture.store.snapshots[teamID]?.line(label: "Session"), "limits stay on each card")
        XCTAssertEqual(sessionUsed(fixture.store, personalID), 20)
        XCTAssertEqual(totalSpend(fixture), separateTotal, "combining never counts usage twice")
    }

    func testTurningItOffShowsEachAccountAgain() async {
        let fixture = makeFixture()
        await fixture.store.refreshAll()
        fixture.store.combinesClaudeAccounts = true
        fixture.store.combinesClaudeAccounts = false

        XCTAssertNil(fixture.store.combinedClaudeTarget)
        XCTAssertEqual(todayTokens(fixture.store, personalID), 1_000)
        XCTAssertEqual(todayTokens(fixture.store, teamID), 600)
        XCTAssertEqual(fixture.store.localSnapshots[teamID]?.usageHistory?.series.daily.count, 2,
                       "each account's own history is kept underneath")
    }

    func testShowOnChoiceIsHonoredWhileItsCardIsOn() async {
        let enabled = FollowLockedSet([personalID, teamID])
        let fixture = makeFixture(isEnabled: { enabled.contains($0) })
        await fixture.store.refreshAll()
        fixture.store.combinesClaudeAccounts = true
        XCTAssertEqual(fixture.store.combinedClaudeCardID, personalID, "turning it on pins the default")

        fixture.store.combinedClaudeCardID = teamID
        XCTAssertEqual(todayTokens(fixture.store, teamID), 1_600)
        XCTAssertNil(fixture.store.snapshots[personalID]?.line(label: "Today"))

        enabled.remove(teamID)
        fixture.store.providerEnablementDidChange()
        XCTAssertNil(fixture.store.combinedClaudeTarget, "one Claude card left: nothing to combine")
        XCTAssertEqual(todayTokens(fixture.store, personalID), 1_000)
    }

    func testDefaultsToThePersonalPlanThenTheFirstCard() {
        XCTAssertTrue(WidgetDataStore.isPersonalClaudePlan("Max 5x"))
        XCTAssertTrue(WidgetDataStore.isPersonalClaudePlan("Pro"))
        XCTAssertTrue(WidgetDataStore.isPersonalClaudePlan("Free"))
        XCTAssertFalse(WidgetDataStore.isPersonalClaudePlan("Team"))
        XCTAssertFalse(WidgetDataStore.isPersonalClaudePlan("Enterprise"))
        XCTAssertFalse(WidgetDataStore.isPersonalClaudePlan(nil))

        let fixture = makeFixture()
        XCTAssertEqual(fixture.store.defaultCombinedClaudeCardID, personalID, "before any plan is known: the first card")
    }

    func testSettingPersistsAcrossLaunchesAndResets() async {
        let fixture = makeFixture()
        await fixture.store.refreshAll()
        fixture.store.combinesClaudeAccounts = true
        fixture.store.combinedClaudeCardID = teamID

        let relaunched = makeFixture(defaults: fixture.defaults, cache: fixture.cache)
        XCTAssertTrue(relaunched.store.combinesClaudeAccounts)
        XCTAssertEqual(relaunched.store.combinedClaudeTarget, teamID)
        XCTAssertEqual(todayTokens(relaunched.store, teamID), 1_600, "the launch paint is already combined")

        relaunched.store.resetDisplaySettings()
        XCTAssertFalse(relaunched.store.combinesClaudeAccounts)
        XCTAssertNil(relaunched.store.combinedClaudeCardID)
    }

    func testDashboardHidesTokenRowsOnTheOtherCards() async {
        let fixture = makeFixture()
        await fixture.store.refreshAll()
        let layout = LayoutStore(
            registry: fixture.store.registry,
            defaults: fixture.defaults,
            defaultMetricIDs: [personalID, teamID].flatMap { ["\($0).session", "\($0).today", "\($0).trend"] }
        )
        layout.hidesUsageHistory = { [store = fixture.store] in store.showsUsageHistoryElsewhere($0) }
        func rows(_ id: String) -> [String] {
            layout.displayGroups.first { $0.provider.id == id }.map {
                ($0.alwaysShownWidgets + $0.expandedWidgets).map(\.descriptorID)
            } ?? []
        }
        XCTAssertEqual(rows(teamID), ["\(teamID).session", "\(teamID).trend", "\(teamID).today"])

        fixture.store.combinesClaudeAccounts = true

        XCTAssertEqual(rows(teamID), ["\(teamID).session"])
        XCTAssertEqual(rows(personalID), ["\(personalID).session", "\(personalID).trend", "\(personalID).today"])
    }

    // MARK: - Fixture

    private struct Fixture {
        let store: WidgetDataStore
        let defaults: UserDefaults
        let cache: ProviderSnapshotCache
        let layoutProviders: [Provider]
    }

    private func makeFixture(
        defaults: UserDefaults? = nil,
        cache: ProviderSnapshotCache? = nil,
        isEnabled: @escaping @MainActor (String) -> Bool = { _ in true }
    ) -> Fixture {
        let defaults = defaults ?? {
            let suite = "WidgetDataStoreClaudeCombineTests.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
            return defaults
        }()
        let cache = cache ?? ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600)
        let personal = ClaudeProvider(provider: ClaudeProvider.makeProvider(id: personalID, displayName: "Claude — Personal"))
        let team = ClaudeProvider(provider: ClaudeProvider.makeProvider(id: teamID, displayName: "Claude — Work"))
        let today = DailyUsageAccumulator.dayKey(from: Date())
        let earlier = DailyUsageAccumulator.dayKey(from: Date().addingTimeInterval(-5 * 86_400))
        let runtimes = [
            runtime(personal, plan: "Max 5x", session: 20, history: [today: 1_000, earlier: 2_000]),
            runtime(team, plan: "Team", session: 40, history: [today: 600, earlier: 300]),
        ]
        let store = WidgetDataStore(
            registry: WidgetRegistry.from([personal, team]),
            providers: runtimes,
            cache: cache,
            defaults: defaults,
            isProviderEnabled: isEnabled
        )
        return Fixture(store: store, defaults: defaults, cache: cache, layoutProviders: [personal.provider, team.provider])
    }

    private func runtime(
        _ card: ClaudeProvider, plan: String, session: Double, history days: [String: Int]
    ) -> TestProviderRuntime {
        let history = ProviderUsageHistory(
            series: DailyUsageSeries(daily: days.sorted { $0.key > $1.key }.map {
                DailyUsageEntry(date: $0.key, totalTokens: $0.value, costUSD: Double($0.value) / 1_000)
            }),
            modelUsage: nil,
            unknownModelsByDay: [:]
        )
        let base = ProviderSnapshot(
            providerID: card.provider.id,
            displayName: card.provider.displayName,
            plan: plan,
            lines: [.progress(label: "Session", used: session, limit: 100, format: .percent)],
            refreshedAt: Date(),
            usageHistory: history
        )
        let descriptor = WidgetRegistry.from([card]).historyDescriptorsByProvider[card.provider.id]!
        return TestProviderRuntime(
            provider: card.provider,
            descriptors: card.widgetDescriptors,
            snapshot: UsageHistorySnapshotRenderer.render(local: base, history: history, descriptor: descriptor, combined: false)
        )
    }

    private func tokens(_ store: WidgetDataStore, _ id: String, _ label: String) -> Int? {
        guard case .values(_, let values, _, _, _, _) = store.snapshots[id]?.line(label: label) else { return nil }
        return values.first { $0.label == "tokens" }.map { Int($0.number) }
    }

    private func todayTokens(_ store: WidgetDataStore, _ id: String) -> Int? { tokens(store, id, "Today") }
    private func last30Tokens(_ store: WidgetDataStore, _ id: String) -> Int? { tokens(store, id, "Last 30 Days") }

    private func sessionUsed(_ store: WidgetDataStore, _ id: String) -> Double? {
        guard case .progress(_, let used, _, _, _, _, _) = store.snapshots[id]?.line(label: "Session") else { return nil }
        return used
    }

    private func totalSpend(_ fixture: Fixture) -> [Double] {
        let total = TotalSpendAggregator.total(for: .last30, providers: fixture.layoutProviders, snapshots: fixture.store.snapshots)
        return [total.totalUSD, total.totalTokens]
    }
}

/// A main-actor set the enablement closure can read while the test changes it.
@MainActor
private final class FollowLockedSet {
    private var ids: Set<String>
    init(_ ids: Set<String>) { self.ids = ids }
    func contains(_ id: String) -> Bool { ids.contains(id) }
    func remove(_ id: String) { ids.remove(id) }
}
