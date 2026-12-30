import Foundation

/// List prices in USD per million tokens. Claude rates are from
/// platform.claude.com/docs/en/about-claude/pricing, read 25 Dec 2026.
/// Gemini rates are the paid Standard tier from ai.google.dev/gemini-api/docs/pricing, read the same
/// day. From 12 Jan 2027 Gemini 4 also charges for cache writes, which its agent does not record.
/// OpenAI rates are the Standard tier from developers.openai.com/api/docs/pricing, read 30 Dec 2026.
/// A model without an entry has no cost shown rather than a guessed one.
public enum Pricing {
    public struct Rate {
        var input, write5m, write1h, read, output: Double
        static func gemini(_ input: Double, _ read: Double, _ output: Double) -> Rate {
            Rate(input: input, write5m: input, write1h: input, read: read, output: output)
        }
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

    /// OpenAI's models need their whole name: "gpt-5.2-codex" has no price of its own there, and it need not cost what "gpt-5.2" does.
    /// Its two cache writes last 30 minutes and 12 hours. Where it charges none, they are ordinary input.
    private static let openAI: [String: Rate] = [
        "gpt-6.3-astra": Rate(input: 8, write5m: 10, write1h: 20, read: 0.4, output: 40),
        "gpt-6.2-astra": Rate(input: 8, write5m: 10, write1h: 20, read: 0.4, output: 40),
        "gpt-6-astra": Rate(input: 10, write5m: 12.5, write1h: 25, read: 1, output: 50),
        "gpt-6.2-sol": Rate(input: 2, write5m: 2.5, write1h: 5, read: 0.1, output: 10),
        "gpt-6.1-sol": Rate(input: 2, write5m: 2.5, write1h: 5, read: 0.1, output: 10),
        "gpt-6-sol": Rate(input: 2, write5m: 2.5, write1h: 5, read: 0.2, output: 10),
        "gpt-6.1-terra": Rate(input: 1, write5m: 1.25, write1h: 2.5, read: 0.05, output: 5),
        "gpt-6-luna": Rate(input: 0.1, write5m: 0.125, write1h: 0.25, read: 0.01, output: 0.5),
        "gpt-5.6-sol": Rate(input: 5, write5m: 6.25, write1h: 12.5, read: 0.5, output: 30),
        "gpt-5.6-terra": Rate(input: 2, write5m: 2.5, write1h: 5, read: 0.2, output: 12),
        "gpt-5.6-luna": Rate(input: 0.2, write5m: 0.25, write1h: 0.5, read: 0.02, output: 1.2),
        "gpt-5.5": Rate(input: 5, write5m: 5, write1h: 5, read: 0.5, output: 30),
        "gpt-5.5-pro": Rate(input: 30, write5m: 30, write1h: 30, read: 30, output: 180),
        "gpt-5.4": Rate(input: 2.5, write5m: 2.5, write1h: 2.5, read: 0.25, output: 15),
        "gpt-5.4-pro": Rate(input: 30, write5m: 30, write1h: 30, read: 30, output: 180),
        "gpt-5.4-mini": Rate(input: 0.75, write5m: 0.75, write1h: 0.75, read: 0.075, output: 4.5),
        "gpt-5.4-nano": Rate(input: 0.2, write5m: 0.2, write1h: 0.2, read: 0.02, output: 1.25),
        "gpt-5.3-codex": Rate(input: 1.75, write5m: 1.75, write1h: 1.75, read: 0.175, output: 14),
        "gpt-5.2": Rate(input: 1.75, write5m: 1.75, write1h: 1.75, read: 0.175, output: 14),
        "gpt-5.2-pro": Rate(input: 21, write5m: 21, write1h: 21, read: 21, output: 168),
        "gpt-5.1": Rate(input: 1.25, write5m: 1.25, write1h: 1.25, read: 0.125, output: 10),
    ]
    /// These cost the same however long the prompt is.
    private static let openAIFlat: Set = ["gpt-5.4-mini", "gpt-5.4-nano", "gpt-5.3-codex", "gpt-5.2", "gpt-5.2-pro", "gpt-5.1"]

    private static func openAIRate(_ model: String, promptTokens: Int) -> Rate? {
        // Providers put their name in front, and a release can have a date behind it.
        let name = model.replacing(#/^openai//#, with: "").replacing(#/-20\d\d-\d\d-\d\d$/#, with: "")
        guard var r = openAI[name] else { return nil }
        // Above this, the whole request costs more.
        if promptTokens > 272_000, !openAIFlat.contains(name) {
            r = Rate(input: r.input * 2, write5m: r.write5m * 2, write1h: r.write1h * 2, read: r.read * 2, output: r.output * 1.5)
        }
        return r
    }

    private static let fastModels = ["claude-fable-5-2", "claude-opus-5"]

    static func rate(model: String, promptTokens: Int) -> Rate? {
        if model.hasPrefix("claude-haiku-5-5") {
            return promptTokens > 100_000
                ? Rate(input: 0.5, write5m: 0.625, write1h: 1, read: 0.05, output: 2.5)
                : Rate(input: 0.1, write5m: 0.125, write1h: 0.2, read: 0.01, output: 0.5)
        }
        if model.contains("gpt-") { return openAIRate(model, promptTokens: promptTokens) }
        return rates.filter { model.hasPrefix($0.0) }.max { $0.0.count < $1.0.count }?.1
    }

    /// The published price of a model for ordinary requests.
    public static func published(_ model: String) -> Price? {
        rate(model: model, promptTokens: 0).map { Price(input: $0.input, write: $0.write5m, read: $0.read, output: $0.output) }
    }

    /// Input excludes cached tokens. Fast mode doubles, US-only inference adds 10%.
    /// `summed` is for many requests added up, where nothing says that any one of them had a long prompt.
    public static func cost(
        model: String, input: Int, write5m: Int, write1h: Int, read: Int, output: Int,
        fast: Bool = false, usOnly: Bool = false, summed: Bool = false
    ) -> Double? {
        guard let r = rate(model: model, promptTokens: summed ? 0 : input + write5m + write1h + read) else {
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
