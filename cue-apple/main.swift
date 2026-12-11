// cue-apple: run one prompt through Apple's on-device model (FoundationModels).
//
//   echo "<prompt>" | cue-apple
//
// stdin  : the prompt. If it holds the cued prompt shape (rules, then a block that starts with
//          <source_app> or <target_term>), the rules become the session instructions.
// stdout : the model's raw answer. cued reads the first JSON object from it.
// stderr : the reason, when it cannot answer. Exit code is not 0 then.
import Foundation
import FoundationModels

func fail(_ message: String, code: Int32) -> Never {
    FileHandle.standardError.write(Data("cue-apple: \(message)\n".utf8))
    exit(code)
}

/// Split cued's "rules + data" prompt. The data block starts at the first of these tags.
func splitPrompt(_ text: String) -> (instructions: String?, prompt: String) {
    let markers = ["\n\n<source_app>", "\n\n<target_term>"]
    let cut = markers.compactMap { text.range(of: $0)?.lowerBound }.min()
    guard let cut else { return (nil, text) }
    let rules = String(text[..<cut]).trimmingCharacters(in: .whitespacesAndNewlines)
    let data = String(text[cut...]).trimmingCharacters(in: .whitespacesAndNewlines)
    return (rules.isEmpty ? nil : rules, data)
}

let input = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
    .trimmingCharacters(in: .whitespacesAndNewlines)
guard !input.isEmpty else { fail("empty prompt on stdin", code: 64) }

let model = SystemLanguageModel.default
switch model.availability {
case .available:
    break
case .unavailable(let reason):
    fail("Apple Intelligence is not available (\(reason)). Turn it on in System Settings, or pick another model.", code: 2)
}

let (instructions, prompt) = splitPrompt(input)
let session = instructions.map { LanguageModelSession(model: model, instructions: $0) }
    ?? LanguageModelSession(model: model)

var options = GenerationOptions()
options.temperature = 0.1
options.maximumResponseTokens = 500

do {
    let answer = try await session.respond(to: prompt, options: options)
    print(answer.content)
} catch let error as LanguageModelSession.GenerationError {
    fail("the model refused or failed: \(error.localizedDescription)", code: 1)
} catch {
    fail("\(error.localizedDescription)", code: 1)
}
