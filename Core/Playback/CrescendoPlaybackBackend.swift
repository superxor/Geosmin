//
// CrescendoPlaybackBackend
//
// The Crescendo-backed `PlaybackBackend`. It wraps `CrescendoPlayer` and reports
// events to the `PlaybackEngine` facade. This is the only playback file that
// imports Crescendo.
//
// Concurrency: `CrescendoPlayer` and `CrescendoPlayerDelegate` are `@MainActor`,
// but `PlaybackBackend` is a synchronous, non-isolated protocol. To avoid pushing
// `@MainActor` through the whole manager graph, the backend stays non-isolated and:
//   - routes every call into the player through `onMain`, and
//   - receives delegate callbacks via a separate `@MainActor` bridge (the same
//     shape), which forwards to the backend's nonisolated `handle*` methods.
// All backend calls already happen on the main thread (UI, delegate hops, the
// .main progress timer), so `onMain` is direct in practice; the off-main branch
// is only a safety net (e.g. a teardown from `deinit`).
//
// CUE sheet and SACD ISO support: `CrescendoPlayer` opens real files on disk and
// has no native slice range or ScarletBook ISO reader. This backend maintains the
// logical queue and:
//   - feeds `CrescendoPlayer` the active backing file plus (when gaplessly primeable)
//     its immediate successor, riding contiguous CUE slices straight through the open
//     stream without re-opening or seeking;
//   - decodes SACD ISO tracks in real time (DSD64 → 88.2 kHz Float32 PCM) through
//     `SACDSharedPlaybackSession` so SACD ISOs also work without Direct mode.
//

import AppKit
import Crescendo
import DirectAudio
import Foundation
import MediaPlayer

final class CrescendoPlaybackBackend: PlaybackBackend {
    // MARK: - Types

    fileprivate struct CueSlice: Equatable {
        let backingURL: URL
        let startSeconds: Double
        let endSeconds: Double?
    }

    fileprivate struct SACDTarget: Equatable {
        let backingURL: URL
        let trackNumber: Int
    }

    fileprivate struct PendingCueSeek {
        let physicalEntryId: AudioEntryId
        var targetTime: Double
        var autoResume: Bool
    }

    // MARK: - Backend Surface

    weak var backendDelegate: PlaybackBackendDelegate?

    var volume: Float {
        get { onMain { player.volume } }
        set {
            onMain {
                player.volume = newValue
                sacdSession.setVolume(newValue)
            }
        }
    }

    var state: AudioPlayerState {
        onMain {
            if isSACDActive {
                return Self.mapSACDState(sacdSession.state)
            }
            return Self.mapState(player.state)
        }
    }

    var currentPlaybackProgress: Double {
        onMain {
            if isSACDActive {
                return sacdSession.currentTime
            }
            guard let slice = activeCueSlice else {
                return player.currentTime
            }
            if let pending = pendingCueSeek {
                return max(0, pending.targetTime - slice.startSeconds)
            }
            guard player.currentEntryId?.id == physicalEntryId?.id else {
                return 0
            }
            let raw = max(0, player.currentTime - slice.startSeconds)
            if let end = slice.endSeconds {
                return min(max(0, end - slice.startSeconds), raw)
            }
            return raw
        }
    }

    var duration: Double {
        onMain {
            if isSACDActive {
                return sacdSession.duration
            }
            guard let slice = activeCueSlice else {
                return player.duration
            }
            if let end = slice.endSeconds {
                return max(0, end - slice.startSeconds)
            }
            let fullDuration = player.duration
            return fullDuration > slice.startSeconds ? fullDuration - slice.startSeconds : 0
        }
    }

    var currentStreamFormat: StreamFormat? {
        onMain {
            if isSACDActive {
                return StreamFormat(
                    sampleRate: SACDPCMDecoder.outputSampleRate,
                    channelCount: 2,
                    codec: "DSD64 → PCM",
                    bitrate: nil
                )
            }
            return player.currentFormat.map {
                StreamFormat(
                    sampleRate: $0.sampleRate,
                    channelCount: $0.channelCount,
                    codec: $0.codec,
                    bitrate: $0.bitrate
                )
            }
        }
    }

    var currentEntryId: AudioEntryId? {
        onMain {
            if let active = activeEntry {
                return active.entryId
            }
            return player.currentEntryId.map { AudioEntryId(id: $0.id) }
        }
    }

    func playStream(url: URL, entryId: AudioEntryId) {
        onMain {
            stopCueEndTimer()
            if sacdEntryId != nil {
                sacdEntryId = nil
                sacdSession.stop(emitStateChange: false)
            }
            entries.removeAll()
            currentIndex = nil
            physicalEntryId = nil
            primedNextEntryId = nil
            pendingCueSeek = nil
            startedLogicalEntryId = nil
            boundaryHandledEntryId = nil
            suppressedFinishPhysicalId = nil
            player.nowPlayingInfoEnabled = true
            player.play(streamURL: url, entryId: CrescendoEntryId(id: entryId.id))
        }
    }

    var queue: [AudioEntryId] {
        onMain { entries.map(\.entryId) }
    }

    func queueIndex(of entryId: AudioEntryId) -> Int? {
        onMain { entries.firstIndex { $0.entryId == entryId } }
    }

    var hasQueuedSuccessor: Bool {
        onMain {
            guard let currentIndex else { return false }
            return currentIndex + 1 < entries.count
        }
    }

    // MARK: - Private Properties

    fileprivate let player: CrescendoPlayer
    fileprivate let sacdSession = SACDSharedPlaybackSession()
    private var delegateBridge: CrescendoDelegateBridge?

