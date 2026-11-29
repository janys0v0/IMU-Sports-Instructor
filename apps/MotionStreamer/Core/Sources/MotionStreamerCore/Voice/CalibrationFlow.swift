import Foundation

/// The spoken calibration (design §7), kept to short cues: "Calibrate stand pose.", "Calibrate."
/// (the hold), then "Success, calibrate T pose." and "Calibrate." once the arms are level, then
/// "Calibration success." A failed hold is retried ("Retry stand pose." / "Retry T pose.") at most
/// twice. Holds are timed from when "Calibrate." finishes speaking and checked on the phone right
/// after. Every cue goes to `output` (the phone speaker) when it's available. Driven by speech
/// completions and `tick()` (call about 10 times a second).
public final class CalibrationFlow {
    public enum Failure: String {
        case moved, phoneNotUpright = "phone_not_upright", armsNotLevel = "arms_not_level"
        case airpodsMissing = "airpods_missing", watchSilent = "watch_silent", interrupted
    }

    public struct Result {
        public var passed: Bool
        public var failure: Failure?
        /// Uptime spans of the two holds.
        public var standingWindow: ClosedRange<Double>?
        public var armsWindow: ClosedRange<Double>?
        /// device -> mean gravity over its hold (device frame).
        public var gravity: [String: [Double]]
        /// device -> mean attitude quaternion (x, y, z, w) over its hold.
        public var attitude: [String: [Double]]
        /// device -> degrees the gravity direction moved since the previous calibration.
        public var driftDegrees: [String: Double]
    }

    /// Motion the flow reads: samples of a device that arrived between two uptimes.
    public typealias SampleSource = (_ device: String, _ from: Double, _ to: Double) -> [MotionSample]

    public static let holdSeconds = 3.0
    public static let holdDelay = 0.3
    public static let stillRMS = 0.15
    public static let uprightMin = 0.85
    /// Arms count as level when the forearm (Watch x axis) is within 20° of horizontal.
    public static let armsLevelMax = sin(20 * Double.pi / 180)
    public static let armsTimeout = 15.0
    public static let maxRetries = 2

    /// Kept for the reminder phrase; the calibration cues themselves don't name it.
    public var landmark = "the same direction as last time"
    public var requireWatch = true
    public var requireAirPods = true
    /// Speaker output the cues go to (the phone speaker, not the AirPods).
    public var output: String? = "speaker"
    public var airpodsConnected: () -> Bool = { true }
    /// Logs `calibrate`, `calibrate_arms`, `cal_hold_end` and `calibrate_result`.
    public var onEvent: ((String, [String: Any]) -> Void)?
    public var onFinish: ((Result) -> Void)?
    /// Gravity per device at the last good calibration (for drift).
    public var previousGravity: [String: [Double]] = [:]
    public private(set) var isRunning = false

    private enum Phase {
        case idle, speaking
        case hold(arms: Bool, start: Double)
        case waitArms(since: Double)
    }

    private let speaker: Speaker
    private let clock: Clock
    private let samples: SampleSource
    private let script: VoiceScript
    private var phase = Phase.idle
    private var retries = 0
    private var result = Result(passed: false, gravity: [:], attitude: [:], driftDegrees: [:])

    public init(speaker: Speaker, clock: Clock, samples: @escaping SampleSource, script: VoiceScript = .shared) {
        self.speaker = speaker
        self.clock = clock
        self.samples = samples
        self.script = script
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        retries = 0
        speaker.holdWarnings = true
        result = Result(passed: false, gravity: [:], attitude: [:], driftDegrees: [:])
        say(["C1", "C2"]) { [weak self] in self?.startHold(arms: false) }
    }

    public func cancel() {
        guard isRunning else { return }
        finish(passed: false, failure: .interrupted)
    }

    // MARK: - Steps

    private func startHold(arms: Bool) {
        phase = .hold(arms: arms, start: clock.uptime + Self.holdDelay)
    }

    private func waitForArms() {
        phase = .waitArms(since: clock.uptime)
    }

    public func tick() {
        guard isRunning else { return }
        let now = clock.uptime
        switch phase {
        case .hold(let arms, let start):
            guard now >= start else { return }
            if moving(from: start, to: now) { return fail(.moved, arms: arms) }
            if now >= start + Self.holdSeconds { endHold(arms: arms, window: start...(start + Self.holdSeconds)) }
        case .waitArms(let since):
            if armsLevel(from: now - 0.5, to: now) {
                say(["C2"]) { [weak self] in self?.startHold(arms: true) }
            } else if now - since >= Self.armsTimeout {
                fail(.armsNotLevel, arms: true)
            }
        case .idle, .speaking:
            return
        }
    }

