import Cocoa
import ApplicationServices

enum CursorLocator {
    /// Returns the screen position of the currently focused text cursor.
    /// Falls back to mouse location if AX query fails.
    static func cursorScreenPosition() -> NSPoint {
        if let axPosition = axCursorPosition() {
            return axPosition
        }
        return NSEvent.mouseLocation
    }

    private static func axCursorPosition() -> NSPoint? {
        guard AXIsProcessTrusted() else { return nil }

        let systemWide = AXUIElementCreateSystemWide()
        var focusedElement: AnyObject?
        let focusResult = AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedElement)
        guard focusResult == .success, let element = focusedElement else { return nil }

        // Try to get insertion point position from text field
        var selectedRange: AnyObject?
        let rangeResult = AXUIElementCopyAttributeValue(element as! AXUIElement, kAXSelectedTextRangeAttribute as CFString, &selectedRange)
        guard rangeResult == .success, let range = selectedRange else { return nil }

        var bounds: AnyObject?
        let boundsResult = AXUIElementCopyParameterizedAttributeValue(
            element as! AXUIElement,
            kAXBoundsForRangeParameterizedAttribute as CFString,
            range,
            &bounds
        )

        if boundsResult == .success, let boundsValue = bounds {
            var rect = CGRect.zero
            if AXValueGetValue(boundsValue as! AXValue, .cgRect, &rect) {
                // AX coordinates: origin at top-left of main screen
                // Convert to NSPoint at bottom of cursor rect
                let screenHeight = NSScreen.main?.frame.height ?? 1080
                let point = NSPoint(x: rect.origin.x, y: screenHeight - rect.origin.y - rect.height)
                return point
            }
        }

        return nil
    }
}
