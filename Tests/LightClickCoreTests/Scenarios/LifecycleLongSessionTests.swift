import Foundation
import Testing
@testable import LightClickCore

// Long sessions across transitions: hours of idle then a click,
// click-count and event-number state after thousands of clicks and a
// hundred stop/start cycles, double-click timing exactly at the
// interval boundary right after a transition, and seeded sessions
// that interleave gestures with restarts, preset changes, idle
// nights and the output going away.

fileprivate func touch(_ id: Int32, _ p: Double, x: Double = 0.5, y: Double = 0.5, major: Double = 10) -> TouchSample {
    TouchSample(id: id, x: x, y: y, pressure: p, majorAxis: major)
}

fileprivate func downs(_ events: [OutputEvent]) -> [(state: Int, number: Int)] {
    events.compactMap { if case let .down(_, _, s, n) = $0 { (s, n) } else { nil } }
}

fileprivate func ups(_ events: [OutputEvent]) -> Int {
    events.count { if case .up = $0 { true } else { false } }
}

/// One stationary press: lands, crosses at the current clock time,
/// releases a frame later, lifts.
@MainActor
fileprivate func tap(_ rig: TestRig, crossingAt t: Double? = nil) {
    rig.frame(touch(1, 8))
    if let t { rig.clock.time = t } else { rig.advance(0.008) }
    rig.frame(touch(1, 70))
    rig.advance(0.008)
    rig.frame(touch(1, 20))
    rig.advance(0.008)
    rig.liftAll()
}

@MainActor
fileprivate func clean(_ rig: TestRig) -> [String] {
    Invariants.check(rig.output.events, doubleClickInterval: rig.doubleClickInterval, settled: true)
}

@MainActor
@Suite("Lifecycle: long sessions and boundaries after transitions")
struct LifecycleLongSessionTests {
    enum Between: String, CaseIterable, Sendable { case nothing, stopStart, presetLowered, presetRaised }

    struct Boundary: CustomTestStringConvertible, Sendable {
        let between: Between
        let pastInterval: Bool
        var testDescription: String { "\(between.rawValue), second press \(pastInterval ? "1 ms past" : "exactly at") the interval" }
    }

    nonisolated static let boundaries = Between.allCases.flatMap { b in [false, true].map { Boundary(between: b, pastInterval: $0) } }

    /// The chain is measured down to down: a second press exactly one
    /// interval after the first chains (≤), 1 ms later restarts — and
    /// a stop/start or preset change in between moves neither edge.
    /// (Times are exact binary fractions so the boundary is exact.)
    @Test("Double-click exactly at / just past the interval, after a transition between the presses",
          arguments: boundaries)
    func intervalBoundary(_ c: Boundary) {
        let rig = TestRig(threshold: 50, doubleClickInterval: 0.5)
        rig.clock.time = 1_999.75
        tap(rig, crossingAt: 2_000)
        switch c.between {
        case .nothing: break
        case .stopStart: rig.engine.reset()
        case .presetLowered: rig.engine.threshold = 40
        case .presetRaised: rig.engine.threshold = 60
        }
        rig.clock.time = 2_000.25
        tap(rig, crossingAt: 2_000.5 + (c.pastInterval ? 0.001 : 0))
        #expect(clean(rig).isEmpty, "\(clean(rig))")
        #expect(downs(rig.output.events).map(\.state) == [1, c.pastInterval ? 1 : 2], "\(rig.log)")
    }

    @Test("5,000 separate clicks: each is click #1 with the next event number; a double-click after still chains")
    func fiveThousandClicks() {
        let rig = TestRig()
        for _ in 0 ..< 5_000 {
            tap(rig)
            rig.advance(0.6)
        }
        tap(rig)
        rig.advance(0.1)
        tap(rig)
        let d = downs(rig.output.events)
        #expect(clean(rig).isEmpty)
        #expect(d.prefix(5_000).allSatisfy { $0.state == 1 })
        #expect(d.suffix(2).map(\.state) == [1, 2])
        #expect(d.map(\.number) == Array(1 ... 5_002))
        #expect(ups(rig.output.events) == 5_002)
        #expect(rig.output.events.count { if case .haptic = $0 { true } else { false } } == 2 * 5_002)
    }

    /// macOS keeps counting a run of rapid clicks at one spot (no cap
    /// at 3): the click state of the 1,000th is 1,000.
    @Test("1,000 rapid clicks at one spot keep chaining 1…1000")
    func longChain() {
        let rig = TestRig()
        for _ in 0 ..< 1_000 {
            tap(rig)
            rig.advance(0.1)
        }
        #expect(clean(rig).isEmpty)
        #expect(downs(rig.output.events).map(\.state) == Array(1 ... 1_000))
    }

