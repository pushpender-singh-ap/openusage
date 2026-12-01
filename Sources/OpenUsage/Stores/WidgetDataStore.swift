import Foundation
import Observation

/// A compact staleness hint for a provider's on-screen snapshot. `label` is a short, fixed word
/// ("Outdated") that stays narrow next to long plan names like "Super Grok Heavy", while the precise
/// age lives in `tooltip` ("Last updated 3h 12m ago"), revealed on hover.
struct StalenessHint: Equatable {
    let label: String
    let tooltip: String
}

@MainActor
@Observable
final class WidgetDataStore {
    let registry: WidgetRegistry
    let providersByID: [String: ProviderRuntime]
    private let cache: ProviderSnapshotCache
    private let defaults: UserDefaults
    /// Whether a provider is currently enabled. Injected so the store consults the single
    /// `ProviderEnablementStore` without owning it; defaults to "all enabled" for tests and previews.
    let isProviderEnabled: @MainActor (String) -> Bool
    /// The user's widget order (already enablement-filtered) that drives the menu-bar value. Injected
    /// so the store reads `LayoutStore.visiblePlaced` without owning it; defaults to registry order.
    private let orderedDescriptors: @MainActor () -> [WidgetDescriptor]
    /// Wall clock for refresh deadlines, failure backoff, and snapshot age.
    let now: () -> Date
    /// Monotonic clock for refresh durations, kept separate from wall time so a clock adjustment cannot
    /// produce a negative or wildly inflated provider timing. Tests inject exact ticks.
    let monotonicNow: () -> TimeInterval
    private let slowProviderRefreshThreshold: TimeInterval
    /// See `defaultProviderRefreshTimeout`. Injected so tests can drive the deadline in milliseconds.
    private let providerRefreshTimeout: TimeInterval
    /// Quota-notification preferences (three independent triggers). Injected; `nil` disables
    /// notifications entirely (tests and previews that don't wire it).
    private let notificationSettings: (@MainActor () -> NotificationSettingsStore)?
    /// Card id → the account identity currently signed in there, resolved at launch by
    /// `ProviderAccountAssembly`; the Claude Code login's card updates its entry when that login
    /// switches accounts (`WidgetDataStore+AccountSwitch`). Drives the snapshot cache's account stamp:
    /// writes record the producer, and loads only use an entry whose stamp matches. A card absent here
    /// has an unresolved identity this launch (or isn't account-aware) — its cache behaves as it always did.
    @ObservationIgnored var providerIdentityKeys: [String: String]
    /// Where a fired milestone is delivered: `(idPrefix, title, subtitle, body) -> Bool`. The Bool is
    /// whether it was actually delivered (authorized + scheduled); on false the caller leaves the
    /// milestone un-marked so it retries next pass. Injected so tests can record posts without a live
    /// notification center; defaults to the shared `AppNotifications`.
    private let postNotification: @MainActor (String, String, String, String) async -> Bool

    private static let meterStyleKey = "meterStyle"
    private static let resetDisplayModeKey = "resetDisplayMode"
    private static let alwaysShowPacingKey = "alwaysShowPacing"
    private static let combinesClaudeAccountsKey = "combineClaudeAccounts"
    private static let combinedClaudeCardKey = "combinedClaudeCard"
    /// How long a provider that just failed is skipped before the loop will probe it again. A failed
    /// refresh isn't cached, so — unlike a success, which the snapshot cache gates for an interval —
    /// nothing else stops the loop from re-probing a broken provider (logged-out Devin/Grok especially)
    /// on every wake, spawning subprocesses and network calls in a tight loop. This negative-cache caps a
    /// failing provider to one probe per window. Shorter than the refresh interval, so the normal
    /// scheduled check always retries; it only suppresses the sub-interval re-probes a wake burst
    /// would cause. The manual `force` refresh (⌘R) always bypasses it.
    private static let failureRetryBackoff: TimeInterval = 60
    static let defaultSlowProviderRefreshThreshold: TimeInterval = 10
    /// Hard deadline for a single provider's `refresh()` call. If the provider hasn't returned by then
    /// the refresh is cancelled, the spinner stops, and the failure is surfaced like any other error.
    ///
    /// This is a last-resort backstop for a provider that hangs (a subprocess that never exits, a
    /// credential read that blocks) — not a latency budget. It must therefore sit well above the sum of
    /// the per-request timeouts a healthy provider can legitimately spend, or a slow network would turn
    /// working providers into errors. The worst legitimate case is Cursor, whose probe is sequential:
    /// token refresh (15s) → usage (10s, plus a 401 refresh-and-retry of another 25s) → plan (10s) →
    /// usage summary (10s) → credits (10s) → spend history (20s), i.e. up to ~100s. Slowness short of the
    /// deadline is already reported separately by `slowProviderRefreshThreshold`.
    static let defaultProviderRefreshTimeout: TimeInterval = 120

