import SwiftUI

struct ComponentCatalogPreview: View {
    @Environment(\.docsTheme) private var theme
    @State private var isSwitchOn = true
    @State private var searchText = ""
    @State private var textFieldValue = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DocsSpacing.spaceLG) {
                catalogSection("Buttons") {
                    VStack(spacing: DocsSpacing.spaceSM) {
                        DocsButton(title: "Primary", variant: .primary, color: .brand, action: {})
                        DocsButton(title: "Secondary", variant: .secondary, color: .brand, action: {})
                        DocsButton(title: "Tertiary", variant: .tertiary, color: .brand, action: {})
                        DocsButton(title: "Outline", variant: .outline, color: .brand, action: {})
                        DocsButton(title: "Danger", variant: .primary, color: .danger, action: {})
                        DocsButton(title: "Disabled", variant: .primary, color: .brand, isDisabled: true, action: {})
                    }
                }

                catalogSection("Icon Buttons") {
                    HStack(spacing: DocsSpacing.spaceSM) {
                        IconButton(
                            icon: .search, label: "Search", variant: .ghost, color: .neutral,
                            action: {})
                        IconButton(icon: .add, label: "Add", variant: .soft, color: .brand, action: {})
                        IconButton(icon: .delete, label: "Delete", variant: .outline, color: .danger, action: {})
                    }
                }

                catalogSection("Badges") {
                    HStack(spacing: DocsSpacing.spaceXS) {
                        Badge(text: "Admin", tone: .accent)
                        Badge(text: "3", tone: .neutral)
                        Badge(text: "Failed", tone: .danger, icon: .cancel)
                        Badge(text: "Active", tone: .success)
                    }
                }

                catalogSection("Switch") {
                    Switch(isOn: $isSwitchOn)
                }

                catalogSection("Avatars") {
                    HStack(spacing: DocsSpacing.spaceSM) {
                        Avatar(name: "Camille Moreau")
                        Avatar(name: "Alfredo Levin", size: 48)
                        Avatar(name: "")
                    }
                }

                catalogSection("Avatar Group") {
                    AvatarGroup(
                        names: [
                            "Camille Moreau", "Alfredo Levin", "Desirae Dokidis", "Amandine Salambo", "Charlie Saris",
                        ], max: 3)
                }

                catalogSection("Doc Icons") {
                    HStack(spacing: DocsSpacing.spaceSM) {
                        DocIcon(emoji: "📄")
                        DocIcon(emoji: nil, tinted: true)
                        DocIcon(emoji: "📌", pinned: true)
                    }
                }

                catalogSection("Search Field") {
                    SearchField(text: $searchText)
                }

                catalogSection("Text Field") {
                    DocsTextField(
                        label: "Docs server", text: $textFieldValue, placeholder: "docs.example.org", icon: .cloud,
                        helper: "The app signs in with your existing session.")
                }

                // No nav-bar or tab-bar entries: both are the system's own
                // (see `MainTabView` and each screen's `.navigationTitle` /
                // `.toolbar`), so there is no component to preview.

                catalogSection("List Row / List Section") {
                    ListSection(header: "Document", footer: "These actions apply to the current document.") {
                        ListRow(icon: .push_pin, title: "Pin", value: "Pinned", action: {})
                        ListRow(icon: .link, title: "Copy link", showsChevron: true, action: {})
                        ListRow(title: "Delete document", isDestructive: true, action: {})
                    }
                }

                catalogSection("Link Reach Pill") {
                    HStack(spacing: DocsSpacing.spaceXS) {
                        LinkReachPill(reach: .restricted, showsHint: true)
                        LinkReachPill(reach: .authenticated)
                        LinkReachPill(reach: .public)
                    }
                }

                catalogSection("Share Member Row") {
                    VStack(spacing: 0) {
                        ShareMemberRow(
                            name: "Camille Moreau", email: "camille.moreau@beta.gouv.fr", role: "Admin",
                            isCurrentUser: true, onTapRole: {})
                        ShareMemberRow(
                            name: "Alfredo Levin", email: "alfredo.levin@test.gouv.fr", role: "Editor", onTapRole: {})
                        ShareMemberRow(name: "Desirae Dokidis", email: "desirae.dokidis@gmail.com", role: "Reader")
                    }
                }

                catalogSection("Doc Row") {
                    VStack(spacing: 0) {
                        DocRow(emoji: "📄", title: "Q3 Planning", pinned: true, reach: .restricted, date: "3 days ago")
                        DocRow(emoji: "📊", title: "Roadmap", reach: .authenticated, date: "Yesterday")
                        DocRow(title: "Public notes", reach: .public, date: "Last week")
                        DocRow(
                            title: "Trip to Chiang Mai", date: "Thu",
                            excerpt: "Flights booked, need hotel near Nimman", pageCount: 4,
                            tintSeed: UUID(uuidString: "00000000-0000-0000-0000-000000000002"))
                    }
                }

                catalogSection("Pinned Cards") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: DocsSpacing.spaceXS) {
                            PinnedCard(
                                emoji: "🚀", title: "Schrift release checklist",
                                excerpt: "TestFlight build 214, check fastlane")
                            PinnedCard(
                                title: "Q4 roadmap", excerpt: "Offline search, outline, iPad shortcuts",
                                tintSeed: UUID(uuidString: "00000000-0000-0000-0000-000000000002"))
                        }
                    }
                }

                catalogSection("Swipe Reveal Row") {
                    SwipeRevealRowCatalogSample()
                }
            }
            .padding(DocsSpacing.spaceBase)
        }
        .background(theme.colors.surfacePage)
    }

    @ViewBuilder
    private func catalogSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: DocsSpacing.spaceXS) {
            Text(title)
                .font(DocsFont.title2)
                .foregroundStyle(theme.colors.textPrimary)
            content()
        }
    }
}

/// The swipe rows need a live `SwipeRevealState` to coordinate "only one open at a time",
/// which a `@ViewBuilder` closure cannot hold — hence a small view of its own.
private struct SwipeRevealRowCatalogSample: View {
    @Environment(\.docsTheme) private var theme
    @State private var state = SwipeRevealState<String>()

    var body: some View {
        VStack(spacing: 0) {
            ForEach(["Q3 Planning", "Roadmap", "Public notes"], id: \.self) { title in
                SwipeRevealRow(
                    id: title,
                    state: $state,
                    actions: [
                        SwipeRevealAction(id: "pin", icon: .push_pin, label: "Pin", role: .brand) {},
                        SwipeRevealAction(id: "delete", icon: .delete, label: "Delete", role: .destructive) {},
                    ],
                    accessibilityLabel: title,
                    onActivate: {}
                ) {
                    DocRow(title: title, date: "3 days ago")
                }
            }
        }
    }
}

#Preview {
    ComponentCatalogPreview()
        .environment(LocalizationStore())
}
