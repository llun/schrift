import SwiftUI

/// How motion yields to **Reduce Motion** — the one place the mapping lives, so a screen
/// does not re-spell `reduceMotion ? nil : …` and drift.
///
/// Reduce Motion asks for less *movement* (slides, zooms, repeating sweeps); it does not ask
/// for the UI to stop changing. So the fallback is either no animation (the change lands
/// instantly) or, where an element appears and disappears, a short crossfade.
enum DocsMotion {
    /// The fade that replaces a slide when an element must still arrive visibly.
    static let crossfade: Animation = .easeInOut(duration: 0.15)

    /// `animation`, or `nil` — an instant change — when Reduce Motion is on.
    static func animation(_ animation: Animation, reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : animation
    }

    /// Whether the toast slides up from the bottom edge. Under Reduce Motion it only fades.
    static func toastSlides(reduceMotion: Bool) -> Bool {
        !reduceMotion
    }

    static func toastTransition(reduceMotion: Bool) -> AnyTransition {
        toastSlides(reduceMotion: reduceMotion)
            ? .move(edge: .bottom).combined(with: .opacity) : .opacity
    }

    /// The toast's presentation animation: the usual snappy slide, or a plain crossfade.
    static func toastAnimation(reduceMotion: Bool) -> Animation {
        reduceMotion ? crossfade : .snappy
    }

    /// Converts a release velocity (points per second) into SwiftUI's `initialVelocity` (units of
    /// total animation distance per second), clamped so a fast flick released a few points from
    /// home cannot launch the spring. Both inputs share one sign convention: matching signs yield
    /// a positive velocity toward the target; opposing signs yield negative (coasting before
    /// reversing).
    static func normalizedSpringVelocity(
        velocity: CGFloat, remainingDistance: CGFloat, limit: Double = 15
    ) -> Double {
        guard velocity.isFinite, remainingDistance.isFinite, remainingDistance != 0, limit > 0 else { return 0 }
        let raw = Double(velocity / remainingDistance)
        guard raw.isFinite else { return 0 }
        return min(max(raw, -limit), limit)
    }
}
