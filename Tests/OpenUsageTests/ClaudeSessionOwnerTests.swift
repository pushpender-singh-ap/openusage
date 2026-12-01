import XCTest
@testable import OpenUsage

/// Current Claude Code stamps each session with the account it ran under (`session-owner`). Before
/// OpenUsage read it, plain terminal sessions counted on whichever account Claude Code was signed in to
/// now, so after switching to a Team account the Team card showed the Personal account's whole history.
final class ClaudeSessionOwnerTests: XCTestCase {
    func testSessionOwnerRecordNamesTheSessionsAccount() {
        let data = Data(([
            Self.owner(account: "USER-P", organization: "ORG-P"),
            #"{"type":"user","message":{"content":"hi"}}"#
        ].joined(separator: "\n")).utf8)

        XCTAssertEqual(ClaudeSessionIdentity.parse(data), .owned(organizationID: "org-p", accountID: "user-p"))
    }

    func testLatestOwnerWinsAfterAMidSessionLogin() {
        let data = Data(([
            Self.owner(account: "user-p", organization: "org-p"),
            #"{"type":"assistant"}"#,
            Self.owner(account: "user-t", organization: "org-t", via: "login"),
        ].joined(separator: "\n")).utf8)

        XCTAssertEqual(ClaudeSessionIdentity.parse(data), .owned(organizationID: "org-t", accountID: "user-t"))
    }

    func testSessionOwnerOutranksBridgeRecords() {
        let conflictingBridge = #"{"ownerOrganizationUuid":"org-a"}"# + "\n" + #"{"ownerOrganizationUuid":"org-b"}"#
        let withOwner = conflictingBridge + "\n" + Self.owner(account: "user-p", organization: "org-p")

        XCTAssertEqual(ClaudeSessionIdentity.parse(Data(conflictingBridge.utf8)), .conflicted)
        XCTAssertEqual(ClaudeSessionIdentity.parse(Data(withOwner.utf8)), .owned(organizationID: "org-p", accountID: "user-p"))
    }

    func testTextThatOnlyMentionsTheRecordIsNotAnOwner() {
        let data = Data(([
            #"{"type":"user","message":{"content":"what is a \"session-owner\" record?"}}"#,
            #"{"type":"attachment","name":"session-owner","accountUuid":"user-x","organizationUuid":"org-x"}"#,
        ].joined(separator: "\n")).utf8)

        XCTAssertEqual(ClaudeSessionIdentity.parse(data), .unattributed)
    }

    static func owner(account: String, organization: String, via: String? = nil) -> String {
        let suffix = via.map { #","via":"\#($0)""# } ?? ""
        return #"{"type":"session-owner","accountUuid":"\#(account)","organizationUuid":"\#(organization)","sessionId":"s"\#(suffix)}"#
    }
}

/// Personal and Team cards each count the sessions their account ran, whichever account Claude Code is
/// signed in to now. Sessions from an account without a card still count once, never twice or nowhere.
final class ClaudeSessionOwnerHistoryTests: XCTestCase {
    private let personal = "user-p|org-p"
    private let team = "user-t|org-t"

    func testEachCardCountsTheSessionsItsAccountRan() async throws {
        let fixture = try makeHome(signedIn: team)
        let teamCard = scanner(fixture, owner: team, others: [personal], unknownOwners: .include)
        let personalCard = scanner(fixture, owner: personal, others: [team], unknownOwners: .exclude)

        let teamTokens = await tokens(teamCard)
        let personalTokens = await tokens(personalCard)
        XCTAssertEqual(personalTokens, 1_000, "the Personal account's history stays on the Personal card")
        XCTAssertEqual(teamTokens, 10_000 + 100 + 5, "Team's own sessions, the session with no owner, and a no-card account")
    }

    func testAccountWithoutACardCountsOnTheCurrentLoginCardWhenNoLoginCardExists() async throws {
        let fixture = try makeHome(signedIn: team)
        let current = scanner(fixture, owner: team, others: [personal], unknownOwners: .asUnattributed)
        let other = scanner(fixture, owner: personal, others: [team], unknownOwners: .asUnattributed)

        let currentTokens = await tokens(current)
        let otherTokens = await tokens(other)
        XCTAssertEqual(currentTokens, 10_000 + 100 + 5)
        XCTAssertEqual(otherTokens, 1_000)
    }

