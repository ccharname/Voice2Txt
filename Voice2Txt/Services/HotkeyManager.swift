import Cocoa
import Carbon.HIToolbox
import KeyboardShortcuts

extension KeyboardShortcuts.Name {
    static let pushToTalk = Self("pushToTalk", default: .init(.v, modifiers: [.control, .shift]))
}

/// HotkeyManager-local logger. NSLog goes to system log only; we also write to
/// the Voice2Txt debug.log so the user can `tail` one file to see hotkey events
/// alongside ASR events.
private func hotkeyLog(_ msg: String) {
    NSLog("[HotkeyManager] %@", msg)
    let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Voice2Txt", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent("debug.log")
    let line = "[\(ISO8601DateFormatter().string(from: Date()))] [HK] \(msg)\n"
    if let data = line.data(using: .utf8) {
        if FileManager.default.fileExists(atPath: url.path) {
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile(); h.write(data); h.closeFile()
            }
        } else {
            try? data.write(to: url)
        }
    }
}

@MainActor
final class HotkeyManager {
    var onKeyDown: (() -> Void)?
    var onKeyUp: (() -> Void)?

    /// CGEventTap is installed at headInsertEventTap on the session-level tap.
    /// This sees flagsChanged events BEFORE input-method servers / system shortcuts
    /// like "Select previous input source" can consume them — `addGlobalMonitorForEvents`
    /// runs further downstream and silently drops events when the foreground app
    /// or an IME server already swallowed them.
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    /// Carbon virtual key code for Right Command. NSEvent uses the same value (54 / 0x36).
    private let rightCmdKeyCode: Int64 = 54

    /// Carbon virtual key code for the Fn/Globe key (kVK_Function = 63). On Macs where
    /// Right Cmd has been remapped via `hidutil` to Apple's vendor-defined Globe usage
    /// (0xFF00000003), the OS reports the press as a Globe/Fn flag change instead of a
    /// Command modifier — so we accept either trigger and the physical key keeps
    /// working as push-to-talk regardless of the remap.
    private let fnKeyCode: Int64 = 63

    private var isKeyDown = false
    private var fnFlagWasOn = false

    var isRegistered: Bool { eventTap != nil }

    /// Returns true if event tap was created successfully.
    @discardableResult
    func register() -> Bool {
        if eventTap != nil {
            hotkeyLog("already registered, skipping")
            return true
        }

        guard AXIsProcessTrusted() else {
            hotkeyLog("ERROR: Accessibility not granted, cannot install event tap")
            return false
        }

        hotkeyLog("installing CGEventTap (Right Cmd push-to-talk, listen-only)")

        let mask = CGEventMask(1 << CGEventType.flagsChanged.rawValue)
        let userInfo = Unmanaged.passUnretained(self).toOpaque()

        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let mgr = Unmanaged<HotkeyManager>.fromOpaque(refcon).takeUnretainedValue()

            // Re-enable tap if the system disabled it (timeout / user input idle).
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let tap = mgr.eventTap {
                    CGEvent.tapEnable(tap: tap, enable: true)
                }
                return Unmanaged.passUnretained(event)
            }

            // Hop to main actor; we don't consume the event so order doesn't matter.
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let flags = event.flags
            DispatchQueue.main.async {
                mgr.handleFlagsChanged(keyCode: keyCode, flags: flags)
            }
            return Unmanaged.passUnretained(event)
        }

        // .defaultTap (not .listenOnly): on recent macOS the listen-only mode on
        // cgSessionEventTap silently delivers no events. We use defaultTap and
        // return the unmodified event from the callback — same observability,
        // no event consumption.
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: userInfo
        ) else {
            hotkeyLog("ERROR: CGEvent.tapCreate returned nil — accessibility permission may be missing")
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        eventTap = tap
        runLoopSource = source

        // Register backup shortcut (tap-style: keyDown → start, keyUp → stop)
        KeyboardShortcuts.onKeyDown(for: .pushToTalk) { [weak self] in
            self?.onKeyDown?()
        }
        KeyboardShortcuts.onKeyUp(for: .pushToTalk) { [weak self] in
            self?.onKeyUp?()
        }

        hotkeyLog("CGEventTap installed successfully")
        return true
    }

    private func handleFlagsChanged(keyCode: Int64, flags: CGEventFlags) {
        // Trace only the keys we care about so unrelated modifiers (left Shift,
        // left Cmd, etc.) don't flood the log. Right Cmd = 54, Globe/Fn = 63.
        if keyCode == rightCmdKeyCode || keyCode == fnKeyCode {
            hotkeyLog("flagsChanged kc=\(keyCode) flags=0x\(String(flags.rawValue, radix: 16)) cmd=\(flags.contains(.maskCommand)) fn=\(flags.contains(.maskSecondaryFn))")
        }

        // Path 1: physical Right Command (no hidutil remap) — keyCode 54 + Cmd flag.
        if keyCode == rightCmdKeyCode {
            let cmdPressed = flags.contains(.maskCommand)
            if cmdPressed && !isKeyDown {
                isKeyDown = true
                fnFlagWasOn = false
                hotkeyLog("keyDown Right Cmd (kc=\(keyCode))")
                onKeyDown?()
            } else if !cmdPressed && isKeyDown && !fnFlagWasOn {
                isKeyDown = false
                hotkeyLog("keyUp Right Cmd")
                onKeyUp?()
            }
            return
        }

        // Path 2: Right Cmd was remapped to Globe/Fn via hidutil. The OS now reports
        // the physical press as a Fn flag change with keyCode 63. We track the Fn
        // bit edge so we don't conflict with the laptop's built-in Fn key (which
        // also uses this code) — in practice both are fine to treat as push-to-talk.
        if keyCode == fnKeyCode {
            let fnPressed = flags.contains(.maskSecondaryFn)
            if fnPressed && !isKeyDown {
                isKeyDown = true
                fnFlagWasOn = true
                hotkeyLog("keyDown Globe/Fn (kc=\(keyCode))")
                onKeyDown?()
            } else if !fnPressed && isKeyDown && fnFlagWasOn {
                isKeyDown = false
                fnFlagWasOn = false
                hotkeyLog("keyUp Globe/Fn")
                onKeyUp?()
            }
        }
    }

    func unregister() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            eventTap = nil
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .commonModes)
            runLoopSource = nil
        }
        isKeyDown = false
        KeyboardShortcuts.disable(.pushToTalk)
        hotkeyLog("unregistered")
    }
}
