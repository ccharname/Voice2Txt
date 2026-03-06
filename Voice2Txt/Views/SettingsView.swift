import SwiftUI
import ServiceManagement
import KeyboardShortcuts

struct SettingsView: View {
    @ObservedObject var viewModel: AppViewModel

    var body: some View {
        TabView {
            GeneralSettingsView(viewModel: viewModel)
                .tabItem {
                    Label("通用", systemImage: "gear")
                }

            AISettingsView()
                .tabItem {
                    Label("AI 增强", systemImage: "sparkles")
                }

            PermissionsSettingsView(viewModel: viewModel)
                .tabItem {
                    Label("权限", systemImage: "lock.shield")
                }
        }
        .frame(width: 520, height: 620)
    }
}

// MARK: - General Settings

private struct GeneralSettingsView: View {
    @ObservedObject var viewModel: AppViewModel
    @AppStorage("recognitionLocale") private var selectedLocale = "zh-Hans"
    @AppStorage("asrEngine") private var asrEngine = "local"
    @AppStorage("customVocabulary") private var customVocabulary = ""
    @State private var elevenLabsKeyInput = ""
    @State private var hasElevenLabsKey = false
    @State private var launchAtLogin = false
    @State private var vocabEntries: [VocabularyEntry] = []
    @State private var newTermInput = ""
    @State private var importStatus = ""

    private let supportedLocales: [(id: String, name: String)] = [
        ("zh-Hans", "中文（简体）"),
        ("zh-Hant", "中文（繁体）"),
        ("en-US", "English (US)"),
        ("ja", "日本語"),
        ("ko", "한국어"),
    ]

