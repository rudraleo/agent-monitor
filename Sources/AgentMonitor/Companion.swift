import AgentMonitorCore
import SwiftUI

/// Short system sounds for what agents do.
enum Sounds {
    enum Cue: String {
        case started = "Pop"
        case finished = "Glass"
        case failed = "Basso"
        case needsYou = "Ping"
    }
    @MainActor static func play(_ c: Cue) {
        guard !AppModel.isTestRun, UserDefaults.standard.bool(forKey: "sounds") else { return }
        NSSound(named: c.rawValue)?.play()
    }
}

/// Where the pointer is, so only the eyes redraw when it moves.
@MainActor @Observable final class Gaze {
    var point = CGPoint.zero
}

enum Mood: Equatable {
    case asleep, watching, busy, wantsYou, worried, proud

    @MainActor static func of(_ m: AppModel) -> Mood {
        if m.live.contains(where: { $0.status == .needsYou }) { return .wantsYou }
        if m.unseenAlerts > 0 { return .worried }
        if let d = m.lastFinished, Date.now.timeIntervalSince(d) < 20 { return .proud }
        let working = m.live.filter { $0.status == .working }.count
        return working > 2 ? .busy : working > 0 ? .watching : .asleep
    }

    @MainActor func line(_ m: AppModel) -> String {
        let working = m.live.filter { $0.status == .working }.count
        switch self {
        case .asleep: return "All quiet. I'm napping."
        case .watching: return working == 1 ? "One agent is working. I'm watching it." : "\(working) agents are working. I'm watching them."
        case .busy: return "\(working) agents at once! I can barely keep up."
        case .wantsYou: return "\(m.live.first { $0.status == .needsYou }?.title ?? "An agent") needs you."
        case .worried:
            return m.unseenAlerts == 1 ? "There's an alert you haven't seen." : "There are \(m.unseenAlerts) alerts you haven't seen."
        case .proud: return "An agent just finished. Nice work!"
        }
    }
}

/// Leo sits in a corner and reacts to the agents. Off or on in Settings.
struct Companion: View {
    @Environment(AppModel.self) private var model
    @Environment(Navigation.self) private var nav
    @Environment(\.accessibilityReduceMotion) private var still
    @AppStorage("companionLeft") private var isLeft = false
    let gaze: Gaze
    @State private var bubble: String?
    @State private var question = ""
    @State private var mood = Mood.asleep
    @State private var line = ""

    var body: some View {
        @Bindable var nav = nav
        HStack(alignment: .bottom, spacing: 6) {
            if isLeft { lion }
            if let bubble, !nav.companionOpen {
                Text(bubble).font(.callout).padding(.horizontal, 10).padding(.vertical, 7).frame(maxWidth: 240)
                    .fixedSize(horizontal: false, vertical: true)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .windowBackgroundColor)).stroke(.quaternary))
                    .allowsHitTesting(false)
                    .padding(.bottom, 26).transition(.opacity)
            }
            if !isLeft { lion }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: isLeft ? .bottomLeading : .bottomTrailing)
        .task {
            while !Task.isCancelled {
                let now = Mood.of(model)
                let text = now.line(model)
                if text != line { line = text }
                if now != mood {
                    mood = now
                    await say(text)
                }
                try? await Task.sleep(for: .seconds(2), tolerance: .milliseconds(500))
            }
        }
    }

    private func say(_ s: String) async {
        withAnimation(still ? nil : .easeOut(duration: 0.2)) { bubble = s }
        try? await Task.sleep(for: .seconds(4))
        withAnimation(still ? nil : .easeOut(duration: 0.2)) { bubble = nil }
    }

    private var lion: some View {
        @Bindable var nav = nav
        return Button {
            nav.companionOpen.toggle()
        } label: {
            LionView(mood: mood, gaze: gaze, still: still).frame(width: 64, height: 60)
        }
        .buttonStyle(.plain).accessibilityLabel("Leo. \(line)").help("Leo (⌘B)")
        .popover(isPresented: $nav.companionOpen, arrowEdge: .top) { panel }
        .contextMenu {
            Button(isLeft ? "Move to the Right" : "Move to the Left") { isLeft.toggle() }
            Button("Hide Leo") { UserDefaults.standard.set(false, forKey: "companion") }
        }
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(mood.line(model)).font(.headline).fixedSize(horizontal: false, vertical: true)
            ForEach(model.live.prefix(4)) { s in
                Button {
                    nav.companionOpen = false
                    nav.open(session: s.id)
                } label: {
                    SessionLine(session: s).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            HStack {
                TextField("Ask Leo", text: $question, prompt: Text("What needs my attention?")).textFieldStyle(.roundedBorder).onSubmit(ask)
                Button("Ask", action: ask)
            }
            HStack {
                Button("Alerts") {
                    nav.companionOpen = false
                    nav.page = .alerts
                }
                Button("Start an Agent…") {
                    nav.companionOpen = false
                    nav.launchShown = true
                }
            }
            .controlSize(.small)
            Text("⌘K goes anywhere. ⌘N starts an agent. ⌘J asks a question.").font(.caption).foregroundStyle(.secondary)
        }
        .padding(16).frame(width: 340)
    }
    private func ask() {
        let q = question.trimmingCharacters(in: .whitespaces)
        nav.companionOpen = false
        question = ""
        nav.ask(q.isEmpty ? "What needs my attention?" : q)
    }
}

