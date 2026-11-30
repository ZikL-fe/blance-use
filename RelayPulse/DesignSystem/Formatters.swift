import Foundation

enum DateFormatters {
    private static func cachedDateFormatter(
        key: String,
        format: String,
        localeIdentifier: String = "en_US_POSIX",
        timeZone: TimeZone = .current
    ) -> DateFormatter {
        let dict = Thread.current.threadDictionary
        let fullKey = "RelayPulse.df.\(key)"
        if let existing = dict[fullKey] as? DateFormatter {
            if existing.timeZone != timeZone {
                existing.timeZone = timeZone
            }
            return existing
        }
        let df = DateFormatter()
        df.dateFormat = format
        df.locale = Locale(identifier: localeIdentifier)
        df.timeZone = timeZone
        dict[fullKey] = df
        return df
    }

    private static func cachedISO8601Formatter(key: String, fractionalSeconds: Bool) -> ISO8601DateFormatter {
        let dict = Thread.current.threadDictionary
        let fullKey = "RelayPulse.iso.\(key)"
        if let existing = dict[fullKey] as? ISO8601DateFormatter {
            return existing
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = fractionalSeconds
            ? [.withInternetDateTime, .withFractionalSeconds]
            : [.withInternetDateTime]
        dict[fullKey] = iso
        return iso
    }

    static var apiDay: DateFormatter {
        cachedDateFormatter(key: "apiDay", format: "yyyy-MM-dd")
    }

    static var apiHour: DateFormatter {
        cachedDateFormatter(key: "apiHour", format: "yyyy-MM-dd HH:00")
    }

    static var monthDay: DateFormatter {
        cachedDateFormatter(key: "monthDay", format: "MM/dd", localeIdentifier: "zh_CN")
    }

    static var hourLabel: DateFormatter {
        cachedDateFormatter(key: "hourLabel", format: "HH:00")
    }

    static var fullDate: DateFormatter {
        cachedDateFormatter(key: "fullDate", format: "yyyy年MM月dd日", localeIdentifier: "zh_CN")
    }

    static var shortTime: DateFormatter {
        cachedDateFormatter(key: "shortTime", format: "HH:mm:ss")
    }

    private static let trendFormats = [
        "yyyy-MM-dd",
        "yyyy-MM-dd HH:mm",
        "yyyy-MM-dd HH:mm:ss",
        "yyyy-MM-dd'T'HH:mm:ssZ",
        "yyyy-MM-dd'T'HH:mm:ss.SSSZ",
        "yyyy-MM-dd'T'HH:mm:ss"
    ]

    static func parseTrendDate(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        for format in trendFormats {
            let df = cachedDateFormatter(key: "trend.\(format)", format: format)
            if let date = df.date(from: trimmed) {
                return date
            }
        }
        if let date = cachedISO8601Formatter(key: "fractional", fractionalSeconds: true).date(from: trimmed) {
            return date
        }
        return cachedISO8601Formatter(key: "standard", fractionalSeconds: false).date(from: trimmed)
    }
}

enum ValueFormatter {
    static func currency(_ amount: Double, currency: DisplayCurrency, compact: Bool = false) -> String {
        let safeAmount = amount.isFinite ? amount : 0
        if compact && abs(safeAmount) >= 10_000 {
            return "\(currency.symbol)\(String(format: "%.1f万", safeAmount / 10_000))"
        }
        if currency == .jpy {
            return "\(currency.symbol)\(String(format: "%.0f", safeAmount))"
        }
        if abs(safeAmount) > 0 && abs(safeAmount) < 0.01 {
            return "\(currency.symbol)\(String(format: "%.4f", safeAmount))"
        }
        return "\(currency.symbol)\(String(format: "%.2f", safeAmount))"
    }

    static func usd(_ amount: Double) -> String {
        let safeAmount = amount.isFinite ? amount : 0
        if abs(safeAmount) > 0 && abs(safeAmount) < 0.01 {
            return "$\(String(format: "%.4f", safeAmount))"
        }
        return "$\(String(format: "%.2f", safeAmount))"
    }

    static func rate(_ rate: Double) -> String {
        let safe = rate.isFinite ? rate : 0
        if safe.truncatingRemainder(dividingBy: 1) == 0 {
            return String(format: "%.0f", safe)
        }
        var formatted = String(format: "%.6f", safe)
        while formatted.hasSuffix("0") {
            formatted.removeLast()
        }
        if formatted.hasSuffix(".") {
            formatted.removeLast()
        }
        return formatted
    }

    static func tokens(_ count: Int64) -> String {
        let value = Double(max(0, count))
        switch value {
        case 1_000_000_000...:
            return String(format: "%.2fB", value / 1_000_000_000)
        case 1_000_000...:
            return String(format: "%.2fM", value / 1_000_000)
        case 1_000...:
            return String(format: "%.1fK", value / 1_000)
        default:
            return "\(count)"
        }
    }

    static func requests(_ count: Int64) -> String {
        let value = Double(max(0, count))
        if value >= 1_000_000 {
            return String(format: "%.2fM", value / 1_000_000)
        } else if value >= 10_000 {
            return String(format: "%.1fK", value / 1_000)
        }
        return NumberFormatter.localizedString(from: NSNumber(value: count), number: .decimal)
    }

    static func percent(_ share: Double) -> String {
        let clamped = max(0, min(1, share.isFinite ? share : 0))
        return String(format: "%.1f%%", clamped * 100)
    }
}
