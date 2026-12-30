import AgentMonitorCore
import SwiftUI

/// Edits one instruction, memory, skill, subagent, command or shortcut file.
struct TextFileSheet: View {
    @Environment(ExtensionsModel.self) private var x
    @Environment(\.dismiss) private var dismiss
    let item: AgentExtension
    @State private var file: OpenText?
    @State private var text = ""
    @State private var error: String?
    @State private var saving = false

    var body: some View {
        let changed = file.map { $0.text != text } ?? false
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.kind == .keybinding ? "Keyboard shortcuts" : item.name).font(.title3.weight(.semibold))
                Text((item.textFile ?? "").replacingOccurrences(of: NSHomeDirectory(), with: "~")).font(.caption).foregroundStyle(
                    .secondary
                ).textSelection(.enabled)
            }
            if file == nil, error == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                TextEditor(text: $text)
                    .font(.system(size: 12, design: .monospaced)).autocorrectionDisabled().disabled(file == nil)
                    .scrollContentBackground(.hidden).padding(8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(.background))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.12)))
                    .accessibilityLabel("Contents of \(item.name)")
            }
            if let error { Text(error).font(.callout).foregroundStyle(Palette.critical).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Text(file?.exists == false ? "This file will be created." : "The current version is backed up before saving.").font(
                    .caption
                ).foregroundStyle(.secondary)
                Spacer()
                Button(changed ? "Discard Changes" : "Close", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { Task { await save() } }.keyboardShortcut("s").disabled(!changed || saving || x.busy != nil)
            }
        }
        .padding(20).frame(width: 720, height: 560)
        .interactiveDismissDisabled(changed)
        .task {
            guard let path = item.textFile else { return }
            let tools = x.tools
            do {
                let f = try await offMainThrowing { try tools.open(path) }
                text = f.text
                file = f
            } catch { self.error = error.localizedDescription }
        }
    }

    private func save() async {
        guard let file else { return }
        saving = true
        defer { saving = false }
        let tools = x.tools
        let text = text
        if await x.change(
            "Saving \(item.name)", done: "\(item.name) was saved. New sessions will use it.", { try tools.save(text, to: file) })
        {
            dismiss()
        } else {
            error = x.notice?.text
        }
    }
}

/// Claude Code settings with a known set of values, each with a way back to the default.
struct PreferencesPanel: View {
    @Environment(ExtensionsModel.self) private var x
    var body: some View {
        Panel("Change settings", symbol: "slider.horizontal.3") {
            Text("Saved in ~/.claude/settings.json").font(.caption).foregroundStyle(.secondary)
        } content: {
            ForEach(x.preferences) { p in
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(p.title).font(.callout)
                        Text(p.detail).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker(p.title, selection: Binding(get: { p.value }, set: { v in Task { await x.set(p, to: v) } })) {
                        Text("Default (\(p.normal))").tag(ClaudePreference.Value?.none)
                        Divider()
                        ForEach(p.choices, id: \.self) { Text(label(p, $0)).tag(ClaudePreference.Value?.some($0)) }
                        if let v = p.value, !p.choices.contains(v) { Text(label(p, v)).tag(ClaudePreference.Value?.some(v)) }
                    }
                    .labelsHidden().fixedSize().disabled(x.busy != nil)
                }
                if p.id != x.preferences.last?.id { Divider() }
            }
            Text("Permission settings are not here on purpose. Change those in Claude Code with /permissions.").font(.caption)
                .foregroundStyle(.tertiary)
        }
    }
    private func label(_ p: ClaudePreference, _ v: ClaudePreference.Value) -> String {
        p.id == "cleanupPeriodDays" ? "\(v.label) days" : v.label
    }
}
