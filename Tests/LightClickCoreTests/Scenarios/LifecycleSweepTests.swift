import Foundation
import Testing
@testable import LightClickCore

// Lifecycle sweep: every common gesture, interrupted at each of its
// distinct phases (landing, held, past macOS's native click, easing
// off, drag-latched, locked, mid-scroll, between the clicks of a
// double-click…), three ways a real session interrupts it:
//
//  * stop: the app's stop() (`reset()`), the rest of the gesture
//    happens while the app is off, then start() and a fresh click;
//  * restart: stop() and start() while the fingers are still on the
//    glass — start() on wake recovery or an Accessibility re-grant
//    can land mid-gesture — and the gesture carries on;
//  * sleep: the lid closes, so touch frames just stop (no empty
//    "all lifted" frame, no reset: a running engine is left alone
//    on wake, see AppDelegate.recoverAfterSystemTransition), the
//    clock jumps 8 h, and the first thing after wake is a new
//    finger's light click. The fingers that were down are gone.
//
// After every interruption: no press left held once the fingers
// lift, every down paired with one up, haptics only on button
// transitions, and the next press is a normal click #1 with the next
// event number.

// MARK: - Scripted gestures

fileprivate enum SweepStep {
    case frame([Contact], pointer: Int32?, native: NativeButton, nativeFirst: Bool)
    case wait(Double)

    var contacts: [Contact]? {
        if case let .frame(c, _, _, _) = self { c } else { nil }
    }
}

fileprivate func touch(_ id: Int32, _ p: Double, x: Double = 0.5, y: Double = 0.5, major: Double = 10) -> Contact {
    Contact(id: id, x: x, y: y, pressure: p, major: major)
}

fileprivate let thumb = touch(9, 12, x: 0.4, y: 0.85, major: 13)

/// Builds a gesture as a list of frames, mirroring the shapes in
/// Gestures.swift, so it can be cut at any frame.
fileprivate struct SweepScript {
    var steps: [SweepStep] = []

    mutating func frame(_ c: [Contact], pointer: Int32? = nil, native: NativeButton = .auto, nativeFirst: Bool = false) {
        steps.append(.frame(c, pointer: pointer, native: native, nativeFirst: nativeFirst))
    }

    mutating func lift() { frame([]) }
    mutating func wait(_ s: Double) { steps.append(.wait(s)) }

    mutating func press(_ p: Press, others: [Contact] = [], lift doLift: Bool = true) {
        var nativeFired = false
        for pressure in p.curve {
            let jab = p.nativeFirst && !nativeFired && pressure >= 90
            if jab { nativeFired = true }
            frame(others + [touch(p.finger, pressure, x: p.x, y: p.y, major: p.major)], pointer: p.finger, nativeFirst: jab)
        }
        if doLift {
            if !others.isEmpty { frame(others) }
            lift()
        }
    }

    mutating func slide(finger: Int32, from: (Double, Double), by: (Double, Double), frames: Int,
                        pressure: (Double) -> Double, others: [Contact] = []) {
        for i in 0 ... frames {
            let t = Double(i) / Double(frames)
            frame(others + [touch(finger, pressure(t), x: from.0 + by.0 * t, y: from.1 + by.1 * t)], pointer: finger)
        }
    }

    mutating func drag(_ p: Press, dx: Double, frames: Int, dipTo: Double) {
        for i in 0 ... p.rampFrames {
            frame([touch(p.finger, p.landing + (p.peak - p.landing) * Double(i) / Double(p.rampFrames))], pointer: p.finger)
        }
        for _ in 0 ..< max(1, p.holdFrames / 2) { frame([touch(p.finger, p.peak)], pointer: p.finger) }
        slide(finger: p.finger, from: (0.5, 0.5), by: (dx, 0), frames: frames) { t in p.peak - (p.peak - dipTo) * sin(t * .pi) }
        frame([touch(p.finger, p.peak, x: 0.5 + dx)], pointer: p.finger)
        for i in 1 ... p.releaseFrames {
            frame([touch(p.finger, p.peak + (p.landing - p.peak) * Double(i) / Double(p.releaseFrames), x: 0.5 + dx)],
                  pointer: p.finger)
        }
        lift()
    }

    mutating func rest(_ c: Contact, frames: Int = 38) {
        for _ in 0 ..< frames { frame([c]) }
    }
}

