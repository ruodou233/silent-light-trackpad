import Foundation
import Testing
@testable import LightClickCore

// Targeted lifecycle transitions mid-use: sleep/wake, the event tap
// being disabled and re-enabled, Accessibility revoked, the output
// going away, and threshold presets changed while a finger is down.
// Each test states the transition, then checks the rules that must
// survive it: nothing left held once the fingers lift, every down
// with exactly one up, no phantom click or vibration, and a normal
// press afterwards.
//
// Clock note: the app's engine clock is CACurrentMediaTime, which
// does not advance while the Mac sleeps — a lid closed for a night
// reads as a few ms. Tests that depend on it run both ways: a
// near-zero gap and an 8 h jump (a clock that counts sleep).

// MARK: - Helpers

fileprivate func finger(_ id: Int32 = 1, _ p: Double, x: Double = 0.5, y: Double = 0.5, major: Double = 10) -> Contact {
    Contact(id: id, x: x, y: y, pressure: p, major: major)
}

fileprivate let thumb = finger(9, 12, x: 0.4, y: 0.85, major: 13)

@MainActor
fileprivate func feed(_ p: Performer, _ pressures: [Double], id: Int32 = 1, x: Double = 0.5, y: Double = 0.5,
                      others: [Contact] = [], native: NativeButton = .auto, pointer: Bool = true) {
    for pressure in pressures {
        p.frame(others + [finger(id, pressure, x: x, y: y)], pointer: pointer ? id : nil, native: native)
    }
}

/// A frame the engine sees while the event tap sees nothing (tap
/// disabled, or no Accessibility): the touch is fed straight to the
/// engine, bypassing the Performer's native-event model.
@MainActor
fileprivate func rawFrame(_ rig: TestRig, _ contacts: [Contact], dt: Double = 0.008) {
    rig.frame(contacts.map(\.sample))
    rig.advance(dt)
}

fileprivate func downs(_ events: [OutputEvent]) -> [(state: Int, number: Int)] {
    events.compactMap { if case let .down(_, _, s, n) = $0 { (s, n) } else { nil } }
}

fileprivate func ups(_ events: [OutputEvent]) -> Int {
    events.count { if case .up = $0 { true } else { false } }
}

fileprivate func drags(_ events: [OutputEvent]) -> [OutputEvent] {
    events.filter { if case .drag = $0 { true } else { false } }
}

fileprivate func hapticCount(_ events: [OutputEvent]) -> Int {
    events.count { if case .haptic = $0 { true } else { false } }
}

@MainActor
fileprivate func problems(_ rig: TestRig, settled: Bool = true) -> [String] {
    Invariants.check(rig.output.events, doubleClickInterval: rig.doubleClickInterval, settled: settled)
        + (settled && rig.engine.buttonDown ? ["engine still holds the button"] : [])
        + (settled && rig.engine.isLocked ? ["engine still locked"] : [])
}

fileprivate let eightHours = 8.0 * 3600

// MARK: - Sleep and wake

/// The lid closes: touch frames just stop. If the last frame had a
/// finger down, no "all lifted" frame may ever come; on wake the app
/// leaves a running engine alone (AppDelegate.recoverAfterSystemTransition
/// only starts a stopped one), so the engine resumes with whatever
/// it held.
@MainActor
@Suite("Lifecycle: sleep and wake")
struct LifecycleSleepWakeTests {
    nonisolated static let sleepGaps: [Double] = [0.002, eightHours]

