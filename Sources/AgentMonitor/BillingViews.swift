import AgentMonitorCore
import SwiftUI

extension Billing {
    var note: String {
        switch self {
        case .subscription: "covered by plan"
        case .api: "billed to API, estimated"
        case .unknown: "at list price"
        }
    }
}

/// What was charged, and what the plan covered, for a period.
struct BillingPanel: View {
    @Environment(AppModel.self) private var model
    @AppStorage("planPrice") private var price = 0.0
    let split: BillingSplit
    @State private var month: Double?

    var body: some View {
        Panel("What you pay", symbol: "creditcard") {
            if let a = model.account { Text(a.plan).font(.callout).foregroundStyle(.secondary) }
        } content: {
            HStack(alignment: .top, spacing: 28) {
                figure("API charges", split.api, "Estimated at list prices", Palette.cost)
                figure(
                    "Covered by plan", split.subscription,
                    split.assumed > 0.005
                        ? "What it would cost by API. \(Format.cost(split.assumed)) is assumed from your current account"
                        : "What it would cost by API", Palette.magenta)
                if split.unknown > 0.005 { figure("Not known", split.unknown, "The agent does not say how it is billed", Palette.other) }
                Spacer(minLength: 0)
                if model.account?.isSubscription == true { plan }
            }
            if model.account?.extraUsage == true {
                Text(
                    "Extra usage is on. Claude Code does not mark which requests went past the plan, so some of the covered amount may have been charged."
                )
                .font(.caption).foregroundStyle(.secondary)
            }
        }
        .task(id: model.revision) {
            guard let start = model.account?.monthStart() else {
                month = nil
                return
            }
            let from = model.account?.assumedFrom
            month = await model.query { try $0.billing(since: start, planSince: from, client: .claudeCode).subscription }
        }
    }

    private func figure(_ title: String, _ value: Double, _ note: String, _ tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            CardLabel(text: title, tint: tint)
            Text(Format.cost(value)).font(.title3.monospacedDigit().weight(.semibold))
            Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: 210, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var plan: some View {
        VStack(alignment: .trailing, spacing: 6) {
            HStack(spacing: 5) {
                Text("Plan price per month")
                TextField(
                    "Plan price per month", value: Binding(get: { price > 0 ? price : nil }, set: { price = max(0, $0 ?? 0) }),
                    format: .number, prompt: Text("USD")
                )
                .labelsHidden().multilineTextAlignment(.trailing).frame(width: 64)
            }
            .font(.callout)
            if let month, let start = model.account?.monthStart() {
                let day = start.formatted(.dateTime.month(.abbreviated).day())
                Text(
                    price > 0
                        ? "Since \(day): \(Format.cost(month)) of usage, \((month / price).formatted(.number.precision(.fractionLength(1)))) times the price"
                        : "Since \(day): \(Format.cost(month)) of usage. Enter your price to compare."
                )
                .font(.caption).foregroundStyle(.secondary)
                Text("Claude Code on this Mac only").font(.caption).foregroundStyle(.tertiary)
            }
        }
    }
}

/// What much of the cost has in common, and what can be done about it.
struct CostDriversPanel: View {
    let drivers: [CostDriver]
    var body: some View {
        Panel("What drives your cost", symbol: "chart.bar.xaxis.ascending") {
            Text("Shares overlap").font(.caption).foregroundStyle(.secondary)
        } content: {
            HStack(alignment: .top, spacing: 24) {
                ForEach(drivers) { d in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(d.share.formatted(.percent.precision(.fractionLength(0)))).font(
                                .title3.monospacedDigit().weight(.semibold))
                            Text(Format.cost(d.cost)).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        Text(d.title).font(.callout.weight(.medium))
                        Text(d.tip).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(d.detail)
                    .accessibilityElement(children: .combine)
                    .accessibilityHint(d.detail)
                }
            }
        }
    }
}
