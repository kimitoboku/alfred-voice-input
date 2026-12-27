/// Recognizes two short press/release cycles of a single modifier. The caller
/// supplies a counter so an ordinary key press invalidates the gesture.
public struct DoubleTapGesture {
    private struct Press {
        let at: Double
        let keyDownCount: UInt32
    }

    private static let maxHold = 0.30
    private static let maxGap = 0.45
    private var press: Press?
    private var firstRelease: Press?

    public init() {}

    public mutating func reset() {
        press = nil
        firstRelease = nil
    }

    public mutating func update(isDown: Bool, at time: Double, keyDownCount: UInt32) -> Bool {
        if isDown {
            if let firstRelease,
               !(firstRelease.keyDownCount == keyDownCount && (0...Self.maxGap).contains(time - firstRelease.at)) {
                self.firstRelease = nil
            }
            press = Press(at: time, keyDownCount: keyDownCount)
            return false
        }

        defer { press = nil }
        guard let press, (0...Self.maxHold).contains(time - press.at), press.keyDownCount == keyDownCount else {
            reset()
            return false
        }
        if firstRelease != nil {
            reset()
            return true
        }
        firstRelease = Press(at: time, keyDownCount: keyDownCount)
        return false
    }
}
