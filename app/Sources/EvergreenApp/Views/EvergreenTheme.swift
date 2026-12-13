import AppKit
import SwiftUI

enum EvergreenTheme {
    /// Botanical emerald accent adapting to Light and Dark macOS appearances.
    static let accent = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(red: 0.22, green: 0.78, blue: 0.50, alpha: 1)
            : NSColor(red: 0.09, green: 0.50, blue: 0.31, alpha: 1)
    })

    static let heroGradient = LinearGradient(
        colors: [
            Color(red: 0.06, green: 0.19, blue: 0.15),
            Color(red: 0.13, green: 0.30, blue: 0.23),
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    static let heroSpecularRim = LinearGradient(
        colors: [.white.opacity(0.26), .white.opacity(0.08), .white.opacity(0.02)],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    static let canvasBackground = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(white: 0.115, alpha: 1)
            : NSColor(white: 0.962, alpha: 1)
    })

    static let cardBackground = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(white: 0.155, alpha: 1)
            : NSColor(white: 1.0, alpha: 1)
    })

    static let cardBorder = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(white: 1.0, alpha: 0.085)
            : NSColor(white: 0.0, alpha: 0.075)
    })

    static let rowDivider = Color.primary.opacity(0.07)
    static let rowHover = Color.primary.opacity(0.045)
    static let cardCornerRadius: CGFloat = 16
    static let maxContentWidth: CGFloat = 960
}

/// Groups sibling Liquid Glass controls on macOS 26+ for unified optical refraction.
struct EvergreenGlassGroup<Content: View>: View {
    var spacing: CGFloat = 8
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
    }
}

/// Signature pine-and-woodcut header banner with Liquid Glass floating controls.
struct EvergreenHeroBanner<Trailing: View, Footer: View>: View {
    let eyebrow: String
    let title: String
    let subtitle: String?
    var titleAccessibilityID: String?
    var progress: (current: Int, total: Int)?
    var progressFraction: Double?
    var isBusy = false
    var busyAccessibilityLabel = "Working"
    @ViewBuilder let trailing: () -> Trailing
    @ViewBuilder let footer: () -> Footer

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center, spacing: 18) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 7) {
                        Text(eyebrow.uppercased())
                            .font(.caption2.weight(.semibold))
                            .tracking(1.0)
                            .foregroundStyle(.white.opacity(0.68))
                        if isBusy {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(.white)
                                .accessibilityLabel(busyAccessibilityLabel)
                        }
                    }
                    Text(title)
                        .font(.system(size: 28, weight: .regular, design: .serif))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .modifier(OptionalAccessibilityID(id: titleAccessibilityID))
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.78))
                            .lineLimit(2)
                    }
                    if let fraction = resolvedProgressFraction {
                        ProgressView(value: min(max(fraction, 0), 1), total: 1)
                            .progressViewStyle(.linear)
                            .tint(.white)
                            .frame(maxWidth: 280)
                            .padding(.top, 4)
                            .accessibilityLabel("Update progress")
                    }
                }
                Spacer(minLength: 12)
                EvergreenGlassGroup(spacing: 10) {
                    trailing()
                }
            }
            footer()
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            ZStack(alignment: .trailing) {
                EvergreenTheme.heroGradient
                GrowthRings()
                    .frame(maxWidth: 250)
                    .mask(LinearGradient(colors: [.clear, .white.opacity(0.92)], startPoint: .leading, endPoint: .trailing))
            }
            .clipShape(RoundedRectangle(cornerRadius: EvergreenTheme.cardCornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: EvergreenTheme.cardCornerRadius, style: .continuous)
                    .strokeBorder(EvergreenTheme.heroSpecularRim, lineWidth: 1)
            )
        }
    }

    private var resolvedProgressFraction: Double? {
        if let progress {
            let total = Double(max(progress.total, 1))
            let completed = Double(max(progress.current - 1, 0))
            let step = min(max(progressFraction ?? 0, 0), 1)
            return (completed + step) / total
        }
        return progressFraction
    }
}

