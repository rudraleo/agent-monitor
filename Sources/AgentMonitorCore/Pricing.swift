import Foundation

/// List prices in USD per million tokens. Claude rates are from
/// platform.claude.com/docs/en/about-claude/pricing, read 25 Dec 2026.
/// Gemini rates are the paid Standard tier from ai.google.dev/gemini-api/docs/pricing, read the same
/// day. From 12 Jan 2027 Gemini 4 also charges for cache writes, which its agent does not record.
/// A model without an entry has no cost shown rather than a guessed one.
public enum Pricing {
    public struct Rate {
        var input, write5m, write1h, read, output: Double
        static func gemini(_ input: Double, _ read: Double, _ output: Double) -> Rate { Rate(input: input, write5m: input, write1h: input, read: read, output: output) }
    }

    /// Longest matching prefix wins, so "claude-opus-5-6" beats "claude-opus-5".
    private static let rates: [(String, Rate)] = [
        ("claude-fable-5-2", Rate(input: 8, write5m: 10, write1h: 16, read: 0.2, output: 40)),
        ("claude-fable-5-1", Rate(input: 10, write5m: 12.5, write1h: 20, read: 0.25, output: 50)),
        ("claude-fable-5", Rate(input: 10, write5m: 12.5, write1h: 20, read: 1, output: 50)),
        ("claude-opus-5-6", Rate(input: 4, write5m: 5, write1h: 8, read: 0.2, output: 20)),
        ("claude-opus-5-5", Rate(input: 4, write5m: 5, write1h: 8, read: 0.2, output: 20)),
        ("claude-opus-5", Rate(input: 5, write5m: 6.25, write1h: 10, read: 0.5, output: 25)),
        ("claude-opus-4-8", Rate(input: 5, write5m: 6.25, write1h: 10, read: 0.5, output: 25)),
        ("claude-opus-4-7", Rate(input: 5, write5m: 6.25, write1h: 10, read: 0.5, output: 25)),
        ("claude-opus-4-6", Rate(input: 5, write5m: 6.25, write1h: 10, read: 0.5, output: 25)),
        ("claude-opus-4-5", Rate(input: 5, write5m: 6.25, write1h: 10, read: 0.5, output: 25)),
        ("claude-sonnet-5-6", Rate(input: 2, write5m: 2.5, write1h: 4, read: 0.1, output: 10)),
        ("claude-sonnet-5-5", Rate(input: 2, write5m: 2.5, write1h: 4, read: 0.1, output: 10)),
        ("claude-sonnet-5", Rate(input: 2, write5m: 2.5, write1h: 4, read: 0.2, output: 10)),
        ("claude-sonnet-4", Rate(input: 3, write5m: 3.75, write1h: 6, read: 0.3, output: 15)),
        ("gemini-4-carbon", .gemini(4, 0.2, 20)),
        ("gemini-4-neon", .gemini(3, 0.15, 15)),
        ("gemini-helium", .gemini(1.5, 0.075, 7.5)),
        ("gemini-4-hydrogen", .gemini(1.5, 0.075, 7.5)),
        ("claude-haiku-4-5", Rate(input: 1, write5m: 1.25, write1h: 2, read: 0.1, output: 5)),
    ]

    private static let fastModels = ["claude-fable-5-2", "claude-opus-5"]

    static func rate(model: String, promptTokens: Int) -> Rate? {
        if model.hasPrefix("claude-haiku-5-5") {
            return promptTokens > 100_000
                ? Rate(input: 0.5, write5m: 0.625, write1h: 1, read: 0.05, output: 2.5)
                : Rate(input: 0.1, write5m: 0.125, write1h: 0.2, read: 0.01, output: 0.5)
        }
        return rates.filter { model.hasPrefix($0.0) }.max { $0.0.count < $1.0.count }?.1
    }

    /// The published price of a model for ordinary requests.
    public static func published(_ model: String) -> Price? {
        rate(model: model, promptTokens: 0).map { Price(input: $0.input, write: $0.write5m, read: $0.read, output: $0.output) }
    }

    /// Input excludes cached tokens. Fast mode doubles, US-only inference adds 10%.
    public static func cost(
        model: String, input: Int, write5m: Int, write1h: Int, read: Int, output: Int,
        fast: Bool = false, usOnly: Bool = false
    ) -> Double? {
        guard let r = rate(model: model, promptTokens: input + write5m + write1h + read) else {
            return nil
        }
        var usd =
            (Double(input) * r.input + Double(write5m) * r.write5m + Double(write1h) * r.write1h
                + Double(read) * r.read + Double(output) * r.output) / 1_000_000
        if fast, fastModels.contains(where: model.hasPrefix) { usd *= 2 }
        if usOnly { usd *= 1.1 }
        return usd
    }

    /// Claude 4.6 and later have a 1M window; earlier models have 200k. Zero means unknown.
    public static func contextWindow(model: String) -> Int {
        guard model.hasPrefix("claude-") else { return 0 }
        let numbers = model.split(separator: "-").compactMap { Int($0) }.filter { $0 < 100 }
        let major = numbers.first ?? 0
        let minor = numbers.count > 1 ? numbers[1] : 0
        return major > 4 || (major == 4 && minor >= 6) ? 1_000_000 : 200_000
    }
}
