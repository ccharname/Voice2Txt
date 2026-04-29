import SwiftUI

struct MenuBarView: View {
    @ObservedObject var viewModel: AppViewModel
    @Environment(\.openSettings) private var openSettings
    @State private var copiedIndex: Int? = nil  // nil=none, -1=lastTranscription, 0+=history index

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // App title bar
            HStack {
                Text("Voice2Txt")
                    .font(.headline)
                    .fontWeight(.semibold)
                Spacer()
                Text("v\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0")")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 8)

            Divider()
                .padding(.horizontal, 12)

            // Status card
            statusCard
                .padding(.horizontal, 12)
                .padding(.vertical, 10)

            Divider()
                .padding(.horizontal, 12)

            // Permissions warning
            if !viewModel.permissions.allGranted {
                permissionWarning
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)

                Divider()
                    .padding(.horizontal, 12)
            }

            // Content area
            if !viewModel.lastTranscription.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    // Last transcription
                    VStack(alignment: .leading, spacing: 4) {
                        Text("最近转写")
                            .font(.caption2)
                            .fontWeight(.medium)
                            .foregroundStyle(.secondary)
                            .textCase(.uppercase)
                        Text(viewModel.lastTranscription)
                            .font(.callout)
                            .lineLimit(4)
                            .textSelection(.enabled)
                    }
                    .overlay(alignment: .trailing) {
                        if copiedIndex == -1 {
                            Text("已复制")
                                .font(.caption2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.ultraThinMaterial, in: Capsule())
                                .transition(.opacity)
                        }
                    }
                    .onTapGesture { copyAndFlash(viewModel.lastTranscription, index: -1) }

                    // History
                    if viewModel.recentTranscriptions.count > 1 {
                        Divider()

                        VStack(alignment: .leading, spacing: 3) {
                            Text("历史")
                                .font(.caption2)
                                .fontWeight(.medium)
                                .foregroundStyle(.secondary)
                                .textCase(.uppercase)

                            ForEach(Array(viewModel.recentTranscriptions.dropFirst().prefix(4).enumerated()), id: \.offset) { index, text in
                                HStack(alignment: .top, spacing: 6) {
                                    Text("\(index + 1)")
                                        .font(.caption2)
                                        .fontWeight(.medium)
                                        .foregroundStyle(.quaternary)
                                        .frame(width: 14, alignment: .trailing)
                                    Text(text)
                                        .font(.caption)
                                        .lineLimit(1)
                                        .foregroundStyle(.tertiary)
                                    Spacer()
                                    if copiedIndex == index {
                                        Text("已复制")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .transition(.opacity)
                                    }
                                }
                                .contentShape(Rectangle())
                                .onTapGesture { copyAndFlash(text, index: index) }
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                Divider()
                    .padding(.horizontal, 12)
            }

            // Bottom action bar
            HStack {
                Button {
                    SettingsWindowHelper.open(using: openSettings)
                } label: {
                    Label("设置…", systemImage: "gear")
                        .font(.callout)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.primary)

                Spacer()

                Button(role: .destructive) {
                    NSApplication.shared.terminate(nil)
                } label: {
                    Text("退出")
                        .font(.callout)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .disabled(viewModel.state.isBusy)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .shadow(color: .black.opacity(0.04), radius: 1, y: -1)
            )
        }
        .frame(width: 320)
        .onAppear {
            viewModel.permissions.checkAll()
        }
    }

    // MARK: - Status Card

    private var statusCard: some View {
        HStack(spacing: 10) {
            // Animated status indicator
            ZStack {
                if viewModel.state.isRecording || viewModel.state == .enhancing {
                    Circle()
                        .fill(statusColor.opacity(0.2))
                        .frame(width: 28, height: 28)
                        .modifier(PulseModifier())
                }

                Circle()
                    .fill(statusColor)
                    .frame(width: 10, height: 10)
                    .shadow(color: statusColor.opacity(viewModel.state.isRecording ? 0.6 : 0), radius: 4)
            }
            .frame(width: 28, height: 28)

            Image(systemName: viewModel.state.iconName)
                .font(.title3)
                .foregroundStyle(statusColor)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 1) {
                Text(viewModel.state.statusText)
                    .font(.headline)

                if viewModel.state.isRecording {
                    Text(formattedDuration(viewModel.recordingDuration))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                } else if viewModel.state == .idle {
                    Text("按住快捷键开始说话")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            Spacer()
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(statusColor.opacity(0.06))
        )
    }

    // MARK: - Copy

    private func copyAndFlash(_ text: String, index: Int) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        withAnimation { copiedIndex = index }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            withAnimation { if copiedIndex == index { copiedIndex = nil } }
        }
    }