    func testOnlyCardKeepsSessionsFromAccountsItNeverSaw() async throws {
        let fixture = try makeHome(signedIn: personal)
        let only = ClaudeLogUsageScanner(
            environment: FakeEnvironment([:]), homeDirectory: { fixture },
            incrementalScanner: IncrementalJSONLScanner<ClaudeLogUsageScanner.Entry>(),
            accountUUID: "user-p", organizationUUID: "org-p", allowsUnattributedSessions: true,
            unknownOwners: .include
        )

        let onlyTokens = await tokens(only)
        XCTAssertEqual(onlyTokens, 1_000 + 10_000 + 100 + 5, "a lone card loses nothing when sessions name accounts")
    }

    private func makeHome(signedIn identity: String) throws -> URL {
        let timestamp = OpenUsageISO8601.string(from: Date())
        func line(_ id: String, input: Int) -> String {
            ClaudeLogFixture.usageLine(timestamp: timestamp, input: input, output: 0, messageID: id, requestID: id)
        }
        let home = try ClaudeLogFixture.makeUserHome(claudeFiles: [
            "workspace/personal.jsonl": ClaudeSessionOwnerTests.owner(account: "user-p", organization: "org-p")
                + "\n" + line("personal", input: 1_000),
            "workspace/team.jsonl": ClaudeSessionOwnerTests.owner(account: "user-t", organization: "org-t")
                + "\n" + line("team", input: 10_000),
            "workspace/unowned.jsonl": line("unowned", input: 100),
            "workspace/elsewhere.jsonl": ClaudeSessionOwnerTests.owner(account: "user-x", organization: "org-x")
                + "\n" + line("elsewhere", input: 5),
        ])
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        let parts = identity.split(separator: "|")
        try #"{"oauthAccount":{"accountUuid":"\#(parts[0])","organizationUuid":"\#(parts[1])"}}"#
            .write(to: home.appendingPathComponent(".claude.json"), atomically: true, encoding: .utf8)
        return home
    }

    private func scanner(
        _ home: URL, owner: String, others: Set<String>, unknownOwners: ClaudeUnknownOwnerHandling
    ) -> ClaudeLogUsageScanner {
        let parts = owner.split(separator: "|").map(String.init)
        return ClaudeLogUsageScanner(
            environment: FakeEnvironment([:]), homeDirectory: { home },
            incrementalScanner: IncrementalJSONLScanner<ClaudeLogUsageScanner.Entry>(),
            accountUUID: parts[0], organizationUUID: parts[1],
            otherCardIdentities: others, unknownOwners: unknownOwners
        )
    }

    private func tokens(_ scanner: ClaudeLogUsageScanner) async -> Int? {
        await scanner.scan(now: Date(), pricing: TestPricing.bundled)?.series.daily.first?.totalTokens
    }
}

@MainActor
final class ClaudeSessionOwnerCatalogTests: XCTestCase {
    private let cli = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa|11111111-1111-4111-8111-111111111111"
    private let desktop = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb|22222222-2222-4222-8222-222222222222"

    func testSessionsFromAccountsWithoutACardHaveExactlyOneHome() async {
        let loginCard = card(id: "claude", identity: cli, followsLogin: true)
        let desktopCard = card(id: "claude@abcd1234", identity: desktop, desktop: true)

        let withLoginCard = await policies(ProviderCatalog.make(claudeCards: [loginCard, desktopCard]))
        XCTAssertEqual(withLoginCard.map(\.handling), [.include, .exclude])
        XCTAssertEqual(withLoginCard.map(\.others), [[desktop], [cli]])

        let withoutLoginCard = await policies(ProviderCatalog.make(claudeCards: [
            card(id: "claude", identity: cli), desktopCard,
        ]))
        XCTAssertEqual(withoutLoginCard.map(\.handling), [.asUnattributed, .asUnattributed])

        let onlyCard = await policies(ProviderCatalog.make(claudeCards: [desktopCard]))
        XCTAssertEqual(onlyCard.map(\.handling), [.include])
    }

    private func card(id: String, identity: String, followsLogin: Bool = false, desktop: Bool = false) -> ClaudeAccountCard {
        ClaudeAccountCard(
            id: id, identityKey: identity, organizationID: String(identity.split(separator: "|")[1]),
            displayName: id, usesDesktopCredentials: desktop, allowsUnattributedPiUsage: false,
            followsDefaultLogin: followsLogin
        )
    }

    private func policies(_ providers: [ProviderRuntime]) async -> [(handling: ClaudeUnknownOwnerHandling, others: [String])] {
        var result: [(ClaudeUnknownOwnerHandling, [String])] = []
        for provider in providers.compactMap({ $0 as? ClaudeProvider }) {
            let handling = await provider.logUsageScanner.unknownOwners
            let others = await provider.logUsageScanner.otherCardOwners.map { owner in
                [owner.accountID, owner.organizationID].compactMap { $0 }.joined(separator: "|")
            }
            result.append((handling, others))
        }
        return result
    }
}
