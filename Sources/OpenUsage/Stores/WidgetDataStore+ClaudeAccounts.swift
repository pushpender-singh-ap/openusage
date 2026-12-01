import Foundation

/// The Combine Token Usage setting: every Claude account's local token usage (Today, Yesterday,
/// Last 30 Days, Usage Trend) shown on one card — the personal account by default — and hidden on the
/// other Claude cards. Each session already counts on exactly one card, so the sum never counts usage
/// twice and Total Spend doesn't change. Only the rendered view combines; `localSnapshots`, the cache,
/// and the iCloud file keep each account separate, so turning the setting off restores them as they were.
extension WidgetDataStore {
    /// Enabled Claude cards, in registry order.
    var claudeCardIDs: [String] {
        registry.providers.map(\.id).filter {
            ProviderAccountID.family(of: $0) == "claude" && isProviderEnabled($0)
        }
    }

    /// The card showing every Claude account's token usage right now, or `nil` while each card shows
    /// its own (the setting is off, or fewer than two Claude cards are on).
    var combinedClaudeTarget: String? {
        guard combinesClaudeAccounts else { return nil }
        let cards = claudeCardIDs
        guard cards.count > 1 else { return nil }
        if let chosen = combinedClaudeCardID, cards.contains(chosen) { return chosen }
        return defaultCombinedClaudeCardID
    }

    /// The personal account's card (a Free, Pro, or Max plan), else the first Claude card.
    var defaultCombinedClaudeCardID: String? {
        let cards = claudeCardIDs
        return cards.first { Self.isPersonalClaudePlan(localSnapshots[$0]?.plan) } ?? cards.first
    }

    /// Whether this card's token rows moved to the combined card, so the dashboard hides them there.
    func showsUsageHistoryElsewhere(_ providerID: String) -> Bool {
        guard let target = combinedClaudeTarget else { return false }
        return providerID != target && claudeCardIDs.contains(providerID)
    }

    /// Claude's individual plans, as opposed to a Team or Enterprise organization.
    static func isPersonalClaudePlan(_ plan: String?) -> Bool {
        guard let name = plan?.split(separator: " ").first?.lowercased() else { return false }
        return ["free", "pro", "max"].contains(name)
    }

    /// Adds every enabled Claude card's history onto `target` and removes it from the other cards.
    /// `acrossMacs`: the histories already include other Macs (iCloud Sync), which the note mentions.
    func combiningClaudeAccounts(
        _ snapshots: [String: ProviderSnapshot],
        into target: String,
        acrossMacs: Bool
    ) -> [String: ProviderSnapshot] {
        let cards = claudeCardIDs
        var result = snapshots
        for id in cards where id != target {
            if let snapshot = result[id] { result[id] = Self.withoutUsageHistory(snapshot) }
        }
        let histories = cards.compactMap { snapshots[$0]?.usageHistory }
        guard !histories.isEmpty,
              let descriptor = registry.historyDescriptorsByProvider[target],
              let provider = registry.provider(id: target)
        else { return result }
        let renderDate = now()
        let base = snapshots[target] ?? ProviderSnapshot(
            providerID: target,
            displayName: provider.displayName,
            lines: [],
            refreshedAt: cards.compactMap { snapshots[$0]?.refreshedAt }.max() ?? renderDate
        )
        result[target] = UsageHistorySnapshotRenderer.render(
            local: base,
            history: UsageHistoryAggregator.combined(histories, now: renderDate),
            descriptor: descriptor,
            now: renderDate,
            across: acrossMacs ? "your Macs and Claude accounts" : "your Claude accounts"
        )
        return result
    }

    /// The snapshot without its local-history rows and history: what a card shows once its token
    /// usage moved to the combined card.
    static func withoutUsageHistory(_ snapshot: ProviderSnapshot) -> ProviderSnapshot {
        var result = snapshot
        result.lines.removeAll { UsageHistorySnapshotRenderer.historyLabels.contains($0.label) }
        result.usageHistory = nil
        return result
    }
}