    // Logical queue state (accessed exclusively on main via `onMain`).
    fileprivate var entries: [QueueEntry] = []
    fileprivate var currentIndex: Int?
    fileprivate var physicalEntryId: AudioEntryId?
    fileprivate var sacdEntryId: AudioEntryId?
    fileprivate var primedNextEntryId: AudioEntryId?
    fileprivate var pendingCueSeek: PendingCueSeek?
    fileprivate var startedLogicalEntryId: AudioEntryId?
    fileprivate var boundaryHandledEntryId: AudioEntryId?
    fileprivate var suppressedFinishPhysicalId: AudioEntryId?
    fileprivate var cueEndTimer: DispatchSourceTimer?
    fileprivate var nowPlayingMetadata: NowPlayingMetadata?

    // Effects state. Crescendo applies all effects as property sets, so there is
    // no graph to build; we keep the user-facing state here and push it down.
    private var eqEnabled = false
    private var currentEQGains = [Float](repeating: 0, count: 10)
    private var stereoWideningEnabled = false
    private var userPreampGain: Float = 0

    private static let flatEQGains = [Float](repeating: 0, count: 10)
    fileprivate static let cueBoundaryTolerance: Double = 0.05
    fileprivate static let cueTriggerLead: Double = 0.02

    // MARK: - Initialization

    init() {
        player = onMainStatic { CrescendoPlayer() }
        onMain {
            let bridge = CrescendoDelegateBridge(owner: self)
            self.delegateBridge = bridge
            player.delegate = bridge
            // The engine owns the info tile for regular files: it anchors
            // elapsed/duration/rate off the real playback clock. For CUE slices
            // and SACD ISO tracks, this backend disables it and publishes
            // track-relative times instead.
            player.nowPlayingInfoEnabled = true
            // Commands stay app-owned: Crescendo's next/previous walk its queue in raw
            // order, ignoring Geosmin's repeat, shuffle and injected lookahead.
            player.remoteCommandsEnabled = false
            player.crossfadeCurve = .linear
            player.streamDestinationPolicy = CrescendoPlayer.publicInternetStreamDestinationPolicy
            installSACDCallbacksOnMain()
            installLogBridge()
        }
    }

    deinit {
        cueEndTimer?.cancel()
    }

    // MARK: - Queue

    func setQueue(_ entries: [QueueEntry], startingAt index: Int, startPaused: Bool) {
        onMain {
            self.entries = entries
            guard entries.indices.contains(index) else {
                self.currentIndex = nil
                stopOnMain()
                return
            }
            self.currentIndex = index
            startCurrentEntryOnMain(startPaused: startPaused)
        }
    }

    func insert(_ entry: QueueEntry, at index: Int) {
        onMain {
            let clamped = min(max(index, 0), entries.count)
            entries.insert(entry, at: clamped)
            if let current = currentIndex, clamped <= current {
                currentIndex = current + 1
            }
            syncPrimedSuccessorOnMain()
        }
    }

    func append(_ entry: QueueEntry) {
        onMain {
            entries.append(entry)
            syncPrimedSuccessorOnMain()
        }
    }

    func insertNext(_ entry: QueueEntry) {
        onMain {
            let destination = min((currentIndex ?? -1) + 1, entries.count)
            entries.insert(entry, at: destination)
            syncPrimedSuccessorOnMain()
        }
    }

    func move(from: Int, to: Int) {
        onMain {
            guard entries.indices.contains(from), to >= 0, to <= entries.count else { return }
            let destination = to > from ? to - 1 : to
            guard destination != from, destination >= 0, destination < entries.count else { return }
            let entry = entries.remove(at: from)
            entries.insert(entry, at: destination)
            if let current = currentIndex {
                if current == from {
                    currentIndex = destination
                } else if from < current && destination >= current {
                    currentIndex = current - 1
                } else if from > current && destination <= current {
                    currentIndex = current + 1
                }
            }
            syncPrimedSuccessorOnMain()
        }
    }

    func removeQueueEntry(at index: Int) {
        onMain {
            guard entries.indices.contains(index) else { return }
            let removingCurrent = index == currentIndex
            entries.remove(at: index)
            if let current = currentIndex, index < current {
                currentIndex = current - 1
            }
            if removingCurrent {
                if entries.indices.contains(index) {
                    currentIndex = index
                    startCurrentEntryOnMain(startPaused: false)
                } else {
                    currentIndex = nil
                    stopOnMain()
                }
            } else {
                syncPrimedSuccessorOnMain()
            }
        }
    }

    func removeQueueEntry(id: AudioEntryId) {
        onMain {
            guard let index = entries.firstIndex(where: { $0.entryId == id }) else { return }
            removeQueueEntry(at: index)
        }
    }

    func clearQueue() {
        onMain {
            stopOnMain()
            entries.removeAll()
            currentIndex = nil
            physicalEntryId = nil
            suppressedFinishPhysicalId = nil
            player.nowPlayingInfoEnabled = true
            player.clearQueue()
        }
    }

    func playQueueEntry(at index: Int, startPaused: Bool) {
        onMain {
            guard entries.indices.contains(index) else { return }
            currentIndex = index
            startCurrentEntryOnMain(startPaused: startPaused)
        }
    }

    func shuffleQueue() {
        onMain {
            guard let currentIndex, entries.indices.contains(currentIndex) else { return }
            var upcoming = Array(entries.dropFirst(currentIndex + 1))
            upcoming.shuffle()
            entries = Array(entries.prefix(currentIndex + 1)) + upcoming
            syncPrimedSuccessorOnMain()
        }
    }

    // MARK: - Now Playing & Transport

