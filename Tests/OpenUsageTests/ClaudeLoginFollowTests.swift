import XCTest
@testable import OpenUsage

/// The Claude Code login's card follows that login to another account mid-session. Before this, the
/// card stayed bound to its launch account: after `claude` signed in to another account, refreshes
/// rejected the new login and kept showing the previous account's limits until OpenUsage restarted.
final class ClaudeLoginFollowerTests: XCTestCase {
    private let accountA = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa|11111111-1111-4111-8111-111111111111"
    private let accountB = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb|22222222-2222-4222-8222-222222222222"
    private let accountC = "cccccccc-cccc-4ccc-8ccc-cccccccccccc|33333333-3333-4333-8333-333333333333"

    func testFollowsANewAccountAndReturnsWhenTheLoginComesBack() throws {
        let login = FollowLocked(resolved(accountA))
        let follower = ClaudeLoginFollower(launchIdentity: accountA, readLogin: { login.value })
        XCTAssertNil(follower.proposedSwitch(), "the launch account needs no switch")

        login.value = resolved(accountB.uppercased())
        let toB = try XCTUnwrap(follower.proposedSwitch())
        XCTAssertEqual(toB, ProviderAccountSwitch(identityKey: accountB, displayName: nil))
        XCTAssertEqual(follower.currentIdentity, accountA, "proposing must not change state")
        XCTAssertTrue(follower.apply(toB))
        XCTAssertFalse(follower.apply(toB))
        XCTAssertNil(follower.proposedSwitch())

        login.value = resolved(accountA)
        let back = try XCTUnwrap(follower.proposedSwitch())
        XCTAssertEqual(back.identityKey, accountA)
        follower.apply(back)
        XCTAssertEqual(follower.currentIdentity, accountA)
        XCTAssertEqual(follower.followedIdentities, [accountB], "a followed account stays in the history")
    }

    func testStepsBackWhenAnotherCardAlreadyShowsTheLogin() throws {
        let login = FollowLocked(resolved(accountC))
        let follower = ClaudeLoginFollower(
            launchIdentity: accountA, coveredIdentities: [accountB], readLogin: { login.value }
        )
        follower.apply(try XCTUnwrap(follower.proposedSwitch()))
        XCTAssertEqual(follower.currentIdentity, accountC)

        login.value = resolved(accountB)
        let back = try XCTUnwrap(follower.proposedSwitch())
        XCTAssertEqual(back.identityKey, accountA, "account B has its own card, so this card returns to A")
        follower.apply(back)
        XCTAssertNil(follower.proposedSwitch())
    }

    func testUnreadableOrSignedOutLoginKeepsTheCurrentAccount() throws {
        let login = FollowLocked(resolved(accountB))
        let follower = ClaudeLoginFollower(launchIdentity: accountA, readLogin: { login.value })
        follower.apply(try XCTUnwrap(follower.proposedSwitch()))

        for outcome in [DefaultAccountObserver.Outcome.absent, .unresolved(reason: "mid-write")] {
            login.value = outcome
            XCTAssertNil(follower.proposedSwitch())
        }
        XCTAssertEqual(follower.currentIdentity, accountB)
    }

    func testRenamesTheCardOnlyWhenCardsAreNamedAfterAccounts() throws {
        let login = FollowLocked(resolved(accountB, label: "b@example.com (Acme)"))
        let single = ClaudeLoginFollower(launchIdentity: accountA, readLogin: { login.value })
        XCTAssertNil(try XCTUnwrap(single.proposedSwitch()).displayName)

        let named = ClaudeLoginFollower(launchIdentity: accountA, namesAccounts: true, readLogin: { login.value })
        let toB = try XCTUnwrap(named.proposedSwitch())
        XCTAssertEqual(toB.displayName, "Claude — Acme")
        named.apply(toB)

        login.value = resolved("dddddddd-dddd-4ddd-8ddd-dddddddddddd", label: "d@example.com")
        XCTAssertEqual(named.proposedSwitch()?.displayName, "Claude: d@example.com")

        login.value = resolved(accountA)
        XCTAssertNil(try XCTUnwrap(named.proposedSwitch()).displayName, "the launch account keeps its own name")
    }

    private func resolved(_ identity: String, label: String? = nil) -> DefaultAccountObserver.Outcome {
        .resolved(identityKey: identity.lowercased(), label: label, anchor: "/tmp/claude")
    }
}

@MainActor
final class ClaudeLoginSwitchTests: XCTestCase {
    private let configDir = "/tmp/claude-login-follow"
    private let userA = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
    private let orgA = "11111111-1111-4111-8111-111111111111"
    private let userB = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
    private let orgB = "22222222-2222-4222-8222-222222222222"
    private let now = Date(timeIntervalSince1970: 1_771_603_200)

