import Foundation

/// Response of GET https://cursor.com/api/usage-summary. Amounts are in cents.
struct UsageSummary: Decodable {
    struct Bucket: Decodable {
        let enabled: Bool?
        let used: Double?
        let limit: Double?
        let remaining: Double?
    }

    struct Usage: Decodable {
        let overall: Bucket?
        let plan: Bucket?
        let onDemand: Bucket?
    }

    let billingCycleStart: String?
    let billingCycleEnd: String?
    let membershipType: String?
    let limitType: String?
    let isUnlimited: Bool?
    let individualUsage: Usage?
    let teamUsage: Usage?
}

/// Normalized view of the summary for display.
struct UsageSnapshot {
    let usedDollars: Double
    let limitDollars: Double?
    let onDemandUsedDollars: Double?
    let onDemandLimitDollars: Double?
    let periodStart: Date?
    let periodEnd: Date?
    let membershipType: String?
    let isUnlimited: Bool
    let fetchedAt: Date

    /// The plan's own spending limit, or nil if the plan has none (unlimited, or no limit reported).
    var planLimitDollars: Double? {
        guard !isUnlimited, let limit = limitDollars, limit > 0 else { return nil }
        return limit
    }

    var daysLeft: Int? {
        guard let end = periodEnd else { return nil }
        let secs = end.timeIntervalSinceNow
        return secs > 0 ? Int((secs / 86_400).rounded(.up)) : 0
    }

    /// Hours elapsed in the billing period so far. The current hour counts as a whole hour,
    /// so the average changes by 1/n each hour instead of jumping at midnight. At least 1,
    /// and never more than the period's length.
    var periodElapsedHours: Double? {
        guard let start = periodStart else { return nil }
        var hours = max(1, (fetchedAt.timeIntervalSince(start) / 3_600).rounded(.up))
        if let total = periodTotalHours { hours = min(hours, total) }
        return hours
    }

    /// Length of the billing period in hours.
    var periodTotalHours: Double? {
        guard let start = periodStart, let end = periodEnd else { return nil }
        return max(1, (end.timeIntervalSince(start) / 3_600).rounded())
    }

    /// Hours the average divides by. Hourly (`h`) after the first 12 hours; before that, a parabola
    /// `6 + h²/24` that starts at 6 with a flat slope and meets `h` at 12 with the same value and slope.
    /// It's always ≥ `h` (the difference is `(h − 12)²/24`), so the first hours of a period don't
    /// extrapolate a few dollars into huge per-day figures.
    var periodEffectiveHours: Double? {
        guard let h = periodElapsedHours else { return nil }
        return Self.smoothedHours(h)
    }

    static let smoothingHours: Double = 12

    static func smoothedHours(_ h: Double) -> Double {
        let n = smoothingHours
        return h >= n ? h : n / 2 + h * h / (2 * n)
    }

    /// Average spend per 24 hours so far this period, e.g. $60 after 48 hours → $30, after 49 → $29.39.
    var periodDailyAverage: Double? {
        guard let hours = periodEffectiveHours else { return nil }
        return usedDollars * 24 / hours
    }

    /// Spend by the end of the billing period if the current (smoothed) hourly rate holds.
    var projectedDollars: Double? {
        guard let elapsed = periodEffectiveHours, let total = periodTotalHours else { return nil }
        return usedDollars * total / elapsed
    }

    /// Business-day hours (see `BusinessDays`) elapsed so far, counted like `periodElapsedHours`.
    var periodElapsedBusinessHours: Double? {
        guard let start = periodStart else { return nil }
        var hours = max(1, BusinessDays.hours(from: start, to: fetchedAt).rounded(.up))
        if let total = periodTotalBusinessHours { hours = min(hours, total) }
        return hours
    }

    var periodTotalBusinessHours: Double? {
        guard let start = periodStart, let end = periodEnd else { return nil }
        return max(1, BusinessDays.hours(from: start, to: end).rounded())
    }

    /// Like `projectedDollars`, but weekends and holidays don't count: the rate is per elapsed
    /// business hour (smoothed the same way), and the period's length is its business hours.
    var businessDaysProjectedDollars: Double? {
        guard let elapsed = periodElapsedBusinessHours, let total = periodTotalBusinessHours else { return nil }
        return usedDollars * total / Self.smoothedHours(elapsed)
    }

