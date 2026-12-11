import SwiftUI

struct TooltipView: View {
    @ObservedObject var model: TooltipModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if let entry = model.current {
                switch entry.state {
                case .loading(let since): loading(since)
                case .result(let r): result(r, entry)
                case .failed(let msg): failed(msg)
                }
            }
        }
        .padding(14)
        .frame(width: 380, alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: header

    private var header: some View {
        HStack(spacing: 8) {
            if model.stack.count > 1 {
                Button { model.back() } label: { Label("Back", systemImage: "chevron.left").font(.system(size: 11)) }
                    .buttonStyle(.plain)
            }
            Text(model.current?.term ?? "")
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(2)
                .truncationMode(.tail)
                .textSelection(.enabled)
            Spacer(minLength: 4)
            providerMenu
            Button { model.onClose?() } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)) }
                .buttonStyle(.plain)
                .help("Close (Esc)")
        }
    }

    private var providerMenu: some View {
        Menu {
            ForEach(model.providers, id: \.self) { p in
                Button { model.switchProvider(p) } label: {
                    if p == model.provider { Label(p, systemImage: "checkmark") } else { Text(p) }
                }
            }
        } label: {
            Text(model.provider.isEmpty ? "…" : model.provider)
                .font(.system(size: 10, design: .monospaced))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Capsule().fill(Color.white.opacity(0.12)))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    // MARK: states

    private func loading(_ since: Date) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Asking \(model.provider.isEmpty ? "cued" : model.provider)…")
                .font(.system(size: 12))
            TimelineView(.periodic(from: since, by: 0.5)) { ctx in
                Text("\(Int(ctx.date.timeIntervalSince(since)))s")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func failed(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            HStack {
                Button("Retry") { model.retry() }
                Text("or pick another provider above.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
    }

    private func result(_ r: ExplainResult, _ entry: TooltipModel.Entry) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(entry.shownDefinition ?? r.definition)
                .font(.system(size: 14))
                .lineSpacing(3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            detailControl(entry)

            Divider().opacity(0.4)

            HStack(spacing: 6) {
                langButton("FA", .fa)
                langButton("TR", .tr)
                Spacer()
                if case .done? = model.currentTranslation {
                    Button { model.copyCurrent() } label: {
                        Label(model.copied ? "Copied" : "Copy", systemImage: model.copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.plain)
                    .help("Copy the \(model.lang == .fa ? "Persian" : "Turkish") translation")
                }
            }
            translationView

            let chips = entry.shownChips
            if !chips.isEmpty {
                FlowLayout(spacing: 6) {
                    ForEach(chips, id: \.self) { t in
                        Button { model.push(t) } label: {
                            Text(t)
                                .font(.system(size: 11, design: .monospaced))
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .background(Capsule().fill(Color.white.opacity(0.14)))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    /// Only shown after the user picks FA or TR.
    @ViewBuilder
    private var translationView: some View {
        switch model.currentTranslation {
        case nil:
            EmptyView()
        case .loading(let since)?:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Translating…").font(.system(size: 12))
                TimelineView(.periodic(from: since, by: 0.5)) { ctx in
                    Text("\(Int(ctx.date.timeIntervalSince(since)))s")
                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                }
            }
        case .done(let text)?:
            if model.lang == .fa {
                persian(text, size: 15)
            } else {
                Text(text)
                    .font(.system(size: 14))
                    .lineSpacing(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        case .failed(let msg)?:
            VStack(alignment: .leading, spacing: 4) {
                Text(msg).font(.system(size: 11)).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                linkButton("Try again", "arrow.clockwise") { model.retryTranslation() }
            }
        }
    }

    @ViewBuilder
    private func detailControl(_ entry: TooltipModel.Entry) -> some View {
        switch entry.detail {
        case .idle:
            linkButton("More detail", "text.append") { model.loadDetail() }
        case .loading(let since):
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("More detail…").font(.system(size: 11))
                TimelineView(.periodic(from: since, by: 0.5)) { ctx in
                    Text("\(Int(ctx.date.timeIntervalSince(since)))s")
                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                }
            }
        case .done:
            linkButton(entry.showDetail ? "Show short" : "Show detail",
                       entry.showDetail ? "text.justify.left" : "text.append") { model.toggleDetail() }
        case .failed(let msg):
            VStack(alignment: .leading, spacing: 4) {
                Text(msg).font(.system(size: 11)).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                linkButton("Try again", "arrow.clockwise") { model.loadDetail() }
            }
        }
    }

    private func linkButton(_ title: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Label(title, systemImage: icon).font(.system(size: 11)) }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
    }

    /// RTL paragraph. The leading RLM makes the base direction RTL even when the text starts in English.
    /// In an RTL environment `.leading` is the right edge.
    private func persian(_ s: String, size: CGFloat) -> some View {
        Text(rtlText(s))
            .font(.system(size: size))
            .lineSpacing(3)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .environment(\.layoutDirection, .rightToLeft)
    }

    private func langButton(_ title: String, _ lang: Lang) -> some View {
        let on = model.lang == lang
        return Button { model.selectLang(lang) } label: {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .padding(.horizontal, 10).padding(.vertical, 3)
                .background(Capsule().fill(Color.white.opacity(on ? 0.28 : 0.08)))
        }
        .buttonStyle(.plain)
    }
}

/// Wraps its children onto new lines, left to right.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width ?? .infinity, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let a = arrange(width: bounds.width, subviews: subviews)
        for (i, f) in a.frames.enumerated() {
            subviews[i].place(at: CGPoint(x: bounds.minX + f.minX, y: bounds.minY + f.minY), proposal: .unspecified)
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> (size: CGSize, frames: [CGRect]) {
        var frames: [CGRect] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, maxX: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x > 0, x + sz.width > width { x = 0; y += rowH + spacing; rowH = 0 }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: sz))
            x += sz.width + spacing
            rowH = max(rowH, sz.height)
            maxX = max(maxX, x - spacing)
        }
        return (CGSize(width: maxX, height: y + rowH), frames)
    }
}