    /// The reported bug: Claude Code signed in to account B, but the card kept verifying against A,
    /// rejected B's login, and showed A's limits. After the switch the card verifies and fetches B.
    func testCardFollowsClaudeCodeToAnotherAccountAndFetchesItsLimits() async throws {
        let fixture = makeFixture()
        let first = await fixture.provider.refresh()
        XCTAssertEqual(sessionUsed(first), 20)

        signIn(fixture.files, user: userB, organization: orgB, token: "token-b")
        let stale = await fixture.provider.refresh()
        XCTAssertNil(sessionUsed(stale), "without following, B's login is rejected for A's card")

        let change = await fixture.provider.pendingAccountSwitch()
        XCTAssertEqual(change, ProviderAccountSwitch(identityKey: "\(userB)|\(orgB)", displayName: nil))
        fixture.provider.applyAccountSwitch(try XCTUnwrap(change))
        XCTAssertEqual(fixture.provider.authStore.expectedIdentityKey, "\(userB)|\(orgB)")
        XCTAssertEqual(fixture.provider.authStore.desktopOrganization, orgB)

        let switched = await fixture.provider.refresh()
        XCTAssertEqual(sessionUsed(switched), 70)
        XCTAssertEqual(switched.plan, "Max 20x")
        let pendingAfter = await fixture.provider.pendingAccountSwitch()
        XCTAssertNil(pendingAfter)
    }

    /// Account A's rate-limit cooldown and last-good limits belong to A; B starts fresh.
    func testSwitchDropsThePreviousAccountsCooldownAndLimits() async throws {
        let fixture = makeFixture(rateLimitA: true)
        let limited = await fixture.provider.refresh()
        XCTAssertEqual(limited.warning?.hasPrefix("Updates blocked by Anthropic"), true)

        signIn(fixture.files, user: userB, organization: orgB, token: "token-b")
        let pending = await fixture.provider.pendingAccountSwitch()
        fixture.provider.applyAccountSwitch(try XCTUnwrap(pending))
        let switched = await fixture.provider.refresh()

        XCTAssertNil(switched.warning)
        XCTAssertEqual(sessionUsed(switched), 70)
        XCTAssertEqual(fixture.http.requests.filter { $0.isClaudeUsagePoll }.count, 2)
    }

    private struct Fixture {
        let provider: ClaudeProvider
        let files: FakeFiles
        let http: RoutingHTTPClient
    }

    private func makeFixture(rateLimitA: Bool = false) -> Fixture {
        let files = FakeFiles()
        signIn(files, user: userA, organization: orgA, token: "token-a")
        let accounts = [
            "token-a": (userA, orgA, "default_claude_max_5x"),
            "token-b": (userB, orgB, "default_claude_max_20x"),
        ]
        let http = RoutingHTTPClient { request in
            let token = request.headers["Authorization"]?.replacingOccurrences(of: "Bearer ", with: "") ?? ""
            guard let (user, org, tier) = accounts[token] else {
                return HTTPResponse(statusCode: 401, headers: [:], body: Data())
            }
            if request.url.path == "/api/oauth/profile" {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(
                    #"{"account":{"uuid":"\#(user)"},"organization":{"uuid":"\#(org)","organization_type":"claude_max","rate_limit_tier":"\#(tier)"}}"#.utf8
                ))
            }
            if rateLimitA, token == "token-a" {
                return HTTPResponse(statusCode: 429, headers: ["retry-after": "600"], body: Data())
            }
            let percent = token == "token-a" ? 20 : 70
            return HTTPResponse(statusCode: 200, headers: [:], body: Data(
                #"{"five_hour":{"utilization":\#(percent),"resets_at":"2099-01-01T00:00:00.000Z"}}"#.utf8
            ))
        }
        let environment = FakeEnvironment(["CLAUDE_CONFIG_DIR": configDir])
        let observer = DefaultAccountObserver(
            environment: environment, files: files, keychain: FakeKeychain(),
            homeDirectory: { URL(fileURLWithPath: "/tmp/claude-login-follow-home") }
        )
        let fixedNow = now
        let launchIdentity = "\(userA)|\(orgA)"
        let provider = ClaudeProvider(
            authStore: ClaudeAuthStore(
                environment: environment, files: files, keychain: FakeKeychain(),
                desktopOrganization: orgA, expectedIdentityKey: launchIdentity, now: { fixedNow }
            ),
            usageClient: ClaudeUsageClient(httpClient: http),
            logUsageScanner: ClaudeLogFixture.scanner(home: nil),
            loginFollower: ClaudeLoginFollower(launchIdentity: launchIdentity, readLogin: { observer.observeClaude() }),
            now: { fixedNow },
            pricing: { TestPricing.bundled }
        )
        return Fixture(provider: provider, files: files, http: http)
    }

    /// What `claude` leaves behind after signing in: the credential and the state file naming it.
    private func signIn(_ files: FakeFiles, user: String, organization: String, token: String) {
        files.files[configDir + "/.credentials.json"] =
            #"{"claudeAiOauth":{"accessToken":"\#(token)","refreshToken":"refresh-\#(token)","expiresAt":4102444800000,"subscriptionType":"max","scopes":["user:profile"]}}"#
        files.files[configDir + "/.claude.json"] =
            #"{"oauthAccount":{"accountUuid":"\#(user)","organizationUuid":"\#(organization)","emailAddress":"\#(token)@example.com"}}"#
    }

    private func sessionUsed(_ snapshot: ProviderSnapshot) -> Double? {
        guard case .progress(_, let used, _, _, _, _, _) = snapshot.line(label: "Session") else { return nil }
        return used
    }
}

