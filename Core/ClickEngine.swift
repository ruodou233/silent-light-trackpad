import Foundation

/// The click-decision engine: touch frames and native mouse events
/// in, click actions out (through `ClickOutput`). This is the whole
/// behavioural core of Silent Light Trackpad, deliberately free of
/// platform APIs — no CGEvent, no OpenMultitouchSupport, no IOKit —
/// so it can be driven frame by frame in tests. Time, cursor
/// position and the system double-click interval are injected
/// providers; the app wires them to the real system, tests wire
/// them to a script.
@MainActor
public final class ClickEngine {
    /// Click threshold in app pressure units. The app persists and
    /// sets this from its menu; tests set it directly.
    public var threshold: Double = 50 {
        didSet {
            // THRESHOLD CHANGE: the preset menu is clicked with our own
            // light click, so a lower preset lands while that finger is
            // still easing off — above the new line, it pressed again
            // (a phantom double-click). A finger that already clicked
            // keeps its press until it eases below the new release
            // line; the new preset applies from its next press.
            if threshold < oldValue, let fingerID, touchClicked.contains(fingerID) {
                rearmFingerID = fingerID
            }
        }
    }

    public var onPressureChange: ((Double) -> Void)?

    /// Whether our synthetic button is currently held down.
    public private(set) var buttonDown = false
    /// Whether the engine is locked for a two-finger click or tap
    /// (see lockedFingers).
    public var isLocked: Bool { !lockedFingers.isEmpty }
    /// Whether the current multi-touch sequence has been classified
    /// as a scroll/gesture by the movement gate.
    public var gestureMoved: Bool { !gestureFingers.isEmpty }

    private let nowProvider: () -> Double
    private let cursorProvider: () -> ClickPoint
    private let doubleClickIntervalProvider: () -> Double
    private weak var output: ClickOutput?

    private var fingerID: Int32?
    // CLICK COUNT: see clickStateForDown(at:) below.
    private var clickCount = 0
    private var lastClickTime: Double = 0
    private var lastClickLocation = ClickPoint.zero
    // TWO-FINGER LOCK: the fingers of the two-finger click/tap the
    // engine is locked for (empty: not locked). Fingers that were not
    // part of that press — a thumb resting before it — are not in it.
    private var lockedFingers: Set<Int32> = []
    private var ignoreNativeMouseUpUntil: Double = 0
    // FAST-JAB FIX: last time a touch frame showed a finger on the
    // glass. The native-event handling uses it to tell a native press
    // that came from the trackpad (a touch is, or just was, active)
    // from one that came from an external mouse or another input
    // source (no touch anywhere near).
    private var lastTouchActivityTime: Double = 0
    // When the native-event path itself fired the currently held
    // click (the fast-jab path), the moment it did so; 0 while any
    // held click came from the pressure path. Lets the frame logic
    // tell "this presser owns the held click" apart from "a second
    // finger is chording against a click another finger is holding".
    private var tapFiredDownAt: Double = 0
    // DRAG LATCH: where the cursor was when the current click
    // fired, and whether the held click has moved far enough to
    // count as a drag (see handlePress). A latched drag releases
    // only at near-zero pressure or when every finger lifts.
    private var dragOrigin: ClickPoint?
    public private(set) var dragLatched = false
    // DRAG EVENT NUMBER: macOS treats a mouse-down / dragged /
    // mouse-up sequence as ONE drag only when every event in it
    // carries the same kCGMouseEventNumber (Chromium's remoting
    // injector documents the same requirement: mismatched numbers
    // and window dragging silently stops being a drag). A real
    // press gets one number from the hardware for its whole
    // sequence; a synthetic press must assign its own. The counter
    // increments once per press; the active press's number is
    // stamped on its down, every dragged event and its up.
    private var eventSequence = 0
    private var activeEventNumber = 0
    // SCROLL/GESTURE GATE: state for telling a two-finger
    // scroll/gesture apart from a press with a resting finger.
    // Anchors remember where each touch was when the current
    // multi-touch sequence began; if any finger travels from its
    // anchor, the sequence is a scroll/gesture (gestureMoved) and
    // clicks are suppressed until every finger lifts. The dwell
    // counter requires a multi-touch press to hold the threshold
    // for a few frames, so the pressure spike of fingers landing to
    // scroll never fires.
    private var activeTouchCount = 0
    private var touchAnchors: [Int32: ClickPoint] = [:]
    private var touchAnchoredAt: [Int32: Double] = [:]
    private var touchLastPositions: [Int32: ClickPoint] = [:]
    private var dwellFingerID: Int32?
    private var dwellStartedAt: Double?
    private var hardDwellFingerID: Int32?
    private var hardDwellFrames = 0
    // SCROLL/GESTURE GATE: when each finger last travelled, in the
    // current multi-touch sequence. Only two or more fingers moving
    // together make a scroll/gesture; one finger moving while the
    // others stay put is pointing with a resting thumb (see
    // updateGestureGate). movePending: fingers whose travel this
    // frame still needs the next frame to confirm it.
    private var movedAt: [Int32: Double] = [:]
    private var movePending: Set<Int32> = []
    // The fingers that were moving when the sequence was classified
    // as a scroll/gesture (empty: not classified).
    private var gestureFingers: Set<Int32> = []
    // TWO-FINGER CLICK: each finger's recent pressure readings
    // (engine time, pressure), kept for ~0.12 s, to tell a finger
    // that is pressing right now from one that is merely resting.
    private var pressureHistory: [Int32: [(t: Double, p: Double)]] = [:]
    // MULTI-FINGER TAP: when each finger currently on the glass first
    // touched down (engine time).
    private var touchLandedAt: [Int32: Double] = [:]
    // Fingers that left the glass in the last 20 ms: when (at), and
    // their landing. A contact the sensor loses for a frame and gets
    // back did not land again (see updatePressureHistory).
    private var justLifted: [Int32: (at: Double, landed: Double, pos: ClickPoint?)] = [:]
    // The fingers of the frame being processed (palms filtered out).
    private var currentFingers: [TouchSample] = []
    // SILENT CLICK: the held press was made while another finger
    // rested on the glass — it posts no haptic, down or up.
    private var silentPress = false
    // TAP TO CLICK (from a device recording): with macOS's Tap to
    // click live, a light tap makes the system post its own
    // left-mouse-down/up — a little after the finger lifts, or as the
    // next finger lands when it waits to see a double tap. The
    // fast-jab path took those for hard jabs: it swallowed them and
    // posted its own click, with a vibration, and when the click came
    // after the finger had left it stayed held until the next touch
    // (a double tap held a selection, then vibrated on the next
    // touch). So the engine remembers the last tap — a touch of at
    // most 0.35 s that stayed put, outside any scroll/gesture or
    // multi-finger lock — and whether that touch fired our click.
    private var touchClicked: Set<Int32> = []
    private var touchLandedPos: [Int32: ClickPoint] = [:]
    private var touchLastPos: [Int32: ClickPoint] = [:]
    private var lastTapEndedAt = -Double.infinity
    private var lastTapClicked = false
    // A tap-to-click press we let through to apps is held (by macOS)
    // until its up arrives; while it is, the pressure path must not
    // post a second down on top of it. Refreshed by native drags
    // (tap-and-drag); expires 0.5 s after the last of them in case
    // the up never reaches the tap — except while the finger whose
    // landing macOS posted it for stays down: macOS holds it until
    // that finger lifts (a tap-and-drag paused, still).
    private var nativeHeld = false
    private var nativeHeldAt: Double = 0
    // THRESHOLD CHANGE: the finger that must ease off before it can
    // press again (see threshold).
    private var rearmFingerID: Int32?
    private var nativeHeldBy: Int32?
    // When macOS's tap click for a tap we had clicked came as the
    // next finger landed: that touch is a double tap's second, and
    // macOS posts its second click as the finger lifts.
    private var tapClickAtLanding = -Double.infinity
    // NATIVE PAIRING: the last native down was swallowed and its up
    // has not come yet. Apps must see a native press whole or not at
    // all, however late its up arrives (a fixed echo window leaked
    // the ups of presses held past it).
    private var nativeDownSwallowed = false
    // TOUCH-DATA GLITCHES (see cleanFrame): raw touch IDs the driver
    // gave the tracked finger after re-identifying it mid-press, mapped
    // to the ID the engine knows it by; and whether the last frame
    // replayed a tracked finger that dropped out of it.
    private var touchAliases: [Int32: Int32] = [:]
    private var bridgedDropout = false

