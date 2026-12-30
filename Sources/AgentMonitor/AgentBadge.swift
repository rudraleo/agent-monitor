import AgentMonitorCore
import AppKit
import SwiftUI

/// An agent's own icon, taken from its app on this Mac. One without an app gets a symbol in its color.
struct AgentIcon: View {
    let client: AgentClient
    var size: CGFloat = 16
    var isDimmed = false

    /// Looked up once for each agent, as the lists are drawn often.
    @MainActor private static var found: [AgentClient: NSImage?] = [:]
    @MainActor private static func image(_ c: AgentClient) -> NSImage? {
        if let known = found[c] { return known }
        let image = Presence.app(of: c).map { NSWorkspace.shared.icon(forFile: $0) }
        found[c] = .some(image)
        return image
    }

    var body: some View {
        Group {
            if let image = Self.image(client) {
                // The picture has a clear edge around it, which would make it look smaller than the symbols.
                Image(nsImage: image).resizable().interpolation(.high).scaledToFit().scaleEffect(1.2)
                    .saturation(isDimmed ? 0 : 1).opacity(isDimmed ? 0.6 : 1)
            } else {
                Image(systemName: client.symbol).foregroundStyle(isDimmed ? .secondary : client.tint)
            }
        }
        .frame(width: size, height: size).accessibilityHidden(true)
    }
}

/// Which agent a session runs and in which version, and whether that is an old one.
struct AgentVersionLabel: View {
    @Environment(AppModel.self) private var model
    let session: SessionRow

    private var newer: String? { model.newerVersion(than: session) }
    private var isOpen: Bool { session.status != .ended }

    var body: some View {
        HStack(spacing: 5) {
            Text("\(session.client.name) \(session.version)").lineLimit(1)
            if let newer {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.up.circle.fill")
                    Text("\(newer) available").lineLimit(1)
                }
                .foregroundStyle(isOpen ? AnyShapeStyle(Palette.warning) : AnyShapeStyle(.tertiary))
            }
        }
        .help(explanation)
    }

    private var explanation: String {
        if session.version.isEmpty { return "No version is recorded in this session." }
        guard let newer else { return "The newest version of \(session.client.name) that this Mac knows of." }
        return isOpen
            ? "This session still runs \(session.version). Close and resume it to use \(newer)."
            : "This session last ran \(session.version). Resuming it uses the version that is installed."
    }
}
