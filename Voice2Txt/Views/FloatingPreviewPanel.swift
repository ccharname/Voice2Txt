import Cocoa
import SwiftUI

/// A floating semi-transparent panel that shows real-time transcription near the cursor.
final class FloatingPreviewPanel: NSPanel {
    private let hostingView: NSHostingView<FloatingPreviewContent>
    private let contentModel = FloatingPreviewModel()

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        let content = FloatingPreviewContent(model: contentModel)
        hostingView = NSHostingView(rootView: content)

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 60),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )

        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isMovableByWindowBackground = false
        animationBehavior = .utilityWindow

        contentView = hostingView
    }

    // MARK: - Public API

    func showNearCursor() {
        let cursorPos = CursorLocator.cursorScreenPosition()

        // Position: below and slightly right of cursor
        let panelWidth: CGFloat = 360
        let offset = NSPoint(x: 4, y: -8)

        var origin = NSPoint(
            x: cursorPos.x + offset.x,
            y: cursorPos.y + offset.y - 60  // below cursor
        )

        // Keep on screen
        if let screen = NSScreen.main {
            let screenFrame = screen.visibleFrame
            if origin.x + panelWidth > screenFrame.maxX {
                origin.x = screenFrame.maxX - panelWidth - 8
            }
            if origin.x < screenFrame.minX {
                origin.x = screenFrame.minX + 8
            }
            if origin.y < screenFrame.minY {
                origin.y = cursorPos.y + 20  // flip above cursor
            }
        }

        setFrameOrigin(origin)
        contentModel.reset()
        orderFrontRegardless()

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.15
            animator().alphaValue = 1.0
        }
    }

    func dismiss() {
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.12
            animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            self?.orderOut(nil)
            self?.contentModel.reset()
        })
    }

    func updatePartialText(_ text: String) {
        contentModel.partialText = text
        contentModel.phase = .transcribing
        resizeToFit()
    }

    func updateEnhancedText(_ text: String) {
        contentModel.enhancedText = text
        contentModel.phase = .enhancing
        resizeToFit()
    }

    func updateDuration(_ duration: TimeInterval) {
        contentModel.duration = duration
    }

    func showFinalizing() {
        contentModel.phase = .finalizing
    }

    private func resizeToFit() {
        let intrinsic = hostingView.intrinsicContentSize
        let width: CGFloat = 360
        let height = max(44, min(intrinsic.height + 8, 200))
        let origin = frame.origin
        setFrame(NSRect(x: origin.x, y: origin.y, width: width, height: height), display: true, animate: false)
    }
}

// MARK: - Model

enum PreviewPhase {
    case transcribing   // gray text — ASR partial results
    case enhancing      // normal color — LLM streaming
    case finalizing     // brief flash before dismiss
}

@Observable
final class FloatingPreviewModel {
    var partialText: String = ""
    var enhancedText: String = ""
    var duration: TimeInterval = 0
    var phase: PreviewPhase = .transcribing

    var displayText: String {
        switch phase {
        case .transcribing: return partialText
        case .enhancing, .finalizing: return enhancedText.isEmpty ? partialText : enhancedText
        }
    }

    func reset() {
        partialText = ""
        enhancedText = ""
        duration = 0
        phase = .transcribing
    }
}

// MARK: - SwiftUI Content

private struct FloatingPreviewContent: View {
    @Bindable var model: FloatingPreviewModel

    var body: some View {
        HStack(spacing: 8) {
            // Phase indicator
            phaseIndicator
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 2) {
                if !model.displayText.isEmpty {
                    Text(model.displayText)
                        .font(.system(size: 13))
                        .foregroundStyle(textColor)
                        .lineLimit(5)
                        .animation(.easeInOut(duration: 0.1), value: model.displayText)
                } else {
                    Text("正在聆听…")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }

                if model.phase == .transcribing && model.duration > 0 {
                    Text(formattedDuration(model.duration))
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(minWidth: 200, maxWidth: 360, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(.ultraThinMaterial)
                .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
        )
    }

    private var textColor: Color {
        switch model.phase {
        case .transcribing: return .secondary
        case .enhancing: return .primary
        case .finalizing: return .primary
        }
    }

    @ViewBuilder
    private var phaseIndicator: some View {
        switch model.phase {
        case .transcribing:
            Circle().fill(.red.opacity(0.8))
        case .enhancing:
            Circle().fill(.purple.opacity(0.8))
        case .finalizing:
            Circle().fill(.green.opacity(0.8))
        }
    }

    private func formattedDuration(_ t: TimeInterval) -> String {
        let minutes = Int(t) / 60
        let seconds = Int(t) % 60
        let tenths = Int((t - Double(Int(t))) * 10)
        return String(format: "%d:%02d.%d", minutes, seconds, tenths)
    }
}
