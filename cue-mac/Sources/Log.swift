import Foundation

/// One line per capture in `~/.config/cue/cue-mac.log`. It holds lengths and app ids, never the selected text.
enum CueLog {
    private static let queue = DispatchQueue(label: "cue.log")
    private static let url = URL(fileURLWithPath: NSHomeDirectory() + "/.config/cue/cue-mac.log")

    static func write(_ line: String) {
        queue.async {
            let stamp = ISO8601DateFormatter().string(from: Date())
            let data = Data("\(stamp) \(line)\n".utf8)
            let fm = FileManager.default
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 200_000 {
                try? fm.removeItem(at: url)   // keep it small
            }
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile(); h.write(data); try? h.close()
            } else {
                try? data.write(to: url)
            }
        }
    }
}
