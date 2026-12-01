import Foundation

/// Business days are local weekdays that aren't Ontario statutory holidays.
enum BusinessDays {
    /// Hours between `start` and `end` that fall on business days.
    static func hours(from start: Date, to end: Date, calendar cal: Calendar = .current) -> Double {
        guard end > start else { return 0 }
        var seconds: TimeInterval = 0
        var day = cal.startOfDay(for: start)
        while day < end, let next = cal.date(byAdding: .day, value: 1, to: day) {
            if isBusinessDay(day, calendar: cal) {
                seconds += min(next, end).timeIntervalSince(max(day, start))
            }
            day = next
        }
        return seconds / 3_600
    }

    static func isBusinessDay(_ date: Date, calendar cal: Calendar = .current) -> Bool {
        let c = cal.dateComponents([.year, .month, .day, .weekday], from: date)
        guard let year = c.year, let month = c.month, let day = c.day, let weekday = c.weekday else { return true }
        if weekday == 1 || weekday == 7 { return false }
        return !ontarioHolidays(year).contains(month * 100 + day)
    }

    /// Ontario statutory holidays as `month * 100 + day`, including the weekday off given in lieu
    /// when New Year's Day, Canada Day, Christmas or Boxing Day falls on a weekend.
    static func ontarioHolidays(_ year: Int) -> Set<Int> {
        let easter = easterSunday(year)
        let fixed = [101, 701, 1225, 1226]
        var days = Set(fixed)
        days.insert(nthMonday(3, month: 2, year: year))                       // Family Day
        days.insert(key(gregorian.date(byAdding: .day, value: -2, to: easter)!)) // Good Friday
        let may24 = date(year, 5, 24)
        days.insert(key(gregorian.date(byAdding: .day, value: -((weekday(may24) + 5) % 7), to: may24)!)) // Victoria Day
        days.insert(nthMonday(1, month: 9, year: year))                       // Labour Day
        days.insert(nthMonday(2, month: 10, year: year))                      // Thanksgiving

        for holiday in fixed {
            var d = date(year, holiday / 100, holiday % 100)
            guard isWeekend(d) else { continue }
            while isWeekend(d) || days.contains(key(d)) {
                d = gregorian.date(byAdding: .day, value: 1, to: d)!
            }
            days.insert(key(d))
        }
        return days
    }

    private static let gregorian: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    private static func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        gregorian.date(from: DateComponents(year: y, month: m, day: d))!
    }

    private static func key(_ d: Date) -> Int {
        let c = gregorian.dateComponents([.month, .day], from: d)
        return c.month! * 100 + c.day!
    }

    /// 1 = Sunday … 7 = Saturday.
    private static func weekday(_ d: Date) -> Int { gregorian.component(.weekday, from: d) }

    private static func isWeekend(_ d: Date) -> Bool { weekday(d) == 1 || weekday(d) == 7 }

    private static func nthMonday(_ n: Int, month: Int, year: Int) -> Int {
        let first = date(year, month, 1)
        let offset = (9 - weekday(first)) % 7 + (n - 1) * 7
        return key(gregorian.date(byAdding: .day, value: offset, to: first)!)
    }

    /// Anonymous Gregorian algorithm.
    private static func easterSunday(_ y: Int) -> Date {
        let a = y % 19, b = y / 100, c = y % 100, d = b / 4, e = b % 4
        let f = (b + 8) / 25, g = (b - f + 1) / 3, h = (19 * a + b - d - g + 15) % 30
        let i = c / 4, k = c % 4, l = (32 + 2 * e + 2 * i - h - k) % 7
        let m = (a + 11 * h + 22 * l) / 451
        return date(y, (h + l - 7 * m + 114) / 31, (h + l - 7 * m + 114) % 31 + 1)
    }
}