    func setNowPlayingMetadata(_ metadata: NowPlayingMetadata?) {
        let mapped = metadata.map {
            CrescendoNowPlayingMetadata(
                title: $0.title,
                artist: $0.artist,
                albumTitle: $0.albumTitle,
                albumArtist: $0.albumArtist,
                genre: $0.genre,
                artworkData: $0.artworkData
            )
        }
        onMain {
            nowPlayingMetadata = metadata
            if activeCueSlice != nil || isSACDActive {
                player.nowPlayingInfoEnabled = false
                publishCueNowPlayingOnMain()
            } else {
                player.nowPlayingInfoEnabled = true
                player.setNowPlayingMetadata(mapped)
            }
        }
    }

    func pause() {
        onMain {
            if isSACDActive {
                sacdSession.pause()
                publishCueNowPlayingOnMain(rateOverride: 0)
                return
            }
            if var pending = pendingCueSeek {
                pending.autoResume = false
                pendingCueSeek = pending
                return
            }
            player.pause()
        }
    }

    func resume() {
        onMain {
            if isSACDActive {
                sacdSession.resume()
                publishCueNowPlayingOnMain(rateOverride: 1)
                return
            }
            if var pending = pendingCueSeek {
                pending.autoResume = true
                pendingCueSeek = pending
                return
            }
            player.resume()
        }
    }

    func stop() {
        onMain { stopOnMain() }
    }

    func togglePlayPause() {
        onMain {
            if isSACDActive {
                if sacdSession.state == .playing {
                    sacdSession.pause()
                    publishCueNowPlayingOnMain(rateOverride: 0)
                } else if sacdSession.state == .paused {
                    sacdSession.resume()
                    publishCueNowPlayingOnMain(rateOverride: 1)
                }
                return
            }
            if var pending = pendingCueSeek {
                pending.autoResume.toggle()
                pendingCueSeek = pending
                return
            }
            player.togglePlayPause()
        }
    }

    func releaseForIdle() {
        onMain {
            stopCueEndTimer()
            if !isSACDActive {
                player.releaseForIdle()
            }
        }
    }

    func resumeFromIdle() {
        onMain {
            if !isSACDActive {
                player.resumeFromIdle()
                updateCueEndTimerOnMain()
            }
        }
    }

    @discardableResult
    func seek(to time: Double) -> Bool {
        guard time >= 0 else { return false }
        return onMain {
            if isSACDActive {
                let ok = sacdSession.seek(to: time)
                if ok {
                    publishCueNowPlayingOnMain(elapsedOverride: time)
                }
                return ok
            }
            guard let slice = activeCueSlice else {
                return player.seek(to: time)
            }
            let clamped: Double
            if let end = slice.endSeconds {
                let sliceDuration = max(0, end - slice.startSeconds)
                clamped = min(time, max(0, sliceDuration - 0.05))
            } else {
                clamped = time
            }
            let absoluteTime = slice.startSeconds + clamped
            if var pending = pendingCueSeek {
                pending.targetTime = absoluteTime
                pendingCueSeek = pending
                publishCueNowPlayingOnMain(elapsedOverride: clamped)
                return true
            }
            let ok = player.seek(to: absoluteTime)
            if ok {
                boundaryHandledEntryId = nil
                publishCueNowPlayingOnMain(elapsedOverride: clamped)
            }
            return ok
        }
    }

    @discardableResult
    func seekForward(_ seconds: Double) -> Bool {
        onMain {
            guard isSACDActive || activeCueSlice != nil else { return player.seekForward(seconds) }
            return seek(to: currentPlaybackProgress + seconds)
        }
    }

    @discardableResult
    func seekBackward(_ seconds: Double) -> Bool {
        onMain {
            guard isSACDActive || activeCueSlice != nil else { return player.seekBackward(seconds) }
            return seek(to: max(0, currentPlaybackProgress - seconds))
        }
    }

    // MARK: - Audio Effects

    func setStereoWidening(enabled: Bool) {
        stereoWideningEnabled = enabled
        // Crescendo uses a mid/side width (1.0 neutral); SFB used a Haas delay, so
        // the two engines sound slightly different here.
        onMain { player.stereoWidth = enabled ? 2.0 : 1.0 }
    }

    func isStereoWideningEnabled() -> Bool { stereoWideningEnabled }

    func setEQEnabled(_ enabled: Bool) {
        eqEnabled = enabled
        pushEQGains()
        pushEffectivePreamp()
    }

    func isEQEnabled() -> Bool { eqEnabled }

    func applyEQPreset(_ preset: EqualizerPreset) {
        currentEQGains = preset.gains
        pushEQGains()
        pushEffectivePreamp()
    }

    func applyEQCustom(gains: [Float]) {
        guard gains.count == 10 else {
            Logger.warning("Equalizer gains array must contain exactly 10 values, got \(gains.count)")
            return
        }
        currentEQGains = gains
        pushEQGains()
        pushEffectivePreamp()
    }

    func setPreamp(_ gain: Float) {
        userPreampGain = max(-12, min(12, gain))
        pushEffectivePreamp()
    }

    func getPreamp() -> Float { userPreampGain }

    func setCrossfadeEnabled(_ enabled: Bool) {
        onMain { player.crossfadeEnabled = enabled }
    }

    func isCrossfadeEnabled() -> Bool {
        onMain { player.crossfadeEnabled }
    }

    func setCrossfadeDuration(_ duration: TimeInterval) {
        onMain {
            player.crossfadeDuration = min(
                max(duration, CrescendoPlayer.crossfadeDurationMin),
                CrescendoPlayer.crossfadeDurationMax
            )
        }
    }

