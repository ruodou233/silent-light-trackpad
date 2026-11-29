import Foundation
import Testing
@testable import LightClickCore

// Long, realistic task sequences — editing a document, moving files
// and windows, browsing, games, reading with a thumb on the glass —
// performed by different kinds of hands at the app's threshold
// presets. Single gestures are covered elsewhere; these look for bugs
// that only show up when gestures follow each other the way they do
// in ordinary work. Every test checks the kit's invariants AND the
// exact clicks / drags an app would see: click counts, drag vs click,
// the button held for the whole drag and released at its end, the
// dragged events moving the dragged thing by what the finger moved,
// and no stray click or vibration.

fileprivate let presets: [Double] = [30, 40, 50, 60, 80]

// MARK: - Hands

/// The kinds of hands the app has to serve.
fileprivate enum Hand: String {
    /// An ordinary press, comfortably past the threshold.
    case typical
    /// Presses only just past the threshold, a little unsteadily.
    case light
    /// Presses hard and fast: macOS's own click (~90) fires on every
    /// press, often before the frame that shows it (a jab).
    case heavy
    /// Slow ramp, long hold, slow release; has set a slower
    /// double-click speed to match.
    case slow
    /// Clicks as fast as they can, right at the edge of their
    /// double-click interval.
    case fastDouble
    /// The fingertip creeps while it presses (~3 px per click).
    case creeper
    /// Reads with the thumb resting on the glass; clicks with the
    /// index finger.
    case thumbRester
    /// Points with one hand's finger (left resting on the glass) and
    /// clicks / holds with the other hand's.
    case twoHanded
}

fileprivate struct Persona {
    let hand: Hand
    let threshold: Double

    init(_ hand: Hand, _ threshold: Double = 50) {
        self.hand = hand
        self.threshold = threshold
    }

    /// How this hand presses for a click (landing = touching
    /// pressure, ~12).
    var press: Press {
        let t = threshold
        switch hand {
        case .typical, .creeper, .thumbRester, .twoHanded:
            return Press(landing: 12, peak: min(t * 1.4, 85), rampFrames: 3, holdFrames: 5, releaseFrames: 3)
        case .light:
            return Press(landing: 12, peak: t * 1.08, rampFrames: 4, holdFrames: 6, releaseFrames: 3, jitter: t * 0.015)
        case .heavy:
            return Press(landing: 12, peak: 140, rampFrames: 2, holdFrames: 4, releaseFrames: 3, nativeFirst: true)
        case .slow:
            return Press(landing: 12, peak: min(t * 1.5, 85), rampFrames: 15, holdFrames: 30, releaseFrames: 15)
        case .fastDouble:
            return Press(landing: 12, peak: min(t * 1.36, 85), rampFrames: 2, holdFrames: 2, releaseFrames: 2)
        }
    }

    /// Lift-to-landing gap between the presses of a multi-click.
    var gap: Double {
        switch hand {
        case .fastDouble: 0.04
        case .slow: 0.15
        case .heavy: 0.08
        default: 0.10
        }
    }

    /// The double-click interval this person has set. The fast
    /// double-clicker's presses go down 4 ms inside it: 8 frames
    /// (7 of press, 1 of lift) plus the gap.
    var interval: Double {
        switch hand {
        case .slow: 1.0
        case .fastDouble: 8 * 0.008 + gap + 0.004
        default: 0.5
        }
    }

    /// Fingertip travel per frame while clicking, pad units.
    var creep: Double { hand == .creeper ? 0.00025 : 0 }
    /// Movements take this many times the frames.
    var slowness: Double { hand == .slow ? 2.5 : 1 }
    /// The load the heaviest scroll finger carries.
    var scrollLoad: Double { hand == .heavy ? min(threshold * 1.6, 85) : threshold * 0.6 }
    /// Pressure a sliding fingertip rolls down to on a long slide,
    /// and relaxes to while a drag pauses.
    var dip: Double { threshold * 0.4 }
    /// Clicks are made beside another finger on the glass, so they
    /// are silent (no haptic), like a macOS tap.
    var silent: Bool { hand == .thumbRester || hand == .twoHanded }
}

/// Persona × preset cases. Pressure-relative hands (light, heavy,
/// thumb resting — whose silence and dwell depend on the threshold)
/// at every preset; the others at the two extremes.
fileprivate let personaGrid: [(String, Double)] =
    ([Hand.light, .heavy, .thumbRester].flatMap { h in presets.map { (h.rawValue, $0) } })
        + ([Hand.slow, .fastDouble, .creeper, .twoHanded].flatMap { h in [30.0, 80].map { (h.rawValue, $0) } })

// MARK: - A desk: one person at one Mac

/// One leg of a drag: pad-unit travel (1 unit = 1000 px) over
/// `frames`, then an optional pause with the finger still.
fileprivate struct Leg {
    var dx: Double
    var dy: Double
    var frames: Int
    var pauseAfter: Double = 0
}

/// What a drag should have delivered.
fileprivate struct Drop {
    /// Where the cursor was when the person let go.
    var point: ClickPoint
    /// The last moment the person was still holding.
    var heldUntil: Double
    /// Total intended travel, px.
    var dx: Double
    var dy: Double
}

