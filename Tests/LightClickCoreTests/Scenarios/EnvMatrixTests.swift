import Foundation
import Testing
@testable import LightClickCore

// The macOS environment matrix. Every other suite assumes ONE macOS
// setup; a user's Mac can be in any of these, and the engine meets
// them all:
//  * Tap to click ON (macOS posts its own left down/up for a tap,
//    0.2 s after the lift — or as the next finger lands, holding it
//    for a double tap / tap-and-drag) or OFF (no native events).
//  * System Settings › Click: light / medium / firm — the force at
//    which macOS's own left click fires — and when that click
//    reaches the event tap relative to the touch frames: early (a
//    jab winning the race), on the frame, or a few frames late. Or
//    never (no left-button event for the press).
//  * Native left events with no matching press: three-finger drag
//    (Accessibility), an external mouse clicking while fingers rest,
//    secondary click (two-finger tap, bottom-right corner).
// × every threshold preset the menu offers.
//
// Each case checks what APPS see — our posted presses merged with the
// native events the event tap let through — against what the user
// meant: one click per intended click, none when none was meant, no
// button left held, no double down, no vibration unasked, drags
// carry the button. Wrong behaviour is asserted the right way inside
// `withKnownIssue("BUG: …")`.

// MARK: - The environment

/// The threshold presets in the app's Sensitivity menu.
private let presets: [Double] = [30, 40, 50, 60, 80]

/// System Settings › Trackpad › Click — the force (app units) at
/// which macOS's own left click fires. "Light" measures ~90 here (see
/// `Performer.nativeThreshold`); medium and firm are scaled from it.
enum EnvMatrixClickForce: String, CaseIterable, CustomStringConvertible {
    case light, medium, firm
    var units: Double {
        switch self {
        case .light: 90
        case .medium: 120
        case .firm: 150
        }
    }

    var description: String { rawValue }
}

/// When macOS's force-click events reach the event tap, relative to
/// the touch frame that crossed (or left) the force.
enum EnvMatrixArrival: CustomStringConvertible {
    /// The down before the frame (a jab winning the race).
    case early
    /// Right after the frame.
    case onFrame
    /// `n` frames after it (the event tap lagging the touch stream).
    case late(Int)

    var description: String {
        switch self {
        case .early: "early"
        case .onFrame: "on-frame"
        case let .late(n): "late \(n)f"
        }
    }
}

struct EnvMatrixForceEnv: CustomStringConvertible {
    var force: EnvMatrixClickForce
    var arrival: EnvMatrixArrival
    var description: String { "\(force) click, \(arrival)" }
}

private let forceEnvs: [EnvMatrixForceEnv] = EnvMatrixClickForce.allCases.flatMap { force in
    [EnvMatrixArrival.early, .late(2)].map { EnvMatrixForceEnv(force: force, arrival: $0) }
}

// MARK: - A simulated Mac around the engine

/// Drives a `TestRig` like a hand on a Mac configured a given way:
/// touch frames at ~120 Hz, the cursor following the pointing finger,
/// macOS's force click at the configured force and arrival, and Tap
/// to click's own native clicks. Records every native event and the
/// event tap's verdict, so the stream apps see can be rebuilt.
@MainActor
private final class Mac {
    enum Source: String { case force, tap, threeFinger = "3-finger drag", mouse }

    struct NativeEvent {
        var t: Double
        var down: Bool
        var swallowed: Bool
        var source: Source
        /// Engine output events posted before this one reached apps.
        var after: Int
    }

    let p: Performer
    let tapToClick: Bool
    let force: EnvMatrixClickForce?
    let arrival: EnvMatrixArrival
    /// Secondary click: "Click in bottom right corner" — a physical
    /// click there is a right click (no left-button events).
    var cornerSecondary = false

    private(set) var natives: [NativeEvent] = []
    /// Cursor moves while a press that apps saw from macOS was held,
    /// and how many of those the event tap swallowed (eating macOS's
    /// own drag).
    private(set) var macDragMoves = 0
    private(set) var macDragMovesSwallowed = 0

