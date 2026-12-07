import SwiftUI

/// Top bar: FTS search field + type filter chips with live counts.
struct TopBarView: View {
    @Environment(LibraryModel.self) private var model

    /// Chip definitions: label + type (nil = All).
    private let chips: [(String, ItemType?)] = [
        ("全部", nil),
        ("图片", .image),
        ("视频", .video),
        ("链接", .link),
        ("笔记", .text),
    ]

    var body: some View {
        @Bindable var model = model

        HStack(spacing: 16) {
            HStack(spacing: Theme.Spacing.sm) {
                Image(systemName: "magnifyingglass")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                TextField("搜索标题、摘要、内容、标签…", text: $model.searchText)
                    .textFieldStyle(.plain)
                    .font(Theme.Fonts.sidebarRow)
                if !model.searchText.isEmpty {
                    Button {
                        model.searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: Theme.Layout.searchFieldHeight)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control)
                .strokeBorder(Theme.Colors.strokeSubtle))
            .frame(maxWidth: 400)

            Spacer()

            // Right-aligned so the chips' trailing edge matches the content margin.
            HStack(spacing: Theme.Spacing.sm) {
                ForEach(chips, id: \.0) { label, type in
                    let count = type.map { model.snapshot.typeCounts[$0] ?? 0 } ?? model.snapshot.allCount
                    Chip(label: label, type: type, count: count,
                         selected: model.typeFilter == type) {
                        model.typeFilter = type
                    }
                }
            }
        }
    }

    private struct Chip: View {
        let label: String
        let type: ItemType?
        let count: Int
        let selected: Bool
        let action: () -> Void

        var body: some View {
            Button(action: action) {
                HStack(spacing: 6) {
                    // Type dot (the "全部" chip has none).
                    if let type {
                        Circle()
                            .fill(Theme.TypeColors.dot(for: type))
                            .frame(width: 7, height: 7)
                    }
                    Text(label)
                        .foregroundStyle(.primary)
                    Text("\(count)")
                        .font(Theme.Fonts.count)
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                .fixedSize()  // chips never wrap, even when the bar is squeezed
                .font(Theme.Fonts.body)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                // Glass capsule: selected = faint extra fill + brighter stroke,
                // never a solid accent fill.
                .background(.thinMaterial, in: .capsule)
                .background(selected ? Theme.Colors.fieldActive : .clear, in: .capsule)
                .overlay(Capsule().strokeBorder(
                    selected ? Theme.Colors.strokeActive : Theme.Colors.strokeSubtle))
                // Color feedback only — no transform.
                .animation(Motion.easeOut150, value: selected)
            }
            .buttonStyle(.plain)
        }
    }
}
