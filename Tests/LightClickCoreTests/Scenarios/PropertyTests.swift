import Foundation
import Testing
@testable import LightClickCore

// Property tests: rules that must hold for ANY input, not just the
// cases someone thought of. Gestures are scripted as plain data
// (`Step`s) so they can be transformed — shifted, mirrored,
// renumbered, re-timed, re-scaled — and replayed through the same
// `Performer` the scenario suites use. Shrunk reproducers of
// property failures live in PropertyReproducerTests.swift.
//
// Seeded sessions: `FUZZ_SEED=<n> ./scripts/test.sh --filter Property`
// reruns one seed in place of the fixed list (as FuzzTests does).

// MARK: - Scripted input

private enum Step {
    case frame([Contact], pointer: Int32?, native: NativeButton, nativeFirst: Bool)
    case wait(Double)
    /// A native left click with no touch frame behind it — macOS's
    /// tap click (Tap to click live) or an external mouse. `mustPass`:
    /// both events must reach apps.
    case nativeClick(hold: Double, mustPass: Bool)
    /// macOS's tap click whose mouse-up never reaches the event tap
    /// (the device recording shows it happens). The down must pass.
    case tapClickUpLost
    case mouseMove(ClickPoint)
}

private let liftStep = Step.frame([], pointer: nil, native: .auto, nativeFirst: false)
private let frameDT = 0.008

private func frame(_ contacts: [Contact], pointer: Int32? = nil, native: NativeButton = .auto) -> Step {
    .frame(contacts, pointer: pointer, native: native, nativeFirst: false)
}

/// One finger following `curve` (no lift). `jabAt`: macOS's native
/// press is delivered before the first frame at or above it.
private func pressSteps(_ curve: [Double], id: Int32 = 1, x: Double = 0.5, y: Double = 0.5, major: Double = 10,
                        jabAt: Double? = nil) -> [Step] {
    var fired = false
    return curve.map { pressure in
        let jab = jabAt.map { !fired && pressure >= $0 } ?? false
        if jab { fired = true }
        return .frame([Contact(id: id, x: x, y: y, pressure: pressure, major: major)], pointer: id, native: .auto, nativeFirst: jab)
    }
}

private func click(_ p: Press, nativeAt: Double = 90) -> [Step] {
    pressSteps(p.curve, id: p.finger, x: p.x, y: p.y, major: p.major, jabAt: p.nativeFirst ? nativeAt : nil) + [liftStep]
}

private func multiClick(_ n: Int, gap: Double, _ p: Press, nativeAt: Double = 90) -> [Step] {
    (0 ..< n).flatMap { i in (i > 0 ? [Step.wait(gap)] : []) + click(p, nativeAt: nativeAt) }
}

private func slide(_ id: Int32, from: (Double, Double), by: (Double, Double), frames: Int,
                   pressure: (Double) -> Double) -> [Step] {
    (0 ... frames).map { i in
        let t = Double(i) / Double(max(1, frames))
        return frame([Contact(id: id, x: from.0 + by.0 * t, y: from.1 + by.1 * t, pressure: pressure(t))], pointer: id)
    }
}

/// Mirrors `Performer.drag`: ramp, brief hold, slide with a pressure
/// dip, settle, release, lift.
private func drag(_ p: Press, dx: Double, dy: Double, frames: Int, dipTo: Double) -> [Step] {
    let ramp = (0 ... max(1, p.rampFrames)).map { i in p.landing + (p.peak - p.landing) * Double(i) / Double(max(1, p.rampFrames)) }
    let hold = Array(repeating: p.peak, count: max(1, p.holdFrames / 2))
    let release = (1 ... max(1, p.releaseFrames)).map { i in p.peak + (p.landing - p.peak) * Double(i) / Double(max(1, p.releaseFrames)) }
    let end = (p.x + dx, p.y + dy)
    return pressSteps(ramp + hold, id: p.finger, x: p.x, y: p.y)
        + slide(p.finger, from: (p.x, p.y), by: (dx, dy), frames: frames) { t in p.peak - (p.peak - dipTo) * sin(t * .pi) }
        + pressSteps([p.peak] + release, id: p.finger, x: end.0, y: end.1) + [liftStep]
}

/// One finger hovers across the pad (cursor follows), stops, then
/// presses where it stopped — without lifting.
private func pointThenClick(_ p: Press, dx: Double, dy: Double, frames: Int, nativeAt: Double = 90) -> [Step] {
    let end = (p.x + dx, p.y + dy)
    return slide(p.finger, from: (p.x, p.y), by: (dx, dy), frames: frames) { _ in p.landing }
        + pressSteps(Array(repeating: p.landing, count: 3) + p.curve.dropFirst(), id: p.finger, x: end.0, y: end.1,
                     jabAt: p.nativeFirst ? nativeAt : nil)
        + [liftStep]
}

/// `rest` (a thumb, or a palm) lands `settle` frames before the
/// gesture and stays on the glass throughout: in every frame, through
/// every pause (frames keep arriving while it rests) and every lift
/// of the other fingers; it lifts last.
private func withResting(_ steps: [Step], _ rest: Contact, settle: Int = 36) -> [Step] {
    var out = Array(repeating: frame([rest]), count: settle)
    for step in steps {
        switch step {
        case let .frame(contacts, pointer, native, first):
            out.append(.frame([rest] + contacts, pointer: pointer, native: native, nativeFirst: first))
        case let .wait(seconds):
            out += Array(repeating: frame([rest]), count: Int((seconds / frameDT).rounded()))
        default:
            out.append(step)
        }
    }
    return out + [frame([rest]), frame([rest]), liftStep]
}