    private var physical = false
    private var physicalIsLeft = true
    private var macLeftDown = false
    private var passedHeld = false
    private var queue: [(due: Int, down: Bool)] = []
    private var tick = 0
    private var last: [Int32: Contact] = [:]
    private struct Touch { var landedAt: Double; var x0: Double; var y0: Double; var travel = 0.0; var physical = false }
    private var touches: [Int32: Touch] = [:]
    private var pendingTapAt: Double?
    private var tapHeldBy: Int32?

    init(threshold: Double, tapToClick: Bool = false, force: EnvMatrixClickForce? = .light, arrival: EnvMatrixArrival = .onFrame) {
        p = Performer(rig: TestRig(threshold: threshold))
        self.tapToClick = tapToClick
        self.force = force
        self.arrival = arrival
    }

    var rig: TestRig { p.rig }
    var engine: ClickEngine { p.rig.engine }
    var threshold: Double { engine.threshold }
    var now: Double { rig.clock.time }
    var dt: Double { p.frameDT }

    // MARK: Frames

    func frame(_ contacts: [Contact], pointer: Int32? = nil) {
        timers()
        let t = now
        let ids = Set(contacts.map(\.id))
        let landed = contacts.filter { touches[$0.id] == nil && $0.major < 20 }
        for c in contacts where touches[c.id] == nil { touches[c.id] = Touch(landedAt: t, x0: c.x, y0: c.y) }
        for c in contacts {
            guard var touch = touches[c.id] else { continue }
            touch.travel = max(touch.travel, hypot(c.x - touch.x0, c.y - touch.y0))
            touches[c.id] = touch
        }

        // macOS's own (force) click: one finger past the force; held
        // until it eases to 60% of it.
        let fingers = contacts.filter { $0.major < 20 }
        let strongest = fingers.map(\.pressure).max() ?? 0
        let pressing = fingers.filter { $0.pressure >= 25 }.count
        var want = false
        if let force, !contacts.isEmpty {
            want = physical ? strongest >= force.units * 0.6 : strongest >= force.units && pressing <= 1
        }
        let change: Bool? = want != physical ? want : nil
        physical = want
        if physical { for id in ids { touches[id]?.physical = true } }
        if change == true {
            physicalIsLeft = !(cornerSecondary && fingers.contains { $0.x > 0.8 && $0.y > 0.8 && $0.pressure >= 25 })
        }
        let deliver = change != nil && physicalIsLeft
        if deliver, change == true, case .early = arrival { post(down: true, .force) }

        p.note("frame " + (contacts.isEmpty ? "[lifted]" : contacts.map(\.description).joined(separator: " ")))
        rig.frame(contacts.map(\.sample))

        // Tap to click: macOS waited to see a double tap; the next
        // finger lands, so it posts the pending tap's down now and
        // holds it (double tap / tap-and-drag).
        if tapToClick, pendingTapAt != nil, tapHeldBy == nil, let first = landed.first {
            pendingTapAt = nil
            tapHeldBy = first.id
            post(down: true, .tap)
        }

        if let pointer, let c = contacts.first(where: { $0.id == pointer }), let b = last[pointer] {
            let dx = (c.x - b.x) * p.padToScreen, dy = (c.y - b.y) * p.padToScreen
            if dx != 0 || dy != 0 { move(to: ClickPoint(x: p.cursor.x + dx, y: p.cursor.y + dy)) }
        }

        if deliver, let change {
            switch arrival {
            case .early: if !change { post(down: false, .force) }
            case .onFrame: post(down: change, .force)
            case let .late(n): queue.append((tick + n, change))
            }
        }
        deliverDue()

        // Lifts: a tap ends, or macOS's held tap press ends.
        let snapshot = touches
        for (id, touch) in snapshot where !ids.contains(id) {
            touches[id] = nil
            let isTap = t - touch.landedAt <= 0.3 && touch.travel <= 0.02 && !touch.physical
                && !snapshot.contains { $0.key != id && abs($0.value.landedAt - touch.landedAt) <= 0.1 }
            if tapHeldBy == id {
                tapHeldBy = nil
                post(down: false, .tap)
                // A second tap: macOS posts the double tap's second click.
                if isTap { post(down: true, .tap); post(down: false, .tap) }
            } else if tapToClick, isTap {
                pendingTapAt = t
            }
        }
        last = Dictionary(uniqueKeysWithValues: contacts.map { ($0.id, $0) })
        rig.advance(dt)
        tick += 1
    }

