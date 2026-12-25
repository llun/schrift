import SwiftUI

/// Sheet presented over the signed-in app when the server session has expired
/// (`SessionStore.needsReauthentication`). Hosts the same OIDC web login as
/// first sign-in — `WKWebsiteDataStore.default()` still holds the IdP's own
/// cookies, so this often completes without any typing — then confirms and
/// re-persists the session via `ReauthenticationViewModel`.
struct ReauthenticationSheetView: View {
    // Built once in init and held in @State so a parent body re-evaluation
    // while the sheet is open (e.g. an iPad size-class change mid-login) can't
    // rebuild the VM and reset its transient isConfirming/errorKey or the
    // embedded WebLoginView's progress. Dismiss removes the view, so the next
    // 401 re-presents with a fresh VM.
    @State private var viewModel: ReauthenticationViewModel
    let onAuthenticated: () -> Void
    let onCancel: () -> Void

    init(
        serverURL: URL,
        sessionStore: SessionStore,
        onAuthenticated: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        _viewModel = State(initialValue: ReauthenticationViewModel(serverURL: serverURL, sessionStore: sessionStore))
        self.onAuthenticated = onAuthenticated
        self.onCancel = onCancel
    }

    var body: some View {
        WebLoginSheet(
            title: .reauth_title,
            isConfirming: viewModel.isConfirming,
            isLoadingPage: viewModel.isLoadingLoginPage,
            errorKey: viewModel.errorKey,
            onRetry: retryLoginPage,
            onCancel: onCancel
        ) { onAppLinkTap in
            WebLoginView(
                serverURL: viewModel.serverURL,
                onCookiesWillChange: { viewModel.cookiesWillChange() },
                onCookiesAbandoned: { viewModel.abandonCookieCapture($0) },
                onLoginComplete: { token, cookies in
                    Task {
                        if await viewModel.handleLoginComplete(token: token, cookies: cookies) {
                            onAuthenticated()
                        }
                    }
                },
                onProgress: { viewModel.loginDidProgress($0) },
                onAppLinkTap: onAppLinkTap
            )
            .id(viewModel.loadAttempt)
        }
    }

    /// "Try again" stands beside an error, a page's or a confirmation's.
    @MainActor private var retryLoginPage: (() -> Void)? {
        guard viewModel.canRetryLoginPage else { return nil }
        return { viewModel.retryLoginPage() }
    }
}

#Preview {
    ReauthenticationSheetView(
        serverURL: URL(string: "https://docs.example.org")!,
        sessionStore: SessionStore(),
        onAuthenticated: {},
        onCancel: {}
    )
    .environment(LocalizationStore())
}
