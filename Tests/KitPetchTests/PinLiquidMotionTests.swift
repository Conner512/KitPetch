import CoreGraphics
import XCTest
@testable import KitPetch

final class PinLiquidMotionTests: XCTestCase {
    private let pin = CGRect(x: 145, y: 190, width: 496, height: 310)
    private let dot = CGPoint(x: 1096, y: 259)
    private let middle = CGPoint(x: 0.5, y: 0.5)
    private let topRight = CGPoint(x: 1, y: 1)

    func testTimingAndReturnToOriginalGeometry() {
        let tuck = PinLiquidMotion(frame: pin, destination: dot, menu: false, restoring: false)
        let show = PinLiquidMotion(frame: pin, destination: dot, menu: false, restoring: true)
        XCTAssertEqual(tuck.duration, 0.36)
        XCTAssertEqual(show.duration, 0.40)
        for state in [tuck.sample(0), show.sample(1)] {
            XCTAssertEqual(state.point(.zero), pin.origin)
            XCTAssertEqual(state.point(topRight), CGPoint(x: pin.maxX, y: pin.maxY))
            XCTAssertEqual(state.opacity, 1)
            XCTAssertEqual(state.progress, 0)
        }
        for state in [tuck.sample(1), show.sample(0)] {
            XCTAssertEqual(state.point(.zero), dot)
            XCTAssertEqual(state.point(topRight), dot)
            XCTAssertEqual(state.opacity, 0)
            XCTAssertEqual(state.progress, 1)
        }
        func width(_ pose: PinLiquidMotion.Sample) -> CGFloat {
            pose.point(topRight).x - pose.point(.zero).x
        }
        XCTAssertLessThan(width(tuck.sample(0.06)), pin.width)
        XCTAssertGreaterThan(width(show.sample(0.8)), pin.width)
        XCTAssertLessThan(width(show.sample(0.91)), pin.width)
        XCTAssertEqual(show.sample(0.865).point(middle), CGPoint(x: pin.midX, y: pin.midY))
    }

    func testChangingDirectionPreservesEverySection() {
        for restoring in [true, false] {
            let motion = PinLiquidMotion(frame: pin, destination: dot, menu: false, restoring: restoring)
            for time: CGFloat in [0.06, 0.3, 0.5, 0.86] {
                let current = motion.sample(time)
                let reverse = PinLiquidMotion(frame: pin, destination: dot, menu: false,
                                              restoring: !restoring, initialProgress: current.progress)
                let next = reverse.sample(0)
                XCTAssertLessThan(reverse.duration, 0.4)
                XCTAssertEqual(next.opacity, current.opacity)
                for uv in [CGPoint.zero, topRight, middle, CGPoint(x: 0.7, y: 0.08)] {
                    XCTAssertEqual(current.point(uv), next.point(uv))
                }
            }
        }
    }

    func testNearTargetTapersLessAndCoincidentTargetShrinksInPlace() {
        let center = CGPoint(x: pin.midX, y: pin.midY)
        let same = PinLiquidMotion(frame: pin, destination: center, menu: false, restoring: false).sample(0.5)
        XCTAssertEqual(same.point(middle).x, center.x, accuracy: 0.0001)
        XCTAssertEqual(same.point(middle).y, center.y, accuracy: 0.0001)
        func height(_ pose: PinLiquidMotion.Sample, _ u: CGFloat) -> CGFloat {
            pose.point(CGPoint(x: u, y: 1)).y - pose.point(CGPoint(x: u, y: 0)).y
        }
        XCTAssertEqual(height(same, 0), height(same, 1), accuracy: 0.0001)
        for target in [dot, CGPoint(x: -310, y: dot.y)] {
            let pose = PinLiquidMotion(frame: pin, destination: target, menu: false, restoring: false).sample(0.5)
            let near: CGFloat = target.x > pin.midX ? 1 : 0
            XCTAssertLessThan(height(pose, near), height(pose, 1 - near) * 0.5)
        }
    }

    func testAllDirectionsStayUprightAndInsideScreen() {
        let bounds = CGRect(x: -1512, y: -220, width: 1512, height: 900)
        let rect = CGRect(x: -1040, y: 12, width: 500, height: 310)
        for x: CGFloat in [bounds.minX, rect.midX, bounds.maxX - 12] {
            for y: CGFloat in [bounds.minY, rect.midY, bounds.maxY - 12] {
                let target = CGPoint(x: x, y: y)
                let motion = PinLiquidMotion(frame: rect, destination: target, menu: y > rect.maxY,
                                             restoring: false, screenBounds: bounds)
                if x == rect.midX && y != rect.midY { XCTAssertFalse(motion.horizontal) }
                for tick in 1..<20 {
                    let pose = motion.sample(CGFloat(tick) / 20)
                    var previous = -CGFloat.infinity
                    for i in 0...24 {
                        let along = CGFloat(i) / 24
                        let a = pose.point(motion.horizontal ? CGPoint(x: along, y: 0) : CGPoint(x: 0, y: along))
                        let b = pose.point(motion.horizontal ? CGPoint(x: along, y: 1) : CGPoint(x: 1, y: along))
                        let value = motion.horizontal ? a.x : a.y
                        XCTAssertGreaterThan(value, previous)
                        previous = value
                        XCTAssertTrue(motion.horizontal ? a.y < b.y : a.x < b.x)
                        XCTAssertTrue(bounds.insetBy(dx: -0.001, dy: -0.001).contains(a))
                        XCTAssertTrue(bounds.insetBy(dx: -0.001, dy: -0.001).contains(b))
                    }
                }
            }
        }
    }
}
