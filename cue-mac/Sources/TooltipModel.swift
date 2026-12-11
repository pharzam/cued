import AppKit
import SwiftUI

enum Lang: String {
    case fa, tr
}

@MainActor
final class TooltipModel: ObservableObject {
    struct TranslationKey: Hashable {
        let lang: Lang
        let text: String
    }

    enum Translation {
        case loading(since: Date)
        case done(String)
        case failed(String)
    }

    struct Entry: Identifiable {
        enum State {
            case loading(since: Date)
            case result(ExplainResult)
            case failed(String)
        }
        enum Detail {
            case idle
            case loading(since: Date)
            case done(DetailResult)
            case failed(String)
        }
        let id = UUID()
        let term: String
        let window: String
        let sourceApp: String
        var state: State
        var detail: Detail = .idle
        var showDetail = false
        var translations: [TranslationKey: Translation] = [:]

        /// The description the user sees now: the short one, or the long one if shown.
        var shownDefinition: String? {
            guard case .result(let r) = state else { return nil }
            if showDetail, case .done(let d) = detail { return d.definition }
            return r.definition
        }

        var shownChips: [String] {
            guard case .result(let r) = state else { return [] }
            if showDetail, case .done(let d) = detail, !d.followUpTerms.isEmpty { return d.followUpTerms }
            return r.followUpTerms
        }
    }

    @Published var stack: [Entry] = []
    @Published var provider = ""
    @Published var providers: [String] = []
    /// nil = English only. Translation is fetched only when the user picks a language.
    @Published var lang: Lang?
    @Published var copied = false

    var onClose: (() -> Void)?
    var current: Entry? { stack.last }

    private let client: CuedClient
    private var tasks: [String: Task<Void, Never>] = [:]
    private var rootTask: Task<Void, Never>?
    private var copyTask: Task<Void, Never>?

    init(client: CuedClient) { self.client = client }

    /// The translation of the description that is shown now, in the chosen language.
    var currentTranslation: Translation? {
        guard let e = current, let lang, let text = e.shownDefinition else { return nil }
        return e.translations[TranslationKey(lang: lang, text: text)]
    }

    /// New lookup: drop the old stack and start fresh.
    func start(term: String, window: String, sourceApp: String) {
        cancelAll()
        lang = nil
        copied = false
        let entry = Entry(term: term, window: window, sourceApp: sourceApp, state: .loading(since: Date()))
        stack = [entry]
        rootTask = Task { [weak self] in
            guard let self else { return }
            do {
                let cfg = try await client.config()
                if Task.isCancelled { return }
                providers = orderedProviders(cfg.providerNames)
                provider = cfg.activeProvider
            } catch is CancellationError {
                return
            } catch {
                fail(entry.id, error)
                return
            }
            run(entry.id)
        }
    }

    /// Chip click: explain a follow-up term in place. The old entry stays on the stack.
    func push(_ term: String) {
        guard let cur = current, let text = cur.shownDefinition else { return }
        let entry = Entry(term: term, window: text, sourceApp: cur.sourceApp, state: .loading(since: Date()))
        stack.append(entry)
        run(entry.id)
    }

    func back() {
        guard stack.count > 1, let last = stack.popLast() else { return }
        cancel(prefix: last.id.uuidString)
        ensureTranslation()
    }

    /// "More detail": ask for the longer explanation.
    func loadDetail() {
        guard let entry = current, case .result = entry.state else { return }
        let id = entry.id
        update(id) { $0.detail = .loading(since: Date()); $0.showDetail = false }
        launch("\(id)|detail") { [self] in
            do {
                let d = try await client.detail(term: entry.term, window: entry.window, sourceApp: entry.sourceApp,
                                                provider: providerOverride)
                if Task.isCancelled { return }
                update(id) { $0.detail = .done(d); $0.showDetail = true }
                ensureTranslation()
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { update(id) { $0.detail = .failed(message(error)) } }
            }
        }
    }

    func toggleDetail() {
        guard let cur = current, case .done = cur.detail else { return }
        update(cur.id) { $0.showDetail.toggle() }
        ensureTranslation()
    }

    /// FA / TR button. A second click on the same language hides the translation.
    func selectLang(_ l: Lang) {
        lang = (lang == l) ? nil : l
        copied = false
        ensureTranslation()
    }

    func retryTranslation() {
        guard let cur = current, let lang, let text = cur.shownDefinition else { return }
        update(cur.id) { $0.translations[TranslationKey(lang: lang, text: text)] = nil }
        ensureTranslation()
    }

    func retry() {
        guard let cur = current else { return }
        update(cur.id) { $0.detail = .idle; $0.showDetail = false; $0.translations = [:] }
        setState(cur.id, .loading(since: Date()))
        run(cur.id)
    }

    func switchProvider(_ name: String) {
        guard name != provider else { return }
        provider = name
        // Keep the choice in `cued` for later lookups. Not written to the config file.
        Task { [client] in try? await client.setProvider(name) }
        retry()
    }

    func copyCurrent() {
        guard case .done(let text)? = currentTranslation else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        copied = true
        copyTask?.cancel()
        copyTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            if !Task.isCancelled { self?.copied = false }
        }
    }

    func cancelAll() {
        rootTask?.cancel()
        tasks.values.forEach { $0.cancel() }
        tasks.removeAll()
    }

    // MARK: private

    private var providerOverride: String? { provider.isEmpty ? nil : provider }

    private func message(_ error: Error) -> String {
        (error as? CuedError)?.message ?? error.localizedDescription
    }

    private func launch(_ key: String, _ work: @escaping () async -> Void) {
        tasks[key]?.cancel()
        tasks[key] = Task { await work() }
    }

    private func cancel(prefix: String) {
        for (k, t) in tasks where k.hasPrefix(prefix) { t.cancel(); tasks[k] = nil }
    }

    /// Ask `cued` to translate the description that is shown, if a language is chosen and we have no answer yet.
    private func ensureTranslation() {
        guard let cur = current, let lang, let text = cur.shownDefinition else { return }
        let key = TranslationKey(lang: lang, text: text)
        if cur.translations[key] != nil { return }
        let id = cur.id
        update(id) { $0.translations[key] = .loading(since: Date()) }
        launch("\(id)|tr|\(lang.rawValue)") { [self] in
            do {
                let t = try await client.translate(text: text, lang: lang.rawValue, term: cur.term, provider: providerOverride)
                if Task.isCancelled { return }
                update(id) { $0.translations[key] = .done(t) }
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { update(id) { $0.translations[key] = .failed(message(error)) } }
            }
        }
    }

    private func run(_ id: UUID) {
        guard let entry = stack.first(where: { $0.id == id }) else { return }
        launch("\(id)|explain") { [self] in
            do {
                let r = try await client.explain(term: entry.term, window: entry.window,
                                                 sourceApp: entry.sourceApp, provider: providerOverride)
                if Task.isCancelled { return }
                setState(id, .result(r))
                ensureTranslation()
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { fail(id, error) }
            }
        }
    }

    private func fail(_ id: UUID, _ error: Error) {
        setState(id, .failed(message(error)))
    }

    private func setState(_ id: UUID, _ s: Entry.State) {
        update(id) { $0.state = s }
    }

    private func update(_ id: UUID, _ change: (inout Entry) -> Void) {
        guard let i = stack.firstIndex(where: { $0.id == id }) else { return }
        change(&stack[i])
    }
}