    /// Rendered snapshots consumed by every UI/API surface. Equal to `localSnapshots` when iCloud sync
    /// is off; machine-local history rows are rebuilt from the union while sync is on.
    var snapshots: [String: ProviderSnapshot] = [:]
    /// Last-good snapshots produced on this Mac. These alone are cached and exported to iCloud, so a
    /// peer contribution can never echo back out and multiply on the next device. Written here and by
    /// an account switch (`WidgetDataStore+AccountSwitch`), which drops the previous account's limits.
    var localSnapshots: [String: ProviderSnapshot] = [:]
    /// The name a card shows while it follows a login onto an account it wasn't named after (only
    /// when several Claude cards are listed). Empty otherwise; `LayoutStore` applies it to every label.
    var accountDisplayNames: [String: String] = [:]
    var refreshingProviderIDs: Set<String> = []
    var refreshSetting: RefreshSetting {
        didSet {
            guard refreshSetting != oldValue else { return }
            refreshSetting.save(to: defaults)
            NotificationCenter.default.post(name: RefreshSetting.didChangeNotification, object: nil)
        }
    }
    /// Includes failed attempts, which have no fresh snapshot to gate the next automatic check.
    var lastCheckedAt: [String: Date] = [:]
    /// Latest refresh error per provider (e.g. "Not logged in. Run `codex` to authenticate."). Set when
    /// a refresh comes back as an error snapshot, cleared on the next successful one. The dashboard
    /// renders it as a warning indicator beside the provider name; the last good snapshot keeps
    /// displaying (stale-while-revalidate) instead of being replaced by dead "No data" rows.
    var providerErrors: [String: String] = [:]

    /// Per-provider earliest next-probe time after a failure (see `failureRetryBackoff`). Not part of
    /// observable UI state, so it's excluded from `@Observable` tracking.
    @ObservationIgnored var failureRetryAfter: [String: Date] = [:]
    /// Cards whose account-switch check is reading the login right now (see `followAccountSwitch`).
    @ObservationIgnored var accountSwitchChecks: Set<String> = []

    /// Owns the quota pace-notification subsystem (dedup state, fire/deliver decision, trace). This store
    /// just gathers each pass's enabled bounded metrics and delegates.
    @ObservationIgnored private let notificationEvaluator = QuotaNotificationEvaluator()

    /// Telemetry hook wired by `AppContainer`. Invoked once per *real* provider fetch — `.refreshed` or
    /// `.failed` only, never the cache-hit/skip/backoff outcomes that the timer produces in
    /// bulk — so the recorder can roll daily usage and error counts up into one event per provider per
    /// day. `nil` (and so a no-op) in tests and previews. Not observable UI state.
    @ObservationIgnored var onRefreshOutcome: (@MainActor (String, RefreshOutcome, ErrorCategory?, Bool) -> Void)?
    /// Wired by `ICloudUsageSyncStore`; debounced there so a concurrent provider batch produces one file.
    @ObservationIgnored var onLocalHistoryChanged: (@MainActor () -> Void)?
    @ObservationIgnored private var peerHistoryDocuments: [UsageHistoryDocument] = []
    @ObservationIgnored var snapshotRebuildDeferrals = 0
    @ObservationIgnored private var pendingSnapshotRebuild = false
    @ObservationIgnored var coalescedRebuildTask: Task<Void, Never>?

    /// Global meter style: whether every bounded tile (and the menu-bar value) renders as "used" or
    /// "left/remaining". Persisted so the choice survives relaunch; defaults to `.remaining`.
    var meterStyle: WidgetDisplayMode {
        didSet { defaults.set(meterStyle.rawValue, forKey: Self.meterStyleKey) }
    }

    /// Global reset-countdown format: relative ("Resets in 4d 17h") or absolute ("Resets tomorrow at
    /// 9:00 AM"). Persisted across relaunch; defaults to `.relative`. Toggled by clicking a reset label.
    var resetDisplayMode: ResetDisplayMode {
        didSet { defaults.set(resetDisplayMode.rawValue, forKey: Self.resetDisplayModeKey) }
    }

