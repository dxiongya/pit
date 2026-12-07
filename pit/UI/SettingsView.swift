import SwiftUI

/// Observable state for the Settings view: providers + models + feature routes.
@MainActor
@Observable
final class SettingsModel {
    private(set) var providers: [Provider] = []
    private(set) var models: [String: [ProviderModel]] = [:]  // providerID -> models
    private(set) var routes: [Feature: FeatureRoute] = [:]
    /// Transient ⚡test feedback keyed by "providerID/model" or providerID.
    var testResults: [String: TestResult] = [:]
    /// Whether the Settings sheet is presented.
    var showingSettings = false

    enum TestResult {
        case testing, ok(String), failed(String)
    }

    let providerStore: ProviderStore
    private var observer: NSObjectProtocol?

    init(providerStore: ProviderStore) {
        self.providerStore = providerStore
        observer = NotificationCenter.default.addObserver(
            forName: ProviderStore.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.reload() }
        }
        reload()
    }

    func reload() {
        providers = (try? providerStore.providers()) ?? []
        var map: [String: [ProviderModel]] = [:]
        for provider in providers {
            map[provider.id] = (try? providerStore.models(for: provider.id)) ?? []
        }
        models = map
        var routeMap: [Feature: FeatureRoute] = [:]
        for feature in Feature.allCases {
            if let route = try? providerStore.route(for: feature) {
                routeMap[feature] = route
            }
        }
        routes = routeMap
    }

    /// Every "provider · model" choice for the routing pickers.
    var routeOptions: [(id: String, label: String)] {
        providers.flatMap { provider in
            (models[provider.id] ?? []).map { model in
                (id: "\(provider.id)|\(model.model)", label: "\(provider.name) · \(model.model)")
            }
        }
    }

    func routeSelection(for feature: Feature) -> String {
        guard let route = routes[feature],
              let providerID = route.providerID,
              let model = route.model else { return "" }
        return "\(providerID)|\(model)"
    }

    func setRoute(_ selection: String, for feature: Feature) {
        if selection.isEmpty {
            try? providerStore.setRoute(feature: feature, providerID: nil, model: nil)
        } else {
            let parts = selection.split(separator: "|", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return }
            try? providerStore.setRoute(feature: feature, providerID: parts[0], model: parts[1])
        }
    }

    func delete(_ provider: Provider) {
        try? providerStore.deleteProvider(id: provider.id)
    }

    /// ⚡test on a provider's default model (or the given model).
    func test(provider: Provider, model: String? = nil) {
        let modelName = model ?? models[provider.id]?.first(where: { $0.isDefault })?.model
            ?? models[provider.id]?.first?.model ?? ""
        let key = "\(provider.id)/\(modelName)"
        testResults[key] = .testing
        Task {
            do {
                let endpoint = try AIClient.endpoint(provider: provider, model: modelName)
                let start = ContinuousClock.now
                _ = try await AIClient.test(endpoint: endpoint)
                let ms = (ContinuousClock.now - start).components
                let millis = ms.seconds * 1000 + ms.attoseconds / 1_000_000_000_000_000
                testResults[key] = .ok("\(millis) ms")
            } catch {
                testResults[key] = .failed(error.localizedDescription)
            }
        }
    }
}

/// Settings sheet: AI provider management + feature routing.
struct SettingsView: View {
    @Environment(SettingsModel.self) private var settings
    @Environment(\.dismiss) private var dismiss

