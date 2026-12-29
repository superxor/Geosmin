import Foundation

/// One published stereo-phase frame: a Lissajous trail (recent left/right
/// sample pairs, oldest first) plus the phase-correlation meter value in
/// [-1, +1]. Written by the render callback, read by the main thread.
public struct PhaseSnapshot: Sendable {
    /// Lissajous trail, oldest sample first. Both arrays have `pointCount`
    /// valid entries; the trail is decimated to a fixed display rate so the
    /// window length is stable across sample rates.
    public let left: [Float]
    public let right: [Float]
    public let pointCount: Int
    /// Phase correlation in [-1, +1]: +1 = mono/correlated, 0 = wide or
    /// uncorrelated, -1 = fully out of phase. ~1 s exponential window.
    public let correlation: Float
    /// Amplitude that maps to the scope edge, from a fast-attack/slow-release
    /// peak so quiet material still fills the display.
    public let fullScale: Float
    /// False for mono streams; the scope then has nothing to compare.
    public let isStereo: Bool
    public let sampleRate: Double
    /// Span of the displayed trail, in seconds.
    public let windowSeconds: Double
}

/// Read-only stereo phase meter for the direct output path: a Lissajous
/// scope trail plus an EBU-style phase-correlation meter.
///
/// Fed from `SpectrumAnalyzer` with the same decoded PCM the spectrum tap
/// uses (native PCM or DoP-demodulated), so what you see matches what the
/// DAC plays. Like the spectrum tap, everything on the audio-thread side is
/// preallocated: the trail is a fixed ring and the correlation is an
/// exponential moving average. `pushStereo` never allocates or waits for the
/// UI. The UI polls `snapshot()` from the main thread. A nonblocking try-lock
/// on the audio side prevents the snapshot copy from racing the ring; if the
/// UI is already copying, that meter update is skipped rather than blocking
/// audio.
public final class PhaseMeter: @unchecked Sendable {
    // MARK: - Tunables

    /// Trail length in display points. At the decimated scope rate this is
    /// ~32 ms of history at any stream rate.
    private static let scopeCapacity = 1_024
    /// The trail decimates the stream to ~32 kHz so a 768 kHz stream doesn't
    /// fill the ring in 1.3 ms; the window stays a readable ~32 ms.
    private static let targetScopeRate = 32_000.0
    /// Correlation EMA time constant (~1 s), matching hardware meters.
    private static let correlationTau = 1.0
    /// Scope autoscale: fast attack, `peakReleaseTau` slow release.
    private static let peakReleaseTau = 3.0
    private static let minimumFullScale: Float = 0.02

    /// Protects state shared by the render callback and UI snapshots. The
    /// audio side uses `try()` so it never waits for the reader.
    private let stateLock = NSLock()

    // MARK: - Shared meter state (audio writer; snapshots hold stateLock)

    // Preallocated once; subscript writes on the audio thread never allocate.
    private var scopeL = [Float](repeating: 0, count: PhaseMeter.scopeCapacity)
    private var scopeR = [Float](repeating: 0, count: PhaseMeter.scopeCapacity)
    private var scopeWrite = 0
    private var scopeCount = 0
    /// Stream frames since the last scope write; the ring only advances
    /// every `stride` frames.
    private var frameCounter = 0
    /// True once `configure` has run for the current stream.
    private var isConfigured = false
    private var stride = 1
    private var sampleRate = 44_100.0
    private var isStereo = true

    /// Correlation EMA accumulators: mean(L*R), mean(L*L), mean(R*R).
    private var emaLR: Float = 0
    private var emaLL: Float = 0
    private var emaRR: Float = 0
    /// EMA weight for the old state: exp(-1 / (tau * fs)).
    private var emaAlpha: Float = 1
    private var emaOneMinus: Float = 0

    /// Decaying peak for scope autoscale.
    private var scopePeak: Float = PhaseMeter.minimumFullScale
    private var peakDecay: Float = 1

    public init() {}

    // MARK: - Configuration