fileprivate enum SweepGesture: String, CaseIterable {
    case lightClick, firmClick, jab, drag, doubleClick, tripleClick, restingThumbClick, thumbHoldIndexDrag,
         twoFingerClick, scroll, chord, palmFingerClick, jabWithThumb, doubleClickDrag

    var steps: [SweepStep] {
        var s = SweepScript()
        switch self {
        case .lightClick: s.press(.light())
        case .firmClick: s.press(.firm())
        case .jab: s.press(.jab())
        case .drag: s.drag(.light(), dx: 0.1, frames: 15, dipTo: 50)
        case .doubleClick:
            s.press(.quick()); s.wait(0.1); s.press(.quick())
        case .tripleClick:
            s.press(.quick()); s.wait(0.08); s.press(.quick()); s.wait(0.08); s.press(.quick())
        case .restingThumbClick:
            s.rest(thumb); s.press(.light(), others: [thumb])
        case .thumbHoldIndexDrag:
            // Mirrors Performer.thumbHoldIndexDrag(thumbPeak: 70, dx: 0.1, frames: 15).
            let index = touch(1, 12, x: 0.5, y: 0.45)
            var t = touch(2, 6, x: 0.45, y: 0.85, major: 13)
            for _ in 0 ..< 38 { s.frame([index], pointer: 1) }
            for i in 0 ... 4 { t.pressure = 6 + 64 * Double(i) / 4; s.frame([index, t]) }
            for _ in 0 ..< 3 { s.frame([index, t]) }
            s.slide(finger: 1, from: (0.5, 0.45), by: (0.1, 0), frames: 15, pressure: { _ in 12 }, others: [t])
            for i in 1 ... 3 { t.pressure = 70 - 64 * Double(i) / 3; s.frame([touch(1, 12, x: 0.6, y: 0.45), t]) }
            s.lift()
        case .twoFingerClick:
            for i in 0 ... 7 {
                let p = 8 + 72 * min(1, Double(i) / 4)
                s.frame([touch(1, p, x: 0.45), touch(2, p, x: 0.55)], native: .none)
            }
            for i in 1 ... 3 {
                let p = 80 - 72 * Double(i) / 3
                s.frame([touch(1, p, x: 0.45), touch(2, p, x: 0.55)], native: .none)
            }
            s.lift()
        case .scroll:
            s.frame([touch(1, 10, x: 0.35, y: 0.45)])
            for i in 0 ... 12 {
                let y = 0.45 + 0.15 * Double(i) / 12
                s.frame([touch(1, 18, x: 0.35, y: y), touch(2, 20, x: 0.41, y: y)])
            }
            s.frame([touch(1, 18, x: 0.35, y: 0.6)])
            s.lift()
        case .chord:
            for p in Press.light().curve.prefix(6) { s.frame([touch(1, p, x: 0.45)], pointer: 1) }
            for i in 0 ... 4 {
                s.frame([touch(1, 70, x: 0.45), touch(2, 8 + 82 * Double(i) / 4, x: 0.55)], native: .none)
            }
            s.lift()
        case .palmFingerClick:
            let palm = touch(20, 30, x: 0.15, y: 0.85, major: 28)
            s.rest(palm, frames: 10); s.press(.light(), others: [palm])
        case .jabWithThumb:
            s.rest(thumb); s.press(.jab(), others: [thumb])
        case .doubleClickDrag:
            s.press(.quick()); s.wait(0.1); s.drag(.quick(), dx: 0.1, frames: 15, dipTo: 40)
        }
        return s.steps
    }
}

/// Where in the gesture the interruption lands: right after the
/// first step at which `matches` holds.
fileprivate enum SweepPhase: String {
    case landing, held, heldPastNative, easing, latched, betweenPresses, secondHeld, thirdHeld,
         restingOnly, dwell, locked, gesture, gestureOneFingerLeft

    @MainActor
    func matches(_ engine: ClickEngine, _ step: SweepStep, index: Int, downs: Int, ups: Int) -> Bool {
        let contacts = step.contacts
        let peak = contacts?.filter { $0.major < 20 }.map(\.pressure).max() ?? 0
        switch self {
        case .landing: return index == 0
        case .held: return engine.buttonDown
        case .heldPastNative: return engine.buttonDown && peak >= 90
        case .easing: return ups >= 1 && !engine.buttonDown && !(contacts?.isEmpty ?? true)
        case .latched: return engine.dragLatched
        case .betweenPresses: return contacts?.isEmpty == true && downs == 1
        case .secondHeld: return engine.buttonDown && downs == 2
        case .thirdHeld: return engine.buttonDown && downs == 3
        case .restingOnly: return contacts?.count == 1 && index >= 5 && downs == 0
        case .dwell: return (contacts?.count ?? 0) >= 2 && peak >= 50 && !engine.buttonDown && !engine.isLocked
        case .locked: return engine.isLocked
        case .gesture: return engine.gestureMoved && (contacts?.count ?? 0) >= 2
        case .gestureOneFingerLeft: return engine.gestureMoved && contacts?.count == 1
        }
    }
}

