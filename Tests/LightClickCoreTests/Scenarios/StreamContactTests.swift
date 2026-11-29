import Foundation
import Testing
@testable import LightClickCore

// Imperfect contacts in the touch stream: touch IDs that change or
// collide, contacts that flicker out (or in) for a single frame, more
// contacts than a hand has fingers, contact sizes at the extremes,
// pressure readings that are noisy, plateau at the threshold or are
// not numbers at all, and positions at, beyond or jittering around the
// pad's edges.
//
// Wrong behaviour is asserted the way it should be inside
// `withKnownIssue("BUG: …")` (see Scenarios/README.md).

// MARK: - Helpers

private func f(_ id: Int32, _ p: Double, x: Double = 0.5, y: Double = 0.5, major: Double = 10) -> Contact {
    Contact(id: id, x: x, y: y, pressure: p, major: major)
}

/// A thumb resting near the bottom edge.
private let thumb = f(9, 12, x: 0.4, y: 0.85, major: 13)

/// Press.light()'s curve: 8 → 70, held, back to 8 (11 frames).
private let light = Press.light().curve

private extension Performer {
    /// One finger follows `pressures`, one frame each, beside `others`.
    func streamFeed(_ pressures: [Double], id: Int32 = 1, x: Double = 0.5, y: Double = 0.5, major: Double = 10,
                    others: [Contact] = [], native: NativeButton = .auto) {
        for p in pressures {
            frame(others + [f(id, p, x: x, y: y, major: major)], pointer: id, native: native)
        }
    }

    /// `contacts` held for `count` frames.
    func streamHold(_ contacts: [Contact], frames count: Int) {
        for _ in 0 ..< count { frame(contacts, pointer: nil) }
    }

    /// The thumb has rested ~0.3 s (fingers landing together are a
    /// multi-finger tap, not a rest).
    func streamThumbRests() { streamHold([thumb], frames: 38) }
}

@MainActor
private func clean(_ p: Performer, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(p.violations().isEmpty, "\(p.report())", sourceLocation: sourceLocation)
    #expect(p.leakedNativePresses == 0, "\(p.report())", sourceLocation: sourceLocation)
}

// MARK: - Touch identity and flicker

@MainActor
@Suite("Stream: touch IDs that change, collide, or flicker for a frame")
struct StreamIdentityTests {
    /// The driver re-identifies a contact mid-press (it briefly split
    /// or merged): same spot, same pressure, new ID. One press.
    @Test("A finger's touch ID changing mid-hold is still one click")
    func idChangesMidHold() {
        let p = Performer(rig: TestRig())
        p.streamFeed([8, 40, 70, 70, 70], id: 1)
        p.streamFeed([70, 70, 70, 40, 8], id: 2)
        p.lift()
        clean(p)
        withKnownIssue("BUG: a mid-press touch-ID change releases and re-presses — one press becomes a double-click") {
            #expect(p.clicks.count == 1, "\(p.report())")
        }
    }

    @Test("A finger's touch ID changing mid-drag is still one drag")
    func idChangesMidDrag() {
        let p = Performer(rig: TestRig())
        p.streamFeed([8, 40, 70, 70])
        p.slide(finger: 1, from: (0.5, 0.5), by: (0.05, 0), frames: 5, pressure: { _ in 70 })
        p.slide(finger: 2, from: (0.55, 0.5), by: (0.05, 0), frames: 5, pressure: { _ in 70 })
        p.streamFeed([70, 40, 3], id: 2, x: 0.6)
        p.lift()
        clean(p)
        withKnownIssue("BUG: a mid-drag touch-ID change drops the drag and starts a new press") {
            #expect(p.clicks.count == 1, "\(p.report())")
            #expect(abs((p.clicks.first?.travel ?? 0) - 100) < 0.5, "\(p.report())")
        }
    }

    @Test("A touch ID changing while the finger only hovers, then a click: exactly one click")
    func idChangesWhileHovering() {
        let p = Performer(rig: TestRig())
        p.streamFeed([12, 12, 12], id: 1)
        p.streamFeed(light, id: 2)
        p.lift()
        clean(p)
        #expect(p.clicks.map(\.clickState) == [1], "\(p.report())")
    }