    public init(
        now: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
        cursorLocation: @escaping () -> ClickPoint = { .zero },
        doubleClickInterval: @escaping () -> Double = { 0.5 },
        output: ClickOutput? = nil
    ) {
        nowProvider = now
        cursorProvider = cursorLocation
        doubleClickIntervalProvider = doubleClickInterval
        self.output = output
    }

    public func setOutput(_ output: ClickOutput?) {
        self.output = output
    }

    // MARK: - Touch frames

    /// Process one frame of active touches (already filtered to
    /// active states by the platform layer; an empty array ends the
    /// current touch session).
    public func processFrame(_ touches: [TouchSample]) {
        endSessionIfStreamStopped()
        let touches = cleanFrame(touches)
        // PALM REJECTION (matching native): macOS filters contacts
        // by size before anything else — a palm or the heel of a
        // hand is not a finger: it must not press, count as a
        // resting finger, or feed the gesture gate. The contact
        // ellipse's major axis is in millimetres; a firm fingertip
        // measures ~10 mm, so 20 mm is twice a finger and still
        // below a palm. The currently tracked finger is exempt — a
        // pressing finger flattens and its ellipse grows, and an
        // in-flight click must never be reclassified away mid-press.
        let fingers = touches.filter { $0.id == fingerID || $0.majorAxis < 20 }

        activeTouchCount = fingers.count
        currentFingers = fingers
        updatePressureHistory(fingers)
        updateGestureGate(fingers)

        if !fingers.isEmpty {
            lastTouchActivityTime = nowProvider()
        }

        if fingers.isEmpty {
            finishSequence()
            lockedFingers = []
            return
        }

        // TWO-FINGER LOCK ENDS WITH ITS PRESS (from the workflow
        // scenarios): it lasted until EVERY finger lifted, so with a
        // thumb or the other hand resting every click stayed dead
        // after any right-click, and the finger left on the glass
        // could not click the menu item it slid to. The lock is over
        // once one of the press's own fingers has lifted and the rest
        // have eased below half the threshold (the press is done; a
        // finger still bearing down is still the two-finger press).
        if isLocked, !lockedFingers.isSubset(of: fingers.map(\.id)),
           fingers.allSatisfy({ !lockedFingers.contains($0.id) || max(0, $0.pressure) < threshold * 0.5 }) {
            lockedFingers = []
        }
        guard !isLocked else { return }

        // TWO-FINGER CLICK (from the scenario suite): real fingers
        // land light and press together, so by the time either is
        // over half the threshold one of them is already tracked,
        // and the "nobody tracked" lock below was never reached —
        // the tracked finger fired a LEFT click on top of macOS's
        // own secondary click. So, whenever no click is held: two or
        // more fingers pressing at the same moment is a two-finger
        // click — lock until every finger lifts. "Pressing" means
        // at least half the threshold AND risen by a quarter of the
        // threshold (12 units at least) within the last ~0.12 s: a
        // resting thumb holds
        // steady (even above half the threshold at low presets), a
        // co-pressing finger climbs.
        let coPressing = fingers.filter { isCoPressing($0) }
        if !buttonDown, coPressing.count >= 2 {
            if fingerID != nil { resetSequence() }
            lockedFingers = Set(coPressing.map(\.id))
            return
        }

        // RESTING-FINGER SUPPORT (from the native-behaviour audit):
        // the original app demanded exactly ONE active touch — with
        // a thumb or second finger merely resting on the glass,
        // pressing with another finger produced no click at all and
        // locked input until every finger lifted. Native trackpads
        // click fine in that posture. So: follow ONE tracked finger
        // (the presser) and ignore the rest, with two safeguards —
        //  * two fingers pressing together is a two-finger click
        //    (native secondary click): never answer it with a left
        //    click; lock until all fingers lift;
        //  * a second finger pressing while our click is already
        //    down is the same chord: release ours and lock — unless
        //    the held click is the tap-fired one and belongs to
        //    that finger.
        // A second finger that only rests (low pressure) never
        // disturbs an ongoing click or drag.
        if let fingerID, let tracked = fingers.first(where: { $0.id == fingerID }) {
            // A non-finite reading is a sensor glitch, never a second
            // finger pressing.
            if let presser = fingers.first(where: { $0.id != fingerID && $0.pressure.isFinite && max(0, $0.pressure) >= threshold }) {
                if buttonDown, nowProvider() - tapFiredDownAt > 0.1 {
                    // A second finger pressing while a pressure-path
                    // click is held: a chord — release ours and lock.
                    releaseButtonIfNeeded()
                    resetSequence()
                    lockedFingers = [fingerID, presser.id]
                } else {
                    // No click down: the watched finger turned out
                    // to be the resting one — hand tracking to the
                    // presser. Or the held click is the tap-fired
                    // one (fast jab) and belongs to this very
                    // presser, the watched finger being a resting
                    // one: the presser owns the click — hand
                    // tracking over and keep it down, so a jab with
                    // a thumb resting can still hold and drag.
                    self.fingerID = presser.id
                    handlePress(presser)
                }
                return
            }
            handlePress(tracked)
            return
        }

        if fingerID != nil {
            // The tracked finger lifted while other (resting) touches
            // remain. End its sequence WITHOUT locking — a remaining
            // finger may still press on its own.
            releaseButtonIfNeeded()
            resetSequence()
        }

        // Nobody is tracked: two or more fingers already pressing
        // together means a two-finger click — lock, don't left-click.
        let pressing = fingers.filter { max(0, $0.pressure) >= threshold * 0.5 }
        if pressing.count > 1 {
            // Release first: a tap-fired click (fast jab landing as
            // another finger also presses) can be held at this point,
            // and the lock makes processFrame() ignore frames until
            // every finger lifts — never lock with the button down,
            // or the click would stay held for the whole lock.
            releaseButtonIfNeeded()
            lockedFingers = Set(pressing.map(\.id))
            return
        }

        // Watch the strongest touch; resting fingers sit at low
        // pressure, so the one that presses stands out.
        guard let candidate = fingers.max(by: { max(0, $0.pressure) < max(0, $1.pressure) }) else { return }
        fingerID = candidate.id
        handlePress(candidate)
    }

