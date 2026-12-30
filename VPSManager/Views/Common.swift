import AppKit
import SwiftUI

func copyToClipboard(_ string: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(string, forType: .string)
}

extension View {
    /// Shows an alert whenever `message` becomes non-nil.
    func errorAlert(_ title: String = "Ошибка", message: Binding<String?>) -> some View {
        alert(
            title,
            isPresented: Binding(get: { message.wrappedValue != nil }, set: { if !$0 { message.wrappedValue = nil } }),
            presenting: message.wrappedValue
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { text in
            Text(text)
        }
    }
}

// MARK: - Design tokens

/// Shared metrics so every panel, card and banner looks the same.
enum Theme {
    static let cornerRadius: CGFloat = 10
    /// 8pt spacing scale: every gap and padding comes from one of these six steps.
    static let spaceXS: CGFloat = 4
    static let spaceS: CGFloat = 8
    static let spaceM: CGFloat = 12
    static let spaceL: CGFloat = 16
    static let spaceXL: CGFloat = 24
    static let spaceXXL: CGFloat = 32
    static let panelPadding: CGFloat = spaceL
    static let spacing: CGFloat = spaceL
    static let gridSpacing: CGFloat = 10
    static let cardHeight: CGFloat = 112

    /// Widest split screen («SSH-ключи», «Команды») needs 660 pt plus a divider.
    static let detailMinWidth: CGFloat = 680
    /// Widest sidebar (290) next to the narrowest detail column.
    static let windowMinWidth: CGFloat = 980
    static let windowMinHeight: CGFloat = 560

    static let windowBackground = Color(red: 0.075, green: 0.09, blue: 0.115)
    static let sidebarBackground = Color(red: 0.105, green: 0.125, blue: 0.16)
    static let surface = Color(red: 0.125, green: 0.14, blue: 0.155)
    static let surfaceRaised = Color(red: 0.17, green: 0.18, blue: 0.19)
    static let sidebarSelection = Color(red: 0.28, green: 0.31, blue: 0.37)
    static let border = Color.white.opacity(0.12)
    static let accent = Color(red: 0.24, green: 0.58, blue: 0.96)

    /// Motion: one curve and duration for bars, banners and hovers.
    static let motion = Animation.snappy(duration: 0.35)
}

/// Semantic state of a metric or object: green = normal, orange = warning, red = problem, gray = no data.
enum Health: Equatable, Sendable {
    case normal, warning, critical, neutral

    var color: Color {
        switch self {
        case .normal: .green
        case .warning: .orange
        case .critical: .red
        case .neutral: .secondary
        }
    }

    var symbol: String {
        switch self {
        case .normal: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .critical: "xmark.octagon.fill"
        case .neutral: "circle.dashed"
        }
    }

    /// Resource usage: 75% and above is a warning, 90% and above is a problem.
    static func usage(_ percent: Double) -> Health {
        percent >= 90 ? .critical : percent >= 75 ? .warning : .normal
    }
}

extension ServerStatus {
    var health: Health {
        switch self {
        case .unknown: .neutral
        case .online: .normal
        case .offline(_, let hostReachable): hostReachable ? .warning : .critical
        }
    }

    var summary: String {
        switch self {
        case .unknown: "Нет данных"
        case .online: "Онлайн"
        case .offline(let reason, let reachable):
            (reachable ? "Хост отвечает, но SSH недоступен: " : "Хост недоступен: ") + reason
        }
    }
}

// MARK: - Panels

private struct PanelModifier: ViewModifier {
    let tint: Color?
    let padding: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous)
        content
            .padding(padding)
            .background(shape.fill(Theme.surface))
            .overlay {
                if let tint { shape.fill(tint.opacity(0.07)) }
            }
            .overlay {
                shape.strokeBorder(tint?.opacity(0.38) ?? Theme.border, lineWidth: 1)
            }
    }
}

extension View {
    /// The one panel style used on every screen: same radius, padding and a thin border.
    /// `tint` colors the border and background subtly (for warnings and problems).
    func panel(tint: Color? = nil, padding: CGFloat = Theme.panelPadding) -> some View {
        modifier(PanelModifier(tint: tint, padding: padding))
    }
}

