import Cocoa
import Carbon.HIToolbox
import ApplicationServices

private let tiLogDateFormatter = ISO8601DateFormatter()

private func tiLog(_ msg: String) {
    NSLog("[TextInserter] %@", msg)
    let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Voice2Txt", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent("debug.log")
    let timestamp = tiLogDateFormatter.string(from: Date())
    let line = "[\(timestamp)] [TI] \(msg)\n"
    if let data = line.data(using: .utf8) {
        if FileManager.default.fileExists(atPath: url.path) {
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(data)
                handle.closeFile()
            }
        } else {
            try? data.write(to: url)
        }
    }
}

@MainActor
final class TextInserter {
    private static let pasteDelay: UInt64 = 300_000_000 // 300ms

    /// Shared CGEvent source for consistent event generation
    private let eventSource: CGEventSource? = CGEventSource(stateID: .hidSystemState)

    /// Serial background queue for the per-keystroke CGEventPost loop. Keeps the
    /// CGEvent post + usleep pacing off main thread during AI streaming chunks.
    /// `.sync` from main is safe (different queues, no recursion).
    private let typingQueue = DispatchQueue(label: "voice2txt.text-inserter.typing", qos: .userInteractive)

    /// Saved clipboard contents during streaming
    private var savedClipboard: [NSPasteboardItem]?

    // MARK: - Streaming state

    /// Text from completed ASR segments — committed, no longer subject to revision.
    /// Stays at cursor; we only delete it during final replacement or cancellation.
    private(set) var committedText: String = ""

    /// Current segment's text inserted at cursor during streaming (can be revised by ASR).
    private var streamedText: String = ""

    /// Previous ASR text for delta comparison (may differ from streamedText due to ASR revisions).
    private var lastASRText: String = ""

    // MARK: - Streaming lifecycle