/// Token counts carry across a switch: the card keeps every session it already counted and adds the
/// new account's, each once.
final class ClaudeLoginFollowHistoryTests: XCTestCase {
    func testFollowedAccountKeepsEarlierSessionsAndAddsItsOwn() async throws {
        let now = Date()
        let timestamp = OpenUsageISO8601.string(from: now)
        func line(_ id: String, input: Int) -> String {
            ClaudeLogFixture.usageLine(timestamp: timestamp, input: input, output: 0, messageID: id, requestID: id)
        }
        let home = try ClaudeLogFixture.makeUserHome(claudeFiles: [
            "workspace/terminal.jsonl": line("terminal", input: 100),
            "workspace/remote-a.jsonl": #"{"ownerOrganizationUuid":"org-a","ownerAccountUuid":"user-a"}"# + "\n" +
                line("remote-a", input: 1_000),
            "workspace/remote-b.jsonl": #"{"ownerOrganizationUuid":"org-b","ownerAccountUuid":"user-b"}"# + "\n" +
                line("remote-b", input: 10_000),
            "workspace/remote-c.jsonl": #"{"ownerOrganizationUuid":"org-c","ownerAccountUuid":"user-c"}"# + "\n" +
                line("remote-c", input: 100_000),
        ])
        func signIn(_ user: String, _ organization: String) throws {
            try #"{"oauthAccount":{"accountUuid":"\#(user)","organizationUuid":"\#(organization)"}}"#
                .write(to: home.appendingPathComponent(".claude.json"), atomically: true, encoding: .utf8)
        }
        let followed = FollowLocked<[String]>([])
        // Several accounts are known, so unattributed sessions count only for the current login's card.
        let scanner = ClaudeLogUsageScanner(
            environment: FakeEnvironment([:]), homeDirectory: { home },
            incrementalScanner: IncrementalJSONLScanner<ClaudeLogUsageScanner.Entry>(),
            accountUUID: "user-a", organizationUUID: "org-a",
            followedIdentities: { followed.value }
        )
        func tokens() async -> Int? {
            await scanner.scan(now: now, pricing: TestPricing.bundled)?.series.daily.first?.totalTokens
        }

        try signIn("user-a", "org-a")
        let before = await tokens()
        XCTAssertEqual(before, 1_100)

        // Claude Code switched to B. Unfollowed, the card would lose the terminal session.
        try signIn("user-b", "org-b")
        let unfollowed = await tokens()
        XCTAssertEqual(unfollowed, 1_000)

        followed.value = ["user-b|org-b"]
        let after = await tokens()
        XCTAssertEqual(after, 11_100, "A's sessions stay and B's are added; C's never count")
    }
}

@MainActor
final class WidgetDataStoreAccountSwitchTests: XCTestCase {
    private let accountA = "user-a|org-a"
    private let accountB = "user-b|org-b"