    /// Global "always show pacing" opt-in: when on, on-track rows surface their pace projection (the
    /// blue/healthy row gains its "~N% left at reset" copy + an even-pace tick, the amber tick switches
    /// to the same even-pace line). Persisted across relaunch; defaults to `false` (every row unchanged).
    var alwaysShowPacing: Bool {
        didSet { defaults.set(alwaysShowPacing, forKey: Self.alwaysShowPacingKey) }
    }

    /// Shows the local token usage of every Claude account (Today, Yesterday, Last 30 Days, Usage
    /// Trend) on one card instead of each account's own. A display choice only: caches, iCloud files,
    /// and each account's history stay separate underneath. Off by default. See
    /// `WidgetDataStore+ClaudeAccounts`.
    var combinesClaudeAccounts: Bool {
        didSet {
            guard combinesClaudeAccounts != oldValue else { return }
            defaults.set(combinesClaudeAccounts, forKey: Self.combinesClaudeAccountsKey)
            // Turning it on pins today's default (the personal account), so the card can't move once
            // another account's plan loads.
            if combinesClaudeAccounts, !claudeCardIDs.contains(combinedClaudeCardID ?? "") {
                combinedClaudeCardID = defaultCombinedClaudeCardID
            }
            rebuildRenderedSnapshots()
        }
    }

    /// The Claude card chosen to show the combined usage. `nil`, or a card that's gone or turned off,
    /// falls back to the personal account.
    var combinedClaudeCardID: String? {
        didSet {
            guard combinedClaudeCardID != oldValue else { return }
            defaults.set(combinedClaudeCardID, forKey: Self.combinedClaudeCardKey)
            rebuildRenderedSnapshots()
        }
    }

    /// Restores the Usage Display preferences (meter style, reset-time format, always-show-pacing) to
    /// their defaults — the Settings "Reset All Settings" path. Cached usage snapshots are data, not
    /// settings, and stay untouched.
    func resetDisplaySettings() {
        meterStyle = .remaining
        resetDisplayMode = .relative
        alwaysShowPacing = false
        combinesClaudeAccounts = false
        combinedClaudeCardID = nil
    }

    init(
        registry: WidgetRegistry,
        providers: [ProviderRuntime],
        cache: ProviderSnapshotCache = ProviderSnapshotCache(),
        defaults: UserDefaults = .standard,
        isProviderEnabled: @escaping @MainActor (String) -> Bool = { _ in true },
        orderedDescriptors: (@MainActor () -> [WidgetDescriptor])? = nil,
        now: @escaping () -> Date = Date.init,
        monotonicNow: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        slowProviderRefreshThreshold: TimeInterval = WidgetDataStore.defaultSlowProviderRefreshThreshold,
        providerRefreshTimeout: TimeInterval = WidgetDataStore.defaultProviderRefreshTimeout,
        notificationSettings: (@MainActor () -> NotificationSettingsStore)? = nil,
        postNotification: (@MainActor (String, String, String, String) async -> Bool)? = nil,
        providerIdentityKeys: [String: String] = [:]
    ) {
        precondition(slowProviderRefreshThreshold >= 0)
        precondition(providerRefreshTimeout > 0)
        self.registry = registry
        self.providersByID = Dictionary(uniqueKeysWithValues: providers.map { ($0.provider.id, $0) })
        self.cache = cache
        self.defaults = defaults
        self.refreshSetting = RefreshSetting(defaults: defaults)
        self.isProviderEnabled = isProviderEnabled
        self.orderedDescriptors = orderedDescriptors ?? { registry.descriptors }
        self.now = now
        self.monotonicNow = monotonicNow
        self.slowProviderRefreshThreshold = slowProviderRefreshThreshold
        self.providerRefreshTimeout = providerRefreshTimeout
        self.notificationSettings = notificationSettings
        self.postNotification = postNotification
            ?? { idPrefix, title, subtitle, body in
                await AppNotifications.shared.post(idPrefix: idPrefix, title: title, subtitle: subtitle, body: body)
            }
        self.providerIdentityKeys = providerIdentityKeys
        self.meterStyle = defaults.enumValue(forKey: Self.meterStyleKey, default: .remaining)
        self.resetDisplayMode = defaults.enumValue(forKey: Self.resetDisplayModeKey, default: .relative)
        self.alwaysShowPacing = defaults.bool(forKey: Self.alwaysShowPacingKey)
        self.combinesClaudeAccounts = defaults.bool(forKey: Self.combinesClaudeAccountsKey)
        self.combinedClaudeCardID = defaults.string(forKey: Self.combinedClaudeCardKey)
        // Stale-while-revalidate: load whatever was cached (expired included) so the menu bar and
        // dashboard show last-known values immediately at launch instead of "—"; the refresh loop
        // replaces them as soon as fresh data lands.
        //
        // Account swap guard: when a claude/codex card's CURRENT account identity is known, a cached
        // entry only paints if the account that produced it matches. After a swap at the same home the
        // card id still matches, so without this check the previous account's limits and plan would
        // paint under the new account until the first successful refresh. A card whose current
        // identity is unresolved (logged out, keyring-mode Codex) can't be verified either way — it
        // keeps its cache, exactly as before the guard existed. Non-account providers are unaffected.
        let loaded = cache.loadSnapshots(providerIDs: registry.providers.map(\.id))
            .filter { cardID, _ in
                guard cache.hasStaleAccountStamp(providerID: cardID, currentIdentityKey: providerIdentityKeys[cardID]) else {
                    return true
                }
                AppLog.info(.cache, "stale account cache discarded for \(cardID)")
                return false
            }
        self.localSnapshots = loaded
        self.snapshots = loaded
        // Only a snapshot the card's current account provably produced may seed a provider's fallback.
        for (cardID, snapshot) in loaded {
            guard let identity = providerIdentityKeys[cardID],
                  cache.producedByIdentityKey(providerID: cardID) == identity
            else { continue }
            providersByID[cardID]?.adoptLaunchSnapshot(snapshot)
        }
        if combinedClaudeTarget != nil { rebuildRenderedSnapshots() }
    }

