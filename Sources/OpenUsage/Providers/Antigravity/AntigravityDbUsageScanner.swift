import Foundation

/// Reads token accounting from Antigravity's local conversation databases, discovered by FelixIsaac
/// in openusage#1058/#1120. Transcript JSONL files contain no usable generation token counts.
///
/// Records are decoded one at a time, and large protobufs in place instead of loaded: real Antigravity
/// sessions can contain generation blobs hundreds of megabytes in size.
actor AntigravityDbUsageScanner {
    /// Records take about 2 KB, except the newest of a conversation, which also holds the conversation.
    static let maximumLoadedBytes = 65_536

    private let sqlite: SQLiteReading
    private let conversationsDirectories: @Sendable () throws -> [String]
    private let readFailureReporter: UsageLogReadFailureReporter
    private var scanCache: [String: CachedDatabase] = [:]

    init(
        sqlite: SQLiteReading = SQLiteReader(),
        conversationsDirectories: @escaping @Sendable () throws -> [String] = AntigravityDbUsageScanner.defaultConversationsDirectories,
        readFailureWarning: UsageLogReadFailureReporter.Warning? = nil
    ) {
        self.sqlite = sqlite
        self.conversationsDirectories = conversationsDirectories
        self.readFailureReporter = UsageLogReadFailureReporter(
            logTag: LogTag.plugin("antigravity"),
            warning: readFailureWarning
        )
    }

    static let defaultConversationsDirectories: @Sendable () throws -> [String] = {
        try ([geminiHome] + geminiHomes(underT3Root: t3GeminiHomesRoot)).flatMap {
            try conversationsDirectories(underGeminiHome: $0)
        }
    }

    static var geminiHome: String {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini").path
    }

    /// T3 Code runs Antigravity as an ACP agent with a Gemini home of its own per sign-in
    /// (`antigravity acp --gemini-dir ~/.t3/userdata/providers/antigravity/<id>`), so those
    /// conversations never reach `~/.gemini`.
    static var t3GeminiHomesRoot: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".t3/userdata/providers/antigravity").path
    }

    /// The Gemini homes T3 Code created; each holds the same `antigravity*/conversations` layout as
    /// `~/.gemini`. A missing root means T3 Code never ran Antigravity.
    static func geminiHomes(underT3Root root: String) throws -> [String] {
        try listSubdirectories(at: root)
    }

    /// Each Antigravity surface keeps its own store under `<gemini home>/antigravity*/conversations`:
    /// the `agy` CLI, the IDE, the Antigravity 2.0 app, and ACP-hosted sessions (T3 Code's under their
    /// own homes, see `t3GeminiHomesRoot`). Discovering them by name means a new surface is picked up
    /// without a release.
    /// A missing home means Antigravity was never installed there and yields no stores; any other
    /// listing failure (a permission problem, an I/O error) is surfaced instead of read as "no usage".
    /// Every candidate store is returned, even one without a `conversations` child: the scan's
    /// listing treats a missing directory as empty and reports one it cannot read, whereas an
    /// existence check here would drop an unreadable store as if it held no usage.
    static func conversationsDirectories(underGeminiHome geminiHome: String) throws -> [String] {
        try listSubdirectories(at: geminiHome, prefix: "antigravity").map { $0 + "/conversations" }
    }

    /// Whether any Antigravity surface keeps a store on this Mac, even one without usage yet. A listing
    /// that fails counts as one: detection runs once, so the provider stays on and its refresh reports
    /// the problem.
    func hasStores() -> Bool {
        do {
            return try !conversationsDirectories().isEmpty
        } catch {
            AppLog.warn(LogTag.plugin("antigravity"), "couldn't look for conversation stores: \(error.localizedDescription)")
            return true
        }
    }

    func scan(daysBack: Int = 30, now: Date = Date(), pricing: ModelPricing) async -> LogUsageScan? {
        var failingPaths: [String: String] = [:]
        var directories: [String] = []
        do {
            directories = try conversationsDirectories().map(expandHome)
        } catch {
            failingPaths[Self.geminiHome] = error.localizedDescription
        }

        let discovered = Self.discoverDatabaseFiles(in: directories)
        let paths = discovered.paths
        failingPaths.merge(discovered.failures) { current, _ in current }

        let since = JSONLScanning.sinceDate(daysBack: daysBack, now: now)
        // The home listing is checked every scan, so a remembered listing failure clears once it recovers.
        let checkedPaths = Set(paths).union(directories).union([Self.geminiHome])
        scanCache = scanCache.filter {
            checkedPaths.contains($0.key) && $0.value.fingerprint.latestModification >= since
        }

        var accumulator = DailyUsageAccumulator()

        for path in paths {
            do {
                guard let cached = try cachedDatabase(path: path, since: since) else { continue }
                try Task.checkCancellation()
                for event in cached.events {
                    Self.accumulate(event, since: since, pricing: pricing, into: &accumulator)
                }
            } catch is CancellationError {
                return nil
            } catch {
                failingPaths[path] = error.localizedDescription
            }
        }

        let newlyFailing = await readFailureReporter.update(
            checkedPaths: checkedPaths,
            failingPaths: Set(failingPaths.keys)
        )
        for path in newlyFailing.sorted() {
            AppLog.warn(LogTag.plugin("antigravity"), "usage query failed for \(path): \(failingPaths[path] ?? "unknown error")")
        }

        let result = accumulator.build()
        return result.series.daily.isEmpty && result.unknownModelsByDay.isEmpty ? nil : result
    }

    /// `CASE` returns a null for a large record, so that SQLite never loads it.
    static func dataSQL(after index: Int) -> String {
        """
        SELECT idx, CASE WHEN length(data) <= \(maximumLoadedBytes) THEN data END
        FROM gen_metadata
        WHERE idx > \(index) AND data IS NOT NULL
        ORDER BY idx
        """
    }

    /// Probes the column, not just the table: a `steps` table without `metadata` would make the query
    /// below fail with "no such column" and strand the whole database as unreadable.
    static let stepMetadataProbeSQL = "SELECT 1 FROM pragma_table_info('steps') WHERE name = 'metadata'"

    /// A step's time is the first field of its metadata, within 14 bytes. The rest can be very long.
    static let stepTimesSQL = "SELECT idx, substr(metadata, 1, 32) FROM steps WHERE metadata IS NOT NULL"

    private func cachedDatabase(path: String, since: Date) throws -> CachedDatabase? {
        let fingerprint = try DatabaseFingerprint(path: path)
        guard fingerprint.latestModification >= since else { return nil }

        if let cached = scanCache[path], cached.fingerprint == fingerprint, cached.windowStart <= since {
            return cached
        }

        var cached = scanCache[path]
        if cached?.fingerprint.databaseIdentifier != fingerprint.databaseIdentifier
            || (cached?.fingerprint.databaseSize ?? 0) > fingerprint.databaseSize
            || (cached?.windowStart ?? since) > since
        {
            cached = nil
        }

        let refreshed = try sqlite.read(path: path) { database in
            var refreshed = cached ?? CachedDatabase(fingerprint: fingerprint, windowStart: since)
            refreshed.fingerprint = fingerprint
            refreshed.windowStart = since
            try readNewRecords(from: database, into: &refreshed)
            try dateBySteps(&refreshed.events, from: database)
            refreshed.events.removeAll { event in event.date.map { $0 < since } ?? false }
            return refreshed
        }
        scanCache[path] = refreshed
        return refreshed
    }

    /// Antigravity appends a record when a call ends, and later only trims the conversation from it, so
    /// each record needs to be read just once.
    private func readNewRecords(from database: SQLiteConnection, into cached: inout CachedDatabase) throws {
        try database.forEachRow(of: Self.dataSQL(after: cached.lastIndex)) { row in
            try Task.checkCancellation()
            let index = row.int(at: 0)
            guard index > cached.lastIndex else {
                throw SQLiteError.queryFailed("Antigravity generation indices are not strictly increasing")
            }
            cached.lastIndex = index

            guard var event = try generationEvent(index: index, data: row.bytes(at: 1), in: database) else { return }
            // The last resort, for a call that lists no steps: the step with the call's own number.
            // Most calls take several steps, so that one usually ran earlier than the call.
            event.stepIndexes.append(index)
            cached.events.append(event)
        }
    }

    /// `data` is nil for a record above `maximumLoadedBytes`.
    private func generationEvent(
        index: Int, data: [UInt8]?, in database: SQLiteConnection
    ) throws -> AntigravityProtoDecoder.GenerationEvent? {
        if let data {
            return AntigravityProtoDecoder.generationEvent(from: data)
        }
        // `idx` is the table's integer primary key, which makes it the rowid too.
        return try SQLiteBlob.read(from: database, table: "gen_metadata", column: "data", rowID: Int64(index)) { blob in
            try AntigravityProtoDecoder.generationEvent(count: blob.count, read: blob.bytes(in:))
        }
    }

    /// Modern conversation databases record times on the steps, not on the calls that produced them.
    /// Steps are read after the calls that list them, so none are missed. A call that still has no time is
    /// kept and tried again when the database changes, never assigned to the day the file was modified.
    private func dateBySteps(
        _ events: inout [AntigravityProtoDecoder.GenerationEvent], from database: SQLiteConnection
    ) throws {
        let undated = events.indices.filter { events[$0].timestampSeconds == nil }
        guard !undated.isEmpty else { return }

        var hasStepTimes = false
        try database.forEachRow(of: Self.stepMetadataProbeSQL) { _ in hasStepTimes = true }
        guard hasStepTimes else { return }

        var times: [Int: Int64] = [:]
        try database.forEachRow(of: Self.stepTimesSQL) { row in
            times[row.int(at: 0)] = row.bytes(at: 1).flatMap(AntigravityProtoDecoder.timestamp(fromStepMetadata:))
        }
        for index in undated {
            events[index].timestampSeconds = events[index].stepIndexes.lazy.compactMap { times[$0] }.first
        }
    }

    private static func accumulate(
        _ event: AntigravityProtoDecoder.GenerationEvent,
        since: Date,
        pricing: ModelPricing,
        into accumulator: inout DailyUsageAccumulator
    ) {
        guard let date = event.date, date >= since else { return }

        let inputAndCached = event.inputTokens.addingReportingOverflow(event.cacheReadTokens)
        let total = inputAndCached.partialValue.addingReportingOverflow(event.outputTokens)
        guard !inputAndCached.overflow, !total.overflow, total.partialValue > 0 else { return }

        let day = DailyUsageAccumulator.dayKey(from: date)
        let tokens = TokenBreakdown(
            input: event.inputTokens,
            cacheRead: event.cacheReadTokens,
            output: event.outputTokens
        )

        let candidates = Self.modelCandidates(id: event.modelID, label: event.label)
        for model in candidates {
            if let cost = pricing.estimatedCostDollars(model: model, tokens: tokens) {
                accumulator.add(
                    day: day, tokens: total.partialValue, cost: cost,
                    // Catalog keys carry a `-preview` suffix that means nothing to a reader.
                    model: pricing.familyName(for: model, stripping: ["-preview"])
                )
                return
            }
        }
        accumulator.addUnknownModel(
            day: day, model: candidates.first ?? Self.unknownModel
        )
    }

    /// Shown in the unknown-model warning for a generation whose blob names no model at all.
    static let unknownModel = "Unknown Antigravity Model"

    /// Names to price by, in order of preference: the ID, the label, and the label as an API name.
    /// Antigravity logs `gemini-default` / `gemini-pro-default` as the ID when the picker is on its
    /// default choice and records the model that served the turn as the label, so placeholders prefer
    /// the label and fall back to the ID.
    /// Subagent tiers (`flash_lite`, `flash`, `pro`) resolve through a server-sent `TieredModelConfig`
    /// and log the result with a `-tiered` suffix; that is the same model at the same rate, so it is
    /// shown under the base name.
    static func modelCandidates(id: String?, label: String?) -> [String] {
        let id = id.map { $0.hasSuffix("-tiered") ? String($0.dropLast("-tiered".count)) : $0 }
        let labelNames = [label, label.flatMap(apiName(fromLabel:))]
        let isPlaceholder = id?.hasSuffix("-default") ?? false
        return (isPlaceholder ? labelNames + [id] : [id] + labelNames).compactMap { $0 }
    }

    /// The name price lists use for a labelled model, which can differ from the ID: "Gemini Helium (High)"
    /// is `gemini-helium` there, but Antigravity logs `gemini-4-helium`. Nil when the name could stand for
    /// another rate, so that the model stays unpriced: effort levels share one, but "Fast" might not, and
    /// a single word such as "Auto" matches other providers' models.
    private static func apiName(fromLabel label: String) -> String? {
        let parts = label.lowercased().split(separator: "(", maxSplits: 1)
        guard let name = parts.first else { return nil }
        if parts.count == 2 {
            let qualifier = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: ") "))
            guard sameRateQualifiers.contains(qualifier) else { return nil }
        }
        let words = name.split(separator: " ")
        return words.count > 1 ? words.joined(separator: "-") : nil
    }

    private static let sameRateQualifiers: Set = ["none", "minimal", "low", "medium", "high", "xhigh", "max", "thinking"]

    /// The `.db` files under every conversations directory, with each directory's listing failure
    /// recorded rather than read as "no usage". Symlinked or repeated stores
    /// (`~/.gemini/antigravity-2 -> antigravity`) resolve to the same files; scanning both would
    /// count the same conversations twice, so resolved paths are kept only once.
    private static func discoverDatabaseFiles(
        in directories: [String]
    ) -> (paths: [String], failures: [String: String]) {
        var paths: [String] = []
        var failures: [String: String] = [:]
        var seen: Set<String> = []

        for directory in directories {
            do {
                for path in try databaseFiles(in: directory)
                where seen.insert(URL(fileURLWithPath: path).resolvingSymlinksInPath().path).inserted {
                    paths.append(path)
                }
            } catch {
                failures[directory] = error.localizedDescription
            }
        }
        return (paths, failures)
    }

    private static func databaseFiles(in directory: String) throws -> [String] {
        try listDirectoryNames(at: directory)
            .filter { $0.hasSuffix(".db") }
            .sorted()
            .map { directory.trimmingTrailingSlashes + "/" + $0 }
    }

    /// The folders in `path` whose name starts with `prefix`, sorted. A plain file is never a home or a
    /// store: Finder leaves `.DS_Store` behind, and `~/.gemini` can hold an `antigravity-*` file.
    private static func listSubdirectories(at path: String, prefix: String = "") throws -> [String] {
        try listDirectoryNames(at: path)
            .filter { $0.hasPrefix(prefix) }
            .sorted()
            .map { path.trimmingTrailingSlashes + "/" + $0 }
            .filter { path in
                var isDirectory: ObjCBool = false
                return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
            }
    }

    /// A directory that does not exist holds nothing; any other listing failure (a permission
    /// problem, an I/O error) is surfaced to the caller instead of read as "no usage".
    private static func listDirectoryNames(at path: String) throws -> [String] {
        do {
            return try FileManager.default.contentsOfDirectory(atPath: path)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }

    private struct DatabaseFingerprint: Equatable {
        let databaseIdentifier: UInt64
        let databaseSize: Int64
        let databaseModification: Date
        let walSize: Int64?
        let walModification: Date?

        init(path: String) throws {
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            databaseIdentifier = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
            databaseSize = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            databaseModification = attributes[.modificationDate] as? Date ?? .distantPast

            do {
                let walAttributes = try FileManager.default.attributesOfItem(atPath: path + "-wal")
                walSize = (walAttributes[.size] as? NSNumber)?.int64Value ?? 0
                walModification = walAttributes[.modificationDate] as? Date ?? .distantPast
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                walSize = nil
                walModification = nil
            }
        }

        var latestModification: Date {
            max(databaseModification, walModification ?? .distantPast)
        }
    }

    private struct CachedDatabase {
        var fingerprint: DatabaseFingerprint
        var windowStart: Date
        var lastIndex = -1
        var events: [AntigravityProtoDecoder.GenerationEvent] = []
    }
}
