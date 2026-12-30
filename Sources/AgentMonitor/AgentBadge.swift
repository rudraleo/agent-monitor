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
        if let installed = model.installedVersions[session.client], AgentVersions.isNewer(newer, than: installed) {
            return "This Mac has \(installed) installed. Update \(session.client.name) to use \(newer)."
        }
        return isOpen
            ? "This session still runs \(session.version). Close and resume it to use \(newer)."
            : "This session last ran \(session.version). Resuming it uses the version that is installed."
    }
}

/// The versions of the agents on this Mac, and whether npm is asked for newer ones.
struct AgentVersionsSection: View {
    @Environment(AppModel.self) private var model
    @State private var looking = false
    @State private var error: String?

    var body: some View {
        if !model.publishedAgents.isEmpty {
            Section("Agent versions") {
                ForEach(model.publishedAgents) { row($0) }
                Toggle(
                    isOn: Binding(
                        get: { model.looksForAgentVersions },
                        set: {
                            model.looksForAgentVersions = $0
                            if $0 { look() }
                        })
                ) {
                    Text("Check once a day")
                    Text(
                        "Asks npm, where these agents are published, for their newest versions. npm sees your IP address and which of these agents are asked about; nothing about you or your sessions is sent."
                    )
                }
                LabeledContent {
                    if looking { ProgressView().controlSize(.small) }
                    Button("Check Now", action: look).disabled(looking)
                } label: {
                    Text("Newest versions")
                    if let error { Text(error).foregroundStyle(Palette.critical) }
                }
            }
        }
    }

    private func row(_ c: AgentClient) -> some View {
        LabeledContent {
            VStack(alignment: .trailing, spacing: 2) {
                Text(model.installedVersions[c].map { "\($0) installed" } ?? "Installed version not found")
                if let newest = model.onlineVersions[c] {
                    let isOld = model.installedVersions[c].map { AgentVersions.isNewer(newest, than: $0) } ?? false
                    Text(isOld ? "\(newest) available" : "\(newest) is the newest").font(.caption)
                        .foregroundStyle(isOld ? AnyShapeStyle(Palette.warning) : AnyShapeStyle(.secondary))
                }
            }
        } label: {
            Label {
                Text(c.name)
            } icon: {
                AgentIcon(client: c)
            }
        }
    }

    private func look() {
        guard !looking else { return }
        looking = true
        error = nil
        Task {
            do { try await model.lookForAgentVersions() } catch { self.error = error.localizedDescription }
            looking = false
        }
    }
}
