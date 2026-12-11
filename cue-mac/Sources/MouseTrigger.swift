import AppKit

/// Watches global mouse events. Only an Option-modified drag or double-click triggers a lookup.
/// Everything else is ignored: this class only observes, it never changes or consumes events.
@MainActor
final class MouseTrigger {
    var enabled = true
    /// Called on the main thread, after the capture delay, with the mouse-up location.
    var onTrigger: ((CGPoint, Int) -> Void)?
    /// Called for every left mouse down, with its location.
    var onMouseDown: ((CGPoint) -> Void)?
    var onEscape: (() -> Void)?

    private var monitors: [Any] = []
    private var optionActive = false
    private var downLocation = CGPoint.zero
    private var moved = false
    private var clipboardAtDown = 0

    func start() {
        let mouse = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] e in
            MainActor.assumeIsolated { self?.handle(e) }
        }
        // Esc needs Accessibility. A global monitor can watch a key but not consume it.
        let key = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] e in
            if e.keyCode == 53 { MainActor.assumeIsolated { self?.onEscape?() } }
        }
        monitors = [mouse, key].compactMap { $0 }
    }

    private func handle(_ e: NSEvent) {
        switch e.type {
        case .leftMouseDown:
            downLocation = NSEvent.mouseLocation
            moved = false
            optionActive = enabled && e.modifierFlags.contains(.option)
            clipboardAtDown = NSPasteboard.general.changeCount
            onMouseDown?(downLocation)
        case .leftMouseDragged:
            guard optionActive else { return }
            let p = NSEvent.mouseLocation
            if hypot(p.x - downLocation.x, p.y - downLocation.y) > Limits.dragThreshold { moved = true }
        case .leftMouseUp:
            let wasActive = optionActive
            optionActive = false
            guard wasActive, moved || e.clickCount == 2 else { return }
            let point = NSEvent.mouseLocation
            let baseline = clipboardAtDown
            // Let the app finish updating its selection first.
            DispatchQueue.main.asyncAfter(deadline: .now() + Limits.captureDelay) { [weak self] in
                self?.onTrigger?(point, baseline)
            }
        default:
            break
        }
    }
}