    @Test("Lid closed with a click held, wake to an all-lifted frame: one release, then a normal click",
          arguments: sleepGaps)
    func heldThenWakeToLift(gap: Double) {
        let rig = TestRig()
        let p = Performer(rig: rig)
        feed(p, [8, 40, 70, 70])
        #expect(rig.engine.buttonDown)
        p.wait(gap)
        let mark = rig.output.events.count
        let t = rig.clock.time
        p.lift()
        #expect(Array(rig.output.events[mark...]) == [
            .up(t: t, at: ClickPoint(x: 500, y: 500), clickState: 1, number: 1),
            .haptic(t: t, down: false),
        ])
        p.wait(1)
        p.perform(.click(.light()))
        #expect(p.violations().isEmpty, "\(p.report())")
        #expect(downs(p.events).map(\.state) == [1, 1])
        #expect(downs(p.events).map(\.number) == [1, 2])
    }

    @Test("Lid closed with a click held, wake with a different finger pressing: the stale press is released first",
          arguments: sleepGaps)
    func heldThenWakeNewFinger(gap: Double) {
        let rig = TestRig()
        let before = Performer(rig: rig)
        feed(before, [8, 40, 70, 70])
        before.wait(gap)
        let woke = Performer(rig: rig)
        woke.perform(.click(Press(finger: 2, x: 0.3)))
        #expect(woke.violations().isEmpty, "\(woke.report())")
        #expect(problems(rig).isEmpty, "\(problems(rig))")
        #expect(downs(rig.output.events).map(\.number) == [1, 2])
        #expect(ups(rig.output.events) == 2)
        if gap > rig.doubleClickInterval {
            #expect(downs(rig.output.events).map(\.state) == [1, 1])
        }
    }

    /// Touch IDs are reused: the first finger after wake may come
    /// back as the ID the engine is still tracking. Its light landing
    /// releases the stale press, and the press that follows is new.
    @Test("Lid closed with a click held, wake with the same touch ID landing: stale press released, new press is click #1")
    func heldThenWakeReusedID() {
        let rig = TestRig()
        let p = Performer(rig: rig)
        feed(p, [8, 40, 70, 70])
        p.wait(eightHours)
        let wakeTime = rig.clock.time
        feed(p, [8, 40, 70, 70, 40, 8], x: 0.3)
        p.lift()
        #expect(p.violations().isEmpty, "\(p.report())")
        #expect(p.clicks.count == 2)
        #expect(p.clicks.first?.upAt == wakeTime, "released on the landing frame after wake")
        #expect(p.clicks.last?.clickState == 1)
        #expect(p.clicks.allSatisfy { !$0.isDrag }, "\(p.report())")
    }

    @Test("Lid closed with a click held: after wake, moving an external mouse must not drag")
    func heldThenExternalMouseMoves() {
        let rig = TestRig()
        let p = Performer(rig: rig)
        feed(p, [8, 40, 70, 70])
        p.wait(eightHours)
        let mark = rig.output.events.count
        let swallowed = rig.move(to: ClickPoint(x: 700, y: 400))
        rig.advance(0.01)
        rig.move(to: ClickPoint(x: 760, y: 380))
        withKnownIssue("BUG: a click held when the lid closed stays held after wake — the next mouse movement drags") {
            #expect(!swallowed)
            #expect(drags(Array(rig.output.events[mark...])).isEmpty, "\(p.report())")
            #expect(!rig.engine.buttonDown)
        }
    }

    @Test("Lid closed with a click held: after wake, an external mouse click must reach apps")
    func heldThenExternalMouseClicks() {
        let rig = TestRig()
        let p = Performer(rig: rig)
        feed(p, [8, 40, 70, 70])
        p.wait(eightHours)
        let result = p.externalMouseClick()
        withKnownIssue("BUG: a click held when the lid closed stays held after wake — the mouse's click is swallowed") {
            #expect(!result.down)
            #expect(!result.up)
        }
    }

    /// A two-finger scroll is under way when the lid closes; after
    /// wake a new finger reuses touch ID 1. The gate still counts ID
    /// 1 as a finger that moved in the scroll, so the classification
    /// sticks and the light click is dropped.
    @Test("Lid closed mid-scroll: after wake, a finger reusing a scroll touch ID clicks normally")
    func scrollThenWakeReusedID() {
        let rig = TestRig()
        let p = Performer(rig: rig)
        for i in 0 ..< 12 {
            let y = 0.4 + 0.015 * Double(i)
            p.frame([finger(1, 18, x: 0.45, y: y), finger(2, 20, x: 0.55, y: y)], native: .none)
        }
        #expect(rig.engine.gestureMoved)
        p.wait(eightHours)
        p.perform(.click(Press(finger: 1, x: 0.3, y: 0.3)))
        #expect(p.violations().isEmpty, "\(p.report())")
        withKnownIssue("BUG: a scroll classification from before sleep sticks to a reused touch ID and drops the click") {
            #expect(p.clicks.count == 1, "\(p.report())")
        }
    }

    @Test("Lid closed with a silent click held (thumb resting): the wake lift releases it silently")
    func silentHeldThenWake() {
        let rig = TestRig()
        let p = Performer(rig: rig)
        for _ in 0 ..< 38 { p.frame([thumb]) }
        feed(p, [8, 40, 70, 70, 70, 70], others: [thumb])
        #expect(rig.engine.buttonDown)
        #expect(hapticCount(rig.output.events) == 0)
        p.wait(eightHours)
        p.lift()
        #expect(p.violations().isEmpty, "\(p.report())")
        #expect(ups(rig.output.events) == 1)
        #expect(hapticCount(rig.output.events) == 0, "a silent click releases silently, even across sleep")
    }

    /// The hand never moved: the same thumb and pointing finger are
    /// still on the pad when the trackpad reports again.
    @Test("Lid closed with a thumb resting and a finger pointing: the same touches after wake click nothing until a press")
    func staleTouchesSurviveWake() {
        let rig = TestRig()
        let p = Performer(rig: rig)
        for _ in 0 ..< 38 { p.frame([thumb, finger(1, 14)], pointer: 1) }
        p.wait(eightHours)
        for _ in 0 ..< 20 { p.frame([thumb, finger(1, 14)], pointer: 1) }
        #expect(p.clicks.isEmpty, "\(p.report())")
        feed(p, [30, 55, 70, 70, 70, 70, 40, 14], others: [thumb])
        p.lift()
        #expect(p.violations().isEmpty, "\(p.report())")
        #expect(p.clicks.count == 1, "\(p.report())")
        #expect(hapticCount(rig.output.events) == 0, "pressed beside a resting thumb: silent")
    }

    /// Two fingers set down together, then nothing for 8 h (a clock
    /// that counts sleep), then one presses. That is a press with a
    /// resting finger, not a two-finger tap — they landed hours ago.
    @Test("Fingers set down together before sleep, one presses after: a resting-finger click, not a two-finger tap")
    func landedTogetherBeforeSleep() {
        let rig = TestRig()
        let p = Performer(rig: rig)
        p.frame([finger(1, 10), finger(2, 10, x: 0.6)])
        p.frame([finger(1, 14), finger(2, 14, x: 0.6)])
        p.wait(eightHours)
        feed(p, [30, 55, 70, 70, 70, 70, 40, 14], others: [finger(2, 14, x: 0.6)])
        p.lift()
        #expect(p.violations().isEmpty, "\(p.report())")
        #expect(p.clicks.count == 1, "\(p.report())")
    }

    @Test("Lid closed mid-jab with macOS's native up lost: after wake a jab is one clean click")
    func jabHeldThenWake() {
        let rig = TestRig()
        let before = Performer(rig: rig)
        before.frame([finger(1, 8)], pointer: 1)
        before.frame([finger(1, 150)], pointer: 1, nativeFirst: true)
        #expect(rig.engine.buttonDown)
        rig.advance(eightHours)
        rig.liftAll()
        rig.advance(1)
        let woke = Performer(rig: rig)
        woke.perform(.click(.jab()))
        #expect(woke.violations().isEmpty, "\(woke.report())")
        #expect(woke.leakedNativePresses == 0)
        #expect(downs(rig.output.events).map(\.state) == [1, 1])
        #expect(ups(rig.output.events) == 2)
    }
}

