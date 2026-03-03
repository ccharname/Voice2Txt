import Cocoa

final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let currentVocabularyVersion = 2

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Register defaults so vocabulary/settings work even before Settings is opened
        UserDefaults.standard.register(defaults: [
            "asrEngine": "local",
            "recognitionLocale": "zh-Hans",
            "aiProvider": "openrouter",
            "aiModel": "google/gemini-3-flash-preview",
            "customVocabulary": DefaultVocabulary.terms,
        ])

        // Migrate vocabulary for existing users (register(defaults:) doesn't overwrite)
        migrateVocabularyIfNeeded()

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
        Claude Code
        Claude Opus
        Claude Sonnet
        Gemini
        ChatGPT
        GPT
        DeepSeek
        Anthropic
        OpenRouter
        Groq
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
        Obsidian
        VS Code
        Ghostty
        tmux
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
        OKR
        KR
        MVP
        SOP
        首发展集团
        首发展
        软测中心
        智服平台
        转果果
        数字员工
        拨投联动
        中关村
        技术尽调
        知识产权
        数据治理
        数据底座
        元数据
        项目申报
        成果转化
        科技服务业
        向翔
        姚兰
        张姝娜
        蔡伟
        王威
        肜豪峰
        陈亚栋
        李金泽
        Hevy
        宝迈健身
        杠铃深蹲
        罗马尼亚硬拉
        引体向上
        侧平举
        哑铃卧推
        保加利亚分腿蹲
        坐姿划船
        高脚杯深蹲
        农夫行走
        绳索面拉
        RPE
        AMRAP
        肌酸
        ABC DUP
        珞石机器人
        卫蓝新能源
        清华大学
        科大讯飞
        知果
        智慧芽
        """
        .components(separatedBy: .newlines)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
        .joined(separator: "\n")
}
