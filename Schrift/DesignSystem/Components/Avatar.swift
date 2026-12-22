import SwiftUI

/// The exact `ACCENTS` order the design system's `Avatar` hashes into, so a
/// given name maps to the same accent color as the reference prototype. Each
/// entry pairs its light hex with its dark counterpart: the accent hues are
/// identical in dark, but `brandFill` differs, so the background must render
/// through `Color(lightHex:darkHex:)` to stay adaptive.
let avatarColorPalette: [(light: UInt32, dark: UInt32)] = [
    (DocsColorHex.accentBlue1, DocsColorHexDark.accentBlue1),
    (DocsColorHex.accentGreen, DocsColorHexDark.accentGreen),
    (DocsColorHex.accentOrange, DocsColorHexDark.accentOrange),
    (DocsColorHex.accentPurple, DocsColorHexDark.accentPurple),
    (DocsColorHex.accentPink, DocsColorHexDark.accentPink),
    (DocsColorHex.accentBlue2, DocsColorHexDark.accentBlue2),
    (DocsColorHex.brandFill, DocsColorHexDark.brandFill),
    (DocsColorHex.accentBrown, DocsColorHexDark.accentBrown),
]

func avatarInitials(for name: String) -> String {
    let parts = name.split(separator: " ").filter { !$0.isEmpty }
    guard let first = parts.first?.first else { return "?" }
    if parts.count > 1, let last = parts[parts.count - 1].first {
        return (String(first) + String(last)).uppercased()
    }
    return String(first).uppercased()
}

/// The palette index a string hashes to. Shared with the document tile
/// (`docTileTint(for:)`), which keys the same palette off the document id.
func avatarColorIndex(for name: String) -> Int {
    // Mirror the prototype: h = (h * 31 + charCode) >>> 0, index = h % count.
    var hash: UInt32 = 0
    for scalar in name.unicodeScalars {
        hash = hash &* 31 &+ scalar.value
    }
    return Int(hash % UInt32(avatarColorPalette.count))
}

func avatarColorHexPair(for name: String) -> (light: UInt32, dark: UInt32) {
    avatarColorPalette[avatarColorIndex(for: name)]
}

/// The initials' ink on a disc of `fill`: whichever of the two solid-control inks reads
/// better there. Each accent clears 4.5:1 with white; the dark-mode `brandFill` disc is
/// lighter than they are, and white on it was 3.66:1 — the low-contrast pair this removed.
func avatarInitialsHex(on fill: UInt32) -> UInt32 {
    avatarContrast(DocsColorHex.textOnBrand, fill) >= avatarContrast(DocsColorHexDark.textOnFill, fill)
        ? DocsColorHex.textOnBrand : DocsColorHexDark.textOnFill
}

/// WCAG contrast ratio between two `0xRRGGBB` values — the one measurement the ink choice
/// needs (the invariant tests carry their own copy, so neither can drift unnoticed).
private func avatarContrast(_ one: UInt32, _ other: UInt32) -> Double {
    let a = avatarLuminance(one)
    let b = avatarLuminance(other)
    return (max(a, b) + 0.05) / (min(a, b) + 0.05)
}

/// WCAG relative luminance (`0...1`).
private func avatarLuminance(_ hex: UInt32) -> Double {
    func linear(_ channel: Double) -> Double {
        channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * linear(Double((hex >> 16) & 0xFF) / 255)
        + 0.7152 * linear(Double((hex >> 8) & 0xFF) / 255)
        + 0.0722 * linear(Double(hex & 0xFF) / 255)
}

/// The light hex for a name — the value the light-mode appearance keys off, kept
/// as a distinct accessor so the palette-index mapping stays testable.
func avatarColorHex(for name: String) -> UInt32 {
    avatarColorHexPair(for: name).light
}

/// The name's avatar colour as a `#rrggbb` string — the value broadcast as our
/// live-collaboration awareness colour, so a web peer paints our caret the same
/// hue our avatar shows here. Lives with the palette so `Core` never reaches into
/// the design system to derive it.
func avatarColorHexString(for name: String) -> String {
    String(format: "#%06x", avatarColorHex(for: name) & 0xFF_FFFF)
}

struct Avatar: View {
    let name: String
    /// Optional avatar image. No call site supplies one today, so the
    /// `AsyncImage` branch below is currently dead — but if a future consumer
    /// wires in a peer- or document-supplied URL (e.g. collaboration presence),
    /// it MUST be origin-gated first: an off-origin `AsyncImage` leaks the
    /// viewer's IP/User-Agent/timing on render, exactly as `imageLoadPolicy`
    /// (`Features/Editor/ImageLoadPolicy.swift`) prevents for document images.
    /// It must also load through `ImageTransport`, not `AsyncImage`: that uses
    /// `URLSession.shared`, whose cookies and URL cache aren't account-scoped.
    var imageURL: URL? = nil
    var size: CGFloat = 36
    /// Supplied by `AvatarGroup` so a stacked row measures everything — the
    /// discs, the negative overlap, the "+N" disc — from **one** scale. Two
    /// `@ScaledMetric`s declared with the same base and `relativeTo:` do agree,
    /// so this is not a live fix; it makes the invariant structural instead of
    /// a comment, which is the rule `DocIcon` states next to its own scaling
    /// (scaling is not a flat multiple, so lengths that must line up should come
    /// from a single measured value rather than two that are trusted to match).
    var scaleOverride: CGFloat? = nil

    /// The disc and its initials scale together, like `DocIcon`. Every avatar
    /// sits beside a name or an email that grows with Dynamic Type, so a fixed
    /// one shrinks against its own label at large text sizes — and scaling only
    /// the initials would crop them inside a fixed circle.
    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 1

    /// The rendered diameter. Read this, never `size`, anywhere that positions
    /// or measures the avatar.
    var scaledSize: CGFloat { size * (scaleOverride ?? scale) }

    var body: some View {
        Group {
            if let imageURL {
                AsyncImage(url: imageURL) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    initialsView
                }
            } else {
                initialsView
            }
        }
        .frame(width: scaledSize, height: scaledSize)
        .clipShape(Circle())
        // Decorative: an adjacent name label carries the identity in every use.
        .accessibilityHidden(true)
    }

    private var initialsView: some View {
        let colors = avatarColorHexPair(for: name)
        return Circle()
            .fill(Color(lightHex: colors.light, darkHex: colors.dark))
            .overlay(
                Text(avatarInitials(for: name))
                    .font(.system(size: scaledSize * 0.4, weight: .semibold))
                    .foregroundStyle(
                        Color(
                            lightHex: avatarInitialsHex(on: colors.light),
                            darkHex: avatarInitialsHex(on: colors.dark)))
            )
    }
}

#Preview {
    HStack(spacing: DocsSpacing.spaceSM) {
        Avatar(name: "Camille Moreau")
        Avatar(name: "Alfredo Levin", size: 48)
        Avatar(name: "")
    }
    .padding()
}
