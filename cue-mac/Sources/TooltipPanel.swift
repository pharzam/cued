import AppKit
import Combine
import SwiftUI

/// A floating panel that never takes focus from the app under it.
final class TooltipPanel: NSPanel {
    var onEscape: (() -> Void)?

    // Needed so the provider menu and buttons work. The app still does not become active.
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) { onEscape?() }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onEscape?() } else { super.keyDown(with: event) }
    }
}

/// Buttons react to the first click even though the panel is not key.
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
final class TooltipController {
    let model: TooltipModel
    private let panel: TooltipPanel
    private let hosting: NSHostingView<TooltipView>
    private var anchor = CGPoint.zero
    private var sub: AnyCancellable?

    var isVisible: Bool { panel.isVisible }
    var frame: CGRect { panel.frame }

    init(client: CuedClient) {
        model = TooltipModel(client: client)
        panel = TooltipPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 120),
                             styleMask: [.nonactivatingPanel, .hudWindow],
                             backing: .buffered, defer: false)
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.appearance = NSAppearance(named: .vibrantDark)

        let effect = NSVisualEffectView()
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 12
        effect.layer?.masksToBounds = true

        hosting = FirstMouseHostingView(rootView: TooltipView(model: model))
        hosting.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: effect.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
        ])
        panel.contentView = effect

        model.onClose = { [weak self] in self?.hide() }
        panel.onEscape = { [weak self] in self?.hide() }
        // The model changes first, the view updates after. Fit the panel on the next turn.
        sub = model.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.fit() }
        }
    }

    func show(term: String, window: String, sourceApp: String, at point: CGPoint) {
        anchor = point
        model.start(term: term, window: window, sourceApp: sourceApp)
        fit()
        panel.orderFrontRegardless()   // never makeKey: the app below keeps focus
        DispatchQueue.main.async { [weak self] in self?.fit() }
    }

    func hide() {
        model.cancelAll()
        panel.orderOut(nil)
    }

    private func fit() {
        hosting.layoutSubtreeIfNeeded()
        var size = hosting.fittingSize
        guard size.width > 0, size.height > 0 else { return }
        size.width = 380
        let screen = NSScreen.screens.first { $0.frame.contains(anchor) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let p = panelPlacement(anchor: anchor, size: size, visible: visible)
        let target = CGRect(origin: p.origin, size: size)
        if panel.frame != target { panel.setFrame(target, display: true) }
    }
}