    /// TOUCH-DATA GLITCHES (from the stream-contact suite): real
    /// hardware data is imperfect, and each glitch used to end the
    /// press — one press became a double-click, a drag dropped halfway.
    ///  * The driver re-identifies a contact mid-press (it briefly split
    ///    or merged): the tracked ID vanishes and one new ID appears in
    ///    the same frame within ~4 mm of it — closer than two fingertips
    ///    can be. It is the same finger: keep calling it by the old ID,
    ///    so its press, history and gate state carry on.
    ///  * A latched drag's finger drops out of one frame while other
    ///    fingers keep the stream going: replay its last sample for
    ///    that frame. A real lift holds the drag one frame (~8 ms)
    ///    longer, except at the pad's edge, where a vanishing finger
    ///    slid off. A plain click is not bridged: its up must come the
    ///    moment its finger lifts. (An EMPTY frame can't be bridged: a
    ///    real lift is one empty frame and then silence, and the engine
    ///    has no timer.)
    ///  * NaN or negative readings are not pressures: the finger keeps
    ///    its last reading.
    private func cleanFrame(_ raw: [TouchSample]) -> [TouchSample] {
        let rawIDs = Set(raw.map(\.id))
        touchAliases = touchAliases.filter { rawIDs.contains($0.key) && !rawIDs.contains($0.value) }
        var touches = raw.map { touch in
            var touch = touch
            touch.id = touchAliases[touch.id] ?? touch.id
            return touch
        }
        var bridged = false
        if let fingerID, !touches.contains(where: { $0.id == fingerID }),
           let last = currentFingers.first(where: { $0.id == fingerID }) {
            let newcomers = touches.indices.filter { i in !currentFingers.contains { $0.id == touches[i].id } }
            if newcomers.count == 1, let heir = newcomers.first,
               hypot(touches[heir].x - last.x, touches[heir].y - last.y) <= 0.04 {
                touchAliases[touches[heir].id] = fingerID
                touches[heir].id = fingerID
            } else if dragLatched, !touches.isEmpty, !bridgedDropout,
                      // Last seen at the pad's edge: it slid off, no dropout.
                      min(last.x, last.y, 1 - last.x, 1 - last.y) > 0.02 {
                touches.append(last)
                bridged = true
            }
        }
        bridgedDropout = bridged
        return touches.map { touch in
            guard touch.pressure.isNaN || touch.pressure < 0 else { return touch }
            var touch = touch
            touch.pressure = pressureHistory[touch.id]?.last?.p ?? 0
            return touch
        }
    }

