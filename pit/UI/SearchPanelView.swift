import SwiftUI

/// Content of the ⌘K floating panel: big input field, optional AI answer
/// bubble (with [[item-id]] refs rendered as clickable links), and the
/// instant-search result list. Keyboard (↑↓⏎⌘⏎⎋) is intercepted by
/// SearchPanelController's local monitor.
struct SearchPanelView: View {
    @Environment(LibraryModel.self) private var library
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var panel: SearchPanelModel

    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            inputBar
            if let content = panel.clipboardContent {
                ClipboardPreviewCard(content: content,
                                     onAdd: { panel.quickAddFromClipboard() },
                                     onDismiss: { panel.dismissClipboardPreview() })
                    .transition(.opacity)
            } else if panel.justAdded {
                addedFeedback
                    .transition(.opacity)
            }
            if panel.isAsking || panel.askError != nil || !panel.answerSegments.isEmpty {
                answerBubble
            }
            resultsArea
        }
        .padding(Theme.Spacing.lg)
        .frame(width: 640, height: 480)
        // The glass surface of the app: ultra-thin material, hairline stroke,
        // soft drop shadow (see DESIGN.md — glass is for floating layers only).
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: Theme.Radius.panel))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.panel)
            .strokeBorder(Theme.Colors.strokeHover))
        .shadow(color: .black.opacity(0.4), radius: 30, y: 10)
        .preferredColorScheme(.dark)
        .onAppear { fieldFocused = true }
        .onChange(of: panel.presentationCount) { _, _ in fieldFocused = true }
    }

    // MARK: - Input

    private var inputBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.title3)
                .foregroundStyle(.secondary)
            TextField("搜索一切，或向 AI 提问…", text: $panel.query)
                .textFieldStyle(.plain)
                .font(.title3)
                .focused($fieldFocused)
            if panel.aiAvailable {
                Button {
                    panel.askAI()
                } label: {
                    Image(systemName: "sparkles")
                        .font(.title3)
                        .foregroundStyle(Theme.Colors.accent)
                }
                .buttonStyle(.plain)
                .help("向 AI 提问（⌘⏎）")
                .disabled(panel.isAsking || panel.query.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.Colors.strokeSubtle))
    }

    // MARK: - AI answer bubble

    /// Brief success note shown in place of the preview card after a quick-add.
    private var addedFeedback: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(Theme.Colors.success)
            Text("已添加，归入处理中…")
                .font(Theme.Fonts.body)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Theme.Colors.success.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10)
            .strokeBorder(Theme.Colors.success.opacity(0.2)))
    }

    // MARK: - AI answer bubble

    private var answerBubble: some View {
        ScrollView {
            Group {
                if panel.isAsking {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("AI 思考中…")
                            .foregroundStyle(.secondary)
                    }
                } else if let error = panel.askError {
                    Text(error)
                        .foregroundStyle(.red)
                } else {
                    Text(attributedAnswer())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .contentTransition(.opacity)
            .animation(Motion.easeOut200, value: panel.isAsking)
            .font(.callout)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 150)
        .background(Theme.Colors.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.Colors.accent.opacity(0.2)))
        // [[item-id]] links carry pit-item:// URLs; route them to the open action.
        .environment(\.openURL, OpenURLAction { url in
            guard url.scheme == "pit-item",
                  let item = panel.item(forID: url.host ?? "") else { return .systemAction }
            panel.open(item)
            return .handled
        })
    }

    /// Renders the answer: text stays text; known [[item-id]] markers become
    /// accent-colored links (clickable chips), unknown ids stay literal.
    private func attributedAnswer() -> AttributedString {
        var result = AttributedString()
        for segment in panel.answerSegments {
            switch segment.kind {
            case .text(let text):
                result.append(AttributedString(text))
            case .itemRef(let id):
                if let item = panel.item(forID: id) {
                    var ref = AttributedString(" 「\(item.title ?? "条目")」")
                    ref.link = URL(string: "pit-item://\(id)")
                    ref.foregroundColor = Theme.Colors.accent
                    ref.font = Font.callout.weight(.medium)
                    result.append(ref)
                } else {
                    result.append(AttributedString("[[\(id)]]"))
                }
            }
        }
        return result
    }

    // MARK: - Results

    @ViewBuilder
    private var resultsArea: some View {
        if panel.results.isEmpty {
            VStack(spacing: 8) {
                Spacer()
                Text(panel.query.isEmpty ? "暂无内容" : "没有找到「\(panel.query)」相关内容")
                    .foregroundStyle(.secondary)
                if panel.query.isEmpty {
                    Text("按 ⌘V 粘贴第一条内容")
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(.tertiary)
                }
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(panel.results.enumerated()), id: \.element.id) { index, item in
                            ResultRow(item: item,
                                      collection: collection(for: item),
                                      selected: index == panel.selectedIndex)
                                .id(item.id)
                                .onTapGesture { panel.open(item) }
                        }
                    }
                }
                .onChange(of: panel.selectedIndex) { _, _ in
                    guard let item = panel.selectedItem else { return }
                    if reduceMotion {
                        proxy.scrollTo(item.id, anchor: .center)
                    } else {
                        withAnimation(.easeOut(duration: 0.1)) {
                            proxy.scrollTo(item.id, anchor: .center)
                        }
                    }
                }
            }
        }
    }

    private func collection(for item: Item) -> PitCollection? {
        library.snapshot.collections.first { $0.collection.id == item.collectionID }?.collection
    }

    // MARK: - Clipboard preview card

    /// Offers the current pasteboard for one-key quick-add. Shown between the
    /// input field and the results; ⏎ adds, × / ESC / typing dismisses.
    private struct ClipboardPreviewCard: View {
        let content: PastePipeline.ClipboardContent
        let onAdd: () -> Void
        let onDismiss: () -> Void

        var body: some View {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    preview
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(Theme.Fonts.cardTitle)
                            .lineLimit(1)
                        Text(detail)
                            .font(Theme.Fonts.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 8)
                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("忽略剪贴板内容")
                }
                Text("⏎ 快速添加 · ⌘⏎ 添加（含 AI 增强）· 忽略继续输入搜索")
                    .font(Theme.Fonts.count)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Theme.Colors.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Theme.Colors.accent.opacity(0.2)))
        }

        @ViewBuilder
        private var preview: some View {
            switch content {
            case .image(let image):
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 44, height: 44)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            default:
                Image(systemName: icon)
                    .font(.callout)
                    .foregroundStyle(color)
                    .frame(width: 44, height: 44)
                    .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }
        }

        private var icon: String {
            switch content {
            case .image, .imageFile: return "photo"
            case .videoFile: return "film"
            case .documentFile: return "doc.richtext"
            case .link: return "link"
            case .text: return "doc.text"
            }
        }

        private var color: Color {
            switch content {
            case .image, .imageFile: return Theme.TypeColors.image
            case .videoFile: return Theme.TypeColors.video
            case .documentFile: return Theme.TypeColors.text
            case .link: return Theme.TypeColors.link
            case .text: return Theme.TypeColors.text
            }
        }

        private var title: String {
            switch content {
            case .image: return "剪贴板中的图片"
            case .imageFile(let name): return name
            case .videoFile(let name): return name
            case .documentFile(let name, _): return name
            case .link(let url): return url.host ?? "链接"
            case .text: return "剪贴板中的文本"
            }
        }

        private var detail: String {
            switch content {
            case .image: return "图片数据，可直接收纳"
            case .imageFile: return "图片文件"
            case .videoFile: return "视频文件"
            case .documentFile(_, let ext): return MediaProcessing.documentTypeLabel(for: ext)
            case .link(let url): return url.absoluteString
            case .text(let text): return text
            }
        }
    }

    private struct ResultRow: View {
        let item: Item
        let collection: PitCollection?
        let selected: Bool

        var body: some View {
            HStack(spacing: 10) {
                thumbnail
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title ?? fallbackTitle)
                        .font(Theme.Fonts.cardTitle)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if let collection {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(Color(hex: collection.color) ?? .gray)
                            .frame(width: 6, height: 6)
                        Text(collection.name)
                            .font(Theme.Fonts.count)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(selected ? Theme.Colors.accent.opacity(0.25) : .clear))
            .contentShape(Rectangle())
        }

        @ViewBuilder
        private var thumbnail: some View {
            if let thumbURL = item.thumbURL, let image = NSImage(contentsOf: thumbURL) {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 36, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 7))
            } else {
                Image(systemName: typeIcon)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(width: 36, height: 36)
                    .background(Theme.Colors.field, in: RoundedRectangle(cornerRadius: 7))
            }
        }

        private var typeIcon: String {
            switch item.type {
            case .image: return "photo"
            case .video: return "film"
            case .link: return "link"
            case .text: return "doc.text"
            }
        }

        private var fallbackTitle: String {
            switch item.type {
            case .image: return "图片"
            case .video: return "视频"
            case .link: return "链接"
            case .text: return "笔记"
            }
        }

        private var subtitle: String {
            if let summary = item.summary, !summary.isEmpty { return summary }
            switch item.type {
            case .link:
                return item.contentText.flatMap { URL(string: $0)?.host } ?? item.contentText ?? ""
            case .text:
                return (item.contentText ?? "").replacingOccurrences(of: "\n", with: " ")
            case .image, .video:
                return item.type == .image ? "图片" : "视频"
            }
        }
    }
}