    var body: some View {
        Form {
            // Hotkey
            Section {
                HStack {
                    Text("按住说话")
                    Spacer()
                    Text("右 ⌘ Command")
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color.secondary.opacity(0.12))
                        )
                }

                HStack {
                    Text("备用快捷键")
                    Spacer()
                    KeyboardShortcuts.Recorder(for: .pushToTalk)
                }

                Text("按住右侧 Command 键开始录音，松开后自动转写并插入文字。也可设置备用快捷键。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Label("快捷键", systemImage: "keyboard")
            }

            // Launch at Login
            Section {
                Toggle("开机自动启动", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, newValue in
                        setLaunchAtLogin(newValue)
                    }
                Text("登录 Mac 时自动在菜单栏启动 Voice2Txt")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Label("启动", systemImage: "power")
            }

            // Language
            Section {
                Picker("识别语言", selection: $selectedLocale) {
                    ForEach(supportedLocales, id: \.id) { locale in
                        Text(locale.name).tag(locale.id)
                    }
                }
                .onChange(of: selectedLocale) { _, newValue in
                    viewModel.updateLocale(Locale(identifier: newValue))
                }
            } header: {
                Label("语言", systemImage: "globe")
            }

            // ASR Engine
            Section {
                Picker("语音识别引擎", selection: $asrEngine) {
                    Text("sherpa-onnx（本地高精度）").tag("sherpa")
                    Text("Apple Speech（本地）").tag("local")
                    Text("ElevenLabs（云端）").tag("elevenlabs")
                }
                .pickerStyle(.radioGroup)

                if asrEngine == "sherpa" {
                    GroupBox {
                        VStack(alignment: .leading, spacing: 6) {
                            let modelsReady = SherpaRecognizer().modelsAvailable
                            HStack(spacing: 4) {
                                Image(systemName: modelsReady ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                    .foregroundStyle(modelsReady ? .green : .orange)
                                Text(modelsReady ? "模型已就绪" : "模型未安装")
                                    .foregroundColor(modelsReady ? .secondary : .orange)
                            }
                            Text("流式识别（Paraformer）+ 离线精修（SenseVoice），中英日韩粤自动识别，CER ~3-4%")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if !modelsReady {
                                Text("请运行 scripts/setup-models.sh 下载模型")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }

                if asrEngine == "elevenlabs" {
                    GroupBox {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                SecureField("ElevenLabs API Key", text: $elevenLabsKeyInput)
                                    .textFieldStyle(.roundedBorder)
                                Button(hasElevenLabsKey ? "更新" : "保存") {
                                    saveElevenLabsKey()
                                }
                                .disabled(elevenLabsKeyInput.isEmpty)
                            }

                            if hasElevenLabsKey {
                                HStack(spacing: 4) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(.green)
                                    Text("API Key 已保存")
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Button("删除", role: .destructive) {
                                        KeychainService.shared.delete(service: "elevenlabs-api-key")
                                        hasElevenLabsKey = false
                                        elevenLabsKeyInput = ""
                                    }
                                }
                                .font(.caption)
                            }

                            Text("录音结束后上传云端转写，支持自定义词汇。到 elevenlabs.io 获取 API Key")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                    }
                }
            } header: {
                Label("语音识别", systemImage: "waveform")
            }

            // Smart Vocabulary
            Section {
                // Stats bar
                HStack(spacing: 12) {
                    Label("\(vocabEntries.count) 个词", systemImage: "textformat.abc")
                    let withMisheard = vocabEntries.filter { !$0.misheard.isEmpty }.count
                    if withMisheard > 0 {
                        Label("\(withMisheard) 条纠错映射", systemImage: "arrow.triangle.swap")
                    }
                    Spacer()
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                // Entry list
                if vocabEntries.isEmpty {
                    Text("词表为空，点击下方导入按钮从知识库导入词汇")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 8)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(vocabEntries) { entry in
                                VocabEntryRow(entry: entry) {
                                    removeEntry(entry)
                                }
                            }
                        }
                    }
                    .frame(height: 150)
                }

                // Add term
                HStack {
                    TextField("添加词汇…", text: $newTermInput)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { addNewTerm() }
                    Button("添加") { addNewTerm() }
                        .disabled(newTermInput.trimmingCharacters(in: .whitespaces).isEmpty)
                }

                // Actions
                HStack {
                    Button {
                        runVocabImport()
                    } label: {
                        Label("从知识库导入", systemImage: "square.and.arrow.down")
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.blue)

                    if !importStatus.isEmpty {
                        Text(importStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Button("恢复默认") {
                        resetVocabulary()
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            } header: {
                Label("智能词汇表", systemImage: "text.badge.star")
            }
        }
        .formStyle(.grouped)
        .padding()
        .onAppear {
            hasElevenLabsKey = KeychainService.shared.fetch(service: "elevenlabs-api-key") != nil
            checkLaunchAtLoginStatus()
            if customVocabulary.isEmpty {
                customVocabulary = DefaultVocabulary.terms
            }
            vocabEntries = VocabularyStore.shared.entries
        }
    }

    // MARK: - Vocabulary Actions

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
            let scriptPath = Bundle.main.resourcePath.map { _ in "" } ?? ""
            // Try bundled script first, then dev path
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

            // Reload vocabulary to pick up imports
            await MainActor.run {
                VocabularyStore.shared.load()
                vocabEntries = VocabularyStore.shared.entries
                importStatus = "已导入，共 \(vocabEntries.count) 个词"
            }
        }
    }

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

    private func checkLaunchAtLoginStatus() {
        launchAtLogin = SMAppService.mainApp.status == .enabled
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

    // Dynamic models
    @State private var fetchedModels: [(id: String, name: String)] = []
    @State private var isFetchingModels = false
    @State private var modelFetchError: String?

    /// Curated fallback models with descriptions
    private let fallbackModels: [String: [(id: String, name: String, desc: String)]] = [
        "groq": [
            ("moonshotai/kimi-k2-instruct", "Kimi K2", "56ms · 免费 · 推荐"),
            ("llama-3.3-70b-versatile", "Llama 3.3 70B", "72ms · 长文本备选"),
            ("qwen/qwen3-32b", "Qwen3 32B", "快速 · 中文优化"),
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
    ]

    private let providers: [(id: String, name: String, badge: String)] = [
        ("groq", "Groq", "推荐·免费·极速"),
        ("google", "Google", "免费·中速"),
        ("openrouter", "OpenRouter", "付费·全"),
    ]

    private static let keychainServices: [String: String] = [
        "openrouter": "openrouter-api-key",
        "google": "google-ai-api-key",
        "groq": "groq-api-key",
    ]

    private static let baseURLs: [String: String] = [
        "openrouter": "https://openrouter.ai/api/v1",
        "google": "https://generativelanguage.googleapis.com/v1beta/openai",
        "groq": "https://api.groq.com/openai/v1",
    ]

    private var keychainService: String {
        Self.keychainServices[selectedProvider] ?? "openrouter-api-key"
    }

    private var baseURL: String {
        Self.baseURLs[selectedProvider] ?? "https://openrouter.ai/api/v1"
    }

    /// Models to display: fetched if available, else fallback (mapped to id+name pairs)
    private var displayModels: [(id: String, name: String)] {
        if !fetchedModels.isEmpty { return fetchedModels }
        return (fallbackModels[selectedProvider] ?? []).map { (id: $0.id, name: $0.name) }
    }

    /// Fallback models for current provider (with descriptions)
    private var currentFallbacks: [(id: String, name: String, desc: String)] {
        fallbackModels[selectedProvider] ?? []
    }

    /// Whether we're showing fallback (curated) models with descriptions
    private var showingFallback: Bool { fetchedModels.isEmpty }

    // Binding that shows default prompt when custom is empty
    private var effectivePrompt: Binding<String> {
        Binding(
            get: { customSystemPrompt.isEmpty ? TextProcessor.defaultSystemPrompt : customSystemPrompt },
            set: { customSystemPrompt = $0 }
        )
    }

    private var providerHint: String {
        switch selectedProvider {
        case "groq": return "极速推理，免费额度充足。到 console.groq.com 获取 API Key"
        case "google": return "免费额度：15 RPM / 100万 tokens/天。到 aistudio.google.com 获取"
        case "openrouter": return "聚合多家模型，按量计费。到 openrouter.ai 获取 API Key"
        default: return ""
        }
    }

    var body: some View {
        Form {
            // Section 1: Toggle
            Section {
                Toggle("启用 AI 增强", isOn: $aiEnabled)
                Text("开启后，转写结果会经过 LLM 加标点、纠错、去口语化")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Label("AI 后处理", systemImage: "sparkles")
            }

            // Section 2: Provider + API Key + Model (merged)
            Section {
                // Provider picker (segmented)
                VStack(alignment: .leading, spacing: 6) {
                    Text("提供商")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Picker("提供商", selection: $selectedProvider) {
                        ForEach(providers, id: \.id) { p in
                            Text(p.name).tag(p.id)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    // Badge for selected provider
                    if let p = providers.first(where: { $0.id == selectedProvider }) {
                        Text(p.badge)
                            .font(.caption2)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(providerBadgeColor))
                    }
                }
                .onChange(of: selectedProvider) { _, newProvider in
                    hasStoredKey = KeychainService.shared.fetch(service: keychainService) != nil
                    testStatus = .idle
                    fetchedModels = loadCachedModels(for: newProvider)
                    // Only auto-select if current model doesn't belong to new provider's known models
                    let allKnown = (fallbackModels[newProvider] ?? []).map(\.id) + fetchedModels.map(\.id)
                    if !allKnown.contains(selectedModel), let firstModel = fallbackModels[newProvider]?.first {
                        selectedModel = firstModel.id
                    }
                    fetchModelsFromAPI()
                }

                // API Key
                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            SecureField("API Key", text: $apiKeyInput)
                                .textFieldStyle(.roundedBorder)
                            Button(hasStoredKey ? "更新" : "保存") {
                                saveAPIKey()
                            }
                            .disabled(apiKeyInput.isEmpty)
                        }

                        if hasStoredKey {
                            HStack(spacing: 4) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                                Text("API Key 已保存到 Keychain")
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("删除", role: .destructive) {
                                    deleteAPIKey()
                                }
                            }
                            .font(.caption)
                        }
                    }
                    .padding(.vertical, 2)
                }

                // Model picker
                if showingFallback {
                    // Rich picker with descriptions
                    VStack(alignment: .leading, spacing: 6) {
                        Text("模型")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        ForEach(currentFallbacks, id: \.id) { model in
                            ModelRow(
                                name: model.name,
                                desc: model.desc,
                                isSelected: selectedModel == model.id,
                                isRecommended: model.desc.contains("推荐")
                            )
                            .contentShape(Rectangle())
                            .onTapGesture { selectedModel = model.id }
                        }
                    }
                } else {
                    HStack {
                        Picker("模型", selection: $selectedModel) {
                            ForEach(displayModels, id: \.id) { model in
                                Text(model.name).tag(model.id)
                            }
                        }
                        if isFetchingModels {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                }

                // Refresh + Test in one row
                HStack {
                    if let error = modelFetchError {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    } else if !fetchedModels.isEmpty {
                        Text("已从 API 获取 \(fetchedModels.count) 个模型")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Button {
                        fetchModelsFromAPI()
                    } label: {
                        Label("刷新模型", systemImage: "arrow.clockwise")
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .disabled(isFetchingModels)

                    Divider()
                        .frame(height: 14)

                    Button {
                        testConnection()
                    } label: {
                        Label("测试连接", systemImage: "bolt.horizontal")
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .disabled(!hasStoredKey)
                }

                // Test status
                testStatusView

                // Provider hint
                Text(providerHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Label("提供商配置", systemImage: "server.rack")
            }

            // Section 3: System Prompt
            Section {
                TextEditor(text: effectivePrompt)
                    .font(.caption.monospaced())
                    .frame(height: 120)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
                    )

                HStack {
                    if customSystemPrompt.isEmpty {
                        Text("当前为默认提示词，可直接编辑修改")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("已自定义")
                            .font(.caption)
                            .foregroundStyle(.blue)
                    }
                    Spacer()
                    Button("恢复默认") {
                        customSystemPrompt = ""
                    }
                    .font(.caption)
                    .disabled(customSystemPrompt.isEmpty)
                }
            } header: {
                Label("提示词", systemImage: "text.bubble")
            }
        }
        .formStyle(.grouped)
        .padding()
        .onAppear {
            hasStoredKey = KeychainService.shared.fetch(service: keychainService) != nil
            fetchedModels = loadCachedModels(for: selectedProvider)
            fetchModelsFromAPI()
        }
    }

    private var providerBadgeColor: Color {
        switch selectedProvider {
        case "groq": return .green
        case "google": return .blue
        case "openrouter": return .orange
        default: return .secondary
        }
    }

    // MARK: - Model Fetching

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
            default:
                models = []
            }

            await MainActor.run {
                isFetchingModels = false
                if models.isEmpty {
                    // Keep cached models if available, only show error
                    if fetchedModels.isEmpty {
                        modelFetchError = "获取失败，使用推荐列表"
                    } else {
                        modelFetchError = "刷新失败，使用缓存列表"
                    }
                } else {
                    fetchedModels = models
                    saveCachedModels(models, for: selectedProvider)
                    modelFetchError = nil
                    // Don't force-reset user's selection — they may have chosen
                    // a model from fallback list that's not in API list
                }
            }
        }
    }

    /// Fetch from OpenAI-compatible /models endpoint (Groq)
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

    /// Fetch from OpenRouter /models endpoint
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

    /// Fetch from Google AI Studio /models endpoint
    private static func fetchGoogleModels(apiKey: String) async -> [(id: String, name: String)] {
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models?key=\(apiKey)&pageSize=100") else { return [] }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return [] }

            struct GoogleResponse: Decodable {
                struct Model: Decodable {
                    let name: String          // "models/gemini-2.0-flash"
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

    // MARK: - Model List Cache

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

    /// Make model IDs more readable
    private static func prettifyModelName(_ id: String) -> String {
        let modelPart: String
        if let slashIdx = id.lastIndex(of: "/") {
            let provider = String(id[id.startIndex..<slashIdx])
            modelPart = String(id[id.index(after: slashIdx)...])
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

    // MARK: - Test / Key Management

    @ViewBuilder
    private var testStatusView: some View {
        switch testStatus {
        case .idle:
            EmptyView()
        case .testing:
            HStack(spacing: 4) {
                ProgressView()
                    .controlSize(.small)
                Text("测试中…")
                    .font(.caption)
            }
        case .success:
            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text("连接成功")
                    .font(.caption)
                    .foregroundStyle(.green)
            }
        case .failure(let msg):
            HStack(spacing: 4) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.red)
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }
        }
    }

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

    private enum TestStatus {
        case idle, testing, success, failure(String)
    }
}

// MARK: - Model Row (rich display with descriptions)

private struct ModelRow: View {
    let name: String
    let desc: String
    let isSelected: Bool
    let isRecommended: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(isSelected ? .blue : .secondary)
                .font(.body)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    if isRecommended {
                        Image(systemName: "bolt.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                    Text(name)
                        .font(.callout)
                        .fontWeight(isSelected ? .medium : .regular)
                }
                Text(desc)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Spacer()
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 8)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isSelected ? Color.accentColor.opacity(0.08) : Color.clear)
        )
    }
}

// MARK: - Vocabulary Entry Row

private struct VocabEntryRow: View {
    let entry: VocabularyEntry
    let onDelete: () -> Void