    @Test("Thumb resting: the index's touch ID changing mid-hold is still one click")
    func idChangesMidHoldWithThumb() {
        let p = Performer(rig: TestRig())
        p.streamThumbRests()
        p.streamFeed([8, 40, 70, 70, 70], id: 1, others: [thumb])
        p.streamFeed([70, 70, 70, 70, 40, 8], id: 2, others: [thumb])
        p.frame([thumb])
        p.lift()
        clean(p)
        withKnownIssue("BUG: with a thumb resting, a mid-press touch-ID change releases and re-presses") {
            #expect(p.clicks.count == 1, "\(p.report())")
        }
    }

    /// The contact drops out of a single frame (an empty frame) while
    /// the finger is pressing at 70 — no finger lifts and re-presses
    /// within 8 ms.
    @Test("The only finger vanishing for one frame mid-hold is still one click")
    func dropoutMidHold() {
        let p = Performer(rig: TestRig())
        p.streamFeed([8, 40, 70, 70, 70])
        p.lift()
        p.streamFeed([70, 70, 70, 40, 8])
        p.lift()
        clean(p)
        withKnownIssue("BUG: a one-frame touch dropout ends the press — a held click becomes a double-click (state 2)") {
            #expect(p.clicks.count == 1, "\(p.report())")
        }
    }

    @Test("The only finger vanishing for one frame mid-drag is still one drag")
    func dropoutMidDrag() {
        let p = Performer(rig: TestRig())
        p.streamFeed([8, 40, 70, 70])
        p.slide(finger: 1, from: (0.5, 0.5), by: (0.05, 0), frames: 5, pressure: { _ in 70 })
        p.lift()
        p.slide(finger: 1, from: (0.55, 0.5), by: (0.05, 0), frames: 5, pressure: { _ in 70 })
        p.streamFeed([70, 40, 3], x: 0.6)
        p.lift()
        clean(p)
        withKnownIssue("BUG: a one-frame touch dropout drops a single-finger drag and re-presses mid-way") {
            #expect(p.clicks.count == 1, "\(p.report())")
            #expect(abs((p.clicks.first?.travel ?? 0) - 100) < 0.5, "\(p.report())")
        }
    }

    @Test("A hovering finger that flickers out and back never clicks; its click afterwards is state 1")
    func dropoutWhileHovering() {
        let p = Performer(rig: TestRig())
        for _ in 0 ..< 4 {
            p.streamFeed([12, 12])
            p.lift()
        }
        #expect(p.clicks.isEmpty, "\(p.report())")
        p.streamFeed([12] + light)
        p.lift()
        clean(p)
        #expect(p.clicks.map(\.clickState) == [1], "\(p.report())")
    }

    @Test("A dropout between the two presses of a rapid double-click keeps the chain")
    func dropoutBetweenDoubleClickPresses() {
        let p = Performer(rig: TestRig())
        p.streamFeed(Press.quick().curve)
        p.lift() // flicker: the finger never left
        p.streamFeed(Press.quick().curve)
        p.lift()
        clean(p)
        #expect(p.clicks.map(\.clickState) == [1, 2], "\(p.report())")
    }

    /// The resting thumb drops out for a frame around the moment the
    /// index lands. When it reappears the engine sees it as having
    /// just landed — together with the index — and the index's light
    /// click reads as a two-finger tap: locked, no click.
    @Test("A resting thumb flickering near the index's landing must not kill the click",
          arguments: [-2, 0, 6])
    func thumbFlickerNearIndexLanding(offsetFrames: Int) {
        let p = Performer(rig: TestRig())
        p.streamThumbRests()
        let index = [8, 8, 8, 8, 8, 8, 8, 8] + light
        let flickerAt = 2 + offsetFrames // frame index where the thumb is missing
        for k in -2 ..< index.count {
            let thumbHere = k == flickerAt - 2 ? [] : [thumb]
            p.frame(thumbHere + (k >= 0 ? [f(1, index[k])] : []), pointer: 1)
        }
        p.frame([thumb])
        p.lift()
        clean(p)
        withKnownIssue("BUG: a resting thumb that flickers out re-'lands' — the index's click is misread as a multi-finger tap") {
            #expect(p.clicks.count == 1, "\(p.report())")
        }
    }

