import AgentMonitorCore
import SwiftUI

/// Text an agent wrote, laid out. Pictures are never fetched, as an address in a reply could be used to track reading.
struct MarkdownView: View {
    private let blocks: [Markdown.Block]
    init(_ text: String) { blocks = Markdown.blocks(text) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, b in view(b) }
        }
        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func view(_ b: Markdown.Block) -> some View {
        switch b {
        case .heading(let n, let t):
            Text(Self.inline(t)).font(n == 1 ? .title3.weight(.semibold) : n == 2 ? .headline : .body.weight(.semibold)).padding(.top, 4)
        case .paragraph(let t): Text(Self.inline(t)).fixedSize(horizontal: false, vertical: true)
        case .item(let depth, let marker, let t):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(marker).foregroundStyle(.secondary).monospacedDigit().frame(minWidth: 14, alignment: .trailing)
                Text(Self.inline(t)).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, CGFloat(depth) * 16)
        case .code(let language, let t): CodeView(text: t, language: language)
        case .quote(let t):
            Text(Self.inline(t)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 10).overlay(alignment: .leading) { Rectangle().fill(.tertiary).frame(width: 2) }
        case .table(let header, let rows):
            ScrollView(.horizontal) {
                Grid(alignment: .topLeading, horizontalSpacing: 18, verticalSpacing: 6) {
                    GridRow { ForEach(header.indices, id: \.self) { Text(Self.inline(header[$0])).fontWeight(.semibold) } }
                    Divider()
                    ForEach(rows.indices, id: \.self) { r in
                        GridRow {
                            ForEach(header.indices, id: \.self) { Text(Self.inline(rows[r][$0])).frame(maxWidth: 380, alignment: .leading) }
                        }
                    }
                }
                .padding(.bottom, 6)
            }
        case .rule: Divider()
        }
    }

    static func inline(_ t: String) -> AttributedString {
        var a =
            (try? AttributedString(markdown: t, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(t)
        for r in a.runs {
            if r.inlinePresentationIntent?.contains(.code) == true {
                a[r.range].font = .callout.monospaced()
                a[r.range].backgroundColor = .secondary.opacity(0.15)
            }
            // Only web links open; an agent's text could point at a local file or another app.
            if let u = r.link, !["https", "http"].contains(u.scheme?.lowercased() ?? "") { a[r.range].link = nil }
        }
        return a
    }
}

struct CodeView: View {
    let text: String
    let language: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                if !language.isEmpty { Text(language).font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Button("Copy", systemImage: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary).help("Copy")
            }
            ScrollView(.horizontal) { Text(colored).font(.callout.monospaced()).padding(.bottom, 4) }
        }
        .padding(8).background(RoundedRectangle(cornerRadius: 6).fill(.quaternary.opacity(0.5)))
    }
    private var colored: AttributedString {
        // Colouring very long code slows the page and helps nobody read it.
        guard text.count < 20_000 else { return AttributedString(text) }
        return CodeTokens.runs(text, language: language).reduce(into: AttributedString()) { out, r in
            var a = AttributedString(r.text)
            switch r.kind {
            case .plain: break
            case .comment: a.foregroundColor = .secondary
            case .string: a.foregroundColor = Palette.green
            case .number: a.foregroundColor = Palette.orange
            case .keyword: a.foregroundColor = Palette.violet
            }
            out += a
        }
    }
}
