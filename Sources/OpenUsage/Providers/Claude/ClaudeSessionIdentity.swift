import Foundation

/// Conflicting ownership must never be treated as an unattributed session.
enum ClaudeSessionIdentity: Equatable, Sendable {
    case owned(organizationID: String, accountID: String?)
    case unattributed
    case conflicted

    /// Two records name a session's account. Current Claude Code writes a `session-owner` record with
    /// the account and organization each turn ran under; the latest one wins, so a mid-session
    /// `/login` moves the session to the new account instead of dropping it. Sessions from older
    /// versions only carry the bridge records Claude Desktop and Remote Control write
    /// (`ownerOrganizationUuid`), where any disagreement is a conflict.
    ///
    /// Search bounded byte ranges instead of materializing an array of every line. Even a huge
    /// single record checks cancellation each megabyte; complete records still cross chunk edges.
    static func parse(
        _ data: Data,
        isCancelled: () -> Bool = { Task.isCancelled }
    ) -> Self? {
        let newline = Data([UInt8(ascii: "\n")])
        let bridgeMarker = Data(#""ownerOrganizationUuid""#.utf8)
        let sessionOwnerMarker = Data(#""session-owner""#.utf8)
        var owner: String?
        var account: String?
        var bridgeConflicted = false
        var sessionOwner: (organizationID: String, accountID: String)?
        var lineStart = data.startIndex
        var cursor = lineStart
        while cursor < data.endIndex {
            guard !isCancelled() else { return nil }
            let chunkEnd = min(cursor + 1_048_576, data.endIndex)
            while cursor < chunkEnd {
                let separator = data.range(of: newline, in: cursor..<chunkEnd)
                let end = separator?.lowerBound ?? chunkEnd
                cursor = separator?.upperBound ?? chunkEnd
                guard separator != nil || end == data.endIndex else { continue }
                let line = data[lineStart..<end]
                lineStart = cursor
                if line.range(of: sessionOwnerMarker) != nil,
                   let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                   object["type"] as? String == "session-owner",
                   let organizationID = (object["organizationUuid"] as? String)?.nilIfEmpty?.lowercased(),
                   let accountID = (object["accountUuid"] as? String)?.nilIfEmpty?.lowercased()
                {
                    sessionOwner = (organizationID, accountID)
                    continue
                }
                guard !bridgeConflicted, line.range(of: bridgeMarker) != nil,
                      let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let value = object["ownerOrganizationUuid"] as? String, !value.isEmpty
                else { continue }
                let organization = value.lowercased()
                if let owner, owner != organization {
                    bridgeConflicted = true
                    continue
                }
                owner = organization
                if let value = object["ownerAccountUuid"] as? String, !value.isEmpty {
                    let ownerAccount = value.lowercased()
                    if let account, account != ownerAccount {
                        bridgeConflicted = true
                        continue
                    }
                    account = ownerAccount
                }
            }
        }
        guard !isCancelled() else { return nil }
        if let sessionOwner {
            return .owned(organizationID: sessionOwner.organizationID, accountID: sessionOwner.accountID)
        }
        if bridgeConflicted { return .conflicted }
        return owner.map { .owned(organizationID: $0, accountID: account) } ?? .unattributed
    }
}
