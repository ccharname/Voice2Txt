import Cocoa
import Carbon.HIToolbox

@MainActor
final class TextInserter {
    private static let pasteDelay: UInt64 = 300_000_000 // 300ms

    func insert(_ text: String) async throws {
        let pasteboard = NSPasteboard.general
        // Save current clipboard
        let previousContents = pasteboard.pasteboardItems?.compactMap { item -> NSPasteboardItem? in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) {
                    copy.setData(data, forType: type)
                }
            }
            return copy
        }

        // Set our text
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)

        // Simulate Cmd+V
        try simulatePaste()

        // Wait for paste to complete
        try await Task.sleep(nanoseconds: Self.pasteDelay)

        // Restore previous clipboard
        pasteboard.clearContents()
        if let items = previousContents, !items.isEmpty {
            pasteboard.writeObjects(items)
        }
    }

    private func simulatePaste() throws {
        // Virtual key code for 'V' is 9
        let vKeyCode: CGKeyCode = 9

        guard let keyDown = CGEvent(keyboardEventSource: nil, virtualKey: vKeyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: nil, virtualKey: vKeyCode, keyDown: false)
        else {
            throw TextInserterError.eventCreationFailed
        }

        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand

        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
    }
}

enum TextInserterError: LocalizedError {
    case eventCreationFailed

    var errorDescription: String? {
        switch self {
        case .eventCreationFailed: return "无法创建键盘事件（请检查辅助功能权限）"
        }
    }
}
