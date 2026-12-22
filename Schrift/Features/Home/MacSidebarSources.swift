import SwiftUI

/// What the Mac sidebar lists under its sources: the user's own documents or those shared with them.
enum MacSidebarSource: Hashable, CaseIterable {
    case documents
    case shared
}

/// The Mac sidebar's source rows, in place of the iPhone and iPad tab bar.
struct MacSidebarSources: View {
    @Binding var selection: MacSidebarSource
    @Environment(\.docsTheme) private var theme
    @Environment(LocalizationStore.self) private var loc

    var body: some View {
        VStack(spacing: DocsSpacing.space4xs) {
            ForEach(MacSidebarSource.allCases, id: \.self) { source in
                row(source)
            }
        }
        .padding(.horizontal, DocsSpacing.gutter)
        .padding(.top, DocsSpacing.space3xs)
        .padding(.bottom, DocsSpacing.spaceXS)
        .background(theme.colors.surfaceSunken)
    }

    private func row(_ source: MacSidebarSource) -> some View {
        let isSelected = selection == source
        return Button {
            selection = source
        } label: {
            HStack(spacing: DocsSpacing.spaceXS) {
                MaterialSymbol(source == .documents ? .description : .group, size: 16)
                    .foregroundStyle(isSelected ? theme.colors.brandFill : theme.colors.textSecondary)
                Text(loc[source == .documents ? .mac_sidebar_documents : .shared_title])
                    .font(DocsFont.subhead)
                    .foregroundStyle(theme.colors.textPrimary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, DocsSpacing.spaceXS)
            .frame(minHeight: DocsSpacing.controlHeight)
            .background(
                isSelected ? theme.colors.sidebarSelection : .clear,
                in: RoundedRectangle(cornerRadius: DocsRadius.md, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// The Mac sidebar's width band. Its narrowest end also sets the window's own minimum width.
enum MacSidebarWidth {
    static let minimum: CGFloat = 260
    static let ideal: CGFloat = 320
    static let maximum: CGFloat = 420
}

extension View {
    /// The Mac sidebar's width; the iPad keeps the system's.
    @ViewBuilder func macSidebarWidth() -> some View {
        if DocsPlatform.isMac {
            navigationSplitViewColumnWidth(
                min: MacSidebarWidth.minimum, ideal: MacSidebarWidth.ideal, max: MacSidebarWidth.maximum)
        } else {
            self
        }
    }
}

#Preview("Light") {
    MacSidebarSources(selection: .constant(.documents)).environment(LocalizationStore())
}

#Preview("Dark") {
    MacSidebarSources(selection: .constant(.shared)).environment(LocalizationStore())
        .preferredColorScheme(.dark)
}