    init(summary s: UsageSummary, fetchedAt: Date = Date()) {
        let main = s.individualUsage?.overall ?? s.individualUsage?.plan
        usedDollars = (main?.used ?? 0) / 100
        limitDollars = main?.limit.map { $0 / 100 }

        let onDemand = s.individualUsage?.onDemand ?? s.teamUsage?.onDemand
        if let od = onDemand, od.enabled ?? true, let used = od.used, used > 0 {
            onDemandUsedDollars = used / 100
            onDemandLimitDollars = od.limit.map { $0 / 100 }
        } else {
            onDemandUsedDollars = nil
            onDemandLimitDollars = nil
        }

        periodStart = s.billingCycleStart.flatMap(Self.parseDate)
        periodEnd = s.billingCycleEnd.flatMap(Self.parseDate)
        membershipType = s.membershipType
        isUnlimited = s.isUnlimited ?? false
        self.fetchedAt = fetchedAt
    }

    private static func parseDate(_ str: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: str) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: str)
    }
}

enum UsageAPIError: LocalizedError, Equatable {
    case http(Int)
    /// 401: cursor.com didn't accept the session.
    case notLoggedIn
    /// 403: the session is valid but not allowed this data (e.g. a team role without access).
    case forbidden

    var errorDescription: String? {
        switch self {
        case .http(let code): return "Cursor API returned HTTP \(code)."
        case .notLoggedIn: return "Cursor didn't accept your session. Open Cursor and sign in again."
        case .forbidden: return "Your Cursor account doesn't have access to this usage data."
        }
    }

    static func validate(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw UsageAPIError.http(0) }
        switch http.statusCode {
        case 200..<300: return
        case 401: throw UsageAPIError.notLoggedIn
        case 403: throw UsageAPIError.forbidden
        default: throw UsageAPIError.http(http.statusCode)
        }
    }
}

/// One row of POST https://cursor.com/api/dashboard/get-filtered-usage-events.
/// `chargedCents` is what counts toward the usage-summary total.
struct UsageEvent: Decodable {
    let timestamp: String
    let chargedCents: Double?

    var date: Date? {
        Double(timestamp).map { Date(timeIntervalSince1970: $0 / 1000) }
    }
}

private struct UsageEventsPage: Decodable {
    let totalUsageEventsCount: Int?
    let usageEventsDisplay: [UsageEvent]?
}

struct DailyUsage: Identifiable {
    let date: Date  // local start of day
    let dollars: Double
    var id: Date { date }
}

enum UsageAPI {
    static func fetchSummary(session: CursorSession) async throws -> UsageSnapshot {
        var req = URLRequest(url: URL(string: "https://cursor.com/api/usage-summary")!)
        req.setValue(session.cookieHeader, forHTTPHeaderField: "Cookie")
        let data = try await perform(req)
        return UsageSnapshot(summary: try JSONDecoder().decode(UsageSummary.self, from: data))
    }

    /// All usage events in [start, end], following pagination.
    static func fetchEvents(session: CursorSession, from start: Date, to end: Date) async throws -> [UsageEvent] {
        let pageSize = 500
        var events: [UsageEvent] = []
        for page in 1...100 {
            var req = URLRequest(url: URL(string: "https://cursor.com/api/dashboard/get-filtered-usage-events")!)
            req.httpMethod = "POST"
            req.setValue(session.cookieHeader, forHTTPHeaderField: "Cookie")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("https://cursor.com", forHTTPHeaderField: "Origin")
            req.httpBody = try JSONSerialization.data(withJSONObject: [
                "startDate": String(Int64(start.timeIntervalSince1970 * 1000)),
                "endDate": String(Int64(end.timeIntervalSince1970 * 1000)),
                "page": page,
                "pageSize": pageSize,
            ])
            let result = try JSONDecoder().decode(UsageEventsPage.self, from: try await perform(req))
            let batch = result.usageEventsDisplay ?? []
            events += batch
            if batch.count < pageSize { break }
            if let total = result.totalUsageEventsCount, events.count >= total { break }
        }
        return events
    }

    /// Spend per local calendar day for the `days` days ending today (zero-filled).
    /// Usage before `notBefore` (e.g. the billing period start) isn't counted.
    static func fetchDailyUsage(session: CursorSession, days: Int, notBefore: Date? = nil) async throws -> [DailyUsage] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let start = cal.date(byAdding: .day, value: -(days - 1), to: today)!
        let events = try await fetchEvents(session: session, from: max(start, notBefore ?? start), to: Date())

        var totals: [Date: Double] = [:]
        for e in events {
            guard let d = e.date else { continue }
            totals[cal.startOfDay(for: d), default: 0] += (e.chargedCents ?? 0) / 100
        }
        return (0..<days).map { i in
            let day = cal.date(byAdding: .day, value: i, to: start)!
            return DailyUsage(date: day, dollars: totals[day] ?? 0)
        }
    }

    private static func perform(_ request: URLRequest) async throws -> Data {
        var req = request
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 20
        let (data, response) = try await CursorHTTPClient.session.data(for: req)
        try UsageAPIError.validate(response)
        return data
    }
}
