/// One finger path decoded from a raw HID multitouch collection event.
public struct HIDTouchPath: Equatable, Sendable {
    public var index: Int
    /// Position from the left edge of the surface, 0 to 1.
    public var x: Double
    /// Position from the bottom edge of the surface, 0 to 1.
    public var y: Double
    public var isTouching: Bool
    public var isStationary: Bool
    public var isResting: Bool
    public var isCancelled: Bool

    public init(
        index: Int, x: Double, y: Double, isTouching: Bool,
        isStationary: Bool = false, isResting: Bool = false, isCancelled: Bool = false
    ) {
        self.index = index
        self.x = x
        self.y = y
        self.isTouching = isTouching
        self.isStationary = isStationary
        self.isResting = isResting
        self.isCancelled = isCancelled
    }
}

/// Turns raw HID multitouch path snapshots into `TouchFrame`s with stable touch IDs and phases.
///
/// HID digitizer events carry only whether each path is currently touching, stationary or resting,
/// without `NSTouch`-style began/ended phases. Tracking which paths were down on the previous frame
/// per device reconstructs those phases, and also ends any contact that vanished without an explicit
/// lift frame.
public struct HIDTouchTracker: Sendable {
    private struct ActivePath: Sendable {
        let id: Int
        var x: Double
        var y: Double
        var isResting: Bool
    }

    private var active: [UInt64: [Int: ActivePath]] = [:]
    private var nextID = 1

    public init() {}

    /// Produces a `TouchFrame` from one HID multitouch event, or nil if no paths are touching or lifting.
    public mutating func frame(
        senderID: UInt64, time: Double, surface: Size, paths: [HIDTouchPath]
    ) -> TouchFrame? {
        var deviceActive = active[senderID] ?? [:]
        var touches: [Touch] = []
        var seen: Set<Int> = []

        for path in paths {
            guard seen.insert(path.index).inserted else { continue }
            if path.isTouching && !path.isCancelled {
                if var existing = deviceActive[path.index] {
                    existing.x = path.x
                    existing.y = path.y
                    existing.isResting = path.isResting
                    deviceActive[path.index] = existing
                    touches.append(Touch(
                        id: existing.id, x: path.x, y: path.y,
                        phase: path.isStationary ? .stationary : .moved, isResting: path.isResting))
                } else {
                    let id = nextID
                    nextID += 1
                    deviceActive[path.index] = ActivePath(id: id, x: path.x, y: path.y, isResting: path.isResting)
                    touches.append(Touch(
                        id: id, x: path.x, y: path.y, phase: .began, isResting: path.isResting))
                }
            } else if let existing = deviceActive.removeValue(forKey: path.index) {
                touches.append(Touch(
                    id: existing.id, x: path.x, y: path.y,
                    phase: path.isCancelled ? .cancelled : .ended, isResting: path.isResting))
            }
        }

        // Contacts that disappeared from the HID report without an untouching frame still end cleanly.
        for index in deviceActive.keys where !seen.contains(index) {
            if let existing = deviceActive.removeValue(forKey: index) {
                touches.append(Touch(
                    id: existing.id, x: existing.x, y: existing.y, phase: .ended, isResting: existing.isResting))
            }
        }

        active[senderID] = deviceActive.isEmpty ? nil : deviceActive
        if active.isEmpty { nextID = 1 }
        guard !touches.isEmpty else { return nil }
        return TouchFrame(time: time, surface: surface, touches: touches.sorted { $0.id < $1.id })
    }

    public mutating func reset() {
        active.removeAll()
        nextID = 1
    }
}