/// Mirrors `Performer.scroll` (no landing spike): fingers land a
/// frame apart, move together, leave a frame apart.
private func scroll(fingers n: Int, dx: Double, dy: Double, frames: Int, heavy: Double?) -> [Step] {
    func contacts(_ t: Double, landed: Bool) -> [Contact] {
        (0 ..< n).map { k in
            var pressure = landed ? 18.0 + Double(k) * 2 : 10
            if landed, t > 0, k == 0, let heavy { pressure = heavy }
            return Contact(id: Int32(k + 1), x: 0.35 + Double(k) * 0.06 + dx * t, y: 0.45 + dy * t, pressure: pressure)
        }
    }
    var out: [Step] = (1 ..< n).map { k in frame(Array(contacts(0, landed: false).prefix(k))) }
    out.append(frame(contacts(0, landed: true)))
    out += (1 ... frames).map { i in frame(contacts(Double(i) / Double(frames), landed: true)) }
    out += stride(from: n - 1, through: 1, by: -1).map { k in frame(Array(contacts(1, landed: true).prefix(k))) }
    return out + [liftStep]
}

/// Both fingers press together: macOS's secondary click, which posts
/// no left-button events.
private func twoFingerClick(peak: Double, offset: Int = 0) -> [Step] {
    var out: [Step] = (0 ... 7 + offset).map { i in
        let a = 8 + (peak - 8) * min(1, Double(i) / 4)
        let b = 8 + (peak - 8) * min(1, max(0, Double(i - offset)) / 4)
        return frame([Contact(id: 1, x: 0.45, y: 0.5, pressure: a), Contact(id: 2, x: 0.55, y: 0.5, pressure: b)], native: .none)
    }
    out += (1 ... 3).map { i in
        let p = peak + (8 - peak) * Double(i) / 3
        return frame([Contact(id: 1, x: 0.45, y: 0.5, pressure: p), Contact(id: 2, x: 0.55, y: 0.5, pressure: p)], native: .none)
    }
    return out + [liftStep]
}

/// A light tap (well under every threshold). With Tap to click live
/// macOS posts its own click ~0.2 s after the lift (device recording).
private func tap(id: Int32 = 1, x: Double = 0.5, y: Double = 0.5, frames: Int = 8, tapToClick: Bool, upLost: Bool = false) -> [Step] {
    let touch: [Step] = (0 ..< frames).map { i in
        frame([Contact(id: id, x: x, y: y, pressure: [4, 9, 12, 10, 8][min(i, 4)])], pointer: id, native: .none)
    }
    return touch + [liftStep] + (tapToClick ? [.wait(0.2), upLost ? .tapClickUpLost : .nativeClick(hold: 0.005, mustPass: true)] : [])
}

private let thumbLight = Contact(id: 9, x: 0.3, y: 0.86, pressure: 10, major: 13)
private let thumbHeavy = Contact(id: 9, x: 0.72, y: 0.9, pressure: 22, major: 14)

// MARK: - Transforms on scripts

private func mapContacts(_ steps: [Step], pointer: (Int32) -> Int32 = { $0 }, _ f: (Contact) -> Contact) -> [Step] {
    steps.map { step in
        guard case let .frame(contacts, p, native, first) = step else { return step }
        return .frame(contacts.map(f), pointer: p.map(pointer), native: native, nativeFirst: first)
    }
}

/// The same gesture performed `scale` times as slowly (frames keep
/// arriving every 8 ms: runs of frames are resampled, nearest frame,
/// pauses stretched). A jab's native press stays on the first
/// resampled frame at or past its original one.
private func retimed(_ steps: [Step], by scale: Double) -> [Step] {
    var out: [Step] = []
    var run: [(contacts: [Contact], pointer: Int32?, native: NativeButton, first: Bool)] = []
    func flush() {
        guard !run.isEmpty else { return }
        let n = max(1, Int((Double(run.count) * scale).rounded()))
        let jab = run.firstIndex { $0.first }
        var jabDone = false
        for j in 0 ..< n {
            let index = min(run.count - 1, Int(Double(j) / scale))
            let old = run[index]
            let first = !jabDone && jab.map { index >= $0 } == true
            if first { jabDone = true }
            out.append(.frame(old.contacts, pointer: old.pointer, native: old.native, nativeFirst: first))
        }
        run = []
    }
    for step in steps {
        switch step {
        case let .frame(contacts, pointer, native, first) where !contacts.isEmpty:
            // A finger landing or lifting is never resampled away.
            if let last = run.last, Set(last.contacts.map(\.id)) != Set(contacts.map(\.id)) { flush() }
            run.append((contacts, pointer, native, first))
        case let .wait(seconds):
            flush()
            out.append(.wait(seconds * scale))
        default:
            flush()
            out.append(step)
        }
    }
    flush()
    return out
}

private func coordinatesInRange(_ steps: [Step]) -> Bool {
    steps.allSatisfy { step in
        guard case let .frame(contacts, _, _, _) = step else { return true }
        return contacts.allSatisfy { (0 ... 1).contains($0.x) && (0 ... 1).contains($0.y) }
    }
}

// MARK: - Playing scripts

/// What a hand can do: the live `Performer`, or the `RecordingHand`
/// that also writes the session as the debug build records it.
@MainActor
private protocol Hand: AnyObject {
    var performer: Performer { get }
    func frame(_ contacts: [Contact], pointer: Int32?, native: NativeButton, nativeFirst: Bool)
    func wait(_ seconds: Double)
    /// Returns (down swallowed, up swallowed), when observable.
    func nativeClick(hold: Double) -> (down: Bool, up: Bool)?
    /// A lone native down; returns whether it was swallowed, when observable.
    func nativeDownAlone() -> Bool?
    func mouseMove(to point: ClickPoint)
}

