import Foundation
import Testing
@testable import LightClickCore

// Shrunk reproducers of property failures (PropertyTests.swift). Each
// asserts the behaviour a Mac user expects; wrong behaviour today is
// inside `withKnownIssue("BUG: …")`, next to a control that passes.

@MainActor
@Suite("Property reproducers")
struct PropertyReproducerTests {
    /// Found by the resting-thumb property on random gestures: a fast
    /// double-click made of two jabs (macOS's own click wins the race
    /// on each) with a thumb resting. The first jab's click is credited
    /// to the thumb — the finger the engine was watching when the
    /// native press arrived — so when the jabbing finger lifts it is
    /// remembered as a tap that did NOT click. The second jab's native
    /// press then looks like macOS's pending tap click: it passes
    /// through to apps and blocks our click — no second click of ours,
    /// no vibration, no click count 2 from the engine.
    @Test func doubleJabWithRestingThumb() {
        let thumb = Contact(id: 9, x: 0.85, y: 0.88, pressure: 6, major: 13)
        func doubleJab(thumb: Contact?) -> Performer {
            let p = Performer(rig: TestRig(threshold: 50))
            let rest = thumb.map { [$0] } ?? []
            for _ in 0 ..< (thumb == nil ? 0 : 36) { p.frame(rest) }
            for k in 0 ..< 2 {
                if k == 1 {
                    if thumb == nil { p.wait(0.08) } else { for _ in 0 ..< 10 { p.frame(rest) } }
                }
                // Lands at 8, macOS's click fires, then the frame at 129.
                p.frame(rest + [Contact(id: 1, x: 0.5, y: 0.5, pressure: 8)], pointer: 1)
                p.frame(rest + [Contact(id: 1, x: 0.5, y: 0.5, pressure: 129)], pointer: 1, nativeFirst: true)
                for _ in 0 ..< 6 { p.frame(rest + [Contact(id: 1, x: 0.5, y: 0.5, pressure: 129)], pointer: 1) }
                p.frame(rest + [Contact(id: 1, x: 0.5, y: 0.5, pressure: 8)], pointer: 1)
                p.frame(rest)
            }
            p.lift()
            return p
        }
        let alone = doubleJab(thumb: nil)
        #expect(alone.violations().isEmpty, "\(alone.report())")
        #expect(alone.clicks.map(\.clickState) == [1, 2], "control: without the thumb it is a double-click\n\(alone.report())")
        #expect(alone.leakedNativePresses == 0)

        let rested = doubleJab(thumb: thumb)
        #expect(rested.violations().isEmpty, "\(rested.report())")
        withKnownIssue("BUG: a jab beside a resting thumb is credited to the thumb; the next jab within 0.5 s passes as macOS's tap click and gets no click of ours") {
            #expect(rested.clicks.map(\.clickState) == [1, 2], "\(rested.report())")
            #expect(rested.leakedNativePresses == 0, "macOS's own press reached apps\n\(rested.report())")
            #expect(rested.events.filter { if case .haptic = $0 { true } else { false } }.count == 4, "both jabs vibrate")
        }
    }

    /// Found by the random-session property with lost tap-click ups:
    /// macOS's tap click passes through (correct), but its mouse-up
    /// never reaches the event tap. Long after, a firm press: the
    /// engine clicks and swallows macOS's own press — then releases in
    /// the frame just before macOS's release, and macOS's up is passed
    /// through as if it belonged to the long-gone tap click. Apps get
    /// a mouse-up with no mouse-down. Without the lost up, the same
    /// press is clean.
    @Test(arguments: [(threshold: 80.0, releaseFrames: 12), (threshold: 30.0, releaseFrames: 1)])
    func lostTapClickUpLeaksALaterUp(_ c: (threshold: Double, releaseFrames: Int)) {
        func session(loseUp: Bool) -> Performer {
            let p = Performer(rig: TestRig(threshold: c.threshold))
            for pressure in [4.0, 9, 12, 10, 8] { p.frame([Contact(id: 1, x: 0.5, y: 0.5, pressure: pressure)], pointer: 1, native: .none) }
            p.lift()
            p.wait(0.2)
            #expect(!p.rig.nativeDown(), "macOS's tap click passes")
            if !loseUp {
                p.wait(0.005)
                #expect(!p.rig.nativeUp())
            }
            p.wait(1.0)
            for pressure in Press(peak: 130, rampFrames: 4, holdFrames: 6, releaseFrames: c.releaseFrames).curve {
                p.frame([Contact(id: 1, x: 0.5, y: 0.5, pressure: pressure)], pointer: 1)
            }
            p.lift()
            return p
        }
        let clean = session(loseUp: false)
        #expect(clean.violations().isEmpty, "control: \(clean.report())")
        #expect(clean.clicks.count == 1)

        let lost = session(loseUp: true)
        #expect(lost.clicks.count == 1, "\(lost.report())")
        withKnownIssue("BUG: after a tap click whose up was lost, a later swallowed native press has its up passed through") {
            #expect(lost.violations().isEmpty, "\(lost.report())")
        }
    }
}