fileprivate struct SweepCut: CustomTestStringConvertible {
    let gesture: SweepGesture
    let phase: SweepPhase
    var testDescription: String { "\(gesture.rawValue) @ \(phase.rawValue)" }
}

fileprivate let interruptions: [SweepCut] = [
    (SweepGesture.lightClick, [SweepPhase.landing, .held, .easing]),
    (.firmClick, [.held, .heldPastNative, .easing]),
    (.jab, [.held, .easing]),
    (.drag, [.held, .latched]),
    (.doubleClick, [.betweenPresses, .secondHeld]),
    (.tripleClick, [.secondHeld, .thirdHeld]),
    (.restingThumbClick, [.restingOnly, .dwell, .held, .easing]),
    (.thumbHoldIndexDrag, [.held, .latched]),
    (.twoFingerClick, [.locked]),
    (.scroll, [.gesture, .gestureOneFingerLeft]),
    (.chord, [.held, .locked]),
    (.palmFingerClick, [.restingOnly, .held, .easing]),
    (.jabWithThumb, [.held, .easing]),
    (.doubleClickDrag, [.secondHeld, .latched]),
].flatMap { g, phases in phases.map { SweepCut(gesture: g, phase: $0) } }

// MARK: - Driving

@MainActor
fileprivate func play(_ step: SweepStep, on p: Performer, native override: NativeButton? = nil) {
    switch step {
    case let .frame(c, pointer, native, nativeFirst):
        p.frame(c, pointer: pointer, native: override ?? native, nativeFirst: nativeFirst)
    case let .wait(s):
        p.wait(s)
    }
}

@MainActor
fileprivate func downCount(_ events: [OutputEvent]) -> Int {
    events.count { if case .down = $0 { true } else { false } }
}

@MainActor
fileprivate func upCount(_ events: [OutputEvent]) -> Int {
    events.count { if case .up = $0 { true } else { false } }
}

@MainActor
fileprivate func lastNumber(_ events: [OutputEvent]) -> Int {
    events.compactMap { if case let .down(_, _, _, n) = $0 { n } else { nil } }.max() ?? 0
}

/// Plays `i` up to and including the step where the phase first
/// holds; returns the rig, the performer and the index of that step.
@MainActor
fileprivate func playToPhase(_ i: SweepCut) -> (TestRig, Performer, [SweepStep], Int)? {
    let rig = TestRig()
    let p = Performer(rig: rig)
    let steps = i.gesture.steps
    for (index, step) in steps.enumerated() {
        play(step, on: p)
        if i.phase.matches(rig.engine, step, index: index, downs: downCount(p.events), ups: upCount(p.events)) {
            return (rig, p, steps, index)
        }
    }
    return nil
}

/// The fresh click after recovery: a normal click #1 (the wait
/// before it is past the double-click interval) with the next event
/// number, pulsing on press and release, released.
@MainActor
fileprivate func expectFreshClick(_ p: Performer, after mark: Int, numberAfter previous: Int, _ context: String) {
    let produced = Array(p.events[mark...])
    let clicks = clickRecords(produced)
    #expect(clicks.count == 1, "\(context)\n\(p.report())")
    #expect(clicks.first?.clickState == 1, "\(context)\n\(p.report())")
    #expect(clicks.first?.number == previous + 1, "\(context)\n\(p.report())")
    #expect(clicks.first?.upAt != nil, "\(context)\n\(p.report())")
    #expect(produced.filter { if case .haptic = $0 { true } else { false } }.count == 2,
            "a click alone on the glass pulses on press and release\n\(context)\n\(p.report())")
}

@MainActor
fileprivate func expectSettledClean(_ rig: TestRig, _ context: String) {
    #expect(Invariants.check(rig.output.events, doubleClickInterval: rig.doubleClickInterval, settled: true).isEmpty,
            "\(context)\n\(Invariants.check(rig.output.events, doubleClickInterval: rig.doubleClickInterval, settled: true))")
    #expect(!rig.engine.buttonDown, "\(context)")
    #expect(!rig.engine.isLocked, "\(context)")
    #expect(!rig.engine.dragLatched, "\(context)")
    #expect(upCount(rig.output.events) == downCount(rig.output.events), "every down has exactly one up — \(context)")
}

// MARK: - Tests