/// Drives a `Performer` the way a persona works: pointing, clicking,
/// multi-clicking, dragging, scrolling, swiping and two-finger
/// clicking, with their resting thumb or other hand on the glass.
@MainActor
fileprivate final class Desk {
    let p: Performer
    let persona: Persona
    /// Contacts present in every frame: a resting thumb, or the other
    /// hand's pointing finger.
    var resting: [Contact] = []
    /// The clicking finger, while it is on the glass.
    private(set) var finger: Contact?
    private var nextID: Int32 = 1
    static let thumbID: Int32 = 90
    static let otherHandID: Int32 = 91

    init(_ persona: Persona, interval: Double? = nil) {
        self.persona = persona
        p = Performer(rig: TestRig(threshold: persona.threshold, doubleClickInterval: interval ?? persona.interval))
        switch persona.hand {
        case .thumbRester: resting = [Self.thumb(id: Self.thumbID)]
        case .twoHanded: resting = [Contact(id: Self.otherHandID, x: 0.6, y: 0.45, pressure: 14)]
        default: break
        }
        if !resting.isEmpty { still(frames: p.restFrames) }
    }

    static func thumb(id: Int32) -> Contact { Contact(id: id, x: 0.42, y: 0.88, pressure: 13, major: 13) }

    var now: Double { p.rig.clock.time }
    var cursor: ClickPoint { p.cursor }
    var clicks: [ClickRecord] { p.clicks }
    var haptics: Int { p.events.filter { if case .haptic = $0 { true } else { false } }.count }
    private var press: Press { persona.press }
    private var otherHand: Int? { resting.firstIndex { $0.id == Self.otherHandID } }

    func newID() -> Int32 {
        defer { nextID += 1 }
        return nextID
    }

    /// One frame: the resting contacts plus `extra`.
    func frame(_ extra: [Contact] = [], pointer: Int32? = nil, native: NativeButton = .auto, nativeFirst: Bool = false) {
        p.frame(resting + extra, pointer: pointer, native: native, nativeFirst: nativeFirst)
    }

    /// Nothing changes for `frames` frames.
    func still(frames: Int) {
        for _ in 0 ..< max(0, frames) { frame(finger.map { [$0] } ?? [], pointer: finger?.id) }
    }

    /// Time passes; frames keep arriving while anything touches.
    func wait(_ seconds: Double) {
        if resting.isEmpty, finger == nil { p.wait(seconds) } else { still(frames: Int((seconds / p.frameDT).rounded())) }
    }

    private func frames(_ n: Int) -> Int { max(1, Int((Double(n) * persona.slowness).rounded())) }

    /// Move the cursor by (dx, dy) pad units and settle on the
    /// target. One hand: the clicking finger lands and slides. Two
    /// hands: the other hand's finger slides.
    func point(_ dx: Double, _ dy: Double, frames n: Int = 16, settle: Int = 8) {
        let n = frames(n)
        if let k = otherHand, finger == nil {
            let x0 = resting[k].x, y0 = resting[k].y
            for i in 1 ... n {
                let t = Double(i) / Double(n)
                resting[k].x = x0 + dx * t
                resting[k].y = y0 + dy * t
                frame(pointer: Self.otherHandID)
            }
            still(frames: settle)
            return
        }
        if finger == nil { land() }
        let x0 = finger!.x, y0 = finger!.y
        for i in 1 ... n {
            let t = Double(i) / Double(n)
            finger!.x = x0 + dx * t
            finger!.y = y0 + dy * t
            frame([finger!], pointer: finger!.id)
        }
        still(frames: settle)
    }

    /// The clicking finger touches down at pointing pressure.
    func land() {
        finger = landingFinger()
        frame([finger!], pointer: finger!.id)
    }

    private func landingFinger() -> Contact {
        otherHand == nil ? Contact(id: newID(), x: 0.35, y: 0.5, pressure: 12)
            : Contact(id: newID(), x: 0.25, y: 0.62, pressure: 12)
    }

    /// The clicking finger leaves the glass.
    func liftFinger() {
        finger = nil
        frame()
    }

    /// The clicking finger follows `values` (touching down with the
    /// first one if it is not on the glass); stays down.
    func pressAlong(_ values: [Double], nativeFirst: Bool, creep: Double = 0) {
        if finger == nil { finger = landingFinger() }
        var fired = false
        for v in values {
            finger!.pressure = v
            finger!.x += creep
            let jab = nativeFirst && !fired && v >= p.nativeThreshold
            if jab { fired = true }
            frame([finger!], pointer: finger!.id, nativeFirst: jab)
        }
    }

    /// One click the persona's way, then the finger lifts.
    func click(_ press: Press? = nil) {
        let pr = press ?? self.press
        pressAlong(pr.curve, nativeFirst: pr.nativeFirst, creep: persona.creep)
        liftFinger()
    }

    func multiClick(_ n: Int) {
        for i in 0 ..< n {
            if i > 0 { wait(persona.gap) }
            click()
        }
    }

    /// Press, hold, slide through `legs`, settle, ease off, lift.
    /// One hand: the pressing finger slides, its tip rolling (the
    /// pressure sags mid-slide, more on long slides) and relaxing
    /// while a leg pauses. Two hands: one finger holds the press, the
    /// other hand's finger moves the cursor.
    @discardableResult
    func drag(_ legs: [Leg]) -> Drop {
        let peak = press.peak
        pressAlong(Array(press.curve.prefix(press.rampFrames + 1)), nativeFirst: press.nativeFirst)
        still(frames: max(1, press.holdFrames / 2))
        var travel = (0.0, 0.0)
        for leg in legs {
            let n = frames(leg.frames)
            let depth = min(1, hypot(leg.dx, leg.dy) / 0.1)
            if let k = otherHand {
                let x0 = resting[k].x, y0 = resting[k].y
                for i in 1 ... n {
                    let t = Double(i) / Double(n)
                    resting[k].x = x0 + leg.dx * t
                    resting[k].y = y0 + leg.dy * t
                    frame([finger!], pointer: Self.otherHandID)
                }
            } else {
                let x0 = finger!.x, y0 = finger!.y
                for i in 1 ... n {
                    let t = Double(i) / Double(n)
                    finger!.x = x0 + leg.dx * t
                    finger!.y = y0 + leg.dy * t
                    finger!.pressure = peak - (peak - persona.dip) * depth * sin(t * .pi)
                    frame([finger!], pointer: finger!.id)
                }
            }
            travel.0 += leg.dx * p.padToScreen
            travel.1 += leg.dy * p.padToScreen
            if leg.pauseAfter > 0 {
                if otherHand == nil { finger!.pressure = persona.dip }
                wait(leg.pauseAfter)
                for v in [(persona.dip + peak) / 2, peak] {
                    finger!.pressure = v
                    frame([finger!], pointer: finger!.id)
                }
            }
            finger!.pressure = peak
        }
        still(frames: 2)
        let drop = Drop(point: cursor, heldUntil: now, dx: travel.0, dy: travel.1)
        for i in 1 ... max(1, press.releaseFrames) {
            finger!.pressure = peak + (12 - peak) * Double(i) / Double(max(1, press.releaseFrames))
            frame([finger!], pointer: finger!.id)
        }
        liftFinger()
        return drop
    }

    /// `n` fingers land a frame apart, scroll / swipe by (dx, dy),
    /// leave a frame apart. The heaviest finger carries the persona's
    /// scroll load once moving. `thumbDrift`: the resting thumb is
    /// dragged along this far by the moving hand.
    func scroll(fingers n: Int = 2, dx: Double = 0, dy: Double, frames count: Int = 20, thumbDrift: Double = 0) {
        if finger != nil { liftFinger() }
        let ids = (0 ..< n).map { _ in newID() }
        let thumb = resting.firstIndex { $0.id == Self.thumbID }
        let thumbX = thumb.map { resting[$0].x } ?? 0
        func hand(_ t: Double, _ landed: Int, step: Int) -> [Contact] {
            (0 ..< landed).map { k in
                var pressure = step > 0 ? 18 + 2 * Double(k) : 10
                if k == 0, step >= 3 { pressure = persona.scrollLoad }
                return Contact(id: ids[k], x: 0.38 + 0.07 * Double(k) + dx * t, y: 0.4 + dy * t, pressure: pressure)
            }
        }
        for k in 1 ... n { frame(hand(0, k, step: 0)) }
        for i in 1 ... count {
            let t = Double(i) / Double(count)
            if let thumb { resting[thumb].x = thumbX + thumbDrift * t }
            frame(hand(t, n, step: i))
        }
        for k in stride(from: n - 1, through: 1, by: -1) { frame(hand(1, k, step: count)) }
        frame()
    }

    /// Two fingers land together and press: macOS's secondary click
    /// (no left-button events), the context menu opens.
    func twoFingerClick() {
        if finger != nil { liftFinger() }
        let a = newID(), b = newID()
        let peak = press.peak
        for k in [0.25, 0.5, 0.75, 1, 1, 1, 0.6, 0.25, 0] {
            let pressure = 8 + (peak - 8) * k
            frame([Contact(id: a, x: 0.45, y: 0.5, pressure: pressure), Contact(id: b, x: 0.56, y: 0.5, pressure: pressure)],
                  native: .none)
        }
        frame()
    }

    /// Everything leaves the glass.
    func end() {
        finger = nil
        resting = []
        p.lift()
    }
}

