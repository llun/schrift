import XCTest

@testable import Schrift
@testable import SchriftCore

/// The stack's lengths all come from one diameter, so the thing worth pinning is
/// that they move *together*: a scaled disc beside a fixed overlap is what makes
/// the row come apart at large text sizes.
final class AvatarGroupMetricsTests: XCTestCase {
    func testEveryLengthScalesByTheSameFactor() {
        let base = avatarGroupMetrics(size: 32, scale: 1)
        let scaled = avatarGroupMetrics(size: 32, scale: 2)
        XCTAssertEqual(scaled.diameter, base.diameter * 2, accuracy: 0.001)
        XCTAssertEqual(scaled.overlap, base.overlap * 2, accuracy: 0.001)
        XCTAssertEqual(scaled.overflowFontSize, base.overflowFontSize * 2, accuracy: 0.001)
    }

    /// The discs overlap, so this is negative by construction — a positive value
    /// would space them apart instead of stacking them.
    func testTheOverlapIsNegativeAtEverySize() {
        for size in [24.0, 32.0, 48.0] as [CGFloat] {
            XCTAssertLessThan(avatarGroupMetrics(size: size, scale: 1.6).overlap, 0)
        }
    }

    /// Two initials fill about the middle 60% of a disc; a deeper overlap cut the second one.
    func testTheOverlapLeavesTheInitialsClear() {
        let metrics = avatarGroupMetrics(size: 24, scale: 1)
        XCTAssertLessThan(-metrics.overlap, metrics.diameter * 0.2)
    }
}

final class AvatarGroupTests: XCTestCase {
    func testFewerNamesThanMaxShowsAllWithNoOverflow() {
        let layout = avatarGroupLayout(names: ["A", "B"], max: 4)
        XCTAssertEqual(layout, AvatarGroupLayout(visibleNames: ["A", "B"], overflowCount: 0))
    }

    func testExactlyMaxNamesShowsAllWithNoOverflow() {
        let layout = avatarGroupLayout(names: ["A", "B", "C", "D"], max: 4)
        XCTAssertEqual(layout, AvatarGroupLayout(visibleNames: ["A", "B", "C", "D"], overflowCount: 0))
    }

    func testMoreNamesThanMaxShowsMaxAvatarsThenOverflowBadge() {
        let layout = avatarGroupLayout(names: ["A", "B", "C", "D", "E"], max: 3)
        XCTAssertEqual(layout, AvatarGroupLayout(visibleNames: ["A", "B", "C"], overflowCount: 2))
    }

    func testNoNamesOrAZeroMaxNeverShowsAvatars() {
        XCTAssertEqual(avatarGroupLayout(names: [], max: 4), AvatarGroupLayout(visibleNames: [], overflowCount: 0))
        XCTAssertEqual(avatarGroupLayout(names: [], max: 0), AvatarGroupLayout(visibleNames: [], overflowCount: 0))
        XCTAssertEqual(
            avatarGroupLayout(names: ["A", "B"], max: 0), AvatarGroupLayout(visibleNames: [], overflowCount: 2))
    }
}
