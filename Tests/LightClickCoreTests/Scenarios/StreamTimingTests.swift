import Foundation
import Testing
@testable import LightClickCore

// Everyday gestures fed through imperfect touch streams: frame rates
// other than the rig's 120 Hz, jittered and irregular intervals,
// dropped and duplicated frames, frames delivered in bursts with the
// same timestamp, and contacts listed in a different order each frame.
//
// Gestures here are written in continuous time (seconds), not frames,
// and then sampled by a stream schedule — so the same physical hand
// motion is replayed at 60 Hz, 90 Hz, with drops, etc. Anything that
// changes between schedules is the engine depending on the stream
// rather than on the hand.
//
// Wrong behaviour is asserted the way it should be inside
// `withKnownIssue("BUG: …")` (see Scenarios/README.md).

// MARK: - Continuous-time gestures

/// One finger's pressure over time: lands at `land`, settles, ramps to
/// `peak` over `rise`, holds, eases back over `fall`, settles, lifts.
private struct Envelope {
    var start: Double
    var rise = 0.03
    var hold = 0.05
    var fall = 0.03
    var peak = 70.0
    var land = 8.0
    var settle = 0.01

    var end: Double { start + settle + rise + hold + fall + settle }

    /// Pressure at `t`, or nil when the finger is not on the glass.
    func at(_ t: Double) -> Double? {
        guard t >= start, t <= end else { return nil }
        var u = t - start - settle
        if u <= 0 { return land }
        if u < rise { return land + (peak - land) * u / rise }
        u -= rise
        if u <= hold { return peak }
        u -= hold
        if u < fall { return peak + (land - peak) * u / fall }
        return land
    }
}

private func clamp01(_ v: Double) -> Double { min(1, max(0, v)) }

/// A gesture as a function of time, plus what it must produce.
private struct Script {
    enum Outcome { case none, clicks([Int]), drag(travel: Double) }
    var duration: Double
    var outcome: Outcome
    var pointer: Int32?
    var native: NativeButton = .auto
    /// Deliver macOS's native press before the first frame that crosses
    /// the native threshold (a fast jab winning the race).
    var jab = false
    var hand: (Double) -> [Contact]
}

private func finger(_ id: Int32, _ pressure: Double?, x: Double = 0.5, y: Double = 0.5, major: Double = 10) -> [Contact] {
    pressure.map { [Contact(id: id, x: x, y: y, pressure: $0, major: major)] } ?? []
}

private let thumb = Contact(id: 9, x: 0.4, y: 0.85, pressure: 12, major: 13)

private func clickScript(_ envelopes: [Envelope], states: [Int], jab: Bool = false) -> Script {
    Script(duration: (envelopes.map(\.end).max() ?? 0) + 0.05, outcome: .clicks(states), pointer: 1, jab: jab) { t in
        envelopes.lazy.compactMap { finger(1, $0.at(t)).first }.first.map { [$0] } ?? []
    }
}

