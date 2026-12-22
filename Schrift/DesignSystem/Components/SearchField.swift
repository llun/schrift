import SwiftUI

struct SearchField: View {
    @Environment(\.docsTheme) private var theme
    @Environment(\.docsCanvasRole) private var canvasRole
    @Environment(\.isEnabled) private var isEnabled
    @Binding var text: String
    var placeholder: String = "Search"
    var icon: MaterialIcon = .search
    /// When true, the field takes keyboard focus as it appears (reference
    /// `autoFocus`, used on the Search tab for one-tap search entry).
    var autoFocus: Bool = false
    /// Each change takes keyboard focus (the Mac's Search documents command).
    var focusRequest: Int = 0
    /// Return in the field, which then keeps the focus (the Mac's find steps to the next match).
    /// Nil keeps the keyboard's own Return handling: on iPhone and iPad it puts the keyboard away.
    var onSubmit: (() -> Void)? = nil

    @FocusState private var isFocused: Bool
    private var onSidebar: Bool { canvasRole == .sidebar }
    @Environment(LocalizationStore.self) private var loc

    var body: some View {
        HStack(spacing: DocsSpacing.spaceXS) {
            MaterialSymbol(icon, size: DocsPlatform.isMac ? 18 : 20)
                .foregroundStyle(theme.colors.textTertiary)
            TextField(placeholder, text: $text)
                .font(DocsPlatform.isMac ? DocsFont.footnote : DocsFont.callout)
                .focused($isFocused)
                .onSubmit {
                    guard let onSubmit else { return }
                    onSubmit()
                    // Return must not drop the field: the next Return steps to the next match.
                    // Deferred like `autoFocus`, so the focus is taken back after Return's own.
                    DispatchQueue.main.async { isFocused = true }
                }
            if !text.isEmpty {
                IconButton(icon: .cancel, label: loc[.common_clear_search], size: .small, filled: true) {
                    text = ""
                }
            }
        }
        .padding(.horizontal, DocsSpacing.spaceSM)
        .frame(minHeight: DocsSpacing.controlHeight)
        // On the sunken sidebar a sunken fill vanished (1:1 in dark): there the field takes the
        // page fill with TextField's border and focus ring.
        .background(onSidebar ? theme.colors.surfacePage : theme.colors.surfaceSunken)
        .clipShape(Capsule())
        .overlay {
            if onSidebar {
                Capsule().strokeBorder(isFocused ? theme.colors.brandFill : theme.colors.borderDefault, lineWidth: 1)
                Capsule().inset(by: -1.5)
                    .stroke(theme.colors.borderFocus.opacity(0.25), lineWidth: isFocused ? 3 : 0)
            }
        }
        // Disabled (offline), the edged field would still look ready: dim it as TextField does.
        .opacity(onSidebar && !isEnabled ? 0.6 : 1)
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

#Preview("On the sidebar") {
    @Previewable @State var text = ""
    VStack(spacing: DocsSpacing.spaceBase) {
        SearchField(text: $text, placeholder: "Search documents")
        SearchField(text: .constant("Roadmap"), placeholder: "Search documents")
    }
    .padding()
    .background(DocsColor.surfaceSunken)
    .environment(\.docsCanvasRole, .sidebar)
    .environment(LocalizationStore())
}

#Preview("On the sidebar (dark)") {
    @Previewable @State var text = ""
    SearchField(text: $text, placeholder: "Search documents")
        .padding()
        .background(DocsColor.surfaceSunken)
        .environment(\.docsCanvasRole, .sidebar)
        .environment(LocalizationStore())
        .preferredColorScheme(.dark)
}
