import Foundation
import os

/// Keeps the Claude Code login's card on whichever account Claude Code is signed in to right now.
///
/// Accounts are discovered at launch, so this card used to stay bound to the account it launched with:
/// after Claude Code switched accounts, the card rejected the new login and kept showing the previous
/// account's limits (through Claude Desktop) until OpenUsage restarted. The follower re-reads the
/// account Claude Code names in its state file (local only, never the network) and moves the card to
/// it. When another card already shows that account, the card goes back to its own account instead, so
/// one account never appears twice.
///
/// `proposedSwitch()` runs off the main actor and never changes state; the provider calls `apply(_:)`
/// on the main actor between refreshes.
final class ClaudeLoginFollower: Sendable {
    private struct State: Sendable {
        var current: String
        /// Accounts followed this session besides the launch one, in the order first followed.
        var followed: [String]
    }

    let launchIdentity: String
    let coveredIdentities: Set<String>
    let namesAccounts: Bool
    private let readLogin: @Sendable () -> DefaultAccountObserver.Outcome
    private let state: OSAllocatedUnfairLock<State>

    /// `coveredIdentities`: accounts other cards already show. `namesAccounts`: whether cards are named
    /// after their account (several Claude cards), so following another account renames this card.
    init(
        launchIdentity: String,
        coveredIdentities: Set<String> = [],
        namesAccounts: Bool = false,
        readLogin: @escaping @Sendable () -> DefaultAccountObserver.Outcome = {
            DefaultAccountObserver().observeClaude()
        }
    ) {
        let launch = launchIdentity.lowercased()
        self.launchIdentity = launch
        self.coveredIdentities = Set(coveredIdentities.map { $0.lowercased() }).subtracting([launch])
        self.namesAccounts = namesAccounts
        self.readLogin = readLogin
        self.state = OSAllocatedUnfairLock(initialState: State(current: launch, followed: []))
    }

    /// The account the card answers for right now.
    var currentIdentity: String { state.withLock { $0.current } }

    /// Accounts the card followed this session besides its own. Their local history stays on the card,
    /// so switching accounts never removes token counts that were already shown.
    var followedIdentities: [String] { state.withLock { $0.followed } }

    /// The switch Claude Code's current login calls for, or `nil` when the card should stay where it is.
    /// An unreadable or signed-out login keeps the current account: the refresh reports that state, and
    /// a state file caught mid-write must not bounce the card between accounts.
    func proposedSwitch() -> ProviderAccountSwitch? {
        guard case let .resolved(identityKey, label, _) = readLogin() else { return nil }
        let login = identityKey.lowercased()
        let target = login == launchIdentity || coveredIdentities.contains(login) ? launchIdentity : login
        guard target != currentIdentity else { return nil }
        let displayName = namesAccounts && target != launchIdentity
            ? ProviderAccountAssembly.defaultLoginDisplayName(identityKey: target, label: label)
            : nil
        return ProviderAccountSwitch(identityKey: target, displayName: displayName)
    }

    /// Records a switch. `false` when the card already answers for that account.
    @discardableResult
    func apply(_ change: ProviderAccountSwitch) -> Bool {
        let target = change.identityKey.lowercased()
        return state.withLock { state in
            guard state.current != target else { return false }
            state.current = target
            if target != launchIdentity, !state.followed.contains(target) {
                state.followed.append(target)
            }
            return true
        }
    }
}
