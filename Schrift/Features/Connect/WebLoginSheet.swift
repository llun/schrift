import SwiftUI

/// The chrome both login sheets share: the first sign-in (`ConnectView`) and the re-login sheet
/// (`ReauthenticationSheetView`). They differ only in whose view model answers the login, so the
/// Cancel, the spinner, the error and the retry live here once.
///
/// Cancel and the swipe-down end the login; its view model answers a page that reports back
/// afterwards as stale, so nothing is written or signed in. Both sheets say when the page is
/// loading or failed to load, and offer "Try again" beside the error to reload the same start
/// URL in a fresh web view. Both ask before a tapped link opens another app.
struct WebLoginSheet<Login: View>: View {
    @Environment(\.docsTheme) private var theme
    @Environment(LocalizationStore.self) private var loc
    @Environment(\.openURL) private var openURL
    @State private var appLink: AppLinkRequest?

    private let title: L10nKey
    /// The app is finishing the login: a spinner, and no swipe-down, since the answer it is
    /// waiting on decides the sheet. Cancel stays reachable, and ends the login as any dismiss does.
    private let isConfirming: Bool
    /// The page itself is loading: a spinner only, since leaving is still the user's to choose.
    private let isLoadingPage: Bool
    private let errorKey: L10nKey?
    /// Offers "Try again" beside the error: the login is started over, loading the same start
    /// URL in a fresh web view.
    private let onRetry: (() -> Void)?
    private let onCancel: () -> Void
    private let login: (_ onAppLinkTap: @escaping @MainActor (AppLinkRequest?) -> Void) -> Login

    init(
        title: L10nKey,
        isConfirming: Bool = false,
        isLoadingPage: Bool = false,
        errorKey: L10nKey? = nil,
        onRetry: (() -> Void)? = nil,
        onCancel: @escaping () -> Void,
        @ViewBuilder login: @escaping (_ onAppLinkTap: @escaping @MainActor (AppLinkRequest?) -> Void) -> Login
    ) {
        self.title = title
        self.isConfirming = isConfirming
        self.isLoadingPage = isLoadingPage
        self.errorKey = errorKey
        self.onRetry = onRetry
        self.onCancel = onCancel
        self.login = login
    }

    var body: some View {
        NavigationStack {
            ZStack {
                // Shows through the web view until its first page (`LoginWebView`).
                theme.colors.surfacePage
                // A second tap waits for the answer to the first.
                login { if appLink == nil || $0 == nil { appLink = $0 } }

                if isConfirming || isLoadingPage {
                    ProgressView()
                }
            }
            .safeAreaInset(edge: .bottom) {
                if let errorKey {
                    HStack(alignment: .firstTextBaseline, spacing: DocsSpacing.spaceXS) {
                        Text(loc[errorKey])
                            .font(DocsFont.footnote)
                            .foregroundStyle(theme.colors.danger)
                            // A second failed try is spoken too; the address field behind shows the same error
                            // at the same moment, and that one is not.
                            .announcedToVoiceOver(loc[errorKey], repeatInterval: 1)
                        Spacer(minLength: 0)
                        if let onRetry {
                            DocsButton(
                                title: loc[.common_try_again], variant: .secondary, size: .small,
                                action: {
                                    appLink = nil
                                    onRetry()
                                })
                        }
                    }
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
        .alert(
            loc[.connect_open_app_title],
            isPresented: Binding(get: { appLink != nil }, set: { if !$0 { appLink = nil } }),
            presenting: appLink
        ) { request in
            Button(loc[.common_cancel], role: .cancel) {}
            Button(loc[.native_media_open]) { openURL(request.url) }
        } message: { request in
            Text(loc.format(.connect_open_app_message, request.pageHost, request.url.scheme?.lowercased() ?? ""))
        }
        .interactiveDismissDisabled(isConfirming)
        .webLoginSheetSizing()
    }
}
