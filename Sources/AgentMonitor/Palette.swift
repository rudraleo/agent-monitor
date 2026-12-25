import AgentMonitorCore
import SwiftUI

/// Every colour that carries data. The order of `series` is what keeps neighbours apart for
/// colour-blind readers, so do not reorder it. Light and dark steps were checked separately
/// on the app's card backgrounds.
enum Palette {
    private static func pair(_ light: UInt32, _ dark: UInt32) -> Color {
        func ns(_ v: UInt32) -> NSColor {
            NSColor(srgbRed: Double(v >> 16 & 255) / 255, green: Double(v >> 8 & 255) / 255, blue: Double(v & 255) / 255, alpha: 1)
        }
        let (l, d) = (ns(light), ns(dark))
        return Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? d : l })
    }

    static let blue = pair(0x257DE0, 0x338CED)
    static let orange = pair(0xF47230, 0xE76624)
    static let aqua = pair(0x00B894, 0x00A888)
    static let yellow = pair(0xF2A600, 0xD28E05)
    static let magenta = pair(0xEE7FAC, 0xE24D8B)
    static let green = pair(0x008A17, 0x0AAC23)
    static let violet = pair(0x6A4CE2, 0x9887EF)
    static let red = pair(0xEC4647, 0xEB6263)
    static let series = [blue, orange, aqua, yellow, magenta, green, violet, red]
    static let other = pair(0x9A9A9A, 0x8A8A8A)

    // States. Always shown with a word or an icon.
    static let good = pair(0x0AAC23, 0x0AAC23)
    static let warning = pair(0xFBB315, 0xFBB315)
    static let critical = pair(0xDC3C3D, 0xDC3C3D)

    // One colour per measure, the same on every page.
    static let tokens = blue, cost = orange, cpu = aqua, power = yellow, memory = violet, context = blue

    static let gridline = Color.primary.opacity(0.10)

    /// Parts of the context. Related parts share a colour, so none has to be invented.
    static func contextSlot(_ name: String) -> Int {
        switch name {
        case "Tool results": 0
        case "Tool calls": 1
        case "System reminders": 2
        case "Compaction summary": 3
        case "Skills": 4
        case "Your prompts", "Attached files": 5
        case "System prompt", "Built-in tools", "MCP tools", "MCP instructions", "Instructions and memory": 6
        case "Agent replies", "Thinking": 7
        default: 8
        }
    }
    static func color(slot: Int) -> Color { series.indices.contains(slot) ? series[slot] : other }
}
