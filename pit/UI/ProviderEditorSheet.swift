import SwiftUI

/// Editor sheet for one provider: kind / name / API key (Keychain) / base URL /
/// model list with capability toggles, default star, ⚡test, delete.
struct ProviderEditorSheet: View {
    @Environment(SettingsModel.self) private var settings
    @Environment(\.dismiss) private var dismiss

    /// The provider as captured when the sheet opened; edits go through the store.
    let provider: Provider

    @State private var name: String
    @State private var kind: ProviderKind
    @State private var baseURL: String
    @State private var apiKeyInput = ""
    @State private var showKey = false
    @State private var newModelName = ""

    init(provider: Provider) {
        self.provider = provider
        _name = State(initialValue: provider.name)
        _kind = State(initialValue: provider.kind)
        _baseURL = State(initialValue: provider.baseURL ?? "")
    }

    private var models: [ProviderModel] {
        settings.models[provider.id] ?? []
    }

    private var hasStoredKey: Bool {
        KeychainKeys.key(for: provider.id) != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            Text("编辑 Provider")
                .font(Theme.Fonts.sheetTitle)

            VStack(alignment: .leading, spacing: 6) {
                Text("KIND").font(.caption).foregroundStyle(.secondary)
                Picker("Kind", selection: $kind) {
                    ForEach(ProviderKind.allCases, id: \.self) { k in
                        Text(k.displayName).tag(k)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .onChange(of: kind) { _, newValue in
                    var updated = provider
                    updated.kind = newValue
                    try? settings.providerStore.updateProvider(updated)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("NAME").font(.caption).foregroundStyle(.secondary)
                TextField("名称", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: name) { _, newValue in
                        var updated = provider
                        updated.name = newValue
                        try? settings.providerStore.updateProvider(updated)
                    }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("API KEY").font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Group {
                        if showKey {
                            TextField(hasStoredKey ? "已保存（留空不修改）" : "sk-...", text: $apiKeyInput)
                        } else {
                            SecureField(hasStoredKey ? "已保存（留空不修改）" : "sk-...", text: $apiKeyInput)
                        }
                    }
                    .textFieldStyle(.roundedBorder)
                    Button {
                        showKey.toggle()
                    } label: {
                        Image(systemName: showKey ? "eye.slash" : "eye")
                    }
                    .buttonStyle(.borderless)
                    .help(showKey ? "隐藏" : "显示")
                }
                HStack {
                    if hasStoredKey {
                        Label("已存入 Keychain", systemImage: "key.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("保存 Key") { saveKey() }
                        .buttonStyle(.pitPrimary)
                        .disabled(apiKeyInput.isEmpty)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("BASE URL").font(.caption).foregroundStyle(.secondary)
                if kind == .openaiCompat {
                    TextField("https://your-server.com", text: $baseURL)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: baseURL) { _, newValue in
                            var updated = provider
                            updated.baseURL = newValue.isEmpty ? nil : newValue
                            try? settings.providerStore.updateProvider(updated)
                        }
                } else {
                    Text(officialBaseURL(for: kind))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("MODELS").font(.caption).foregroundStyle(.secondary)
                ForEach(models) { model in
                    modelRow(model)
                }
                HStack(spacing: 8) {
                    TextField("Add model，如 gpt-4o-mini", text: $newModelName)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(addModel)
                    Button("添加", action: addModel)
                        .buttonStyle(.pitSecondary)
                        .disabled(newModelName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }

            HStack {
                Spacer()
                Button("完成") { dismiss() }
                    .buttonStyle(.pitPrimary)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(Theme.Spacing.xl)
        .frame(width: 440)
        .background(Theme.Colors.bg)
    }

    // MARK: - Model rows

    private func modelRow(_ model: ProviderModel) -> some View {
        let testKey = "\(provider.id)/\(model.model)"
        return HStack(spacing: 8) {
            Text(model.model)
                .font(.callout)
                .lineLimit(1)
            Spacer()
            capToggle("IMG", isOn: model.capImg) { toggleCap(model, \.capImg) }
            capToggle("VID", isOn: model.capVid) { toggleCap(model, \.capVid) }
            capToggle("AUD", isOn: model.capAud) { toggleCap(model, \.capAud) }
            Button {
                try? settings.providerStore.setDefaultModel(providerID: provider.id, modelID: model.id)
            } label: {
                Image(systemName: model.isDefault ? "star.fill" : "star")
                    .foregroundStyle(model.isDefault ? .yellow : .secondary)
            }
            .buttonStyle(.borderless)
            .help("设为默认")
            TestResultButton(key: testKey) { settings.test(provider: provider, model: model.model) }
            Button(role: .destructive) {
                try? settings.providerStore.deleteModel(id: model.id)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 8)
        .background(Theme.Colors.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
    }

    private func capToggle(_ label: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(label, action: action)
            .font(Theme.Fonts.count.weight(.medium))
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(isOn ? Theme.Colors.accent.opacity(0.35) : Theme.Colors.field,
                        in: RoundedRectangle(cornerRadius: 4))
            .foregroundStyle(isOn ? .primary : .secondary)
            .buttonStyle(.borderless)
    }

    // MARK: - Actions

    private func toggleCap(_ model: ProviderModel, _ keyPath: WritableKeyPath<ProviderModel, Bool>) {
        var updated = model
        updated[keyPath: keyPath].toggle()
        try? settings.providerStore.updateModel(updated)
    }

    private func addModel() {
        let name = newModelName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        try? settings.providerStore.addModel(providerID: provider.id, model: name)
        newModelName = ""
    }

    private func saveKey() {
        let key = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        try? settings.providerStore.updateAPIKey(key, for: provider.id)
        apiKeyInput = ""
    }

    private func officialBaseURL(for kind: ProviderKind) -> String {
        switch kind {
        case .openai, .openaiCompat: return "https://api.openai.com"
        case .anthropic: return "https://api.anthropic.com"
        case .gemini: return "https://generativelanguage.googleapis.com"
        }
    }
}
