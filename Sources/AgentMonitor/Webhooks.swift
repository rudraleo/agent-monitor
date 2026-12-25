import AgentMonitorCore
import SwiftUI

/// The places alerts are sent to, and how the last message to each one went.
@MainActor @Observable final class Webhooks {
    struct Outcome { let at: Date, problem: String? }

    private(set) var all: [Webhook] = []
    private(set) var outcomes: [UUID: Outcome] = [:]
    @ObservationIgnored private let secrets = WebhookSecrets()
    /// A test run keeps addresses here, away from the real Keychain.
    @ObservationIgnored private var testAddresses: [UUID: URL] = [:]

    init() {
        guard !AppModel.isTestRun, let s = UserDefaults.standard.string(forKey: "webhooks") else { return }
        all = (try? JSONDecoder().decode([Webhook].self, from: Data(s.utf8))) ?? []
    }

    private func store() {
        guard !AppModel.isTestRun, let d = try? JSONEncoder().encode(all) else { return }
        UserDefaults.standard.set(String(decoding: d, as: UTF8.self), forKey: "webhooks")
    }

    /// `address` is nil when the saved one stays.
    func save(_ w: Webhook, address: URL?) async throws {
        if let address {
            if AppModel.isTestRun { testAddresses[w.id] = address }
            else { try await offMainThrowing { [secrets] in try secrets.save(address, for: w.id) } }
            outcomes[w.id] = nil
        }
        if let i = all.firstIndex(where: { $0.id == w.id }) { all[i] = w } else { all.append(w) }
        store()
    }

    func setOn(_ w: Webhook, _ on: Bool) {
        guard let i = all.firstIndex(where: { $0.id == w.id }) else { return }
        all[i].isOn = on
        store()
    }

    /// Returns what went wrong, if anything.
    func remove(_ w: Webhook) async -> String? {
        if !AppModel.isTestRun {
            do { try await offMainThrowing { [secrets] in try secrets.delete(w.id) } } catch { return error.localizedDescription }
        }
        testAddresses[w.id] = nil
        all.removeAll { $0.id == w.id }
        outcomes[w.id] = nil
        store()
        return nil
    }

    func address(_ w: Webhook) async throws -> URL {
        if AppModel.isTestRun, let u = testAddresses[w.id] { return u }
        return try await offMainThrowing { [secrets] in try secrets.read(w.id) }
    }

    /// Sends in the background, so a slow service never holds up the app.
    func send(_ fired: [FiredAlert]) {
        for w in all where w.isOn {
            let messages = fired.filter { w.kinds.contains($0.kind) }.map { WebhookMessage($0, includesNames: w.includesNames) }
            guard !messages.isEmpty else { continue }
            Task {
                for m in messages {
                    // It may have been turned off or removed while an earlier message was retried.
                    guard all.first(where: { $0.id == w.id })?.isOn == true else { return }
                    var problem: String?
                    do { try await WebhookSender().send(m, to: address(w), as: w.service) } catch { problem = error.localizedDescription }
                    guard all.contains(where: { $0.id == w.id }) else { return }
                    outcomes[w.id] = Outcome(at: .now, problem: problem)
                }
            }
        }
    }

    func sendTest(_ w: Webhook, address typed: URL?) async -> String? {
        do {
            let to = if let typed { typed } else { try await address(w) }
            // Someone is watching, so a failure is shown at once instead of retried.
            try await WebhookSender(waits: []).send(WebhookMessage(), to: to, as: w.service)
            if typed == nil { outcomes[w.id] = Outcome(at: .now, problem: nil) }
            return nil
        } catch { return error.localizedDescription }
    }
}

struct WebhooksPanel: View {
    @Environment(AppModel.self) private var model
    @State private var editing: Webhook?
    @State private var removing: Webhook?
    @State private var problem: String?