    /// Evaluate every visible, enabled metric for a quota pace milestone and post a notification for any
    /// that just crossed one. Driven from the periodic loop after checking due providers, so it catches pace
    /// worsening from time passing (not only from a fresh fetch). Deduped per metric per reset window by
    /// the evaluator's per-key state. No-data metrics never fire; bounded level-only metrics can fire
    /// Almost Out, but not pace-based milestones. A no-op when notifications are unconfigured
    /// (tests/previews) or all triggers are off.
    ///
    /// State for metrics not visited this pass (e.g. a provider the user just disabled, or a metric
    /// removed from the layout) is pruned, so re-enabling/re-adding starts fresh rather than carrying a
    /// stale "already fired" flag.
    func evaluateNotifications(now: Date = Date()) async {
        guard let settingsProvider = notificationSettings else { return }
        let toggles = settingsProvider().toggles
        // Gather this pass's enabled, bounded, visible metrics — unbounded rows and charts have no pace
        // story (their meterState never fires), so they're skipped here rather than occupying state.
        // Order is the layout order; the evaluator prunes state for anything not passed this pass.
        // Deliberate delta from the pre-extraction loop: the pass decides from this snapshot, taken
        // before the first delivery `await`, where the old inline loop re-read `data(for:)` between
        // deliveries — a mid-pass refresh no longer changes later metrics' inputs within one pass.
        let metrics = orderedDescriptors()
            .filter { isProviderEnabled($0.providerID) }
            .compactMap { descriptor -> QuotaNotificationEvaluator.Metric? in
                let data = data(for: descriptor)
                guard data.isBounded else { return nil }
                return QuotaNotificationEvaluator.Metric(
                    key: "\(descriptor.providerID).\(descriptor.id)",
                    providerID: descriptor.providerID,
                    data: data
                )
            }
        let accountDisplayNames = accountDisplayNames
        await notificationEvaluator.evaluate(
            metrics: metrics,
            toggles: toggles,
            now: now,
            providerName: { [providersByID] id in
                accountDisplayNames[id] ?? providersByID[id]?.provider.displayName ?? id
            },
            post: postNotification
        )
    }

    /// What a single provider's refresh actually did this pass, so `refreshAll` can summarize the batch
    /// from real outcomes rather than cumulative error state. `.backedOff` is a probe deliberately skipped
    /// because the provider failed within the last `failureRetryBackoff` — distinct from `.skipped`
    /// (disabled / unknown / already in flight) so a wake-burst's suppression is visible in the logs.
    enum RefreshOutcome: Sendable { case refreshed, failed, cacheHit, skipped, backedOff }