/// A lion's face, drawn after the 🦁 emoji: a shaggy mane that darkens to a beard, and white cheeks.
struct LionView: View {
    let mood: Mood
    let gaze: Gaze
    var still = false
    @State private var blink = false

    private static let gold = Color(red: 1, green: 0.62, blue: 0.05), amber = Color(red: 0.93, green: 0.45, blue: 0.05),
        rust = Color(red: 0.50, green: 0.17, blue: 0.07)
    private static let fur = Color(red: 1, green: 0.80, blue: 0.20), cream = Color(red: 1, green: 0.97, blue: 0.91),
        dark = Color(red: 0.17, green: 0.10, blue: 0.08)

    // The right half of each outline, valley and tip in turn; the left half mirrors it.
    private static let mane: [(Double, Double)] = [
        (32, 5), (42, 2), (43, 5), (53, 8), (52, 11), (60, 19), (57, 21), (63, 31), (58.5, 32), (62, 43), (56.5, 43), (57, 53), (50.5, 50),
        (48, 58.5), (42, 54), (38, 60), (35, 56), (32, 60),
    ]
    private static let fringe: [(Double, Double)] = [
        (32, 5), (47, 6), (50, 12), (58, 31), (50.5, 26), (49, 33), (45.5, 21), (42, 25), (39, 16.5), (35.5, 20), (32, 14),
    ]

