import SwiftUI

/// A bespoke row matching ListRow styling, but with a custom trailing view
/// (Switch / Badge / etc.) that ListRow does not support.
struct ProfileTrailingRow<Trailing: View>: View {
    @Environment(\.docsTheme) private var theme
    @Environment(\.docsRowGutter) private var rowGutter
    @ScaledMetric(relativeTo: .body) private var iconWidth: CGFloat = 24
    var icon: MaterialIcon? = nil
    let title: String
    /// False when the trailing control already carries `title` as its own accessibility label (a
    /// pop-up `Picker`): merging would hide its action, so the visible title is hidden instead.
    var mergesForAccessibility = true
    let trailing: Trailing

    init(
        icon: MaterialIcon? = nil, title: String, mergesForAccessibility: Bool = true,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.icon = icon
        self.title = title
        self.mergesForAccessibility = mergesForAccessibility
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: DocsSpacing.spaceSM) {
            if let icon {
                MaterialSymbol(icon, size: 24)
                    .foregroundStyle(theme.colors.textSecondary)
                    .frame(width: iconWidth)
            }

            Text(title)
                .font(DocsFont.body)
                .foregroundStyle(theme.colors.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(!mergesForAccessibility)

            Spacer()

            trailing
        }
        .padding(.horizontal, rowGutter)
        .frame(minHeight: DocsSpacing.rowMinHeight)
        // Callers wrap this in a plain `Button` (the server row opens the
        // disconnect confirmation), which hit-tests only what its label draws —
        // so without this the gap between the title and the trailing badge is
        // dead. Harmless on the rows whose trailing control is a `Switch`: that
        // control is in front and still takes its own taps.
        .contentShape(Rectangle())
        // Merge the title with the trailing control so VoiceOver announces which
        // setting a switch controls (otherwise it reads a bare "switch").
        .accessibilityElement(children: mergesForAccessibility ? .combine : .contain)
    }
}
