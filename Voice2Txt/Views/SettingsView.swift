import SwiftUI
import ServiceManagement
import KeyboardShortcuts

// MARK: - Root

struct SettingsView: View {
    @ObservedObject var viewModel: AppViewModel

    var body: some View {
        TabView {
            GeneralSettingsView(viewModel: viewModel)
                .tabItem { Label("通用", systemImage: "gear") }

            AISettingsView()
                .tabItem { Label("AI 增强", systemImage: "sparkles") }

            VocabularySettingsView()
                .tabItem { Label("词汇表", systemImage: "text.badge.star") }

            PermissionsSettingsView(viewModel: viewModel)
                .tabItem { Label("权限", systemImage: "lock.shield") }
        }
        .frame(width: 520, height: 580)
    }
}

// MARK: - General

private struct GeneralSettingsView: View {
    @ObservedObject var viewModel: AppViewModel
    @AppStorage("recognitionLocale") private var selectedLocale = "zh-Hans"
    @AppStorage("asrEngine") private var asrEngine = "local"

    @State private var elevenLabsKeyInput = ""
    @State private var hasElevenLabsKey = false
    @State private var launchAtLogin = false
    @State private var sherpaModelsReady = false

    private let supportedLocales: [(id: String, name: String)] = [
        ("zh-Hans", "中文（简体）"),
        ("zh-Hant", "中文（繁体）"),
        ("en-US", "English (US)"),
        ("ja", "日本語"),
        ("ko", "한국어"),
    ]