// MARK: - Event tap disabled and re-enabled

/// macOS disables an event tap that is too slow (timeout) or on user
/// input; LightClickEngine re-enables it on the next callback. While
/// it is off, native mouse events go straight to apps and the engine
/// never hears of them; events can also arrive late or twice.
@MainActor
@Suite("Lifecycle: event tap disabled and re-enabled")
struct LifecycleEventTapTests {
    @Test("Tap disabled as a firm press's native down fires: our click still pairs, the next press is normal")
    func nativeDownMissed() {
        let rig = TestRig()
        let p = Performer(rig: rig)
        feed(p, [8, 40, 70, 100, 130, 130, 90, 50], native: .none)
        _ = rig.nativeUp() // re-enabled in time for the release
        feed(p, [30, 8], native: .none)
        p.lift()
        #expect(problems(rig).isEmpty, "\(problems(rig))")
        #expect(p.clicks.count == 1)

        p.wait(1)
        let after = Performer(rig: rig)
        after.perform(.click(.firm()))
        #expect(after.violations().isEmpty, "\(after.report())")
        #expect(after.clicks.count == 2)
        #expect(after.clicks.last?.clickState == 1)
    }

    @Test("Tap disabled as a jab's native up fires: the next jab is one clean click")
    func jabNativeUpMissed() {
        let rig = TestRig()
        let before = Performer(rig: rig)
        before.frame([finger(1, 8)], pointer: 1)
        before.frame([finger(1, 150)], pointer: 1, nativeFirst: true)
        rawFrame(rig, [finger(1, 150)])
        rawFrame(rig, [finger(1, 8)])
        rawFrame(rig, [])
        rig.advance(0.6)
        let after = Performer(rig: rig)
        after.perform(.click(.jab()))
        #expect(after.violations().isEmpty, "\(after.report())")
        #expect(after.leakedNativePresses == 0)
        #expect(problems(rig).isEmpty, "\(problems(rig))")
        #expect(downs(rig.output.events).count == 2)
    }

