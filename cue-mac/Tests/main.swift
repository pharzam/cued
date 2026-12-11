// Headless checks for the pure logic. Run: ./build.sh test
import Foundation
import CoreGraphics

var failures = 0
func check(_ ok: @autoclosure () -> Bool, _ name: String, line: Int = #line) {
    if ok() { print("ok   \(name)") } else { print("FAIL \(name) (line \(line))"); failures += 1 }
}

// --- decoding: real output captured from cued + devin_cli ---
let real = #"{"provider_used":"devin_cli","definition":"Idempotent یعنی اجرای چندباره‌ی یک عملیات همان نتیجه‌ی یک‌بار اجرا را داشته باشد. در PUT، اگر retry انجام شود، وضعیت نهایی resource تغییرِ اضافی نمی‌کند.","fa_translation":"توان‌همانی","tr_translation":"tekrar uygulandığında aynı sonucu veren","follow_up_terms":["PUT","retry","resource"]}"#
let r = try! JSONDecoder().decode(ExplainResult.self, from: Data(real.utf8))
check(r.providerUsed == "devin_cli" && r.followUpTerms == ["PUT", "retry", "resource"], "decode explain result")
let tj = #"{"provider_used":"default","lang":"tr","translation":"Bir işlem, tekrarlandığında aynı sonucu veriyorsa idempotenttir."}"#
check((try! JSONDecoder().decode(TranslateResult.self, from: Data(tj.utf8))).translation.contains("ğ"), "decode translate result keeps Turkish letters")

let cfgJSON = #"{"listen":"127.0.0.1:47321","active_provider":"fast_cloud","providers":{"devin_cli":{"type":"cli","command":"devin"},"local_or_openai":{"type":"openai_compat","base_url":"x"},"fast_cloud":{"type":"gemini","model":"m"}}}"#
let c = try! JSONDecoder().decode(CuedConfig.self, from: Data(cfgJSON.utf8))
check(c.activeProvider == "fast_cloud", "decode config active provider")
check(Set(c.providerNames) == ["devin_cli", "local_or_openai", "fast_cloud"], "decode config keeps snake_case provider names")
check(orderedProviders(c.providerNames) == ["fast_cloud", "local_or_openai", "devin_cli"], "provider order (known names first)")
check(orderedProviders(["zeta", "fast_cloud", "alpha", "default"]) == ["default", "fast_cloud", "alpha", "zeta"], "default first, unknown providers sorted after known")

let detailJSON = #"{"provider_used":"default","definition":"A longer one.","follow_up_terms":["retry"]}"#
let dr = try! JSONDecoder().decode(DetailResult.self, from: Data(detailJSON.utf8))
check(dr.definition == "A longer one." && dr.followUpTerms == ["retry"], "decode detail result (no translations)")

// --- RTL ---
let fa = rtlText(r.definition)
check(fa.unicodeScalars.first == "\u{200F}", "RTL text starts with RLM even when the text starts in English")
check(rtlText(fa) == fa, "RLM is not added twice")

// --- selection trimming ---
check(trimmedSelection("  \n ") == nil && trimmedSelection(nil) == nil, "empty selection is ignored")
check(trimmedSelection("  word\n") == "word", "selection is trimmed")

// --- context window (UTF-16 ranges) ---
let text = "First line.\nThe quick brown fox jumps over the lazy dog. Idempotent PUT is safe to retry. Another sentence follows here.\nLast line."
let ns = text as NSString
let sel = ns.range(of: "PUT")
let w = contextWindow(in: text, selection: sel)
check(w == "The quick brown fox jumps over the lazy dog. Idempotent PUT is safe to retry. Another sentence follows here.", "window is the paragraph")
check(contextWindow(in: text, selection: NSRange(location: 9999, length: 1)) == "", "bad range gives empty window")

// emoji before the selection: UTF-16 offsets must stay correct
let emoji = "😀😀 Use the idempotent method here."
let es = (emoji as NSString).range(of: "idempotent")
check(contextWindow(in: emoji, selection: es) == emoji, "window with emoji (surrogate pairs)")

// long paragraph: cut near the radius, at a sentence edge, never mid-surrogate
var long = ""
for i in 0..<60 { long += "Sentence number \(i) talks about things. " }
long += "The target PUT word is here. "
for i in 0..<60 { long += "Trailing sentence \(i) goes on. " }
let ls = (long as NSString).range(of: "PUT")
let lw = contextWindow(in: long, selection: ls)
check(lw.contains("PUT") && lw.count < 1200, "long paragraph is cut (\(lw.count) chars)")
check(lw.hasPrefix("Sentence") || lw.hasPrefix("The") || lw.hasPrefix("Trailing"), "long window starts at a sentence edge")
check(lw.hasSuffix("."), "long window ends at a sentence edge")

// huge document is sliced, not scanned whole
let huge = String(repeating: "word ", count: 400_000) + "NEEDLE here. " + String(repeating: "word ", count: 400_000)
let hs = (huge as NSString).range(of: "NEEDLE")
let t0 = Date()
let hw = contextWindow(in: huge, selection: hs)
check(hw.contains("NEEDLE") && Date().timeIntervalSince(t0) < 0.5, "huge document window is fast")

check(utf16Range(of: "fox", in: text, near: 0).map { ns.substring(with: $0) == "fox" } ?? false, "utf16Range finds text")

// --- panel placement ---
let screen = CGRect(x: 0, y: 25, width: 1440, height: 875)
let size = CGSize(width: 380, height: 200)
let p1 = panelPlacement(anchor: CGPoint(x: 700, y: 500), size: size, visible: screen)
check(p1.below && p1.origin.y + size.height < 500 && p1.origin.x == 510, "placed below, centered")
let p2 = panelPlacement(anchor: CGPoint(x: 700, y: 100), size: size, visible: screen)
check(!p2.below && p2.origin.y > 100, "flips above when no room below")
let p3 = panelPlacement(anchor: CGPoint(x: 1430, y: 500), size: size, visible: screen)
check(p3.origin.x + size.width <= screen.maxX, "clamped at the right edge")
let p4 = panelPlacement(anchor: CGPoint(x: 5, y: 500), size: size, visible: screen)
check(p4.origin.x >= screen.minX, "clamped at the left edge")
let second = CGRect(x: -1920, y: 0, width: 1920, height: 1055)
let p5 = panelPlacement(anchor: CGPoint(x: -1000, y: 1050), size: size, visible: second)
check(p5.origin.y + size.height <= second.maxY && second.contains(CGRect(origin: p5.origin, size: size)), "fits inside a monitor with negative coordinates")

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