@MainActor private let scripts: [String: Script] = [
    "light click": clickScript([Envelope(start: 0)], states: [1]),
    "firm click (trips the native click)": clickScript([Envelope(start: 0, rise: 0.04, hold: 0.06, peak: 130)], states: [1]),
    "fast jab (native press first)": clickScript([Envelope(start: 0, rise: 0.008, hold: 0.03, fall: 0.01, peak: 150)],
                                                 states: [1], jab: true),
    "double click": clickScript([Envelope(start: 0), Envelope(start: 0.2)], states: [1, 2]),
    "triple click": clickScript([Envelope(start: 0), Envelope(start: 0.18), Envelope(start: 0.36)], states: [1, 2, 3]),
    // Press, hold, slide 0.1 (100 px) with the fingertip roll dipping
    // the pressure to 40 mid-slide, settle, release, lift.
    "drag": Script(duration: 0.45, outcome: .drag(travel: 100), pointer: 1) { t in
        guard t <= 0.40 else { return [] }
        let slide = clamp01((t - 0.10) / 0.20)
        let x = 0.5 + 0.1 * slide
        let p: Double = switch t {
        case ..<0.01: 8
        case ..<0.04: 8 + 62 * (t - 0.01) / 0.03
        case ..<0.10: 70
        case ..<0.30: 70 - 30 * sin(.pi * slide)
        case ..<0.36: 70
        case ..<0.39: 70 - 62 * (t - 0.36) / 0.03
        default: 8
        }
        return finger(1, p, x: x)
    },
    "two-finger scroll": Script(duration: 0.32, outcome: .none) { t in
        let y = 0.4 + 0.2 * clamp01((t - 0.03) / 0.22)
        return finger(1, t <= 0.27 ? 18 : nil, x: 0.45, y: y) + finger(2, t >= 0.012 && t <= 0.26 ? 20 : nil, x: 0.55, y: y)
    },
    "three-finger swipe": Script(duration: 0.32, outcome: .none) { t in
        let dx = 0.25 * clamp01((t - 0.03) / 0.2)
        return (0 ..< 3).flatMap { k -> [Contact] in
            let on = t >= Double(k) * 0.006 && t <= 0.26 - Double(k) * 0.006
            return finger(Int32(k + 1), on ? 20 + Double(k) * 2 : nil, x: 0.3 + 0.06 * Double(k) + dx, y: 0.5)
        }
    },
    // Thumb has rested 0.3 s; the index clicks lightly (holding the
    // threshold ~90 ms, well past the multi-touch dwell at any rate).
    "click with a resting thumb": Script(duration: 0.6, outcome: .clicks([1]), pointer: 1) { t in
        (t <= 0.55 ? [thumb] : []) + finger(1, Envelope(start: 0.3, hold: 0.09).at(t))
    },
    "two-finger secondary click": Script(duration: 0.2, outcome: .none, native: .none) { t in
        finger(1, Envelope(start: 0, rise: 0.04, hold: 0.06).at(t), x: 0.45)
            + finger(2, Envelope(start: 0.008, rise: 0.04, hold: 0.06).at(t), x: 0.55)
    },
    // Index has been pointing; the thumb lands and holds the click
    // while the index slides 0.1 (100 px); the thumb lets go.
    "thumb holds, index drags": Script(duration: 0.75, outcome: .drag(travel: 100), pointer: 1) { t in
        guard t <= 0.72 else { return [] }
        let x = 0.5 + 0.1 * clamp01((t - 0.42) / 0.2)
        let index = finger(1, 12, x: x, y: 0.45)
        let thumbP: Double? = switch t {
        case ..<0.3: nil
        case ..<0.34: 6 + 64 * (t - 0.3) / 0.04
        case ..<0.66: 70
        case ..<0.69: 70 - 64 * (t - 0.66) / 0.03
        case ...0.70: 6
        default: nil
        }
        return index + finger(2, thumbP, x: 0.45, y: 0.85, major: 13)
    },
    "click with a palm resting": Script(duration: 0.35, outcome: .clicks([1]), pointer: 1) { t in
        (t <= 0.3 ? [Contact(id: 20, x: 0.15, y: 0.85, pressure: 90, major: 28)] : []) + finger(1, Envelope(start: 0.1).at(t))
    },
]

// MARK: - Stream schedules

/// When each frame was sampled by the sensor (`sample`, drives the
/// hand) and when the engine processed it (`process`, its clock).
private typealias Frame = (sample: Double, process: Double)

private func uniform(_ hz: Double, _ duration: Double) -> [Frame] {
    stride(from: 0.0, through: duration, by: 1 / hz).map { ($0, $0) }
}

