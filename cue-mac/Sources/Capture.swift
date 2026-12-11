import AppKit
import ApplicationServices

/// Reads the current selection. Call from a background thread: AX calls and the
/// clipboard fallback can block.
enum Capture {
    enum Outcome {
        case selection(CapturedSelection)
        case empty
        case tooLong
    }

    static func capture() -> Outcome {
        let app = NSWorkspace.shared.frontmostApplication
        let sourceApp = app?.localizedName ?? ""

        var window = ""
        var raw: String?
        if AXIsProcessTrusted(), let ax = axSelection(pid: app?.processIdentifier) {
            raw = ax.text
            window = ax.window
        }
        if trimmedSelection(raw) == nil, AXIsProcessTrusted() {
            raw = clipboardSelection()
        }
        guard let text = trimmedSelection(raw) else { return .empty }
        if text.count > Limits.maxSelection { return .tooLong }
        return .selection(CapturedSelection(text: text, window: window.isEmpty ? text : window, sourceApp: sourceApp))
    }

    // MARK: Accessibility

    private static var primedPIDs = Set<pid_t>()

    private static func axSelection(pid: pid_t?) -> (text: String, window: String)? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.25)

        var element = focusedElement(in: system)
        if element == nil, let pid {
            // Chromium and Electron build their AX tree only on request.
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 0.25)
            if !primedPIDs.contains(pid) {
                primedPIDs.insert(pid)
                AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                Thread.sleep(forTimeInterval: 0.05)
            }
            element = focusedElement(in: appEl)
        }
        guard let el = element else { return nil }
        AXUIElementSetMessagingTimeout(el, 0.25)

        guard let text = copyString(el, kAXSelectedTextAttribute), trimmedSelection(text) != nil else { return nil }
        if text.count > Limits.maxSelection { return (text, "") }

        var window = ""
        if let value = copyString(el, kAXValueAttribute) {
            var range: NSRange?
            var ref: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, &ref) == .success,
               let ref, CFGetTypeID(ref) == AXValueGetTypeID() {
                var cf = CFRange()
                if AXValueGetValue(ref as! AXValue, .cfRange, &cf) { range = NSRange(location: cf.location, length: cf.length) }
            }
            let ns = value as NSString
            if let r = range, NSMaxRange(r) <= ns.length, ns.substring(with: r) == text {
                window = contextWindow(in: value, selection: r)
            } else if let r = utf16Range(of: text, in: value, near: range?.location ?? 0) {
                window = contextWindow(in: value, selection: r)
            }
        }
        return (text, window)
    }

    private static func focusedElement(in parent: AXUIElement) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(parent, kAXFocusedUIElementAttribute as CFString, &ref) == .success,
              let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return (ref as! AXUIElement)
    }

    private static func copyString(_ el: AXUIElement, _ attr: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success else { return nil }
        return ref as? String
    }

    // MARK: Clipboard fallback

    private typealias Snapshot = [[(NSPasteboard.PasteboardType, Data)]]

    /// Press Cmd+C, read the clipboard, put the old clipboard back.
    /// If the clipboard did not change, there was no selection and nothing needs restoring.
    private static func clipboardSelection() -> String? {
        let pb = NSPasteboard.general
        let before = pb.changeCount
        let snapshot: Snapshot = (pb.pasteboardItems ?? []).map { item in
            item.types.compactMap { t in item.data(forType: t).map { (t, $0) } }
        }

        postCommandC()

        let deadline = Date().addingTimeInterval(0.35)
        while pb.changeCount == before, Date() < deadline { Thread.sleep(forTimeInterval: 0.015) }
        guard pb.changeCount != before else { return nil }
        let text = pb.string(forType: .string)

        pb.clearContents()
        let items = snapshot.compactMap { entries -> NSPasteboardItem? in
            guard !entries.isEmpty else { return nil }
            let item = NSPasteboardItem()
            for (t, d) in entries { item.setData(d, forType: t) }
            return item
        }
        if !items.isEmpty { pb.writeObjects(items) }
        return text
    }

    private static func postCommandC() {
        // Private source: the physical Option key (often still down) is not mixed in.
        let src = CGEventSource(stateID: .privateState)
        let cKey: CGKeyCode = 8
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: cKey, keyDown: down)
            e?.flags = .maskCommand
            e?.post(tap: .cghidEventTap)
        }
    }
}