    enum Kind: String, CaseIterable, Sendable { case jab, firm, light }

    /// An external mouse's down passes through and the engine marks
    /// macOS's button as held until its up — but the up is lost to a
    /// disabled tap. That mark never expires for mouse-ups, so the
    /// next trackpad press whose native up arrives after our release
    /// (a jab: our click releases on the same frame) has its up let
    /// through, though its down was swallowed.
    @Test("After an external mouse's up is lost to a disabled tap, a trackpad press's native release is still swallowed",
          arguments: Kind.allCases)
    func staleNativeHold(kind: Kind) {
        let rig = TestRig()
        #expect(rig.nativeDown() == false, "external mouse down passes")
        rig.advance(0.6) // its up is lost
        let p = Performer(rig: rig)
        p.perform(.click(kind == .jab ? .jab() : kind == .firm ? .firm() : .light()))
        #expect(p.clicks.count == 1, "\(p.report())")
        #expect(problems(rig).isEmpty, "\(problems(rig))")
        withKnownIssue("BUG: a stale passed-through native press makes a later jab's native up leak unpaired to apps") {
            #expect(p.violations().isEmpty, "\(p.report())")
        } when: {
            kind == .jab
        }
    }

    @Test("A native down delivered twice while our click is held adds nothing")
    func duplicateNativeDown() {
        let rig = TestRig()
        let p = Performer(rig: rig)
        feed(p, [8, 40, 70, 100])
        let mark = rig.output.events.count
        #expect(rig.nativeDown(), "the duplicate is swallowed")
        #expect(rig.output.events.count == mark, "no second down, no extra pulse")
        feed(p, [130, 60, 30, 8])
        p.lift()
        #expect(p.violations().isEmpty, "\(p.report())")
        #expect(p.clicks.count == 1)
    }

    @Test("A native up delivered twice right after our release is swallowed both times")
    func duplicateNativeUp() {
        let rig = TestRig()
        let p = Performer(rig: rig)
        feed(p, [8, 40, 70, 100, 130, 60, 30])
        #expect(!rig.engine.buttonDown)
        #expect(rig.nativeUp(), "the duplicate up is the same echo")
        feed(p, [8])
        p.lift()
        #expect(p.violations().isEmpty, "\(p.report())")
        #expect(p.clicks.count == 1)
    }

    /// The main thread stalls: touch frames and the tap's native down
    /// queue up, and the frames get processed first. By the time the
    /// native down of this same press reaches the tap, our click has
    /// already released, the finger still easing off.
    @Test("A native down arriving after our click released (finger still easing) must not click again")
    func lateNativeDown() {
        let rig = TestRig()
        let p = Performer(rig: rig)
        feed(p, [8, 40, 70, 100, 130, 100, 60, 30], native: .none)
        #expect(p.clicks.count == 1)
        let mark = rig.output.events.count
        let swallowed = rig.nativeDown()
        let upSwallowed = rig.nativeUp()
        feed(p, [8], native: .none)
        p.lift()
        #expect(problems(rig).isEmpty, "\(problems(rig))")
        #expect(swallowed == upSwallowed, "a native press is swallowed or passed whole")
        withKnownIssue("BUG (low): a late native down for a press we already released fires a second click and pulse") {
            #expect(rig.output.events.count == mark, "\(p.report())")
            #expect(p.clicks.count == 1)
        }
    }

    /// The tap is re-enabled after a timeout and the native up of a
    /// firm press (whose down we swallowed) arrives 200 ms after our
    /// release — past the 150 ms echo window.
    @Test("A native up arriving > 150 ms after our release must still be swallowed (its down was)")
    func lateNativeUp() {
        let rig = TestRig()
        let p = Performer(rig: rig)
        feed(p, [8, 40, 70, 100, 130]) // native down swallowed at 100
        rawFrame(rig, [finger(1, 60)])
        rawFrame(rig, [finger(1, 30)])
        rawFrame(rig, [finger(1, 8)])
        rawFrame(rig, [])
        rig.advance(0.2)
        let upSwallowed = rig.nativeUp()
        #expect(problems(rig).isEmpty, "\(problems(rig))")
        withKnownIssue("BUG (low): a native up delayed past the 150 ms echo window leaks to apps without its down") {
            #expect(upSwallowed)
        }
    }