    func getCrossfadeDuration() -> TimeInterval {
        onMain { player.crossfadeDuration }
    }

    var crossfadeDurationRange: ClosedRange<TimeInterval> {
        onMain { CrescendoPlayer.crossfadeDurationMin...CrescendoPlayer.crossfadeDurationMax }
    }

    func setReplayGainMode(_ mode: ReplayGainMode) {
        onMain { player.replayGainMode = Self.mapReplayGainMode(mode) }
    }

    func getReplayGainMode() -> ReplayGainMode {
        onMain { Self.mapReplayGainMode(player.replayGainMode) }
    }

    func setReplayGainPreamp(_ decibels: Float) {
        onMain { player.replayGainPreampDB = decibels }
    }

    func getReplayGainPreamp() -> Float {
        onMain { player.replayGainPreampDB }
    }

    var replayGainPreampRange: ClosedRange<Float> {
        onMain { CrescendoPlayer.replayGainPreampRange }
    }

    // Disabled EQ is expressed as flat (all-zero) gains rather than Crescendo's
    // `effectsEnabled`, which would bypass preamp and width too.
    private func pushEQGains() {
        let gains = eqEnabled ? currentEQGains : Self.flatEQGains
        let effectivePreamp = effectivePreampGain()
        onMain {
            player.equalizerGains = gains
            sacdSession.setEQ(enabled: eqEnabled, bands: currentEQGains, preamp: effectivePreamp)
        }
    }

    private func pushEffectivePreamp() {
        let effectivePreamp = effectivePreampGain()
        onMain {
            player.preampGain = effectivePreamp
            sacdSession.setEQ(enabled: eqEnabled, bands: currentEQGains, preamp: effectivePreamp)
        }
    }

    fileprivate func effectivePreampGain() -> Float {
        let compensation = EqualizerHeadroomCompensation.gainOffset(
            eqEnabled: eqEnabled,
            gains: currentEQGains
        )
        return userPreampGain + compensation
    }

    @MainActor
    private func installLogBridge() {
        player.logHandler = { record in
            let message = "[Crescendo/\(record.category.rawValue)] \(record.message)"
            switch record.level {
            case .warning: Logger.warning(message)
            case .error: Logger.error(message)
            case .fault: Logger.critical(message)
            case .debug, .info: Logger.info(message)
            @unknown default: Logger.info(message)
            }
        }
        player.logLevel = AppInfo.isDebugBuild ? .info : .warning
    }

    @inline(__always)
    private func onMain<T>(_ body: @MainActor () -> T) -> T {
        onMainStatic(body)
    }
}

// MARK: - CUE & Physical Queue Coordination

private extension CrescendoPlaybackBackend {
    @MainActor
    var activeEntry: QueueEntry? {
        guard let currentIndex, entries.indices.contains(currentIndex) else { return nil }
        return entries[currentIndex]
    }

    @MainActor
    var activeCueSlice: CueSlice? {
        activeEntry.flatMap { Self.cueSlice(for: $0.url) }
    }

    @MainActor
    var isSACDActive: Bool {
        sacdEntryId != nil
    }

    @MainActor
    func successorEntryOnMain() -> QueueEntry? {
        guard let currentIndex else { return nil }
        let nextIndex = currentIndex + 1
        guard entries.indices.contains(nextIndex) else { return nil }
        return entries[nextIndex]
    }

    @MainActor
    func installSACDCallbacksOnMain() {
        sacdSession.onDidStartPlaying = { [weak self] in
            guard let self, let id = self.sacdEntryId else { return }
            if self.startedLogicalEntryId != id {
                self.startedLogicalEntryId = id
                self.publishCueNowPlayingOnMain(elapsedOverride: 0, rateOverride: 1)
                self.backendDelegate?.backendDidStartPlaying(with: id)
            }
        }
        sacdSession.onStateChanged = { [weak self] newState, previous in
            guard let self, let id = self.sacdEntryId else { return }
            let mappedNew = Self.mapSACDState(newState)
            let mappedPrev = Self.mapSACDState(previous)
            if mappedNew == .playing, self.startedLogicalEntryId != id {
                self.startedLogicalEntryId = id
                self.backendDelegate?.backendDidStartPlaying(with: id)
            }
            self.publishCueNowPlayingOnMain()
            self.backendDelegate?.backendStateChanged(entryId: id, with: mappedNew, previous: mappedPrev)
        }
        sacdSession.onDidFinishPlaying = { [weak self] progress, duration in
            guard let self, let id = self.sacdEntryId else { return }
            self.sacdEntryId = nil
            if let currentIndex = self.currentIndex, self.entries.indices.contains(currentIndex + 1) {
                self.backendDelegate?.backendDidFinishPlaying(
                    entryId: id,
                    stopReason: .eof,
                    progress: progress,
                    duration: duration
                )
                self.currentIndex = currentIndex + 1
                self.startCurrentEntryOnMain(startPaused: false)
            } else {
                MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
                self.backendDelegate?.backendStateChanged(entryId: id, with: .stopped, previous: .playing)
                self.backendDelegate?.backendDidFinishPlaying(
                    entryId: id,
                    stopReason: .eof,
                    progress: progress,
                    duration: duration
                )
            }
        }
        sacdSession.onError = { [weak self] error in
            guard let self, let id = self.sacdEntryId else { return }
            self.sacdEntryId = nil
            self.backendDelegate?.backendUnexpectedError(entryId: id, error: .engineError(error))
        }
    }

