import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Date Helpers

public extension Date {
    var relativeString: String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter.localizedString(for: self, relativeTo: Date())
    }

    var countdownString: String {
        let interval = timeIntervalSinceNow
        guard interval > 0 else { return "now" }
        if interval < 60 { return "in <1m" }

        let totalMinutes = Int(interval / 60)
        let days = totalMinutes / 1_440
        let hours = (totalMinutes % 1_440) / 60
        let minutes = totalMinutes % 60

        var parts: [String] = []
        if days > 0 {
            parts.append("\(days)d")
        }
        if hours > 0 || days > 0 {
            parts.append("\(hours)h")
        }
        if minutes > 0 || parts.isEmpty {
            parts.append("\(minutes)m")
        }

        return "in \(parts.joined(separator: " "))"
    }

    /// Compact absolute reset timestamp suitable for the compact
    /// dashboard layout — "DD/MM HH:MM" in the user's local timezone.
    /// Reads dense-on-purpose so the whole row (label, reset, percent)
    /// fits on one line even on narrower windows.
    var absoluteResetString: String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar.current
        formatter.timeZone = TimeZone.current
        formatter.locale = Locale.current
        formatter.dateFormat = "dd/MM HH:mm"
        return formatter.string(from: self)
    }
}

public extension Double {
    var compactString: String {
        if self >= 1_000_000_000 {
            return String(format: "%.1fB", self / 1_000_000_000).replacingOccurrences(of: ".0", with: "")
        } else if self >= 1_000_000 {
            return String(format: "%.1fM", self / 1_000_000).replacingOccurrences(of: ".0", with: "")
        } else if self >= 1_000 {
            return String(format: "%.1fK", self / 1_000).replacingOccurrences(of: ".0", with: "")
        } else {
            return String(format: "%.0f", self)
        }
    }
}

public func formattedMetricValue(
    _ value: Double,
    unit: String,
    maximumFractionDigits: Int = 2
) -> String {
    let unitLower = unit.lowercased()
    switch unitLower {
    case "tokens", "tok":
        return "\(value.compactString) tokens"
    case "requests", "req":
        return "\(value.compactString) reqs"
    case "usd", "$":
        return signedCurrency("$", value, maximumFractionDigits: maximumFractionDigits)
    case "gbp", "£":
        return signedCurrency("£", value, maximumFractionDigits: maximumFractionDigits)
    case "eur", "€":
        return signedCurrency("€", value, maximumFractionDigits: maximumFractionDigits)
    case "msg", "msgs":
        return "\(value.compactString) msgs"
    case "hrs":
        return "\(value.compactString) hrs"
    case "credits":
        return "\(value.compactString) credits"
    case "":
        return value.compactString
    default:
        if Locale.commonISOCurrencyCodes.contains(unit.uppercased()) {
            return "\(adaptiveCurrencyNumber(value, maximumFractionDigits: maximumFractionDigits)) \(unit.uppercased())"
        }
        return "\(value.compactString) \(unit)"
    }
}

/// "-$0.82", not "$-0.82": the sign leads the symbol.
private func signedCurrency(_ symbol: String, _ value: Double, maximumFractionDigits: Int) -> String {
    let digits = adaptiveCurrencyNumber(abs(value), maximumFractionDigits: maximumFractionDigits)
    // A value that rounds to zero keeps no sign ("$0.00", not "-$0.00").
    let isNegative = value < 0 && digits.contains { $0 != "0" && $0 != "." }
    return (isNegative ? "-" : "") + symbol + digits
}

private func adaptiveCurrencyNumber(
    _ value: Double,
    maximumFractionDigits: Int
) -> String {
    let maximumDigits = min(max(maximumFractionDigits, 2), 6)
    guard maximumDigits > 2 else { return String(format: "%.2f", value) }

    let tolerance = 0.5 * pow(10, -Double(maximumDigits))
    let roundedToCents = (value * 100).rounded() / 100
    guard abs(value - roundedToCents) >= tolerance else {
        return String(format: "%.2f", value)
    }

    for digits in 3...maximumDigits {
        let scale = pow(10, Double(digits))
        let rounded = (value * scale).rounded() / scale
        if abs(value - rounded) < tolerance {
            return String(format: "%.*f", digits, value)
        }
    }
    return String(format: "%.*f", maximumDigits, value)
}