    @discardableResult
    func refresh(
        providerID: String,
        force: Bool = false,
        notifyHistoryChange: Bool = true,
        checksAccountSwitch: Bool = true
    ) async -> RefreshOutcome {
        guard isProviderEnabled(providerID) else { return .skipped }
        // A login that switched accounts moves its card first, so the previous account's cache can't
        // answer for the new one and the fetch below uses the new account.
        if checksAccountSwitch { await followAccountSwitch(for: providerID) }
        // A TTL-fresh entry that provably belongs to another account (swap since it was written) must
        // not short-circuit the refresh — under persisted freshness (the one-shot CLI) it would copy
        // the previous account's snapshot back in. Treat it as a miss so the fetch overwrites it.
        let staleAccountStamp = cache.hasStaleAccountStamp(
            providerID: providerID,
            currentIdentityKey: providerIdentityKeys[providerID]
        )
        if !force, !staleAccountStamp, let cached = cache.snapshot(providerID: providerID, refreshSetting: refreshSetting) {
            // Skip the no-op write: `@Observable` doesn't compare values, so unconditionally
            // re-assigning an unchanged snapshot would re-render the menu-bar label every pass.
            AppLog.debug(.refresh, "cache hit \(providerID)")
            if localSnapshots[providerID] != cached {
                localSnapshots[providerID] = cached
                requestSnapshotRebuild()
            }
            if cached.refreshedAt > (lastCheckedAt[providerID] ?? .distantPast) {
                lastCheckedAt[providerID] = cached.refreshedAt
            }
            return .cacheHit
        }
        if !force { AppLog.debug(.refresh, "cache miss \(providerID)") }

        // A provider that just failed isn't cached, so nothing else stops the loop from re-probing it on
        // every wake. Hold off until its backoff expires; the manual `force` refresh ignores the backoff.
        if !force, let retryAfter = failureRetryAfter[providerID], now() < retryAfter {
            AppLog.debug(.refresh, "backoff skip \(providerID) (failed <\(Int(Self.failureRetryBackoff))s ago)")
            return .backedOff
        }

        guard let provider = providersByID[providerID] else { return .skipped }
        // Skip if an in-flight refresh already owns this provider (e.g. the background timer racing the
        // first popover open), so we never fire duplicate network calls for the same provider.
        guard !refreshingProviderIDs.contains(providerID) else {
            AppLog.debug(.refresh, "cache skip \(providerID) (already in flight)")
            return .skipped
        }
        refreshingProviderIDs.insert(providerID)
        defer {
            refreshingProviderIDs.remove(providerID)
            if !Task.isCancelled { lastCheckedAt[providerID] = now() }
        }
        let start = monotonicNow()
        // A provider that never returns would otherwise hold the in-flight entry — and the spinner —
        // forever. Past the deadline, stop waiting and treat it as any other failed refresh.
        guard var snapshot = await ProviderRefreshDeadline.snapshot(
            from: provider,
            force: force,
            timeout: providerRefreshTimeout
        ) else {
            providerErrors[providerID] = "Refresh timed out after \(Int(providerRefreshTimeout))s"
            failureRetryAfter[providerID] = now().addingTimeInterval(Self.failureRetryBackoff)
            AppLog.warn(.refresh, "\(providerID) timed out after \(Int(providerRefreshTimeout))s")
            onRefreshOutcome?(providerID, .failed, .network, force)
            return .failed
        }
        // A canceled refresh may still return if a provider's underlying work is non-throwing. Never
        // publish that potentially partial snapshot; keep the last-good state exactly as it was.
        guard !Task.isCancelled else {
            AppLog.debug(.refresh, "cancelled \(providerID) refresh; keeping last-good snapshot")
            return .skipped
        }
        let durationMs = durationMilliseconds(since: start)
        if TimeInterval(durationMs) >= slowProviderRefreshThreshold * 1000 {
            AppLog.warn(
                .refresh,
                "\(providerID) slow refresh (\(durationMs)ms, threshold=\(Int(slowProviderRefreshThreshold * 1000))ms)"
            )
        }
        if let message = Self.errorMessage(in: snapshot) {
            // Failed refresh: surface the error but keep the last good snapshot on screen rather than
            // collapsing every row to "No data". The provider error string is already user-safe.
            providerErrors[providerID] = message
            // Negative-cache the failure so a wake burst can't re-probe this provider in a tight loop.
            failureRetryAfter[providerID] = now().addingTimeInterval(Self.failureRetryBackoff)
            AppLog.warn(.refresh, "\(providerID) failed: \(message)")
            onRefreshOutcome?(providerID, .failed, snapshot.errorCategory, force)
            return .failed
        }
        if providerErrors[providerID] != nil {
            providerErrors[providerID] = nil
        }
        // Recovered: drop any backoff so the provider resumes the normal cadence immediately.
        failureRetryAfter[providerID] = nil
        // A provider can refresh its live limits successfully while its optional local log/CSV scan
        // produces no result. Keep only the last-good normalized history in that case; the new plan,
        // limits, warnings, and timestamp still win. A non-nil empty history remains authoritative and
        // clears the old rows, because it proves the scan completed and found no usage.
        if snapshot.usageHistory == nil,
           let history = localSnapshots[providerID]?.usageHistory,
           let descriptor = registry.historyDescriptorsByProvider[providerID]
        {
            snapshot.usageHistory = history
            snapshot = UsageHistorySnapshotRenderer.render(
                local: snapshot,
                history: history,
                descriptor: descriptor,
                now: now(),
                combined: false
            )
            AppLog.debug(.refresh, "preserved last-good history for \(providerID) after scan miss")
        }
        localSnapshots[providerID] = snapshot
        // Stamp the write with the card's launch-resolved account identity; nil (no stamp) for
        // non-account providers and for cards whose identity didn't resolve this launch.
        cache.store(
            snapshot,
            producedByIdentityKey: providerIdentityKeys[providerID],
            persist: snapshotRebuildDeferrals == 0
        )
        requestSnapshotRebuild()
        if notifyHistoryChange { onLocalHistoryChanged?() }
        AppLog.info(.refresh, "\(providerID) ok (\(durationMs)ms)")
        onRefreshOutcome?(providerID, .refreshed, nil, force)
        return .refreshed
    }