    @Test("100 stops with a click held: each releases exactly once; numbers keep rising; the next click is #1")
    func hundredStopStarts() {
        let rig = TestRig()
        for cycle in 1 ... 100 {
            rig.frame(touch(1, 8))
            rig.advance(0.008)
            rig.frame(touch(1, 70))
            #expect(rig.engine.buttonDown)
            let before = ups(rig.output.events)
            rig.engine.reset()
            #expect(ups(rig.output.events) == before + 1, "cycle \(cycle)")
            rig.advance(1) // fingers lift while the app is off
        }
        let p = Performer(rig: rig)
        p.perform(.click(.light()))
        #expect(p.violations().isEmpty, "\(p.report(limit: 20))")
        #expect(downs(rig.output.events).map(\.number) == Array(1 ... 101))
        #expect(downs(rig.output.events).last?.state == 1)
        #expect(ups(rig.output.events) == 101)
    }

    enum AfterIdle: String, CaseIterable, Sendable { case lightClick, jab, firmClick, drag, restingThumbClick }

    /// A click, then 8 h with nothing on the glass (a clock that
    /// counts sleep), then the first gesture of the morning: every
    /// timing window (jab, echo, tap-to-click, chord, chain) is long
    /// expired, and the gesture behaves exactly as on a fresh engine.
    @Test("8 h idle, then the first gesture behaves exactly as on a fresh engine", arguments: AfterIdle.allCases)
    func afterIdle(_ g: AfterIdle) {
        func gesture() -> Gesture {
            switch g {
            case .lightClick: .click(.light())
            case .jab: .click(.jab())
            case .firmClick: .click(.firm())
            case .drag: .drag(press: .light(), dx: 0.1, dy: 0, frames: 15, dipTo: 50)
            case .restingThumbClick: .restingFingerClick(restPressure: 12, press: .light())
            }
        }
        let fresh = Performer(rig: TestRig())
        let expected = fresh.perform(gesture())

        let rig = TestRig()
        let p = Performer(rig: rig)
        p.perform(.click(.light()))
        p.wait(8 * 3600)
        let mark = rig.output.events.count
        let produced = p.perform(gesture())
        #expect(p.violations().isEmpty, "\(p.report())")
        #expect(p.leakedNativePresses == 0)
        func shape(_ e: [OutputEvent]) -> [String] {
            clickRecords(e).map { "state \($0.clickState) drag \($0.isDrag) drags \($0.drags.count)" }
        }
        #expect(!expected.isEmpty)
        #expect(shape(produced) == shape(expected), "\(p.report())")
        #expect(Array(rig.output.events[mark...]).count == expected.count)
    }

    nonisolated static let seeds: [UInt64] = [11, 4_242, 90_001]

    /// Random gestures, and between them (fingers up) a random
    /// transition: stop/start, a preset change, an idle night, or the
    /// output gone for one gesture. Every gesture must still produce
    /// what it should, nothing may stick, numbers only rise.
    @Test("300 gestures interleaved with restarts, preset changes, idle nights and lost output", arguments: seeds)
    func lifecycleSession(seed: UInt64) {
        var rng = SeededRNG(seed: seed)
        let rig = TestRig(threshold: 50)
        var p = Performer(rig: rig)
        var nativeProblems: [String] = []
        var failure: String?
        for i in 0 ..< 300 {
            var outputGone = false
            switch Int.random(in: 0 ..< 8, using: &rng) {
            case 0:
                rig.engine.reset()
                nativeProblems += p.violations().filter { $0.contains("native") }
                p.wait(0.3)
                p = Performer(rig: rig)
            case 1: rig.engine.threshold = [30.0, 40, 50, 60, 80].randomElement(using: &rng)!
            case 2: p.wait(8 * 3600)
            case 3: outputGone = true
            default: break
            }
            p.wait([0.05, 0.3, 0.6, 1.2].randomElement(using: &rng)!)
            let gesture = FuzzTests.randomGesture(&rng)
            if outputGone { rig.engine.setOutput(nil) }
            let leakedBefore = p.leakedNativePresses
            let produced = p.perform(gesture)
            if outputGone {
                rig.engine.setOutput(rig.output)
                if !produced.isEmpty { failure = "seed \(seed) #\(i): output while gone: \(produced)"; break }
                p.wait(1) // the unseen clicks leave the chain before the next posted one
                continue
            }
            let issues = expectationProblems(gesture.expectation(threshold: rig.engine.threshold), produced: produced,
                                             nativeClicks: p.leakedNativePresses - leakedBefore)
            if !issues.isEmpty {
                failure = "seed \(seed) #\(i) threshold \(rig.engine.threshold) \(gesture)\n" + p.report(issues, limit: 60)
                break
            }
        }
        #expect(failure == nil, "\(failure ?? "")")
        #expect(clean(rig).isEmpty, "\(clean(rig))")
        #expect((nativeProblems + p.violations()).isEmpty, "\(nativeProblems)\n\(p.report(limit: 40))")
        #expect(!rig.engine.buttonDown)
        #expect(!rig.engine.isLocked)
        #expect(ups(rig.output.events) == downs(rig.output.events).count)
    }
}
