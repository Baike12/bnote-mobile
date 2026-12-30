import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// A clock that fires once per display frame (or a manual clock in tests).
@MainActor
protocol FrameClock: AnyObject {
    /// Runs `frame` on the next display frame; a call while a frame is
    /// already pending replaces it.
    func schedule(_ frame: @escaping @MainActor (Double) -> Void)
    func cancel()
    /// Milliseconds on the same clock that timestamps the frames.
    func now() -> Double
}

#if canImport(UIKit)
/// The app's display clock: `CADisplayLink` in the common run-loop mode so the
/// reveal keeps moving while the reader scrolls the transcript.
@MainActor
final class DisplayLinkClock: NSObject, FrameClock {
    private var link: CADisplayLink?
    private var pending: (@MainActor (Double) -> Void)?

    func schedule(_ frame: @escaping @MainActor (Double) -> Void) {
        pending = frame
        guard link == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func cancel() {
        link?.invalidate()
        link = nil
        pending = nil
    }

    func now() -> Double {
        CACurrentMediaTime() * 1000
    }

    @objc private func tick(_ link: CADisplayLink) {
        let frame = pending
        pending = nil
        frame?(link.timestamp * 1000)
        // The pacer reschedules while its queue still has work.
        if pending == nil, self.link != nil {
            link.invalidate()
            self.link = nil
        }
    }
}
#endif

/// The display clock of streamed assistant text, mirroring the desktop's
/// `src/components/agent/streamPacer.ts`.
///
/// Network deltas are accepted at full speed into an ordered queue; one
/// display frame at a time reveals a prefix of the queued text with an
/// exponential catch-up (`backlog * dt / catchupMs`, a ~120 ms time constant).
/// A burst of provider chunks therefore paints as smooth motion instead of
/// one jump. Structural events wait behind the text that precedes them (a
/// barrier) and get a linear floor that drains them by a 200 ms deadline.
/// Immediate events (permission/question/subagent start) bypass the queue;
/// `error` flushes its pending text first because it closes the turn.
@MainActor
final class StreamPacer {
    enum Channel: Equatable {
        case text
        case thinking
    }

    /// Frame cadence, also the first frame's assumed dt.
    static let frameMs = 16.0
    /// A frame gap (a long task, a paused display link) must not dump the
    /// whole backlog.
    static let maxDtMs = 64.0
    static let minDtMs = 8.0
    static let defaultCatchupMs = 120.0
    static let defaultDrainCapMs = 200.0

    private struct DeltaItem {
        let channel: Channel
        let text: String
        var cursor: String.Index
        var remaining: Int
    }

    private struct EventItem {
        let event: JSONValue
        let at: Double
    }

    private enum Item {
        case delta(DeltaItem)
        case event(EventItem)
    }

    private let clock: FrameClock?
    private let catchupMs: Double
    private let drainCapMs: Double
    private let dispatchDelta: @MainActor (Channel, String) -> Void
    private let dispatchEvent: @MainActor (JSONValue) -> Void

    private var queue: [Item] = []
    private var frameScheduled = false
    private var lastTime = 0.0

    /// `clock == nil` disables pacing: every event dispatches immediately and
    /// synchronously, which is what the toolchain-free checks use.
    init(
        clock: FrameClock?,
        catchupMs: Double = StreamPacer.defaultCatchupMs,
        drainCapMs: Double = StreamPacer.defaultDrainCapMs,
        dispatchDelta: @escaping @MainActor (Channel, String) -> Void,
        dispatchEvent: @escaping @MainActor (JSONValue) -> Void
    ) {
        self.clock = clock
        self.catchupMs = max(1, catchupMs)
        self.drainCapMs = max(0, drainCapMs)
        self.dispatchDelta = dispatchDelta
        self.dispatchEvent = dispatchEvent
    }

    /// Takes one streamed text delta; queued until the next display frames.
    func acceptDelta(_ channel: Channel, _ text: String) {
        guard !text.isEmpty else { return }
        guard clock != nil else {
            dispatchDelta(channel, text)
            return
        }
        queue.append(.delta(DeltaItem(
            channel: channel,
            text: text,
            cursor: text.startIndex,
            remaining: text.count
        )))
        scheduleFrame()
    }

