import SwiftUI

/// The same setup is used from Connections and the first conversation.
struct OCLocalModelSetup: View {
    let models: OCLocalModels
    /// False while the server is disconnected: actions are disabled, but the
    /// sheet and the address typed in it stay.
    var canAct = true
    var use: ((OCModelOption) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var found: [OCModelOption] = []
    @State private var checked = false
    @State private var busy = false
    @State private var saving = false
    @State private var showsAddress = false
    @State private var runtime = OCLocalRuntime.ollama
    @State private var address = OCLocalRuntime.ollama.defaultAddress
    @State private var issue: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("No AI account needed. Use Ollama, LM Studio or oMLX.")
                    if !canAct {
                        Text("Reconnect to check or use a model. What you typed is kept.")
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("local-model.disconnected")
                    }
                }
                if busy {
                    Section { ProgressView("Looking for models…").accessibilityIdentifier("local-model.checking") }
                } else if !found.isEmpty {
                    Section {
                        ForEach(found) { model in
                            if let use {
                                Button {
                                    use(model)
                                    dismiss()
                                } label: { modelLabel(model) }
                                .accessibilityIdentifier("local-model.use." + model.id)
                                .disabled(!canAct)
                            } else {
                                modelLabel(model)
                            }
                        }
                    } header: {
                        Text("Models found")
                    } footer: {
                        Text(use == nil ? "Choose one in a chat’s model picker." : "Choose a model to send your first message.")
                    }
                } else if checked, issue == nil {
                    Section {
                        Text("No models found. Start your model app’s server and load a chat model, then check again.")
                            .accessibilityIdentifier("local-model.empty")
                    }
                }
                if let issue {
                    Section {
                        Text(verbatim: issue).foregroundStyle(.secondary)
                            .accessibilityIdentifier("local-model.issue")
                    }
                }
                Section {
                    Button("Check again", systemImage: "arrow.clockwise") { Task { await check() } }
                        .disabled(busy || !canAct)
                        .accessibilityIdentifier("local-model.refresh")
                    DisclosureGroup("Add address", isExpanded: $showsAddress) {
                        Picker("Model app", selection: $runtime) {
                            ForEach(OCLocalRuntime.allCases) { item in Text(verbatim: item.title).tag(item) }
                        }
                        .onChange(of: runtime) { _, runtime in address = runtime.defaultAddress }
                        TextField("Address", text: $address)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                            #endif
                            .autocorrectionDisabled()
                            .accessibilityIdentifier("local-model.address")
                        Text("Use the address shown in your model app. Your OpenCode server sends chats using this model to that address.")
                            .font(.footnote).foregroundStyle(.secondary)
                        Button("Check and save address") { Task { await checkAddress() } }
                            .disabled(!canAct || address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .accessibilityIdentifier("local-model.check-address")
                    }
                    .disabled(busy)
                    .accessibilityIdentifier("local-model.enter-address")
                }
            }
            .ocForm()
            .navigationTitle("Use a local model")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Close") { dismiss() }.disabled(saving)
                }
            }
            .interactiveDismissDisabled(saving)
            .ocOnEscape(!saving) { dismiss() }
            .task { await check() }
        }
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 500, minHeight: 430, idealHeight: 570)
        #endif
    }

    private func modelLabel(_ model: OCModelOption) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: model.name).foregroundStyle(.primary)
            Text(verbatim: model.providerName ?? "").font(.subheadline).foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    private func check() async {
        guard !busy else { return }
        busy = true
        issue = nil
        defer { busy = false; checked = true }
        do { found = try await models.check() }
        catch is CancellationError {}
        catch {
            found = []
            issue = String(localized: "Couldn’t check for models. Check your connection to OpenCode, then try again.")
        }
    }

    private func checkAddress() async {
        guard !busy else { return }
        guard let endpoint = OCLocalRuntime.address(address) else {
            issue = String(localized: "Enter the full address from your model app, starting with http:// or https://. Don’t include a password or key.")
            return
        }
        let runtime = runtime
        busy = true
        saving = true
        issue = nil
        found = []
        defer { busy = false; saving = false; checked = true }
        do {
            found = try await models.checkAddress(endpoint, runtime: runtime)
            if found.isEmpty {
                issue = String(localized: "OpenCode didn’t find any chat models at that address. Make sure your model app and its server are running, then check the address and try again.")
            }
        } catch { issue = error.localizedDescription }
    }
}
