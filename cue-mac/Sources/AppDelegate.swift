import AppKit
import Carbon.HIToolbox

// A Carbon hot key callback is a C function pointer. It cannot capture, so it goes through this global.
@MainActor private var hotKeyAction: (() -> Void)?

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let client = CuedClient()
    private lazy var tooltip = TooltipController(client: client)
    private let trigger = MouseTrigger()
    private var statusItem: NSStatusItem!
    private var toggleItem: NSMenuItem!
    private var accessItem: NSMenuItem!
    private let providerMenu = NSMenu()
    private var hotKeyRef: EventHotKeyRef?
    private var busy = false

    private static let enabledKey = "optionDragEnabled"

    func applicationDidFinishLaunching(_ note: Notification) {
        UserDefaults.standard.register(defaults: [Self.enabledKey: true])
        buildMenu()

        // Ask for Accessibility once. macOS shows its own dialog.
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)

        trigger.enabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
        trigger.onTrigger = { [weak self] p, baseline in
            CueLog.write("option-mouse trigger")
            self?.lookupSelection(at: p, clipboardBaseline: baseline) }
        trigger.onMouseDown = { [weak self] p in
            guard let self, tooltip.isVisible, !tooltip.frame.contains(p) else { return }
            tooltip.hide()
        }
        trigger.onEscape = { [weak self] in
            guard let self, tooltip.isVisible else { return }
            tooltip.hide()
        }
        trigger.start()

        registerHotKey()

        // Services menu: "Look Up with cue".
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()

        handleDebugArguments()
    }

    // MARK: lookup

    /// Read the selection on a background thread, then show the panel on the main thread.
    private func lookupSelection(at point: CGPoint, clipboardBaseline: Int? = nil) {
        guard !busy else { return }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome = Capture.capture(clipboardBaseline: clipboardBaseline)
            Task { @MainActor in
                guard let self else { return }
                self.busy = false
                if case .selection(let s) = outcome {
                    self.tooltip.show(term: s.text, window: s.window, sourceApp: s.sourceApp, at: point)
                }
            }
        }
    }

    /// Services entry point. The selector is `lookUpWithCue:userData:error:`.
    @objc func lookUpWithCue(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        guard let text = trimmedSelection(pboard.string(forType: .string)), text.count <= Limits.maxSelection else {
            error.pointee = "cue: select 1 to \(Limits.maxSelection) characters." as NSString
            return
        }
        let app = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
        let point = NSEvent.mouseLocation
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.tooltip.show(term: text, window: text, sourceApp: app, at: point) }
        }
    }

    // MARK: hot key (Option + Shift + Space)

    private func registerHotKey() {
        hotKeyAction = { [weak self] in
            CueLog.write("hotkey pressed")
            self?.lookupSelection(at: NSEvent.mouseLocation)
        }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { hotKeyAction?() } }
            return noErr
        }, 1, &spec, nil, nil)
        let id = EventHotKeyID(signature: OSType(0x6375_6521), id: 1)   // 'cue!'
        let status = RegisterEventHotKey(UInt32(kVK_Space), UInt32(optionKey | shiftKey), id,
                                         GetApplicationEventTarget(), 0, &hotKeyRef)
        if status != noErr { NSLog("cue: could not register Option+Shift+Space (status \(status))") }
    }

    // MARK: menu bar

    private func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "text.bubble", accessibilityDescription: "cue")

        let menu = NSMenu()
        menu.delegate = self

        toggleItem = NSMenuItem(title: "Option + Drag / Double-Click lookup", action: #selector(toggleTrigger), keyEquivalent: "")
        toggleItem.target = self
        toggleItem.state = UserDefaults.standard.bool(forKey: Self.enabledKey) ? .on : .off
        menu.addItem(toggleItem)

        let now = NSMenuItem(title: "Look Up Selection        ⌥⇧Space", action: #selector(lookupFromMenu), keyEquivalent: "")
        now.target = self
        menu.addItem(now)

        let providerItem = NSMenuItem(title: "Default model", action: nil, keyEquivalent: "")
        providerItem.submenu = providerMenu
        menu.addItem(providerItem)

        menu.addItem(.separator())
        accessItem = NSMenuItem(title: "", action: #selector(openAccessibilitySettings), keyEquivalent: "")
        accessItem.target = self
        menu.addItem(accessItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit cue", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
        refreshAccessibilityItem()
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshAccessibilityItem()
        if menu === statusItem.menu { refreshProviderMenu() }
    }

    /// List the providers `cued` knows. The active one has a check mark.
    private func refreshProviderMenu() {
        Task { @MainActor in
            providerMenu.removeAllItems()
            do {
                let cfg = try await client.config()
                for name in orderedProviders(cfg.providerNames) {
                    let item = NSMenuItem(title: name, action: #selector(pickProvider(_:)), keyEquivalent: "")
                    item.target = self
                    item.representedObject = name
                    item.state = name == cfg.activeProvider ? .on : .off
                    providerMenu.addItem(item)
                }
            } catch {
                let item = NSMenuItem(title: (error as? CuedError)?.message ?? "cued is not reachable", action: nil, keyEquivalent: "")
                item.isEnabled = false
                providerMenu.addItem(item)
            }
        }
    }

    /// Make this provider the default. It is saved in the config file, so it stays after a restart of cued.
    @objc private func pickProvider(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        Task { @MainActor in
            do { try await client.setProvider(name, persist: true) }
            catch { NSSound.beep(); NSLog("cue: could not set default model: \(error)") }
        }
    }

    private func refreshAccessibilityItem() {
        let ok = AXIsProcessTrusted()
        accessItem.title = ok ? "Accessibility: allowed ✓" : "Accessibility: NOT allowed — open Settings…"
        accessItem.isEnabled = !ok
    }

    @objc private func toggleTrigger() {
        trigger.enabled.toggle()
        toggleItem.state = trigger.enabled ? .on : .off
        UserDefaults.standard.set(trigger.enabled, forKey: Self.enabledKey)
    }

    @objc private func lookupFromMenu() {
        // The menu is closing. Wait a moment so the app under it is frontmost again.
        let p = NSEvent.mouseLocation
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.lookupSelection(at: p) }
    }

    @objc private func openAccessibilitySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    // MARK: debug

    /// `open cue-mac.app --args --lookup TERM [--window TEXT] [--at X,Y]` shows the panel with no mouse needed.
    private func handleDebugArguments() {
        let args = CommandLine.arguments
        func value(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        guard let term = value("--lookup") else { return }
        var point = NSEvent.mouseLocation
        if let at = value("--at")?.split(separator: ",").compactMap({ Double($0) }), at.count == 2 {
            point = CGPoint(x: at[0], y: at[1])
        }
        tooltip.show(term: term, window: value("--window") ?? term, sourceApp: "cue-debug", at: point)
    }
}
