import SwiftUI

struct SearchField: View {
    @Environment(\.docsTheme) private var theme
    @Binding var text: String
    var placeholder: String = "Search"
    var icon: MaterialIcon = .search
    /// When true, the field takes keyboard focus as it appears (reference
    /// `autoFocus`, used on the Search tab for one-tap search entry).
    var autoFocus: Bool = false
    /// Each change takes keyboard focus (the Mac's Search documents command).
    var focusRequest: Int = 0

    @FocusState private var isFocused: Bool
    @Environment(LocalizationStore.self) private var loc

    var body: some View {
        HStack(spacing: DocsSpacing.spaceXS) {
            MaterialSymbol(icon, size: DocsPlatform.isMac ? 16 : 20)
                .foregroundStyle(theme.colors.textTertiary)
            TextField(placeholder, text: $text)
                .font(DocsPlatform.isMac ? DocsFont.footnote : DocsFont.callout)
                .focused($isFocused)
            if !text.isEmpty {
                IconButton(icon: .cancel, label: loc[.common_clear_search], size: .small, filled: true) {
                    text = ""
                }
            }
        }
        .padding(.horizontal, DocsSpacing.spaceSM)
        .frame(minHeight: DocsSpacing.controlHeight)
        .background(theme.colors.surfaceSunken)
        .clipShape(Capsule())
        .onChange(of: focusRequest) { isFocused = true }
        .onAppear {
            // Defer off the current run loop so the field is in the responder
            // chain before we request focus (onAppear-synchronous focus is dropped).
            if autoFocus {
                DispatchQueue.main.async { isFocused = true }
            }
        }
    }
}

#Preview {
    @Previewable @State var text = ""
    SearchField(text: $text)
        .padding()
        .environment(LocalizationStore())
}
