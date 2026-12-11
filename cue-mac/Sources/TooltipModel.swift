import AppKit
import SwiftUI

enum Lang { case fa, tr }

@MainActor
final class TooltipModel: ObservableObject {
    struct Entry: Identifiable {
        enum State {
            case loading(since: Date)
            case result(ExplainResult)
            case failed(String)
        }
        let id = UUID()
        let term: String
        let window: String
        let sourceApp: String
        var state: State
    }

    @Published var stack: [Entry] = []
    @Published var provider = ""
    @Published var providers: [String] = []
    @Published var lang: Lang = .fa
    @Published var copied = false

    var onClose: (() -> Void)?
    var current: Entry? { stack.last }

    private let client: CuedClient
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var rootTask: Task<Void, Never>?
    private var copyTask: Task<Void, Never>?

    init(client: CuedClient) { self.client = client }

    /// New lookup: drop the old stack and start fresh.
    func start(term: String, window: String, sourceApp: String) {
        cancelAll()
        lang = .fa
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
        guard let cur = current, case .result(let r) = cur.state else { return }
        let entry = Entry(term: term, window: r.definition, sourceApp: cur.sourceApp, state: .loading(since: Date()))
        stack.append(entry)
        run(entry.id)
    }

    func back() {
        guard stack.count > 1, let last = stack.popLast() else { return }
        tasks[last.id]?.cancel()
        tasks[last.id] = nil
    }

    func retry() {
        guard let cur = current else { return }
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
        guard let cur = current, case .result(let r) = cur.state else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(lang == .fa ? r.faTranslation : r.trTranslation, forType: .string)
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

    private func run(_ id: UUID) {
        guard let entry = stack.first(where: { $0.id == id }) else { return }
        tasks[id]?.cancel()
        tasks[id] = Task { [weak self] in
            guard let self else { return }
            do {
                let r = try await client.explain(term: entry.term, window: entry.window,
                                                 sourceApp: entry.sourceApp, provider: provider.isEmpty ? nil : provider)
                if Task.isCancelled { return }
                setState(id, .result(r))
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { fail(id, error) }
            }
        }
    }

    private func fail(_ id: UUID, _ error: Error) {
        setState(id, .failed((error as? CuedError)?.message ?? error.localizedDescription))
    }

    private func setState(_ id: UUID, _ s: Entry.State) {
        guard let i = stack.firstIndex(where: { $0.id == id }) else { return }
        stack[i].state = s
    }
}