    @MainActor
    func startCurrentEntryOnMain(startPaused: Bool) {
        guard let entry = activeEntry else {
            stopOnMain()
            return
        }

        stopCueEndTimer()
        boundaryHandledEntryId = nil
        startedLogicalEntryId = nil
        primedNextEntryId = nil
        pendingCueSeek = nil

        if let sacd = Self.sacdTarget(for: entry.url) {
            if let previousPhysical = physicalEntryId {
                suppressedFinishPhysicalId = previousPhysical
                physicalEntryId = nil
                player.stop()
            }
            player.nowPlayingInfoEnabled = false
            sacdEntryId = entry.entryId
            sacdSession.setVolume(player.volume)
            sacdSession.setEQ(enabled: eqEnabled, bands: currentEQGains, preamp: effectivePreampGain())
            sacdSession.load(url: sacd.backingURL, trackNumber: sacd.trackNumber, startPaused: startPaused)
            publishCueNowPlayingOnMain(elapsedOverride: 0, rateOverride: startPaused ? 0 : 1)
            return
        }

        if sacdEntryId != nil {
            sacdEntryId = nil
            sacdSession.stop(emitStateChange: false)
        }

        let slice = Self.cueSlice(for: entry.url)
        let playbackURL = slice?.backingURL ?? entry.url
        let needsInitialSeek = (slice?.startSeconds ?? 0) > 0

        if let previousPhysical = physicalEntryId, previousPhysical != entry.entryId {
            suppressedFinishPhysicalId = previousPhysical
        }
        if needsInitialSeek && player.state == .paused {
            player.stop()
        }

        player.nowPlayingInfoEnabled = (slice == nil)
        physicalEntryId = entry.entryId

        var physicalQueue = [
            CrescendoQueueEntry(url: playbackURL, entryId: CrescendoEntryId(id: entry.entryId.id)),
        ]

        if let next = primeableSuccessorOnMain(for: entry) {
            let nextURL = Self.cueSlice(for: next.url)?.backingURL ?? next.url
            physicalQueue.append(
                CrescendoQueueEntry(url: nextURL, entryId: CrescendoEntryId(id: next.entryId.id))
            )
            primedNextEntryId = next.entryId
        }

        if needsInitialSeek, let startSeconds = slice?.startSeconds {
            pendingCueSeek = PendingCueSeek(
                physicalEntryId: entry.entryId,
                targetTime: startSeconds,
                autoResume: !startPaused
            )
        }

        player.setQueue(physicalQueue, startingAt: 0, startPaused: startPaused || needsInitialSeek)
        if slice != nil {
            publishCueNowPlayingOnMain(elapsedOverride: 0, rateOverride: startPaused ? 0 : 1)
        }
        updateCueEndTimerOnMain()
    }

    @MainActor
    func stopOnMain() {
        stopCueEndTimer()
        pendingCueSeek = nil
        primedNextEntryId = nil
        startedLogicalEntryId = nil
        boundaryHandledEntryId = nil
        let hadCustomNowPlaying = activeCueSlice != nil || sacdEntryId != nil
        if let activeSACD = sacdEntryId {
            let prev = Self.mapSACDState(sacdSession.state)
            sacdEntryId = nil
            sacdSession.stop(emitStateChange: false)
            if prev != .stopped {
                backendDelegate?.backendStateChanged(entryId: activeSACD, with: .stopped, previous: prev)
            }
        }
        player.stop()
        if hadCustomNowPlaying {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        }
    }

    /// Returns the immediate successor when `CrescendoPlayer` can pre-decode and
    /// advance into it directly at physical EOF (no CUE end cut on the current
    /// track, no non-zero CUE start seek on the next track, and not a SACD ISO).
    @MainActor
    func primeableSuccessorOnMain(for current: QueueEntry) -> QueueEntry? {
        if isSACDActive || Self.cueSlice(for: current.url)?.endSeconds != nil {
            return nil
        }
        guard let next = successorEntryOnMain(),
              Self.sacdTarget(for: next.url) == nil,
              (Self.cueSlice(for: next.url)?.startSeconds ?? 0) == 0 else {
            return nil
        }
        return next
    }

    @MainActor
    func syncPrimedSuccessorOnMain() {
        guard physicalEntryId != nil, let current = activeEntry else { return }
        let desired = primeableSuccessorOnMain(for: current)
        guard desired?.entryId != primedNextEntryId else { return }

        if let oldPrimed = primedNextEntryId {
            _ = player.remove(entryId: CrescendoEntryId(id: oldPrimed.id))
            primedNextEntryId = nil
        }

        if let next = desired {
            let url = Self.cueSlice(for: next.url)?.backingURL ?? next.url
            player.insertNext(url: url, entryId: CrescendoEntryId(id: next.entryId.id))
            primedNextEntryId = next.entryId
        }
    }