    func testSwitchShowsTheNewAccountLoadingAndKeepsTokenCounts() async throws {
        let fixture = makeFixture()
        await fixture.store.refresh(providerID: "claude")
        XCTAssertEqual(sessionUsed(fixture.store), 20)
        XCTAssertEqual(fixture.cache.producedByIdentityKey(providerID: "claude"), accountA)

        fixture.runtime.pending = ProviderAccountSwitch(identityKey: accountB, displayName: nil)
        let switched = await fixture.store.followAccountSwitch(for: "claude")

        XCTAssertTrue(switched)
        let loading = try XCTUnwrap(fixture.store.snapshots["claude"])
        XCTAssertNil(loading.line(label: "Session"), "A's limits must leave the card at once")
        XCTAssertNil(loading.plan)
        XCTAssertNotNil(loading.line(label: "Today"), "token counts carry across the switch")
        XCTAssertNotNil(loading.usageHistory)

        // A's snapshot is still TTL-fresh, but it names A, so this automatic refresh must fetch B.
        let outcome = await fixture.store.refresh(providerID: "claude")
        XCTAssertEqual(outcome, .refreshed)
        XCTAssertEqual(fixture.runtime.refreshedIdentities, [accountA, accountB])
        XCTAssertEqual(sessionUsed(fixture.store), 70)
        XCTAssertEqual(fixture.cache.producedByIdentityKey(providerID: "claude"), accountB)
    }

    func testFailedFetchAfterSwitchNeverBringsBackThePreviousAccount() async throws {
        let fixture = makeFixture()
        await fixture.store.refresh(providerID: "claude")
        fixture.runtime.failingIdentities = [accountB]
        fixture.runtime.pending = ProviderAccountSwitch(identityKey: accountB, displayName: nil)

        await fixture.store.refreshSwitchedAccounts()

        XCTAssertEqual(fixture.store.providerErrors["claude"], "B is unavailable")
        XCTAssertNil(fixture.store.snapshots["claude"]?.line(label: "Session"))
        XCTAssertNotNil(fixture.store.snapshots["claude"]?.line(label: "Today"))
    }

    func testOnlyCardsWhoseLoginSwitchedAreRefreshed() async {
        let fixture = makeFixture()
        await fixture.store.refresh(providerID: "claude")

        await fixture.store.refreshSwitchedAccounts()
        XCTAssertEqual(fixture.runtime.refreshedIdentities, [accountA], "no switch, no extra fetch")

        fixture.runtime.pending = ProviderAccountSwitch(identityKey: accountB, displayName: "Claude — B")
        await fixture.store.refreshSwitchedAccounts()
        XCTAssertEqual(fixture.runtime.refreshedIdentities, [accountA, accountB])
        XCTAssertEqual(fixture.store.accountDisplayNames["claude"], "Claude — B")

        fixture.runtime.pending = ProviderAccountSwitch(identityKey: accountA, displayName: nil)
        await fixture.store.refreshSwitchedAccounts()
        XCTAssertNil(fixture.store.accountDisplayNames["claude"], "back on its own account, its own name")
    }

    func testCardIsNeverSwitchedWhileItsRefreshIsRunning() async {
        let fixture = makeFixture()
        fixture.runtime.holdsRefresh = true
        let refresh = Task { await fixture.store.refresh(providerID: "claude") }
        while !fixture.store.refreshingProviderIDs.contains("claude") { await Task.yield() }

        fixture.runtime.pending = ProviderAccountSwitch(identityKey: accountB, displayName: nil)
        let switched = await fixture.store.followAccountSwitch(for: "claude")
        XCTAssertFalse(switched)
        XCTAssertEqual(fixture.runtime.identity, accountA)

        fixture.runtime.releaseRefresh()
        _ = await refresh.value
        let caught = await fixture.store.followAccountSwitch(for: "claude")
        XCTAssertTrue(caught, "the next check catches the switch")
    }

    private struct Fixture {
        let store: WidgetDataStore
        let runtime: FollowingRuntime
        let cache: ProviderSnapshotCache
    }

    private func makeFixture() -> Fixture {
        let suite = "WidgetDataStoreAccountSwitchTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600)
        let runtime = FollowingRuntime(identity: accountA, usage: [accountA: 20, accountB: 70])
        let store = WidgetDataStore(
            registry: WidgetRegistry(providers: [runtime.provider], descriptors: []),
            providers: [runtime],
            cache: cache,
            defaults: defaults,
            providerIdentityKeys: ["claude": accountA]
        )
        return Fixture(store: store, runtime: runtime, cache: cache)
    }

    private func sessionUsed(_ store: WidgetDataStore) -> Double? {
        guard case .progress(_, let used, _, _, _, _, _) = store.snapshots["claude"]?.line(label: "Session") else {
            return nil
        }
        return used
    }
}