    @Test("A resting thumb flickering out while the index holds a click changes nothing")
    func thumbFlickerMidHold() {
        let p = Performer(rig: TestRig())
        p.streamThumbRests()
        p.streamFeed([8, 40, 70, 70, 70, 70], others: [thumb])
        p.streamFeed([70])
        p.streamFeed([70, 70, 70, 40, 8], others: [thumb])
        p.frame([thumb])
        p.lift()
        clean(p)
        #expect(p.clicks.count == 1, "\(p.report())")
    }

    /// A light ghost contact elsewhere on the pad for one frame.
    @Test("A one-frame light ghost contact mid-hold neither ends nor repeats the click")
    func lightGhostMidHold() {
        let p = Performer(rig: TestRig())
        p.streamFeed([8, 40, 70, 70])
        p.streamFeed([70], others: [f(30, 5, x: 0.8, y: 0.2)])
        p.streamFeed([70, 70, 70])
        let beforeRelease = p.rig.clock.time
        p.streamFeed([40, 8])
        p.lift()
        clean(p)
        #expect(p.clicks.count == 1, "\(p.report())")
        #expect((p.clicks.first?.upAt ?? 0) >= beforeRelease, "\(p.report())")
    }

    @Test("A one-frame ghost contact in the index's landing frame doesn't stop its click")
    func ghostAtLanding() {
        let p = Performer(rig: TestRig())
        p.streamFeed([8], others: [f(30, 5, x: 0.8, y: 0.2)])
        p.streamFeed(Array(light.dropFirst()))
        p.lift()
        clean(p)
        #expect(p.clicks.count == 1, "\(p.report())")
    }

    /// Whether a single-frame second contact AT the threshold should
    /// count as a chord is open (see the report); whatever it does,
    /// the button must not be stranded and nothing may click twice.
    @Test("A one-frame heavy ghost contact mid-hold never strands the button")
    func heavyGhostMidHold() {
        let p = Performer(rig: TestRig())
        p.streamFeed([8, 40, 70, 70])
        p.frame([f(1, 70), f(30, 60, x: 0.8, y: 0.2)], pointer: 1, native: .none)
        p.streamFeed([70, 70, 40, 8])
        p.lift()
        clean(p)
        #expect(p.clicks.count <= 1, "\(p.report())")
    }

    @Test("A one-frame third contact mid-scroll never clicks")
    func ghostMidScroll() {
        let p = Performer(rig: TestRig())
        for i in 0 ..< 16 {
            let y = 0.4 + 0.015 * Double(i)
            let ghost = i == 7 ? [f(30, 60, x: 0.8, y: 0.2)] : []
            p.frame([f(1, 18, x: 0.45, y: y), f(2, 20, x: 0.55, y: y)] + ghost, pointer: nil, native: .none)
        }
        p.lift()
        clean(p)
        #expect(p.clicks.isEmpty, "\(p.report())")
    }

    /// Two contacts with the same ID in one frame — a driver bug the
    /// engine must survive (the Performer can't model it: it keys
    /// contacts by ID, so this drives the rig directly).
    @Test("Two contacts sharing one ID in a frame: no crash, at most one click, released on lift")
    func duplicateIDInOneFrame() {
        let rig = TestRig()
        for p in light {
            rig.frame(rig.touch(1, p), rig.touch(1, 10, x: 0.7))
            rig.advance(0.008)
        }
        rig.liftAll()
        let problems = Invariants.check(rig.output.events, doubleClickInterval: 0.5, settled: true)
        #expect(problems.isEmpty, "\(problems)")
        #expect(clickRecords(rig.output.events).count <= 1)
        #expect(!rig.engine.buttonDown && !rig.engine.isLocked)
    }

    @Test("Touch IDs at the edges of Int32 behave like any other", arguments: [Int32(0), -1, .max, .min])
    func extremeIDs(id: Int32) {
        let p = Performer(rig: TestRig())
        p.streamThumbRests()
        p.streamFeed(light, id: id, others: [thumb])
        p.frame([thumb])
        p.lift()
        p.wait(0.6)
        p.streamFeed(light, id: id)
        p.lift()
        clean(p)
        #expect(p.clicks.map(\.clickState) == [1, 1], "\(p.report())")
    }