extension EvergreenHeroBanner where Footer == EmptyView {
    init(eyebrow: String, title: String, subtitle: String?, titleAccessibilityID: String? = nil,
         progress: (current: Int, total: Int)? = nil, progressFraction: Double? = nil,
         isBusy: Bool = false, busyAccessibilityLabel: String = "Working",
         @ViewBuilder trailing: @escaping () -> Trailing) {
        self.eyebrow = eyebrow
        self.title = title
        self.subtitle = subtitle
        self.titleAccessibilityID = titleAccessibilityID
        self.progress = progress
        self.progressFraction = progressFraction
        self.isBusy = isBusy
        self.busyAccessibilityLabel = busyAccessibilityLabel
        self.trailing = trailing
        self.footer = { EmptyView() }
    }
}

private struct OptionalAccessibilityID: ViewModifier {
    let id: String?

    func body(content: Content) -> some View {
        if let id {
            content.accessibilityIdentifier(id)
        } else {
            content
        }
    }
}

/// Interactive Liquid Glass pill button floating over the pine hero banners.
struct HeroButtonStyle: ButtonStyle {
    var prominent: Bool = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let label = configuration.label
            .font(.callout.weight(.medium))
            .padding(.horizontal, 15)
            .padding(.vertical, 8)
            .foregroundStyle(prominent ? Color(red: 0.05, green: 0.18, blue: 0.13) : .white)

        Group {
            if #available(macOS 26.0, *) {
                if prominent {
                    label
                        .background(Color.white.opacity(isEnabled ? 0.92 : 0.45), in: Capsule())
                        .glassEffect(isEnabled ? .clear.interactive() : .clear, in: .capsule)
                } else {
                    label
                        .background(Color.white.opacity(isEnabled ? 0.13 : 0.06), in: Capsule())
                        .overlay(Capsule().strokeBorder(.white.opacity(isEnabled ? 0.24 : 0.10), lineWidth: 0.75))
                        .glassEffect(isEnabled ? .clear.interactive() : .clear, in: .capsule)
                }
            } else {
                label
                    .background {
                        Capsule()
                            .fill(prominent
                                  ? Color.white.opacity(configuration.isPressed && isEnabled ? 0.82 : (isEnabled ? 0.96 : 0.45))
                                  : Color.white.opacity(configuration.isPressed && isEnabled ? 0.24 : (isEnabled ? 0.15 : 0.08)))
                    }
                    .overlay {
                        if !prominent {
                            Capsule().strokeBorder(.white.opacity(isEnabled ? 0.22 : 0.10), lineWidth: 0.75)
                        }
                    }
            }
        }
        .opacity(isEnabled ? 1 : 0.62)
        .scaleEffect(configuration.isPressed && isEnabled ? 0.98 : 1)
        .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// Refined emerald-tinted action pill for per-row direct updates inside content cards.
struct RowPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.semibold))
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .foregroundStyle(isHovered && isEnabled ? .white : EvergreenTheme.accent)
            .background {
                Capsule()
                    .fill(isHovered && isEnabled
                          ? EvergreenTheme.accent.opacity(configuration.isPressed && isEnabled ? 0.85 : 1.0)
                          : EvergreenTheme.accent.opacity(configuration.isPressed && isEnabled ? 0.24 : 0.13))
            }
            .overlay {
                Capsule()
                    .strokeBorder(EvergreenTheme.accent.opacity(isHovered && isEnabled ? 0 : 0.30), lineWidth: 0.75)
            }
            .opacity(isEnabled ? 1 : 0.45)
            .scaleEffect(configuration.isPressed && isEnabled ? 0.98 : 1)
            .animation(.easeOut(duration: 0.12), value: isHovered)
            .animation(.easeOut(duration: 0.10), value: configuration.isPressed)
            .onHover { isHovered = $0 }
    }
}