extension Performer: Hand {
    fileprivate var performer: Performer { self }
    fileprivate func nativeClick(hold: Double) -> (down: Bool, up: Bool)? { externalMouseClick(holdFor: hold) }
    fileprivate func nativeDownAlone() -> Bool? { rig.nativeDown() }
    fileprivate func mouseMove(to point: ClickPoint) { externalMouseMove(to: point) }
}

extension RecordingHand: Hand {
    // The recording hand logs a native click with its own 80 ms hold
    // and does not expose the swallow decisions.
    fileprivate func nativeClick(hold _: Double) -> (down: Bool, up: Bool)? {
        externalMouseClick()
        return nil
    }

    // The recording format can log a lone down, but this hand has no
    // way to: lost ups stay out of recorded sessions.
    fileprivate func nativeDownAlone() -> Bool? { nil }

    fileprivate func mouseMove(to point: ClickPoint) { externalMouseMove(to: point) }
}

/// Play `steps`; returns the native-click decisions ("pass/pass"…)
/// and any native-click problems. `each` runs after every frame.
@MainActor
@discardableResult
private func play(_ steps: [Step], on hand: some Hand, each: () -> Void = {}) -> (decisions: [String], problems: [String]) {
    var decisions: [String] = [], problems: [String] = []
    for step in steps {
        switch step {
        case let .frame(contacts, pointer, native, first):
            hand.frame(contacts, pointer: pointer, native: native, nativeFirst: first)
            each()
        case let .wait(seconds):
            hand.wait(seconds)
        case let .nativeClick(hold, mustPass):
            guard let r = hand.nativeClick(hold: hold) else { continue }
            decisions.append("\(r.down ? "swallow" : "pass")/\(r.up ? "swallow" : "pass")")
            if r.down != r.up { problems.append("native click: down \(r.down ? "swallowed" : "passed") but up \(r.up ? "swallowed" : "passed") (unpaired)") }
            if mustPass, r.down || r.up { problems.append("a native click with nothing on the glass (tap click / mouse) was swallowed") }
        case .tapClickUpLost:
            guard let swallowed = hand.nativeDownAlone() else { continue }
            decisions.append(swallowed ? "swallow/-" : "pass/-")
            if swallowed { problems.append("macOS's tap click with nothing on the glass was swallowed") }
        case let .mouseMove(point):
            hand.mouseMove(to: point)
        }
    }
    return (decisions, problems)
}

/// The observable result of a gesture: each press's click state and
/// whether it dragged, haptic pulses, native presses that leaked
/// through on top of ours, and the native-click decisions.
private struct Outcome: Equatable, CustomStringConvertible {
    var presses: [String]
    var haptics: Int
    var leaked: Int
    var native: [String]
    var description: String { "presses \(presses), haptics \(haptics), leaked \(leaked), native \(native)" }
}

@MainActor
private struct Run {
    let performer: Performer
    let outcome: Outcome
    let problems: [String]
    var report: String { performer.report(problems) }
}

/// Play `prefix` then `steps` on a fresh rig; the outcome covers
/// `steps` only.
@MainActor
private func run(_ steps: [Step], threshold: Double = 50, nativeAt: Double = 90, interval: Double = 0.5,
                 prefix: [Step] = [], each: (Performer) -> Void = { _ in }) -> Run {
    let p = Performer(rig: TestRig(threshold: threshold, doubleClickInterval: interval))
    p.nativeThreshold = nativeAt
    play(prefix, on: p)
    let start = p.events.count, leaked = p.leakedNativePresses
    let (decisions, nativeProblems) = play(steps, on: p) { each(p) }
    let slice = Array(p.events[start...])
    let outcome = Outcome(
        presses: clickRecords(slice).map { "\($0.clickState)" + ($0.isDrag ? " drag" : "") },
        haptics: slice.filter { if case .haptic = $0 { true } else { false } }.count,
        leaked: p.leakedNativePresses - leaked,
        native: decisions
    )
    return Run(performer: p, outcome: outcome, problems: p.violations() + nativeProblems)
}

// MARK: - The gesture catalog for metamorphic properties

private enum Shape: String, CaseIterable, CustomTestStringConvertible {
    case lightClick, firmClick, jab, doubleClick, drag, pointThenClick
    case thumbClick, thumbPointThenClick, scroll, twoFingerClick, tapToClick

    var testDescription: String { rawValue }

    /// Built for threshold 50 and macOS's native click at 90.
    var steps: [Step] {
        let light = Press(peak: 70, holdFrames: 5)
        switch self {
        case .lightClick: return click(light)
        case .firmClick: return click(.firm())
        case .jab: return click(.jab())
        case .doubleClick: return multiClick(2, gap: 0.1, .quick())
        case .drag: return LightClickCoreTests.drag(Press(peak: 70, holdFrames: 4), dx: 0.1, dy: 0.02, frames: 16, dipTo: 45)
        case .pointThenClick: return LightClickCoreTests.pointThenClick(Press(landing: 12, peak: 70, holdFrames: 5), dx: 0.15, dy: -0.05, frames: 15)
        case .thumbClick: return withResting(click(Press(x: 0.55, peak: 70, holdFrames: 6)), thumbLight)
        case .thumbPointThenClick:
            return withResting(LightClickCoreTests.pointThenClick(Press(x: 0.55, landing: 12, peak: 70, holdFrames: 6), dx: 0.12, dy: 0.04, frames: 12),
                               thumbLight)
        case .scroll: return LightClickCoreTests.scroll(fingers: 2, dx: 0.02, dy: 0.15, frames: 15, heavy: nil)
        case .twoFingerClick: return LightClickCoreTests.twoFingerClick(peak: 80)
        case .tapToClick: return tap(tapToClick: true)
        }
    }