    /// Takes one non-delta event. `immediate` events bypass the queue;
    /// `flushFirst` reveals queued text before dispatching (`error`).
    func acceptEvent(_ event: JSONValue, immediate: Bool, flushFirst: Bool = false) {
        if immediate {
            if flushFirst { flush() }
            dispatchEvent(event)
            return
        }
        guard clock != nil, !queue.isEmpty else {
            dispatchEvent(event)
            return
        }
        queue.append(.event(EventItem(event: event, at: clock?.now() ?? 0)))
        scheduleFrame()
    }

    /// Reveals everything now (the view is going away or the app is hidden).
    func flush() {
        clock?.cancel()
        frameScheduled = false
        lastTime = 0
        guard !queue.isEmpty else { return }
        let items = queue
        queue.removeAll(keepingCapacity: true)
        for item in items {
            switch item {
            case .delta(let delta):
                let rest = String(delta.text[delta.cursor...])
                if !rest.isEmpty { dispatchDelta(delta.channel, rest) }
            case .event(let event):
                dispatchEvent(event.event)
            }
        }
    }

    /// Drops what has not been revealed (a session switch or snapshot replace).
    func reset() {
        clock?.cancel()
        frameScheduled = false
        lastTime = 0
        queue.removeAll()
    }

    // MARK: - Frame clock

    private func scheduleFrame() {
        guard !frameScheduled, let clock else { return }
        frameScheduled = true
        clock.schedule { [weak self] time in
            guard let self else { return }
            self.frameScheduled = false
            self.runFrame(time)
        }
    }

    private func runFrame(_ time: Double) {
        let dt: Double
        if lastTime == 0 {
            dt = Self.frameMs
        } else {
            dt = min(Self.maxDtMs, max(Self.minDtMs, time - lastTime))
        }
        lastTime = time
        advance(time: time, dt: dt)
        if queue.isEmpty {
            lastTime = 0
        } else {
            scheduleFrame()
        }
    }

    /// How many characters this frame reveals. Without a barrier it is the
    /// exponential catch-up step; a queued barrier also gets a linear floor
    /// that finishes by its drain deadline, so the tail does not dump.
    private func revealStep(
        backlog: Int,
        dt: Double,
        time: Double,
        barrier: EventItem?
    ) -> Int {
        let exponential = max(1, Int(ceil(Double(backlog) * dt / catchupMs)))
        guard let barrier else { return exponential }
        let remainingMs = barrier.at + drainCapMs - time
        if remainingMs <= 0 { return backlog }
        let remainingFrames = max(1, Int(floor(remainingMs / dt)))
        return max(exponential, Int(ceil(Double(backlog) / Double(remainingFrames))))
    }

    private func drainEvents() {
        while let first = queue.first, case .event(let item) = first {
            queue.removeFirst()
            dispatchEvent(item.event)
        }
    }

    private func advance(time: Double, dt: Double) {
        while !queue.isEmpty {
            if case .event = queue[0] {
                drainEvents()
                return
            }
            // The contiguous delta run at the head: an event behind it is a
            // barrier.
            var runEnd = 0
            var backlog = 0
            while runEnd < queue.count, case .delta(let item) = queue[runEnd] {
                backlog += item.remaining
                runEnd += 1
            }
            if backlog == 0 {
                queue.removeFirst(runEnd)
                continue
            }
            var barrier: EventItem?
            if runEnd < queue.count, case .event(let item) = queue[runEnd] {
                barrier = item
            }
            var budget = revealStep(backlog: backlog, dt: dt, time: time, barrier: barrier)
            var index = 0
            while index < runEnd, budget > 0 {
                guard case .delta(var item) = queue[index] else { break }
                let take = min(item.remaining, budget)
                let end = item.text.index(item.cursor, offsetBy: take)
                let chunk = String(item.text[item.cursor..<end])
                item.cursor = end
                item.remaining -= take
                budget -= take
                queue[index] = .delta(item)
                if !chunk.isEmpty { dispatchDelta(item.channel, chunk) }
                index += 1
            }
            // Drop fully consumed deltas from the head.
            while let first = queue.first, case .delta(let item) = first, item.remaining == 0 {
                queue.removeFirst()
            }
            if budget > 0 {
                // The budget outlived the run: its barrier (if any) can go now.
                drainEvents()
                return
            }
            // A partial step ends the frame; a fully drained run falls through
            // to dispatch its barrier in this same frame.
            if let first = queue.first, case .delta = first {
                return
            }
        }
    }
}
