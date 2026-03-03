import Cocoa
import Carbon.HIToolbox
import KeyboardShortcuts

extension KeyboardShortcuts.Name {
    static let pushToTalk = Self("pushToTalk", default: .init(.v, modifiers: [.control, .shift]))
}

@MainActor
final class HotkeyManager {
    var onKeyDown: (() -> Void)?
    var onKeyUp: (() -> Void)?

    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var isKeyDown = false

    // Right Command key code
    private let rightCmdKeyCode: UInt16 = 54

    var isRegistered: Bool { globalMonitor != nil }

    /// Returns true if monitor was created successfully.
    @discardableResult
    func register() -> Bool {
        if globalMonitor != nil {
            NSLog("[HotkeyManager] already registered, skipping")
            return true
        }

        guard AXIsProcessTrusted() else {
            NSLog("[HotkeyManager] ERROR: Accessibility not granted, cannot register global monitor")
            return false
        }

        NSLog("[HotkeyManager] registering NSEvent global monitor (Right Cmd push-to-talk)…")

        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.handleFlagsChanged(event)
        }

        // Also monitor when our own app is frontmost
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.handleFlagsChanged(event)
            return event
        }

        // Register backup shortcut (tap-style: keyDown → start, keyUp → stop)
        KeyboardShortcuts.onKeyDown(for: .pushToTalk) { [weak self] in
            self?.onKeyDown?()
        }
        KeyboardShortcuts.onKeyUp(for: .pushToTalk) { [weak self] in
            self?.onKeyUp?()
        }

        if globalMonitor != nil {
            NSLog("[HotkeyManager] NSEvent global monitor registered successfully")
            return true
        } else {
            NSLog("[HotkeyManager] ERROR: Failed to create global monitor")
            return false
        }
    }

    private func handleFlagsChanged(_ event: NSEvent) {
        guard event.keyCode == rightCmdKeyCode else { return }

        let cmdPressed = event.modifierFlags.contains(.command)

        if cmdPressed && !isKeyDown {
            isKeyDown = true
            NSLog("[HotkeyManager] keyDown Right Cmd")
            onKeyDown?()
        } else if !cmdPressed && isKeyDown {
            isKeyDown = false
            NSLog("[HotkeyManager] keyUp Right Cmd")
            onKeyUp?()
        }
    }

    func unregister() {
        if let monitor = globalMonitor {
            NSEvent.removeMonitor(monitor)
            globalMonitor = nil
        }
        if let monitor = localMonitor {
            NSEvent.removeMonitor(monitor)
            localMonitor = nil
        }
        isKeyDown = false
        KeyboardShortcuts.disable(.pushToTalk)
        NSLog("[HotkeyManager] unregistered")
    }
}