    // MARK: - Native mouse events (the event-tap decisions)

    /// A native left-mouse-down reached the event tap. Returns true
    /// when the event must be swallowed (it is the trackpad's own
    /// press, or a duplicate of ours); false when it belongs to
    /// another input source and must pass through untouched.
    public func handleNativeMouseDown() -> Bool {
        endSessionIfStreamStopped()
        let swallow = decideNativeMouseDown()
        nativeDownSwallowed = swallow
        if swallow { nativeHeld = false }
        return swallow
    }

    private func decideNativeMouseDown() -> Bool {
        if buttonDown {
            // Our click is already down — the usual order, since the
            // light pressure click fires before the finger reaches
            // Apple's heavier native threshold. Swallow the native
            // press so one press stays one click.
            if let fingerID { markPhysical(fingerID) }
            return true
        }
        let now = nowProvider()
        // TAP TO CLICK: a native press arriving within 0.5 s of a tap
        // ending — with nothing on the glass, or as a new finger
        // lands, or with only fingers that were already resting — is
        // macOS's tap click for it, not a jab.
        if now - lastTapEndedAt <= 0.5, activeTouchCount == 0 || isTapClickMoment(now) {
            if lastTapClicked, activeTouchCount > 0 || isTapClickTiming(now) {
                // The tap was a light press we already clicked for:
                // with Tap to click on, macOS answers the same touch
                // with a click of its own (as the next finger lands,
                // or after the lift) — a duplicate. Swallow it (its
                // up follows), once per tap: a later press is not it.
                if activeTouchCount > 0 { tapClickAtLanding = now }
                lastTapEndedAt = -.infinity
                return true
            }
            // A tap too light for our click: macOS's own tap click,
            // silent, with its double tap and tap-and-drag. Let it
            // through untouched. (After a tap we clicked, with nothing
            // on the glass and off macOS's timing: a mouse — passes.)
            holdNative(now)
            nativeHeldBy = currentFingers.first { (touchLandedAt[$0.id] ?? -.infinity) >= lastTapEndedAt }?.id
            return false
        }
        if activeTouchCount == 0 {
            // Nothing on the glass: a press can't come from it (a jab
            // fires its native press while the finger is down). Tap
            // to click or another input source — not ours.
            holdNative(now)
            return false
        }
        if now - lastTouchActivityTime <= 0.15 {
            // FAST-JAB FIX: a fast, hard jab can cross Apple's native
            // threshold before the next pressure frame is processed,
            // so the native click wins the race against the touch
            // stream and slips through as a real click — followed a
            // frame later by ours: one jab, two clicks. A native
            // press while a trackpad touch is active IS that press:
            // swallow it and answer with our own click right now —
            // the same click the pressure path posts, haptic and
            // click count included. (Unless the engine is locked for
            // a multi-finger press; then just swallow.) No recent
            // touch means an external mouse or another input source —
            // not ours; pass it through. And never answer during a
            // classified scroll/gesture: a native press surfacing
            // mid-scroll is swallowed, not converted into our click.
            if currentFingers.contains(where: { touchClicked.contains($0.id) }) {
                // Our click already answered this touch and released
                // (the native press reached the tap late): swallow it,
                // never a second click.
                return true
            }
            guard let jabber = jabbingFinger(now) else {
                // No finger on the glass is pressing: an external
                // mouse clicking while fingers rest, or macOS's own
                // three-finger drag. Not a press of ours — pass it.
                holdNative(now)
                return false
            }
            if !isLocked, !gestureMoved {
                // Credit the click to the finger that jabbed, not a
                // resting one the engine happened to be watching.
                fingerID = jabber.id
                markPhysical(jabber.id)
                fireButtonDown(fromTap: true)
            }
            return true
        }
        holdNative(now)
        return false
    }

    /// FAST-JAB: the finger behind a native press that beat its
    /// pressure frame — one pressing right now, or else the finger
    /// that landed last, within 0.1 s (a jab lands and trips macOS's
    /// click within a frame or two). Three or more fingers landing
    /// together are macOS's three-finger drag, never a jab.
    private func jabbingFinger(_ now: Double) -> TouchSample? {
        if let pressing = currentFingers.first(where: { isCoPressing($0) }) { return pressing }
        let landed = { (finger: TouchSample) in self.touchLandedAt[finger.id] ?? -.infinity }
        guard let last = currentFingers.max(by: { landed($0) < landed($1) }), now - landed(last) <= 0.1,
              currentFingers.filter({ landed(last) - landed($0) <= 0.1 }).count < 3 else { return nil }
        return last
    }

    /// A press that tripped macOS's own click is a physical click, not
    /// a tap: macOS posts no tap click for it, so it must not be
    /// remembered as one.
    private func markPhysical(_ id: Int32) {
        touchLandedPos[id] = nil
    }

    /// Whether every finger on the glass either was there before the
    /// last tap ended (resting) or has only just landed (≤ 60 ms, at
    /// a touch's resting pressure — taps read 0–20) — when macOS
    /// posts a pending tap click.
    /// A finger that landed after the tap and has been pressing for
    /// longer is a press of its own: its native press is a jab.
    private func isTapClickMoment(_ now: Double) -> Bool {
        currentFingers.allSatisfy { finger in
            guard let landed = touchLandedAt[finger.id] else { return true }
            return landed < lastTapEndedAt || (now - landed <= 0.06 && max(0, finger.pressure) < 25)
        }
    }

