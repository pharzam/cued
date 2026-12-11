// Pure logic: no AppKit, so `build.sh test` can run it headless.
import Foundation
import CoreGraphics

enum Limits {
    static let maxSelection = 1000
    static let windowRadius = 500
    static let dragThreshold: CGFloat = 4
    static let captureDelay: TimeInterval = 0.075
}

struct CapturedSelection {
    var text: String
    var window: String
    var sourceApp: String
}

/// Trim. Return nil if empty. The caller checks the length limit.
func trimmedSelection(_ raw: String?) -> String? {
    guard let t = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
    return t
}

// MARK: - Context window

private let sentenceEnders = CharacterSet(charactersIn: ".!?؟。！？")

/// Text around a selection: the paragraph, cut to about `radius` UTF-16 units on each side,
/// then snapped to a sentence edge when the paragraph was cut. `selection` is a UTF-16 range (AX style).
func contextWindow(in text: String, selection: NSRange, radius: Int = Limits.windowRadius) -> String {
    var ns = text as NSString
    var sel = selection
    guard sel.location != NSNotFound, sel.location >= 0, NSMaxRange(sel) <= ns.length else { return "" }

    // Huge documents: look at a slice only.
    let pad = 4000
    if ns.length > pad * 2 + sel.length {
        let lo = max(0, sel.location - pad)
        let hi = min(ns.length, NSMaxRange(sel) + pad)
        ns = ns.substring(with: NSRange(location: lo, length: hi - lo)) as NSString
        sel.location -= lo
    }

    let para = ns.paragraphRange(for: sel)
    var start = max(para.location, sel.location - radius)
    var end = min(NSMaxRange(para), NSMaxRange(sel) + radius)

    func isBoundary(_ i: Int) -> Bool {
        guard let u = Unicode.Scalar(ns.character(at: i)), sentenceEnders.contains(u) else { return false }
        if i + 1 >= ns.length { return true }
        let next = ns.character(at: i + 1)
        return Unicode.Scalar(next).map { CharacterSet.whitespacesAndNewlines.contains($0) } ?? false
    }

    if start > para.location {
        var i = start
        while i < sel.location {
            if isBoundary(i) {
                var s = i + 1
                while s < sel.location, let u = Unicode.Scalar(ns.character(at: s)),
                      CharacterSet.whitespacesAndNewlines.contains(u) { s += 1 }
                start = s
                break
            }
            i += 1
        }
    }
    if end < NSMaxRange(para) {
        var i = end - 1
        while i >= NSMaxRange(sel) {
            if isBoundary(i) { end = i + 1; break }
            i -= 1
        }
    }

    start = ns.rangeOfComposedCharacterSequence(at: min(start, ns.length - 1)).location
    if end < ns.length { end = NSMaxRange(ns.rangeOfComposedCharacterSequence(at: max(0, end - 1))) }
    guard end > start else { return "" }
    return ns.substring(with: NSRange(location: start, length: end - start))
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Find where `needle` sits in `haystack` (UTF-16 range). Used if the AX range does not match the selected text.
func utf16Range(of needle: String, in haystack: String, near hint: Int) -> NSRange? {
    let ns = haystack as NSString
    var best: NSRange?
    var from = 0
    while from < ns.length {
        let r = ns.range(of: needle, options: [], range: NSRange(location: from, length: ns.length - from))
        if r.location == NSNotFound { break }
        if best == nil || abs(r.location - hint) < abs(best!.location - hint) { best = r }
        from = r.location + max(1, r.length)
    }
    return best
}

// MARK: - Panel position

struct PanelPlacement: Equatable {
    var origin: CGPoint
    var below: Bool
}

/// Cocoa screen coordinates (origin bottom-left). Prefer below the anchor, flip above if no room,
/// then clamp inside `visible`.
func panelPlacement(anchor: CGPoint, size: CGSize, visible: CGRect, gap: CGFloat = 14) -> PanelPlacement {
    var below = true
    var y = anchor.y - gap - size.height
    if y < visible.minY {
        below = false
        y = anchor.y + gap
    }
    y = min(max(y, visible.minY), max(visible.minY, visible.maxY - size.height))
    var x = anchor.x - size.width / 2
    x = min(max(x, visible.minX), max(visible.minX, visible.maxX - size.width))
    return PanelPlacement(origin: CGPoint(x: x, y: y), below: below)
}

// MARK: - Bidi

/// Persian text must get an RTL base direction even when it starts with an English word
/// ("Idempotent یعنی ..."). A leading RLM (U+200F) is a strong RTL mark and sets that.
func rtlText(_ s: String) -> String {
    s.hasPrefix("\u{200F}") ? s : "\u{200F}" + s
}

// MARK: - Providers

let preferredProviderOrder = ["default", "devin_flash", "devin_haiku", "devin_gemini", "apple_local", "fast_cloud", "local_or_openai"]

func orderedProviders(_ names: [String]) -> [String] {
    let known = preferredProviderOrder.filter(names.contains)
    return known + names.filter { !preferredProviderOrder.contains($0) }.sorted()
}