    func lift() { frame([]) }

    /// `contacts` held still for about `seconds`.
    func hold(_ contacts: [Contact], _ seconds: Double) {
        for _ in 0 ..< max(1, Int((seconds / dt).rounded())) { frame(contacts) }
    }

    /// Nothing on the glass for `seconds`: no frames, but macOS's
    /// timers and lagging events still run.
    func wait(_ seconds: Double) {
        for _ in 0 ..< max(1, Int((seconds / dt).rounded())) {
            timers()
            deliverDue()
            rig.advance(dt)
            tick += 1
        }
    }

    private func timers() {
        if let at = pendingTapAt, now - at >= 0.2 - 1e-9 {
            pendingTapAt = nil
            post(down: true, .tap)
            post(down: false, .tap)
        }
    }

    private func deliverDue() {
        while let first = queue.first, first.due <= tick {
            queue.removeFirst()
            post(down: first.down, .force)
        }
    }

    func post(down: Bool, _ source: Source) {
        let swallowed = down ? rig.nativeDown() : rig.nativeUp()
        natives.append(NativeEvent(t: now, down: down, swallowed: swallowed, source: source, after: p.events.count))
        p.note("native \(source.rawValue) \(down ? "down" : "up") → \(swallowed ? "swallowed" : "passed")")
        macLeftDown = down
        if !swallowed { passedHeld = down }
    }

    func move(to point: ClickPoint) {
        let swallowed = rig.move(to: point, dragging: macLeftDown)
        if passedHeld {
            macDragMoves += 1
            if swallowed { macDragMovesSwallowed += 1 }
        }
    }

    // MARK: Gestures

    /// A light tap (tap pressures as recorded), then the finger lifts.
    func tap(id: Int32 = 1, x: Double = 0.5, others: [Contact] = [], frames: Int = 8) {
        for i in 0 ..< frames {
            frame(others + [Contact(id: id, x: x, y: 0.5, pressure: [4, 9, 12, 10, 8][min(i, 4)])], pointer: id)
        }
        frame(others)
    }

    /// One finger follows `press.curve` beside `others`, then lifts
    /// (the others stay).
    func press(_ press: Press, others: [Contact] = []) {
        for pressure in press.curve {
            frame(others + [Contact(id: press.finger, x: press.x, y: press.y, pressure: pressure, major: press.major)],
                  pointer: press.finger)
        }
        frame(others)
    }

    /// Finger `id` slides by `dx` (pad units) over `frames` at
    /// `pressure`, cursor following; stays on the glass.
    func slide(id: Int32 = 1, from x: Double, y: Double = 0.5, dx: Double, frames: Int, pressure: Double, others: [Contact] = []) {
        for i in 0 ... frames {
            frame(others + [Contact(id: id, x: x + dx * Double(i) / Double(frames), y: y, pressure: pressure)], pointer: id)
        }
    }

    /// An external mouse clicks while `contacts` stay on the trackpad.
    func mouseClick(during contacts: [Contact], holdFrames: Int) {
        post(down: true, .mouse)
        for _ in 0 ..< holdFrames {
            if contacts.isEmpty { wait(dt) } else { frame(contacts) }
        }
        post(down: false, .mouse)
    }

    // MARK: What apps saw

    var haptics: Int { p.events.filter { if case .haptic = $0 { true } else { false } }.count }
    var passedNatives: Int { natives.filter { !$0.swallowed }.count }
    var swallowedNatives: Int { natives.filter(\.swallowed).count }

