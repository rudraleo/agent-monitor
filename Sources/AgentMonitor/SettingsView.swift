import AgentMonitorCore
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") { GeneralPage() }
            Tab("Prices", systemImage: "dollarsign.circle") { PricesPage() }
            Tab("Connect", systemImage: "point.3.connected.trianglepath.dotted") { ConnectPage() }
            Tab("Computers", systemImage: "desktopcomputer") { MachinesPage() }
            Tab("Self-Check", systemImage: "stethoscope") { SelfCheckPage() }
        }
        .frame(width: 560)
    }
}

struct GeneralPage: View {
    @Environment(AppModel.self) private var model
    @State private var bytes: Int64 = 0
    @State private var confirming = false
    @State private var changing = false
    @State private var error: String?

    var body: some View {
        @Bindable var model = model
        Form {
            GeneralSection()
            FunSection()
            Section("Saved conversations") {
                Toggle(isOn: $model.keepsConversations) {
                    Text("Keep full conversations")
                    Text(
                        "Saves long prompts, replies and tool results in full, so you can still read them after an agent deletes its own files. Search covers them too. They can include anything an agent read, such as passwords in a file. They stay on this Mac."
                    )
                }
                Toggle(
                    isOn: Binding(
                        get: { model.encryptsConversations },
                        set: { on in
                            changing = true
                            Task {
                                error = await model.setEncryptsConversations(on)
                                changing = false
                            }
                        })
                ) {
                    Text("Encrypt the full copies")
                    Text(
                        "The key stays in this Mac's Keychain, so a copy or backup of the file can't be read without it. Searching full text gets slower, and agentmon and agents only see shortened text. Previews of up to 1,500 characters and the agents' own files are not encrypted."
                    )
                }
                .disabled(changing || model.conversationsAreLocked)
                if model.conversationsAreLocked {
                    Text(
                        "The full copies are locked: their key could not be read from the Keychain. Open the app again to retry, or delete the copies to start over."
                    ).foregroundStyle(Palette.warning)
                }
                LabeledContent("Space used") {
                    HStack {
                        if model.isSavingConversations || changing { ProgressView().controlSize(.small) }
                        Text(bytes, format: .byteCount(style: .file)).monospacedDigit()
                        Button("Delete Saved Copies…") { confirming = true }
                    }
                }
                if let error { Text(error).foregroundStyle(Palette.critical) }
            }
            HistorySection()
            UpdateSection()
            AgentVersionsSection()
        }
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
        .task {
            while !Task.isCancelled {
                bytes = model.store?.archive.bytes ?? 0
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .confirmationDialog("Delete the saved copies of every conversation?", isPresented: $confirming) {
            Button("Delete Saved Copies", role: .destructive) {
                Task {
                    error = await model.deleteConversations()
                    bytes = model.store?.archive.bytes ?? 0
                }
            }
        } message: {
            Text(
                "This also turns off keeping full conversations. Conversations whose original files are gone will only have shortened text. The agents' own files are not touched."
            )
        }
    }
}

private struct GeneralSection: View {
    @AppStorage(Appearance.key) private var appearance = Appearance.system
    @State private var status = SMAppService.mainApp.status
    @State private var error: String?
    var body: some View {
        Section("General") {
            Picker("Appearance", selection: $appearance) { ForEach(Appearance.allCases) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.segmented)
                .onChange(of: appearance) { appearance.apply() }
            Toggle(isOn: Binding(get: { status == .enabled || status == .requiresApproval }, set: set)) {
                Text("Open at login")
                Text("Alerts only work while Agent Monitor is running.")
            }
            if status == .requiresApproval {
                LabeledContent("macOS is waiting for your approval.") {
                    Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
                }
            }
            if let error { Text(error).foregroundStyle(Palette.critical) }
            ShortcutRow()
        }
        .task {
            // It can also be changed in System Settings.
            while !Task.isCancelled {
                status = SMAppService.mainApp.status
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
    private func set(_ on: Bool) {
        error = nil
        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } } catch {
            self.error = "This could not be changed: \(error.localizedDescription)"
        }
        status = SMAppService.mainApp.status
    }
}

/// A copy built on this Mac updates by building its source folder again. A downloaded one is replaced by hand.
private struct UpdateSection: View {
    @Environment(AppModel.self) private var model
    @State private var looking = false
    @State private var answer: (text: String, isProblem: Bool)?
    private let source = SourceBuild(Bundle.main.infoDictionary)
    @State private var changed: Bool?
    @State private var building = false
    @State private var error: String?
    var body: some View {
        Section("Updates") {
            LabeledContent("Version") {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(BuildInfo.current.version)
                    ForEach(BuildInfo.current.details, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
                }
                .textSelection(.enabled)
            }
            LabeledContent {
                if looking { ProgressView().controlSize(.small) }
                Button("Check for Updates", action: look).disabled(looking)
            } label: {
                Text("New versions")
                if let answer {
                    Text(answer.text).foregroundStyle(answer.isProblem ? AnyShapeStyle(Palette.critical) : AnyShapeStyle(.secondary))
                }
            }
            Toggle(isOn: Binding(get: { model.looksForUpdates }, set: { model.looksForUpdates = $0 })) {
                Text("Check once a day")
                Text(
                    "Asks GitHub for the newest version. GitHub sees your IP address, as with any website; nothing about you or your agents is sent."
                )
            }
            if let source {
                LabeledContent {
                    if building { ProgressView().controlSize(.small) }
                    Button(building ? "Building…" : "Update and Reopen", action: { update(source) }).disabled(changed != true || building)
                } label: {
                    Text(
                        changed == nil
                            ? "Checking the source" : changed! ? "The source is newer than this app" : "Up to date with its source")
                    Text((source.folder as NSString).abbreviatingWithTildeInPath)
                }
                if let error { Text(error).foregroundStyle(Palette.critical).textSelection(.enabled) }
            } else {
                Text("This copy can't update itself. To update, download the new version and replace the app in Applications.")
                    .foregroundStyle(.secondary)
            }
        }
        .task {
            guard let source else { return }
            while !Task.isCancelled {
                changed = await offMain { source.hasChanged }
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }
    private func look() {
        looking = true
        Task {
            do {
                let r = try await model.lookForUpdate()
                answer = (r.isNewer(than: AppModel.version) ? "\(r.version) is out" : "You have the newest version", false)
            } catch { answer = (error.localizedDescription, true) }
            looking = false
        }
    }
    private func update(_ source: SourceBuild) {
        building = true
        error = nil
        Task {
            do {
                let new = try await offMainThrowing { try source.rebuild() }
                try SourceBuild.reopen(new, at: Bundle.main.bundleURL, after: ProcessInfo.processInfo.processIdentifier)
                NSApp.terminate(nil)
            } catch {
                self.error = "The build failed, so this version is still in place.\n\(error.localizedDescription)"
                building = false
            }
        }
    }
}