    func durationMilliseconds(since start: TimeInterval) -> Int {
        max(0, Int((monotonicNow() - start) * 1000))
    }

    /// Re-enabling a failed provider lets it retry promptly. Claude keeps its automatic deadline.
    func clearFailureBackoff(for providerID: String) {
        guard failureRetryAfter.removeValue(forKey: providerID) != nil else { return }
        if ProviderAccountID.family(of: providerID) != "claude" { lastCheckedAt[providerID] = nil }
    }

    /// Rebuild the in-memory union immediately after a provider toggle. Local cached data remains
    /// available to direct API reads, but disabled providers stop receiving peer contributions.
    func providerEnablementDidChange() {
        rebuildRenderedSnapshots()
    }

    /// Replaces the downloaded peer set. A conflicted duplicate device file resolves to the newest
    /// valid document, and this Mac's own downloaded copy is excluded in favor of current memory.
    func setPeerHistoryDocuments(_ documents: [UsageHistoryDocument], ownDeviceID: String) {
        peerHistoryDocuments = UsageHistoryDocument.newestByDevice(documents)
            .filter { $0.deviceID != ownDeviceID }
        rebuildRenderedSnapshots()
    }

    func clearPeerHistoryDocuments() {
        guard !peerHistoryDocuments.isEmpty else { return }
        peerHistoryDocuments = []
        rebuildRenderedSnapshots()
    }