    @State private var editingProvider: Provider?
    @State private var showingEditor = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("设置").font(Theme.Fonts.sheetTitle)
                Spacer()
                Button("完成") { dismiss() }
                    .buttonStyle(.pitPrimary)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(Theme.Spacing.xl)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    providersSection
                    routingSection
                }
                .padding(20)
            }
        }
        .frame(width: 520, height: 560)
        .background(Theme.Colors.bg)
        .sheet(isPresented: $showingEditor) {
            if let provider = editingProvider {
                ProviderEditorSheet(provider: provider)
            }
        }
    }

    // MARK: - Providers

    private var providersSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("AI Providers").font(Theme.Fonts.sectionHeader)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    addProvider()
                } label: {
                    Image(systemName: "plus")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderless)
                .help("Add provider")
            }

            if settings.providers.isEmpty {
                Text("尚未配置 AI provider — 配置后才会生成标题/摘要/标签并自动归类；不配也能纯规则使用。")
                    .font(Theme.Fonts.caption)
                    .foregroundStyle(.secondary)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.Colors.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
            }

            ForEach(settings.providers) { provider in
                providerRow(provider)
            }
        }
    }

    private func providerRow(_ provider: Provider) -> some View {
        let defaultModel = settings.models[provider.id]?.first(where: { $0.isDefault })
            ?? settings.models[provider.id]?.first
        let testKey = "\(provider.id)/\(defaultModel?.model ?? "")"
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(provider.name)
                        .font(.callout.weight(.medium))
                    Text(provider.kind.displayName)
                        .font(Theme.Fonts.count)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Theme.Colors.field, in: .capsule)
                        .foregroundStyle(.secondary)
                }
                Text(defaultModel?.model ?? "无模型")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            TestResultButton(key: testKey) { settings.test(provider: provider) }
            Button("编辑") {
                editingProvider = provider
                showingEditor = true
            }
            .buttonStyle(.borderless)
            Button(role: .destructive) {
                settings.delete(provider)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
        }
        .padding(10)
        .background(Theme.Colors.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
    }

    // MARK: - Feature routing

    private var routingSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            Text("Feature Routing").font(Theme.Fonts.sectionHeader)
                .foregroundStyle(.secondary)

            routeRow(
                feature: .understand,
                title: "理解 · understand",
                caption: "生成标题、摘要、标签；处理图片需要带 IMG 能力的模型")
            routeRow(
                feature: .classify,
                title: "路由 · auto-classify",
                caption: "把条目归入同类型集合；轻量任务，可用便宜的文本模型；未绑定时跟随 understand")
        }
    }

    private func routeRow(feature: Feature, title: String, caption: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.callout.weight(.medium))
                Spacer()
                Picker("", selection: Binding(
                    get: { settings.routeSelection(for: feature) },
                    set: { settings.setRoute($0, for: feature) }
                )) {
                    Text("未绑定").tag("")
                    ForEach(settings.routeOptions, id: \.id) { option in
                        Text(option.label).tag(option.id)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 220)
            }
            Text(caption)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Shared bits

    private func addProvider() {
        // Create with a placeholder; the editor sheet opens immediately.
        guard let provider = try? settings.providerStore.createProvider(
            name: ProviderKind.openai.defaultName,
            kind: .openai,
            baseURL: nil,
            apiKey: nil) else { return }
        editingProvider = provider
        showingEditor = true
    }
}

extension ProviderKind {
    var displayName: String {
        switch self {
        case .anthropic: return "Anthropic"
        case .openai: return "OpenAI"
        case .gemini: return "Gemini"
        case .openaiCompat: return "OpenAI Compatible"
        }
    }

    var defaultName: String { displayName }
}

/// ⚡test button with transient result display, shared by the provider list
/// and the provider editor's model rows.
struct TestResultButton: View {
    @Environment(SettingsModel.self) private var settings
    let key: String
    let action: () -> Void

    /// TestResult isn't Equatable; map it to a String for the animation value.
    private var stateKey: String {
        switch settings.testResults[key] {
        case .testing: return "testing"
        case .ok(let latency): return "ok:\(latency)"
        case .failed(let message): return "failed:\(message)"
        case nil: return "idle"
        }
    }

    var body: some View {
        Group {
            switch settings.testResults[key] {
            case .testing:
                ProgressView().controlSize(.small)
            case .ok(let latency):
                Text("✓ \(latency)")
                    .font(.caption)
                    .foregroundStyle(.green)
            case .failed(let message):
                Text("✗ \(message)")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
                    .frame(maxWidth: 160)
            case nil:
                Button("⚡测试", action: action)
                    .buttonStyle(.borderless)
            }
        }
        .contentTransition(.opacity)
        .animation(Motion.easeOut150, value: stateKey)
    }
}