    @MainActor
    func updateCueEndTimerOnMain() {
        guard activeCueSlice?.endSeconds != nil,
              player.state == .playing,
              pendingCueSeek == nil else {
            stopCueEndTimer()
            return
        }
        guard cueEndTimer == nil else { return }

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50), leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.checkCueEndBoundaryOnMain()
            }
        }
        timer.resume()
        cueEndTimer = timer
    }

    func stopCueEndTimer() {
        cueEndTimer?.cancel()
        cueEndTimer = nil
    }

    @MainActor
    func checkCueEndBoundaryOnMain() {
        guard player.state == .playing,
              pendingCueSeek == nil,
              let currentIndex,
              entries.indices.contains(currentIndex),
              let physicalEntryId,
              player.currentEntryId?.id == physicalEntryId.id else { return }

        let current = entries[currentIndex]
        guard boundaryHandledEntryId != current.entryId,
              let slice = Self.cueSlice(for: current.url),
              let endSeconds = slice.endSeconds else { return }

        guard player.currentTime >= endSeconds - Self.cueTriggerLead else { return }

        boundaryHandledEntryId = current.entryId
        let finishedDuration = max(0, endSeconds - slice.startSeconds)
        let nextIndex = currentIndex + 1

        if entries.indices.contains(nextIndex) {
            let next = entries[nextIndex]
            if let nextSlice = Self.cueSlice(for: next.url),
               nextSlice.backingURL == slice.backingURL,
               abs(nextSlice.startSeconds - endSeconds) <= Self.cueBoundaryTolerance {
                // Contiguous CUE slice on the same backing file: keep the audio stream
                // running continuously for a gapless transition.
                self.currentIndex = nextIndex
                self.boundaryHandledEntryId = nil
                self.startedLogicalEntryId = next.entryId
                updateCueEndTimerOnMain()
                syncPrimedSuccessorOnMain()
                publishCueNowPlayingOnMain(elapsedOverride: 0, rateOverride: 1)

                backendDelegate?.backendDidFinishPlaying(
                    entryId: current.entryId,
                    stopReason: .eof,
                    progress: finishedDuration,
                    duration: finishedDuration
                )
                backendDelegate?.backendDidStartPlaying(with: next.entryId)
                return
            }

            // Non-contiguous next entry (different file, shuffle, repeat-one, or gap).
            stopCueEndTimer()
            suppressedFinishPhysicalId = physicalEntryId
            self.currentIndex = nextIndex
            backendDelegate?.backendDidFinishPlaying(
                entryId: current.entryId,
                stopReason: .eof,
                progress: finishedDuration,
                duration: finishedDuration
            )
            startCurrentEntryOnMain(startPaused: false)
        } else {
            // End of queue reached at CUE track end boundary.
            stopCueEndTimer()
            suppressedFinishPhysicalId = physicalEntryId
            self.primedNextEntryId = nil
            self.pendingCueSeek = nil
            player.stop()
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            backendDelegate?.backendDidFinishPlaying(
                entryId: current.entryId,
                stopReason: .eof,
                progress: finishedDuration,
                duration: finishedDuration
            )
        }
    }

    @MainActor
    func publishCueNowPlayingOnMain(elapsedOverride: Double? = nil, rateOverride: Double? = nil) {
        guard let metadata = nowPlayingMetadata else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        let elapsed = elapsedOverride ?? currentPlaybackProgress
        let trackDuration = duration
        let isCurrentlyPlaying = isSACDActive ? (sacdSession.state == .playing) : (player.state == .playing)
        let rate = rateOverride ?? (isCurrentlyPlaying ? 1.0 : 0.0)
        var info: [String: Any] = [
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
            MPMediaItemPropertyPlaybackDuration: trackDuration,
            MPNowPlayingInfoPropertyPlaybackRate: rate,
        ]
        if let title = metadata.title { info[MPMediaItemPropertyTitle] = title }
        if let artist = metadata.artist { info[MPMediaItemPropertyArtist] = artist }
        if let album = metadata.albumTitle { info[MPMediaItemPropertyAlbumTitle] = album }
        if let data = metadata.artworkData, let image = NSImage(data: data) {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    static func cueSlice(for url: URL) -> CueSlice? {
        let locator = TrackSourceLocator.parse(url)
        guard case let .cue(_, startSeconds, endSeconds, _) = locator.kind else { return nil }
        return CueSlice(backingURL: locator.backingURL, startSeconds: startSeconds, endSeconds: endSeconds)
    }

    static func sacdTarget(for url: URL) -> SACDTarget? {
        let locator = TrackSourceLocator.parse(url)
        switch locator.kind {
        case let .sacd(_, trackNumber):
            return SACDTarget(backingURL: locator.backingURL, trackNumber: trackNumber)
        case .file:
            if locator.backingURL.pathExtension.lowercased() == "iso" {
                return SACDTarget(backingURL: locator.backingURL, trackNumber: 1)
            }
            return nil
        case .cue:
            return nil
        }
    }

    static func mapSACDState(_ state: SACDSharedPlaybackSession.State) -> AudioPlayerState {
        switch state {
        case .stopped: return .stopped
        case .ready: return .ready
        case .playing: return .playing
        case .paused: return .paused
        }
    }
}

// MARK: - Delegate Event Handling & Mapping

extension CrescendoPlaybackBackend {
    @MainActor
    func handleStartPlaying(entryId: CrescendoEntryId) {
        guard !isSACDActive else { return }
        let wrappedId = AudioEntryId(id: entryId.id)

        if wrappedId == primedNextEntryId {
            if let nextIndex = entries.firstIndex(where: { $0.entryId == wrappedId }) {
                currentIndex = nextIndex
            }
            physicalEntryId = wrappedId
            primedNextEntryId = nil
            boundaryHandledEntryId = nil
            startedLogicalEntryId = wrappedId

            let isCue = activeCueSlice != nil
            player.nowPlayingInfoEnabled = !isCue
            if isCue {
                publishCueNowPlayingOnMain(elapsedOverride: 0, rateOverride: 1)
            }
            updateCueEndTimerOnMain()
            syncPrimedSuccessorOnMain()
            backendDelegate?.backendDidStartPlaying(with: wrappedId)
            return
        }

        let logicalId = (wrappedId == physicalEntryId) ? (activeEntry?.entryId ?? wrappedId) : wrappedId
        startedLogicalEntryId = logicalId
        updateCueEndTimerOnMain()
        if activeCueSlice != nil {
            publishCueNowPlayingOnMain()
        }
        backendDelegate?.backendDidStartPlaying(with: logicalId)
    }

    @MainActor
    func handleStateChange(
        entryId: CrescendoEntryId?,
        from oldState: CrescendoPlayerState,
        to newState: CrescendoPlayerState
    ) {
        guard !isSACDActive else { return }
        let wrappedId = entryId.map { AudioEntryId(id: $0.id) }

        if newState == .paused,
           let pending = pendingCueSeek,
           wrappedId == pending.physicalEntryId
               || (wrappedId == nil && player.currentEntryId?.id == pending.physicalEntryId.id) {
            pendingCueSeek = nil
            if player.seek(to: pending.targetTime) {
                if pending.autoResume {
                    player.resume()
                    return
                }
            } else {
                // The initial CUE position could not be set. Resuming - or
                // simply staying put - would play the backing file from 0:
                // the album opening instead of the requested track. The old
                // code discarded the Bool and let that happen silently.
                // Surface the failure and stop the entry instead. The hop
                // off this delegate callback keeps player.stop() from
                // re-entering handleStateChange synchronously.
                Logger.error("Initial CUE seek to \(pending.targetTime)s failed for entry \(pending.physicalEntryId.id)")
                let failedEntryId = pending.physicalEntryId
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.physicalEntryId == failedEntryId else { return }
                    NotificationManager.shared.addMessage(
                        .error,
                        String(localized: "Could not start this track at its CUE position")
                    )
                    self.stopOnMain()
                }
                return
            }
        }

        let logicalId: AudioEntryId?
        if let wrappedId {
            logicalId = (wrappedId == physicalEntryId) ? (activeEntry?.entryId ?? wrappedId) : wrappedId
        } else {
            logicalId = activeEntry?.entryId
        }

        let mappedNew = Self.mapState(newState)
        let mappedOld = Self.mapState(oldState)

        updateCueEndTimerOnMain()
        if activeCueSlice != nil {
            publishCueNowPlayingOnMain()
        }

        if mappedNew == .playing,
           let logicalId,
           logicalId == activeEntry?.entryId,
           startedLogicalEntryId != logicalId {
            startedLogicalEntryId = logicalId
            backendDelegate?.backendDidStartPlaying(with: logicalId)
        }

        backendDelegate?.backendStateChanged(
            entryId: logicalId,
            with: mappedNew,
            previous: mappedOld
        )
    }

    @MainActor
    func handleFinish(entryId: CrescendoEntryId, reason: CrescendoStopReason, progress: Double, duration: Double) {
        let wrappedId = AudioEntryId(id: entryId.id)

        if suppressedFinishPhysicalId == wrappedId {
            suppressedFinishPhysicalId = nil
            return
        }
        guard !isSACDActive else { return }

        let isActivePhysical = wrappedId == physicalEntryId
        let logicalId = isActivePhysical ? (activeEntry?.entryId ?? wrappedId) : wrappedId

        let reportedProgress: Double
        let reportedDuration: Double
        if isActivePhysical, let slice = activeCueSlice {
            reportedDuration = slice.endSeconds.map { max(0, $0 - slice.startSeconds) }
                ?? max(0, duration - slice.startSeconds)
            reportedProgress = max(0, min(reportedDuration, progress - slice.startSeconds))
        } else {
            reportedProgress = progress
            reportedDuration = duration
        }

        if isActivePhysical {
            stopCueEndTimer()
        }

        backendDelegate?.backendDidFinishPlaying(
            entryId: logicalId,
            stopReason: Self.mapStopReason(reason),
            progress: reportedProgress,
            duration: reportedDuration
        )

        // When the current file hit physical EOF without a Crescendo-primed successor
        // (e.g. next entry starts at a non-zero CUE offset or requires Direct mode),
        // advance manually so playback continues seamlessly.
        if reason == .endOfFile,
           isActivePhysical,
           primedNextEntryId == nil,
           let currentIndex,
           entries.indices.contains(currentIndex + 1) {
            self.currentIndex = currentIndex + 1
            startCurrentEntryOnMain(startPaused: false)
        }
    }

    @MainActor
    func handleError(_ error: CrescendoError, entryId: CrescendoEntryId?) {
        guard !isSACDActive else { return }
        let wrappedId = entryId.map { AudioEntryId(id: $0.id) }
        let logicalId: AudioEntryId?
        if let wrappedId {
            logicalId = (wrappedId == physicalEntryId) ? (activeEntry?.entryId ?? wrappedId) : wrappedId
        } else {
            logicalId = activeEntry?.entryId
        }

        if wrappedId == pendingCueSeek?.physicalEntryId {
            pendingCueSeek = nil
        }
        stopCueEndTimer()

        backendDelegate?.backendUnexpectedError(
            entryId: logicalId,
            error: Self.mapError(error)
        )
    }

    @MainActor
    func handleFinishBuffering(entryId: CrescendoEntryId) {
        backendDelegate?.backendDidFinishBuffering(with: AudioEntryId(id: entryId.id))
    }

    @MainActor
    func handleStreamMetadata(entryId: CrescendoEntryId, metadata: [String: String]) {
        backendDelegate?.backendDidReadStreamMetadata(
            entryId: AudioEntryId(id: entryId.id),
            metadata: metadata
        )
    }

    @MainActor
    func handleSkippedEntry(entryId: CrescendoEntryId, url: URL, reason: CrescendoError) {
        let wrappedId = AudioEntryId(id: entryId.id)
        if wrappedId == primedNextEntryId {
            primedNextEntryId = nil
        }
        if let idx = entries.firstIndex(where: { $0.entryId == wrappedId }) {
            entries.remove(at: idx)
            if let current = currentIndex, idx < current {
                currentIndex = current - 1
            }
            syncPrimedSuccessorOnMain()
        }
        Logger.warning("Crescendo skipped \(url.lastPathComponent): \(reason.localizedDescription)")
        backendDelegate?.backendDidSkipQueueEntry(entryId: wrappedId)
    }

    @MainActor
    func handleAudioRouteProfile(_ profile: CrescendoAudioRouteProfile) {
        switch profile {
        case .standard:
            player.effectsEnabled = true
            Logger.info("Audio effects restored for standard-latency output")
        case .highLatency:
            player.effectsEnabled = false
            Logger.info("Audio effects bypassed for high-latency output")
        @unknown default:
            Logger.warning("Unrecognised audio route profile reported by Crescendo; leaving audio effects unchanged")
        }
    }

    fileprivate static func mapState(_ state: CrescendoPlayerState) -> AudioPlayerState {
        switch state {
        case .idle, .ready: return .ready
        // The stream-connect window; local files never enter it.
        case .buffering: return .buffering
        case .playing: return .playing
        case .paused: return .paused
        case .stopped: return .stopped
        @unknown default: return .ready
        }
    }

    fileprivate static func mapReplayGainMode(_ mode: ReplayGainMode) -> CrescendoReplayGainMode {
        switch mode {
        case .off: return .off
        case .track: return .track
        case .album: return .album
        case .auto: return .auto
        }
    }

    fileprivate static func mapReplayGainMode(_ mode: CrescendoReplayGainMode) -> ReplayGainMode {
        switch mode {
        case .off: return .off
        case .track: return .track
        case .album: return .album
        case .auto: return .auto
        // Reading an unrecognised mode as off is the inert answer: it makes the
        // settings toggle read as off rather than claiming a mode we can't name.
        @unknown default:
            Logger.warning("Unrecognised ReplayGain mode reported by the engine; treating as off")
            return .off
        }
    }

    fileprivate static func mapStopReason(_ reason: CrescendoStopReason) -> AudioPlayerStopReason {
        switch reason {
        case .endOfFile: return .eof
        case .userAction: return .userAction
        case .error: return .error
        // Treat an unknown future reason as a user action so it neither advances
        // the queue nor surfaces as an error.
        @unknown default: return .userAction
        }
    }

    fileprivate static func mapError(_ error: CrescendoError) -> AudioPlayerError {
        if case .streamingError(let underlying) = error,
           underlying is StreamDestinationRejected {
            return .restrictedStreamDestination
        }
        switch error {
        case .fileNotFound: return .fileNotFound
        case .unsupportedFormat: return .invalidFormat
        case .seekFailed: return .seekError
        case .invalidState: return .invalidState
        case .decoderError, .rendererError, .streamingError, .notImplemented: return .engineError(error)
        @unknown default: return .engineError(error)
        }
    }
}