// MARK: - Checking what the apps saw

@MainActor
fileprivate func near(_ a: ClickPoint?, _ b: ClickPoint, within tolerance: Double = 1) -> Bool {
    guard let a else { return false }
    return abs(a.x - b.x) <= tolerance && abs(a.y - b.y) <= tolerance
}

/// The whole session: invariants, no native press leaked, exactly
/// these click states (and drag/click shapes), and exactly the
/// vibrations those presses make (none beside a resting finger).
@MainActor
fileprivate func expectSession(_ d: Desk, states: [Int], drags: [Bool]? = nil, haptics: Int? = nil,
                               sourceLocation: SourceLocation = #_sourceLocation) {
    let p = d.p
    #expect(p.violations().isEmpty, "\(d.persona.hand) @ \(d.persona.threshold)\n\(p.report())", sourceLocation: sourceLocation)
    #expect(p.leakedNativePresses == 0, "native press reached apps\n\(p.report())", sourceLocation: sourceLocation)
    #expect(d.clicks.map(\.clickState) == states, "click states\n\(p.report())", sourceLocation: sourceLocation)
    if let drags {
        #expect(d.clicks.map(\.isDrag) == drags, "drag vs click\n\(p.report())", sourceLocation: sourceLocation)
    }
    let expected = haptics ?? (d.persona.silent ? 0 : 2 * d.clicks.count)
    #expect(d.haptics == expected, "stray or missing vibration (expected \(expected))\n\(p.report())",
            sourceLocation: sourceLocation)
}

/// Press `index` is the drag that was made: held until the person
/// let go, dropped where the cursor was, and its dragged events moved
/// the dragged thing by exactly what the finger moved it.
@MainActor
fileprivate func expectDelivered(_ d: Desk, _ index: Int, _ drop: Drop, minDrags: Int = 5,
                                 sourceLocation: SourceLocation = #_sourceLocation) {
    guard index < d.clicks.count else {
        Issue.record("no press #\(index)\n\(d.p.report())", sourceLocation: sourceLocation)
        return
    }
    let c = d.clicks[index]
    #expect((c.upAt ?? -1) >= drop.heldUntil - 1e-9, "released before the drop: \(c)\n\(d.p.report())",
            sourceLocation: sourceLocation)
    #expect(near(c.upPoint, drop.point), "dropped at \(String(describing: c.upPoint)), meant \(drop.point)",
            sourceLocation: sourceLocation)
    #expect(near(c.drags.last, drop.point), "last dragged event not at the drop", sourceLocation: sourceLocation)
    #expect(c.drags.count >= minDrags, "only \(c.drags.count) dragged events", sourceLocation: sourceLocation)
    if let up = c.upPoint {
        #expect(abs(up.x - c.downPoint.x - drop.dx) <= 1.5 && abs(up.y - c.downPoint.y - drop.dy) <= 1.5,
                "moved the dragged thing by \(Int(up.x - c.downPoint.x)),\(Int(up.y - c.downPoint.y)) px; the finger moved \(Int(drop.dx)),\(Int(drop.dy))",
                sourceLocation: sourceLocation)
    }
}

// MARK: - Personas × everyday sessions

@MainActor
@Suite("Workflow: personas × everyday sessions")
struct WorkflowPersonaSessionTests {
    /// Editing a document: click to place the caret, double-click a
    /// word, triple-click a paragraph, drag-select a sentence, then
    /// shift-click past it to extend. The editor must see exactly
    /// 1 | 1 2 | 1 2 3 | drag | 1, the drag held to its end.
    @Test(arguments: personaGrid)
    func editDocument(hand: String, threshold: Double) {
        let d = Desk(Persona(Hand(rawValue: hand)!, threshold))
        d.point(0.05, 0.02)
        d.click()
        d.wait(0.8)
        d.point(0.12, 0)
        d.multiClick(2)
        d.wait(0.8)
        d.point(-0.1, 0.08)
        d.multiClick(3)
        d.wait(0.8)
        d.point(0.04, 0.05)
        let selection = d.drag([Leg(dx: 0.15, dy: 0.02, frames: 25)])
        d.wait(0.4)
        d.point(0.06, 0)
        d.click()
        d.end()
        expectSession(d, states: [1, 1, 2, 1, 2, 3, 1, 1], drags: [false, false, false, false, false, false, true, false])
        expectDelivered(d, 6, selection)
    }

    /// Files and windows: drag a file onto a folder (pausing on it
    /// while it springs open), move a window by its title bar with a
    /// correction, resize it by its edge, scrub a slider, click OK.
    /// Four clean drags, each delivered whole, then one click.
    @Test(arguments: personaGrid)
    func filesAndWindows(hand: String, threshold: Double) {
        let d = Desk(Persona(Hand(rawValue: hand)!, threshold))
        d.point(0.03, 0.03)
        let file = d.drag([Leg(dx: 0.12, dy: 0.05, frames: 20, pauseAfter: 0.4), Leg(dx: 0.08, dy: 0.04, frames: 14)])
        d.wait(0.5)
        d.point(-0.15, -0.2)
        let window = d.drag([Leg(dx: -0.15, dy: 0.02, frames: 24), Leg(dx: 0.04, dy: 0, frames: 8)])
        d.wait(0.5)
        d.point(0.2, 0.1)
        let edge = d.drag([Leg(dx: 0.03, dy: 0, frames: 15)])
        d.wait(0.5)
        d.point(-0.05, 0.08)
        let slider = d.drag([Leg(dx: 0.08, dy: 0, frames: 16, pauseAfter: 0.2), Leg(dx: -0.03, dy: 0, frames: 10)])
        d.wait(0.3)
        d.point(0.06, 0.04)
        d.click()
        d.end()
        expectSession(d, states: [1, 1, 1, 1, 1], drags: [true, true, true, true, false])
        expectDelivered(d, 0, file)
        expectDelivered(d, 1, window)
        expectDelivered(d, 2, edge)
        expectDelivered(d, 3, slider)
    }