    @Test("Tap disabled mid-drag: moves it missed aren't dragged; after re-enable the drag resumes as the same press")
    func tapDisabledMidDrag() {
        let rig = TestRig()
        let p = Performer(rig: rig)
        feed(p, [8, 40, 70, 70])
        p.slide(finger: 1, from: (0.5, 0.5), by: (0.03, 0), frames: 5, pressure: { _ in 70 })
        let before = drags(rig.output.events).count
        // Tap off: the cursor still moves, the engine never hears of it.
        for i in 1 ... 5 {
            rig.clock.cursor.x += 6
            p.frame([finger(1, 70, x: 0.53 + 0.006 * Double(i))])
        }
        #expect(drags(rig.output.events).count == before)
        #expect(rig.engine.dragLatched)
        p.slide(finger: 1, from: (0.56, 0.5), by: (0.04, 0), frames: 5, pressure: { _ in 70 })
        feed(p, [40, 3], x: 0.6)
        p.lift()
        #expect(p.violations().isEmpty, "\(p.report())")
        #expect(p.clicks.count == 1)
        #expect(p.clicks.first?.isDrag == true)
        #expect(p.clicks.first?.upPoint == rig.clock.cursor)
        #expect(drags(rig.output.events).count > before)
    }

    @Test("Tap disabled for a whole jab: the pressure path alone clicks once, with both pulses")
    func tapDisabledWholeJab() {
        let rig = TestRig()
        let p = Performer(rig: rig)
        feed(p, Press.jab().curve, native: .none)
        p.lift()
        #expect(p.violations().isEmpty, "\(p.report())")
        #expect(p.clicks.count == 1)
        #expect(hapticCount(rig.output.events) == 2)
        p.wait(0.6)
        let after = Performer(rig: rig)
        after.perform(.click(.jab()))
        #expect(after.violations().isEmpty, "\(after.report())")
        #expect(after.leakedNativePresses == 0)
    }
}

// MARK: - Accessibility revoked, output gone

/// Revoking Accessibility mid-session silences the event tap (no
/// native events at all) and makes posting ineffective; the touch
/// stream keeps going, so the engine keeps deciding. When it comes
/// back, everything must still pair up. The output itself is weak:
/// `setOutput(nil)` and back models it disappearing mid-press.
@MainActor
@Suite("Lifecycle: Accessibility revoked and output gone")
struct LifecycleOutputTests {
    enum Revoked: String, CaseIterable, Sendable {
        case lightClick, firmClick, jab, drag, doubleClick, twoFingerClick, scroll, restingThumbClick
    }

    /// Plays `g` with no native events reaching the engine (cursor
    /// moves happen, the tap just never sees them).
    static func playWithoutTap(_ g: Revoked, _ p: Performer) {
        let rig = p.rig
        func f(_ c: [Contact]) { p.frame(c, pointer: nil, native: .none) }
        switch g {
        case .lightClick: Press.light().curve.forEach { f([finger(1, $0)]) }
        case .firmClick: Press.firm().curve.forEach { f([finger(1, $0)]) }
        case .jab: Press.jab().curve.forEach { f([finger(1, $0)]) }
        case .drag:
            [8.0, 40, 70, 70].forEach { f([finger(1, $0)]) }
            for i in 1 ... 15 {
                rig.clock.cursor.x += 7
                f([finger(1, 70 - 20 * sin(Double(i) / 15 * .pi), x: 0.5 + 0.007 * Double(i))])
            }
            [40.0, 3].forEach { f([finger(1, $0, x: 0.605)]) }
        case .doubleClick:
            Press.quick().curve.forEach { f([finger(1, $0)]) }
            f([])
            p.wait(0.1)
            Press.quick().curve.forEach { f([finger(1, $0)]) }
        case .twoFingerClick:
            for v in [8.0, 26, 44, 62, 80, 80, 80, 50, 20] { f([finger(1, v, x: 0.45), finger(2, v, x: 0.55)]) }
        case .scroll:
            for i in 0 ..< 12 {
                let y = 0.4 + 0.015 * Double(i)
                f([finger(1, 18, x: 0.45, y: y), finger(2, 20, x: 0.55, y: y)])
            }
        case .restingThumbClick:
            for _ in 0 ..< 38 { f([thumb]) }
            Press.light().curve.forEach { f([thumb, finger(1, $0)]) }
        }
        f([])
    }