    /// What it must produce, alone on a fresh rig.
    var expected: [String] {
        switch self {
        case .lightClick, .firmClick, .jab, .pointThenClick, .thumbClick, .thumbPointThenClick: ["1"]
        case .doubleClick: ["1", "2"]
        case .drag: ["1 drag"]
        case .scroll, .twoFingerClick, .tapToClick: []
        }
    }
}

private enum Transform: String, CaseIterable, CustomTestStringConvertible {
    case shifted, mirrored, renumbered, reordered, slower, faster, lighterPreset, heavierPreset, afterActivity

    var testDescription: String { rawValue }

    struct Applied {
        var steps: [Step]
        var threshold = 50.0
        var nativeAt = 90.0
        var prefix: [Step] = []
    }

    func apply(_ steps: [Step]) -> Applied {
        switch self {
        case .shifted:
            return Applied(steps: mapContacts(steps) { c in var c = c; c.x += 0.18; c.y -= 0.12; return c })
        case .mirrored:
            return Applied(steps: mapContacts(steps) { c in var c = c; c.x = 1 - c.x; return c })
        case .renumbered:
            // Touch IDs are arbitrary labels: map them (order-reversing).
            return Applied(steps: mapContacts(steps, pointer: { 100 - $0 }) { c in var c = c; c.id = 100 - c.id; return c })
        case .reordered:
            return Applied(steps: steps.map { step in
                guard case let .frame(contacts, p, n, f) = step else { return step }
                return .frame(contacts.reversed(), pointer: p, native: n, nativeFirst: f)
            })
        case .slower:
            return Applied(steps: retimed(steps, by: 1.25))
        case .faster:
            return Applied(steps: retimed(steps, by: 0.8))
        case .lighterPreset, .heavierPreset:
            // Every reading, the preset and macOS's own click scaled
            // together (30 g and 80 g presets from the 50 g baseline).
            let k = self == .lighterPreset ? 0.6 : 1.6
            return Applied(steps: mapContacts(steps) { c in var c = c; c.pressure *= k; return c },
                           threshold: 50 * k, nativeAt: 90 * k)
        case .afterActivity:
            // A scroll and a click elsewhere, then a second's idle.
            let elsewhere = Press(x: 0.2, y: 0.3, peak: 75, holdFrames: 4)
            return Applied(steps: steps,
                           prefix: LightClickCoreTests.scroll(fingers: 2, dx: 0, dy: -0.2, frames: 12, heavy: nil)
                               + [.wait(0.3), .mouseMove(ClickPoint(x: 900, y: 200))] + click(elsewhere) + [.wait(1.0),
                                   .mouseMove(ClickPoint(x: 500, y: 500))])
        }
    }
}

@MainActor
@Suite("Property: metamorphic — the same gesture, transformed, clicks the same")
struct PropertyMetamorphicTests {
    @Test(arguments: Shape.allCases, Transform.allCases)
    fileprivate func sameClicks(shape: Shape, transform: Transform) throws {
        let base = run(shape.steps)
        #expect(base.problems.isEmpty, "baseline: \(base.report)")
        #expect(base.outcome.presses == shape.expected, "baseline: \(base.outcome)\n\(base.report)")

        let t = transform.apply(shape.steps)
        try #require(coordinatesInRange(t.steps), "transform left the pad")
        let other = run(t.steps, threshold: t.threshold, nativeAt: t.nativeAt, prefix: t.prefix)
        #expect(other.problems.isEmpty, "\(transform): \(other.report)")
        #expect(other.outcome == base.outcome, "\(transform) changed the outcome\n  base: \(base.outcome)\n  \(transform): \(other.outcome)\n\(other.report)")
    }
}

// MARK: - Monotonic properties

private enum PressStyle: String, CaseIterable, CustomTestStringConvertible {
    case ramp, jab, thumbResting
    var testDescription: String { rawValue }

    func steps(peak: Double) -> [Step] {
        switch self {
        case .ramp: click(Press(peak: peak, rampFrames: 3, holdFrames: 5))
        case .jab: click(Press(peak: peak, rampFrames: 1, holdFrames: 2, releaseFrames: 1, nativeFirst: true))
        case .thumbResting: withResting(click(Press(x: 0.55, peak: peak, rampFrames: 3, holdFrames: 6)), thumbLight)
        }
    }
}

private let presets = [30.0, 40, 50, 60, 80]

@MainActor
@Suite("Property: monotonic — harder, resting fingers, lighter")
struct PropertyMonotonicTests {
    /// A clean press (one finger, no jitter) clicks exactly once at
    /// any peak from the threshold up to a hard force press, and
    /// never below it: pressing harder never loses the click.
    @Test(arguments: presets, PressStyle.allCases)
    fileprivate func harderNeverFewer(threshold: Double, style: PressStyle) {
        var counts: [(Double, Int)] = []
        for peak in [threshold * 0.6, threshold * 0.95, threshold] + stride(from: threshold + 5, through: 260, by: 7).map({ $0 }) {
            let r = run(style.steps(peak: peak), threshold: threshold)
            #expect(r.problems.isEmpty, "peak \(peak): \(r.report)")
            #expect(r.outcome.leaked == 0, "peak \(peak): macOS's own click reached apps too\n\(r.report)")
            counts.append((peak, r.outcome.presses.count))
        }
        let wrong = counts.filter { $0.1 != ($0.0 >= threshold ? 1 : 0) }
        #expect(wrong.isEmpty, "clicks by peak (expected 0 below \(threshold), 1 at or above): \(wrong)")
    }