/// Floating navigation button using native Liquid Glass on macOS 26+ and bordered fallback earlier.
struct FloatingGlassButtonStyle: ViewModifier {
    var controlSize: ControlSize = .regular

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
                .buttonStyle(.glass)
                .controlSize(controlSize)
        } else {
            content
                .buttonStyle(.bordered)
                .controlSize(controlSize)
        }
    }
}

extension View {
    func floatingGlassButton(size: ControlSize = .regular) -> some View {
        modifier(FloatingGlassButtonStyle(controlSize: size))
    }
}

/// Selectable Liquid Glass filter chip embedded in hero banners.
struct HeroFilterChip: View {
    let title: String
    let count: Int?
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            let content = HStack(spacing: 5) {
                Text(title)
                if let count {
                    Text("\(count)")
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(isSelected ? Color.black.opacity(0.14) : Color.white.opacity(0.16), in: Capsule())
                }
            }
            .font(.caption.weight(.medium))
            .padding(.horizontal, 11)
            .padding(.vertical, 5.5)
            .foregroundStyle(isSelected ? Color(red: 0.05, green: 0.18, blue: 0.13) : .white.opacity(0.92))

            if #available(macOS 26.0, *) {
                if isSelected {
                    content
                        .background(Color.white.opacity(0.92), in: Capsule())
                        .glassEffect(.clear.interactive(), in: .capsule)
                } else {
                    content
                        .background(Color.white.opacity(0.11), in: Capsule())
                        .overlay(Capsule().strokeBorder(.white.opacity(0.20), lineWidth: 0.5))
                        .glassEffect(.clear.interactive(), in: .capsule)
                }
            } else {
                content
                    .background(isSelected ? Color.white.opacity(0.95) : Color.white.opacity(0.11), in: Capsule())
                    .overlay(Capsule().strokeBorder(.white.opacity(isSelected ? 0 : 0.16), lineWidth: 0.5))
            }
        }
        .buttonStyle(.plain)
    }
}

/// Elevated grouped card container with subtle specular top edge.
struct EvergreenCard<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            content()
        }
        .background(EvergreenTheme.cardBackground,
                    in: RoundedRectangle(cornerRadius: EvergreenTheme.cardCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: EvergreenTheme.cardCornerRadius, style: .continuous)
                .strokeBorder(EvergreenTheme.cardBorder, lineWidth: 0.75)
        )
        .clipShape(RoundedRectangle(cornerRadius: EvergreenTheme.cardCornerRadius, style: .continuous))
    }
}

/// Clean inline version display, highlighting target versions on available upgrades.
struct VersionDiffView: View {
    let installed: String
    let offered: String?
    var prefix: String? = nil

    var body: some View {
        HStack(spacing: 5) {
            if let prefix, !prefix.isEmpty {
                Text(prefix)
                    .foregroundStyle(.tertiary)
                Text("·")
                    .foregroundStyle(.quaternary)
            }
            Text(installed.isEmpty ? "Version unavailable" : installed)
                .foregroundStyle(.secondary)
            if let offered, !offered.isEmpty, offered != installed {
                Image(systemName: "arrow.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
                Text(offered)
                    .fontWeight(.medium)
                    .foregroundStyle(EvergreenTheme.accent)
            }
        }
        .font(.caption)
        .monospacedDigit()
        .lineLimit(1)
        .truncationMode(.middle)
    }
}

/// Subtle hover highlight for rows inside cards and popovers.
struct HoverRowBackground: ViewModifier {
    var cornerRadius: CGFloat = 0
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(isHovered ? EvergreenTheme.rowHover : .clear)
            )
            .onHover { isHovered = $0 }
    }
}

extension View {
    func hoverRowHighlight(cornerRadius: CGFloat = 0) -> some View {
        modifier(HoverRowBackground(cornerRadius: cornerRadius))
    }
}