@MainActor
@Suite("Lifecycle: stop, restart and sleep at every phase of a gesture")
struct LifecycleSweepTests {
    /// stop() mid-gesture: `reset()` posts exactly the held press's
    /// release (and its pulse, unless it was a silent click) and
    /// nothing else; the rest of the gesture happens while the app
    /// is off; after start() a click is a normal click #1.
    @Test("Stop mid-gesture, fingers lift while off, restart: one release, then a normal click",
          arguments: interruptions)
    fileprivate func stopThenRestart(_ i: SweepCut) throws {
        let (rig, before, _, _) = try #require(playToPhase(i), "phase \(i.phase) never reached in \(i.gesture)")
        #expect(before.violations(settled: false).isEmpty, "control: clean before the stop\n\(before.report())")

        let wasDown = rig.engine.buttonDown
        let heldNumber = lastNumber(rig.output.events)
        let mark = rig.output.events.count
        rig.engine.reset()
        let tail = Array(rig.output.events[mark...])
        if wasDown {
            guard case let .up(_, _, _, number)? = tail.first else {
                Issue.record("reset with a press held must post its up first, got \(tail)")
                return
            }
            #expect(number == heldNumber)
            #expect(tail.count <= 2, "only the up and its release pulse: \(tail)")
        } else {
            #expect(tail.isEmpty, "reset with nothing held posts nothing: \(tail)")
        }
        #expect(!rig.engine.gestureMoved)
        expectSettledClean(rig, "\(i.testDescription) after stop")

        rig.advance(1.0)
        let after = Performer(rig: rig)
        let restartMark = rig.output.events.count
        after.perform(.click(.light()))
        #expect(after.violations().isEmpty, "\(after.report())")
        expectFreshClick(after, after: restartMark, numberAfter: heldNumber, i.testDescription)
    }

    /// stop() and start() while the fingers stay down and the gesture
    /// carries on. A new event tap knows nothing of the native press
    /// that began under the old one, so the rest of the interrupted
    /// touch session is fed without native button events.
    @Test("Restart while the fingers are still down: nothing sticks, every down pairs, next click is normal",
          arguments: interruptions)
    fileprivate func restartMidGesture(_ i: SweepCut) throws {
        let (rig, _, steps, stop) = try #require(playToPhase(i), "phase \(i.phase) never reached in \(i.gesture)")
        rig.engine.reset()

        let after = Performer(rig: rig)
        var sameTouchSession = true
        for step in steps[(stop + 1)...] {
            play(step, on: after, native: sameTouchSession ? NativeButton.none : nil)
            if step.contacts?.isEmpty == true { sameTouchSession = false }
        }
        #expect(after.violations().isEmpty, "\(i.testDescription)\n\(after.report())")
        expectSettledClean(rig, "\(i.testDescription) after the gesture finished")

        let previous = lastNumber(rig.output.events)
        after.wait(1.0)
        let mark = rig.output.events.count
        after.perform(.click(.light()))
        #expect(after.violations().isEmpty, "\(after.report())")
        expectFreshClick(after, after: mark, numberAfter: previous, i.testDescription)
    }

    /// The lid closes mid-gesture: frames stop with fingers still
    /// "down", and the engine is not reset. 8 h later the first touch
    /// is a different finger (new touch ID, elsewhere on the pad)
    /// making a light click. It must be a normal click #1, any press
    /// held from before sleep released before it.
    @Test("Sleep mid-gesture with no lift frame, wake 8 h later into a new finger's click",
          arguments: interruptions)
    fileprivate func sleepThenNewFingerClicks(_ i: SweepCut) throws {
        let (rig, _, _, _) = try #require(playToPhase(i), "phase \(i.phase) never reached in \(i.gesture)")
        let previous = lastNumber(rig.output.events)
        rig.advance(8 * 3600)

        let woke = Performer(rig: rig) // macOS's native up for any pre-sleep press is lost
        let mark = rig.output.events.count
        woke.perform(.click(Press(finger: 7, x: 0.3, y: 0.3)))
        #expect(woke.violations().isEmpty, "\(woke.report())")
        expectSettledClean(rig, "\(i.testDescription) after wake")
        let newDowns = Array(rig.output.events[mark...]).filter { if case .down = $0 { true } else { false } }
        withKnownIssue("BUG: a two-finger lock from before sleep survives wake and swallows the first click") {
            #expect(newDowns.count == 1, "\(i.testDescription)\n\(woke.report())")
            if case let .down(_, _, state, number)? = newDowns.first {
                #expect(state == 1)
                #expect(number == previous + 1)
            }
        } when: {
            i.phase == .locked
        }
    }
}