    /// Problems in the left-button stream apps receive (our presses
    /// merged with the native events let through) after everything
    /// settled, plus the engine's own invariants; and how many
    /// presses apps got.
    func apps() -> (problems: [String], presses: Int) {
        var problems: [String] = []
        var presses = 0
        var held: String?
        func take(_ what: String, down: Bool) {
            if down {
                if let held { problems.append("double down: \(what) while \(held) is held") }
                held = what
                presses += 1
            } else {
                if held == nil { problems.append("orphan up: \(what)") }
                held = nil
            }
        }
        let passed = natives.filter { !$0.swallowed }
        var j = 0
        func flush(upTo index: Int) {
            while j < passed.count, passed[j].after <= index {
                take("macOS \(passed[j].source.rawValue) " + String(format: "@%.3f", passed[j].t), down: passed[j].down)
                j += 1
            }
        }
        for (i, event) in p.events.enumerated() {
            flush(upTo: i)
            switch event {
            case let .down(t, _, _, n): take("our #\(n) " + String(format: "@%.3f", t), down: true)
            case let .up(t, _, _, n): take("our #\(n) up " + String(format: "@%.3f", t), down: false)
            default: break
            }
        }
        flush(upTo: .max)
        if let held { problems.append("button still held after everything ended: \(held)") }
        problems += Invariants.check(p.events, doubleClickInterval: rig.doubleClickInterval, settled: true)
        if engine.buttonDown { problems.append("engine still reports buttonDown") }
        if engine.isLocked { problems.append("engine still locked") }
        return (problems, presses)
    }

    func report() -> String {
        p.report(natives.map {
            String(format: "native %.3f ", $0.t) + "\($0.source.rawValue) \($0.down ? "down" : "up") \($0.swallowed ? "swallowed" : "passed")"
        })
    }
}

/// A light click the way a user makes one: past the threshold by a
/// margin, held briefly — and kept below macOS's light force so it
/// stays a "light" press at every preset.
private func lightPress(_ threshold: Double) -> Press {
    Press(peak: min(threshold + 20, 85))
}

private let thumb = Contact(id: 9, x: 0.42, y: 0.88, pressure: 20, major: 13)

// MARK: - Tap to click on / off

@MainActor
@Suite("EnvMatrix: Tap to click on/off × presets")
struct EnvMatrixTapToClickTests {
    /// One light tap. ON: macOS's tap click reaches apps, nothing of
    /// ours. OFF: no click at all — never a click of ours either.
    @Test(arguments: presets, [true, false])
    func singleTap(threshold: Double, tapToClick: Bool) {
        let mac = Mac(threshold: threshold, tapToClick: tapToClick)
        mac.tap()
        mac.wait(0.6)
        let apps = mac.apps()
        #expect(apps.problems.isEmpty, "\(mac.report())")
        #expect(apps.presses == (tapToClick ? 1 : 0), "\(mac.report())")
        #expect(mac.p.events.isEmpty, "\(mac.report())")
    }

    /// Double tap to select a word, the thumb resting throughout
    /// (frames keep flowing between the taps): two macOS clicks (ON)
    /// or nothing (OFF); silent, nothing of ours.
    @Test(arguments: presets, [true, false])
    func doubleTapBesideRestingThumb(threshold: Double, tapToClick: Bool) {
        let mac = Mac(threshold: threshold, tapToClick: tapToClick)
        mac.hold([thumb], 0.5)
        mac.tap(others: [thumb], frames: 7)
        mac.hold([thumb], 0.1)
        mac.tap(others: [thumb], frames: 4)
        mac.hold([thumb], 0.4)
        mac.lift()
        mac.wait(0.6)
        let apps = mac.apps()
        #expect(apps.problems.isEmpty, "\(mac.report())")
        #expect(apps.presses == (tapToClick ? 2 : 0), "\(mac.report())")
        #expect(mac.haptics == 0, "\(mac.report())")
    }

