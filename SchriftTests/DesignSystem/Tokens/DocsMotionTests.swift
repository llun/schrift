import SwiftUI
import XCTest

@testable import Schrift
@testable import SchriftCore

final class DocsMotionTests: XCTestCase {
    func testAnimationIsNilWhenReduceMotionIsOn() {
        XCTAssertNil(DocsMotion.animation(.snappy, reduceMotion: true))
    }

    func testAnimationPassesThroughWhenReduceMotionIsOff() {
        XCTAssertEqual(DocsMotion.animation(.snappy, reduceMotion: false), .snappy)
    }

    func testTheToastOnlySlidesWithoutReduceMotion() {
        XCTAssertTrue(DocsMotion.toastSlides(reduceMotion: false))
        XCTAssertFalse(DocsMotion.toastSlides(reduceMotion: true))
    }

    func testTheToastCrossfadesInsteadOfSlidingUnderReduceMotion() {
        XCTAssertEqual(DocsMotion.toastAnimation(reduceMotion: true), DocsMotion.crossfade)
        XCTAssertEqual(DocsMotion.toastAnimation(reduceMotion: false), .snappy)
    }

    func testNormalizedSpringVelocityScalesByRemainingDistanceAndPreservesDirection() {
        // Opening flick toward target: velocity and remaining distance share a sign → positive.
        XCTAssertEqual(
            DocsMotion.normalizedSpringVelocity(velocity: 600, remainingDistance: 150), 4, accuracy: 0.0001)
        // Closing flick toward target: both negative → positive.
        XCTAssertEqual(
            DocsMotion.normalizedSpringVelocity(velocity: -600, remainingDistance: -150), 4, accuracy: 0.0001)
        // Flick opposing the settle target (e.g. stretched past open) → negative.
        XCTAssertEqual(
            DocsMotion.normalizedSpringVelocity(velocity: 300, remainingDistance: -150), -2, accuracy: 0.0001)
    }

    func testNormalizedSpringVelocityClampsExtremesAndGuardsDegenerateInputs() {
        XCTAssertEqual(DocsMotion.normalizedSpringVelocity(velocity: 5000, remainingDistance: 2, limit: 15), 15)
        XCTAssertEqual(DocsMotion.normalizedSpringVelocity(velocity: -5000, remainingDistance: 2, limit: 15), -15)
        XCTAssertEqual(DocsMotion.normalizedSpringVelocity(velocity: 800, remainingDistance: 0), 0)
        XCTAssertEqual(DocsMotion.normalizedSpringVelocity(velocity: .nan, remainingDistance: 100), 0)
        XCTAssertEqual(DocsMotion.normalizedSpringVelocity(velocity: 800, remainingDistance: .infinity), 0)
    }
}
