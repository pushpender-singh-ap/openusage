import Foundation

/// The one failure Antigravity surfaces. What went wrong with each local server (a refused call, a decode
/// miss) goes to the log, and the next server is tried; the user only needs to know that none answered.
enum AntigravityError: Error, LocalizedError, Equatable {
    /// No local Antigravity server answered. An error when there is no local usage to show either,
    /// otherwise the notice shown beside that usage.
    case notRunning

    var errorDescription: String? {
        switch self {
        case .notRunning:
            return "Start Antigravity or run `agy` to see live quotas."
        }
    }
}
