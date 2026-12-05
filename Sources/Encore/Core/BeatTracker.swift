import Foundation
import os

/// Tempo and beat grid of what's playing, worked out from the audio tap.
///
/// The audio thread turns the sound into an onset curve (how sharply the
/// energy, weighted towards the bass, rises every ~10 ms) and two loudness
/// averages. On request, the main thread autocorrelates the last ~11 s of that
/// curve to find the beat period, then finds where in the period the beats
/// fall. Good enough to start a mix on the beat and to compare tempos; it
/// knows nothing about bars or downbeats.
final class BeatTracker: @unchecked Sendable {
    struct Estimate {
        /// Beats per minute, 70...180.
        let bpm: Double
        /// 0...1: how clearly the music has a steady beat.
        let confidence: Double
        /// Wall-clock time (CFAbsoluteTime) of the next beat.
        let nextBeat: CFAbsoluteTime
        /// Wall-clock time of the next downbeat ("1" of the bar), or nil when
        /// the bar isn't clear.
        let nextDownbeat: CFAbsoluteTime?
        var period: Double { 60 / bpm }
    }

    private var lock = os_unfair_lock()
    private static let capacity = 1024
    private var onset = [Float](repeating: 0, count: BeatTracker.capacity)
    /// Bass level per frame (for finding the downbeat, which hits hardest).
    private var bass = [Float](repeating: 0, count: BeatTracker.capacity)
    private var write = 0
    private var filled = 0
    private var frameRate: Double = 48_000 / 512
    private var lastFrameTime: CFAbsoluteTime = 0
    // Audio-thread accumulators.
    private let hop = 512
    private var count = 0
    private var energy: Float = 0
    private var lowEnergy: Float = 0
    private var low: Float = 0
    private var previousLog: Float = 0
    // Loudness: a fast (~2 s) and a slow (~40 s) average of the RMS level.
    private var fastLevel: Float = 0
    private var slowLevel: Float = 0
    private var slowSeconds: Double = 0

    /// Call on a track change: the old track's rhythm says nothing about the new one.
    func reset() {
        os_unfair_lock_lock(&lock)
        for i in onset.indices { onset[i] = 0; bass[i] = 0 }
        write = 0; filled = 0; count = 0
        energy = 0; lowEnergy = 0; previousLog = 0
        fastLevel = 0; slowLevel = 0; slowSeconds = 0
        os_unfair_lock_unlock(&lock)
    }

    /// Audio thread: mono samples as they are played.
    func feed(_ samples: UnsafeBufferPointer<Float>, sampleRate: Double) {
        guard !samples.isEmpty else { return }
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        let alpha = Float(min(1, 2 * Double.pi * 150 / max(8_000, sampleRate)))   // ~150 Hz low-pass
        frameRate = sampleRate / Double(hop)
        for x in samples {
            low += alpha * (x - low)
            energy += x * x
            lowEnergy += low * low
            count += 1
            if count == hop {
                let e = (lowEnergy * 4 + energy) / Float(hop)
                let logE = log10f(e + 1e-9)
                onset[write] = max(0, logE - previousLog)
                bass[write] = sqrtf(lowEnergy / Float(hop))
                previousLog = logE
                write = (write + 1) % Self.capacity
                filled = min(Self.capacity, filled + 1)
                let rms = sqrtf(energy / Float(hop))
                let hopSeconds = Double(hop) / sampleRate
                fastLevel += (rms - fastLevel) * Float(hopSeconds / 2)
                slowSeconds += hopSeconds
                let slowK = Float(hopSeconds / min(40, max(2, slowSeconds)))
                slowLevel += (rms - slowLevel) * slowK
                energy = 0; lowEnergy = 0; count = 0
                lastFrameTime = CFAbsoluteTimeGetCurrent()
            }
        }
    }

    /// Recent loudness relative to the track so far (1 = typical), once the
    /// track has played long enough to have a "typical" (nil before).
    var relativeLevel: Double? {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        guard slowSeconds > 30, slowLevel > 1e-4, CFAbsoluteTimeGetCurrent() - lastFrameTime < 0.5 else { return nil }
        return Double(fastLevel / slowLevel)
    }

    /// The current tempo and beat phase, or nil without ~6 s of fresh audio
    /// with a recognisable beat.
    func estimate() -> Estimate? {
        os_unfair_lock_lock(&lock)
        let n = filled
        let fr = frameRate
        let last = lastFrameTime
        var o = [Float](repeating: 0, count: n)
        var lowLevel = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let j = (write - n + i + Self.capacity * 2) % Self.capacity
            o[i] = onset[j]
            lowLevel[i] = bass[j]
        }
        os_unfair_lock_unlock(&lock)
        guard n >= Int(fr * 6), CFAbsoluteTimeGetCurrent() - last < 0.5 else { return nil }