@MainActor private let schedules: [String: (Double) -> [Frame]] = [
    "60 Hz": { uniform(60, $0) },
    "90 Hz": { uniform(90, $0) },
    "240 Hz": { uniform(240, $0) },
    "120 Hz ± 3 ms jitter": { d in
        var rng = SeededRNG(seed: 7)
        return uniform(120, d).map { $0.sample + Double.random(in: -0.003 ... 0.003, using: &rng) }.sorted().map { ($0, $0) }
    },
    "irregular 4 ms / 12 ms": { d in
        var t = 0.0, k = 0, out: [Frame] = []
        while t <= d { out.append((t, t)); t += k % 2 == 0 ? 0.004 : 0.012; k += 1 }
        return out
    },
    "every third frame dropped": { d in uniform(120, d).enumerated().filter { $0.offset % 3 != 2 }.map(\.element) },
    "15% of frames dropped at random": { d in
        var rng = SeededRNG(seed: 11)
        return uniform(120, d).filter { _ in Double.random(in: 0 ..< 1, using: &rng) >= 0.15 }
    },
    "bursts of 3 frames, same timestamp": { d in
        let frames = uniform(120, d)
        return frames.enumerated().map { i, f in (f.sample, frames[min(frames.count - 1, i / 3 * 3 + 2)].process) }
    },
    "every frame delivered twice": { d in uniform(120, d).flatMap { [$0, $0] } },
]

// MARK: - Runner

@MainActor
private func perform(_ script: Script, frames: [Frame], threshold: Double = 50,
                     reorder: ([Contact], Int) -> [Contact] = { c, _ in c }) -> Performer {
    let rig = TestRig(threshold: threshold)
    let p = Performer(rig: rig)
    p.frameDT = 0
    let base = rig.clock.time
    var lastEmpty = true, jabbed = false
    for (k, f) in frames.enumerated() {
        let contacts = reorder(script.hand(f.sample), k)
        // The stream sends one empty frame when the glass clears, then
        // nothing until the next touch.
        if contacts.isEmpty, lastEmpty { continue }
        lastEmpty = contacts.isEmpty
        rig.clock.time = max(rig.clock.time, base + f.process)
        let jab = script.jab && !jabbed && (contacts.map(\.pressure).max() ?? 0) >= p.nativeThreshold
        if jab { jabbed = true }
        p.frame(contacts, pointer: script.pointer, native: script.native, nativeFirst: jab)
    }
    if !lastEmpty { p.lift() }
    return p
}

@MainActor
private func expectOutcome(_ p: Performer, _ outcome: Script.Outcome, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(p.violations().isEmpty, "\(p.report())", sourceLocation: sourceLocation)
    #expect(p.leakedNativePresses == 0, "\(p.report())", sourceLocation: sourceLocation)
    switch outcome {
    case .none:
        #expect(p.clicks.isEmpty, "\(p.report())", sourceLocation: sourceLocation)
    case let .clicks(states):
        #expect(p.clicks.map(\.clickState) == states, "\(p.report())", sourceLocation: sourceLocation)
        #expect(p.clicks.allSatisfy { !$0.isDrag }, "\(p.report())", sourceLocation: sourceLocation)
    case let .drag(travel):
        #expect(p.clicks.count == 1, "\(p.report())", sourceLocation: sourceLocation)
        #expect(p.clicks.first.map { abs($0.travel - travel) < 0.5 } == true, "\(p.report())", sourceLocation: sourceLocation)
    }
}

// MARK: - Every gesture × every stream

@MainActor
@Suite("Stream: everyday gestures at other frame rates, with drops, duplicates and bursts")
struct StreamFrameRateTests {
    nonisolated static let gestures = [
        "light click", "firm click (trips the native click)", "fast jab (native press first)", "double click",
        "triple click", "drag", "two-finger scroll", "three-finger swipe", "click with a resting thumb",
        "two-finger secondary click", "thumb holds, index drags",
    ]
    nonisolated static let streams = [
        "60 Hz", "90 Hz", "240 Hz", "120 Hz ± 3 ms jitter", "irregular 4 ms / 12 ms", "every third frame dropped",
        "15% of frames dropped at random", "bursts of 3 frames, same timestamp", "every frame delivered twice",
    ]

