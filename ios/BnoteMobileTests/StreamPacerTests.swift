import XCTest
@testable import BnoteMobile

/// The display-clock pacer: burst reveal, barrier ordering, immediate bypass,
/// error flush, Unicode safety, and reset.
final class StreamPacerTests: XCTestCase {
    @MainActor
    private final class ManualClock: FrameClock {
        var time: Double = 0
        var pending: (@MainActor (Double) -> Void)?

        func schedule(_ frame: @escaping @MainActor (Double) -> Void) {
            pending = frame
        }

        func cancel() {
            pending = nil
        }

        func now() -> Double { time }

        func fire(advanceMs: Double = 16) {
            time += advanceMs
            let frame = pending
            pending = nil
            frame?(time)
        }
    }

    @MainActor
    private func makePacer(
        clock: FrameClock?
    ) -> (StreamPacer, () -> String, () -> [String]) {
        var text = ""
        var events: [String] = []
        let pacer = StreamPacer(
            clock: clock,
            dispatchDelta: { _, chunk in text += chunk },
            dispatchEvent: { event in
                events.append(event["t"]?.stringValue ?? "")
            }
        )
        return (pacer, { text }, { events })
    }

    @MainActor
    func testBurstRevealsOverMultipleFrames() {
        let clock = ManualClock()
        let (pacer, shown, _) = makePacer(clock: clock)
        pacer.acceptDelta(.text, "abcdefghijklmnopqrstuvwxyz")
        XCTAssertEqual(shown(), "", "nothing paints before the first frame")
        clock.fire()
        let first = shown()
        XCTAssertFalse(first.isEmpty)
        XCTAssertLessThan(first.count, 26, "a burst is not dumped in one frame")
        var frames = 1
        while shown().count < 26, frames < 60 {
            clock.fire()
            frames += 1
        }
        XCTAssertEqual(shown(), "abcdefghijklmnopqrstuvwxyz")
        XCTAssertGreaterThan(frames, 2, "the reveal spans several frames")
        XCTAssertNil(clock.pending, "the display clock stops when the queue drains")
    }

    @MainActor
    func testThinkingAndTextKeepOrderAndChannels() {
        let clock = ManualClock()
        var deltas: [String] = []
        var events: [String] = []
        let pacer = StreamPacer(
            clock: clock,
            dispatchDelta: { channel, chunk in
                deltas.append((channel == .thinking ? "T:" : "A:") + chunk)
            },
            dispatchEvent: { event in events.append(event["t"]?.stringValue ?? "") }
        )
        pacer.acceptDelta(.thinking, "想")
        pacer.acceptDelta(.text, "答")
        pacer.acceptEvent(.object(["t": .string("turn_end")]), immediate: false)
        var frames = 0
        while events.isEmpty, frames < 40 {
            clock.fire()
            frames += 1
        }
        XCTAssertEqual(deltas.joined(), "T:想A:答")
        XCTAssertEqual(events, ["turn_end"])
    }

    @MainActor
    func testBarrierWaitsBehindTextAndDrainsByDeadline() {
        let clock = ManualClock()
        let (pacer, shown, events) = makePacer(clock: clock)
        let long = String(repeating: "字", count: 400)
        pacer.acceptDelta(.text, long)
        pacer.acceptEvent(.object(["t": .string("tool_start")]), immediate: false)
        clock.fire()
        XCTAssertFalse(shown().isEmpty)
        XCTAssertTrue(events().isEmpty, "structural event waits for the text before it")
        var frames = 1
        while events().isEmpty, frames < 30 {
            clock.fire()
            frames += 1
        }
        XCTAssertEqual(shown(), long)
        XCTAssertEqual(events(), ["tool_start"])
        // The drain deadline (200 ms at 16 ms frames) bounds the tail.
        XCTAssertLessThanOrEqual(frames, 14)
    }

    @MainActor
    func testImmediateEventsBypassAndErrorFlushesFirst() {
        let clock = ManualClock()
        var order: [String] = []
        let pacer = StreamPacer(
            clock: clock,
            dispatchDelta: { _, chunk in order.append("delta:\(chunk)") },
            dispatchEvent: { event in order.append("event:\(event["t"]?.stringValue ?? "")") }
        )
        pacer.acceptDelta(.text, "abc")
        pacer.acceptEvent(.object(["t": .string("permission_request")]), immediate: true)
        XCTAssertEqual(order, ["event:permission_request"])
        pacer.acceptEvent(.object(["t": .string("error")]), immediate: true, flushFirst: true)
        XCTAssertEqual(order, ["event:permission_request", "delta:abc", "event:error"])
    }

    @MainActor
    func testUnicodeCharactersAreNeverSplit() {
        let clock = ManualClock()
        let (pacer, shown, _) = makePacer(clock: clock)
        let source = "你好👨‍👩‍👧‍👦世界\n\n**加粗** `代码`"
        pacer.acceptDelta(.text, source)
        var frames = 0
        while shown() != source, frames < 80 {
            clock.fire()
            frames += 1
        }
        XCTAssertEqual(shown(), source)
    }

    @MainActor
    func testResetDropsQueuedWorkAndFlushRevealsNow() {
        let clock = ManualClock()
        let (pacer, shown, events) = makePacer(clock: clock)
        pacer.acceptDelta(.text, "abc")
        pacer.acceptEvent(.object(["t": .string("turn_end")]), immediate: false)
        pacer.reset()
        clock.fire()
        XCTAssertEqual(shown(), "")
        XCTAssertTrue(events().isEmpty)

        pacer.acceptDelta(.text, "xyz")
        pacer.acceptEvent(.object(["t": .string("turn_end")]), immediate: false)
        pacer.flush()
        XCTAssertEqual(shown(), "xyz")
        XCTAssertEqual(events(), ["turn_end"])
        XCTAssertNil(clock.pending)
    }

    @MainActor
    func testNilClockDispatchesSynchronously() {
        let (pacer, shown, events) = makePacer(clock: nil)
        pacer.acceptDelta(.text, "abc")
        pacer.acceptEvent(.object(["t": .string("turn_end")]), immediate: false)
        XCTAssertEqual(shown(), "abc")
        XCTAssertEqual(events(), ["turn_end"])
    }
}
