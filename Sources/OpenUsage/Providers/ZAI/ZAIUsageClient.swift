import Foundation

struct ZAIUsageClient: Sendable {
    static let subscriptionURL = URL(string: "https://api.z.ai/api/biz/subscription/list")!
    static let quotaURL = URL(string: "https://api.z.ai/api/monitor/usage/quota/limit")!
    static let modelUsageURL = URL(string: "https://api.z.ai/api/monitor/usage/model-usage")!

    // The monitoring API accepts offset-free timestamps and reports both dates and hours in UTC+8.
    static let reportingCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        return calendar
    }()

    static func reportingFormatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = reportingCalendar
        formatter.timeZone = reportingCalendar.timeZone
        formatter.dateFormat = format
        formatter.isLenient = false
        return formatter
    }

    var http: any HTTPClient

    init(http: any HTTPClient = URLSessionHTTPClient()) {
        self.http = http
    }

    /// The user's active subscription(s) — best-effort, used only to surface the plan name. A failure
    /// here must not blank out the quota meters, so the provider treats it as optional.
    func fetchSubscription(apiKey: String) async throws -> Data {
        try await get(Self.subscriptionURL, apiKey: apiKey)
    }

    /// Session token usage and web-search quotas. Required for a usable snapshot.
    func fetchQuota(apiKey: String) async throws -> Data {
        try await get(Self.quotaURL, apiKey: apiKey)
    }

    /// Beyond seven days Z.ai returns daily totals, which cannot be split at local midnight.
    /// Use disjoint, inclusive ranges of at most 168 reporting hours and require every range.
    func fetchModelUsage(apiKey: String, now: Date, calendar: Calendar = .current) async throws -> [Data] {
        let midnight = calendar.date(byAdding: .day, value: -UsageHistoryWindow.previousDays,
                                     to: calendar.startOfDay(for: now))!
        let formatter = Self.reportingFormatter("yyyy-MM-dd HH:mm:ss")

        // Z.ai can reject simultaneous history queries even when the HTTP status is 200.
        var bodies: [Data] = []
        var start = Self.reportingCalendar.dateInterval(of: .hour, for: midnight)!.start
        while start <= now {
            let next = start.addingTimeInterval(7 * 24 * 3600)
            let end = min(now, next.addingTimeInterval(-1))
            var components = URLComponents(url: Self.modelUsageURL, resolvingAgainstBaseURL: false)!
            components.queryItems = [
                URLQueryItem(name: "startTime", value: formatter.string(from: start)),
                URLQueryItem(name: "endTime", value: formatter.string(from: end))
            ]
            bodies.append(try await get(components.url!, apiKey: apiKey))
            start = next
        }
        return bodies
    }

    private func get(_ url: URL, apiKey: String) async throws -> Data {
        let request = HTTPRequest(
            method: "GET",
            url: url,
            headers: [
                "Authorization": "Bearer \(apiKey)",
                "Accept": "application/json"
            ],
            timeout: 15
        )
        let response: HTTPResponse
        do {
            response = try await http.send(request)
        } catch {
            throw ZAIUsageError.connectionFailed
        }
        switch response.statusCode {
        case 200..<300: return response.body
        case 401, 403: throw ZAIAuthError.invalidKey
        default: throw ZAIUsageError.requestFailed(response.statusCode)
        }
    }
}

enum ZAIUsageError: Error, LocalizedError, Equatable {
    case connectionFailed
    case invalidResponse
    case requestFailed(Int)
    /// The key is valid but the account has no GLM Coding Plan (the quota endpoint answers a 2xx with
    /// `success:false`). Distinct from a malformed/failed request — there is simply nothing to meter.
    case noCodingPlan

    var errorDescription: String? {
        switch self {
        case .connectionFailed:
            return ProviderUsageErrorText.connectionFailed
        case .invalidResponse:
            return ProviderUsageErrorText.invalidResponse
        case .requestFailed(let status):
            return ProviderUsageErrorText.requestFailed(statusCode: status)
        case .noCodingPlan:
            return "No active GLM Coding Plan. Subscribe at z.ai/subscribe to see usage."
        }
    }
}