    @Test("Thumb resting: an ID handed to a new finger within one frame is two clicks, not a drag")
    func idReusedWithinOneFrameWithThumb() {
        let p = Performer(rig: TestRig())
        p.streamThumbRests()
        p.streamFeed([8, 40, 70, 70, 70, 70], x: 0.3, others: [thumb])
        p.streamFeed([8, 40, 70, 70, 70, 70, 40, 8], x: 0.7, others: [thumb])
        p.frame([thumb])
        p.lift()
        clean(p)
        #expect(p.clicks.count == 2, "\(p.report())")
        #expect(p.clicks.allSatisfy { !$0.isDrag }, "\(p.report())")
    }
}

// MARK: - More contacts than fingers

@MainActor
@Suite("Stream: more than five contacts")
struct StreamManyContactsTests {
    private static func hand(_ n: Int, pressure: (Int) -> Double) -> [Contact] {
        (0 ..< n).map { k in f(Int32(k + 1), pressure(k), x: 0.05 + 0.9 * Double(k % 8) / 7, y: k < 8 ? 0.4 : 0.7) }
    }

    @Test("Many contacts resting (two hands, a sleeve) never click; the next click is clean", arguments: [6, 10, 16])
    func manyRestingContacts(count: Int) {
        let p = Performer(rig: TestRig())
        for i in 0 ..< 40 { p.frame(Self.hand(count) { 15 + 3 * sin(Double(i + $0)) }, pointer: nil) }
        p.lift()
        #expect(p.clicks.isEmpty, "\(p.report())")
        p.wait(0.6)
        p.streamFeed(light)
        p.lift()
        clean(p)
        #expect(p.clicks.count == 1, "\(p.report())")
    }

    @Test("A five-finger pinch (Launchpad) under moderate load never clicks")
    func fiveFingerPinch() {
        let p = Performer(rig: TestRig())
        for i in 0 ... 20 {
            let s = 1 - 0.6 * Double(i) / 20
            p.frame((0 ..< 5).map { k in
                let a = Double(k) * 2 * .pi / 5
                return f(Int32(k + 1), 30, x: 0.5 + 0.2 * s * cos(a), y: 0.5 + 0.2 * s * sin(a))
            }, pointer: nil, native: .none)
        }
        p.lift()
        clean(p)
        #expect(p.clicks.isEmpty, "\(p.report())")
    }

    @Test("Four fingers resting, a fifth presses and holds: one click")
    func fourRestingFifthPresses() {
        let p = Performer(rig: TestRig())
        let resting = Self.hand(4) { _ in 14 }
        p.streamHold(resting, frames: 38)
        p.streamFeed([8, 30, 50, 70, 70, 70, 70, 70, 70, 40, 8], id: 7, x: 0.5, y: 0.2, others: resting)
        p.streamHold(resting, frames: 2)
        p.lift()
        clean(p)
        #expect(p.clicks.count == 1, "\(p.report())")
    }

    @Test("A whole hand slapping down with one finger heavy never clicks")
    func handSlap() {
        let p = Performer(rig: TestRig())
        for _ in 0 ..< 8 { p.frame(Self.hand(10) { $0 == 3 ? 70 : 20 }, pointer: nil, native: .none) }
        p.lift()
        clean(p)
        #expect(p.clicks.isEmpty, "\(p.report())")
    }
}

// MARK: - Contact sizes

@MainActor
@Suite("Stream: contact sizes at the extremes")
struct StreamContactSizeTests {
    /// 0: a device/driver that reports no ellipse; 1.5: a fingertip
    /// edge or a child's finger; 18: a large thumb; 19.99: the last
    /// size that is still a finger.
    @Test("A light click by a contact of any finger size clicks once", arguments: [0.0, 1.5, 18, 19.99])
    func fingerSizes(major: Double) {
        let p = Performer(rig: TestRig())
        p.streamFeed(light, major: major)
        p.lift()
        clean(p)
        #expect(p.clicks.count == 1, "\(p.report())")
    }

