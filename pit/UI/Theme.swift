import SwiftUI

extension Color {
    init?(hex: String) {
        var string = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if string.hasPrefix("#") { string.removeFirst() }
        guard string.count == 6, let value = UInt64(string, radix: 16) else { return nil }
        self.init(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255)
    }
}

// MARK: - Design tokens (single source of truth; see DESIGN.md)

enum Theme {
    enum Colors {
        /// Main window background (near-black).
        static let bg = Color(hex: "#1B1B1E")!
        /// Sidebar background, slightly deeper than bg.
        static let sidebar = Color(hex: "#17171A")!
        /// Card / panel / floating surface.
        static let surface = Color(hex: "#26262B")!
        /// Hover tint layered on top of surface.
        static let surfaceHover = Color.white.opacity(0.03)
        /// Input fields, chips, subtle fills.
        static let field = Color.white.opacity(0.06)
        /// Active/selected chip fill.
        static let fieldActive = Color.white.opacity(0.10)
        /// Default hairline stroke (never solid gray).
        static let strokeSubtle = Color.white.opacity(0.08)
        /// Hover stroke.
        static let strokeHover = Color.white.opacity(0.18)
        /// Selected chip stroke.
        static let strokeActive = Color.white.opacity(0.25)
        /// Coral accent: sidebar selection capsule, primary buttons, highlights.
        static let accent = Color(hex: "#F26D5A")!
        /// Semantic colors.
        static let success = Color(hex: "#32D74B")!
        static let error = Color(hex: "#FF453A")!
    }

    /// Dot colors for item types (chips, badges).
    enum TypeColors {
        static let image = Color(hex: "#FF375F")!
        static let video = Color(hex: "#BF5AF2")!
        static let link = Color(hex: "#64D2FF")!
        static let text = Color(hex: "#FFD60A")!

        static func dot(for type: ItemType) -> Color {
            switch type {
            case .image: return image
            case .video: return video
            case .link: return link
            case .text: return text
            }
        }
    }

    enum Radius {
        static let control: CGFloat = 8
        static let card: CGFloat = 12
        /// Floating panels (⌘K) — bigger for the glass look.
        static let panel: CGFloat = 18
    }

    /// 8pt grid: all spacing is a multiple of 4.
    enum Spacing {
        static let xs: CGFloat = 4
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
        static let xl: CGFloat = 20
        static let xxl: CGFloat = 24
    }

    /// Layout metrics (see DESIGN.md).
    enum Layout {
        static let sidebarMinWidth: CGFloat = 250
        static let sidebarIdealWidth: CGFloat = 260
        static let sidebarMaxWidth: CGFloat = 320
        static let sidebarRowHeight: CGFloat = 36
        static let sidebarIconSize: CGFloat = 14
        static let gridMinColumn: CGFloat = 240
        static let gridMaxColumn: CGFloat = 340
        static let gridSpacing: CGFloat = 20
        /// Unified content margin: top bar, grid, cards' outer edges all align to it.
        static let contentMargin: CGFloat = 20
        static let searchFieldHeight: CGFloat = 33
    }

    enum Fonts {
        /// Sheet / panel titles.
        static let sheetTitle = Font.title3.weight(.semibold)
        /// Card title (white semibold).
        static let cardTitle = Font.body.weight(.semibold)
        /// Body text.
        static let body = Font.callout
        /// Summaries, captions, timestamps.
        static let caption = Font.caption
        /// Counts and tiny labels (tabular digits keep counters aligned).
        static let count = Font.caption2.monospacedDigit()
        /// Sidebar section headers (gray, small).
        static let sectionHeader = Font.caption.weight(.medium)
        /// Sidebar rows.
        static let sidebarRow = Font.body
    }
}

// MARK: - Button styles

extension ButtonStyle where Self == PitPrimaryButtonStyle {
    /// Coral filled primary action (创建 / 完成 / 保存).
    static var pitPrimary: PitPrimaryButtonStyle { PitPrimaryButtonStyle() }
}

extension ButtonStyle where Self == PitSecondaryButtonStyle {
    /// Stroked secondary action (取消 / 关闭).
    static var pitSecondary: PitSecondaryButtonStyle { PitSecondaryButtonStyle() }
}

struct PitPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.Fonts.body)
            .padding(.horizontal, Theme.Spacing.lg)
            .padding(.vertical, 6)
            .background(Theme.Colors.accent,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.control))
            .foregroundStyle(.white)
            .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.4)
    }
}

struct PitSecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.Fonts.body)
            .padding(.horizontal, Theme.Spacing.lg)
            .padding(.vertical, 6)
            .background(Theme.Colors.field,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.control))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control)
                .strokeBorder(Theme.Colors.strokeSubtle))
            .foregroundStyle(.primary)
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

// MARK: - Palette (collection color choices, domain blocks)

/// Shared palette for user-facing color choices (collections, domain blocks).
enum Palette {
    static let swatches = [
        "#FF375F", "#FF9F0A", "#FFD60A", "#32D74B",
        "#64D2FF", "#0A84FF", "#BF5AF2", "#8E8E93",
    ]

    /// Deterministic color for a string (e.g. a domain name).
    static func color(for string: String) -> Color {
        var hash = 5381
        for scalar in string.unicodeScalars {
            hash = (hash &* 33) &+ Int(scalar.value)
        }
        return Color(hex: swatches[abs(hash) % swatches.count]) ?? Theme.Colors.accent
    }
}

// MARK: - Motion

/// Unified motion constants (see .agents/skills/review-animations/STANDARDS.md):
/// ease-out / critically-damped springs only, all ≤300ms. Callers must gate
/// on `accessibilityReduceMotion` where marked.
enum Motion {
    static let uiSpring = Animation.spring(response: 0.3, dampingFraction: 1.0)
    static let uiSpringFast = Animation.spring(response: 0.25, dampingFraction: 1.0)
    static let easeOut150 = Animation.easeOut(duration: 0.15)
    static let easeOut200 = Animation.easeOut(duration: 0.2)
    static let easeOut250 = Animation.easeOut(duration: 0.25)
}