    /// Tap, then rest and slide (tap-and-drag) at a pointing pressure
    /// under every preset. ON: one macOS drag, its dragged events all
    /// reach apps. OFF: just pointing, no click.
    @Test(arguments: presets, [true, false])
    func tapAndDrag(threshold: Double, tapToClick: Bool) {
        let mac = Mac(threshold: threshold, tapToClick: tapToClick)
        mac.tap()
        mac.wait(0.1)
        mac.slide(from: 0.5, dx: 0.15, frames: 40, pressure: 22)
        mac.lift()
        mac.wait(0.6)
        let apps = mac.apps()
        #expect(apps.problems.isEmpty, "\(mac.report())")
        #expect(apps.presses == (tapToClick ? 1 : 0), "\(mac.report())")
        #expect(mac.p.events.isEmpty, "\(mac.report())")
        #expect(mac.macDragMovesSwallowed == 0, "macOS's own drag must carry its button\n\(mac.report())")
        if tapToClick { #expect(mac.macDragMoves > 30, "\(mac.report())") }
    }

    /// A quick light click (our click, alone on the glass) with
    /// nothing touching afterwards. A light press is a tap to macOS
    /// (no physical click), so with Tap to click ON it posts its own
    /// click 0.2 s after the lift. One press is one click either way.
    @Test(arguments: presets, [true, false])
    func lightClickAlone(threshold: Double, tapToClick: Bool) {
        let mac = Mac(threshold: threshold, tapToClick: tapToClick)
        mac.press(lightPress(threshold))
        mac.lift()
        mac.wait(0.6)
        let apps = mac.apps()
        #expect(mac.haptics == 2, "\(mac.report())")
        withKnownIssue("BUG: with Tap to click ON, macOS's tap click for our own light click passes when nothing is on the glass (one press → two clicks)") {
            #expect(apps.problems.isEmpty, "\(mac.report())")
            #expect(apps.presses == 1, "\(mac.report())")
        } when: { tapToClick }
    }

    /// Double-click to select a word with two quick light presses.
    /// To macOS both are taps (no physical click): with Tap to click ON
    /// it posts a click as the second press lands (a duplicate of ours,
    /// swallowed) and its double tap's second click after the lift.
    /// Apps must see exactly our two clicks, chained 1-2.
    @Test(arguments: presets, [true, false])
    func lightDoubleClick(threshold: Double, tapToClick: Bool) {
        let mac = Mac(threshold: threshold, tapToClick: tapToClick)
        let quick = Press(peak: min(threshold + 20, 85), rampFrames: 2, holdFrames: 2, releaseFrames: 2)
        mac.press(quick)
        mac.wait(0.12)
        mac.press(quick)
        mac.lift()
        mac.wait(0.6)
        let apps = mac.apps()
        #expect(mac.p.clicks.map(\.clickState) == [1, 2], "\(mac.report())")
        withKnownIssue("BUG: with Tap to click ON, a light double-click gets macOS's double-tap click on top — apps see a triple click (selects the line)") {
            #expect(apps.problems.isEmpty, "\(mac.report())")
            #expect(apps.presses == 2, "\(mac.report())")
        } when: { tapToClick }
    }

    /// Tap, then 0.1 s later the same finger lands and makes a light
    /// press. ON: macOS answers both as a double tap — two clicks, its
    /// own; ours must not add a third. OFF: the tap is nothing, the
    /// press is our one click (with its haptics).
    @Test(arguments: presets, [true, false])
    func tapThenLightPress(threshold: Double, tapToClick: Bool) {
        let mac = Mac(threshold: threshold, tapToClick: tapToClick)
        mac.tap()
        mac.wait(0.1)
        mac.press(lightPress(threshold))
        mac.lift()
        mac.wait(0.6)
        let apps = mac.apps()
        #expect(apps.problems.isEmpty, "\(mac.report())")
        #expect(apps.presses == (tapToClick ? 2 : 1), "\(mac.report())")
        if !tapToClick { #expect(mac.haptics == 2, "\(mac.report())") }
    }

    /// Tap-and-drag that pauses (finger still for 0.7 s, macOS still
    /// holding its button), then presses past the threshold before
    /// lifting. ON: apps must see macOS's one held press, never a down
    /// of ours on top. OFF: the press is our one click.
    @Test(arguments: presets, [true, false])
    func tapDragPausesThenPresses(threshold: Double, tapToClick: Bool) {
        let mac = Mac(threshold: threshold, tapToClick: tapToClick)
        mac.tap()
        mac.wait(0.1)
        mac.slide(from: 0.5, dx: 0.05, frames: 12, pressure: 15)
        let still = Contact(id: 1, x: 0.55, y: 0.5, pressure: 15)
        mac.hold([still], 0.7)
        let peak = min(threshold + 20, 85)
        for pressure in [15, (15 + peak) / 2, peak, peak, peak, peak, (15 + peak) / 2, 15] {
            mac.frame([Contact(id: 1, x: 0.55, y: 0.5, pressure: pressure)], pointer: 1)
        }
        mac.hold([still], 0.1)
        mac.lift()
        mac.wait(0.6)
        let apps = mac.apps()
        withKnownIssue("BUG: a tap-and-drag paused > 0.5 s: the press that follows posts our down on top of macOS's held tap press (double down, orphan up)") {
            #expect(apps.problems.isEmpty, "\(mac.report())")
            #expect(apps.presses == 1, "\(mac.report())")
        } when: { tapToClick }
    }
}

// MARK: - macOS's force click: setting × arrival

@MainActor
@Suite("EnvMatrix: macOS force click setting × arrival × presets")
struct EnvMatrixForceClickTests {
    /// A firm click — firm enough to trip macOS's own click at the
    /// user's Click setting — whatever order the two clicks reach the
    /// tap in: one click, with its two haptics, every native event
    /// swallowed.
    @Test(arguments: presets, forceEnvs)
    func firmClick(threshold: Double, env: EnvMatrixForceEnv) {
        let mac = Mac(threshold: threshold, force: env.force, arrival: env.arrival)
        mac.press(Press(peak: env.force.units * 1.25, rampFrames: 4, holdFrames: 6, releaseFrames: 4))
        mac.lift()
        mac.wait(0.6)
        let apps = mac.apps()
        #expect(apps.problems.isEmpty, "\(mac.report())")
        #expect(apps.presses == 1, "\(mac.report())")
        #expect(mac.haptics == 2, "\(mac.report())")
        #expect(mac.passedNatives == 0, "\(mac.report())")
    }

    /// A quick firm tap (one frame up, one held, one down) whose
    /// native press reaches the tap two frames late — after our click
    /// already released. Still one click.
    @Test(arguments: presets, [EnvMatrixClickForce.light, .firm])
    func quickFirmTapNativeLate(threshold: Double, force: EnvMatrixClickForce) {
        let mac = Mac(threshold: threshold, force: force, arrival: .late(2))
        mac.press(Press(peak: force.units * 1.1, rampFrames: 1, holdFrames: 1, releaseFrames: 1))
        mac.lift()
        mac.wait(0.6)
        let apps = mac.apps()
        #expect(apps.problems.isEmpty, "\(mac.report())")
        withKnownIssue("BUG: a late native down after our click released is answered with a second click (one press → double-click, 4 haptics)") {
            #expect(apps.presses == 1, "\(mac.report())")
            #expect(mac.haptics == 2, "\(mac.report())")
        }
    }

    /// A firm press that drags (fingertip roll dip mid-slide, below
    /// macOS's release force): one drag of ours, macOS's click — and
    /// its re-click as pressure recovers — swallowed in pairs.
    @Test(arguments: presets, EnvMatrixClickForce.allCases)
    func firmDrag(threshold: Double, force: EnvMatrixClickForce) {
        let mac = Mac(threshold: threshold, force: force)
        let peak = force.units * 1.25
        let ramp = [8, peak / 3, peak * 2 / 3, peak, peak, peak]
        for pressure in ramp { mac.frame([Contact(id: 1, x: 0.4, y: 0.5, pressure: pressure)], pointer: 1) }
        for i in 0 ... 25 {
            let t = Double(i) / 25
            let pressure = peak - (peak - threshold * 0.8) * sin(t * .pi)
            mac.frame([Contact(id: 1, x: 0.4 + 0.15 * t, y: 0.5, pressure: pressure)], pointer: 1)
        }
        for pressure in [peak, peak / 2, 8] { mac.frame([Contact(id: 1, x: 0.55, y: 0.5, pressure: pressure)], pointer: 1) }
        mac.lift()
        mac.wait(0.6)
        let apps = mac.apps()
        #expect(apps.problems.isEmpty, "\(mac.report())")
        #expect(mac.p.clicks.count == 1 && mac.p.clicks[0].isDrag, "\(mac.report())")
        #expect(mac.passedNatives == 0, "\(mac.report())")
    }

    /// A fast firm double-click at Click: firm, each press a jab whose
    /// native click wins the race: two clicks, chained 1-2, two
    /// haptics each. (Click: light is NativeRaceScenarioTests.)
    @Test(arguments: presets)
    func firmDoubleClickNativeEarly(threshold: Double) {
        let force = EnvMatrixClickForce.firm
        let mac = Mac(threshold: threshold, force: force, arrival: .early)
        let jab = Press(peak: force.units * 1.2, rampFrames: 1, holdFrames: 3, releaseFrames: 2)
        mac.press(jab)
        mac.lift()
        mac.wait(0.12)
        mac.press(jab)
        mac.lift()
        mac.wait(0.6)
        let apps = mac.apps()
        #expect(apps.problems.isEmpty, "\(mac.report())")
        #expect(mac.p.clicks.map(\.clickState) == [1, 2], "\(mac.report())")
        #expect(apps.presses == 2, "\(mac.report())")
        #expect(mac.haptics == 4, "\(mac.report())")
    }

    /// macOS posts no left click at all (the press stays under the
    /// user's Click force, or the event never comes): a jab-fast hard
    /// press alone is one click from the pressure path. Beside a
    /// resting thumb the same quick press only gets one if the native
    /// click rescues it (the 3-frame dwell drops it — the known
    /// limitation, which this environment makes unrescuable).
    @Test(arguments: presets, [false, true])
    func nativeClickNeverArrives(threshold: Double, besideThumb: Bool) {
        let mac = Mac(threshold: threshold, force: nil)
        let quick = Press(peak: 120, rampFrames: 2, holdFrames: 0, releaseFrames: 1)
        mac.hold(besideThumb ? [thumb] : [], 0.3)
        mac.press(quick, others: besideThumb ? [thumb] : [])
        mac.lift()
        mac.wait(0.6)
        let apps = mac.apps()
        #expect(apps.problems.isEmpty, "\(mac.report())")
        if !besideThumb { #expect(mac.haptics == 2, "\(mac.report())") }
        withKnownIssue("Known limitation: a quick hard press beside a resting finger is dropped when macOS's own click does not rescue it") {
            #expect(apps.presses == 1, "\(mac.report())")
        } when: { besideThumb }
    }

    /// A firm click beside a resting thumb, hard enough to trip
    /// macOS's own click at the user's Click setting. Physical-strength
    /// clicks pulse even beside a resting finger (README_FORK, "On-device
    /// feedback round") — whichever of our dwell and macOS's click
    /// comes first.
    @Test(arguments: presets, EnvMatrixClickForce.allCases)
    func firmClickBesideRestingThumb(threshold: Double, force: EnvMatrixClickForce) {
        let mac = Mac(threshold: threshold, force: force)
        let press = Press(peak: force.units * 1.25, rampFrames: 4, holdFrames: 6, releaseFrames: 4)
        mac.hold([thumb], 0.3)
        mac.press(press, others: [thumb])
        mac.hold([thumb], 0.1)
        mac.lift()
        mac.wait(0.6)
        let apps = mac.apps()
        #expect(apps.problems.isEmpty, "\(mac.report())")
        #expect(apps.presses == 1, "\(mac.report())")
        #expect(mac.passedNatives == 0, "\(mac.report())")
        // Our dwell (3 frames at the threshold) completes on or before
        // the frame that crosses macOS's force: our silent click wins.
        let curve = press.curve
        let dwellDone = curve.indices.filter { curve[$0] >= threshold }.dropFirst(2).first ?? .max
        let forceAt = curve.firstIndex { $0 >= force.units } ?? .max
        withKnownIssue("BUG: a force click beside a resting thumb is silent when our 3-frame dwell beats macOS's click (haptic depends on preset × Click setting)") {
            #expect(mac.haptics == 2, "\(mac.report())")
        } when: { dwellDone <= forceAt }
    }
}

// MARK: - Native events with no matching press

@MainActor
@Suite("EnvMatrix: native events without a matching press × presets")
struct EnvMatrixUnmatchedNativeTests {
    /// Three-finger drag (Accessibility ON): three fingers glide at
    /// hover pressure; macOS posts left down — as the fingers settle,
    /// or once they move — dragged events and the up. Apps must see
    /// one complete drag, and the trackpad must not vibrate.
    @Test(arguments: presets, [false, true])
    func threeFingerDrag(threshold: Double, downOnceMoving: Bool) {
        let mac = Mac(threshold: threshold, force: nil)
        func hand(_ dx: Double) -> [Contact] {
            (0 ..< 3).map { Contact(id: Int32($0 + 1), x: 0.4 + 0.08 * Double($0) + dx, y: 0.5, pressure: 14) }
        }
        mac.frame(Array(hand(0).prefix(1)))
        mac.frame(Array(hand(0).prefix(2)))
        mac.frame(hand(0))
        mac.frame(hand(0))
        if !downOnceMoving { mac.post(down: true, .threeFinger) }
        var drags = 0, dragsSwallowed = 0
        for i in 1 ... 20 {
            mac.frame(hand(0.01 * Double(i)))
            if downOnceMoving, i == 3 { mac.post(down: true, .threeFinger) }
            if !downOnceMoving || i >= 3 {
                drags += 1
                if mac.rig.move(to: ClickPoint(x: 500 + 10 * Double(i), y: 500), dragging: true) { dragsSwallowed += 1 }
            }
        }
        mac.lift()
        mac.post(down: false, .threeFinger)
        mac.wait(0.6)
        let apps = mac.apps()
        withKnownIssue("BUG: three-finger drag: macOS's down is swallowed (and may vibrate) but its drags/up pass — apps see a broken drag") {
            #expect(apps.problems.isEmpty, "\(mac.report())")
            #expect(apps.presses == 1, "\(mac.report())")
            #expect(dragsSwallowed == 0 || dragsSwallowed == drags, "drags split: \(dragsSwallowed)/\(drags) swallowed\n\(mac.report())")
            #expect(mac.haptics == 0, "\(mac.report())")
        }
    }

    /// A USB/Bluetooth mouse clicks while fingers rest on the
    /// trackpad: apps see the mouse's one complete click, and the
    /// trackpad does not vibrate.
    @Test(arguments: presets, ["thumb", "two fingers"])
    func mouseClickWhileFingersRest(threshold: Double, posture: String) {
        let mac = Mac(threshold: threshold, force: nil)
        let resting: [Contact] = switch posture {
        case "thumb": [thumb]
        default: [thumb, Contact(id: 2, x: 0.6, y: 0.5, pressure: 14)]
        }
        mac.hold(resting, 0.3)
        mac.mouseClick(during: resting, holdFrames: 10)
        mac.hold(resting, 0.3)
        mac.lift()
        mac.wait(0.6)
        let apps = mac.apps()
        #expect(apps.presses == 1, "\(mac.report())")
        withKnownIssue("BUG: a mouse click while a finger rests on the trackpad is converted into our click — cut short, and it vibrates the trackpad") {
            #expect(apps.problems.isEmpty, "\(mac.report())")
            #expect(mac.swallowedNatives == 0, "the mouse's events must pass\n\(mac.report())")
            #expect(mac.haptics == 0, "\(mac.report())")
        }
    }

    /// Two-finger tap (secondary click: macOS posts right-button
    /// events the tap never sees), then a one-finger tap 0.15 s later.
    /// ON: exactly macOS's one left tap click. OFF: nothing.
    @Test(arguments: presets, [true, false])
    func twoFingerTapThenTap(threshold: Double, tapToClick: Bool) {
        let mac = Mac(threshold: threshold, tapToClick: tapToClick)
        for p in [4.0, 10, 14, 12, 8] {
            mac.frame([Contact(id: 1, x: 0.45, y: 0.5, pressure: p), Contact(id: 2, x: 0.55, y: 0.5, pressure: p)])
        }
        mac.lift()
        mac.wait(0.15)
        mac.tap(id: 3)
        mac.wait(0.6)
        let apps = mac.apps()
        #expect(apps.problems.isEmpty, "\(mac.report())")
        #expect(apps.presses == (tapToClick ? 1 : 0), "\(mac.report())")
        #expect(mac.p.events.isEmpty, "\(mac.report())")
    }

    /// Secondary click set to the bottom-right corner: a firm press
    /// there is macOS's right click (no left events). Whatever the
    /// engine does with it, apps must never see a broken stream or
    /// more than one left click, and nothing may stay held.
    @Test(arguments: presets)
    func cornerSecondaryClick(threshold: Double) {
        let mac = Mac(threshold: threshold)
        mac.cornerSecondary = true
        mac.press(Press(x: 0.92, y: 0.92, peak: 120, rampFrames: 4, holdFrames: 6, releaseFrames: 4))
        mac.lift()
        mac.wait(0.6)
        let apps = mac.apps()
        #expect(apps.problems.isEmpty, "\(mac.report())")
        #expect(apps.presses <= 1, "\(mac.report())")
        #expect(mac.natives.isEmpty, "\(mac.report())")
    }
}