    private var sourceBadge: (text: String, color: Color) {
        switch entry.source {
        case "auto": return ("自动", .orange)
        case "import": return ("导入", .blue)
        default: return ("默认", .secondary)
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(entry.term)
                .font(.callout)
                .fontWeight(.medium)

            // Source badge
            Text(sourceBadge.text)
                .font(.caption2)
                .foregroundStyle(.white)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Capsule().fill(sourceBadge.color))

            // Misheard variants
            if !entry.misheard.isEmpty {
                ForEach(entry.misheard, id: \.self) { variant in
                    Text(variant)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(
                            RoundedRectangle(cornerRadius: 3)
                                .stroke(Color.red.opacity(0.3), lineWidth: 1)
                        )
                }
            }

            // Hit count
            if entry.hitCount > 0 {
                Text("\(entry.hitCount)x")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            Spacer()

            Button(role: .destructive) {
                onDelete()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.tertiary)
                    .font(.caption)
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 2)
        .padding(.horizontal, 4)
    }
}

// MARK: - Permissions Settings

private struct PermissionsSettingsView: View {
    @ObservedObject var viewModel: AppViewModel

    var body: some View {
        Form {
            Section {
                permissionRow(
                    "麦克风",
                    icon: "mic",
                    granted: viewModel.permissions.microphoneGranted
                ) {
                    Task { await viewModel.permissions.requestMicrophone() }
                }

                permissionRow(
                    "语音识别",
                    icon: "waveform",
                    granted: viewModel.permissions.speechGranted
                ) {
                    Task { await viewModel.permissions.requestSpeech() }
                }

                permissionRow(
                    "辅助功能",
                    icon: "hand.raised",
                    granted: viewModel.permissions.accessibilityGranted
                ) {
                    viewModel.permissions.openAccessibilitySettings()
                }
            } header: {
                Label("权限状态", systemImage: "lock.shield")
            }

            Section {
                Button("刷新权限状态") {
                    viewModel.permissions.checkAll()
                }
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    private func permissionRow(_ title: String, icon: String, granted: Bool, action: @escaping () -> Void) -> some View {
        HStack {
            Label(title, systemImage: icon)
            Spacer()
            if granted {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text("已授权")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Button("授权") { action() }
            }
        }
    }
}