    // MARK: - Formatting

    private func formattedDuration(_ t: TimeInterval) -> String {
        let minutes = Int(t) / 60
        let seconds = Int(t) % 60
        let tenths = Int((t - Double(Int(t))) * 10)
        return String(format: "%d:%02d.%d", minutes, seconds, tenths)
    }

    // MARK: - Colors

    private var statusColor: Color {
        switch viewModel.state {
        case .idle: return .secondary
        case .recording: return .red
        case .processing: return .orange
        case .enhancing: return .purple
        case .inserting: return .blue
        case .error: return .red
        }
    }

    // MARK: - Permission Warning

    private var permissionWarning: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("需要权限", systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .fontWeight(.medium)
                .foregroundStyle(.orange)

            VStack(alignment: .leading, spacing: 4) {
                if !viewModel.permissions.microphoneGranted {
                    Label("麦克风", systemImage: "mic.slash")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if !viewModel.permissions.speechGranted {
                    Label("语音识别", systemImage: "waveform.slash")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if !viewModel.permissions.accessibilityGranted {
                    HStack {
                        Label("辅助功能", systemImage: "hand.raised.slash")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("打开设置") {
                            viewModel.permissions.openAccessibilitySettings()
                        }
                        .font(.caption2)
                        .controlSize(.small)
                    }
                }
            }
        }
    }
}

// MARK: - Settings Window Helper

/// Manages activation policy so Settings window stays in front.
/// MenuBarExtra apps use .accessory policy which prevents windows from coming to front.
/// We switch to .regular when Settings opens and back to .accessory when it closes.
///
/// On macOS 14+ we drive the open via SwiftUI's `@Environment(\.openSettings)` action —
/// the legacy `NSApp.sendAction(Selector("showSettingsWindow:"), …)` path is unreliable
/// when the MenuBarExtra popover is keyWindow because the responder chain rooted there
/// doesn't expose the SwiftUI Settings handler.
enum SettingsWindowHelper {
    private static var observer: NSObjectProtocol?

    static func open(using openSettings: OpenSettingsAction) {
        NSApp.setActivationPolicy(.regular)
        openSettings()
        // Activate after openSettings so the new window becomes key, not the popover.
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
        }

        // Watch for settings window closing → revert to accessory (hide Dock icon)
        observer.map { NotificationCenter.default.removeObserver($0) }
        observer = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: nil,
            queue: .main
        ) { notification in
            guard let window = notification.object as? NSWindow,
                  window.title.contains("Settings") || window.title.contains("设置")
                    || (window.identifier?.rawValue.contains("Settings") ?? false)
            else { return }
            NSApp.setActivationPolicy(.accessory)
            if let obs = observer {
                NotificationCenter.default.removeObserver(obs)
                observer = nil
            }
        }
    }
}

// MARK: - Pulse Animation

private struct PulseModifier: ViewModifier {
    @State private var isPulsing = false

    func body(content: Content) -> some View {
        content
            .scaleEffect(isPulsing ? 1.3 : 1.0)
            .opacity(isPulsing ? 0.0 : 1.0)
            .animation(.easeInOut(duration: 1.0).repeatForever(autoreverses: false), value: isPulsing)
            .onAppear { isPulsing = true }
    }
}
