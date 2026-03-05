import Cocoa

final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let currentVocabularyVersion = 3

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Register defaults so settings work even before Settings is opened
        UserDefaults.standard.register(defaults: [
            "asrEngine": "local",
            "recognitionLocale": "zh-Hans",
            "aiProvider": "groq",
            "aiModel": "llama-3.3-70b-versatile",
            "customVocabulary": DefaultVocabulary.terms,
        ])

        // Migrate vocabulary for existing users (register(defaults:) doesn't overwrite)
        migrateVocabularyIfNeeded()

        // Initialize structured vocabulary (loads vocabulary.json, merges imports, migrates legacy)
        VocabularyStore.shared.load()

        // Background: analyze correction logs and promote recurring patterns
        Task.detached(priority: .utility) {
            CorrectionLogger.shared.analyzeAndPromote()
        }

        // Pre-warm Keychain cache to avoid repeated auth prompts
        KeychainService.shared.warmUp(services: [
            "openrouter-api-key",
            "google-ai-api-key",
            "groq-api-key",
            "elevenlabs-api-key",
        ])
    }

    private func migrateVocabularyIfNeeded() {
        let defaults = UserDefaults.standard
        let storedVersion = defaults.integer(forKey: "vocabularyVersion")
        if storedVersion < Self.currentVocabularyVersion {
            defaults.set(DefaultVocabulary.terms, forKey: "customVocabulary")
            defaults.set(Self.currentVocabularyVersion, forKey: "vocabularyVersion")
        }
    }
}

enum DefaultVocabulary {
    static let terms = """
        ChatGPT
        GPT
        Gemini
        Claude
        Anthropic
        OpenAI
        Python
        JavaScript
        TypeScript
        Swift
        Xcode
        Node.js
        React
        Vue
        Docker
        Kubernetes
        GitHub
        VS Code
        macOS
        iOS
        iPhone
        iPad
        API
        JSON
        YAML
        URL
        HTTP
        WiFi
        Bluetooth
        LLM
        RAG
        """
        .components(separatedBy: .newlines)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
        .joined(separator: "\n")
}
