import Foundation

/// One account (and organization, when the login names one) whose local Claude history a card counts.
/// A card normally has one; the Claude Code login's card adds each account it followed this session.
struct ClaudeHistoryOwner: Hashable, Sendable {
    let accountID: String?
    let organizationID: String?

    init(accountID: String?, organizationID: String?) {
        self.accountID = accountID?.lowercased()
        self.organizationID = organizationID?.lowercased()
    }

    /// `account|organization`, or a bare account UUID for a login that names no organization.
    init?(identityKey: String) {
        let parts = identityKey.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard let account = parts.first, !account.isEmpty, parts.count <= 2 else { return nil }
        self.init(accountID: account, organizationID: parts.count == 2 ? parts[1].nilIfEmpty : nil)
    }

    /// Owns sessions the given organization (and, when recorded, account) wrote.
    func owns(organizationID organization: String, accountID account: String?) -> Bool {
        guard let organizationID, organization == organizationID else { return false }
        return accountID == nil || account == accountID
    }
}

/// What a card does with a session whose owner record names an account no Claude card shows (say, an
/// account Claude Code used while OpenUsage wasn't watching). Each such session counts on exactly one
/// card, so switching accounts never makes token counts disappear.
enum ClaudeUnknownOwnerHandling: Sendable {
    /// Leave it out: another card takes these sessions.
    case exclude
    /// Count it: the Claude Code login's card, or the only Claude card.
    case include
    /// Count it the way a session that records no account counts (when no Claude Code login card
    /// exists): on the card for the account Claude Code is signed in to right now.
    case asUnattributed
}

extension ClaudeLogUsageScanner {
    /// Both direct agents and workflow agents belong to the session above `subagents/`.
    /// Resolve that session before reading bridge ownership or looking up Desktop's session index.
    /// Missing parents remain unattributed rather than treating an agent as an independent session.
    static func owningSessionFile(
        for file: JSONLScanning.DiscoveredFile,
        filesByPath: [String: JSONLScanning.DiscoveredFile]
    ) -> JSONLScanning.DiscoveredFile? {
        var directory = URL(fileURLWithPath: file.path).deletingLastPathComponent()
        while directory.path != "/", directory.lastPathComponent != "projects" {
            if directory.lastPathComponent == "subagents" {
                let parentPath = directory.deletingLastPathComponent().appendingPathExtension("jsonl").path
                return filesByPath[parentPath]
            }
            directory.deleteLastPathComponent()
        }
        return file
    }

    /// The `.claude` dirs Cowork (the Claude desktop app's agent mode) creates, one per session,
    /// under `~/Library/Application Support/Claude/local-agent-mode-sessions/<group>/<sub>/local_*`
    /// (plus an `agent/local_*` variant one level deeper). Each holds the same `projects/**/*.jsonl`
    /// session logs as `~/.claude`, so they scan as additional roots. The walk is bounded to those
    /// known levels — session dirs contain full sandbox homes we must not recurse into. `<group>` is the
    /// account and `<sub>` the organization; with no owners, or an owner without an organization, every
    /// session is a root and `ownedUsageFiles` decides.
    static func coworkClaudeDirs(home: URL, owners: [ClaudeHistoryOwner]) -> [URL] {
        let base = home
            .appendingPathComponent("Library/Application Support/Claude/local-agent-mode-sessions")
        let unfiltered = owners.isEmpty || owners.contains { $0.organizationID == nil }

        func subdirectories(of url: URL) -> [URL] {
            let contents = (try? FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
            )) ?? []
            return contents.filter {
                (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            }
        }

        var dirs: [URL] = []
        for group in subdirectories(of: base) {
            let account = group.lastPathComponent.lowercased()
            guard unfiltered || owners.contains(where: { $0.accountID == nil || $0.accountID == account })
            else { continue }
            for sub in subdirectories(of: group) {
                guard unfiltered || owners.contains(where: {
                    $0.owns(organizationID: sub.lastPathComponent.lowercased(), accountID: account)
                }) else { continue }
                var sessions = subdirectories(of: sub)
                for holder in sessions where holder.lastPathComponent == "agent" {
                    sessions.append(contentsOf: subdirectories(of: holder))
                }
                for session in sessions {
                    dirs.append(session.appendingPathComponent(".claude"))
                }
            }
        }
        return dirs.sorted { $0.path < $1.path }
    }