    /// A still finger resting on the glass changes nothing about a
    /// one-finger gesture: the same presses with the same click
    /// states, and the sequence is never classified as a gesture.
    /// (Haptics may differ: beside a resting finger a light click is
    /// silent, as macOS's is.)
    @Test(arguments: [Shape.lightClick, .firmClick, .jab, .doubleClick, .drag, .pointThenClick], [thumbLight, thumbHeavy])
    fileprivate func restingThumbNeverMakesAGesture(shape: Shape, thumb: Contact) {
        let alone = run(shape.steps)
        var classified = false
        let rested = run(withResting(shape.steps, thumb)) { p in classified = classified || p.engine.gestureMoved }
        #expect(rested.problems.isEmpty, "\(rested.report)")
        #expect(!classified, "a still resting thumb turned the \(shape) into a scroll/gesture\n\(rested.report)")
        #expect(rested.outcome.presses == alone.outcome.presses,
                "alone: \(alone.outcome)\nwith \(thumb): \(rested.outcome)\n\(rested.report)")
    }

    /// One touch that never reaches the threshold never clicks —
    /// whatever its shape, length or travel — and with Tap to click
    /// live macOS's tap clicks for it pass through untouched.
    @Test(arguments: presets, [false, true])
    func lighterNeverClicks(threshold: Double, tapToClick: Bool) {
        var rng = SeededRNG(seed: UInt64(threshold) * 2 + (tapToClick ? 1 : 0))
        let p = Performer(rig: TestRig(threshold: threshold))
        var problems: [String] = []
        for _ in 0 ..< 40 {
            let frames = Int.random(in: 1 ... 90, using: &rng)
            let moves = Bool.random(using: &rng)
            let x0 = Double.random(in: 0.2 ... 0.8, using: &rng), y0 = Double.random(in: 0.2 ... 0.8, using: &rng)
            let dx = moves ? Double.random(in: -0.2 ... 0.2, using: &rng) : 0
            let dy = moves ? Double.random(in: -0.2 ... 0.2, using: &rng) : 0
            let major = Double.random(in: 8 ... 16, using: &rng)
            var pressure = Double.random(in: 0 ... 15, using: &rng)
            for i in 0 ..< frames {
                // Random walk with spikes, always under the threshold.
                pressure += Double.random(in: -8 ... 8, using: &rng)
                if Int.random(in: 0 ..< 12, using: &rng) == 0 { pressure = Double.random(in: threshold * 0.8 ..< threshold, using: &rng) }
                pressure = min(max(pressure, 0), threshold - 0.01)
                let t = Double(i) / Double(max(1, frames - 1))
                p.frame([Contact(id: 1, x: x0 + dx * t, y: y0 + dy * t, pressure: pressure, major: major)], pointer: 1)
            }
            p.lift()
            let isTap = frames <= 37 && !moves
            if tapToClick, isTap {
                p.wait(0.2)
                let r = p.externalMouseClick(holdFor: 0.005)
                if r.down || r.up { problems.append("macOS's tap click was swallowed after a \(frames)-frame light tap") }
            }
            p.wait(Double.random(in: 0.05 ... 0.7, using: &rng))
        }
        #expect(p.events.isEmpty, "a touch under the threshold produced output\n\(p.report(problems))")
        #expect(problems.isEmpty && p.violations().isEmpty, "\(p.report(problems))")
    }
}

// MARK: - Seeded random sessions with a random macOS environment

/// The Mac the session runs on.
private struct Environment: CustomStringConvertible {
    var threshold: Double
    var interval: Double
    /// Tap to click still live (it only turns off at the next login).
    var tapToClick: Bool
    /// System Settings › Click: Light / Medium / Firm — where macOS's
    /// own click fires, in app units.
    var nativeAt: Double
    /// Force Click on: some presses go on past the click into a deep
    /// force press (macOS posts pressure events, no extra left-button
    /// events — so only the presses change).
    var forceClick: Bool
    /// A mouse is plugged in and used between gestures.
    var mouse: Bool
    /// Some of macOS's tap clicks lose their mouse-up on the way to
    /// the event tap.
    var lostTapUps: Bool

    init(_ rng: inout SeededRNG, interval: Double? = nil) {
        threshold = presets.randomElement(using: &rng)!
        self.interval = interval ?? [0.25, 0.5, 0.8].randomElement(using: &rng)!
        tapToClick = Bool.random(using: &rng)
        nativeAt = [90.0, 120, 150].randomElement(using: &rng)!
        forceClick = Bool.random(using: &rng)
        mouse = Bool.random(using: &rng)
        lostTapUps = tapToClick && Int.random(in: 0 ..< 3, using: &rng) == 0
    }

    var description: String {
        "threshold \(threshold), interval \(interval), tap to click \(tapToClick ? "on" : "off"), click at \(nativeAt), "
            + "force click \(forceClick ? "on" : "off"), mouse \(mouse ? "yes" : "no")" + (lostTapUps ? ", tap-click ups get lost" : "")
    }
}

@MainActor
private func randomPress(_ rng: inout SeededRNG, _ env: Environment, finger: Int32 = 1) -> Press {
    var p = FuzzTests.randomPress(&rng, finger: finger)
    p.nativeFirst = p.peak > env.nativeAt && Int.random(in: 0 ..< 4, using: &rng) == 0
    if env.forceClick, Int.random(in: 0 ..< 4, using: &rng) == 0 {
        p.peak = env.nativeAt * Double.random(in: 1.5 ... 2.2, using: &rng)
        p.holdFrames = Int.random(in: 20 ... 60, using: &rng)
    }
    return p
}

