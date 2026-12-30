import Foundation

/// Round numbers and evenly spaced time buckets for chart axes.
public enum Axis {
    /// The next round number at or above `value`. `binary` rounds in units of 1024, for bytes.
    public static func top(_ value: Double, binary: Bool = false) -> Double {
        guard value > 0, value.isFinite else { return 1 }
        var unit = 1.0
        if binary { while value >= unit * 1024 { unit *= 1024 } }
        let v = value / unit
        let power = pow(10, floor(log10(v)))
        let step = [1, 1.5, 2, 3, 4, 5, 6, 8, 10].first { v <= $0 * power * 1.000001 } ?? 10
        return step * power * unit
    }

    /// Every bucket from `from` to `to`, quiet ones included. Days follow the calendar, so
    /// they stay whole when the clocks change.
    public static func buckets(from: Date, to: Date, size: TimeInterval, calendar: Calendar = .current) -> [DateInterval] {
        guard from <= to else { return [] }
        var out: [DateInterval] = []
        if size >= 86400 {
            var start = calendar.startOfDay(for: from)
            while start <= to, let end = calendar.date(byAdding: .day, value: 1, to: start) {
                out.append(DateInterval(start: start, end: end))
                start = end
            }
        } else {
            let shift = Double(calendar.timeZone.secondsFromGMT(for: to))
            var t = floor((from.timeIntervalSince1970 + shift) / size) * size - shift
            while t <= to.timeIntervalSince1970 {
                out.append(DateInterval(start: Date(timeIntervalSince1970: t), duration: size))
                t += size
            }
        }
        return out
    }

    /// The bucket that holds `date`.
    public static func index(of date: Date, in buckets: [DateInterval]) -> Int? {
        var low = 0
        var high = buckets.count
        while low < high {
            let mid = (low + high) / 2
            if buckets[mid].end <= date { low = mid + 1 } else { high = mid }
        }
        return low < buckets.count && buckets[low].start <= date ? low : nil
    }
}
