import SwiftUI

/// The chrome both login sheets share: the first sign-in (`ConnectView`) and the re-login sheet
/// (`ReauthenticationSheetView`). They differ only in whose view model answers the login, so the
/// Cancel, the spinner and the error live here once.
///
/// Cancel and the swipe-down end the login; its view model answers a page that reports back
/// afterwards as stale, so nothing is written or signed in. Only the first sign-in shows a
/// page that is loading or failed to.
struct WebLoginSheet<Login: View>: View {
    @Environment(\.docsTheme) private var theme
    @Environment(LocalizationStore.self) private var loc

    private let title: L10nKey
    /// The app is finishing the login: a spinner, and no swipe-down, since the answer it is
    /// waiting on decides the sheet. Cancel stays reachable, and ends the login as any dismiss does.
    private let isConfirming: Bool
    /// The page itself is loading: a spinner only, since leaving is still the user's to choose.
    private let isLoadingPage: Bool
    private let errorKey: L10nKey?
    private let onCancel: () -> Void
    private let login: Login

    init(
        title: L10nKey,
        isConfirming: Bool = false,
        isLoadingPage: Bool = false,
        errorKey: L10nKey? = nil,
        onCancel: @escaping () -> Void,
        @ViewBuilder login: () -> Login
    ) {
        self.title = title
        self.isConfirming = isConfirming
        self.isLoadingPage = isLoadingPage
        self.errorKey = errorKey
        self.onCancel = onCancel
        self.login = login()
    }

    var body: some View {
        NavigationStack {
            ZStack {
                login

                if isConfirming || isLoadingPage {
                    ProgressView()
                }
            }
            .safeAreaInset(edge: .bottom) {
                if let errorKey {
                    Text(loc[errorKey])
                        .font(DocsFont.footnote)
                        .foregroundStyle(theme.colors.danger)
                        .padding(DocsSpacing.spaceSM)
                        .frame(maxWidth: .infinity)
                        .background(theme.colors.surfacePage)
                }
            }
            .navigationTitle(loc[title])
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(loc[.common_cancel], action: onCancel)
                        // Escape, on the Mac and on a hardware keyboard.
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        .interactiveDismissDisabled(isConfirming)
        .webLoginSheetSizing()
    }
}