    @Test("The gesture produces the same clicks whatever the stream", arguments: gestures, streams)
    func gestureSurvivesStream(gesture: String, stream: String) throws {
        let script = try #require(scripts[gesture])
        let schedule = try #require(schedules[stream])
        let frames = schedule(script.duration)
        expectOutcome(perform(script, frames: frames), script.outcome)
    }
}

// MARK: - Contact order

@MainActor
@Suite("Stream: contacts listed in a different order each frame")
struct StreamContactOrderTests {
    nonisolated static let gestures = [
        "click with a resting thumb", "two-finger scroll", "two-finger secondary click", "three-finger swipe",
        "thumb holds, index drags", "click with a palm resting",
    ]
    nonisolated static let orders = ["reversed", "shuffled every frame"]

    /// The driver lists touches in whatever order it likes; nothing in
    /// the outcome may depend on it.
    @Test("Output is identical to the natural order", arguments: gestures, orders)
    func orderDoesNotMatter(gesture: String, order: String) throws {
        let script = try #require(scripts[gesture])
        let frames = uniform(120, script.duration)
        let natural = perform(script, frames: frames)
        var rng = SeededRNG(seed: 3)
        let reordered = perform(script, frames: frames) { contacts, _ in
            order == "reversed" ? contacts.reversed() : contacts.shuffled(using: &rng)
        }
        expectOutcome(reordered, script.outcome)
        #expect(reordered.events == natural.events, "\(reordered.report())")
    }
}

// MARK: - Rules that depend on time vs. frames

@MainActor
@Suite("Stream: time-based rules under other frame rates and stalls")
struct StreamTimingRuleTests {
    /// A light click beside a resting thumb that holds the threshold
    /// for ~32 ms — an ordinary quick click. The multi-touch dwell
    /// counts 3 frames, not a duration: 32 ms is 3–4 frames at 120 Hz
    /// but only 1–2 at 60 Hz, so the same press is dropped on a slower
    /// stream (an external trackpad on a busy Bluetooth link).
    @Test("A 32 ms light click beside a resting thumb clicks at any frame rate", arguments: [60.0, 90, 120])
    func quickClickWithThumbAtFrameRate(hz: Double) {
        let script = Script(duration: 0.5, outcome: .clicks([1]), pointer: 1) { t in
            (t <= 0.45 ? [thumb] : []) + finger(1, Envelope(start: 0.3, rise: 0.008, hold: 0.024, fall: 0.008).at(t))
        }
        let p = perform(script, frames: uniform(hz, script.duration))
        #expect(p.violations().isEmpty, "\(p.report())")
        withKnownIssue("BUG: the multi-touch dwell counts frames, not time — a 32 ms light press with a resting thumb is dropped at 60 Hz") {
            #expect(p.clicks.count == 1, "\(p.report())")
        } when: { hz < 90 }
    }

    /// A first finger has rested 0.15 s (too long ago to be a
    /// two-finger tap) when the second lands to scroll; the hand
    /// settling spikes the first finger to 65 for ~16 ms. At 120 Hz
    /// that is 2 frames and the dwell rejects it. The spike is the
    /// same at any rate; only its frame count changes.
    @Test("A 16 ms landing spike before a scroll never clicks", arguments: [90.0, 120, 240])
    func landingSpikeAtFrameRate(hz: Double) {
        let script = Script(duration: 0.55, outcome: .none) { t in
            let y = 0.45 + 0.15 * clamp01((t - 0.2) / 0.25)
            let spike = t >= 0.15 && t < 0.166
            return finger(1, t <= 0.5 ? (spike ? 65 : 18) : nil, x: 0.4, y: y)
                + finger(2, t >= 0.15 && t <= 0.49 ? 20 : nil, x: 0.5, y: y)
        }
        let p = perform(script, frames: uniform(hz, script.duration))
        #expect(p.violations().isEmpty, "\(p.report())")
        withKnownIssue("BUG: at 240 Hz a 16 ms landing spike lasts 4 frames and passes the 3-frame dwell") {
            #expect(p.clicks.isEmpty, "\(p.report())")
        } when: { hz > 120 }
    }

