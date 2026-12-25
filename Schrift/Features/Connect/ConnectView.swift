import SwiftUI

struct ConnectView: View {
    @Environment(\.docsTheme) private var theme
    @Bindable var viewModel: ConnectViewModel
    @Environment(LocalizationStore.self) private var loc
    @State private var fold: FoldLayout.Fold?

    var body: some View {
        // On an unfolded iPhone Duo the hero and the form take a side of the crease each.
        let panes = FoldLayout.panes(fold)
        let layout =
            panes.map { AnyLayout(HStackLayout(spacing: $0.gap)) } ?? AnyLayout(VStackLayout(spacing: 0))
        GeometryReader { proxy in
            ScrollView {
                layout {
                    // Hero — vertically centered in the space above the form, or in its pane.
                    VStack(spacing: DocsSpacing.space3xs) {
                        Image("SchriftLogo")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 72, height: 72)
                            .clipShape(RoundedRectangle(cornerRadius: 17, style: .continuous))
                            .shadow(color: theme.colors.brandLogo.opacity(0.28), radius: 12, x: 0, y: 8)
                            .padding(.bottom, DocsSpacing.spaceBase + DocsSpacing.space4xs)
                            .accessibilityHidden(true)
                        Text(loc[.connect_hero_title])
                            .font(DocsFont.title1)
                            .foregroundStyle(theme.colors.textPrimary)
                        Text(loc[.connect_hero_subtitle])
                            .font(DocsFont.callout)
                            .foregroundStyle(theme.colors.textSecondary)
                            .multilineTextAlignment(.center)
                            .lineSpacing(3)
                            .padding(.top, DocsSpacing.space2xs)
                            .padding(.horizontal, DocsSpacing.spaceMD)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.horizontal, DocsSpacing.spaceMD)
                    .frame(width: panes?.leading)

                    // Form group — pinned to the bottom, or centred in its pane.
                    VStack(spacing: 14) {
                        DocsTextField(
                            label: loc[.connect_server_label],
                            text: $viewModel.serverURLInput,
                            placeholder: loc[.connect_server_placeholder],
                            icon: .cloud,
                            helper: loc[.connect_server_helper],
                            error: viewModel.errorKey.map { loc[$0] }
                        )
                        // Without this, iOS capitalizes the first letter and offers to autocorrect
                        // the hostname. `normalizedServerURL` lowercases it anyway, but the user
                        // should not have to watch it fight their keyboard.
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        // Return (a hardware keyboard, the Mac) does what the button does.
                        .onSubmit { viewModel.startSignIn() }

                        DocsButton(
                            title: signInTitle, size: .large, icon: .login, fullWidth: true,
                            pill: true, isDisabled: viewModel.isSigningIn
                        ) {
                            viewModel.startSignIn()
                        }

                        if viewModel.isSigningIn {
                            ProgressView()
                        }

                        if !viewModel.recentServers.servers.isEmpty {
                            recentServers
                        }
                    }
                    .padding(.bottom, DocsSpacing.spaceXS)
                    .padding(.top, panes == nil ? 0 : DocsSpacing.spaceXS)
                    .padding(.horizontal, DocsSpacing.spaceMD)
                    .frame(width: panes?.trailing)
                }
                // `chromeColumn()`, except beside the crease, where the panes are the width.
                .frame(maxWidth: panes == nil ? DocsSpacing.settingsColumnMaxWidth : .infinity)
                .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .safeAreaPadding(FoldLayout.paneFallbackClearance(fold))
        .foldAware { fold = $0 }
        .background(theme.colors.surfacePage)
        .sheet(isPresented: $viewModel.isPresentingWebLogin) {
            if let url = viewModel.pendingServerURL {
                let attempt = viewModel.loginAttempt
                WebLoginSheet(
                    title: .connect_sign_in,
                    isLoadingPage: viewModel.isLoadingLoginPage,
                    errorKey: viewModel.errorKey,
                    onRetry: retryLoginPage,
                    onCancel: { viewModel.cancelWebLogin() }
                ) { onAppLinkTap in
                    WebLoginView(
                        serverURL: url,
                        onCookiesWillChange: { viewModel.loginWillChangeCookies(attempt: attempt) },
                        onCookiesAbandoned: { viewModel.abandonCookieCapture($0) },
                        onLoginComplete: { token, cookies in
                            Task {
                                await viewModel.loginDidFinish(
                                    attempt: attempt, token: token, cookies: cookies, serverURL: url)
                            }
                        },
                        onProgress: { viewModel.loginDidProgress(attempt: attempt, $0) },
                        onAppLinkTap: onAppLinkTap
                    )
                    .id(attempt)
                }
                .environment(loc)
            }
        }
    }

    private var recentServers: some View {
        VStack(alignment: .leading, spacing: DocsSpacing.space2xs) {
            Text(loc[.connect_recent_servers])
                .font(DocsFont.caption)
                .textCase(.uppercase)
                .docsTracking(DocsTypographySpec.caption, DocsTracking.eyebrow)
                .foregroundStyle(theme.colors.textTertiary)
                .padding(.leading, DocsSpacing.space3xs)
                .accessibilityAddTraits(.isHeader)

            ForEach(viewModel.recentServers.servers, id: \.self) { server in
                Button {
                    viewModel.selectRecentServer(server)
                } label: {
                    HStack(spacing: DocsSpacing.space2xs + DocsSpacing.space3xs) {
                        MaterialSymbol(.dns, size: 20)
                            .foregroundStyle(theme.colors.textTertiary)
                        Text(server.host ?? server.absoluteString)
                            .font(DocsFont.subhead)
                            .foregroundStyle(theme.colors.textPrimary)
                        Spacer()
                        MaterialSymbol(.chevron_right, size: 18)
                            .foregroundStyle(theme.colors.gray300)
                    }
                    .padding(.horizontal, DocsSpacing.spaceSM)
                    .padding(.vertical, 10)
                    .background(theme.colors.surfaceSunken)
                    .clipShape(RoundedRectangle(cornerRadius: DocsRadius.md))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(viewModel.isSigningIn)
    }

    private var signInTitle: String {
        if let host = normalizedServerURL(from: viewModel.serverURLInput)?.host {
            return loc.format(.connect_sign_in_to, host)
        }
        return loc[.connect_sign_in]
    }

    @MainActor private var retryLoginPage: (() -> Void)? {
        guard viewModel.canRetryLoginPage else { return nil }
        return { viewModel.retryLoginPage() }
    }
}

#Preview {
    ConnectView(viewModel: ConnectViewModel(sessionStore: SessionStore(), recentServers: RecentServersStore()))
        .environment(LocalizationStore())
}