    var body: some View {
        Form {
            Section {
                LabeledContent("按住说话", value: "右 ⌘ Command")
                LabeledContent("备用快捷键") {
                    KeyboardShortcuts.Recorder(for: .pushToTalk)
                }
            } header: {
                Label("快捷键", systemImage: "keyboard")
            } footer: {
                Text("主快捷键固定为右 Command。备用可选，松开后自动转写并插入。")
            }

            Section {
                Toggle("登录 Mac 时自动启动", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, newValue in
                        setLaunchAtLogin(newValue)
                    }
            } header: {
                Label("启动", systemImage: "power")
            }

            Section {
                Picker("识别语言", selection: $selectedLocale) {
                    ForEach(supportedLocales, id: \.id) { locale in
                        Text(locale.name).tag(locale.id)
                    }
                }
                .pickerStyle(.menu)
                .onChange(of: selectedLocale) { _, newValue in
                    viewModel.updateLocale(Locale(identifier: newValue))
                }
            } header: {
                Label("识别语言", systemImage: "globe")
            } footer: {
                Text("仅影响 Apple Speech 引擎；sherpa-onnx 自动识别中英日韩粤。")
            }

            Section {
                Picker("引擎", selection: $asrEngine) {
                    Text("sherpa-onnx · 本地高精度").tag("sherpa")
                    Text("Apple Speech · 本地").tag("local")
                    Text("ElevenLabs · 云端").tag("elevenlabs")
                }
                .pickerStyle(.menu)

                switch asrEngine {
                case "sherpa":
                    if sherpaModelsReady {
                        Label("模型已就绪", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    } else {
                        Label("模型未安装", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.yellow)
                    }
                case "elevenlabs":
                    elevenLabsRows
                default:
                    EmptyView()
                }
            } header: {
                Label("语音识别引擎", systemImage: "waveform")
            } footer: {
                switch asrEngine {
                case "sherpa":
                    Text(sherpaModelsReady
                         ? "流式 Paraformer + 离线 SenseVoice 精修，CER ~3-4%。"
                         : "运行 scripts/setup-models.sh 下载模型后重启。")
                case "elevenlabs":
                    Text("录音结束后上传云端，支持自定义词汇。Key 在 elevenlabs.io 获取。")
                default:
                    Text("使用 macOS 内置语音识别，离线、速度快、精度中等。")
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            hasElevenLabsKey = KeychainService.shared.fetch(service: "elevenlabs-api-key") != nil
            launchAtLogin = SMAppService.mainApp.status == .enabled
            // SherpaRecognizer must only be instantiated here (not in body).
            sherpaModelsReady = SherpaRecognizer().modelsAvailable
        }
    }

    @ViewBuilder
    private var elevenLabsRows: some View {
        LabeledContent("API Key") {
            HStack(spacing: 6) {
                SecureField("API Key", text: $elevenLabsKeyInput)
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: 160)
                Button(hasElevenLabsKey ? "更新" : "保存") { saveElevenLabsKey() }
                    .disabled(elevenLabsKeyInput.isEmpty)
            }
        }
        if hasElevenLabsKey {
            LabeledContent {
                Button("删除", role: .destructive) {
                    KeychainService.shared.delete(service: "elevenlabs-api-key")
                    hasElevenLabsKey = false
                    elevenLabsKeyInput = ""
                }
            } label: {
                Label("已保存到本机钥匙串", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }
        }
    }

    // MARK: Actions

    private func saveElevenLabsKey() {
        do {
            try KeychainService.shared.store(value: elevenLabsKeyInput, service: "elevenlabs-api-key")
            hasElevenLabsKey = true
            elevenLabsKeyInput = ""
        } catch {
            NSLog("[Settings] Failed to save ElevenLabs key: \(error)")
        }
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            NSLog("[Settings] Launch at login error: \(error.localizedDescription)")
        }
    }
}

// MARK: - AI Settings

private struct AISettingsView: View {
    @AppStorage("aiEnhancementEnabled") private var aiEnabled = false
    @AppStorage("aiProvider") private var selectedProvider = "groq"
    @AppStorage("aiModel") private var selectedModel = "moonshotai/kimi-k2-instruct"
    @AppStorage("customSystemPrompt") private var customSystemPrompt = ""

    @State private var apiKeyInput = ""
    @State private var hasStoredKey = false
    @State private var testStatus: TestStatus = .idle

    @State private var fetchedModels: [(id: String, name: String)] = []
    @State private var isFetchingModels = false
    @State private var modelFetchError: String?

    @State private var promptExpanded = false

    private let fallbackModels: [String: [(id: String, name: String, desc: String)]] = [
        "groq": [
            ("qwen/qwen3-32b", "Qwen 3 32B", "中文优化 · 免费 · 推荐"),
            ("llama-3.3-70b-versatile", "Llama 3.3 70B", "通用 · 长文本"),
            ("meta-llama/llama-4-scout-17b-16e-instruct", "Llama 4 Scout 17B", "Meta 最新"),
            ("openai/gpt-oss-120b", "GPT-OSS 120B", "最强 · 较慢"),
        ],
        "openrouter": [
            ("google/gemini-3-flash-preview", "Gemini 3 Flash", "极速 · 免费额度"),
            ("google/gemini-2.5-flash", "Gemini 2.5 Flash", "稳定 · 免费额度"),
            ("openai/gpt-4.1-mini", "GPT-4.1 Mini", "均衡 · 低价"),
            ("openai/gpt-4.1", "GPT-4.1", "强力 · 付费"),
            ("anthropic/claude-sonnet-4", "Claude Sonnet 4", "高质量 · 付费"),
        ],
        "google": [
            ("gemini-2.0-flash", "Gemini 2.0 Flash", "极速 · 推荐"),
            ("gemini-2.5-flash", "Gemini 2.5 Flash", "稳定 · 通用"),
            ("gemini-3-flash-preview", "Gemini 3 Flash", "最新 · 预览"),
            ("gemini-2.5-pro", "Gemini 2.5 Pro", "高质量 · 慢"),
        ],
        "n1n": [
            ("openai/gpt-4.1-mini", "GPT-4.1 Mini", "通用 · 推荐"),
            ("anthropic/claude-haiku-4-5", "Claude Haiku 4.5", "Anthropic 快速"),
        ],
        "qingyun": [
            ("openai/gpt-4.1-mini", "GPT-4.1 Mini", "通用 · 推荐"),
            ("anthropic/claude-haiku-4-5", "Claude Haiku 4.5", "Anthropic 快速"),
        ],
    ]

    private let providers: [(id: String, name: String, badge: String)] = [
        ("groq", "Groq", "极速·免费"),
        ("google", "Google", "免费额度"),
        ("openrouter", "OpenRouter", "聚合·按量"),
        ("n1n", "n1n.ai", "聚合·中国友好"),
        ("qingyun", "青云", "聚合·中国友好"),
    ]

    private static let keychainServices: [String: String] = [
        "openrouter": "openrouter-api-key",
        "google": "google-ai-api-key",
        "groq": "groq-api-key",
        "n1n": "n1n-api-key",
        "qingyun": "qingyun-api-key",
    ]

    private static let baseURLs: [String: String] = [
        "openrouter": "https://openrouter.ai/api/v1",
        "google": "https://generativelanguage.googleapis.com/v1beta/openai",
        "groq": "https://api.groq.com/openai/v1",
        "n1n": "https://api.n1n.ai/v1",
        "qingyun": "https://api.qingyuntop.top/v1",
    ]

    private func providerBadgeColor(_ id: String) -> Color {
        switch id {
        case "groq":       return .orange
        case "google":     return .blue
        case "openrouter": return .pink
        case "n1n":        return .purple
        case "qingyun":    return .teal
        default:           return .secondary
        }
    }

    private var keychainService: String {
        Self.keychainServices[selectedProvider] ?? "openrouter-api-key"
    }

    private var baseURL: String {
        Self.baseURLs[selectedProvider] ?? "https://openrouter.ai/api/v1"
    }

    private var currentFallbacks: [(id: String, name: String, desc: String)] {
        fallbackModels[selectedProvider] ?? []
    }

    private var displayModels: [(id: String, name: String)] {
        if !fetchedModels.isEmpty { return fetchedModels }
        return currentFallbacks.map { (id: $0.id, name: $0.name) }
    }

    private var showingFallback: Bool { fetchedModels.isEmpty }

    private var providerHint: String {
        switch selectedProvider {
        case "groq":       return "极速推理，免费额度充足。Key 在 console.groq.com 获取。"
        case "google":     return "15 RPM / 1M tokens 每天免费额度。Key 在 aistudio.google.com 获取。"
        case "openrouter": return "聚合多家模型，按量计费。Key 在 openrouter.ai 获取。"
        case "n1n":        return "OpenAI 兼容聚合，中国友好。Key 在 n1n.ai 获取。"
        case "qingyun":    return "OpenAI 兼容聚合，中国友好。Key 在 qingyuntop.top 获取。"
        default: return ""
        }
    }

    private var effectivePrompt: Binding<String> {
        Binding(
            get: { customSystemPrompt.isEmpty ? TextProcessor.defaultSystemPrompt : customSystemPrompt },
            set: { customSystemPrompt = $0 }
        )
    }

    var body: some View {
        Form {
            Section {
                Toggle("启用 AI 后处理", isOn: $aiEnabled)
            } footer: {
                Text("转写结果交给 LLM 加标点、纠错、去口语化。关闭则原样输出。")
            }

            if aiEnabled {
                Section {
                    Picker("提供商", selection: $selectedProvider) {
                        ForEach(providers, id: \.id) { p in
                            HStack(spacing: 6) {
                                Text(p.name)
                                Text(p.badge)
                                    .font(.caption2)
                                    .foregroundStyle(providerBadgeColor(p.id))
                            }
                            .tag(p.id)
                        }
                    }
                    .pickerStyle(.menu)
                    .onChange(of: selectedProvider) { _, newProvider in
                        hasStoredKey = KeychainService.shared.fetch(service: keychainService) != nil
                        testStatus = .idle
                        apiKeyInput = ""
                        fetchedModels = loadCachedModels(for: newProvider)
                        let allKnown = (fallbackModels[newProvider] ?? []).map(\.id) + fetchedModels.map(\.id)
                        if !allKnown.contains(selectedModel), let firstModel = fallbackModels[newProvider]?.first {
                            selectedModel = firstModel.id
                        }
                        fetchModelsFromAPI()
                    }
                } header: {
                    Label("提供商", systemImage: "server.rack")
                } footer: {
                    Text(providerHint)
                }

                Section {
                    LabeledContent("API Key") {
                        HStack(spacing: 6) {
                            SecureField("API Key", text: $apiKeyInput)
                                .textFieldStyle(.roundedBorder)
                                .frame(minWidth: 160)
                            Button(hasStoredKey ? "更新" : "保存") { saveAPIKey() }
                                .disabled(apiKeyInput.isEmpty)
                        }
                    }

                    if hasStoredKey {
                        LabeledContent {
                            Button("删除", role: .destructive) { deleteAPIKey() }
                        } label: {
                            Label("已保存到本机钥匙串", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        }
                    }

                    LabeledContent {
                        Button {
                            testConnection()
                        } label: {
                            Label("测试连接", systemImage: "bolt.horizontal")
                        }
                        .disabled(!hasStoredKey || testStatus == .testing)
                    } label: {
                        testStatusLabel
                    }
                } header: {
                    Label("API Key", systemImage: "key")
                }

                Section {
                    if showingFallback {
                        Picker("当前模型", selection: $selectedModel) {
                            ForEach(currentFallbacks, id: \.id) { model in
                                Text("\(model.name) — \(model.desc)").tag(model.id)
                            }
                        }
                        .pickerStyle(.menu)
                    } else {
                        Picker("当前模型", selection: $selectedModel) {
                            ForEach(displayModels, id: \.id) { model in
                                Text(model.name).tag(model.id)
                            }
                        }
                        .pickerStyle(.menu)
                    }

                    LabeledContent {
                        HStack(spacing: 6) {
                            if isFetchingModels {
                                ProgressView().controlSize(.small)
                            }
                            Button {
                                fetchModelsFromAPI()
                            } label: {
                                Label("刷新", systemImage: "arrow.clockwise")
                            }
                            .disabled(isFetchingModels || !hasStoredKey)
                        }
                    } label: {
                        modelStatusLabel
                    }
                } header: {
                    Label("模型", systemImage: "cpu")
                }

                Section {
                    DisclosureGroup("系统提示词", isExpanded: $promptExpanded) {
                        TextEditor(text: effectivePrompt)
                            .font(.caption.monospaced())
                            .frame(height: 140)

                        LabeledContent {
                            Button("恢复默认") { customSystemPrompt = "" }
                                .disabled(customSystemPrompt.isEmpty)
                        } label: {
                            if customSystemPrompt.isEmpty {
                                Text("当前为默认提示词")
                                    .foregroundStyle(.secondary)
                            } else {
                                Label("已自定义", systemImage: "pencil.circle.fill")
                                    .foregroundStyle(.tint)
                            }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            hasStoredKey = KeychainService.shared.fetch(service: keychainService) != nil
            fetchedModels = loadCachedModels(for: selectedProvider)
            fetchModelsFromAPI()
        }
    }

    // MARK: Status views

    @ViewBuilder
    private var testStatusLabel: some View {
        switch testStatus {
        case .idle:
            Text("尚未测试")
                .foregroundStyle(.secondary)
        case .testing:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("测试中…").foregroundStyle(.secondary)
            }
        case .success:
            Label("连接成功", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .failure(let msg):
            Label(msg, systemImage: "xmark.octagon.fill")
                .foregroundStyle(.red)
                .help(msg)
        }
    }

    @ViewBuilder
    private var modelStatusLabel: some View {
        if let error = modelFetchError {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
        } else if !fetchedModels.isEmpty {
            Text("已从 API 获取 \(fetchedModels.count) 个模型")
                .foregroundStyle(.secondary)
        } else {
            Text("展示推荐列表，保存 API Key 后可拉取实时模型")
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Model fetching

    private func fetchModelsFromAPI() {
        guard let apiKey = KeychainService.shared.fetch(service: keychainService),
              !apiKey.isEmpty else {
            modelFetchError = nil
            return
        }
        isFetchingModels = true
        modelFetchError = nil

        Task {
            let models: [(id: String, name: String)]
            switch selectedProvider {
            case "groq":
                models = await Self.fetchOpenAICompatModels(
                    baseURL: "https://api.groq.com/openai/v1",
                    apiKey: apiKey
                )
            case "openrouter":
                models = await Self.fetchOpenRouterModels(apiKey: apiKey)
            case "google":
                models = await Self.fetchGoogleModels(apiKey: apiKey)
            case "n1n":
                models = await Self.fetchOpenAICompatModels(
                    baseURL: "https://api.n1n.ai/v1",
                    apiKey: apiKey
                )
            case "qingyun":
                models = await Self.fetchOpenAICompatModels(
                    baseURL: "https://api.qingyuntop.top/v1",
                    apiKey: apiKey
                )
            default:
                models = []
            }

            await MainActor.run {
                isFetchingModels = false
                if models.isEmpty {
                    if fetchedModels.isEmpty {
                        modelFetchError = "获取失败，使用推荐列表"
                    } else {
                        modelFetchError = "刷新失败，使用缓存列表"
                    }
                } else {
                    fetchedModels = models
                    saveCachedModels(models, for: selectedProvider)
                    modelFetchError = nil
                }
            }
        }
    }

    private static func fetchOpenAICompatModels(baseURL: String, apiKey: String) async -> [(id: String, name: String)] {
        guard let url = URL(string: "\(baseURL)/models") else { return [] }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 10
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return [] }
            struct ModelsResponse: Decodable {
                struct Model: Decodable { let id: String }
                let data: [Model]
            }
            let parsed = try JSONDecoder().decode(ModelsResponse.self, from: data)
            return parsed.data
                .map { (id: $0.id, name: prettifyModelName($0.id)) }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        } catch {
            NSLog("[ModelFetch] Groq fetch failed: \(error.localizedDescription)")
            return []
        }
    }

    private static func fetchOpenRouterModels(apiKey: String) async -> [(id: String, name: String)] {
        guard let url = URL(string: "https://openrouter.ai/api/v1/models") else { return [] }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 15
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return [] }
            struct ModelsResponse: Decodable {
                struct Model: Decodable {
                    let id: String
                    let name: String?
                }
                let data: [Model]
            }
            let parsed = try JSONDecoder().decode(ModelsResponse.self, from: data)
            return parsed.data
                .map { (id: $0.id, name: $0.name ?? prettifyModelName($0.id)) }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        } catch {
            NSLog("[ModelFetch] OpenRouter fetch failed: \(error.localizedDescription)")
            return []
        }
    }

    private static func fetchGoogleModels(apiKey: String) async -> [(id: String, name: String)] {
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models?key=\(apiKey)&pageSize=100") else { return [] }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return [] }
            struct GoogleResponse: Decodable {
                struct Model: Decodable {
                    let name: String
                    let displayName: String
                    let supportedGenerationMethods: [String]?
                }
                let models: [Model]
            }
            let parsed = try JSONDecoder().decode(GoogleResponse.self, from: data)
            return parsed.models
                .filter { $0.supportedGenerationMethods?.contains("generateContent") ?? false }
                .map {
                    let id = $0.name.replacingOccurrences(of: "models/", with: "")
                    return (id: id, name: $0.displayName)
                }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        } catch {
            NSLog("[ModelFetch] Google fetch failed: \(error.localizedDescription)")
            return []
        }
    }

    // MARK: Cache

    private func saveCachedModels(_ models: [(id: String, name: String)], for provider: String) {
        let dicts = models.map { ["id": $0.id, "name": $0.name] }
        UserDefaults.standard.set(dicts, forKey: "cachedModels_\(provider)")
    }

    private func loadCachedModels(for provider: String) -> [(id: String, name: String)] {
        guard let dicts = UserDefaults.standard.array(forKey: "cachedModels_\(provider)") as? [[String: String]] else {
            return []
        }
        return dicts.compactMap { dict in
            guard let id = dict["id"], let name = dict["name"] else { return nil }
            return (id: id, name: name)
        }
    }

    private static func prettifyModelName(_ id: String) -> String {
        if let slashIdx = id.lastIndex(of: "/") {
            let provider = String(id[id.startIndex..<slashIdx])
            let modelPart = String(id[id.index(after: slashIdx)...])
            let pretty = modelPart
                .replacingOccurrences(of: "-", with: " ")
                .replacingOccurrences(of: "_", with: " ")
            return "[\(provider)] \(pretty.localizedCapitalized)"
        }
        return id
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .localizedCapitalized
    }

    // MARK: Key management / connection test

    private func saveAPIKey() {
        do {
            try KeychainService.shared.store(value: apiKeyInput, service: keychainService)
            hasStoredKey = true
            apiKeyInput = ""
            fetchModelsFromAPI()
        } catch {
            NSLog("[Settings] Failed to save API key: \(error)")
        }
    }

    private func deleteAPIKey() {
        KeychainService.shared.delete(service: keychainService)
        hasStoredKey = false
        apiKeyInput = ""
        fetchedModels = []
    }

    private func testConnection() {
        testStatus = .testing
        Task {
            guard let apiKey = KeychainService.shared.fetch(service: keychainService) else {
                testStatus = .failure("未找到 API Key")
                return
            }
            do {
                let result = try await LLMClient().complete(
                    systemPrompt: "回复 OK",
                    userText: "测试",
                    model: selectedModel,
                    apiKey: apiKey,
                    baseURL: baseURL
                )
                testStatus = .success
                NSLog("[Settings] Connection test succeeded: \(result)")
            } catch {
                testStatus = .failure(error.localizedDescription)
            }
        }
    }

    private enum TestStatus: Equatable {
        case idle, testing, success
        case failure(String)
    }
}

// MARK: - Vocabulary tab

private struct VocabularySettingsView: View {
    @AppStorage("customVocabulary") private var customVocabulary = ""
    @State private var vocabEntries: [VocabularyEntry] = []
    @State private var newTermInput = ""
    @State private var importStatus = ""
    @State private var searchText = ""
    @State private var selection: VocabularyEntry.ID?

    private var filteredEntries: [VocabularyEntry] {
        guard !searchText.isEmpty else { return vocabEntries }
        let q = searchText.lowercased()
        return vocabEntries.filter { entry in
            entry.term.lowercased().contains(q)
                || entry.misheard.contains(where: { $0.lowercased().contains(q) })
        }
    }

    private var withMisheard: Int {
        vocabEntries.filter { !$0.misheard.isEmpty }.count
    }

    var body: some View {
        VStack(spacing: 0) {
            Table(filteredEntries, selection: $selection) {
                TableColumn("词条") { entry in
                    HStack(spacing: 6) {
                        Text(entry.term).fontWeight(.medium)
                        if entry.hitCount > 0 {
                            Text("\(entry.hitCount)x")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                TableColumn("来源") { entry in
                    Text(sourceLabel(entry.source))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .width(min: 50, ideal: 60)
                TableColumn("误识别变体") { entry in
                    if entry.misheard.isEmpty {
                        Text("—").foregroundStyle(.tertiary)
                    } else {
                        Text(entry.misheard.joined(separator: ", "))
                            .foregroundStyle(.red)
                            .lineLimit(1)
                            .help(entry.misheard.joined(separator: ", "))
                    }
                }
            }
            .tableStyle(.inset)
            .contextMenu(forSelectionType: VocabularyEntry.ID.self) { ids in
                if !ids.isEmpty {
                    Button("删除", role: .destructive) {
                        for id in ids {
                            if let entry = vocabEntries.first(where: { $0.id == id }) {
                                removeEntry(entry)
                            }
                        }
                    }
                }
            } primaryAction: { _ in }
            .overlay {
                if vocabEntries.isEmpty {
                    ContentUnavailableView(
                        "词表为空",
                        systemImage: "text.badge.star",
                        description: Text("点击下方“从知识库导入”，或手动添加。")
                    )
                } else if filteredEntries.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                }
            }
            .searchable(text: $searchText, placement: .toolbar, prompt: "搜索词条")

            Divider()

            HStack(spacing: 8) {
                TextField("添加词汇…", text: $newTermInput)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { addNewTerm() }
                Button("添加") { addNewTerm() }
                    .disabled(newTermInput.trimmingCharacters(in: .whitespaces).isEmpty)
                if let id = selection,
                   let entry = vocabEntries.first(where: { $0.id == id }) {
                    Button("删除所选", role: .destructive) {
                        removeEntry(entry)
                        selection = nil
                    }
                }
            }
            .padding(12)

            HStack(spacing: 12) {
                Button {
                    runVocabImport()
                } label: {
                    Label("从知识库导入", systemImage: "square.and.arrow.down")
                }

                Button("恢复默认") { resetVocabulary() }

                Spacer()

                Text(footerStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
        }
        .onAppear {
            if customVocabulary.isEmpty {
                customVocabulary = DefaultVocabulary.terms
            }
            vocabEntries = VocabularyStore.shared.entries
        }
    }

    private var footerStatus: String {
        if !importStatus.isEmpty { return importStatus }
        if withMisheard > 0 {
            return "\(vocabEntries.count) 词 · \(withMisheard) 条纠错映射"
        }
        return "\(vocabEntries.count) 词"
    }

    private func sourceLabel(_ source: String) -> String {
        switch source {
        case "auto":   return "自动"
        case "import": return "导入"
        default:       return "默认"
        }
    }

    // MARK: Actions

    private func addNewTerm() {
        let term = newTermInput.trimmingCharacters(in: .whitespaces)
        guard !term.isEmpty else { return }
        guard !VocabularyStore.shared.entries.contains(where: { $0.term == term }) else {
            newTermInput = ""
            return
        }
        let entry = VocabularyEntry(term: term, source: "default")
        VocabularyStore.shared.entries.append(entry)
        VocabularyStore.shared.save()
        vocabEntries = VocabularyStore.shared.entries
        newTermInput = ""
    }

    private func removeEntry(_ entry: VocabularyEntry) {
        VocabularyStore.shared.entries.removeAll { $0.term == entry.term }
        VocabularyStore.shared.save()
        vocabEntries = VocabularyStore.shared.entries
    }

    private func resetVocabulary() {
        let terms = DefaultVocabulary.terms
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        VocabularyStore.shared.entries = terms.map { VocabularyEntry(term: $0, source: "default") }
        VocabularyStore.shared.save()
        vocabEntries = VocabularyStore.shared.entries
    }

    private func runVocabImport() {
        importStatus = "导入中…"
        Task.detached(priority: .userInitiated) {
            let candidates = [
                Bundle.main.bundlePath + "/../../../scripts/vocab-import.py",
                NSString("~/Developer/voice2txt/scripts/vocab-import.py").expandingTildeInPath,
            ]
            var script: String?
            for c in candidates {
                if FileManager.default.fileExists(atPath: c) {
                    script = c
                    break
                }
            }
            guard let scriptPath = script else {
                await MainActor.run { importStatus = "未找到导入脚本" }
                return
            }

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = [scriptPath]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe

            do {
                try process.run()
                process.waitUntilExit()
            } catch {
                await MainActor.run { importStatus = "执行失败" }
                return
            }

            await MainActor.run {
                VocabularyStore.shared.load()
                vocabEntries = VocabularyStore.shared.entries
                importStatus = "已导入，共 \(vocabEntries.count) 个词"
            }
        }
    }
}

// MARK: - Permissions

private struct PermissionsSettingsView: View {
    @ObservedObject var viewModel: AppViewModel

    var body: some View {
        Form {
            Section {
                permissionRow(
                    title: "麦克风",
                    icon: "mic",
                    granted: viewModel.permissions.microphoneGranted,
                    help: "录制语音必需"
                ) {
                    Task { await viewModel.permissions.requestMicrophone() }
                }

                permissionRow(
                    title: "语音识别",
                    icon: "waveform",
                    granted: viewModel.permissions.speechGranted,
                    help: "Apple Speech 引擎需要"
                ) {
                    Task { await viewModel.permissions.requestSpeech() }
                }

                permissionRow(
                    title: "辅助功能",
                    icon: "hand.raised",
                    granted: viewModel.permissions.accessibilityGranted,
                    help: "监听快捷键 + 自动插入文字"
                ) {
                    viewModel.permissions.openAccessibilitySettings()
                }
            } header: {
                Label("权限状态", systemImage: "lock.shield")
            } footer: {
                Text("授予权限后，状态可能需要点击下方“刷新”才会更新。")
            }

            Section {
                Button {
                    viewModel.permissions.checkAll()
                } label: {
                    Label("刷新权限状态", systemImage: "arrow.clockwise")
                }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private func permissionRow(
        title: String,
        icon: String,
        granted: Bool,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        LabeledContent {
            if granted {
                Label("已授权", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .labelStyle(.titleAndIcon)
            } else {
                Button("授权") { action() }
            }
        } label: {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    Text(help)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: icon)
            }
        }
    }
}