    /// The main thread stalls while the thumb comes to rest and the
    /// index lands 150 ms later and clicks; the touch stream buffers
    /// and delivers every frame at once. The engine stamps frames with
    /// the time it processes them, so the thumb and the index appear
    /// to land together — a "two-finger tap" — and the click is lost.
    @Test("Thumb and index landing 150 ms apart, delivered in one burst after a stall, still click")
    func stallMakesRestingThumbLookLikeATap() {
        let script = Script(duration: 0.4, outcome: .clicks([1]), pointer: 1) { t in
            (t <= 0.35 ? [thumb] : []) + finger(1, Envelope(start: 0.15, hold: 0.09).at(t))
        }
        let frames = uniform(120, script.duration).map { f in (f.sample, f.sample < 0.3 ? 0.3 : f.sample) }
        let p = perform(script, frames: frames)
        #expect(p.violations().isEmpty, "\(p.report())")
        withKnownIssue("BUG: frames are timed when processed, not sampled — a burst after a stall reads as a multi-finger tap") {
            #expect(p.clicks.count == 1, "\(p.report())")
        }
    }

    /// Presses 0.3 s apart (a double-click at the default 0.5 s
    /// interval), but the second press's frames arrive 0.25 s late
    /// after a stall. The click chain is timed on processing, so the
    /// second click reads as 0.55 s after the first: state 1, and the
    /// word is not selected.
    @Test("A double-click whose second press arrives late after a stall still chains")
    func stallBreaksDoubleClickChain() {
        let script = clickScript([Envelope(start: 0), Envelope(start: 0.3)], states: [1, 2])
        let frames = uniform(120, script.duration).map { f in (f.sample, f.sample >= 0.3 ? f.sample + 0.25 : f.sample) }
        let p = perform(script, frames: frames)
        #expect(p.violations().isEmpty, "\(p.report())")
        #expect(p.clicks.count == 2, "\(p.report())")
        withKnownIssue("BUG: click chain timed on frame processing — a stalled stream breaks a double-click") {
            #expect(p.clicks.map(\.clickState) == [1, 2], "\(p.report())")
        }
    }

    /// Two fingers press together for a secondary click, but the
    /// stream drops 150 ms of frames mid-press — longer than the
    /// 0.12 s pressure history, so neither finger is seen rising.
    @Test("A two-finger click with a 150 ms dropout mid-press never left-clicks")
    func twoFingerClickWithDropout() {
        let script = scripts["two-finger secondary click"]!
        let frames = uniform(120, 0.5).filter { !($0.sample > 0.03 && $0.sample < 0.18) }
        let long = Script(duration: 0.5, outcome: .none, native: .none) { t in
            finger(1, Envelope(start: 0, rise: 0.2, hold: 0.15).at(t), x: 0.45)
                + finger(2, Envelope(start: 0.008, rise: 0.2, hold: 0.15).at(t), x: 0.55)
        }
        expectOutcome(perform(long, frames: frames), .none)
        expectOutcome(perform(script, frames: frames), .none)
    }

    /// The same light click at the slowest stream we'd ever see
    /// (30 Hz: a heavily loaded system): one frame may be all the
    /// press gets above the threshold.
    @Test("Single, double and resting-thumb clicks at 30 Hz", arguments: ["light click", "double click", "click with a resting thumb"])
    func clicksAt30Hz(gesture: String) throws {
        let script = try #require(scripts[gesture])
        expectOutcome(perform(script, frames: uniform(30, script.duration)), script.outcome)
    }
}
