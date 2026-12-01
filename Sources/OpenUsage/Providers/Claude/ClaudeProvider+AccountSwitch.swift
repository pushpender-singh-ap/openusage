import Foundation

/// The Claude Code login's card follows that login to another account mid-session. See
/// `ClaudeLoginFollower` for which account the card picks and why.
extension ClaudeProvider {
    func pendingAccountSwitch() async -> ProviderAccountSwitch? {
        guard let follower = loginFollower else { return nil }
        return await loadOffMainActor { follower.proposedSwitch() }
    }

    func applyAccountSwitch(_ change: ProviderAccountSwitch) {
        guard let follower = loginFollower, follower.apply(change) else { return }
        rebind(to: follower.currentIdentity)
        let account = ProviderAccountID.make(family: "claude", identityKey: follower.currentIdentity)
        AppLog.info(LogTag.auth("claude"), "Claude Code login switched accounts; \(provider.id) now shows \(account)")
    }
}
