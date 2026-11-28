import Foundation

















// MARK: - ModelUsageCalendar

nonisolated enum ModelUsageCalendar {
    static func days(_ rows: [ModelUsageRollup], count: Int, now: Date, calendar: Calendar = .current) -> [ModelUsageDay] {
        let today = calendar.startOfDay(for: now)
        var totals: [Date: ModelUsageDay] = [:]
        for row in rows where row.start <= now {
            let day = calendar.startOfDay(for: row.start)
            var value = totals[day] ?? ModelUsageDay(date: day)
            value.tokens += row.tokens.total; value.requests += row.requests; value.runs += row.runs
            totals[day] = value
        }
        return (0..<count).reversed().compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: -offset, to: today) else { return nil }
            return totals[date] ?? ModelUsageDay(date: date)
        }
    }

    /// Local wall-clock hour determines the row; a repeated autumn hour lands in the same cell.
    static func twoHourIndex(_ date: Date, calendar: Calendar = .current) -> Int {
        calendar.component(.hour, from: date) / 2
    }

    static func streaks(_ days: [ModelUsageDay]) -> (current: Int, longest: Int) {
        var longest = 0, run = 0
        for day in days { run = day.tokens > 0 ? run + 1 : 0; longest = max(longest, run) }
        if days.last?.tokens == 0 {
            run = 0
            for day in days.dropLast().reversed() { guard day.tokens > 0 else { break }; run += 1 }
        }
        return (run, longest)
    }
}