    /// With nothing on the glass, whether a native press comes when
    /// macOS posts a tap's click (device recording): after its
    /// double-tap wait, 0.22–0.25 s after the lift; or as the finger
    /// lifts (≤ 30 ms) when the tap is a double tap's second. A mouse
    /// clicking at any other moment passes.
    private func isTapClickTiming(_ now: Double) -> Bool {
        let sinceLift = now - lastTapEndedAt
        return (0.18 ... 0.28).contains(sinceLift)
            || (sinceLift <= 0.05 && lastTapEndedAt - tapClickAtLanding <= 0.35)
    }

    private func holdNative(_ now: Double) {
        nativeHeld = true
        nativeHeldAt = now
        nativeHeldBy = nil
    }

    /// Whether a native press we let through is still held by macOS
    /// (see nativeHeld).
    private var nativePressHeld: Bool {
        nativeHeld && (nowProvider() - nativeHeldAt <= 0.5 || currentFingers.contains { $0.id == nativeHeldBy })
    }

    /// A native left-mouse-up reached the event tap. Returns true
    /// when it must be swallowed: its down was swallowed, it pairs
    /// with a held synthetic click, or it is the native echo of a
    /// click we just released. The up of a native press we let
    /// through always passes.
    public func handleNativeMouseUp() -> Bool {
        if nativeDownSwallowed {
            nativeDownSwallowed = false
            return true
        }
        if nativeHeld {
            nativeHeld = false
            return false
        }
        return buttonDown || nowProvider() < ignoreNativeMouseUpUntil
    }

    /// A native mouse-moved or left-mouse-dragged event reached
    /// the event tap. While our synthetic button is held, the
    /// movement belongs to our press: returns true (the platform
    /// layer swallows the native event) and posts our own dragged
    /// event in its place — a first-class event built exactly like
    /// our down/up, carrying the press's click state and event
    /// number. (The original app instead mutated the moved event's
    /// type in the tap; the mutated event kept the hardware
    /// movement's own event number and a click state of 0, so the
    /// sequence's numbers never matched the down's and macOS did
    /// not treat it as a single drag — tab drags in Chromium
    /// browsers and window drags in Mission Control silently never
    /// started, while AppKit drag sessions, which the window
    /// server drives itself once initiated, survived.) With no
    /// button held, returns false and the event passes untouched.
    public func handleNativeMouseMove(at point: ClickPoint, dragging: Bool = false) -> Bool {
        endSessionIfStreamStopped()
        guard buttonDown else {
            // A native drag of a press we let through (tap and drag):
            // macOS still holds its button.
            if dragging, nativeHeld { nativeHeldAt = nowProvider() }
            return false
        }
        output?.postMouseDragged(
            at: point,
            clickState: max(clickCount, 1),
            eventNumber: activeEventNumber
        )
        return true
    }

    // MARK: - Lifecycle

    /// Stop semantics for the decision state: release any held
    /// click and clear every sequence, lock and gate. (The platform
    /// layer handles its own teardown — event tap, touch stream —
    /// separately.)
    public func reset() {
        releaseButtonIfNeeded()
        dragLatched = false
        dragOrigin = nil
        resetSequence()
        lockedFingers = []
        touchAnchors = [:]
        touchAnchoredAt = [:]
        touchLastPositions = [:]
        gestureFingers = []
        dwellFingerID = nil
        dwellStartedAt = nil
        hardDwellFingerID = nil
        hardDwellFrames = 0
        activeTouchCount = 0
        movedAt = [:]
        movePending = []
        pressureHistory = [:]
        touchLandedAt = [:]
        justLifted = [:]
        currentFingers = []
        touchClicked = []
        touchLandedPos = [:]
        touchLastPos = [:]
        lastTapEndedAt = -.infinity
        lastTapClicked = false
        nativeHeld = false
        touchAliases = [:]
        bridgedDropout = false
    }

    /// STALE STREAM: when the lid closes (or the trackpad drops off)
    /// mid-press, frames just stop — no "all lifted" frame ever
    /// comes. A held button then turned every external mouse move
    /// into a drag and swallowed its clicks, and a lock or scroll
    /// classification outlived the hand. Frames arrive every few ms
    /// while anything touches, so none for a second means the
    /// session ended: end it as an empty frame would. Landing times
    /// are kept — a hand still resting there landed long ago, not
    /// now (a fresh landing would read as a two-finger tap).
    private func endSessionIfStreamStopped() {
        guard nowProvider() - lastTouchActivityTime > 1 else { return }
        finishSequence()
        lockedFingers = []
        updateGestureGate([])
    }

    // MARK: - Gesture gate