    /// Browsing: scroll and click a link as the scroll stops; open a
    /// context menu with a two-finger click and pick an item; swipe
    /// to another space and click; open Mission Control and click a
    /// window. Four single clicks, nothing from the gestures.
    @Test(arguments: personaGrid)
    func browseAndMenus(hand: String, threshold: Double) {
        let d = Desk(Persona(Hand(rawValue: hand)!, threshold))
        d.scroll(dy: 0.25)
        d.wait(0.06)
        d.point(0.04, -0.03)
        d.click()
        d.wait(1.0)
        d.point(0.1, 0.05)
        d.twoFingerClick()
        d.wait(0.15)
        d.point(0.02, 0.06)
        d.click()
        d.wait(0.8)
        d.scroll(fingers: 4, dx: -0.3, dy: 0, frames: 14)
        d.wait(0.05)
        d.point(-0.06, 0.04)
        d.click()
        d.wait(0.8)
        d.scroll(fingers: 3, dx: 0, dy: -0.25, frames: 14)
        d.wait(0.1)
        d.point(0.08, 0.08)
        d.click()
        d.end()
        withKnownIssue("BUG: a two-finger click locks until EVERY finger lifts — a resting thumb / other hand keeps it locked") {
            expectSession(d, states: [1, 1, 1, 1], drags: [false, false, false, false])
        } when: {
            d.persona.silent
        }
    }

    /// A heavy presser at the highest preset relaxes onto the glass
    /// before lifting: pressure falls from 140 to ~55 and stays there
    /// a third of a second. Ours releases at 56 (70% of 80); macOS's
    /// own button, released at ~54, lets go only when the finger
    /// lifts — after the 0.15 s echo window — and its mouse-up, whose
    /// down was swallowed, reaches apps unpaired.
    @Test func heavyPresserRelaxesBeforeLiftingAtHighestPreset() {
        let p = Performer(rig: TestRig(threshold: 80))
        for v in [12.0, 76, 140, 140, 140, 140, 100, 70] + Array(repeating: 55, count: 40) + [30] {
            p.frame([Contact(id: 1, x: 0.5, y: 0.5, pressure: v)], pointer: 1)
        }
        p.lift()
        #expect(p.clicks.count == 1, "\(p.report())")
        withKnownIssue("BUG: a swallowed native press whose up comes > 0.15 s after our release leaks an unpaired mouse-up") {
            #expect(p.violations().isEmpty, "\(p.report())")
        }
    }
}

// MARK: - Text selection

@MainActor
@Suite("Workflow: text selection")
struct WorkflowTextSelectionTests {
    /// Press shapes a fast double-clicker might use.
    static func press(_ kind: String) -> Press {
        switch kind {
        case "firm": .firm()
        case "jab": .jab()
        default: .quick()
        }
    }

    /// A fast double-clicker right at the edge of the interval: the
    /// second press goes down 4 ms inside (word selected: 1, 2) or
    /// 4 ms outside (two single clicks: 1, 1) — with a light press,
    /// a firm one that trips macOS's own click after ours, and a jab
    /// whose native press wins the race.
    @Test(arguments: ["quick", "firm", "jab"], [true, false])
    func doubleClickAtIntervalEdge(kind: String, inside: Bool) {
        let pr = Self.press(kind)
        let p = Performer(rig: TestRig(threshold: 50, doubleClickInterval: 0.5))
        p.press(pr)
        let firstDown = p.clicks.first?.downAt ?? 0
        let offset = Double(pr.curve.firstIndex { $0 >= 50 } ?? 0) * p.frameDT
        p.wait(firstDown + 0.5 + (inside ? -0.004 : 0.004) - offset - p.rig.clock.time)
        p.press(pr)
        #expect(p.violations().isEmpty, "\(p.report())")
        #expect(p.leakedNativePresses == 0, "\(p.report())")
        #expect(p.clicks.map(\.clickState) == (inside ? [1, 2] : [1, 1]), "\(p.report())")
        #expect(p.events.filter { if case .haptic = $0 { true } else { false } }.count == 4, "\(p.report())")
    }

    /// Triple-click a paragraph with the third press at the edge.
    @Test(arguments: [true, false])
    func tripleClickThirdPressAtEdge(inside: Bool) {
        let pr = Press.quick()
        let p = Performer(rig: TestRig(threshold: 50, doubleClickInterval: 0.4))
        p.press(pr)
        p.wait(0.1)
        p.press(pr)
        let secondDown = p.clicks.last?.downAt ?? 0
        p.wait(secondDown + 0.4 + (inside ? -0.004 : 0.004) - 2 * p.frameDT - p.rig.clock.time)
        p.press(pr)
        #expect(p.violations().isEmpty, "\(p.report())")
        #expect(p.clicks.map(\.clickState) == (inside ? [1, 2, 3] : [1, 2, 1]), "\(p.report())")
    }

    /// Double-click one word, then straight away another word 40 px
    /// along: two separate double-clicks (1 2 1 2), never a triple.
    @Test(arguments: [false, true])
    func doubleClickTwoWordsInARow(thumbResting: Bool) {
        let d = Desk(Persona(thumbResting ? .thumbRester : .typical))
        d.point(0.05, 0)
        d.multiClick(2)
        d.wait(0.08)
        d.point(0.04, 0, frames: 6, settle: 2)
        d.multiClick(2)
        d.end()
        expectSession(d, states: [1, 2, 1, 2], drags: [false, false, false, false])
    }

    /// Double-click a word, then double-click it again at once: the
    /// system keeps counting (3, 4) — the same as macOS does for real
    /// presses, so the editor selects the paragraph.
    @Test func doubleClickSameWordAgainKeepsCounting() {
        let d = Desk(Persona(.typical))
        d.point(0.05, 0)
        d.multiClick(2)
        d.wait(0.1)
        d.multiClick(2)
        d.end()
        expectSession(d, states: [1, 2, 3, 4])
    }

    /// Triple-click a paragraph, then click elsewhere to deselect.
    @Test func tripleClickThenClickElsewhere() {
        let d = Desk(Persona(.typical))
        d.point(0.05, 0)
        d.multiClick(3)
        d.wait(0.1)
        d.point(0.0, 0.06, frames: 8, settle: 3)
        d.click()
        d.end()
        expectSession(d, states: [1, 2, 3, 1], drags: [false, false, false, false])
    }