    @Test("Accessibility revoked during a gesture, then restored: decisions unchanged, then firm click and jab are clean",
          arguments: Revoked.allCases)
    func revokedThenRestored(_ g: Revoked) {
        let rig = TestRig()
        let p = Performer(rig: rig)
        let start = rig.clock.cursor
        Self.playWithoutTap(g, p)
        #expect(problems(rig).isEmpty, "\(problems(rig))")
        let states = downs(rig.output.events).map(\.state)
        switch g {
        case .lightClick, .firmClick, .jab, .restingThumbClick: #expect(states == [1], "\(p.report())")
        case .doubleClick: #expect(states == [1, 2], "\(p.report())")
        case .twoFingerClick, .scroll: #expect(states.isEmpty, "\(p.report())")
        case .drag:
            #expect(states == [1], "\(p.report())")
            #expect(drags(rig.output.events).isEmpty, "no moves reach the tap, so no dragged events")
            #expect(p.clicks.first?.upPoint == rig.clock.cursor, "the latch follows the cursor: dropped at the target")
            #expect(rig.clock.cursor != start)
        }

        p.wait(1)
        let restored = Performer(rig: rig)
        restored.perform(.click(.firm()))
        restored.wait(1)
        restored.perform(.click(.jab()))
        #expect(restored.violations().isEmpty, "\(restored.report())")
        #expect(restored.leakedNativePresses == 0)
        #expect(downs(rig.output.events).count == states.count + 2)
        #expect(downs(rig.output.events).suffix(2).map(\.state) == [1, 1])
    }

    /// The press began while the tap was silent (its native down went
    /// straight to apps, our down went nowhere). Restored mid-press,
    /// macOS's native up arrives: swallowing it and posting our own
    /// up gives apps exactly one release for the native down.
    @Test("Accessibility restored mid-press: the native up is swallowed and our up is posted once")
    func restoredMidPress() {
        let rig = TestRig()
        let p = Performer(rig: rig)
        feed(p, [8, 40, 70, 100, 130, 90], native: .none)
        #expect(rig.engine.buttonDown)
        let mark = rig.output.events.count
        #expect(rig.nativeUp())
        feed(p, [50, 30, 8], native: .none)
        p.lift()
        #expect(ups(Array(rig.output.events[mark...])) == 1)
        #expect(problems(rig).isEmpty, "\(problems(rig))")
    }

    @Test("Output gone for a whole click: nothing posted; output back: the next click is normal with a fresh number")
    func outputGoneForAClick() {
        let rig = TestRig()
        let p = Performer(rig: rig)
        rig.engine.setOutput(nil)
        p.perform(.click(.light()))
        #expect(rig.output.events.isEmpty)
        #expect(!rig.engine.buttonDown)
        rig.engine.setOutput(rig.output)
        p.wait(1)
        p.perform(.click(.light()))
        #expect(p.violations().isEmpty, "\(p.report())")
        #expect(p.clicks.count == 1)
        #expect(p.clicks.first?.clickState == 1)
        #expect(p.clicks.first?.upAt != nil)
    }

    /// Whether the restored output should be told about a press whose
    /// down or up went nowhere is an open question; these only check
    /// that the engine itself comes out clean and the next press on
    /// the restored output pairs.
    @Test("Output gone mid-press, back after the lift: the engine is clean and the next press pairs")
    func outputGoneMidPress() {
        let rig = TestRig()
        let p = Performer(rig: rig)
        feed(p, [8, 40, 70, 70])
        rig.engine.setOutput(nil)
        feed(p, [70, 40, 8])
        p.lift()
        #expect(!rig.engine.buttonDown)
        rig.engine.setOutput(rig.output)
        p.wait(1)
        let mark = rig.output.events.count
        p.perform(.click(.light()))
        let tail = Array(rig.output.events[mark...])
        #expect(downs(tail).count == 1 && ups(tail) == 1, "\(tail)")
        #expect(downs(tail).first?.number == 2)
        #expect(Invariants.check(tail, doubleClickInterval: 0.5, settled: true).isEmpty)
    }

    @Test("Output gone before the press fires, back while it is held: the engine is clean and the next press pairs")
    func outputBackWhileHeld() {
        let rig = TestRig()
        let p = Performer(rig: rig)
        rig.engine.setOutput(nil)
        feed(p, [8, 40, 70, 70])
        #expect(rig.engine.buttonDown)
        rig.engine.setOutput(rig.output)
        feed(p, [70, 40, 8])
        p.lift()
        #expect(!rig.engine.buttonDown)
        p.wait(1)
        let mark = rig.output.events.count
        p.perform(.click(.light()))
        let tail = Array(rig.output.events[mark...])
        #expect(downs(tail).count == 1 && ups(tail) == 1, "\(tail)")
        #expect(Invariants.check(tail, doubleClickInterval: 0.5, settled: true).isEmpty)
    }

