import SwiftUI

enum ProjectEditor: Identifiable {
    case project(PitProject?)
    case newFolder(projectID: String, parentID: String?)
    case editFolder(ProjectGroup)

    var id: String {
        switch self {
        case .project(let entry): "project-\(entry?.id ?? "new")"
        case .newFolder(let projectID, let parentID): "folder-new-\(projectID)-\(parentID ?? "root")"
        case .editFolder(let group): "folder-edit-\(group.id)"
        }
    }

    var title: String {
        switch self {
        case .project(nil): "新建集合"
        case .project: "重命名集合"
        case .newFolder(_, nil): "新建子文件夹"
        case .newFolder: "新建嵌套子文件夹"
        case .editFolder: "编辑文件夹"
        }
    }

    var isFolder: Bool {
        switch self {
        case .project: false
        case .newFolder, .editFolder: true
        }
    }
}

struct ProjectEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var nameFocused: Bool

    let editor: ProjectEditor
    let library: ProjectLibrary

    @State private var name: String
    @State private var keywords = ""
    @State private var type: AllowedType = .any
    @State private var color = "#64D2FF"
    @State private var error: String?

    init(editor: ProjectEditor, library: ProjectLibrary) {
        self.editor = editor
        self.library = library
        switch editor {
        case .project(let project):
            _name = State(initialValue: project?.name ?? "")
        case .newFolder:
            _name = State(initialValue: "")
        case .editFolder(let group):
            _name = State(initialValue: group.name)
            _keywords = State(initialValue: group.collection.collectionDescription.replacingOccurrences(of: "\n", with: "，"))
            _type = State(initialValue: group.collection.allowedType)
            _color = State(initialValue: group.collection.color)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(editor.title)
                    .font(.system(size: 16.5, weight: .semibold))
                if let locationHint {
                    Text(locationHint)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(nameLabel)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField(namePlaceholder, text: $name)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13.5))
                    .padding(.horizontal, 10)
                    .frame(height: 34)
                    .background(ProjectAppearance.paper, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(nameFocused ? ProjectAppearance.lineHover : ProjectAppearance.line))
                    .focused($nameFocused)
                    .onChange(of: name) { error = nil }
                    .accessibilityLabel(namePlaceholder)
            }

            if editor.isFolder { folderFields }

            if let error {
                Text(error)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.Colors.error)
            }

            HStack(spacing: 8) {
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(ProjectActionStyle())
                    .keyboardShortcut(.cancelAction)
                Button(actionTitle, action: save)
                    .buttonStyle(ProjectActionStyle(prominent: true))
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.top, 4)
        }
        .padding(22)
        .frame(width: 400)
        .background(ProjectAppearance.shell)
        .defaultFocus($nameFocused, true)
    }

    private var locationHint: String? {
        switch editor {
        case .project:
            return nil
        case .newFolder(let projectID, let parentID):
            let projectName = library.projects.first { $0.id == projectID }?.project.name ?? "集合"
            if let parentID, let parent = library.allGroups.first(where: { $0.id == parentID }) {
                return "位置：\(projectName) / \(parent.name)"
            }
            return "位置：\(projectName)"
        case .editFolder(let group):
            let projectName = library.projects.first { $0.id == group.projectID }?.project.name ?? "集合"
            if let parentID = group.parentID, let parent = library.allGroups.first(where: { $0.id == parentID }) {
                return "位置：\(projectName) / \(parent.name)"
            }
            return "位置：\(projectName)"
        }
    }

    private var nameLabel: String {
        editor.isFolder ? "文件夹名称" : "集合名称"
    }

    private var namePlaceholder: String {
        editor.isFolder ? "例如：UI 参考、动效录屏、配色灵感…" : "例如：官网改版、产品视觉库…"
    }

    private var actionTitle: String {
        switch editor {
        case .project(nil), .newFolder: "创建"
        case .project, .editFolder: "保存"
        }
    }

    private var folderFields: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("自动归类类型")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("自动归类类型", selection: $type) {
                    Text("所有类型").tag(AllowedType.any)
                    Text("图片").tag(AllowedType.image)
                    Text("视频").tag(AllowedType.video)
                    Text("链接").tag(AllowedType.link)
                    Text("文本").tag(AllowedType.text)
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 140)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("关键词（可选）")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField("例如 figma.com，交互参考", text: $keywords)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .padding(.horizontal, 10)
                    .frame(height: 32)
                    .background(ProjectAppearance.paper, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(ProjectAppearance.line))
                    .accessibilityLabel("关键词")
                Text("在集合根目录粘贴时，命中关键词或类型的素材会自动归入此文件夹。")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Text("文件夹颜色")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                HStack(spacing: 4) {
                    ForEach(Array(Palette.swatches.enumerated()), id: \.element) { index, swatch in
                        Button { color = swatch } label: {
                            Circle()
                                .fill(Color(hex: swatch) ?? ProjectAppearance.selectionBlue)
                                .frame(width: 17, height: 17)
                                .overlay {
                                    if color == swatch {
                                        Circle()
                                            .strokeBorder(.white, lineWidth: 2)
                                            .padding(1)
                                    }
                                }
                                .padding(3)
                                .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                        .accessibilityLabel(["玫红", "橙色", "黄色", "绿色", "浅蓝", "蓝色", "紫色", "灰色"][index])
                        .accessibilityAddTraits(color == swatch ? .isSelected : [])
                    }
                }
            }
        }
    }

    private func save() {
        do {
            switch editor {
            case .project(nil):
                try library.createProject(name: name)
            case .project(let target?):
                try library.renameProject(id: target.id, name: name)
            case .newFolder(let projectID, let parentID):
                try library.saveFolder(id: nil, projectID: projectID, parentID: parentID,
                                       name: name, keywords: keywords, type: type, color: color)
            case .editFolder(let group):
                try library.saveFolder(id: group.id, projectID: group.projectID, parentID: group.parentID,
                                       name: name, keywords: keywords, type: type, color: color)
            }
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

// MARK: - Editorial Text Note Reader Sheet

struct ProjectNoteView: View {
    let item: Item
    let library: ProjectLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    private var text: String {
        item.contentText ?? ""
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(ProjectAppearance.selectionBlue)
                    .frame(width: 4, height: 16)
                Text(item.title ?? "笔记")
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                Spacer()
                Button {
                    library.copy(item)
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.4))
                        copied = false
                    }
                } label: {
                    Label(copied ? "已复制" : "复制文本", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(ProjectActionStyle(compact: true))

                Button("完成") { dismiss() }
                    .buttonStyle(ProjectActionStyle(prominent: true, compact: true))
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .frame(height: 52)

            Rectangle().fill(ProjectAppearance.line).frame(height: 1)

            ScrollView {
                Text(text)
                    .font(.system(size: 14))
                    .foregroundStyle(.primary.opacity(0.92))
                    .lineSpacing(5.5)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(22)
            }
            .background(ProjectAppearance.notePaper)

            Rectangle().fill(ProjectAppearance.line).frame(height: 1)

            HStack {
                Text(Date(timeIntervalSince1970: item.createdAt),
                     format: .dateTime.year().month().day().hour().minute())
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(text.count) 字")
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 20)
            .frame(height: 36)
        }
        .frame(width: 560, height: 420)
        .background(ProjectAppearance.shell)
    }
}