    var body: some View {
        let hooks = model.webhooks
        Panel("Also send alerts to", symbol: "paperplane") {
            Button("Add Webhook…") { editing = Webhook() }.controlSize(.small)
        } content: {
            if hooks.all.isEmpty {
                Text("Get alerts in Slack, Discord, Microsoft Teams, ntfy or your own service when you are away from this Mac.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            ForEach(hooks.all) { w in
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(w.name.isEmpty ? w.service.name : w.name)
                        Text(AlertKind.allCases.filter(w.kinds.contains).map(\.label).joined(separator: ", ")).font(.caption).foregroundStyle(.secondary)
                        if let o = hooks.outcomes[w.id] {
                            if let p = o.problem {
                                Label("Not sent. \(p)", systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(Palette.critical)
                            } else {
                                Text("Last sent \(o.at, format: .relative(presentation: .named))").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Spacer()
                    Button("Edit") { editing = w }.controlSize(.small)
                    Button("Remove", systemImage: "trash") { removing = w }.labelStyle(.iconOnly).buttonStyle(.borderless).help("Remove")
                    Toggle("Send to \(w.name.isEmpty ? w.service.name : w.name)", isOn: Binding(get: { w.isOn }, set: { hooks.setOn(w, $0) }))
                        .toggleStyle(.switch).labelsHidden().controlSize(.small)
                }
                if w.id != hooks.all.last?.id { Divider() }
            }
        }
        .sheet(item: $editing) { w in WebhookSheet(original: w, isNew: !hooks.all.contains { $0.id == w.id }) }
        .confirmationDialog(
            "Stop sending alerts to \(removing.map { $0.name.isEmpty ? $0.service.name : $0.name } ?? "")?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing
        ) { w in
            Button("Remove", role: .destructive) { Task { problem = await hooks.remove(w) } }
        } message: { _ in Text("Its address is deleted from this Mac. The webhook still exists at the service until you delete it there.") }
        .alert("The webhook could not be removed", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {} message: { Text(problem ?? "") }
    }
}

struct WebhookSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let original: Webhook
    let isNew: Bool
    @State private var hook: Webhook
    @State private var address: String
    @State private var isBusy = false
    @State private var result: (text: String, isProblem: Bool)?

    init(original: Webhook, isNew: Bool, address: String = "") {
        self.original = original
        self.isNew = isNew
        _hook = State(initialValue: original)
        _address = State(initialValue: address)
    }

    /// One message as it would be sent, made from invented figures.
    private var example: WebhookMessage {
        let k = AlertKind.allCases.first(where: hook.kinds.contains) ?? .needsYou
        return WebhookMessage(AlertEngine.example(k, settings: model.alertSettings), includesNames: hook.includesNames)
    }
    private var canSend: Bool { !isBusy && !(isNew && address.isEmpty) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(isNew ? "Add a webhook" : "Edit webhook").font(.title3.weight(.semibold))
            Form {
                TextField("Address", text: $address, prompt: Text(isNew ? "https://" : "Saved. Paste a new one to replace it"))
                    .onChange(of: address) {
                        result = nil
                        if let u = try? Webhook.address(address), let s = Webhook.Service.of(u) { hook.service = s }
                    }
                Picker("Format", selection: $hook.service) { ForEach(Webhook.Service.allCases) { Text($0.name).tag($0) } }
                TextField("Name", text: $hook.name, prompt: Text(hook.service.name))
                LabeledContent("Send") {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(AlertKind.allCases) { k in
                            HStack(spacing: 6) {
                                Toggle(k.label, isOn: Binding(
                                    get: { hook.kinds.contains(k) }, set: { if $0 { hook.kinds.insert(k) } else { hook.kinds.remove(k) } }))
                                if hook.kinds.contains(k), !model.alertSettings.enabled.contains(k) {
                                    Text("This alert is off").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                Toggle("Include session names", isOn: $hook.includesNames)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Example").font(.caption).foregroundStyle(.secondary)
                Text(example.title).fontWeight(.semibold)
                Text(example.body).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading).card(padding: 12, radius: 8)
            Text(note).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let result {
                Text(result.text).font(.callout).foregroundStyle(result.isProblem ? AnyShapeStyle(Palette.critical) : AnyShapeStyle(.primary))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Send Test") { run { a in
                    if let p = await model.webhooks.sendTest(hook, address: a) { return (p, true) }
                    return ("Sent. Check that it arrived.", false)
                } }.disabled(!canSend)
                if isBusy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { run { a in
                    do { try await model.webhooks.save(hook, address: a) } catch { return (error.localizedDescription, true) }
                    dismiss()
                    return nil
                } }.keyboardShortcut(.defaultAction).disabled(!canSend || hook.kinds.isEmpty)
            }
        }
        .padding(24).frame(width: 540)
    }

    private var note: String {
        let base = "Prompts, replies and commands are never sent. " + (hook.includesNames
            ? "A session's name is often the first words you typed in it."
            : "Session names are left out.")
        return hook.service == .ntfy ? base + " Anyone who knows a topic's name on ntfy.sh can read it, so pick one that's hard to guess." : base
    }

    private func run(_ work: @escaping (URL?) async -> (String, Bool)?) {
        result = nil
        let url: URL?
        do { url = address.isEmpty ? nil : try Webhook.address(address) } catch { result = (error.localizedDescription, true); return }
        isBusy = true
        Task {
            result = await work(url).map { (text: $0.0, isProblem: $0.1) }
            isBusy = false
        }
    }
}
