import Foundation

/// A card that follows a login (the Claude Code login's card) moving to another account mid-session.
/// The provider decides which account (`ProviderRuntime.pendingAccountSwitch`); the store makes the
/// card answer for it everywhere: the cache stamp, iCloud ownership, the name, and what's on screen.
extension WidgetDataStore {
    /// Opening the popover and each scheduler pass ask whether a login switched accounts — a local read,
    /// no network. A card that switched shows the new account loading and refreshes right away; every
    /// other card keeps its schedule.
    func refreshSwitchedAccounts() async {
        for providerID in registry.providers.map(\.id) where isProviderEnabled(providerID) {
            guard await followAccountSwitch(for: providerID) else { continue }
            await refresh(providerID: providerID, checksAccountSwitch: false)
        }
    }

    /// Moves the card to the account its login names now. Never runs while the card is refreshing, so
    /// a fetch can't change accounts halfway through; a switch it skips is caught by the next check.
    /// Returns whether the card switched.
    @discardableResult
    func followAccountSwitch(for providerID: String) async -> Bool {
        guard let provider = providersByID[providerID],
              !refreshingProviderIDs.contains(providerID),
              accountSwitchChecks.insert(providerID).inserted
        else { return false }
        defer { accountSwitchChecks.remove(providerID) }
        // Re-checked after the read: a refresh that started meanwhile owns the card until it finishes.
        guard let change = await provider.pendingAccountSwitch(),
              !refreshingProviderIDs.contains(providerID), !Task.isCancelled
        else { return false }
        provider.applyAccountSwitch(change)
        showAccountSwitch(change, for: providerID)
        return true
    }

    /// Shows the card loading the new account: the previous account's limits, plan, and notices leave
    /// the screen at once, and its cached snapshot no longer counts as fresh (its stamp names the old
    /// account). Local token history stays — it carries across the switch.
    private func showAccountSwitch(_ change: ProviderAccountSwitch, for providerID: String) {
        providerIdentityKeys[providerID] = change.identityKey
        accountDisplayNames[providerID] = change.displayName
        providerErrors[providerID] = nil
        failureRetryAfter[providerID] = nil
        if let previous = localSnapshots[providerID] {
            localSnapshots[providerID] = Self.historyOnly(previous)
        }
        requestSnapshotRebuild()
    }

    /// The snapshot's local-history rows (spend tiles and trend) and history, without live data.
    static func historyOnly(_ snapshot: ProviderSnapshot) -> ProviderSnapshot {
        ProviderSnapshot(
            providerID: snapshot.providerID,
            displayName: snapshot.displayName,
            lines: snapshot.lines.filter { UsageHistorySnapshotRenderer.historyLabels.contains($0.label) },
            refreshedAt: snapshot.refreshedAt,
            usageHistory: snapshot.usageHistory
        )
    }
}