    @Test("Output gone mid-drag and back: dragged events resume with the press's number; one up")
    func outputGoneMidDrag() {
        let rig = TestRig()
        let p = Performer(rig: rig)
        feed(p, [8, 40, 70, 70])
        p.slide(finger: 1, from: (0.5, 0.5), by: (0.03, 0), frames: 5, pressure: { _ in 70 })
        rig.engine.setOutput(nil)
        p.slide(finger: 1, from: (0.53, 0.5), by: (0.03, 0), frames: 5, pressure: { _ in 70 })
        rig.engine.setOutput(rig.output)
        p.slide(finger: 1, from: (0.56, 0.5), by: (0.04, 0), frames: 5, pressure: { _ in 70 })
        feed(p, [40, 3], x: 0.6)
        p.lift()
        #expect(p.violations().isEmpty, "\(p.report())")
        #expect(p.clicks.count == 1)
        #expect(p.clicks.first?.isDrag == true)
        #expect(p.clicks.first?.upPoint == rig.clock.cursor)
    }
}

// MARK: - Threshold preset changed mid-use

/// The preset menu writes the threshold straight into the running
/// engine. With the app on, the menu click itself is our light click;
/// NSMenu acts on its mouse-up, so the new value lands while that
/// finger is still on the glass, easing off.
@MainActor
@Suite("Lifecycle: threshold preset changed mid-use")
struct LifecycleSettingsTests {
    struct Change: CustomTestStringConvertible, Sendable {
        let from: Double, to: Double
        var testDescription: String { "\(Int(from)) → \(Int(to))" }
    }

    /// Every lowering between presets except 80 → 30, which
    /// RobustThresholdTests already pins.
    nonisolated static let lowerings: [Change] = [(40, 30), (50, 30), (50, 40), (60, 30), (60, 40), (60, 50),
                                                  (80, 40), (80, 50), (80, 60)].map { Change(from: $0.0, to: $0.1) }

    /// A relaxed ease-off: the finger stays on the pad after the menu
    /// click and lightens over ~200 ms (5 units a frame).
    @Test("Lowering the preset from the menu as the finger eases off: still one click", arguments: lowerings)
    func lowerAsFingerEasesOff(_ c: Change) {
        let rig = TestRig(threshold: c.from)
        let p = Performer(rig: rig)
        let curve = [8.0, 40, 70, 100, 130, 130] + stride(from: 125.0, through: 5, by: -5)
        var changedAt: Int?
        for (i, pressure) in curve.enumerated() {
            p.frame([finger(1, pressure)], pointer: 1)
            if changedAt == nil, !p.clicks.isEmpty, !rig.engine.buttonDown {
                rig.engine.threshold = c.to
                changedAt = i
            }
        }
        p.lift()
        guard let changedAt else {
            Issue.record("the menu click never released")
            return
        }
        let rearms = curve[(changedAt + 1)...].contains { $0 >= c.to }
        #expect(p.violations().isEmpty, "\(p.report())")
        withKnownIssue("BUG: lowering the threshold re-arms a finger that is still easing off — phantom double-click") {
            #expect(p.clicks.count == 1, "\(p.report())")
        } when: {
            rearms
        }
    }

    @Test("Raising the preset under a held click still above the new release line: held, released at the new line")
    func raiseAboveNewReleaseLine() {
        let rig = TestRig(threshold: 50)
        let p = Performer(rig: rig)
        feed(p, [8, 40, 65, 65])
        rig.engine.threshold = 80 // release line 56
        feed(p, [65, 65, 60])
        #expect(rig.engine.buttonDown)
        let releaseTime = rig.clock.time
        feed(p, [55, 30, 8])
        p.lift()
        #expect(p.violations().isEmpty, "\(p.report())")
        #expect(p.clicks.count == 1)
        #expect(p.clicks.first?.upAt == releaseTime)
    }

    @Test("Lowering the preset mid latched drag: held to the drop, released only near zero of the new preset")
    func lowerMidLatchedDrag() {
        let rig = TestRig(threshold: 80)
        let p = Performer(rig: rig)
        feed(p, [10, 50, 90, 90])
        p.slide(finger: 1, from: (0.5, 0.5), by: (0.1, 0), frames: 10, pressure: { _ in 90 })
        #expect(rig.engine.dragLatched)
        rig.engine.threshold = 30 // latched release line 3
        p.slide(finger: 1, from: (0.6, 0.5), by: (0.05, 0), frames: 5, pressure: { _ in 10 })
        #expect(rig.engine.buttonDown)
        let releaseTime = rig.clock.time
        feed(p, [2], x: 0.65)
        p.lift()
        #expect(p.violations().isEmpty, "\(p.report())")
        #expect(p.clicks.count == 1, "\(p.report())")
        #expect(p.clicks.first?.isDrag == true)
        #expect(p.clicks.first?.upAt == releaseTime)
    }