/// One random gesture for `env`, as a name and its steps.
@MainActor
private func randomGesture(_ rng: inout SeededRNG, _ env: Environment) -> (String, [Step]) {
    func r(_ range: ClosedRange<Double>) -> Double { Double.random(in: range, using: &rng) }
    func i(_ range: ClosedRange<Int>) -> Int { Int.random(in: range, using: &rng) }
    switch Int.random(in: 0 ..< 13, using: &rng) {
    case 0, 1:
        let p = randomPress(&rng, env)
        var steps = click(p, nativeAt: env.nativeAt)
        // macOS counts a short, still touch that never clicked
        // physically as a tap and posts its own click. (After a light
        // press we already clicked for, the engine lets it through
        // too — not checked here; see the open questions.)
        if env.tapToClick, Double(p.curve.count) * frameDT <= 0.3, p.maxPressure < env.nativeAt {
            steps += [.wait(0.2), .nativeClick(hold: 0.005, mustPass: p.maxPressure < env.threshold)]
        }
        return ("click(\(p))", steps)
    case 2:
        let n = i(2 ... 3), gap = r(0.04 ... 0.3), p = randomPress(&rng, env)
        return ("multiClick(\(n), gap \(gap), \(p))", multiClick(n, gap: gap, p, nativeAt: env.nativeAt))
    case 3, 4:
        var p = randomPress(&rng, env)
        p.peak = max(p.peak, r(60 ... 150))
        let dx = r(-0.25 ... 0.25), dy = r(-0.2 ... 0.2), frames = i(8 ... 30), dip = r(8 ... p.peak)
        return ("drag(\(p), \(dx), \(dy), \(frames), dip \(dip))", drag(p, dx: dx, dy: dy, frames: frames, dipTo: dip))
    case 5:
        var p = randomPress(&rng, env)
        p.landing = r(6 ... 18)
        let dx = r(-0.2 ... 0.2), dy = r(-0.2 ... 0.2)
        return ("pointThenClick(\(p), \(dx), \(dy))", pointThenClick(p, dx: dx, dy: dy, frames: i(5 ... 25), nativeAt: env.nativeAt))
    case 6:
        var p = randomPress(&rng, env)
        p.x = r(0.45 ... 0.7)
        let thumb = Contact(id: 9, x: r(0.2 ... 0.8), y: r(0.82 ... 0.95), pressure: r(3 ... env.threshold * 0.45), major: r(11 ... 15))
        let point = Bool.random(using: &rng)
        let inner = point ? pointThenClick(p, dx: r(-0.15 ... 0.15), dy: r(-0.1 ... 0.1), frames: i(5 ... 20), nativeAt: env.nativeAt)
            : click(p, nativeAt: env.nativeAt)
        return ("thumb(\(thumb)) \(point ? "pointThenClick" : "click")(\(p))", withResting(inner, thumb))
    case 7, 8:
        // Scroll load stays under macOS's own click (see
        // RobustnessScenarioTests.mixedSessionReplays).
        let n = [2, 2, 3, 4].randomElement(using: &rng)!
        let heavy: Double? = Bool.random(using: &rng) ? r(20 ... min(85, env.nativeAt - 5)) : nil
        let dx = r(-0.3 ... 0.3), dy = r(-0.3 ... 0.3), frames = i(4 ... 30)
        return ("scroll(\(n), \(dx), \(dy), \(frames), heavy \(heavy ?? 0))", scroll(fingers: n, dx: dx, dy: dy, frames: frames, heavy: heavy))
    case 9:
        let peak = r(40 ... 140), offset = i(0 ... 2)
        return ("twoFingerClick(\(peak), offset \(offset))", twoFingerClick(peak: peak, offset: offset))
    case 10:
        let palm = Contact(id: 20, x: r(0.05 ... 0.3), y: r(0.75 ... 0.95), pressure: r(30 ... 120), major: r(24 ... 35))
        let p = randomPress(&rng, env)
        return ("palm(\(palm)) click(\(p))", withResting(click(p, nativeAt: env.nativeAt), palm, settle: i(2 ... 30)))
    default:
        let frames = i(3 ... 30)
        let upLost = env.lostTapUps && Int.random(in: 0 ..< 3, using: &rng) == 0
        return ("tap(\(frames) frames\(upLost ? ", up lost" : ""))",
                tap(x: r(0.3 ... 0.7), y: r(0.3 ... 0.7), frames: frames, tapToClick: env.tapToClick, upLost: upLost))
    }
}

/// A random session for `seed`: its environment and its gestures,
/// with pauses and (when there is a mouse) mouse use between them.
@MainActor
private func randomSession(seed: UInt64, gestures: Int, interval: Double? = nil) -> (Environment, [(String, [Step])]) {
    var rng = SeededRNG(seed: seed)
    let env = Environment(&rng, interval: interval)
    var out: [(String, [Step])] = []
    for _ in 0 ..< gestures {
        let pause = [0.0, 0.05, 0.12, 0.3, 0.6, 1.2].randomElement(using: &rng)!
        if pause > 0 { out.append(("pause(\(pause))", [.wait(pause)])) }
        if env.mouse, Int.random(in: 0 ..< 6, using: &rng) == 0 {
            // After a settle pause (see NativeEdgeTests for the
            // sub-150 ms window).
            let to = ClickPoint(x: Double.random(in: 100 ... 1_400, using: &rng), y: Double.random(in: 100 ... 800, using: &rng))
            out.append(("mouse click at \(Int(to.x)),\(Int(to.y))",
                        [.wait(0.3), .mouseMove(to), .nativeClick(hold: Double.random(in: 0.04 ... 0.2, using: &rng), mustPass: true)]))
        }
        out.append(randomGesture(&rng, env))
    }
    return (env, out)
}