struct SectionCard<Content: View>: View {
    let title: String
    var systemImage: String?
    var tint: Color?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.spaceM) {
            Label {
                Text(title).font(.headline.weight(.semibold))
            } icon: {
                if let systemImage {
                    Image(systemName: systemImage).foregroundStyle(tint ?? Theme.accent)
                }
            }
            .labelStyle(SectionTitleLabelStyle(hasIcon: systemImage != nil))
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .panel(tint: tint)
    }
}

private struct SectionTitleLabelStyle: LabelStyle {
    let hasIcon: Bool

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: Theme.spaceS) {
            if hasIcon { configuration.icon }
            configuration.title
        }
    }
}

/// Full-width message with a state icon, used for server status and warnings.
struct NoticeBanner<Trailing: View>: View {
    let health: Health
    let title: String
    var message: String?
    var systemImage: String?
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .center, spacing: Theme.spaceM) {
            Image(systemName: systemImage ?? health.symbol)
                .font(.title3)
                .foregroundStyle(health.color)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: Theme.spaceXS) {
                Text(title).font(.headline.weight(.semibold))
                if let message {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(6)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: Theme.spaceM)
            trailing
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .panel(tint: health == .neutral ? nil : health.color)
        // Status flips (online -> offline, warning -> critical) crossfade instead of snapping.
        .animation(Theme.motion, value: health)
    }
}

extension NoticeBanner where Trailing == EmptyView {
    init(health: Health, title: String, message: String? = nil, systemImage: String? = nil) {
        self.init(health: health, title: title, message: message, systemImage: systemImage) { EmptyView() }
    }
}

/// Metric card. Every card has the same height and layout, so grids stay even.
struct MetricCard: View {
    let title: String
    let systemImage: String
    let value: String
    var detail: String?
    /// 0...1, shown as a bar colored by `health`.
    var progress: Double?
    var health: Health = .neutral
    /// Icon color; defaults to the neutral accent and switches to the state color on warnings/problems.
    var iconTint: Color?

    private static let padding: CGFloat = 14

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.spaceS) {
            HStack(spacing: Theme.spaceS) {
                Image(systemName: systemImage)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(resolvedIconTint)
                    .frame(width: 18)
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Text(value)
                .font(.title2.monospacedDigit().weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Group {
                if let progress {
                    HealthBar(value: progress, health: health)
                } else {
                    Color.clear
                }
            }
            .frame(height: 6)
            Text(detail ?? " ")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: Theme.cardHeight - 2 * Self.padding, alignment: .topLeading)
        .panel(padding: Self.padding)
        .accessibilityElement(children: .combine)
    }

    private var resolvedIconTint: Color {
        switch health {
        case .warning, .critical: health.color
        default: iconTint ?? Theme.accent
        }
    }
}

/// Slim progress bar colored by state. Drawn by hand so the color is the same in active and inactive windows.
struct HealthBar: View {
    let value: Double
    let health: Health

    var body: some View {
        let fraction = min(1, max(0, value))
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.12))
                if fraction > 0 {
                    Capsule()
                        .fill(health == .neutral ? Theme.accent : health.color)
                        .frame(width: max(proxy.size.height, proxy.size.width * fraction))
                }
            }
        }
        .frame(height: 6)
        // Metric updates glide instead of jumping between poll intervals.
        .animation(Theme.motion, value: fraction)
        .animation(Theme.motion, value: health)
        .accessibilityElement()
        .accessibilityValue(Text(Format.percent(fraction * 100)))
    }
}

/// Small rounded label with a state dot. Text stays primary for contrast on both themes.
struct StatusPill: View {
    let text: String
    let health: Health

    var body: some View {
        HStack(spacing: Theme.spaceXS) {
            Circle().fill(health.color).frame(width: 6, height: 6)
            Text(text).font(.caption.weight(.medium))
        }
        .padding(.horizontal, Theme.spaceS)
        .padding(.vertical, 2)
        .background(health.color.opacity(0.16), in: Capsule())
        .foregroundStyle(.primary)
    }
}

/// One line of status text with a state icon; text stays primary so it is readable on both themes.
struct StateRow: View {
    let health: Health
    let text: String
    var symbol: String?

    var body: some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: symbol ?? health.symbol).foregroundStyle(health.color)
        }
    }
}