    @Test("A contact exactly palm-sized (20 mm) bearing down alone never clicks")
    func exactlyPalmSized() {
        let p = Performer(rig: TestRig())
        p.streamFeed([20, 60, 90, 90, 90, 90, 60, 20], major: 20, native: .none)
        p.lift()
        clean(p)
        #expect(p.clicks.isEmpty, "\(p.report())")
    }

    @Test("The pressing finger's size reading turning NaN mid-press keeps the one click")
    func sizeTurnsNaNMidPress() {
        let p = Performer(rig: TestRig())
        p.streamFeed([8, 40, 70, 70])
        p.streamFeed([70, 70, 70, 40, 8], major: .nan)
        p.lift()
        clean(p)
        #expect(p.clicks.count == 1, "\(p.report())")
    }

    @Test("A contact whose size is NaN from the start never sticks the button")
    func sizeNaNFromStart() {
        let p = Performer(rig: TestRig())
        p.streamFeed(light, major: .nan, native: .none)
        p.lift()
        clean(p)
        #expect(p.clicks.count <= 1, "\(p.report())")
    }
}

// MARK: - Pressure values

@MainActor
@Suite("Stream: pressure noise, plateaus and impossible values")
struct StreamPressureTests {
    /// A dropout reported as an exact 0 (not NaN/negative, which
    /// RobustGlitchTests covers) for one frame of a held click.
    @Test("One frame reading exactly 0 mid-hold must not split the click")
    func zeroReadingMidHold() {
        let p = Performer(rig: TestRig())
        p.streamFeed([8, 40, 70, 70, 70])
        p.streamFeed([0], native: .none)
        p.streamFeed([70, 70, 40, 8])
        p.lift()
        clean(p)
        withKnownIssue("BUG (low): one 0 reading reads as a release — a held click becomes a double-click") {
            #expect(p.clicks.count == 1, "\(p.report())")
        }
    }

    @Test("A resting thumb reading NaN throughout doesn't disturb the index's click")
    func nanThumb() {
        let p = Performer(rig: TestRig())
        let bad = f(9, .nan, x: 0.4, y: 0.85, major: 13)
        p.streamHold([bad], frames: 38)
        p.streamFeed(light, others: [bad])
        p.frame([bad])
        p.lift()
        clean(p)
        #expect(p.clicks.count == 1, "\(p.report())")
    }

    /// The resting thumb's reading spikes to +inf for one frame while
    /// the index holds a click: not a finger pressing (no real press
    /// is one frame tall), so the click should simply continue.
    @Test("A resting thumb's one-frame +inf reading doesn't end the index's held click")
    func infiniteThumbSpikeMidHold() {
        let p = Performer(rig: TestRig())
        p.streamThumbRests()
        p.streamFeed([8, 40, 70, 70, 70, 70], others: [thumb])
        p.frame([f(9, .infinity, x: 0.4, y: 0.85, major: 13), f(1, 70)], pointer: 1, native: .none)
        p.streamFeed([70, 70, 70, 40, 8], others: [thumb])
        p.frame([thumb])
        p.lift()
        clean(p)
        #expect(p.clicks.count == 1, "\(p.report())")
        withKnownIssue("BUG (low): a one-frame non-finite reading on a resting thumb is read as a chord — the held click is cut short and input locks") {
            #expect((p.clicks.first?.duration ?? 0) > 0.06, "\(p.report())")
        }
    }

    @Test("A finger whose every reading is NaN never clicks or sticks")
    func allNaN() {
        let p = Performer(rig: TestRig())
        p.streamFeed(Array(repeating: .nan, count: 12), native: .none)
        p.lift()
        clean(p)
        #expect(p.clicks.isEmpty, "\(p.report())")
    }

    @Test("A sustained absurdly large reading is one click, released when it eases",
          arguments: [1e9, Double.greatestFiniteMagnitude])
    func hugeSustained(peak: Double) {
        let p = Performer(rig: TestRig())
        p.streamFeed([8, peak, peak, peak, peak, 40, 8], native: .none)
        let end = p.rig.clock.time
        p.lift()
        clean(p)
        #expect(p.clicks.count == 1, "\(p.report())")
        #expect((p.clicks.first?.upAt ?? .infinity) < end, "\(p.report())")
    }

