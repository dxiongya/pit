import SwiftUI

/// Sheet for creating a new collection: name / description (AI routing hint) /
/// allowed type / color.
struct CollectionEditorSheet: View {
    @Environment(LibraryModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var description = ""
    @State private var allowedType: AllowedType = .image
    @State private var color = Palette.swatches[5]

    private let typeLabels: [(AllowedType, String)] = [
        (.image, "图片"), (.video, "视频"), (.link, "链接"), (.text, "文本"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            Text("新建集合")
                .font(Theme.Fonts.sheetTitle)

            VStack(alignment: .leading, spacing: 6) {
                Text("名称").font(.caption).foregroundStyle(.secondary)
                TextField("例如：设计灵感", text: $name)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("描述（供 AI 判断哪些内容属于这里）").font(.caption).foregroundStyle(.secondary)
                TextField("例如：UI 截图、海报、配色参考", text: $description, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(2...4)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("类型（每个集合只收一种类型）").font(.caption).foregroundStyle(.secondary)
                Picker("类型", selection: $allowedType) {
                    ForEach(typeLabels, id: \.0) { type, label in
                        Text(label).tag(type)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("颜色").font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    ForEach(Palette.swatches, id: \.self) { hex in
                        Circle()
                            .fill(Color(hex: hex) ?? .gray)
                            .frame(width: 22, height: 22)
                            .overlay {
                                if color == hex {
                                    Image(systemName: "checkmark")
                                        .font(.caption2.weight(.bold))
                                        .foregroundStyle(.white)
                                }
                            }
                            .onTapGesture { color = hex }
                    }
                }
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(.pitSecondary)
                    .keyboardShortcut(.cancelAction)
                Button("创建") { create() }
                    .buttonStyle(.pitPrimary)
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(Theme.Spacing.xl)
        .frame(width: 380)
        .background(Theme.Colors.bg)
    }

    private func create() {
        _ = try? model.store.createCollection(
            name: name.trimmingCharacters(in: .whitespaces),
            description: description.trimmingCharacters(in: .whitespacesAndNewlines),
            type: allowedType,
            color: color)
        dismiss()
    }
}