    private func endHold(arms: Bool, window: ClosedRange<Double>) {
        phase = .speaking
        onEvent?("cal_hold_end", ["pose": arms ? "arms_out" : "standing"])
        if arms {
            guard armsLevel(from: window.lowerBound, to: window.upperBound) else {
                return fail(.armsNotLevel, arms: true)
            }
            result.armsWindow = window
            measure("watch", window)
            onEvent?(
                "calibrate_arms",
                ["t_phone": window.lowerBound - Self.holdDelay, "hold_s": Self.holdSeconds + Self.holdDelay])
            say(["C6"]) { [weak self] in self?.finish(passed: true, failure: nil) }
            return
        }
        if let failure = standingFailure(window) { return fail(failure, arms: false) }
        result.standingWindow = window
        for device in ["phone", "airpods"] { measure(device, window) }
        // Same fields as today's calibrate event, so pipeline/preprocessing/calibration.py reads it.
        onEvent?(
            "calibrate",
            [
                "t_phone": window.lowerBound - Self.holdDelay, "hold_s": Self.holdSeconds + Self.holdDelay,
                "pose": "standing",
            ])
        if requireWatch {
            say(["C4"]) { [weak self] in self?.waitForArms() }
        } else {
            say(["C6"]) { [weak self] in self?.finish(passed: true, failure: nil) }
        }
    }

    /// A failed hold: "Retry stand pose." (or "Retry T pose.") and the same pose again, at most
    /// `maxRetries` times; then "Calibration failed."
    private func fail(_ failure: Failure, arms: Bool) {
        phase = .speaking
        onEvent?("calibrate_result", ["result": "fail", "reason": failure.rawValue, "attempt": retries + 1])
        guard retries < Self.maxRetries else {
            return say(["C7"]) { [weak self] in self?.finish(passed: false, failure: failure) }
        }
        retries += 1
        if arms {
            say(["C5"]) { [weak self] in self?.waitForArms() }
        } else {
            say(["C3", "C2"]) { [weak self] in self?.startHold(arms: false) }
        }
    }

    private func finish(passed: Bool, failure: Failure?) {
        isRunning = false
        phase = .idle
        speaker.holdWarnings = false
        result.passed = passed
        result.failure = failure
        if passed {
            for (device, g) in result.gravity {
                if let old = previousGravity[device] { result.driftDegrees[device] = ReviewLoader.angleDegrees(g, old) }
            }
            previousGravity.merge(result.gravity) { $1 }
            onEvent?(
                "calibrate_result",
                [
                    "result": "pass", "gravity": result.gravity, "attitude": result.attitude,
                    "drift_deg": result.driftDegrees,
                ])
        } else if failure == .interrupted {
            onEvent?("calibrate_result", ["result": "fail", "reason": "interrupted"])
        }
        onFinish?(result)
    }

    /// Speaks the given calibration cues in order, then runs `then`. An interruption (a 🔴 alert)
    /// ends the calibration.
    private func say(_ ids: [String], then: @escaping () -> Void) {
        phase = .speaking
        guard let id = ids.first else { return then() }
        speaker.say(script.calibration(id), id: id, output: output) { [weak self] interrupted in
            guard let self, self.isRunning else { return }
            if interrupted { return self.finish(passed: false, failure: .interrupted) }
            self.say(Array(ids.dropFirst()), then: then)
        }
    }

    // MARK: - Checks

    private var devices: [String] {
        ["phone"] + (requireWatch ? ["watch"] : []) + (requireAirPods ? ["airpods"] : [])
    }

    private func moving(from: Double, to: Double) -> Bool {
        devices.contains { device in
            let s = samples(device, from, to)
            guard !s.isEmpty else { return false }
            let ms = s.map { $0[11] * $0[11] + $0[12] * $0[12] + $0[13] * $0[13] }.reduce(0, +) / Double(s.count)
            return ms.squareRoot() > Self.stillRMS
        }
    }