    /// Hold at 70 with seeded random noise of ±amplitude. Anything
    /// that stays above the 35 release line is one click.
    @Test("Noise on the hold that stays above the release line is one click", arguments: [10.0, 19])
    func noisyHold(amplitude: Double) {
        let p = Performer(rig: TestRig())
        var rng = SeededRNG(seed: UInt64(amplitude))
        p.streamFeed([8, 40] + (0 ..< 30).map { _ in 70 + Double.random(in: -amplitude ... amplitude, using: &rng) } + [30, 8])
        p.lift()
        clean(p)
        #expect(p.clicks.count == 1, "\(p.report())")
    }

    nonisolated static let plateaus: [(name: String, values: [Double], clicks: Int)] = [
        ("exactly at the threshold", Array(repeating: 50, count: 20), 1),
        ("a hair under the threshold", Array(repeating: 49.99, count: 20), 0),
        ("±2.5 around the threshold", (0 ..< 20).map { $0 % 2 == 0 ? 52.5 : 47.5 }, 1),
        ("swinging 36…64, inside the hysteresis band", (0 ..< 20).map { $0 % 2 == 0 ? 64 : 36 }, 1),
    ]

    @Test("A press that plateaus at the threshold clicks exactly as often as it crosses both lines",
          arguments: plateaus)
    func plateauAtThreshold(plateau: (name: String, values: [Double], clicks: Int)) {
        let p = Performer(rig: TestRig())
        p.streamFeed([8, 30] + plateau.values + [30, 8], native: .none)
        p.lift()
        clean(p)
        #expect(p.clicks.count == plateau.clicks, "\(plateau.name)\n\(p.report())")
    }

    @Test("A noisy ramp that crosses the threshold several times on the way up is one click")
    func noisyRampSingle() {
        let p = Performer(rig: TestRig())
        p.streamFeed([8, 30, 45, 52, 47, 55, 49, 60, 70, 70, 70, 40, 8])
        p.lift()
        clean(p)
        #expect(p.clicks.count == 1, "\(p.report())")
    }

    @Test("Thumb resting: a noisy ramp that crosses the threshold several times is one click")
    func noisyRampWithThumb() {
        let p = Performer(rig: TestRig())
        p.streamThumbRests()
        p.streamFeed([8, 30, 45, 52, 47, 55, 49, 60, 70, 70, 70, 70, 40, 8], others: [thumb])
        p.frame([thumb])
        p.lift()
        clean(p)
        #expect(p.clicks.count == 1, "\(p.report())")
    }

    @Test("A noisy release that wobbles across the 70% line is one click")
    func noisyRelease() {
        let p = Performer(rig: TestRig())
        p.streamFeed([8, 40, 70, 70, 70, 40, 34, 37, 33, 36, 30, 38, 20, 8])
        p.lift()
        clean(p)
        #expect(p.clicks.count == 1, "\(p.report())")
    }

    /// The engine expects resting fingers to wobble by up to ~8 units;
    /// a thumb wobbling that much must not make the index's light
    /// click look like a two-finger press, at the lightest preset or
    /// the default.
    @Test("A resting thumb wobbling ±4 doesn't turn the index's click into a two-finger lock",
          arguments: [30.0, 50])
    func wobblingThumb(threshold: Double) {
        let p = Performer(rig: TestRig(threshold: threshold))
        let base = threshold / 2 - 3
        func wobbly(_ i: Int) -> Contact { f(9, base + 4 * sin(Double(i) * 1.3), x: 0.4, y: 0.85, major: 13) }
        for i in 0 ..< 38 { p.frame([wobbly(i)]) }
        let curve = Press(peak: threshold * 1.4, holdFrames: 6).curve
        for (k, v) in curve.enumerated() { p.frame([wobbly(38 + k), f(1, v)], pointer: 1) }
        p.frame([wobbly(60)])
        p.lift()
        clean(p)
        #expect(p.clicks.count == 1, "\(p.report())")
    }
}

// MARK: - Positions

