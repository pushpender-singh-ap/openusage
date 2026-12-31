import Foundation

/// Hourly account usage from `/api/monitor/usage/model-usage` (server UTC+08:00 `x_time`), aggregated
/// into local calendar days. `tokensUsage` already sums all models: adding `modelDataList` or
/// `totalUsage` would double-count. There is no billed cost or input/output/cache breakdown. The
/// owner-approved approximation treats all reported tokens as GLM-5.3 input, using the shared
/// pricing engine; it is not measured spend.
enum ZAIUsageHistoryMapper {
    static func map(
        _ bodies: [Data], now: Date, calendar: Calendar = .current, pricing: ModelPricing = .empty
    ) throws -> DailyUsageSeries {
        let formatter = ZAIUsageClient.reportingFormatter("yyyy-MM-dd HH:mm")

        let window = UsageHistoryWindow.dayKeys(through: now, calendar: calendar)
        var seen: Set<String> = []
        var tokensByDay: [String: Int] = [:]
        var total = 0

        for body in bodies {
            guard let root = ProviderParse.jsonObject(body),
                  ProviderParse.bool(root["success"]) != false,
                  let data = root["data"] as? [String: Any],
                  let timestamps = data["x_time"] as? [String],
                  let counts = data["tokensUsage"] as? [Any],
                  timestamps.count == counts.count,
                  data["granularity"] == nil || data["granularity"] as? String == "hourly" else {
                throw ZAIUsageError.invalidResponse
            }

            for (timestamp, value) in zip(timestamps, counts) {
                guard let date = formatter.date(from: timestamp),
                      formatter.string(from: date) == timestamp,
                      ZAIUsageClient.reportingCalendar.component(.minute, from: date) == 0,
                      seen.insert(timestamp).inserted,
                      let number = ProviderParse.number(value),
                      let tokens = Int(exactly: number),
                      tokens >= 0 else {
                    throw ZAIUsageError.invalidResponse
                }
                // A bucket spanning local midnight belongs to the day on which the hour began.
                let day = DailyUsageAccumulator.dayKey(from: date, calendar: calendar)
                guard date <= now, window.contains(day) else { continue }
                let sum = total.addingReportingOverflow(tokens)
                guard !sum.overflow else { throw ZAIUsageError.invalidResponse }
                total = sum.partialValue
                tokensByDay[day, default: 0] += tokens
            }
        }

        let entries = tokensByDay.keys.sorted().map { day in
            let tokens = tokensByDay[day, default: 0]
            let cost = pricing.estimatedCostDollars(
                model: "glm-5.3", tokens: TokenBreakdown(input: tokens), applyLongContextRates: false
            )
            return DailyUsageEntry(date: day, totalTokens: tokens, costUSD: cost)
        }
        return DailyUsageSeries(daily: entries)
    }
}
