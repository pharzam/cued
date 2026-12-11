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

    /// `clipboardBaseline` is the clipboard change count taken when the mouse went down.
    /// Terminals often copy the selection themselves (Alacritty `save_to_clipboard`, tmux).
    /// If the count moved, that copy is the selection and we do not need to press Cmd+C.
    static func capture(clipboardBaseline: Int?) -> Outcome {
        let app = NSWorkspace.shared.frontmostApplication
        let sourceApp = app?.localizedName ?? ""
        let trusted = AXIsProcessTrusted()

        var window = ""
        var raw: String?
        var path = "none"
        if trusted, let ax = axSelection(pid: app?.processIdentifier) {
            raw = ax.text
            window = ax.window
            path = "accessibility"
        }
        if trimmedSelection(raw) == nil, let base = clipboardBaseline, let copied = clipboardCopiedByApp(since: base) {
            raw = copied
            path = "app-copied"
        }
        if trimmedSelection(raw) == nil, trusted {
            waitForModifiersUp()
            if let copied = clipboardSelection() {
                raw = copied
                path = "cmd-c"
            }
        }
        let text = trimmedSelection(raw)
        CueLog.write("capture app=\(app?.bundleIdentifier ?? "?") trusted=\(trusted) path=\(path) length=\(text?.count ?? 0)")
        guard let text else { return .empty }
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

    /// Wait up to 0.25 s for the app to put the selection on the clipboard by itself.
    private static func clipboardCopiedByApp(since baseline: Int) -> String? {
        let pb = NSPasteboard.general
        let deadline = Date().addingTimeInterval(0.25)
        repeat {
            if pb.changeCount != baseline { return pb.string(forType: .string) }
            Thread.sleep(forTimeInterval: 0.02)
        } while Date() < deadline
        return nil
    }

    /// Cmd+C only works as copy if no other modifier is held. After Option+drag or Option+Shift+Space
    /// the user is usually still holding keys. Wait until they let go (at most 1.5 s).
    private static func waitForModifiersUp() {
        let held: CGEventFlags = [.maskAlternate, .maskShift, .maskControl, .maskCommand]
        let deadline = Date().addingTimeInterval(1.5)
        while !CGEventSource.flagsState(.combinedSessionState).intersection(held).isEmpty, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.015)
        }
    }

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