@MainActor
@Suite("Stream: positions at the edges, out of range, trembling and creeping")
struct StreamPositionTests {
    /// Hand tremor while holding a click: the cursor wanders up to
    /// `amplitude` px around where it clicked. Under 5 px it's a
    /// click, never a drag.
    @Test("Tremor under 5 px while holding a click is a click, not a drag", arguments: ["circle 3 px", "circle 4.5 px", "random ±3 px"])
    func tremor(kind: String) {
        let p = Performer(rig: TestRig())
        var rng = SeededRNG(seed: 5)
        p.streamFeed([8, 40, 70, 70])
        for k in 0 ..< 40 {
            let (dx, dy): (Double, Double) = switch kind {
            case "circle 3 px": (3 * cos(Double(k)), 3 * sin(Double(k)))
            case "circle 4.5 px": (4.5 * cos(Double(k) * 0.7), 4.5 * sin(Double(k) * 0.7))
            default: (Double.random(in: -3 ... 3, using: &rng), Double.random(in: -3 ... 3, using: &rng))
            }
            p.streamFeed([70], x: 0.5 + dx / 1000, y: 0.5 + dy / 1000)
        }
        p.streamFeed([70, 40, 8])
        p.lift()
        clean(p)
        #expect(p.clicks.count == 1, "\(p.report())")
        #expect(p.clicks.first?.isDrag == false, "\(p.report())")
        #expect(!p.engine.dragLatched)
    }

    @Test("Thumb and index both trembling while the index clicks: a click, not a gesture")
    func tremorWithTremblingThumb() {
        let p = Performer(rig: TestRig())
        var rng = SeededRNG(seed: 9)
        func jitter() -> Double { Double.random(in: -0.003 ... 0.003, using: &rng) }
        for _ in 0 ..< 38 { p.frame([f(9, 12, x: 0.4 + jitter(), y: 0.85 + jitter(), major: 13)]) }
        for v in light + [8, 8] {
            p.frame([f(9, 12, x: 0.4 + jitter(), y: 0.85 + jitter(), major: 13), f(1, v, x: 0.5 + jitter() / 2, y: 0.5)], pointer: 1)
        }
        #expect(!p.engine.gestureMoved)
        p.lift()
        clean(p)
        #expect(p.clicks.count == 1, "\(p.report())")
    }

    @Test("Creeping 3 px over half a second while holding is a click")
    func slowCreepClick() {
        let p = Performer(rig: TestRig())
        p.streamFeed([8, 40, 70])
        for k in 0 ... 60 { p.streamFeed([70], x: 0.5 + 0.003 * Double(k) / 60) }
        p.streamFeed([40, 8], x: 0.503)
        p.lift()
        clean(p)
        #expect(p.clicks.count == 1 && p.clicks.first?.isDrag == false, "\(p.report())")
    }

    /// 30 px over a second is a (slow) drag; once latched, a pressure
    /// dip to 30 (under the 70% line) must not drop it.
    @Test("Creeping 30 px over a second while holding is one latched drag")
    func slowCreepDrag() {
        let p = Performer(rig: TestRig())
        p.streamFeed([8, 40, 70])
        for k in 0 ... 120 {
            let t = Double(k) / 120
            p.streamFeed([t > 0.6 && t < 0.8 ? 30 : 70], x: 0.5 + 0.03 * t)
        }
        p.streamFeed([40, 3], x: 0.53)
        p.lift()
        clean(p)
        #expect(p.clicks.count == 1, "\(p.report())")
        #expect(abs((p.clicks.first?.travel ?? 0) - 30) < 0.5, "\(p.report())")
    }

    /// The index points for two seconds while the resting thumb rolls
    /// ~2.5 mm (0.025) as the hand shifts — natural over that time.
    /// The gate's anchor travel has no time limit, so a thumb that
    /// drifts slowly counts as a second "moving finger": the posture
    /// is classified as a scroll and the light click is lost.
    @Test("A resting thumb drifting slowly while the index points doesn't kill the next click")
    func thumbDriftWhilePointing() {
        let p = Performer(rig: TestRig())
        p.streamThumbRests()
        for k in 0 ... 240 {
            let t = Double(k) / 240
            p.frame([f(9, 12, x: 0.4 + 0.025 * t, y: 0.85, major: 13), f(1, 15, x: 0.5 + 0.1 * t)], pointer: 1)
        }
        let drifted = f(9, 12, x: 0.425, y: 0.85, major: 13)
        p.streamFeed([15, 15] + Press(peak: 70, holdFrames: 6).curve, x: 0.6, others: [drifted])
        p.frame([drifted])
        p.lift()
        clean(p)
        withKnownIssue("BUG: a resting thumb's slow drift (≥ 2 mm over seconds) plus pointing reads as a two-finger scroll — light clicks die") {
            #expect(p.clicks.count == 1, "\(p.report())")
        }
    }