// MARK: - Delegate Bridge

/// Bridges `CrescendoPlayer`'s `@MainActor` delegate callbacks to the non-isolated
/// backend. Kept separate so conforming to the `@MainActor` delegate protocol does
/// not force `@MainActor` onto the whole backend.
@MainActor
private final class CrescendoDelegateBridge: CrescendoPlayerDelegate {
    weak var owner: CrescendoPlaybackBackend?

    init(owner: CrescendoPlaybackBackend) {
        self.owner = owner
    }

    func playerDidStartPlaying(_ player: CrescendoPlayer, entryId: CrescendoEntryId) {
        owner?.handleStartPlaying(entryId: entryId)
    }

    func playerDidChangeState(
        _ player: CrescendoPlayer,
        entryId: CrescendoEntryId?,
        from oldState: CrescendoPlayerState,
        to newState: CrescendoPlayerState
    ) {
        owner?.handleStateChange(entryId: entryId, from: oldState, to: newState)
    }

    func playerDidFinishPlaying(
        _ player: CrescendoPlayer,
        entryId: CrescendoEntryId,
        reason: CrescendoStopReason,
        progress: TimeInterval,
        duration: TimeInterval
    ) {
        owner?.handleFinish(entryId: entryId, reason: reason, progress: progress, duration: duration)
    }

