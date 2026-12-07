import SwiftUI

/// Detail sheet for text items (phase-one simple version).
struct TextDetailSheet: View {
    @Environment(LibraryModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let item: Item

    @State private var showingTagEditor = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(item.title ?? "笔记")
                    .font(Theme.Fonts.sheetTitle)
                Spacer()
                Button("完成") { dismiss() }
                    .buttonStyle(.pitPrimary)
                    .keyboardShortcut(.defaultAction)
            }
            Text(Date(timeIntervalSince1970: item.createdAt),
                 format: .dateTime.year().month().day().hour().minute())
                .font(.caption)
                .foregroundStyle(.secondary)
            Divider()
            ScrollView {
                Text(item.contentText ?? "")
                    .font(.body)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 6) {
                ForEach(model.tags(for: item)) { tag in
                    Text("#\(tag.name)")
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Theme.Colors.field, in: .capsule)
                }
                Spacer()
                Button("编辑标签…") { showingTagEditor = true }
                    .buttonStyle(.pitSecondary)
                Button("删除", role: .destructive) {
                    model.delete(item)
                    dismiss()
                }
                .buttonStyle(.pitSecondary)
            }
        }
        .padding(Theme.Spacing.xl)
        .frame(minWidth: 460, idealWidth: 520, minHeight: 360)
        .background(Theme.Colors.bg)
        .sheet(isPresented: $showingTagEditor) {
            TagEditorSheet(item: item)
        }
    }
}
