import AVFoundation
import Speech
import Cocoa

@MainActor
final class PermissionManager: ObservableObject {
    @Published var microphoneGranted = false
    @Published var speechGranted = false
    @Published var accessibilityGranted = false

    /// Called once when accessibility transitions from denied → granted
    var onAccessibilityGranted: (() -> Void)?

    var allGranted: Bool {
        microphoneGranted && speechGranted && accessibilityGranted
    }

    func checkAll() {
        checkMicrophone()
        checkSpeech()
        checkAccessibility()
    }

    private var accessibilityTimer: Timer?

    func requestAll() async {
        await requestMicrophone()
        await requestSpeech()
        if !AXIsProcessTrusted() {
            promptAccessibility()
            startAccessibilityPolling()
        } else {
            accessibilityGranted = true
        }
    }

    /// 每 2 秒检查辅助功能状态，授权后自动停止并回调
    func startAccessibilityPolling() {
        accessibilityTimer?.invalidate()
        accessibilityTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] timer in
            Task { @MainActor [weak self] in
                guard let self else { timer.invalidate(); return }
                let trusted = AXIsProcessTrusted()
                if trusted && !self.accessibilityGranted {
                    self.accessibilityGranted = true
                    NSLog("[PermissionManager] Accessibility granted, firing callback")
                    self.onAccessibilityGranted?()
                    timer.invalidate()
                    self.accessibilityTimer = nil
                } else {
                    self.accessibilityGranted = trusted
                }
            }
        }
    }

    // MARK: - Microphone

    func checkMicrophone() {
        microphoneGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    func requestMicrophone() async {
        microphoneGranted = await AVCaptureDevice.requestAccess(for: .audio)
    }

    // MARK: - Speech Recognition

    func checkSpeech() {
        speechGranted = SFSpeechRecognizer.authorizationStatus() == .authorized
    }

    func requestSpeech() async {
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
        speechGranted = status == .authorized
    }

    // MARK: - Accessibility

    func checkAccessibility() {
        accessibilityGranted = AXIsProcessTrusted()
    }

    /// 使用 AXIsProcessTrustedWithOptions 弹出系统辅助功能引导
    func promptAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
        accessibilityGranted = AXIsProcessTrustedWithOptions(options)
    }

    func openAccessibilitySettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
    }
}