    /// Cowork roots carry their organization in the directory layout. Other sessions identify theirs
    /// in a bridge event or Desktop's account-and-organization-scoped session index; subagent files
    /// inherit their parent session's ownership. A file counts once when it belongs to any owner. Keep
    /// this outside the shared parsed-entry cache.
    func ownedUsageFiles(
        _ files: [JSONLScanning.DiscoveredFile],
        owners: [ClaudeHistoryOwner],
        claimsDefaultHome: Bool
    ) -> [JSONLScanning.DiscoveredFile] {
        let coworkPrefix = homeDirectory()
            .appendingPathComponent("Library/Application Support/Claude/local-agent-mode-sessions")
            .resolvingSymlinksInPath().path + "/"
        let filesByPath = Dictionary(files.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        var seenPaths: Set<String> = []
        var ownedFiles: [JSONLScanning.DiscoveredFile] = []
        var desktopSessionIDs: Set<String>?
        var allDesktopSessionIDs: Set<String>?
        let defaultProjectPrefixes = claimsDefaultHome
            ? defaultConfigRoots().map { $0.appendingPathComponent("projects").resolvingSymlinksInPath().path + "/" }
            : []
        // Optional values retain read failures for this pass without persisting them.
        var identities: [String: ClaudeSessionIdentity?] = [:]

        for file in files {
            guard !Task.isCancelled else { return [] }
            guard seenPaths.insert(file.path).inserted else { continue }
            let canonicalPath = URL(fileURLWithPath: file.path).resolvingSymlinksInPath().path
            if canonicalPath.hasPrefix(coworkPrefix) {
                let components = canonicalPath.dropFirst(coworkPrefix.count).split(separator: "/")
                if components.count > 1, owners.contains(where: {
                    $0.owns(organizationID: components[1].lowercased(), accountID: components[0].lowercased())
                }) {
                    ownedFiles.append(file)
                }
                continue
            }

            let sessionFile = Self.owningSessionFile(for: file, filesByPath: filesByPath)
            guard let sessionFile else { continue }
            if identities[sessionFile.path] == nil {
                identities[sessionFile.path] = .some(sessionIdentity(sessionFile))
            }
            guard let result = identities[sessionFile.path], let ownership = result else { continue }
            if case .conflicted = ownership { continue }
            if case let .owned(organization, account) = ownership {
                if owners.contains(where: { $0.owns(organizationID: organization, accountID: account) }) {
                    ownedFiles.append(file)
                    continue
                }
                // Another card's session stays there. One from an account no card shows still counts
                // once, on the card `unknownOwners` names.
                guard !otherCardOwners.contains(where: { $0.owns(organizationID: organization, accountID: account) })
                else { continue }
                switch unknownOwners {
                case .exclude:
                    continue
                case .include:
                    ownedFiles.append(file)
                    continue
                case .asUnattributed:
                    break
                }
            }
            if allowsUnattributedSessions {
                ownedFiles.append(file)
                continue
            }
            let sessionID = URL(fileURLWithPath: sessionFile.path)
                .deletingPathExtension().lastPathComponent.lowercased()
            if desktopSessionIDs == nil {
                desktopSessionIDs = indexedDesktopSessionIDs(for: owners)
            }
            if desktopSessionIDs?.contains(sessionID) == true {
                ownedFiles.append(file)
                continue
            }
            // Desktop indexes every session it runs; an indexed session belongs to that Desktop login.
            guard defaultProjectPrefixes.contains(where: { canonicalPath.hasPrefix($0) }) else { continue }
            if allDesktopSessionIDs == nil { allDesktopSessionIDs = allIndexedDesktopSessionIDs() }
            if allDesktopSessionIDs?.contains(sessionID) != true {
                ownedFiles.append(file)
            }
        }
        return ownedFiles
    }

    /// Only a scoped card answering for the identity Claude Code is signed in to right now.
    func isCurrentDefaultLogin(_ owners: [ClaudeHistoryOwner]) -> Bool {
        let identities = owners.compactMap { owner in
            owner.accountID.map { account in owner.organizationID.map { "\(account)|\($0)" } ?? account }
        }
        guard !identities.isEmpty, let current = currentDefaultLoginIdentity()?.lowercased() else { return false }
        return identities.contains(current)
    }

    private var desktopSessionIndexRoot: URL {
        homeDirectory().appendingPathComponent("Library/Application Support/Claude/claude-code-sessions")
    }

    /// Sessions Desktop indexed under any owner's account and organization.
    private func indexedDesktopSessionIDs(for owners: [ClaudeHistoryOwner]) -> Set<String> {
        owners.reduce(into: Set<String>()) { ids, owner in
            guard let account = owner.accountID, let organization = owner.organizationID else { return }
            ids.formUnion(indexedDesktopSessionIDs(
                in: desktopSessionIndexRoot.appendingPathComponent(account).appendingPathComponent(organization)
            ))
        }
    }

    private func allIndexedDesktopSessionIDs() -> Set<String> {
        func subdirectories(of url: URL) -> [URL] {
            ((try? FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            )) ?? []).filter { $0.hasDirectoryPath }
        }
        return subdirectories(of: desktopSessionIndexRoot)
            .flatMap(subdirectories(of:))
            .reduce(into: Set<String>()) { $0.formUnion(indexedDesktopSessionIDs(in: $1)) }
    }

    private func indexedDesktopSessionIDs(in directory: URL) -> Set<String> {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        )) ?? []

        return Set(files.compactMap { file in
            guard file.lastPathComponent.hasPrefix("local_"), file.pathExtension == "json",
                  let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true,
                  let handle = try? FileHandle(forReadingFrom: file)
            else { return nil }
            defer { try? handle.close() }
            guard let prefix = try? handle.read(upToCount: 512),
                  let header = String(data: prefix, encoding: .utf8),
                  let field = header.range(of: #""cliSessionId"\s*:\s*""#, options: .regularExpression),
                  let end = header[field.upperBound...].firstIndex(of: "\""),
                  let sessionID = UUID(uuidString: String(header[field.upperBound..<end]))
            else { return nil }
            return sessionID.uuidString.lowercased()
        })
    }

    private func sessionIdentity(
        _ file: JSONLScanning.DiscoveredFile
    ) -> ClaudeSessionIdentity? {
        if let cached = sessionOwnership[file.path],
           cached.size == file.size, cached.mtime == file.mtime
        {
            return cached.identity
        }

        do {
            let data = try readOwnershipData(URL(fileURLWithPath: file.path))
            guard let identity = ClaudeSessionIdentity.parse(data), !Task.isCancelled else { return nil }
            sessionOwnership[file.path] = (file.size, file.mtime, identity)
            return identity
        } catch {
            AppLog.warn(LogTag.plugin("claude"), "Failed to read Claude session ownership from \(file.path): \(error)")
            return nil
        }
    }
}