    /// SCROLL/GESTURE GATE bookkeeping, run on every frame before
    /// any click logic: anchor each touch when it joins a
    /// multi-touch sequence, and mark a finger as moved once it has
    /// travelled ~2 mm from its anchor (0.02 in the trackpad's
    /// normalised coordinates) within 0.5 s and is still there a
    /// frame later — or ~1.2 mm in a single frame: at once when two
    /// fingers jump together (a flick's speed gives it away before
    /// its travel does), a lone finger only if it is still away from
    /// its anchor the next frame. The sequence is a scroll/gesture
    /// once TWO or more fingers have moved within 0.1 s of each
    /// other: scrolls, swipes, pinches and rotations move every
    /// finger, while one finger moving with the others still is
    /// pointing (or dragging) with a resting thumb, which macOS
    /// treats as ordinary pointing — the original rule (any one
    /// finger moving) killed every light click after the index
    /// moved the cursor while a thumb rested, until the thumb
    /// lifted. The classification sticks until the fingers that were
    /// moving when it was made have lifted — one that keeps gliding
    /// after the other leaves is still scrolling, not pressing.
    private func updateGestureGate(_ active: [TouchSample]) {
        if active.isEmpty {
            touchAnchors = [:]
            touchAnchoredAt = [:]
            touchLastPositions = [:]
            movedAt = [:]
            movePending = []
            gestureFingers = []
            dwellFingerID = nil
            dwellStartedAt = nil
            hardDwellFingerID = nil
            hardDwellFrames = 0
            return
        }
        let now = nowProvider()
        let ids = Set(active.map(\.id))
        movedAt = movedAt.filter { ids.contains($0.key) }
        // RESTING FINGERS OUTLAST A GESTURE: once every finger that
        // was scrolling has lifted, the fingers still down were not
        // part of it — a thumb resting through the scroll, or dragged
        // ~3 mm along by it, which moved but only after the scroll
        // began (light clicks stayed dead until the thumb lifted). A
        // scrolling finger still down keeps the classification: it
        // is still gliding.
        if gestureMoved {
            gestureFingers.formIntersection(ids)
            if gestureFingers.isEmpty {
                hardDwellFingerID = nil
                hardDwellFrames = 0
            }
        }
        guard active.count >= 2 else {
            // A lone finger is never a gesture by itself. Forget the
            // anchors so the next multi-touch sequence anchors fresh:
            // a stale position for a lifted (or since-moved) touch
            // would read as a jump the moment a second finger lands —
            // and touch IDs are reused (a reused ID's old spot looked
            // like a flick, killing the click).
            touchAnchors = [:]
            touchAnchoredAt = [:]
            touchLastPositions = [:]
            movePending = []
            return
        }
        touchAnchors = touchAnchors.filter { ids.contains($0.key) }
        touchAnchoredAt = touchAnchoredAt.filter { ids.contains($0.key) }
        touchLastPositions = touchLastPositions.filter { ids.contains($0.key) }
        var jumpers: [Int32] = []
        for touch in active {
            let here = ClickPoint(x: touch.x, y: touch.y)
            // VELOCITY TRIGGER: per-frame displacement of this finger.
            var jumped = false
            if let last = touchLastPositions[touch.id] {
                let vx = touch.x - last.x
                let vy = touch.y - last.y
                jumped = vx * vx + vy * vy > 0.000144
                if jumped { jumpers.append(touch.id) }
            }
            touchLastPositions[touch.id] = here

            // Travel counts within 0.5 s of the anchor: a resting
            // thumb drifting a few mm over seconds is not moving.
            guard let anchor = touchAnchors[touch.id], let at = touchAnchoredAt[touch.id], now - at <= 0.5 else {
                touchAnchors[touch.id] = here
                touchAnchoredAt[touch.id] = now
                movePending.remove(touch.id)
                continue
            }
            let dx = touch.x - anchor.x
            let dy = touch.y - anchor.y
            let travelled = dx * dx + dy * dy > 0.0004
            // A move (travel, or one finger's jump) must still be
            // there on the next frame: a one-frame position glitch
            // that snaps back is not a moving finger.
            if travelled, movePending.contains(touch.id) {
                movedAt[touch.id] = now
                touchAnchors[touch.id] = here
                touchAnchoredAt[touch.id] = now
                movePending.remove(touch.id)
            } else if travelled || jumped {
                movePending.insert(touch.id)
            } else {
                movePending.remove(touch.id)
            }
        }
        // Two fingers jumping in the same frame is a flick: classify
        // at once.
        if jumpers.count >= 2 {
            for id in jumpers { movedAt[id] = now }
        }
        // Moving TOGETHER (within 0.1 s): a scroll moves its fingers
        // at once; the index pointing, then the thumb settling, is not
        // a scroll.
        let moving = movedAt.filter { now - $0.value <= 0.1 }.keys
        if !gestureMoved, moving.count >= 2 {
            gestureFingers = Set(moving)
        }
    }

    /// TWO-FINGER CLICK / MULTI-FINGER TAP bookkeeping: keep each
    /// finger's readings from the last ~0.12 s and when it landed;
    /// forget lifted fingers.
    private func updatePressureHistory(_ fingers: [TouchSample]) {
        let now = nowProvider()
        let ids = Set(fingers.map(\.id))
        justLifted = justLifted.filter { now - $0.value.at <= 0.02 }
        // TAP TO CLICK: a finger that lifts after at most 0.35 s on
        // the glass was a tap.
        for (id, landed) in touchLandedAt where !ids.contains(id) {
            justLifted[id] = (now, landed, touchLandedPos[id])
            guard now - landed <= 0.35, !gestureMoved, !isLocked,
                  let from = touchLandedPos[id], let to = touchLastPos[id] else { continue }
            let dx = to.x - from.x, dy = to.y - from.y
            if dx * dx + dy * dy <= 0.04 * 0.04 {
                lastTapEndedAt = now
                lastTapClicked = touchClicked.contains(id)
            }
        }
        touchClicked = touchClicked.intersection(ids)
        touchLandedPos = touchLandedPos.filter { ids.contains($0.key) }
        touchLastPos = touchLastPos.filter { ids.contains($0.key) }
        pressureHistory = pressureHistory.filter { ids.contains($0.key) }
        touchLandedAt = touchLandedAt.filter { ids.contains($0.key) }
        for finger in fingers {
            if touchLandedAt[finger.id] == nil {
                // FLICKER (from the stream tests): a resting thumb that
                // drops out for a frame came back "just landed", beside
                // the index landing — and the index's click read as a
                // two-finger tap. Back within 20 ms, it keeps its landing.
                if let gone = justLifted[finger.id] {
                    touchLandedAt[finger.id] = gone.landed
                    touchLandedPos[finger.id] = gone.pos
                } else {
                    touchLandedAt[finger.id] = now
                    touchLandedPos[finger.id] = ClickPoint(x: finger.x, y: finger.y)
                }
            }
            touchLastPos[finger.id] = ClickPoint(x: finger.x, y: finger.y)
            var history = pressureHistory[finger.id] ?? []
            history.append((now, max(0, finger.pressure)))
            history.removeAll { now - $0.t > 0.12 }
            pressureHistory[finger.id] = history
        }
    }