        // Remove the slowly varying part so only the attacks remain.
        let w = 16
        var flux = [Float](repeating: 0, count: n)
        var run: Float = 0
        for i in 0..<n {
            run += o[i]
            if i >= w { run -= o[i - w] }
            flux[i] = max(0, o[i] - run / Float(min(i + 1, w)))
        }
        // Autocorrelation over 70...180 BPM, weighted towards ~120 BPM.
        let minLag = Int(60 * fr / 180), maxLag = Int(60 * fr / 70)
        guard maxLag + 4 < n else { return nil }
        var scores = [Double](repeating: 0, count: maxLag + 2)
        for lag in max(1, minLag - 1)...(maxLag + 1) {
            var s: Float = 0
            for i in 0..<(n - lag) { s += flux[i] * flux[i + lag] }
            scores[lag] = Double(s) / Double(n - lag)
        }
        var best = minLag, bestScore = -1.0
        for lag in minLag...maxLag {
            let bpm = 60 * fr / Double(lag)
            let weight = exp(-0.5 * pow(log2(bpm / 120) / 0.9, 2))
            let v = scores[lag] * weight
            if v > bestScore { bestScore = v; best = lag }
        }
        // Sub-frame peak.
        let a = scores[best - 1], b = scores[best], c = scores[best + 1]
        let denom = a - 2 * b + c
        let lag = Double(best) + (denom < 0 ? 0.5 * (a - c) / denom : 0)
        let raw = Array(scores[minLag...maxLag])
        let mean = raw.reduce(0, +) / Double(raw.count)
        let sd = sqrt(raw.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(raw.count))
        let confidence = sd > 0 ? min(1, max(0, (b - mean) / sd / 4)) : 0
        guard confidence > 0.25 else { return nil }

        // Phase: where in the period the onsets line up best, counting back
        // from the newest frame.
        let period = lag
        var bestPhase = 0.0, bestPhaseScore: Float = -1
        let steps = max(1, Int(period.rounded()))
        for p in 0..<steps {
            var s: Float = 0
            var k = Double(n - 1) - Double(p)
            while k >= 0 {
                let i = Int(k.rounded())
                if i >= 0 && i < n { s += flux[i] + (i > 0 ? flux[i - 1] * 0.5 : 0) + (i + 1 < n ? flux[i + 1] * 0.5 : 0) }
                k -= period
            }
            if s > bestPhaseScore { bestPhaseScore = s; bestPhase = Double(p) }
        }
        let periodSeconds = period / fr
        let lastBeatTime = last - bestPhase / fr
        var beat = lastBeatTime
        let now = CFAbsoluteTimeGetCurrent()
        while beat <= now { beat += periodSeconds }

        // Downbeats: in most music the "1" of each bar hits hardest. Sum the
        // bass peak of every 4th beat for each of the four offsets.
        var classes = [Float](repeating: 0, count: 4)
        var k = 0
        var pos = Double(n - 1) - bestPhase
        while pos >= 1 {
            let i = Int(pos.rounded())
            var e: Float = 0
            for j in max(0, i - 1)...min(n - 1, i + 4) { e = max(e, lowLevel[j]) }
            classes[k % 4] += e
            k += 1
            pos -= period
        }
        var downbeat: CFAbsoluteTime?
        let total = classes.reduce(0, +)
        if k >= 12, total > 0, let strongest = classes.indices.max(by: { classes[$0] < classes[$1] }),
           classes[strongest] / (total / 4) > 1.25 {
            // Beat k (counting back from the last one, k = 0) is a downbeat when
            // k % 4 == strongest; find the first one after now.
            var t = lastBeatTime - Double(strongest) * periodSeconds
            while t <= now { t += 4 * periodSeconds }
            downbeat = t
        }
        return Estimate(bpm: 60 / periodSeconds, confidence: confidence, nextBeat: beat, nextDownbeat: downbeat)
    }
}

/// Tempos (and where the beats fall) of tracks Encore has heard, so a later
/// mix into them can match the tempo and start on one of their beats.
@MainActor
final class TempoStore {
    static let shared = TempoStore()
    /// id: [bpm, downbeat phase in seconds of video time (0 ..< one bar)]
    private var tempos: [String: [Double]]
    private var pending: (id: String, values: [Double]) = ("", [])

    private init() {
        tempos = UserDefaults.standard.dictionary(forKey: "trackTempos3") as? [String: [Double]] ?? [:]
    }

    func bpm(for id: String) -> Double? { tempos[id]?.first }

    /// Where in the video a downbeat (or, failing that, a beat) falls; the grid
    /// repeats every bar.
    func beatPhase(for id: String) -> Double? {
        guard let v = tempos[id], v.count > 1 else { return nil }
        return v[1]
    }

    /// Records a confident estimate (`beatAt`: the video time of a downbeat,
    /// or of a beat when the bar isn't clear); a tempo is kept once three
    /// readings in a row agree.
    func observe(id: String, bpm: Double, beatAt: Double) {
        guard !id.isEmpty, bpm > 0 else { return }
        if pending.id != id { pending = (id, []) }
        pending.values.append(bpm)
        if pending.values.count > 6 { pending.values.removeFirst() }
        let recent = pending.values.suffix(3)
        guard recent.count == 3, let lo = recent.min(), let hi = recent.max(), hi / lo < 1.02 else { return }
        let value = recent.reduce(0, +) / 3
        let period = 4 * 60 / value      // one bar
        let phase = (beatAt.truncatingRemainder(dividingBy: period) + period).truncatingRemainder(dividingBy: period)
        if let old = tempos[id], abs(old[0] - value) / value < 0.01, old.count > 1,
           abs(old[1] - phase) < 0.03 || abs(abs(old[1] - phase) - period) < 0.03 { return }
        tempos[id] = [value, phase]
        if tempos.count > 2000 { tempos.removeValue(forKey: tempos.keys.first!) }
        UserDefaults.standard.set(tempos, forKey: "trackTempos3")
    }

    /// The playback rate that brings `incoming` to `outgoing`'s tempo when the
    /// two are within 6% (allowing for half/double-time readings); nil when
    /// they are too far apart to match without it sounding wrong.
    static func matchRate(outgoing: Double, incoming: Double) -> Double? {
        for factor in [1.0, 2.0, 0.5] {
            let r = outgoing / (incoming * factor)
            if r > 0.94 && r < 1.06 { return abs(r - 1) < 0.004 ? 1 : r }
        }
        return nil
    }
}