    @Test("A resting thumb drifting while the index stays put: the click works")
    func thumbDriftIndexStill() {
        let p = Performer(rig: TestRig())
        p.streamThumbRests()
        for k in 0 ... 240 {
            p.frame([f(9, 12, x: 0.4 + 0.025 * Double(k) / 240, y: 0.85, major: 13), f(1, 15)], pointer: 1)
        }
        let drifted = f(9, 12, x: 0.425, y: 0.85, major: 13)
        p.streamFeed(Press(peak: 70, holdFrames: 6).curve, others: [drifted])
        p.frame([drifted])
        p.lift()
        clean(p)
        #expect(p.clicks.count == 1, "\(p.report())")
    }

    /// One bad position sample on the resting thumb (it jumps across
    /// the pad for a frame and back) after the index has pointed.
    @Test("A one-frame position glitch on the resting thumb doesn't kill the next click")
    func thumbPositionGlitch() {
        let p = Performer(rig: TestRig())
        p.streamThumbRests()
        p.slide(finger: 1, from: (0.5, 0.5), by: (0.1, 0), frames: 20, pressure: { _ in 15 }, others: [thumb])
        p.frame([f(9, 12, x: 0.9, y: 0.1, major: 13), f(1, 15, x: 0.6)], pointer: 1)
        p.streamFeed([15, 15] + Press(peak: 70, holdFrames: 6).curve, x: 0.6, others: [thumb])
        p.frame([thumb])
        p.lift()
        clean(p)
        withKnownIssue("BUG: one glitched thumb position trips the velocity trigger — after pointing, light clicks die until the thumb lifts") {
            #expect(p.clicks.count == 1, "\(p.report())")
        }
    }

    @Test("Thumb in one corner, index clicking in the opposite corner")
    func oppositeCorners() {
        let p = Performer(rig: TestRig())
        let corner = f(9, 12, x: 0, y: 1, major: 13)
        p.streamHold([corner], frames: 38)
        p.streamFeed(Press(peak: 70, holdFrames: 6).curve, x: 1, y: 0, others: [corner])
        p.frame([corner])
        p.lift()
        clean(p)
        #expect(p.clicks.count == 1, "\(p.report())")
    }

    @Test("Contacts reported just outside 0…1 (thumb hanging off the edge) still click")
    func outOfRangePositions() {
        let p = Performer(rig: TestRig())
        let offEdge = f(9, 12, x: -0.05, y: 1.08, major: 13)
        p.streamHold([offEdge], frames: 38)
        p.streamFeed(Press(peak: 70, holdFrames: 6).curve, x: 1.03, y: -0.02, others: [offEdge])
        p.frame([offEdge])
        p.lift()
        clean(p)
        #expect(p.clicks.count == 1, "\(p.report())")
    }

    @Test("A resting thumb with a NaN position: the index still points and clicks")
    func nanThumbPosition() {
        let p = Performer(rig: TestRig())
        let lost = f(9, 12, x: .nan, y: .nan, major: 13)
        p.streamHold([lost], frames: 38)
        p.slide(finger: 1, from: (0.5, 0.5), by: (0.1, 0), frames: 20, pressure: { _ in 15 }, others: [lost])
        p.streamFeed(Press(peak: 70, holdFrames: 6).curve, x: 0.6, others: [lost])
        p.frame([lost])
        p.lift()
        clean(p)
        #expect(p.clicks.count == 1, "\(p.report())")
    }

    @Test("A single finger reporting a non-finite position still clicks once")
    func nonFinitePositionSingleFinger() {
        let p = Performer(rig: TestRig())
        for v in light { p.frame([f(1, v, x: .infinity, y: .nan)], pointer: nil) }
        p.lift()
        clean(p)
        #expect(p.clicks.count == 1, "\(p.report())")
    }
}