    /// Whether `touch` is pressing right now (two-finger click
    /// detection): at least half the threshold, and risen within the
    /// last ~0.12 s by a quarter of the threshold — and by at least
    /// 12 units, since contact readings are absolute: scroll and
    /// resting fingers wobble by up to ~8 units whatever the preset,
    /// which at the lightest presets is more than a quarter of the
    /// threshold.
    private func isCoPressing(_ touch: TouchSample) -> Bool {
        let pressure = max(0, touch.pressure)
        guard pressure >= threshold * 0.5, let history = pressureHistory[touch.id],
              let lowest = history.map(\.p).min() else { return false }
        return pressure - lowest >= max(threshold * 0.25, 12)
    }

    /// MULTI-FINGER TAP: whether `touch` is pressing as part of a
    /// two- or three-finger tap — another finger touched down within
    /// 0.1 s of it, and the press comes within 0.3 s of them landing.
    /// That is macOS's secondary click, look-up and friends, never a
    /// left click. A thumb that was already resting landed long
    /// before the finger that presses; fingers set down together and
    /// left to rest press later than any tap does.
    private func isMultiFingerTap(_ touch: TouchSample) -> Bool {
        tapFingers(touch).count > 1
    }

    /// `touch` and the fingers that touched down with it (see
    /// isMultiFingerTap).
    private func tapFingers(_ touch: TouchSample) -> [Int32] {
        guard let landed = touchLandedAt[touch.id] else { return [touch.id] }
        let now = nowProvider()
        return [touch.id] + currentFingers.compactMap { other in
            guard other.id != touch.id, let otherLanded = touchLandedAt[other.id],
                  abs(otherLanded - landed) <= 0.1 && now - max(otherLanded, landed) <= 0.3 else { return nil }
            return other.id
        }
    }

    /// Whether a press by the currently handled finger may fire now.
    /// During a classified scroll/gesture: only a sustained hard
    /// press (below). With two or more fingers down and no gesture:
    /// only once the press has held the threshold for 3 frames — a
    /// deliberate press with a resting finger holds; the landing
    /// spike of a scroll crosses and falls back within a frame or
    /// two. Single-finger presses are unaffected and still fire on
    /// the first frame, exactly as before.
    private func clickGateAllowsPress() -> Bool {
        if gestureMoved {
            // HARD-PRESS OVERRIDE (matching native): the native
            // button channel is never vetoed by the gesture layer —
            // press hard enough mid-scroll and a real Mac clicks.
            // Mirror it: a finger holding twice the click threshold
            // for 2 frames is a deliberate press, not scroll load.
            // Ordinary scrolling sustains nothing near that, so
            // accidental scroll clicks stay dead.
            return hardDwellFrames >= 2
        }
        if activeTouchCount >= 2 {
            // Timed, not counted: 15 ms is the 3rd frame at the
            // trackpad's ~120 Hz. Counting frames dropped a quick
            // press at 60 Hz and passed a landing spike at 240 Hz.
            guard let since = dwellStartedAt, nowProvider() - since >= 0.015 else { return false }
        }
        return true
    }

    // MARK: - Press handling

