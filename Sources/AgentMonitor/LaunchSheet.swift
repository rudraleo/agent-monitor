import AgentMonitorCore
import SwiftUI

/// Picks an agent and a folder, then hands over to the terminal.
struct LaunchSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var client = AgentClient.claudeCode
    @State private var folder = ""
    @State private var prompt = ""
    @State private var error: String?

    private var recent: [String] {
        var seen = Set<String>()
        return Array(model.sessions.map(\.cwd).filter { !$0.isEmpty && seen.insert($0).inserted && FileManager.default.fileExists(atPath: $0) }.prefix(12))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Start an agent").font(.title3.weight(.semibold))
            Form {
                Picker("Agent", selection: $client) { ForEach(AgentLaunch.clients) { Text($0.name).tag($0) } }
                LabeledContent("Folder") {
                    HStack {
                        Menu(folder.isEmpty ? "Choose a folder" : (folder as NSString).abbreviatingWithTildeInPath) {
                            ForEach(recent, id: \.self) { f in Button((f as NSString).abbreviatingWithTildeInPath) { folder = f } }
                            Divider()
                            Button("Other…", action: choose)
                        }
                    }
                }
                TextField("First message", text: $prompt, prompt: Text("Optional"), axis: .vertical).lineLimit(3...8)
            }
            Text("It opens in your terminal and asks for permission there, as it normally does.").font(.callout).foregroundStyle(.secondary)
            if let error { Text(error).font(.callout).foregroundStyle(Palette.critical).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Start") {
                    error = Launcher.open(AgentLaunch(client: client, folder: folder, prompt: prompt))
                    if error == nil { dismiss() }
                }
                .keyboardShortcut(.defaultAction).disabled(folder.isEmpty)
            }
        }
        .padding(24).frame(width: 520)
        .onAppear { if folder.isEmpty { folder = recent.first ?? "" } }
    }

    private func choose() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.prompt = "Choose"
        if p.runModal() == .OK, let u = p.url { folder = u.path }
    }
}

@MainActor enum Launcher {
    /// Returns what went wrong, if anything.
    static func open(_ l: AgentLaunch) -> String? {
        do {
            let dir = Store.defaultURL.deletingLastPathComponent().appendingPathComponent("launch")
            let script = try l.script(tools: AgentTools(), in: dir)
            guard NSWorkspace.shared.open(script) else {
                try? FileManager.default.removeItem(at: script)
                return "macOS could not open your terminal."
            }
            return nil
        } catch { return error.localizedDescription }
    }
}

/// Carries on with a session that has ended.
struct ResumeButton: View {
    let session: SessionRow
    @State private var error: String?
    var body: some View {
        if AgentLaunch.clients.contains(session.client), session.status == .ended, !session.cwd.isEmpty {
            Button("Resume in Terminal", systemImage: "play") {
                error = Launcher.open(AgentLaunch(client: session.client, folder: session.cwd, resume: session.nativeID))
            }
            .controlSize(.small)
            .alert("This session could not be resumed", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {} message: { Text(error ?? "") }
        }
    }
}
