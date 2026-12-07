import SwiftUI

/// Live tag editor for one item: chips with × to remove, a field where Enter
/// adds a tag (trimmed, lowercased, deduplicated), plus suggestions matched
/// from existing tags. Every edit applies immediately with `source = .user`,
/// so closing the sheet is all it takes — there is no save button.
struct TagEditorSheet: View {
    @Environment(LibraryModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let item: Item

    @State private var tags: [PitTag] = []
    @State private var draft = ""
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("编辑标签")
                    .font(Theme.Fonts.sheetTitle)
                Spacer()
                Button("完成") { dismiss() }
                    .buttonStyle(.pitPrimary)
                    .keyboardShortcut(.defaultAction)
            }

            Text(item.title ?? fallbackTitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            if tags.isEmpty {
                Text("暂无标签，输入后回车添加")
                    .font(.callout)
                    .foregroundStyle(.tertiary)
            } else {
                FlowLayout(spacing: 8) {
                    ForEach(tags) { tag in
                        TagChip(name: tag.name) { remove(tag) }
                            .transition(.asymmetric(
                                insertion: .scale(scale: 0.9).combined(with: .opacity),
                                removal: .opacity))
                    }
                }
                .animation(reduceMotion ? nil : Motion.uiSpringFast, value: tags.map(\.id))
            }

            VStack(alignment: .leading, spacing: 8) {
                TextField("输入标签，回车添加", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .focused($fieldFocused)
                    .onSubmit { add(draft) }
                if !suggestions.isEmpty {
                    FlowLayout(spacing: 6) {
                        ForEach(suggestions) { tag in
                            Button {
                                add(tag.name)
                            } label: {
                                Text("#\(tag.name)")
                                    .font(Theme.Fonts.caption)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Theme.Colors.field, in: .capsule)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .padding(Theme.Spacing.xl)
        .frame(width: 380)
        .background(Theme.Colors.bg)
        .onAppear {
            reload()
            fieldFocused = true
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

    /// Existing tags matching the draft, excluding ones already attached.
    private var suggestions: [PitTag] {
        let attached = Set(tags.map(\.name))
        return ((try? model.store.tagSuggestions(matching: draft)) ?? [])
            .filter { !attached.contains($0.name) }
    }

    private func add(_ name: String) {
        let normalized = ItemStore.normalizedTagName(name)
        draft = ""
        guard !normalized.isEmpty else { return }
        try? model.store.addTag(normalized, for: item.id, source: .user)
        reload()
    }

    private func remove(_ tag: PitTag) {
        try? model.store.removeTag(tag.name, for: item.id)
        reload()
    }

    private func reload() {
        tags = (try? model.store.tags(for: item.id)) ?? []
    }
}

/// A single removable tag chip.
private struct TagChip: View {
    let name: String
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 5) {
            Text("#\(name)")
                .font(.callout)
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("移除标签")
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Theme.Colors.field, in: .capsule)
        .overlay(Capsule().strokeBorder(Theme.Colors.strokeSubtle))
    }
}