    private func standingFailure(_ window: ClosedRange<Double>) -> Failure? {
        let phone = samples("phone", window.lowerBound, window.upperBound)
        guard !phone.isEmpty else { return .phoneNotUpright }
        let gy = phone.map { $0[9] }.reduce(0, +) / Double(phone.count)
        if abs(gy) < Self.uprightMin { return .phoneNotUpright }
        if requireAirPods, !airpodsConnected() || samples("airpods", window.lowerBound, window.upperBound).isEmpty {
            return .airpodsMissing
        }
        if requireWatch, samples("watch", window.lowerBound, window.upperBound).isEmpty { return .watchSilent }
        return nil
    }

    private func armsLevel(from: Double, to: Double) -> Bool {
        let watch = samples("watch", from, to)
        guard !watch.isEmpty else { return false }
        let gx = watch.map { $0[8] }.reduce(0, +) / Double(watch.count)
        return abs(gx) <= Self.armsLevelMax
    }

    private func measure(_ device: String, _ window: ClosedRange<Double>) {
        guard let summary = Self.holdSummary(samples(device, window.lowerBound, window.upperBound)) else { return }
        result.gravity[device] = summary.gravity
        result.attitude[device] = summary.attitude
    }

    /// Rotation-rate RMS (rad/s), mean gravity (device frame) and mean attitude quaternion
    /// (x, y, z, w; normalised average, same hemisphere) of a hold. Matches calibration.py (test C7).
    public static func holdSummary(_ s: [MotionSample]) -> (rotRMS: Double, gravity: [Double], attitude: [Double])? {
        guard !s.isEmpty else { return nil }
        let n = Double(s.count)
        let rms = (s.map { $0[11] * $0[11] + $0[12] * $0[12] + $0[13] * $0[13] }.reduce(0, +) / n).squareRoot()
        let gravity = (8...10).map { k in s.map { $0[k] }.reduce(0, +) / n }
        let ref = s[0]
        var q = (1...4).map { k in
            s.map { x in
                let same = x[1] * ref[1] + x[2] * ref[2] + x[3] * ref[3] + x[4] * ref[4] >= 0
                return x[k] * (same ? 1 : -1)
            }.reduce(0, +) / n
        }
        let norm = q.map { $0 * $0 }.reduce(0, +).squareRoot()
        if norm > 0 { q = q.map { $0 / norm } }
        return (rms, gravity, q)
    }
}

/// Spoken reminder to recalibrate (design §7): after `interval` without a good calibration, or right
/// after an event that spoils it; repeats every 2 min until done or dismissed.
public final class CalibrationReminder {
    public var interval: Double
    public var repeatEvery: Double = 120
    public static let resetEvents: Set<String> = [
        "airpods_connected", "segment_open", "resume", "phone_moved", "watch_strap",
    ]

    private let clock: Clock
    private var lastGood: Double
    private var lastSpoken: Double?
    private var dueNow = false
    private var dismissedUntil: Double?

    public init(clock: Clock, interval: Double = 600) {
        self.clock = clock
        self.interval = interval
        lastGood = clock.uptime
    }

    public func calibrated() {
        lastGood = clock.uptime
        lastSpoken = nil
        dueNow = false
        dismissedUntil = nil
    }

    public func event(_ name: String) { if Self.resetEvents.contains(name) { dueNow = true } }

    public func dismiss() { dismissedUntil = clock.uptime + interval }

    /// True when the reminder should be spoken now.
    public func tick() -> Bool {
        let now = clock.uptime
        if let until = dismissedUntil, now < until { return false }
        guard dueNow || now - lastGood >= interval else { return false }
        if let spoken = lastSpoken, now - spoken < repeatEvery { return false }
        lastSpoken = now
        return true
    }
}

/// "Can you hear me? Tap the watch if you can." at Go/No-Go (test V8).
public final class AudibilityCheck {
    public enum State: Equatable { case waiting, heard, notHeard }
    public static let timeout = 10.0
    public private(set) var state = State.waiting
    private let clock: Clock
    private var askedAt: Double?

    public init(clock: Clock) { self.clock = clock }

    public func start(speaker: Speaker, script: VoiceScript = .shared) {
        state = .waiting
        speaker.say(script.audibility, id: "audibility") { [weak self] _ in self?.askedAt = self?.clock.uptime }
    }

    public func tapReceived() { if state == .waiting { state = .heard } }

    @discardableResult
    public func tick() -> State {
        if state == .waiting, let at = askedAt, clock.uptime - at > Self.timeout { state = .notHeard }
        return state
    }
}