    /// Drag-select a sentence, lift, then shift-click further along:
    /// the drag is one press held to its end, the shift-click a
    /// separate stationary click (state 1) after the drag's up.
    @Test(arguments: presets)
    func dragSelectThenShiftClick(threshold: Double) {
        let d = Desk(Persona(.typical, threshold))
        d.point(0.02, 0.02)
        let selection = d.drag([Leg(dx: 0.2, dy: 0.03, frames: 30)])
        d.wait(0.25)
        d.point(0.05, 0.01, frames: 8, settle: 4)
        d.click()
        d.end()
        expectSession(d, states: [1, 1], drags: [true, false])
        expectDelivered(d, 0, selection)
        if d.clicks.count == 2 {
            #expect(d.clicks[1].downAt > (d.clicks[0].upAt ?? .infinity), "\(d.p.report())")
            #expect(near(d.clicks[1].downPoint, ClickPoint(x: selection.point.x + 50, y: selection.point.y + 10)))
        }
    }

    /// Double-click-drag to select word by word, then shift-click.
    @Test func doubleClickDragByWordThenShiftClick() {
        let d = Desk(Persona(.typical))
        d.point(0.04, 0)
        d.click()
        d.wait(0.1)
        let words = d.drag([Leg(dx: 0.15, dy: 0, frames: 20)])
        d.wait(0.3)
        d.point(0.04, 0.02, frames: 8, settle: 4)
        d.click()
        d.end()
        expectSession(d, states: [1, 2, 1], drags: [false, true, false])
        expectDelivered(d, 1, words)
    }

    /// Double-click a word, wait, then press on it and drag it to a
    /// new place (drag-and-drop text): 1 2, then a separate drag.
    @Test func selectWordThenDragItAway() {
        let d = Desk(Persona(.typical))
        d.point(0.04, 0)
        d.multiClick(2)
        d.wait(0.6)
        let moved = d.drag([Leg(dx: 0.1, dy: 0.06, frames: 20)])
        d.end()
        expectSession(d, states: [1, 2, 1], drags: [false, false, true])
        expectDelivered(d, 2, moved)
    }

    /// Drag-select, then ease off WITHOUT lifting (the finger stays
    /// on the glass at pointing pressure), slide on and press to
    /// shift-click. Apps must see the drag end where the finger eased
    /// off, then a separate click — not one long drag that swallows
    /// the shift-click and drags the selection on to it.
    @Test func dragSelectEaseOffThenShiftClickWithoutLifting() {
        let p = Performer(rig: TestRig(threshold: 50))
        var f = Contact(id: 1, x: 0.3, y: 0.5, pressure: 12)
        func step(_ pressure: Double, dx: Double = 0) {
            f.pressure = pressure
            f.x += dx
            p.frame([f], pointer: 1)
        }
        for v in [12.0, 35, 55, 70, 70] { step(v) }
        for _ in 0 ..< 25 { step(65, dx: 0.006) }
        let selectionEnd = p.cursor
        for v in [50.0, 30, 15, 12, 12, 12] { step(v) }
        for _ in 0 ..< 10 { step(12, dx: 0.005) }
        for v in [12.0, 35, 60, 70, 70, 50, 25, 12] { step(v) }
        p.lift()
        #expect(p.violations().isEmpty, "\(p.report())")
        withKnownIssue("BUG: a latched drag ignores easing off to pointing pressure; only a full lift drops it") {
            #expect(p.clicks.count == 2, "\(p.report())")
            #expect(near(p.clicks.first?.upPoint, selectionEnd), "\(p.report())")
            #expect(p.clicks.last?.isDrag == false, "\(p.report())")
        }
    }

    /// The creeping finger clicks a file icon (its tip creeps 7 px
    /// while pressed), eases off and, without lifting, points on to
    /// the next thing. The click must end when the press ends: with
    /// the button still held, the pointing drags the file along.
    @Test func creepingClickThenPointOnWithoutLifting() {
        let p = Performer(rig: TestRig(threshold: 50))
        var f = Contact(id: 1, x: 0.3, y: 0.5, pressure: 12)
        for v in [12.0, 35, 55, 70, 70, 70, 70, 70, 70, 50, 30, 14, 12] {
            f.pressure = v
            f.x += v >= 50 ? 0.001 : 0
            p.frame([f], pointer: 1)
        }
        let releasedAt = p.rig.clock.time
        for _ in 0 ..< 20 {
            f.x += 0.006
            p.frame([f], pointer: 1)
        }
        p.lift()
        #expect(p.violations().isEmpty, "\(p.report())")
        #expect(p.clicks.count == 1, "\(p.report())")
        withKnownIssue("BUG: a click that crept > 5 px latches like a drag and stays held after the finger eases off") {
            #expect((p.clicks.first?.upAt ?? .infinity) <= releasedAt, "button still held while pointing on\n\(p.report())")
        }
    }
}

// MARK: - Files and windows

@MainActor
@Suite("Workflow: files and windows")
struct WorkflowFilesAndWindowsTests {
    /// Drag a file onto a folder and hover until it springs open
    /// (0.8 s, the fingertip relaxing to 40% of the threshold), then
    /// on into the opened folder. One press throughout.
    @Test(arguments: presets)
    func dragFileToFolderWithHoverPause(threshold: Double) {
        let d = Desk(Persona(.typical, threshold))
        d.point(0.02, 0.02)
        let drop = d.drag([Leg(dx: 0.15, dy: 0.05, frames: 22, pauseAfter: 0.8), Leg(dx: 0.05, dy: 0.08, frames: 12)])
        d.end()
        expectSession(d, states: [1], drags: [true])
        expectDelivered(d, 0, drop, minDrags: 30)
    }

    /// Drag a file all the way across the pad to the Dock — slow
    /// start, fast middle, slow arrival — drop it, and click the
    /// Dock icon it landed on half a second later.
    @Test(arguments: presets)
    func dragFileToDockThenClickIt(threshold: Double) {
        let d = Desk(Persona(.typical, threshold))
        d.point(-0.1, -0.1)
        let drop = d.drag([Leg(dx: 0.04, dy: 0.04, frames: 16), Leg(dx: 0.3, dy: 0.25, frames: 18),
                           Leg(dx: 0.03, dy: 0.03, frames: 14)])
        d.wait(0.5)
        d.click()
        d.end()
        expectSession(d, states: [1, 1], drags: [true, false])
        expectDelivered(d, 0, drop, minDrags: 40)
        #expect(near(d.clicks.last?.downPoint, drop.point), "the click lands where the file was dropped")
    }

    /// Move a window by its title bar, lift, and click into it at once.
    @Test(arguments: presets)
    func moveWindowByTitleBarThenClickInside(threshold: Double) {
        let d = Desk(Persona(.typical, threshold))
        d.point(0.1, -0.15)
        let drop = d.drag([Leg(dx: -0.18, dy: 0.1, frames: 26)])
        d.wait(0.05)
        d.point(0.02, 0.08, frames: 8, settle: 4)
        d.click()
        d.end()
        expectSession(d, states: [1, 1], drags: [true, false])
        expectDelivered(d, 0, drop)
    }