    @Test("Raising the preset between double-click halves: the too-light press doesn't click, the next one chains as #2")
    func raiseBetweenHalves() {
        let rig = TestRig(threshold: 40)
        let p = Performer(rig: rig)
        p.perform(.click(.quick()))
        rig.engine.threshold = 80
        p.wait(0.05)
        p.perform(.click(.quick())) // peaks at 68
        p.wait(0.05)
        p.perform(.click(Press(peak: 100, rampFrames: 2, holdFrames: 2, releaseFrames: 2)))
        #expect(p.violations().isEmpty, "\(p.report())")
        #expect(downs(p.events).map(\.state) == [1, 2], "\(p.report())")
    }

    @Test("Raising the preset during a resting-thumb dwell cancels the pending click")
    func raiseMidDwell() {
        let rig = TestRig(threshold: 50)
        let p = Performer(rig: rig)
        for _ in 0 ..< 38 { p.frame([thumb]) }
        feed(p, [8, 30, 55, 55], others: [thumb])
        #expect(!rig.engine.buttonDown)
        rig.engine.threshold = 60
        feed(p, [55, 55, 55, 30, 8], others: [thumb])
        p.frame([thumb])
        p.lift()
        #expect(p.violations().isEmpty, "\(p.report())")
        #expect(p.clicks.isEmpty, "\(p.report())")
    }

    @Test("Lowering the preset during a resting-thumb press: it still needs its dwell, then clicks once, silently")
    func lowerMidRestingPress() {
        let rig = TestRig(threshold: 60)
        let p = Performer(rig: rig)
        for _ in 0 ..< 38 { p.frame([thumb]) }
        feed(p, [8, 30, 45, 45], others: [thumb])
        rig.engine.threshold = 40
        feed(p, [45, 45], others: [thumb])
        #expect(!rig.engine.buttonDown, "two frames past the new line: still dwelling")
        feed(p, [45, 45, 20, 8], others: [thumb])
        p.frame([thumb])
        p.lift()
        #expect(p.violations().isEmpty, "\(p.report())")
        #expect(p.clicks.count == 1, "\(p.report())")
        #expect(hapticCount(rig.output.events) == 0)
    }

    @Test("Raising the preset under a held jab: still one click, released at the new line, native up swallowed")
    func raiseUnderJab() {
        let rig = TestRig(threshold: 50)
        let p = Performer(rig: rig)
        p.frame([finger(1, 8)], pointer: 1)
        p.frame([finger(1, 150)], pointer: 1, nativeFirst: true)
        rig.engine.threshold = 80
        feed(p, [150, 100, 60])
        #expect(rig.engine.buttonDown)
        feed(p, [50, 8])
        p.lift()
        #expect(p.violations().isEmpty, "\(p.report())")
        #expect(p.clicks.count == 1)
        #expect(p.leakedNativePresses == 0)
    }

    /// A silent click beside a resting thumb releases; the preset is
    /// lowered as the finger eases off slowly. The 3-frame dwell does
    /// not protect: three easing frames above the new line re-press.
    @Test("Lowering the preset as a silent (thumb resting) click eases off: no phantom click")
    func lowerAsSilentClickEases() {
        let rig = TestRig(threshold: 80)
        let p = Performer(rig: rig)
        for _ in 0 ..< 38 { p.frame([thumb]) }
        feed(p, [8, 50, 100, 100, 100, 100, 70, 55], others: [thumb])
        #expect(p.clicks.count == 1)
        #expect(!rig.engine.buttonDown)
        rig.engine.threshold = 40
        feed(p, [50, 45, 40, 35, 25, 10], others: [thumb])
        p.frame([thumb])
        p.lift()
        #expect(p.violations().isEmpty, "\(p.report())")
        withKnownIssue("BUG: lowering the threshold re-arms an easing finger even beside a resting thumb") {
            #expect(p.clicks.count == 1, "\(p.report())")
        }
    }

    @Test("Preset changed while the app is stopped: the first press after start uses the new preset")
    func changedWhileStopped() {
        let rig = TestRig(threshold: 50)
        let p = Performer(rig: rig)
        p.perform(.click(.light()))
        rig.engine.reset()
        rig.engine.threshold = 80
        p.wait(1)
        let after = Performer(rig: rig)
        after.perform(.click(.light())) // peaks at 70
        #expect(after.clicks.count == 1, "70 is below the new preset\n\(after.report())")
        after.wait(1)
        after.perform(.click(Press(peak: 100)))
        #expect(after.violations().isEmpty, "\(after.report())")
        #expect(after.clicks.count == 2)
        #expect(after.clicks.last?.clickState == 1)
    }
}