// Seed 38 hits the lost-tap-up bug (see invariantsHold).
private let sessionSeeds: [UInt64] = Array(1 ... 23) + [38]
private let replaySeeds: [UInt64] = Array(101 ... 108)

/// `FUZZ_SEED=<n>` replaces the fixed seed list with that one seed
/// (the first case runs it, the rest skip).
private func effectiveSeed(_ seed: UInt64, first: UInt64) -> UInt64? {
    guard let one = ProcessInfo.processInfo.environment["FUZZ_SEED"].flatMap(UInt64.init) else { return seed }
    return seed == first ? one : nil
}

@MainActor
@Suite("Property: random sessions in random macOS environments")
struct PropertySessionTests {
    /// Every invariant (GestureKit), after every gesture: each down has
    /// exactly one up and carries one event number on its down, drags
    /// and up (unique per press, increasing); haptics only welded to a
    /// click; nothing held once every finger lifts; native presses
    /// swallowed together with their releases; mouse and tap clicks
    /// with nothing on the glass reach apps.
    @Test(arguments: sessionSeeds)
    func invariantsHold(seed: UInt64) {
        guard let seed = effectiveSeed(seed, first: sessionSeeds[0]) else { return }
        let (env, gestures) = randomSession(seed: seed, gestures: 25)
        let p = Performer(rig: TestRig(threshold: env.threshold, doubleClickInterval: env.interval))
        p.nativeThreshold = env.nativeAt
        var done: [String] = []
        for (name, steps) in gestures {
            done.append(name)
            let (_, nativeProblems) = play(steps, on: p)
            let downs = p.events.compactMap { if case let .down(_, _, _, n) = $0 { n } else { nil } }
            let problems = p.violations() + nativeProblems
                + (Set(downs).count == downs.count ? [] : ["event numbers reused across presses: \(downs)"])
            if !problems.isEmpty {
                let report = "seed \(seed) (\(env)) failed after:\n  \(done.joined(separator: "\n  "))\n\(p.report(problems, limit: 60))"
                // Shrunk to PropertyReproducerTests.lostTapClickUpLeaksALaterUp.
                if env.lostTapUps, problems.allSatisfy({ $0.contains("native down was swallowed but its up was passed through") }) {
                    withKnownIssue("BUG: after a tap click whose up was lost, a later swallowed native press has its up passed through") {
                        Issue.record(Comment(rawValue: report))
                    }
                } else {
                    Issue.record(Comment(rawValue: report))
                }
                return
            }
        }
    }
}

// MARK: - Record / replay

/// Replays through `ReplayDriver` and, alongside, a decision replay
/// (same loop) that keeps the event tap's swallow/pass answers.
@MainActor
private func replay(_ events: [RecordedEvent]) -> (outputs: [RecordedEvent], decisions: [Bool], held: Bool) {
    let result = ReplayDriver.replay(events: events)
    var clock = 0.0, cursor = ClickPoint.zero
    let engine = ClickEngine(now: { clock }, cursorLocation: { cursor }, doubleClickInterval: { 0.5 })
    var decisions: [Bool] = []
    for event in events {
        clock = event.time
        switch event {
        case let .sessionStarted(_, threshold): engine.threshold = threshold
        case let .frame(_, touches): engine.processFrame(touches)
        case .nativeDown: decisions.append(engine.handleNativeMouseDown())
        case .nativeUp: decisions.append(engine.handleNativeMouseUp())
        case let .nativeMove(_, x, y):
            cursor = ClickPoint(x: x, y: y)
            decisions.append(engine.handleNativeMouseMove(at: cursor))
        case let .thresholdChanged(_, value): engine.threshold = value
        default: break
        }
    }
    return (result.outputs, decisions, result.engine.buttonDown)
}

private func shiftTime(_ event: RecordedEvent, by d: Double) -> RecordedEvent {
    switch event {
    case let .sessionStarted(t, v): .sessionStarted(time: t + d, threshold: v)
    case let .frame(t, touches): .frame(time: t + d, touches: touches)
    case let .nativeDown(t): .nativeDown(time: t + d)
    case let .nativeUp(t): .nativeUp(time: t + d)
    case let .nativeMove(t, x, y): .nativeMove(time: t + d, x: x, y: y)
    case let .thresholdChanged(t, v): .thresholdChanged(time: t + d, value: v)
    case let .outputDown(t, x, y, s): .outputDown(time: t + d, x: x, y: y, clickState: s)
    case let .outputDragged(t, x, y, s): .outputDragged(time: t + d, x: x, y: y, clickState: s)
    case let .outputUp(t, x, y, s): .outputUp(time: t + d, x: x, y: y, clickState: s)
    case let .outputHaptic(t, down): .outputHaptic(time: t + d, down: down)
    }
}

private func mapTouches(_ events: [RecordedEvent], _ f: ([TouchSample]) -> [TouchSample]) -> [RecordedEvent] {
    events.map { if case let .frame(t, touches) = $0 { .frame(time: t, touches: f(touches)) } else { $0 } }
}

private func withThreshold(_ events: [RecordedEvent], _ threshold: Double) -> [RecordedEvent] {
    events.map { if case let .sessionStarted(t, _) = $0 { .sessionStarted(time: t, threshold: threshold) } else { $0 } }
}