    /// Call at recording start. Saves clipboard.
    func beginStreaming() {
        let pasteboard = NSPasteboard.general
        savedClipboard = pasteboard.pasteboardItems?.compactMap { item -> NSPasteboardItem? in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) {
                    copy.setData(data, forType: type)
                }
            }
            return copy
        }
        streamedText = ""
        committedText = ""
        lastASRText = ""
        tiLog("beginStreaming: clipboard saved")
    }

    /// Commit current streamed text as finalized segment.
    /// Called when ASR resets (segment boundary). The committed text stays at cursor.
    /// - Parameter resetASR: true for ASR reset (new segment has fresh text),
    ///   false for pause/maxDuration (ASR text continues, must not re-paste).
    func commitStreamedText(resetASR: Bool = true) {
        committedText += streamedText
        streamedText = ""
        if resetASR {
            lastASRText = ""
        }
        tiLog("commitStreamedText: committed \(committedText.count) chars total, resetASR=\(resetASR)")
    }

    /// Update streaming text — APPEND ONLY, never backspace during streaming.
    /// Compares ASR-to-ASR (not cursor-to-ASR) to reliably detect new content
    /// even when ASR revises earlier characters (e.g., homophone corrections).
    /// Final replaceStreamedText() corrects everything at the end.
    ///
    /// When committedText is non-empty (after a pause/maxDuration boundary with resetASR=false),
    /// ASR continues accumulating from the start — newText includes committed content.
    /// We strip the committed prefix before diffing to avoid re-typing committed characters.
    func streamUpdate(_ newText: String) {
        if lastASRText == newText { return } // no change

        let oldASR = lastASRText
        lastASRText = newText  // Always track latest ASR text

        // When committedText exists and ASR wasn't reset, newText includes committed content.
        // Strip it so we only diff the NEW segment portion.
        let effectiveNew: String
        let effectiveOld: String
        if !committedText.isEmpty {
            // After commitStreamedText(resetASR: true), lastASRText is cleared and
            // ASR starts fresh on a new segment. The first partials of the new
            // segment are SHORTER than committedText and don't share its prefix —
            // treat them as new-segment content from offset 0, not as ASR trims.
            if oldASR.isEmpty && !newText.hasPrefix(committedText) {
                effectiveNew = newText
                effectiveOld = ""
            } else if newText.hasPrefix(committedText) {
                // Pause/maxDuration boundary: ASR keeps prefix, only the suffix is new.
                effectiveNew = String(newText.dropFirst(committedText.count))
                effectiveOld = oldASR.count > committedText.count
                    ? String(oldASR.dropFirst(committedText.count))
                    : ""
            } else if newText.count > committedText.count {
                // ASR revised committed portion — use committed length as split point.
                effectiveNew = String(newText.dropFirst(committedText.count))
                effectiveOld = oldASR.count > committedText.count
                    ? String(oldASR.dropFirst(committedText.count))
                    : ""
            } else {
                // newText is shorter than committed (ASR trimmed) — nothing new to type.
                tiLog("streamUpdate(committed-trim): \(newText.count) < committed \(committedText.count)")
                return
            }
        } else {
            effectiveNew = newText
            effectiveOld = oldASR
        }

        if effectiveNew == effectiveOld { return }

        if effectiveNew.hasPrefix(effectiveOld) {
            // Pure append — most common case
            let suffix = String(effectiveNew.dropFirst(effectiveOld.count))
            if !suffix.isEmpty {
                typeText(suffix)
                streamedText += suffix
                tiLog("streamUpdate(append): +\(suffix.count) \"\(suffix)\"")
            }
        } else if effectiveNew.count > effectiveOld.count {
            // ASR revised earlier text but also grew — type net new chars from end
            let delta = effectiveNew.count - effectiveOld.count
            let suffix = String(effectiveNew.suffix(delta))
            typeText(suffix)
            streamedText += suffix
            tiLog("streamUpdate(delta): +\(delta) \"\(suffix)\"")
        } else {
            // Pure revision (same length or shorter) — no new content to show
            tiLog("streamUpdate(revision): \(effectiveOld.count)→\(effectiveNew.count)")
        }
    }

    /// End streaming. Returns total char count at cursor (committed + current segment).
    func endStreaming() -> Int {
        let count = committedText.count + streamedText.count
        tiLog("endStreaming: \(count) chars (committed=\(committedText.count) streamed=\(streamedText.count))")
        return count
    }

    /// Replace ALL text at cursor (committed + streamed) with final text.
    func replaceStreamedText(with finalText: String) {
        let totalCount = committedText.count + streamedText.count
        if totalCount > 0 {
            sendBackspaces(count: totalCount)
            usleep(UInt32(min(totalCount, 100)) * 3000 + 20_000)
        }
        if !finalText.isEmpty {
            clipboardPaste(finalText)
        }
        streamedText = finalText
        committedText = ""
        tiLog("replaceStreamedText: deleted \(totalCount), pasted \(finalText.count)")
    }

    /// Delete all text at cursor (committed + streamed). Used for short-press cancellation.
    func deleteStreamedText() {
        let totalCount = committedText.count + streamedText.count
        if totalCount > 0 {
            sendBackspaces(count: totalCount)
        }
        streamedText = ""
        committedText = ""
        tiLog("deleteStreamedText: \(totalCount) chars")
    }

    /// Erase streamed text immediately to make room for progressive AI output.
    /// Call once before the first `typeAIChunk` call.
    func eraseForAIStreaming() {
        let totalCount = committedText.count + streamedText.count
        if totalCount > 0 {
            sendBackspaces(count: totalCount)
            usleep(UInt32(min(totalCount, 100)) * 3000 + 20_000)
        }
        streamedText = ""
        committedText = ""
        tiLog("eraseForAIStreaming: \(totalCount) chars")
    }

    /// Snapshot of what is currently visible at the cursor (committed prefix +
    /// the in-flight streamed segment). Used by the AI streaming flow to seed
    /// `typed` so the AI's first chunk only types the *delta* — avoiding the
    /// jarring full-erase-then-rewrite when raw ASR text is replaced by the
    /// LLM's polished version.
    func snapshotOnScreen() -> String {
        return committedText + streamedText
    }

    /// Reconcile the in-memory bookkeeping after AI streaming has finished
    /// typing into the cursor directly (no replace step). Treats everything as
    /// `streamedText` so a subsequent `replaceStreamedText` / `restoreClipboard`
    /// works correctly.
    func reconcileAfterAIStreaming(_ finalTyped: String) {
        committedText = ""
        streamedText = finalTyped
        tiLog("reconcileAfterAIStreaming: \(finalTyped.count) chars")
    }

    /// Type a cumulative AI output chunk to cursor, computing the delta from `typed`.
    /// If the chunk doesn't extend `typed` (e.g. timeout fallback), backtracks and retypes.
    /// - Parameters:
    ///   - cumulative: Full AI text generated so far (each call grows or replaces).
    ///   - typed: Inout tracker of what has already been typed to cursor.
    func typeAIChunk(cumulative: String, typed: inout String) {
        if cumulative.hasPrefix(typed) {
            // Pure append: just type the new suffix.
            let delta = String(cumulative.dropFirst(typed.count))
            if !delta.isEmpty { typeText(delta) }
        } else {
            // Revision: AI changed something — find the longest common prefix
            // and only backspace+retype the diverging suffix. Cuts visual jitter
            // dramatically when AI only adjusts the tail or inserts mid-text.
            var lcp = 0
            for (a, b) in zip(typed, cumulative) {
                if a == b { lcp += 1 } else { break }
            }
            let toBackspace = typed.count - lcp
            if toBackspace > 0 {
                sendBackspaces(count: toBackspace)
                usleep(UInt32(min(toBackspace, 100)) * 3000 + 20_000)
            }
            let suffix = String(cumulative.dropFirst(lcp))
            if !suffix.isEmpty { typeText(suffix) }
        }
        typed = cumulative
    }

    /// Restore clipboard (call at end of recording session).
    func restoreClipboard() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if let items = savedClipboard, !items.isEmpty {
            pasteboard.writeObjects(items)
        }
        savedClipboard = nil
    }

    // MARK: - Batch insert (non-streaming: clipboard + Cmd+V with save/restore)

    func insert(_ text: String) async throws {
        let pasteboard = NSPasteboard.general
        let previousContents = pasteboard.pasteboardItems?.compactMap { item -> NSPasteboardItem? in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) {
                    copy.setData(data, forType: type)
                }
            }
            return copy
        }

        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        simulatePaste()
        try await Task.sleep(nanoseconds: Self.pasteDelay)

        pasteboard.clearContents()
        if let items = previousContents, !items.isEmpty {
            pasteboard.writeObjects(items)
        }
    }

    // MARK: - Low-level operations

    /// Send N backspace keystrokes via CGEvent.
    /// CGEvent posting + usleep loop runs on a private serial queue (sync) so the
    /// main thread isn't taken out by per-keystroke pacing during AI streaming.
    /// `typeText` and `sendBackspaces` touch only CGEvent + the immutable
    /// `eventSource` — no UI state — so off-main execution is safe.
    private func sendBackspaces(count: Int) {
        guard count > 0 else { return }
        typingQueue.sync {
            let backspaceKeyCode: CGKeyCode = 51
            for _ in 0..<count {
                guard let keyDown = CGEvent(keyboardEventSource: eventSource, virtualKey: backspaceKeyCode, keyDown: true),
                      let keyUp = CGEvent(keyboardEventSource: eventSource, virtualKey: backspaceKeyCode, keyDown: false)
                else { return }
                keyDown.post(tap: .cgSessionEventTap)
                keyUp.post(tap: .cgSessionEventTap)
                usleep(2000) // 2ms per keystroke (research: 2-4ms safe)
            }
        }
    }

    /// Type text directly via CGEvent unicode string — no clipboard needed.
    /// More reliable than clipboard paste for streaming: eliminates silent paste failures
    /// that cause streamedText overcount → too many backspaces → eating previous text.
    /// See `sendBackspaces` for off-main thread rationale.
    private func typeText(_ text: String) {
        let utf16 = Array(text.utf16)
        guard !utf16.isEmpty else { return }
        typingQueue.sync {
            let chunkSize = 20  // CGEvent limit: 20 UniChar per event
            for i in stride(from: 0, to: utf16.count, by: chunkSize) {
                let end = min(i + chunkSize, utf16.count)
                var chunk = Array(utf16[i..<end])
                // Use nil source to avoid inheriting modifier keys from hardware state
                // (hidSystemState + virtualKey 0 ('a') + user holding Cmd = Cmd+A = Select All)
                guard let keyDown = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
                      let keyUp = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false)
                else { continue }
                keyDown.flags = []  // Explicitly clear all modifiers
                keyUp.flags = []
                keyDown.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
                keyUp.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
                keyDown.post(tap: .cgSessionEventTap)
                keyUp.post(tap: .cgSessionEventTap)
                usleep(5000)  // 5ms per event for target app to process
            }
        }
    }

    /// Paste text via clipboard + Cmd+V.
    private func clipboardPaste(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        simulatePaste()
        usleep(80_000) // 80ms for paste to register
    }

    private func simulatePaste() {
        let vKeyCode: CGKeyCode = 9
        guard let keyDown = CGEvent(keyboardEventSource: eventSource, virtualKey: vKeyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: eventSource, virtualKey: vKeyCode, keyDown: false)
        else { return }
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