    var body: some View {
        GeometryReader { g in
            let u = g.size.width / 64
            ZStack {
                Locks(half: Self.mane).fill(
                    LinearGradient(
                        colors: [Self.gold, Self.amber, Self.rust], startPoint: UnitPoint(x: 0.5, y: 0.1),
                        endPoint: UnitPoint(x: 0.5, y: 0.85)))
                ForEach([14.0, 50], id: \.self) { x in
                    Circle().fill(Self.fur).frame(width: 13 * u).position(x: x * u, y: 11 * u)
                    Circle().fill(Self.rust).frame(width: 8 * u).position(x: x * u, y: 11.8 * u)
                }
                ZStack {
                    Self.fur
                    // White from the cheeks down, with the gold of the nose running through it.
                    ForEach([21.0, 43], id: \.self) { x in
                        Ellipse().fill(Self.cream).frame(width: 21 * u, height: 25 * u).position(x: x * u, y: 45 * u)
                    }
                    Ellipse().fill(Self.cream).frame(width: 24 * u, height: 14 * u).position(x: 32 * u, y: 46 * u)
                }
                .mask { Ellipse().frame(width: 38 * u, height: 38 * u).position(x: 32 * u, y: 31 * u) }
                Locks(half: Self.fringe).fill(
                    LinearGradient(colors: [Self.gold, Self.amber], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.6)))
                Eyes(mood: mood, gaze: gaze, closed: blink || mood == .asleep, unit: u)
                Path { p in
                    p.move(to: CGPoint(x: 27.5 * u, y: 37 * u))
                    p.addQuadCurve(to: CGPoint(x: 36.5 * u, y: 37 * u), control: CGPoint(x: 32 * u, y: 35.2 * u))
                    p.addQuadCurve(to: CGPoint(x: 32 * u, y: 41.8 * u), control: CGPoint(x: 36 * u, y: 40.5 * u))
                    p.addQuadCurve(to: CGPoint(x: 27.5 * u, y: 37 * u), control: CGPoint(x: 28 * u, y: 40.5 * u))
                }.fill(Self.dark)
                ForEach([23.0, 25.5, 38.5, 41], id: \.self) { x in
                    Circle().fill(Self.dark.opacity(0.55)).frame(width: 1.1 * u).position(x: x * u, y: (x == 23 || x == 41 ? 40.5 : 42) * u)
                }
                mouth(u).stroke(Self.dark, style: StrokeStyle(lineWidth: 1.4 * u, lineCap: .round, lineJoin: .round))
                if mood == .wantsYou {
                    Image(systemName: "exclamationmark.circle.fill").font(.system(size: 17 * u)).foregroundStyle(.white, Palette.critical)
                        .position(x: 55 * u, y: 9 * u)
                }
                if mood == .asleep {
                    Text("z").font(.system(size: 13 * u, weight: .bold, design: .rounded)).foregroundStyle(.secondary).position(
                        x: 60 * u, y: 5 * u)
                }
            }
        }
        .offset(y: mood == .proud && !still ? -3 : 0).animation(still ? nil : .spring(duration: 0.4, bounce: 0.5), value: mood)
        .task(id: still) {
            guard !still else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(.random(in: 3...7)))
                blink = true
                try? await Task.sleep(for: .milliseconds(130))
                blink = false
            }
        }
    }

    /// Pointed locks of hair: each bulges out on its way to the tip and turns back sharply.
    private struct Locks: Shape {
        let half: [(Double, Double)]
        func path(in r: CGRect) -> Path {
            let u = r.width / 64
            func at(_ i: Int, _ mirrored: Bool) -> CGPoint { CGPoint(x: (mirrored ? 64 - half[i].0 : half[i].0) * u, y: half[i].1 * u) }
            func bend(_ a: CGPoint, _ b: CGPoint) -> CGPoint {
                let m = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
                let dx = m.x - 32 * u
                let dy = m.y - 31 * u
                let d = max(1, hypot(dx, dy))
                return CGPoint(x: m.x + dx / d * 1.6 * u, y: m.y + dy / d * 1.6 * u)
            }
            return Path { p in
                p.move(to: at(0, false))
                for i in 1..<half.count { p.addQuadCurve(to: at(i, false), control: bend(at(i - 1, false), at(i, false))) }
                for i in (0..<half.count - 1).reversed() { p.addQuadCurve(to: at(i, true), control: bend(at(i + 1, true), at(i, true))) }
                p.closeSubpath()
            }
        }
    }

    private func mouth(_ u: Double) -> Path {
        Path { p in
            let side = (mood == .worried ? 48.5 : mood == .proud ? 44.5 : 45.8) * u
            let low = (mood == .worried ? 44.5 : mood == .proud ? 50 : 47.5) * u
            p.move(to: CGPoint(x: 32 * u, y: 41.5 * u))
            p.addLine(to: CGPoint(x: 32 * u, y: 45.5 * u))
            p.move(to: CGPoint(x: 26.5 * u, y: side))
            p.addQuadCurve(to: CGPoint(x: 32 * u, y: 45.5 * u), control: CGPoint(x: 29.5 * u, y: low))
            p.addQuadCurve(to: CGPoint(x: 37.5 * u, y: side), control: CGPoint(x: 34.5 * u, y: low))
        }
    }

    private struct Eyes: View {
        let mood: Mood
        let gaze: Gaze
        let closed: Bool
        let unit: Double
        var body: some View {
            GeometryReader { g in
                let frame = g.frame(in: .global)
                let dx = gaze.point.x - frame.midX
                let dy = gaze.point.y - frame.midY
                let d = max(1, hypot(dx, dy))
                let reach = min(d / 60, 1) * 1.6 * unit
                ForEach([24.0, 40], id: \.self) { x in
                    if closed {
                        Path { p in
                            p.move(to: CGPoint(x: (x - 4) * unit, y: 30.5 * unit))
                            p.addQuadCurve(to: CGPoint(x: (x + 4) * unit, y: 30.5 * unit), control: CGPoint(x: x * unit, y: 34 * unit))
                        }
                        .stroke(LionView.dark, style: StrokeStyle(lineWidth: 2 * unit, lineCap: .round))
                    } else {
                        let big = mood == .wantsYou || mood == .busy ? 1.2 : 1
                        let at = CGPoint(x: x * unit + dx / d * reach, y: 30.5 * unit + dy / d * reach)
                        Ellipse().fill(LionView.dark).frame(width: 5.6 * big * unit, height: 7.4 * big * unit).position(at)
                        Circle().fill(.white).frame(width: 1.9 * big * unit).position(x: at.x + 0.9 * unit, y: at.y - 1.8 * unit)
                    }
                }
            }
        }
    }
}