    /// Double-click the title bar (zoom), wait, then drag the window.
    @Test func doubleClickTitleBarThenDragWindow() {
        let d = Desk(Persona(.typical))
        d.point(0.05, -0.1)
        d.multiClick(2)
        d.wait(0.7)
        let drop = d.drag([Leg(dx: 0.12, dy: 0.08, frames: 20)])
        d.end()
        expectSession(d, states: [1, 2, 1], drags: [false, false, true])
        expectDelivered(d, 2, drop)
    }

    /// Nudging a window edge by a few pixels: below the 5 px drag
    /// latch, the press still delivers its dragged events, and easing
    /// off (finger staying on the glass) ends it at once.
    @Test(arguments: [2.0, 4.0])
    func resizeEdgeTinyNudge(px: Double) {
        let p = Performer(rig: TestRig(threshold: 50))
        var f = Contact(id: 1, x: 0.4, y: 0.5, pressure: 12)
        for v in [12.0, 35, 55, 70, 70] {
            f.pressure = v
            p.frame([f], pointer: 1)
        }
        for _ in 0 ..< 8 {
            f.x += px / 8 / 1000
            p.frame([f], pointer: 1)
        }
        let easedAt = p.rig.clock.time
        for v in [50.0, 32, 14, 12, 12, 12, 12] {
            f.pressure = v
            p.frame([f], pointer: 1)
        }
        let c = p.clicks.first
        #expect(p.violations(settled: false).isEmpty, "\(p.report())")
        #expect(p.clicks.count == 1, "\(p.report())")
        #expect((c?.drags.count ?? 0) >= 8, "\(p.report())")
        #expect(abs((c?.upPoint?.x ?? 0) - (c?.downPoint.x ?? 0) - px) <= 0.5, "\(p.report())")
        #expect((c?.upAt ?? .infinity) <= easedAt + 2 * p.frameDT, "a tiny nudge must release as the finger eases\n\(p.report())")
        p.lift()
    }

    /// Resize by an edge, overshoot, pause, pull back, then a 3 px
    /// fine adjustment — all one press; the window's edge moves by
    /// the sum of every dragged event.
    @Test(arguments: presets)
    func resizeEdgeOvershootAndCorrect(threshold: Double) {
        let d = Desk(Persona(.typical, threshold))
        d.point(0.15, 0)
        let drop = d.drag([Leg(dx: 0.06, dy: 0, frames: 14, pauseAfter: 0.25), Leg(dx: -0.015, dy: 0, frames: 8, pauseAfter: 0.2),
                           Leg(dx: 0.003, dy: 0, frames: 4)])
        d.end()
        expectSession(d, states: [1], drags: [true])
        expectDelivered(d, 0, drop, minDrags: 26)
    }

    /// macOS screenshot (⌘⇧5): drag out a selection, lift, then press
    /// inside it and drag the box somewhere else. Two drags, each one
    /// press whose deltas move the box by what the finger moved.
    @Test(arguments: presets)
    func screenshotSelectionThenMoveIt(threshold: Double) {
        let d = Desk(Persona(.typical, threshold))
        d.point(-0.1, -0.1)
        let box = d.drag([Leg(dx: 0.2, dy: 0.15, frames: 24)])
        d.wait(0.4)
        d.point(-0.08, -0.06, frames: 10, settle: 6)
        let moved = d.drag([Leg(dx: 0.1, dy: -0.05, frames: 18)])
        d.end()
        expectSession(d, states: [1, 1], drags: [true, true])
        expectDelivered(d, 0, box)
        expectDelivered(d, 1, moved)
    }

    /// ⌘⇧4 with Space: drag out the box, stop (the hand relaxes while
    /// Space is pressed), move the whole box, stop again, keep
    /// sizing. One continuous press: the screenshot must not be taken
    /// at either pause.
    @Test func screenshotSelectionMovedMidDrag() {
        let d = Desk(Persona(.typical))
        d.point(-0.1, -0.1)
        let drop = d.drag([Leg(dx: 0.15, dy: 0.1, frames: 20, pauseAfter: 0.5), Leg(dx: -0.05, dy: 0.08, frames: 12, pauseAfter: 0.5),
                           Leg(dx: 0.06, dy: 0.02, frames: 10)])
        d.end()
        expectSession(d, states: [1], drags: [true])
        expectDelivered(d, 0, drop, minDrags: 40)
    }

    /// Scrub a slider knob: right, pause on a value, back a little,
    /// then two tiny nudges. One press; the knob ends exactly where
    /// the finger moved it.
    @Test(arguments: presets)
    func sliderScrubAndNudge(threshold: Double) {
        let d = Desk(Persona(.typical, threshold))
        d.point(0.0, 0.1)
        let drop = d.drag([Leg(dx: 0.1, dy: 0, frames: 18, pauseAfter: 0.3), Leg(dx: -0.04, dy: 0, frames: 10, pauseAfter: 0.15),
                           Leg(dx: 0.004, dy: 0, frames: 3, pauseAfter: 0.1), Leg(dx: -0.002, dy: 0, frames: 2)])
        d.end()
        expectSession(d, states: [1], drags: [true])
        expectDelivered(d, 0, drop, minDrags: 30)
    }
}

// MARK: - Browsing, menus, spaces, games

@MainActor
@Suite("Workflow: browsing, menus, spaces and games")
struct WorkflowBrowsingTests {
    /// Reading an article: scroll, click a link as the scroll stops,
    /// scroll back, click another — four times over.
    @Test(arguments: presets)
    func readingLoopScrollThenClickLink(threshold: Double) {
        let d = Desk(Persona(.typical, threshold))
        for i in 0 ..< 4 {
            d.scroll(dy: i % 2 == 0 ? 0.22 : -0.18, frames: 18)
            d.wait(0.03 + 0.02 * Double(i))
            d.point(i % 2 == 0 ? 0.06 : -0.05, 0.02, frames: 10, settle: 4)
            d.click()
        }
        d.end()
        expectSession(d, states: [1, 1, 1, 1], drags: [false, false, false, false])
    }

    /// Two-finger click for the context menu, both fingers lift,
    /// point to an item and click it: exactly one left click, made
    /// after the menu opened.
    @Test(arguments: presets)
    func rightClickMenuThenPickItem(threshold: Double) {
        let d = Desk(Persona(.typical, threshold))
        d.point(0.05, 0.05)
        let menuAt = d.now
        d.twoFingerClick()
        d.wait(0.12)
        d.point(0.02, 0.07, frames: 12, settle: 6)
        d.click()
        d.end()
        expectSession(d, states: [1], drags: [false])
        #expect((d.clicks.first?.downAt ?? 0) > menuAt + 0.1, "\(d.p.report())")
    }

