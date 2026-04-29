# Voice2Txt

macOS 菜单栏语音转文字工具。按住右 ⌘ 说话，松开自动转写并插入光标处。

## 功能

- **Push-to-Talk** — 按住右 Command 键录音，松开即转写
- **三引擎 ASR** — sherpa-onnx（本地高精度）、Apple Speech（系统本地）或 ElevenLabs（云端高精度）
- **AI 文本润色** — 自动去口语杂质、加标点、纠同音错字（支持 OpenRouter / Google AI / Groq）
- **即插即用** — 转写结果自动粘贴到当前光标位置
- **自定义词汇表** — 提高专业术语识别准确率
- **多语言** — 中文、英文、日文、韩文
- **短按保护** — < 0.5s 的误触自动忽略
- **录音计时器** — 实时显示录音时长
- **声音反馈** — 开始/结束/错误有系统音效提示
- **历史记录** — 最近 10 条转写持久化保存，点击即复制

## 系统要求

- macOS 15.0+
- Apple Silicon (arm64)

## 权限

首次启动需授予：
- **麦克风** — 录音
- **语音识别** — 本地 ASR（使用 Apple Speech 时）
- **辅助功能** — 全局快捷键 + 模拟粘贴

## 构建

```bash
git clone https://github.com/ccharname/Voice2Txt.git
cd Voice2Txt

# 1. 安装预编译的 sherpa-onnx.xcframework（gitignore 体外，按 lock 拉取 + SHA256 校验）
./scripts/setup-deps.sh

# 2. 构建（Xcode plugin 兼容需要 -skipPackagePluginValidation）
xcodebuild -scheme Voice2Txt -configuration Release \
    -skipPackagePluginValidation build
```

构建依赖通过 `scripts/dependencies.lock` 锁定（version + URL + SHA256），
托管在 GitHub Release。升级时同时更新 lock 文件和 Release tag。

## sherpa-onnx 模型

使用 sherpa-onnx 引擎前需另外安装本地 ASR 模型（约 450MB，从 sherpa-onnx 上游 release 拉）：

```bash
./scripts/setup-models.sh
```

## 配置

在菜单栏点击 Voice2Txt 图标 → 设置：

| 设置项 | 说明 |
|--------|------|
| ASR 引擎 | sherpa-onnx（本地高精度）、Apple Speech（系统本地）或 ElevenLabs（需 API Key） |
| AI 润色 | 开关 + 选择 LLM 提供商和模型 |
| 识别语言 | 中文/英文/日文/韩文 |
| 自定义词汇 | 每行一个术语，提高识别准确率 |
| 系统提示词 | 自定义 AI 润色规则 |

## 技术栈

- Swift / SwiftUI
- AVAudioEngine（录音）
- sherpa-onnx（Paraformer 流式识别 + SenseVoice 离线精修）
- Apple Speech Framework（本地 ASR）
- ElevenLabs Scribe API（云端 ASR）
- OpenAI-compatible API（AI 润色）
- KeyboardShortcuts（快捷键框架）

## License

MIT
