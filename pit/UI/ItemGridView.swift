import SwiftUI

/// Adaptive card grid (newest first). Double-click opens, right-click manages.
struct ItemGridView: View {
    @Environment(LibraryModel.self) private var model

    private let columns = [GridItem(.adaptive(
        minimum: Theme.Layout.gridMinColumn,
        maximum: Theme.Layout.gridMaxColumn), spacing: Theme.Layout.gridSpacing)]

    var body: some View {
        if model.snapshot.items.isEmpty {
            emptyState
        } else {
            ScrollView {
                LazyVGrid(columns: columns, spacing: Theme.Layout.gridSpacing) {
                    ForEach(model.snapshot.items) { item in
                        ItemCardView(item: item,
                                     collection: collection(for: item),
                                     tags: model.tags(for: item))
                            .transition(.opacity.combined(with: .scale(scale: 0.95)))
                            .onTapGesture(count: 2) { model.open(item) }
                            .contextMenu { contextMenu(for: item) }
                    }
                }
                .padding(Theme.Layout.contentMargin)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: Theme.Spacing.md) {
            Image(systemName: "doc.on.clipboard")
                .font(.system(size: 44))
                .foregroundStyle(.tertiary)
            Text("按 ⌘V 粘贴任何内容")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text("图片、视频、链接、文字，自动识别并归类")
                .font(Theme.Fonts.body)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func collection(for item: Item) -> PitCollection? {
        model.snapshot.collections.first { $0.collection.id == item.collectionID }?.collection
    }

    @ViewBuilder
    private func contextMenu(for item: Item) -> some View {
        Button("打开") { model.open(item) }
        Button("编辑标签…") { model.tagEditorItem = item }
        Menu("移动到集合") {
            ForEach(model.snapshot.collections, id: \.collection.id) { entry in
                Button {
                    model.move(item, to: entry.collection)
                } label: {
                    Label(entry.collection.name, systemImage: "circle.fill")
                }
            }
        }
        Divider()
        Button("删除", role: .destructive) { model.delete(item) }
    }
}