    /// Reconfigures for a new stream. Called before the render callback runs.
    func configure(sampleRate: Double, channels: Int) {
        stateLock.lock()
        defer { stateLock.unlock() }
        self.sampleRate = max(sampleRate, 1)
        self.isStereo = channels >= 2
        self.isConfigured = true
        self.stride = max(1, Int((self.sampleRate / PhaseMeter.targetScopeRate).rounded()))
        let tau = PhaseMeter.correlationTau
        let alpha = exp(Float(-1.0 / Float(tau * self.sampleRate)))
        self.emaAlpha = alpha
        self.emaOneMinus = 1 - alpha
        let peakTau = PhaseMeter.peakReleaseTau
        self.peakDecay = exp(Float(-1.0 / Float(peakTau * self.sampleRate)))
        resetLocked()
    }

    // MARK: - Audio-thread ingestion

    /// Feed one decoded stereo frame. The try-lock never waits for the UI;
    /// if a snapshot is active, this meter update is skipped.
    @inline(__always)
    func pushStereo(left l: Float, right r: Float) {
        guard stateLock.try() else { return }
        defer { stateLock.unlock() }
        guard isStereo else { return }

        // Correlation EMA (~1 s window).
        let lr = l * r
        let ll = l * l
        let rr = r * r
        emaLR = emaLR * emaAlpha + lr * emaOneMinus
        emaLL = emaLL * emaAlpha + ll * emaOneMinus
        emaRR = emaRR * emaAlpha + rr * emaOneMinus

        // Scope trail: keep one point per `stride` frames.
        frameCounter += 1
        if frameCounter >= stride {
            frameCounter = 0
            scopeL[scopeWrite] = l
            scopeR[scopeWrite] = r
            scopeWrite = (scopeWrite + 1) % PhaseMeter.scopeCapacity
            if scopeCount < PhaseMeter.scopeCapacity { scopeCount += 1 }
        }

        // Autoscale peak: instant attack, exponential release.
        let magnitude = max(l < 0 ? -l : l, r < 0 ? -r : r)
        if magnitude > scopePeak {
            scopePeak = magnitude
        } else {
            scopePeak *= peakDecay
        }
    }

    // MARK: - Reader side

    /// Copies the newest trail and correlation, or nil before the stream is
    /// configured. Mono streams return a snapshot with `isStereo` false so
    /// the UI can show a dedicated state; stereo streams with no audio yet
    /// return an empty trail.
    public func snapshot() -> PhaseSnapshot? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard isConfigured else { return nil }
        guard isStereo else {
            return PhaseSnapshot(
                left: [],
                right: [],
                pointCount: 0,
                correlation: 0,
                fullScale: PhaseMeter.minimumFullScale,
                isStereo: false,
                sampleRate: sampleRate,
                windowSeconds: 0
            )
        }

        var left = [Float](repeating: 0, count: scopeCount)
        var right = [Float](repeating: 0, count: scopeCount)
        // Ring order: the oldest point sits at `scopeWrite` when the ring is
        // full, otherwise at index 0.
        let start = scopeCount == PhaseMeter.scopeCapacity ? scopeWrite : 0
        var read = start
        for i in 0..<scopeCount {
            left[i] = scopeL[read]
            right[i] = scopeR[read]
            read = (read + 1) % PhaseMeter.scopeCapacity
        }

        // Correlation = E[LR] / sqrt(E[LL] * E[RR]); silence reports 0.
        var correlation: Float = 0
        let denominator = (emaLL * emaRR).squareRoot()
        if denominator > 1e-12 {
            correlation = min(max(emaLR / denominator, -1), 1)
        }

        let window = Double(scopeCount) * Double(stride) / sampleRate
        return PhaseSnapshot(
            left: left,
            right: right,
            pointCount: scopeCount,
            correlation: correlation,
            fullScale: max(scopePeak, PhaseMeter.minimumFullScale),
            isStereo: true,
            sampleRate: sampleRate,
            windowSeconds: window
        )
    }

    /// Clears all state. Called from `SpectrumAnalyzer.reset`.
    func reset() {
        stateLock.lock()
        defer { stateLock.unlock() }
        resetLocked()
    }

    /// Reset while `stateLock` is held.
    private func resetLocked() {
        scopeWrite = 0
        scopeCount = 0
        frameCounter = 0
        emaLR = 0
        emaLL = 0
        emaRR = 0
        scopePeak = PhaseMeter.minimumFullScale
    }
}