/// Outputs with times relative to `origin`, rounded to 0.1 ms (so a
/// shifted clock compares equal despite float rounding).
private func normalized(_ events: [RecordedEvent], origin: Double) -> [String] {
    events.map { e in
        let t = String(format: "%.4f", e.time - origin)
        return switch e {
        case let .outputDown(_, x, y, s): "\(t) down(\(s))@\(x),\(y)"
        case let .outputDragged(_, x, y, s): "\(t) drag(\(s))@\(x),\(y)"
        case let .outputUp(_, x, y, s): "\(t) up(\(s))@\(x),\(y)"
        case let .outputHaptic(_, d): "\(t) haptic(\(d))"
        default: "\(t) \(e)"
        }
    }
}

private enum FixturePerturbation: String, CaseIterable, CustomTestStringConvertible {
    case aYearOfUptime, subFrameClockPhase, idsOffset, idsReversed, mirroredX, mirroredY, contactsReordered, roundTripThroughFile

    var testDescription: String { rawValue }
    var timeOffset: Double {
        switch self {
        case .aYearOfUptime: 365 * 86_400
        case .subFrameClockPhase: 0.0037
        default: 0
        }
    }

    func apply(_ events: [RecordedEvent]) throws -> [RecordedEvent] {
        switch self {
        case .aYearOfUptime, .subFrameClockPhase: return events.map { shiftTime($0, by: timeOffset) }
        case .idsOffset: return mapTouches(events) { $0.map { var s = $0; s.id += 1_000; return s } }
        case .idsReversed: return mapTouches(events) { $0.map { var s = $0; s.id = 50 - s.id; return s } }
        case .mirroredX: return mapTouches(events) { $0.map { var s = $0; s.x = 1 - s.x; return s } }
        case .mirroredY: return mapTouches(events) { $0.map { var s = $0; s.y = 1 - s.y; return s } }
        case .contactsReordered: return mapTouches(events) { $0.reversed() }
        case .roundTripThroughFile:
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("sltp-property-\(UUID().uuidString).jsonl")
            defer { try? FileManager.default.removeItem(at: url) }
            let recorder = try #require(FrameRecorder(url: url))
            for event in events { recorder.record(event) }
            recorder.close()
            return try FrameRecorder.readEvents(from: url)
        }
    }
}

@MainActor
@Suite("Property: record and replay")
struct PropertyReplayTests {
    static func fixture() throws -> [RecordedEvent] {
        let url = try #require(Bundle.module.url(forResource: "tap-to-click-session", withExtension: "jsonl", subdirectory: "Fixtures"))
        return try FrameRecorder.readEvents(from: url)
    }

    /// The device recording (thumb resting, taps, double taps,
    /// tap-and-drag, macOS's own tap clicks) replays the same — same
    /// clicks at the same moments, same swallow/pass answers — with
    /// the clock offset, touch IDs relabelled, the hand mirrored, the
    /// contacts listed in another order, or after a trip through the
    /// file; at every preset, not just the 50 g it was recorded at.
    @Test(arguments: FixturePerturbation.allCases)
    fileprivate func fixtureReplaysTheSame(perturbation: FixturePerturbation) throws {
        let events = try Self.fixture()
        let perturbed = try perturbation.apply(events)
        for threshold in presets {
            let base = replay(withThreshold(events, threshold))
            let other = replay(withThreshold(perturbed, threshold))
            #expect(normalized(other.outputs, origin: perturbation.timeOffset) == normalized(base.outputs, origin: 0),
                    "threshold \(threshold): outputs differ\n  base: \(normalized(base.outputs, origin: 0).prefix(8))\n  \(perturbation): \(normalized(other.outputs, origin: perturbation.timeOffset).prefix(8))")
            #expect(other.decisions == base.decisions, "threshold \(threshold): event-tap decisions differ")
            #expect(!other.held && !base.held, "threshold \(threshold): button left held")
        }
    }

    /// A random session in a random environment, written as the debug
    /// build records it: the file reads back identical, replaying it
    /// reproduces the live outputs exactly — and so does replaying it
    /// with the clock moved a day on, the touch IDs relabelled, or the
    /// touches mirrored (the cursor comes from the recorded moves).
    @Test(arguments: replaySeeds)
    func recordedSessionReplays(seed: UInt64) throws {
        guard let seed = effectiveSeed(seed, first: replaySeeds[0]) else { return }
        // Replay assumes a 0.5 s double-click interval (a known
        // REPLAY GAP, see RobustnessScenarioTests).
        let (env, gestures) = randomSession(seed: seed, gestures: 30, interval: 0.5)
        let hand = RecordingHand(rig: TestRig(threshold: env.threshold, doubleClickInterval: 0.5))
        hand.performer.nativeThreshold = env.nativeAt
        for (_, steps) in gestures { play(steps, on: hand) }
        #expect(hand.performer.violations().isEmpty, "\(env)\n\(hand.performer.report(limit: 40))")

        let readBack = try FixturePerturbation.roundTripThroughFile.apply(hand.log)
        #expect(readBack == hand.log)
        let live = normalized(hand.outputs, origin: 0)
        let replayed = normalized(replay(readBack).outputs, origin: 0)
        #expect(replayed == live, "replay differs from the live session (\(env))")
        let day = 86_400.0
        #expect(normalized(replay(readBack.map { shiftTime($0, by: day) }).outputs, origin: day) == live, "clock offset changed the replay")
        #expect(normalized(replay(mapTouches(readBack) { $0.map { var s = $0; s.id = 77 - s.id; return s } }).outputs, origin: 0) == live,
                "relabelled touch IDs changed the replay")
        #expect(normalized(replay(mapTouches(readBack) { $0.map { var s = $0; s.x = 1 - s.x; return s } }).outputs, origin: 0) == live,
                "mirrored touches changed the replay")
    }
}
