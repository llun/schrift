import SwiftUI

/// Creates or retargets a `[label](url)`.
///
/// Deliberately not backed by a view model: it does no networking and owns no
/// state beyond two text fields, which are seeded from the request and handed
/// back on save. `EditorViewModel` does the validation and the string surgery.
struct LinkEditorSheet: View {
    @Environment(\.docsTheme) private var theme
    let request: EditorViewModel.LinkEditorRequest
    /// Returns false when the destination cannot be embedded safely, which
    /// keeps the sheet open with the field marked.
    let onSave: (String, String) -> Bool
    let onRemove: (() -> Void)?
    let onCancel: () -> Void

    @State private var label: String
    @State private var url: String
    @State private var showsURLError = false

    @Environment(LocalizationStore.self) private var loc

    init(
        request: EditorViewModel.LinkEditorRequest,
        onSave: @escaping (String, String) -> Bool,
        onRemove: (() -> Void)? = nil,
        onCancel: @escaping () -> Void
    ) {
        self.request = request
        self.onSave = onSave
        self.onRemove = onRemove
        self.onCancel = onCancel
        _label = State(initialValue: request.label)
        _url = State(initialValue: request.url)
    }

    private var isEditingExistingLink: Bool { request.span != nil }

    private var canSave: Bool { linkEditorCanSave(url: url) }

    /// The Save button's action, and Return's: Return saves no more than the button does.
    private func save() {
        guard canSave else { return }
        showsURLError = !onSave(label, url)
    }

    var body: some View {
        NavigationStack {
            // Scrollable: two labelled fields with helper/error text plus the
            // keyboard already fill the fixed `.medium` detent, and at larger
            // text sizes the address field would drop below the fold.
            ScrollView {
                VStack(alignment: .leading, spacing: DocsSpacing.spaceBase) {
                    DocsTextField(
                        label: loc[.editor_link_text_label],
                        text: $label,
                        placeholder: loc[.editor_link_text_placeholder],
                        helper: loc[.editor_link_text_helper]
                    )

                    DocsTextField(
                        label: loc[.editor_link_address_label],
                        text: Binding(
                            get: { url },
                            set: {
                                url = $0
                                showsURLError = false
                            }),
                        placeholder: loc[.editor_link_address_placeholder],
                        error: showsURLError ? loc[.editor_link_address_error] : nil,
                        // The address is what the sheet is for, and on the Mac and the iPad nothing is focused
                        // when it opens: without this the field has to be clicked before typing.
                        autoFocus: DocsPlatform.returnActs
                    )
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)

                    if let onRemove, isEditingExistingLink {
                        Button(role: .destructive) {
                            onRemove()
                        } label: {
                            Label {
                                Text(loc[.editor_link_remove])
                            } icon: {
                                MaterialSymbol(.link_off, size: 20)
                            }
                            .font(DocsFont.body)
                            .frame(maxWidth: .infinity, minHeight: DocsSpacing.rowMinHeight, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .padding(.top, DocsSpacing.space2xs)
                    }
                }
                // On the Mac and the iPad Return saves from either field, as the Save button does; the
                // iPhone keeps Return as the keyboard's own.
                .onSubmit { if DocsPlatform.returnActs { save() } }
                .padding(DocsSpacing.gutter)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.colors.surfacePage)
            .navigationTitle(isEditingExistingLink ? loc[.editor_link_edit_title] : loc[.editor_link_add_title])
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(loc[.common_cancel], action: onCancel)
                        .keyboardShortcut(DocsPlatform.isMac ? .cancelAction : nil)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isEditingExistingLink ? loc[.editor_link_save] : loc[.editor_link_add], action: save)
                        .disabled(!canSave)
                }
            }
        }
        .presentationDetents([.medium])
        .presentationBackground(theme.colors.surfacePage)
    }
}

/// Whether the link sheet's Save — and therefore its Return key — acts: an address was entered.
func linkEditorCanSave(url: String) -> Bool {
    !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
}

#Preview("Add") {
    LinkEditorSheet(
        request: .init(blockID: UUID(), span: nil, label: "docs", url: "", range: NSRange(location: 0, length: 4)),
        onSave: { _, _ in true },
        onCancel: {}
    )
    .environment(LocalizationStore())
}

#Preview("Edit") {
    LinkEditorSheet(
        request: .init(
            blockID: UUID(),
            span: InlineLinkSpan(
                range: NSRange(location: 0, length: 24),
                labelRange: NSRange(location: 1, length: 4),
                label: "docs",
                url: "https://docs.llun.dev/"),
            label: "docs",
            url: "https://docs.llun.dev/",
            range: NSRange(location: 0, length: 24)),
        onSave: { _, _ in true },
        onRemove: {},
        onCancel: {}
    )
    .environment(LocalizationStore())
}