@MainActor
final class LayoutStoreAccountNameTests: XCTestCase {
    func testOverrideRenamesTheCardEverywhereTheLayoutListsIt() {
        let suite = "LayoutStoreAccountNameTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let card = ClaudeProvider(provider: ClaudeProvider.makeProvider(id: "claude@abcd1234", displayName: "Claude — Work"))
        let layout = LayoutStore(
            registry: WidgetRegistry.from([card]),
            defaults: defaults,
            defaultMetricIDs: ["claude@abcd1234.session"]
        )
        XCTAssertEqual(layout.displayGroups.first?.provider.displayName, "Claude — Work")

        layout.displayNameOverride = { $0 == "claude@abcd1234" ? "Claude — Home" : nil }

        XCTAssertEqual(layout.displayGroups.first?.provider.displayName, "Claude — Home")
        XCTAssertEqual(layout.provider(id: "claude@abcd1234")?.displayName, "Claude — Home")
        XCTAssertEqual(layout.customizeProviderRows.first?.provider.displayName, "Claude — Home")
        XCTAssertEqual(layout.customizeDetail(for: "claude@abcd1234")?.provider.displayName, "Claude — Home")
    }
}

@MainActor
final class ClaudeLoginFollowCatalogTests: XCTestCase {
    private let cli = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa|11111111-1111-4111-8111-111111111111"
    private let desktop = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb|22222222-2222-4222-8222-222222222222"

    func testOnlyTheClaudeCodeLoginCardFollowsAndStepsAsideForOtherCards() {
        let cliCard = ClaudeAccountCard(
            id: "claude", identityKey: cli, organizationID: "11111111-1111-4111-8111-111111111111",
            displayName: "Claude — Personal", usesDesktopCredentials: false, allowsUnattributedPiUsage: false,
            followsDefaultLogin: true
        )
        let desktopCard = ClaudeAccountCard(
            id: "claude@abcd1234", identityKey: desktop, organizationID: "22222222-2222-4222-8222-222222222222",
            displayName: "Claude — Work", usesDesktopCredentials: true, allowsUnattributedPiUsage: false
        )
        let providers = ProviderCatalog.make(claudeCards: [cliCard, desktopCard]).compactMap { $0 as? ClaudeProvider }

        XCTAssertEqual(providers.map { $0.loginFollower != nil }, [true, false])
        let follower = providers.first?.loginFollower
        XCTAssertEqual(follower?.launchIdentity, cli)
        XCTAssertEqual(follower?.coveredIdentities, [desktop])
        XCTAssertEqual(follower?.namesAccounts, true)

        let single = ProviderCatalog.make(claudeCards: [cliCard]).compactMap { $0 as? ClaudeProvider }
        XCTAssertEqual(single.first?.loginFollower?.namesAccounts, false, "a lone card is just \"Claude\"")
    }
}

/// A provider whose login can be pointed at another account by the test, with one usage figure per
/// account. `holdsRefresh` parks a refresh until `releaseRefresh()`.
@MainActor
private final class FollowingRuntime: ProviderRuntime {
    let provider = ClaudeProvider.makeProvider()
    let widgetDescriptors: [WidgetDescriptor] = []
    private(set) var identity: String
    private let usage: [String: Double]
    var pending: ProviderAccountSwitch?
    var failingIdentities: Set<String> = []
    var holdsRefresh = false
    private var release: CheckedContinuation<Void, Never>?
    private(set) var refreshedIdentities: [String] = []

    init(identity: String, usage: [String: Double]) {
        self.identity = identity
        self.usage = usage
    }

    func pendingAccountSwitch() async -> ProviderAccountSwitch? {
        pending.flatMap { $0.identityKey == identity ? nil : $0 }
    }

    func applyAccountSwitch(_ change: ProviderAccountSwitch) {
        identity = change.identityKey
        pending = nil
    }

    func releaseRefresh() {
        holdsRefresh = false
        release?.resume()
        release = nil
    }

    func refresh() async -> ProviderSnapshot {
        if holdsRefresh {
            await withCheckedContinuation { release = $0 }
        }
        refreshedIdentities.append(identity)
        if failingIdentities.contains(identity) {
            return ProviderSnapshot.error(provider: provider, message: "B is unavailable")
        }
        let history = ProviderUsageHistory(
            series: DailyUsageSeries(daily: [DailyUsageEntry(date: "2026-12-01", totalTokens: 1_200, costUSD: 3)]),
            modelUsage: nil,
            unknownModelsByDay: [:]
        )
        return ProviderSnapshot(
            providerID: provider.id,
            displayName: provider.displayName,
            plan: identity == "user-a|org-a" ? "Max 5x" : "Max 20x",
            lines: [
                .progress(label: "Session", used: usage[identity] ?? 0, limit: 100, format: .percent),
                .values(label: "Today", values: [MetricValue(number: 1_200, kind: .count, label: "tokens")]),
            ],
            refreshedAt: Date(),
            usageHistory: history
        )
    }
}

private final class FollowLocked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
