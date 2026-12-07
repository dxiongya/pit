import SwiftUI

/// A single card in the grid. Layout depends on item type:
/// image/video show the thumbnail; link shows og image (or a domain-letter
/// color block) + title + 2-line summary; text shows the first lines.
struct ItemCardView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let item: Item
    let collection: PitCollection?
    let tags: [PitTag]

    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .animation(reduceMotion ? nil : Motion.easeOut250, value: item.thumbPath)
            content
            footer
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card))
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.card)
                .fill(Theme.Colors.surface)
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card)
                    .fill(hovering ? Theme.Colors.surfaceHover : .clear)))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.card)
                .strokeBorder(hovering ? Theme.Colors.strokeHover : Theme.Colors.strokeSubtle))
        .shadow(color: .black.opacity(0.3), radius: 10, y: 4)
        .overlay(alignment: .topTrailing) {
            if item.status == .pending || item.status == .enriching {
                ProgressView()
                    .controlSize(.small)
                    .padding(8)
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : Motion.easeOut200, value: item.status)
        .animation(reduceMotion ? nil : Motion.easeOut150, value: hovering)
        .onHover { hovering = $0 }
    }

    // MARK: - Header (visual area)

    @ViewBuilder
    private var header: some View {
        switch item.type {
        case .image, .video:
            if let thumbURL = item.thumbURL, let image = NSImage(contentsOf: thumbURL) {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(maxWidth: .infinity)
                    .frame(height: 140)
                    .clipped()
                    .transition(.opacity)
                    .overlay(alignment: .bottomLeading) {
                        if item.type == .video {
                            Image(systemName: "play.fill")
                                .font(.caption)
                                .padding(6)
                                .background(.black.opacity(0.6), in: .circle)
                                .padding(8)
                        }
                    }
            } else {
                placeholder(icon: item.type == .video ? "film" : "photo")
            }
        case .link:
            if let thumbURL = item.thumbURL, let image = NSImage(contentsOf: thumbURL) {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(maxWidth: .infinity)
                    .frame(height: 110)
                    .clipped()
                    .transition(.opacity)
            } else {
                domainBlock
            }
        case .text:
            EmptyView()
        }
    }

    /// Colored block with the domain's first letter, used when no og image exists.
    private var domainBlock: some View {
        let host = item.contentText.flatMap { URL(string: $0)?.host } ?? "?"
        return ZStack {
            Palette.color(for: host).opacity(0.25)
            Text(String(host.prefix(1)).uppercased())
                .font(.system(size: 34, weight: .bold, design: .rounded))
                .foregroundStyle(Palette.color(for: host))
        }
        .frame(maxWidth: .infinity)
        .frame(height: 90)
    }

    private func placeholder(icon: String) -> some View {
        ZStack {
            Theme.Colors.field
            Image(systemName: icon)
                .font(.title2)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 110)
    }

    // MARK: - Body text

    @ViewBuilder
    private var content: some View {
        VStack(alignment: .leading, spacing: 5) {
            if item.type == .text {
                Text(item.contentText ?? "")
                    .font(.callout)
                    .foregroundStyle(.primary.opacity(0.85))
                    .lineLimit(6)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(item.title ?? fallbackTitle)
                    .font(Theme.Fonts.cardTitle)
                    .lineLimit(2)
                if let summary = item.summary, !summary.isEmpty {
                    Text(summary)
                        .font(Theme.Fonts.caption)
                        .lineSpacing(2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                } else if item.type == .link, let host = item.contentText.flatMap({ URL(string: $0)?.host }) {
                    Text(host)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }

    private var fallbackTitle: String {
        switch item.type {
        case .image: return "图片"
        case .video: return "视频"
        case .link: return "链接"
        case .text: return "笔记"
        }
    }

    // MARK: - Footer (collection badge + tags)

    private var footer: some View {
        HStack(spacing: 6) {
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
            ForEach(tags) { tag in
                Text("#\(tag.name)")
                    .font(Theme.Fonts.count)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Theme.Colors.field, in: .capsule)
            }
            Spacer()
            Text(Date(timeIntervalSince1970: item.createdAt),
                 format: .dateTime.month().day().hour().minute())
                .font(Theme.Fonts.count)
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
    }
}