    func localHistoryDocument(deviceID: String, deviceName: String, updatedAt: Date = Date()) -> UsageHistoryDocument {
        var providers: [String: ProviderUsageHistory] = [:]
        var identities: [String: String] = [:]
        let hasMultipleClaudeCards = registry.providers.count {
            ProviderAccountID.family(of: $0.id) == "claude"
        } > 1
        for (providerID, descriptor) in registry.historyDescriptorsByProvider
        where descriptor.scope == .machineLocal && isProviderEnabled(providerID) {
            if let history = localSnapshots[providerID]?.usageHistory {
                if ProviderAccountID.family(of: providerID) == "claude" {
                    if let identity = providerIdentityKeys[providerID] {
                        identities[providerID] = identity.lowercased()
                    } else if hasMultipleClaudeCards || providerID != "claude" {
                        AppLog.warn(.config, "sync: omitting Claude history without account ownership")
                        continue
                    }
                }
                if ProviderAccountID.family(of: providerID) == "codex",
                   let identity = providerIdentityKeys[providerID], identity.contains("|") {
                    guard CodexAccountIdentity.isComplete(key: identity) else { continue }
                    identities[providerID] = identity.lowercased()
                }
                providers[providerID] = history
            }
        }
        let exportedClaudeIDs = providers.keys.filter {
            ProviderAccountID.family(of: $0) == "claude"
        }
        if let onlyClaudeID = exportedClaudeIDs.first,
           exportedClaudeIDs.count == 1, onlyClaudeID != "claude"
        {
            providers["claude"] = providers.removeValue(forKey: onlyClaudeID)
            identities["claude"] = identities.removeValue(forKey: onlyClaudeID)
        }
        let hasClaudeAccountCards = providers.keys.contains {
            ProviderAccountID.family(of: $0) == "claude" && $0 != "claude"
        }
        let usesAccountSchema = hasClaudeAccountCards || identities.keys.contains {
            ProviderAccountID.family(of: $0) == "codex"
        }
        // v2 requires ownership for every Claude entry, even a legacy bare card. One unresolved
        // login must not invalidate the document and block syncing every other provider.
        if usesAccountSchema, providers["claude"] != nil, identities["claude"] == nil {
            providers.removeValue(forKey: "claude")
            AppLog.warn(.config, "sync: omitting unresolved Claude history from account-aware export")
        }
        return UsageHistoryDocument(
            schema: usesAccountSchema ? UsageHistoryDocument.accountSchema : UsageHistoryDocument.currentSchema,
            deviceID: deviceID,
            deviceName: deviceName,
            updatedAt: updatedAt,
            providers: providers,
            identities: identities.isEmpty ? nil : identities
        )
    }

    func requestSnapshotRebuild() {
        guard snapshotRebuildDeferrals > 0 else {
            rebuildRenderedSnapshots()
            return
        }
        pendingSnapshotRebuild = true
        guard coalescedRebuildTask == nil else { return }
        coalescedRebuildTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, !Task.isCancelled else { return }
            self.coalescedRebuildTask = nil
            self.flushPendingSnapshotWork()
        }
    }

    func flushPendingSnapshotWork() {
        if pendingSnapshotRebuild {
            pendingSnapshotRebuild = false
            rebuildRenderedSnapshots()
        }
        cache.persistPending()
    }

    private func rebuildRenderedSnapshots() {
        let rendered = peerHistoryDocuments.isEmpty ? localSnapshots : snapshotsWithPeerHistory()
        guard let target = combinedClaudeTarget else {
            snapshots = rendered
            return
        }
        snapshots = combiningClaudeAccounts(rendered, into: target, acrossMacs: !peerHistoryDocuments.isEmpty)
    }

    private func snapshotsWithPeerHistory() -> [String: ProviderSnapshot] {
        let renderDate = now()
        let enabledDescriptors = registry.historyDescriptorsByProvider.reduce(
            into: [String: UsageHistoryDescriptor]()
        ) { result, entry in
            if isProviderEnabled(entry.key) { result[entry.key] = entry.value }
        }
        let merged = UsageHistoryAggregator.merged(
            localSnapshots: localSnapshots,
            peerDocuments: peerHistoryDocuments,
            descriptors: enabledDescriptors,
            providerIdentityKeys: providerIdentityKeys,
            now: renderDate
        )
        var rendered = localSnapshots
        for (providerID, history) in merged {
            guard let descriptor = registry.historyDescriptorsByProvider[providerID],
                  let provider = registry.provider(id: providerID)
            else { continue }
            let local = localSnapshots[providerID] ?? ProviderSnapshot(
                providerID: providerID,
                displayName: provider.displayName,
                lines: [],
                refreshedAt: peerHistoryDocuments.map(\.updatedAt).max() ?? renderDate
            )
            rendered[providerID] = UsageHistorySnapshotRenderer.render(
                local: local,
                history: history,
                descriptor: descriptor,
                now: renderDate
            )
        }
        return rendered
    }

    /// A snapshot that carries only error lines is a failed refresh; its message comes from the badge.
    private static func errorMessage(in snapshot: ProviderSnapshot) -> String? {
        guard !snapshot.lines.isEmpty, snapshot.lines.allSatisfy(\.isError) else { return nil }
        if case .badge(_, let text, _, _) = snapshot.lines[0] { return text }
        return "Refresh failed"
    }
}
