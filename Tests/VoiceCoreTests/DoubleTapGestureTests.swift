import Testing
import VoiceCore

private func recognize(_ events: [(isDown: Bool, time: Double, keys: UInt32)]) -> [Bool] {
    var gesture = DoubleTapGesture()
    return events.map { gesture.update(isDown: $0.isDown, at: $0.time, keyDownCount: $0.keys) }
}

@Test func doubleTapFiresOnSecondReleaseOnly() {
    let result = recognize([
        (true, 0.00, 5), (false, 0.09, 5),
        (true, 0.21, 5), (false, 0.31, 5),
        (true, 0.43, 5), (false, 0.52, 5),
    ])
    #expect(result == [false, false, false, true, false, false])
}

@Test func ordinaryKeysInterruptBothPressAndGap() {
    let result = recognize([
        (true, 0.0, 0), (false, 0.1, 1),
        (true, 0.2, 1), (false, 0.3, 1),
        (true, 0.4, 2), (false, 0.5, 2),
    ])
    #expect(!result.contains(true))
}

@Test func holdsAndSlowTapsDoNotTrigger() {
    let result = recognize([
        (true, 0.0, 0), (false, 0.4, 0),
        (true, 0.5, 0), (false, 0.6, 0),
        (true, 1.2, 0), (false, 1.3, 0),
    ])
    #expect(!result.contains(true))
}