    func playerDidEncounterError(_ player: CrescendoPlayer, error: CrescendoError, entryId: CrescendoEntryId?) {
        owner?.handleError(error, entryId: entryId)
    }

    func playerDidFinishBuffering(_ player: CrescendoPlayer, entryId: CrescendoEntryId) {
        owner?.handleFinishBuffering(entryId: entryId)
    }

    func playerDidSkipQueueEntry(
        _ player: CrescendoPlayer,
        entryId: CrescendoEntryId,
        url: URL,
        reason: CrescendoError
    ) {
        owner?.handleSkippedEntry(entryId: entryId, url: url, reason: reason)
    }

    func playerDidReadMetadata(
        _ player: CrescendoPlayer,
        entryId: CrescendoEntryId,
        metadata: [String: String]
    ) {
        owner?.handleStreamMetadata(entryId: entryId, metadata: metadata)
    }

    func playerDidChangeAudioRouteProfile(_ player: CrescendoPlayer, profile: CrescendoAudioRouteProfile) {
        owner?.handleAudioRouteProfile(profile)
    }
}

// Runs a main-actor operation synchronously. Direct when already on the main
// thread; otherwise hops via the main queue. Lets the non-isolated backend drive
// the @MainActor CrescendoPlayer without making the whole graph @MainActor.
@inline(__always)
private func onMainStatic<T>(_ body: @MainActor () -> T) -> T {
    if Thread.isMainThread {
        return MainActor.assumeIsolated(body)
    }
    return DispatchQueue.main.sync { MainActor.assumeIsolated(body) }
}