/// Centered explanation for an empty or unavailable section.
struct PanelEmptyState<Actions: View>: View {
    let title: String
    let message: String
    let systemImage: String
    var health: Health = .neutral
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(spacing: Theme.spaceS) {
            Image(systemName: systemImage)
                .font(.system(size: 30, weight: .regular))
                .foregroundStyle(health == .neutral ? Color.secondary : health.color)
                .padding(.bottom, 2)
            Text(title).font(.headline)
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 420)
            actions
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 18)
    }
}

extension PanelEmptyState where Actions == EmptyView {
    init(title: String, message: String, systemImage: String, health: Health = .neutral) {
        self.init(title: title, message: message, systemImage: systemImage, health: health) { EmptyView() }
    }
}

// MARK: - Action buttons

enum ActionTone {
    case neutral, start, stop

    var tint: Color? {
        switch self {
        case .neutral: nil
        case .start: Health.normal.color
        case .stop: Health.critical.color
        }
    }
}

/// Compact bordered button: restrained green for starting, red for stopping, neutral otherwise.
struct ToneButton: View {
    let title: String
    let systemImage: String
    var tone: ActionTone = .neutral
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
        }
        .buttonStyle(ToneButtonStyle(tint: tone.tint))
    }
}

/// Small rounded button. A tint colors the label and adds a faint fill and border; without one it stays neutral.
struct ToneButtonStyle: ButtonStyle {
    let tint: Color?
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        configuration.label
            .font(.caption.weight(.medium))
            .labelStyle(.titleAndIcon)
            .foregroundStyle(tint ?? Color.primary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(shape.fill((tint ?? Color.primary).opacity(fillOpacity(pressed: configuration.isPressed))))
            .overlay(shape.strokeBorder((tint ?? Color.primary).opacity(tint == nil ? 0.18 : 0.35), lineWidth: 0.5))
            .opacity(isEnabled ? 1 : 0.45)
            .contentShape(shape)
            .onHover { hovering in
                guard isEnabled else { return }
                withAnimation(Theme.motion) { self.hovering = hovering }
            }
    }

    private func fillOpacity(pressed: Bool) -> Double {
        if pressed { return 0.22 }
        return hovering ? 0.15 : 0.09
    }
}

// MARK: - Formatting

enum Format {
    private static let ru = Locale(identifier: "ru_RU")

    /// Binary units with Russian names (`ByteCountFormatter` follows the system language and prints "Zero KB").
    static func bytes(_ value: UInt64) -> String {
        let units = ["Б", "КБ", "МБ", "ГБ", "ТБ", "ПБ"]
        var scaled = Double(value)
        var index = 0
        while scaled >= 1024, index < units.count - 1 {
            scaled /= 1024
            index += 1
        }
        if index == 0 { return "\(value) Б" }
        return decimal(scaled, fractionDigits: scaled < 10 ? 1 : 0) + " " + units[index]
    }

    static func rate(_ bytesPerSecond: Double?) -> String {
        guard let bytesPerSecond else { return "—" }
        guard bytesPerSecond.isFinite, bytesPerSecond >= 1 else { return "0 Б/с" }
        return bytes(UInt64(min(bytesPerSecond, Double(UInt64.max / 2)))) + "/с"
    }

    static func percent(_ value: Double?) -> String {
        guard let value else { return "—" }
        return String(format: "%.0f%%", value)
    }

    /// Number with a Russian decimal comma.
    static func decimal(_ value: Double, fractionDigits: Int) -> String {
        String(format: "%.\(fractionDigits)f", locale: ru, value)
    }

    static func uptime(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        let days = total / 86400
        let hours = (total % 86400) / 3600
        let minutes = (total % 3600) / 60
        if days > 0 { return "\(days) д \(hours) ч" }
        if hours > 0 { return "\(hours) ч \(minutes) мин" }
        return "\(minutes) мин"
    }

    /// Russian plural form: 1 день, 2 дня, 5 дней.
    static func plural(_ n: Int, _ one: String, _ few: String, _ many: String) -> String {
        let mod100 = abs(n) % 100
        let mod10 = abs(n) % 10
        if mod100 >= 11, mod100 <= 14 { return many }
        switch mod10 {
        case 1: return one
        case 2...4: return few
        default: return many
        }
    }
}
