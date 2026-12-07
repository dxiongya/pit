import SwiftUI

/// Left sidebar: brand area, All / Recent / Inbox, Collections (excluding
/// Inbox), Tags, and a compact status bar at the bottom. Glass background
/// (.regularMaterial); selection is a translucent coral capsule (DESIGN.md).
///
/// Implemented with ScrollView + custom rows instead of List: the sidebar
/// List style always draws its own (system-accent) selection highlight, which
/// bleeds through our translucent coral capsule.
struct SidebarView: View {
    @Environment(LibraryModel.self) private var model
    @Environment(SettingsModel.self) private var settings

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                SidebarRow(icon: "tray.full", title: "All", count: model.snapshot.allCount,
                           selection: .all)
                SidebarRow(icon: "clock", title: "Recent", count: model.snapshot.recentCount,
                           selection: .recent)
                SidebarRow(icon: "tray", title: "Inbox", count: model.snapshot.inboxCount,
                           selection: .inbox)

                sectionHeader("集合") {
                    model.showingCollectionEditor = true
                }
                // Inbox lives in the top section only — never repeated here.
                ForEach(model.snapshot.collections.filter { !$0.collection.isInbox },
                        id: \.collection.id) { entry in
                    SidebarRow(dotColor: Color(hex: entry.collection.color) ?? .gray,
                               title: entry.collection.name, count: entry.count,
                               selection: .collection(entry.collection.id))
                }

                if !model.snapshot.tags.isEmpty {
                    sectionHeader("标签")
                    ForEach(model.snapshot.tags, id: \.tag.id) { entry in
                        SidebarRow(symbol: "#", title: entry.tag.name, count: entry.count,
                                   selection: .tag(entry.tag.id))
                    }
                }
            }
            .padding(.horizontal, 10)
        }
        .background(.regularMaterial)  // glass sidebar (see DESIGN.md)
        .safeAreaInset(edge: .top, spacing: 0) {
            brand
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            statusBar
        }
    }

    private func sectionHeader(_ title: String, action: (() -> Void)? = nil) -> some View {
        HStack {
            Text(title)
                .font(Theme.Fonts.sectionHeader)
                .foregroundStyle(.secondary)
            Spacer()
            if let action {
                Button(action: action) {
                    Image(systemName: "plus")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderless)
                .help("新建集合")
            }
        }
        .padding(.horizontal, Theme.Spacing.sm)
        .padding(.top, Theme.Spacing.lg)
        .padding(.bottom, Theme.Spacing.xs)
    }

    /// Brand block sits in the traffic-light band: lights left, brand right.
    /// Small coral square (22pt) + "pit".
    private var brand: some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 6)
                .fill(Theme.Colors.accent)
                .frame(width: 22, height: 22)
                .overlay(
                    Image(systemName: "tray.and.arrow.down.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white))
            Text("pit")
                .font(.headline)
            Spacer()
        }
        .padding(.leading, 76)  // clears the traffic-light buttons
        .padding(.trailing, Theme.Spacing.lg)
        .padding(.top, 10)
        .padding(.bottom, Theme.Spacing.md)
    }

    /// Compact status bar: AI configuration state + settings entry.
    private var statusBar: some View {
        HStack(spacing: 6) {
            if settings.providers.isEmpty {
                Circle()
                    .fill(Color.secondary)
                    .frame(width: 6, height: 6)
                Text("AI 未配置，增强已跳过")
                    .font(Theme.Fonts.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                settings.showingSettings = true
            } label: {
                Label("设置", systemImage: "gear")
                    .font(Theme.Fonts.body)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, Theme.Spacing.lg)
        .padding(.vertical, 10)
        .background(.bar)  // subtle glass footer
        .overlay(alignment: .top) {
            Divider().opacity(0.5)
        }
    }
}

/// One sidebar row with default / hover / selected states; tap selects.
private struct SidebarRow: View {
    @Environment(LibraryModel.self) private var model

    var icon: String? = nil
    var dotColor: Color? = nil
    var symbol: String? = nil
    let title: String
    let count: Int
    let selection: LibraryModel.SidebarSelection

    @State private var hovering = false

    private var isSelected: Bool { model.selection == selection }

    var body: some View {
        Button {
            model.selection = selection
        } label: {
            HStack(spacing: 10) {
                leading
                Text(title)
                    .font(Theme.Fonts.sidebarRow)
                    .lineLimit(1)
                Spacer()
                Text("\(count)")
                    .font(Theme.Fonts.count)
                    .foregroundStyle(isSelected ? Color.primary.opacity(0.7) : .secondary)
            }
            .padding(.horizontal, Theme.Spacing.sm)
            .padding(.vertical, 6)
            .frame(minHeight: Theme.Layout.sidebarRowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.control)
                .fill(backgroundFill)
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control)
                    .strokeBorder(isSelected ? Theme.Colors.accent.opacity(0.35) : .clear)))
        .onHover { hovering = $0 }
    }

    @ViewBuilder
    private var leading: some View {
        if let icon {
            Image(systemName: icon)
                .font(.system(size: Theme.Layout.sidebarIconSize))
                .foregroundStyle(isSelected ? Theme.Colors.accent : .secondary)
                .frame(width: 18)
        } else if let dotColor {
            Circle()
                .fill(dotColor)
                .frame(width: 10, height: 10)
        } else if let symbol {
            Text(symbol)
                .font(Theme.Fonts.sidebarRow.weight(.medium))
                .foregroundStyle(isSelected ? Theme.Colors.accent : .secondary)
                .frame(width: 18)
        }
    }

    /// Selected = translucent coral capsule; hover = faint white wash.
    private var backgroundFill: Color {
        if isSelected { return Theme.Colors.accent.opacity(0.18) }
        return hovering ? Color.white.opacity(0.05) : .clear
    }
}