    private func handlePress(_ touch: TouchSample) {
        let pressure = max(0, touch.pressure)
        onPressureChange?(pressure)

        // SCROLL/GESTURE GATE: track how long this finger has been
        // pressing at/above the threshold (see clickGateAllowsPress).
        if pressure >= threshold {
            if dwellFingerID != touch.id || dwellStartedAt == nil {
                dwellFingerID = touch.id
                dwellStartedAt = nowProvider()
            }
        } else if dwellFingerID == touch.id, pressure < threshold * 0.9 {
            // A light press hovering at the threshold wavers a few
            // units around it; only a real dip (below 90%) restarts
            // the dwell — a scroll's landing spike falls far below.
            dwellStartedAt = nil
        }

        // HARD-PRESS OVERRIDE bookkeeping: how long this finger has
        // been pressing at/above twice the threshold (see
        // clickGateAllowsPress).
        if pressure >= threshold * 2 {
            if hardDwellFingerID == touch.id {
                hardDwellFrames += 1
            } else {
                hardDwellFingerID = touch.id
                hardDwellFrames = 1
            }
        } else if hardDwellFingerID == touch.id {
            hardDwellFrames = 0
        }

        if rearmFingerID == touch.id, pressure <= threshold * 0.7 { rearmFingerID = nil }
        if !buttonDown, !nativePressHeld, rearmFingerID != touch.id, pressure >= threshold, clickGateAllowsPress() {
            if !gestureMoved, activeTouchCount >= 2, isMultiFingerTap(touch) {
                // MULTI-FINGER TAP (from on-device feedback): two or
                // three fingers that touched down together and one
                // of them reached the threshold — a two/three-finger
                // tap or click. macOS never answers that with a left
                // click (or a vibration); lock until every finger
                // lifts. (A classified scroll is exempt: there the
                // only way here is the deliberate hard-press
                // override.)
                resetSequence()
                lockedFingers = Set(tapFingers(touch))
                return
            }
            fireButtonDown()
        }

        // DRAG LATCH: once a held click has actually moved the
        // cursor ~5 px it is a drag, not a click — and a drag must
        // hold like a physical button. A physical button latches:
        // once it clicks, it stays down until the press is nearly
        // fully released; it does not pop back up at the first
        // ease. Sliding a finger sideways rolls the contact, so the
        // capacitive pressure reading dips mid-drag — under the
        // plain 70% release line below, that dip posted mouse-up a
        // fraction of a second into the drag and cancelled it
        // (browser tab drags died outright; Finder drags merely
        // dropped early, which looked like success). So once the
        // cursor has travelled, the drag is latched and only a
        // near-full release — or lifting every finger, which
        // finishSequence already handles — lets go.
        if buttonDown, !dragLatched, let dragOrigin {
            let cursor = cursorProvider()
            let dx = cursor.x - dragOrigin.x
            let dy = cursor.y - dragOrigin.y
            if dx * dx + dy * dy > 25 {
                dragLatched = true
            }
        }

        // SNAPPY RELEASE (from on-device feedback): the original app
        // only released the button when every finger had fully left
        // the glass, so easing off the pressure changed nothing: the
        // click stayed held until the finger was lifted off the
        // trackpad entirely, and felt long and stretched. A real
        // click ends when the press ends. Release as soon as
        // pressure falls back below 70% of the press threshold; the
        // 30% hysteresis band keeps pressure jitter near the
        // threshold from flickering the button. Keeping pressure up
        // still holds the button, so click-hold and click-drag keep
        // working, and pressing again re-clicks (which is also what
        // makes double-clicks possible). The one exception is a
        // latched drag (above): its release line is ~10% of the
        // threshold — near zero — so a pressure dip mid-drag can
        // never let go early.
        // A held press reading exactly 0 for one frame straight from
        // above the release line is a sensor dropout, not a release: a
        // finger easing off passes through the values between. The next
        // frame decides.
        let releaseLine = dragLatched ? threshold * 0.1 : threshold * 0.7
        let previous = pressureHistory[touch.id]?.dropLast().last?.p ?? 0
        if buttonDown, pressure <= releaseLine, !(pressure == 0 && previous > releaseLine) {
            releaseButtonIfNeeded()
        }
    }

    private func finishSequence() {
        // Release unconditionally (releaseButtonIfNeeded
        // self-guards): a tap-fired click can be held while no
        // finger is tracked, and a held click must never outlive its
        // touch session.
        releaseButtonIfNeeded()
        if fingerID != nil { resetSequence() }
    }

    /// Post our synthetic mouse-down and mark the button held.
    /// Shared by the pressure path (handlePress) and the
    /// native-event path's fast-jab handling, so both produce the
    /// identical click: click count, position and the synthetic
    /// haptic. The tap path passes fromTap so the frame logic can
    /// attribute the held click to the finger whose native press
    /// the tap just answered.
    private func fireButtonDown(fromTap: Bool = false) {
        let location = cursorProvider()
        eventSequence += 1
        activeEventNumber = eventSequence
        output?.postMouseDown(
            at: location,
            clickState: clickStateForDown(at: location),
            eventNumber: activeEventNumber
        )
        buttonDown = true
        if let fingerID {
            touchClicked.insert(fingerID)
        } else {
            touchClicked.formUnion(currentFingers.map(\.id))
        }
        tapFiredDownAt = fromTap ? nowProvider() : 0
        dragOrigin = location
        dragLatched = false
        // SILENT CLICK (from on-device feedback): with another finger
        // resting on the glass, macOS answers a light tap with a
        // click but no vibration — so a light press made beside a
        // resting finger clicks silently. Physical-strength clicks
        // still pulse, as a real Mac's do: a jab that tripped macOS's
        // own click (the native path) and the hard-press override
        // mid-gesture. Alone on the glass, the synthetic click haptic
        // plays at the light threshold.
        silentPress = !fromTap && !gestureMoved && activeTouchCount >= 2
        if !silentPress {
            output?.pulseHaptic(down: true)
        }
    }

    private func releaseButtonIfNeeded() {
        guard buttonDown else { return }
        output?.postMouseUp(
            at: cursorProvider(),
            clickState: max(clickCount, 1),
            eventNumber: activeEventNumber
        )
        // Release-phase haptic, mirroring a real click's up-stroke
        // (none for a silent click).
        if !silentPress {
            output?.pulseHaptic(down: false)
        }
        silentPress = false
        buttonDown = false
        tapFiredDownAt = 0
        dragLatched = false
        dragOrigin = nil
        ignoreNativeMouseUpUntil = nowProvider() + 0.15
    }

    private func resetSequence() {
        fingerID = nil
        rearmFingerID = nil
        onPressureChange?(0)
    }

    /// CLICK COUNT (from on-device reports): selecting a word on
    /// double-click / a line on triple-click is driven by the
    /// event's click state. macOS computes that itself for real
    /// presses and taps, but NOT for software-posted events — and
    /// the original app never set it, so every synthetic click
    /// arrived as click #1 and a fast double press looked like two
    /// unrelated single clicks. Mirror the system: a press within
    /// the user's double-click interval and a few pixels of the
    /// previous one bumps the count (2 = word, 3 = line); anything
    /// else restarts at 1. The matching mouse-up carries the same
    /// count.
    private func clickStateForDown(at location: ClickPoint) -> Int {
        let now = nowProvider()
        let dx = location.x - lastClickLocation.x
        let dy = location.y - lastClickLocation.y
        let chained = now - lastClickTime <= doubleClickIntervalProvider()
            && dx * dx + dy * dy <= 25
        clickCount = chained ? clickCount + 1 : 1
        lastClickTime = now
        lastClickLocation = location
        return max(clickCount, 1)
    }
}
