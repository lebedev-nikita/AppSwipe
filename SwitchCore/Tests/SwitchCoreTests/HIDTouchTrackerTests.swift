import SwitchCore
import Testing

@Suite struct HIDTouchTrackerTests {
    private let surface = Size(width: 157.8, height: 97.8)

    @Test func tracksBeganMovedStationaryAndEnded() {
        var tracker = HIDTouchTracker()

        let hover = tracker.frame(
            senderID: 1, time: 0.0, surface: surface,
            paths: [HIDTouchPath(index: 1, x: 0.5, y: 0.5, isTouching: false)])
        #expect(hover == nil)

        let began = tracker.frame(
            senderID: 1, time: 0.1, surface: surface,
            paths: [HIDTouchPath(index: 1, x: 0.4, y: 0.5, isTouching: true)])
        #expect(began == TouchFrame(
            time: 0.1, surface: surface,
            touches: [Touch(id: 1, x: 0.4, y: 0.5, phase: .began)]))

        let moved = tracker.frame(
            senderID: 1, time: 0.2, surface: surface,
            paths: [HIDTouchPath(index: 1, x: 0.45, y: 0.5, isTouching: true, isStationary: false)])
        #expect(moved == TouchFrame(
            time: 0.2, surface: surface,
            touches: [Touch(id: 1, x: 0.45, y: 0.5, phase: .moved)]))

        let stationary = tracker.frame(
            senderID: 1, time: 0.3, surface: surface,
            paths: [HIDTouchPath(index: 1, x: 0.45, y: 0.5, isTouching: true, isStationary: true, isResting: true)])
        #expect(stationary == TouchFrame(
            time: 0.3, surface: surface,
            touches: [Touch(id: 1, x: 0.45, y: 0.5, phase: .stationary, isResting: true)]))

        let ended = tracker.frame(
            senderID: 1, time: 0.4, surface: surface,
            paths: [HIDTouchPath(index: 1, x: 0.45, y: 0.5, isTouching: false)])
        #expect(ended == TouchFrame(
            time: 0.4, surface: surface,
            touches: [Touch(id: 1, x: 0.45, y: 0.5, phase: .ended)]))

        // Once lifted, another frame with only non-touching paths is ignored.
        let afterLift = tracker.frame(
            senderID: 1, time: 0.5, surface: surface,
            paths: [HIDTouchPath(index: 1, x: 0.45, y: 0.5, isTouching: false)])
        #expect(afterLift == nil)
    }

    @Test func endsContactsThatVanishWithoutALiftFrame() {
        var tracker = HIDTouchTracker()

        _ = tracker.frame(
            senderID: 1, time: 0.1, surface: surface,
            paths: [
                HIDTouchPath(index: 1, x: 0.3, y: 0.5, isTouching: true),
                HIDTouchPath(index: 2, x: 0.5, y: 0.5, isTouching: true),
            ])

        // Path 2 disappears from the HID report instead of reporting isTouching: false.
        let frame = tracker.frame(
            senderID: 1, time: 0.2, surface: surface,
            paths: [HIDTouchPath(index: 1, x: 0.32, y: 0.5, isTouching: true)])
        #expect(frame?.touches == [
            Touch(id: 1, x: 0.32, y: 0.5, phase: .moved),
            Touch(id: 2, x: 0.5, y: 0.5, phase: .ended),
        ])
    }

    @Test func cancelledPathProducesCancelledPhaseAndReleasesID() {
        var tracker = HIDTouchTracker()

        _ = tracker.frame(
            senderID: 1, time: 0.1, surface: surface,
            paths: [HIDTouchPath(index: 3, x: 0.5, y: 0.5, isTouching: true)])

        let cancelled = tracker.frame(
            senderID: 1, time: 0.2, surface: surface,
            paths: [HIDTouchPath(index: 3, x: 0.5, y: 0.5, isTouching: true, isCancelled: true)])
        #expect(cancelled?.touches == [Touch(id: 1, x: 0.5, y: 0.5, phase: .cancelled)])

        // Re-landing with the same index starts a fresh touch.
        let fresh = tracker.frame(
            senderID: 1, time: 0.3, surface: surface,
            paths: [HIDTouchPath(index: 3, x: 0.5, y: 0.5, isTouching: true)])
        #expect(fresh?.touches == [Touch(id: 1, x: 0.5, y: 0.5, phase: .began)])
    }

    @Test func isolatesPathIndicesAcrossDevices() {
        var tracker = HIDTouchTracker()

        let a = tracker.frame(
            senderID: 0x100, time: 0.1, surface: surface,
            paths: [HIDTouchPath(index: 1, x: 0.2, y: 0.5, isTouching: true)])
        let b = tracker.frame(
            senderID: 0x200, time: 0.15, surface: surface,
            paths: [HIDTouchPath(index: 1, x: 0.8, y: 0.5, isTouching: true)])

        #expect(a?.touches.map(\.id) == [1])
        #expect(b?.touches.map(\.id) == [2])
        #expect(b?.touches.map(\.phase) == [.began])
    }

    @Test func drivesThreeFingerSwipeThroughSwipeRecognizer() {
        var tracker = HIDTouchTracker()
        var recognizer = SwipeRecognizer()

        let steps: [(Double, [HIDTouchPath])] = [
            (0.0, [
                HIDTouchPath(index: 1, x: 0.40, y: 0.5, isTouching: true),
                HIDTouchPath(index: 2, x: 0.45, y: 0.5, isTouching: true),
                HIDTouchPath(index: 3, x: 0.50, y: 0.5, isTouching: true),
            ]),
            (0.02, [
                HIDTouchPath(index: 1, x: 0.44, y: 0.5, isTouching: true),
                HIDTouchPath(index: 2, x: 0.49, y: 0.5, isTouching: true),
                HIDTouchPath(index: 3, x: 0.54, y: 0.5, isTouching: true),
            ]),
            (0.04, [
                HIDTouchPath(index: 1, x: 0.44, y: 0.5, isTouching: false),
                HIDTouchPath(index: 2, x: 0.49, y: 0.5, isTouching: false),
                HIDTouchPath(index: 3, x: 0.54, y: 0.5, isTouching: false),
            ]),
        ]

        let events = steps.compactMap { time, paths -> SwipeEvent? in
            guard let frame = tracker.frame(senderID: 0x10000f55e, time: time, surface: surface, paths: paths) else {
                return nil
            }
            return recognizer.handle(frame)
        }

        #expect(events == [
            .armed(fingers: 3),
            .began(fingers: 3, direction: .right, time: 0.02),
            .ended(time: 0.04),
        ])
    }
}