    /// The common way to use a context menu: two-finger click, lift
    /// one finger, slide the other down the menu and press on the
    /// item. A real Mac picks the item; the app stays locked from the
    /// two-finger click until every finger lifts, so the press is
    /// dead.
    @Test(arguments: [30.0, 50, 80])
    func rightClickMenuPickWithLingeringFinger(threshold: Double) {
        let p = Performer(rig: TestRig(threshold: threshold))
        let peak = min(threshold * 1.4, 85)
        var a = Contact(id: 1, x: 0.45, y: 0.5, pressure: 8)
        for k in [0.25, 0.5, 0.75, 1, 1, 1, 0.6, 0.25] {
            a.pressure = 8 + (peak - 8) * k
            p.frame([a, Contact(id: 2, x: 0.56, y: 0.5, pressure: a.pressure)], native: .none)
        }
        a.pressure = 12
        p.frame([a], pointer: 1)
        for _ in 0 ..< 15 {
            a.y += 0.004
            p.frame([a], pointer: 1)
        }
        for _ in 0 ..< 8 { p.frame([a], pointer: 1) }
        let item = p.cursor
        for v in Press(landing: 12, peak: peak, holdFrames: 5).curve.dropFirst() {
            a.pressure = v
            p.frame([a], pointer: 1)
        }
        p.lift()
        #expect(p.violations().isEmpty, "\(p.report())")
        withKnownIssue("BUG: after a two-finger click the lock lasts until EVERY finger lifts; the remaining finger cannot click") {
            #expect(p.clicks.count == 1, "\(p.report())")
            #expect(near(p.clicks.first?.downPoint, item), "\(p.report())")
        }
    }

    /// Same, but the lingering finger presses hard enough for macOS's
    /// own click: the app swallows macOS's press without answering
    /// it, and lets its mouse-up through unpaired.
    @Test func rightClickMenuLingeringFingerForcePress() {
        let p = Performer(rig: TestRig(threshold: 50))
        var a = Contact(id: 1, x: 0.45, y: 0.5, pressure: 8)
        for k in [0.25, 0.5, 0.75, 1, 1, 1, 0.6, 0.25] {
            a.pressure = 8 + 62 * k
            p.frame([a, Contact(id: 2, x: 0.56, y: 0.5, pressure: a.pressure)], native: .none)
        }
        a.pressure = 12
        for _ in 0 ..< 15 {
            a.y += 0.004
            p.frame([a], pointer: 1)
        }
        for v in [40.0, 80, 120, 120, 120, 120, 70, 30, 12] {
            a.pressure = v
            p.frame([a], pointer: 1)
        }
        p.lift()
        withKnownIssue("BUG: a native press during the two-finger lock is swallowed unanswered and its up leaks") {
            #expect(p.clicks.count == 1, "\(p.report())")
            #expect(p.violations().isEmpty, "\(p.report())")
        }
    }

    /// A two-finger TAP for the context menu (fingers land together,
    /// one firms past the threshold for a few frames, the other stays
    /// light — no left click, no vibration), then one finger stays,
    /// slides to the item and presses.
    @Test func twoFingerTapMenuLingeringFinger() {
        let p = Performer(rig: TestRig(threshold: 50))
        var a = Contact(id: 1, x: 0.45, y: 0.5, pressure: 10)
        for k in [0.1, 0.3, 0.5, 0.7, 0.9, 1.0, 1.0, 1.0, 0.6, 0.3] {
            a.pressure = 8 + 62 * k
            p.frame([a, Contact(id: 2, x: 0.56, y: 0.5, pressure: 16)], native: .none)
        }
        #expect(p.events.isEmpty, "the tap itself: no click, no vibration\n\(p.report())")
        a.pressure = 12
        for _ in 0 ..< 15 {
            a.y += 0.004
            p.frame([a], pointer: 1)
        }
        for _ in 0 ..< 8 { p.frame([a], pointer: 1) }
        for v in [35.0, 55, 70, 70, 70, 70, 70, 50, 25, 12] {
            a.pressure = v
            p.frame([a], pointer: 1)
        }
        p.lift()
        #expect(p.violations().isEmpty, "\(p.report())")
        withKnownIssue("BUG: after a two-finger tap the lock lasts until EVERY finger lifts; the remaining finger cannot click") {
            #expect(p.clicks.count == 1, "\(p.report())")
        }
    }

    /// Swipe to another space (3 or 4 fingers), lift, and click on
    /// the new space 50 ms later.
    @Test(arguments: [3, 4], [30.0, 50, 80])
    func swipeThenClick(fingers: Int, threshold: Double) {
        let d = Desk(Persona(.typical, threshold))
        d.scroll(fingers: fingers, dx: 0.3, dy: 0, frames: 12)
        d.wait(0.05)
        d.point(-0.04, 0.03, frames: 8, settle: 4)
        d.click()
        d.end()
        expectSession(d, states: [1], drags: [false])
    }

    /// A clicker game: 12 quick taps on the same target. Every press
    /// is its own down/up, counted on (1…12) as macOS does, each
    /// released before the next goes down, two vibrations apiece.
    @Test(arguments: presets)
    func gameRapidFireSameSpot(threshold: Double) {
        let d = Desk(Persona(.fastDouble, threshold), interval: 0.5)
        d.point(0.05, 0)
        for i in 0 ..< 12 {
            if i > 0 { d.wait(0.05) }
            d.click()
        }
        d.end()
        expectSession(d, states: Array(1 ... 12), drags: Array(repeating: false, count: 12))
    }

    /// Aim and click: the finger lifts, lands, flicks 20–40 px to the
    /// next target and clicks — 8 targets in quick succession. Each
    /// click is a fresh single click where the cursor was aimed.
    @Test(arguments: presets)
    func gameRapidFireWhileAiming(threshold: Double) {
        let d = Desk(Persona(.typical, threshold))
        var aimed: [ClickPoint] = []
        for i in 0 ..< 8 {
            d.point(i % 2 == 0 ? 0.03 : -0.02, i % 3 == 0 ? 0.02 : -0.01, frames: 5, settle: 1)
            aimed.append(d.cursor)
            d.click(Press(landing: 12, peak: min(threshold * 1.4, 85), rampFrames: 2, holdFrames: 2, releaseFrames: 2))
        }
        d.end()
        expectSession(d, states: Array(repeating: 1, count: 8), drags: Array(repeating: false, count: 8))
        for (c, target) in zip(d.clicks, aimed) { #expect(near(c.downPoint, target), "\(d.p.report())") }
    }

    /// Rapid fire without lifting: the finger stays on the target and
    /// pumps six times (1.4× the threshold, back to half).
    @Test(arguments: presets)
    func gamePumpWithoutLifting(threshold: Double) {
        let p = Performer(rig: TestRig(threshold: threshold))
        let hi = min(threshold * 1.4, 85), lo = threshold * 0.5
        var values: [Double] = [12]
        for _ in 0 ..< 6 { values += [(hi + lo) / 2, hi, hi, (hi + lo) / 2, lo] }
        for v in values { p.frame([Contact(id: 1, x: 0.5, y: 0.5, pressure: v)], pointer: 1) }
        p.lift()
        #expect(p.violations().isEmpty, "\(p.report())")
        #expect(p.clicks.map(\.clickState) == Array(1 ... 6), "\(p.report())")
        #expect(p.events.filter { if case .haptic = $0 { true } else { false } }.count == 12)
    }

    /// Hold the trigger while aiming (10 px), ease off, re-aim, fire
    /// again — three shots without lifting. Each shot must be its own
    /// click: a physical button lets go when the finger eases off.
    @Test func gameAimAndFireWithoutLifting() {
        let p = Performer(rig: TestRig(threshold: 50))
        var f = Contact(id: 1, x: 0.4, y: 0.5, pressure: 12)
        p.frame([f], pointer: 1)
        for _ in 0 ..< 3 {
            for v in [40.0, 65, 70] {
                f.pressure = v
                p.frame([f], pointer: 1)
            }
            for _ in 0 ..< 5 {
                f.x += 0.002
                p.frame([f], pointer: 1)
            }
            for v in [45.0, 25, 15] {
                f.pressure = v
                p.frame([f], pointer: 1)
            }
            for _ in 0 ..< 4 {
                f.x -= 0.005
                p.frame([f], pointer: 1)
            }
        }
        p.lift()
        #expect(p.violations().isEmpty, "\(p.report())")
        withKnownIssue("BUG: a latched drag ignores easing off to pointing pressure; only a full lift drops it") {
            #expect(p.clicks.count == 3, "\(p.report())")
        }
    }
}

// MARK: - Reading with a thumb on the glass

@MainActor
@Suite("Workflow: reading with a thumb on the glass")
struct WorkflowRestingThumbTests {
    /// A long read with the thumb resting throughout: click a link,
    /// double-click a word, click a button, a second apart. All
    /// silent, counted 1 | 1 2 | 1.
    @Test(arguments: presets)
    func readingSessionWithThumb(threshold: Double) {
        let d = Desk(Persona(.thumbRester, threshold))
        d.point(0.06, 0.02)
        d.click()
        d.wait(1.0)
        d.point(-0.08, 0.04)
        d.multiClick(2)
        d.wait(1.0)
        d.point(0.1, -0.05)
        d.click()
        d.end()
        expectSession(d, states: [1, 1, 2, 1], drags: [false, false, false, false])
    }

    /// The thumb fidgets: rests, lifts, comes back (as a new touch)
    /// between clicks. Clicks beside it are silent, the one made
    /// without it vibrates; every click lands.
    @Test(arguments: presets)
    func thumbFidgetsBetweenClicks(threshold: Double) {
        let d = Desk(Persona(.thumbRester, threshold))
        d.point(0.06, 0.02)
        d.click()
        d.wait(0.3)
        d.resting = []
        d.frame()
        d.wait(0.4)
        d.point(-0.05, 0.03)
        d.click()
        d.wait(0.3)
        d.resting = [Desk.thumb(id: d.newID())]
        d.still(frames: d.p.restFrames)
        d.point(0.04, 0.05)
        d.click()
        d.end()
        // Only the click made without the thumb vibrates.
        expectSession(d, states: [1, 1, 1], drags: [false, false, false], haptics: 2)
    }

    /// While the index points to the next link, the resting thumb
    /// settles ~3 mm. The thumb is still resting — but two fingers
    /// have now "moved", the sequence is classified as a scroll, and
    /// every light click is dead until the thumb lifts.
    @Test(arguments: [30.0, 50, 80])
    func thumbSettlesWhileIndexPoints(threshold: Double) {
        let d = Desk(Persona(.thumbRester, threshold))
        d.point(0.06, 0.02)
        d.click()
        d.wait(0.5)
        d.point(0.05, 0.03)
        for _ in 0 ..< 6 {
            d.resting[0].x += 0.025 / 6
            d.still(frames: 1)
        }
        d.still(frames: 6)
        d.click()
        d.wait(0.5)
        d.point(-0.06, 0.02)
        d.click()
        d.end()
        #expect(d.p.violations().isEmpty, "\(d.p.report())")
        #expect(d.clicks.count >= 1, "the click before the thumb settled\n\(d.p.report())")
        withKnownIssue("BUG: a resting thumb that shifted counts as a moving finger; light clicks die until it lifts") {
            #expect(d.clicks.count == 3, "\(d.p.report())")
        }
    }

    /// Scrolling with two fingers drags the resting thumb ~3 mm along.
    /// After the scroll fingers lift, the index clicks a link.
    @Test func thumbDraggedAlongByScroll() {
        let d = Desk(Persona(.thumbRester))
        d.scroll(dy: 0.25, thumbDrift: 0.025)
        d.wait(0.1)
        d.point(0.04, 0.02)
        d.click()
        d.end()
        #expect(d.p.violations().isEmpty, "\(d.p.report())")
        withKnownIssue("BUG: a resting thumb that shifted counts as a moving finger; light clicks die until it lifts") {
            #expect(d.clicks.count == 1, "\(d.p.report())")
        }
    }

    /// A light presser hovers at the threshold for 100 ms, pressure
    /// wavering ±3 around it (never three frames in a row above).
    /// Alone, that clicks; with the thumb resting the 3-frame dwell
    /// restarts at every dip and the click never comes.
    @Test func lightPresserHoversAtThresholdBesideThumb() {
        let wobble: [Double] = [1, 2, -1, 2, 1, -1, 3, 1, -1, 2, 2, -1]
        func run(thumb: Bool) -> Performer {
            let p = Performer(rig: TestRig(threshold: 50))
            let others = thumb ? [Desk.thumb(id: 9)] : []
            for _ in 0 ..< (thumb ? p.restFrames : 0) { p.frame(others) }
            for v in [12.0, 25, 40] + wobble.map({ 50 + $0 }) + [35, 20, 12] {
                p.frame(others + [Contact(id: 1, x: 0.5, y: 0.5, pressure: v)], pointer: 1)
            }
            p.lift()
            return p
        }
        let alone = run(thumb: false), beside = run(thumb: true)
        #expect(alone.clicks.count == 1, "control: alone it clicks\n\(alone.report())")
        #expect(beside.violations().isEmpty, "\(beside.report())")
        withKnownIssue("BUG: with a resting finger the 3-frame dwell resets on every dip below the threshold") {
            #expect(beside.clicks.count == 1, "\(beside.report())")
        }
    }
}
