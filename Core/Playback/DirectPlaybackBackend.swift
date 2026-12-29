import AppKit
import DirectAudio
import Foundation
import MediaPlayer

/// Integer PCM and DoP output. EQ, crossfade, ReplayGain and software volume are
/// stored so the settings UI can read them back, and none of them touch the samples.
final class DirectPlaybackBackend: PlaybackBackend {
    weak var backendDelegate: PlaybackBackendDelegate?

    private let output = DirectOutput()
    private let queueLock = NSLock()
    private var entries: [QueueEntry] = []
    private var index: Int?
    private var playbackState: AudioPlayerState = .ready
    private var nowPlaying: NowPlayingMetadata?
    private var deviceName: String? {
        UserDefaults.standard.string(forKey: DirectPlaybackBackend.deviceKey)
    }

    private var eqEnabled = false
    private var eqGains = [Float](repeating: 0, count: 10)
    private var stereoWidening = false
    private var preamp: Float = 0
    private var crossfade = false
    private var crossfadeDuration: TimeInterval = 3
    private var replayGain = ReplayGainMode.off
    private var replayGainPreamp: Float = 0

    static let enabledKey = "directOutputEnabled"
    static let deviceKey = "directOutputDeviceName"
    static let bufferPresetKey = "directOutputBufferPreset"

    /// Buffer-size policy chosen in Settings; unknown or missing values fall
    /// back to .automatic (the historical heuristic).
    private var bufferPreset: DirectBufferPreset {
        DirectBufferPreset(rawValue: UserDefaults.standard.string(forKey: Self.bufferPresetKey) ?? "") ?? .automatic
    }

    /// Set while the chosen DAC is unplugged mid-playback; cleared once the
    /// device comes back and playback resumes, or the user starts over.
    private var interruptedEntryIndex: Int?
    private var interruptedPosition: TimeInterval = 0
    private var deviceObserver: NSObjectProtocol?
    /// Polls the hogged device's stream format once a second while a session
    /// is live; see `checkDeviceFormat`.
    private var formatCheckTimer: DispatchSourceTimer?
    /// Device last announced as exposing no hardware volume; the notice
    /// repeats only when a different device starts (see noteNoHardwareVolume).
    private var volumeNoticeDevice: String?
    /// File last announced as multichannel; the truncation notice repeats only
    /// when a different file starts (see noteMultichannelTruncation).
    private var multichannelNoticeURL: URL?

    init() {
        FFmpegDirectSource.register()
        DirectOutput.restoreIfNeeded()
        output.onAdvance = { [weak self] finishedId, finishedDuration, nextId, nextURL in
            self?.noteAdvance(
                finishedId: finishedId,
                finishedDuration: finishedDuration,
                nextId: nextId,
                nextURL: nextURL
            )
        }
        output.onFinished = { [weak self] in
            self?.noteFinished()
        }
        output.onDecodeError = { [weak self] _ in
            // The callback fires on the decode thread; UI work belongs on main.
            DispatchQueue.main.async { [weak self] in
                self?.handleDecodeError()
            }
        }
        output.onHardwareVolumeUnavailable = { [weak self] deviceName in
            // The callback fires on the control thread; UI work belongs on main.
            DispatchQueue.main.async { [weak self] in
                self?.noteNoHardwareVolume(deviceName)
            }
        }
        deviceObserver = NotificationCenter.default.addObserver(
            forName: .directDevicesChanged,
            object: nil,
            queue: .main
        ) { [weak self] note in
            self?.handleDeviceChange(note)
        }
    }

    deinit {
        if let deviceObserver {
            NotificationCenter.default.removeObserver(deviceObserver)
        }
        formatCheckTimer?.cancel()
    }

    var volume: Float {
        get { output.volume }
        set { output.volume = newValue }
    }

    var state: AudioPlayerState { playbackState }
    var currentPlaybackProgress: Double { output.progress }
    var duration: Double { output.duration }

    /// Render callbacks that padded with silence since the current track
    /// started. Zero means the decoder kept ahead of the DAC for the whole
    /// session; a rising number means audible dropouts are likely.
    var underruns: Int { Int(output.underruns) }
    /// Decode errors recorded by the session's decoders; nonzero means a
    /// track ended early on a decoder failure instead of a clean finish.
    var decodeErrors: Int { Int(output.decodeErrors) }
    /// Ring-buffer fill in bytes as seen by the last render callback.
    var bufferedBytes: Int { Int(output.bufferedBytes) }
    /// Channels the current file carries before direct mode's front-L/R
    /// truncation; nil when stereo or not playing. Direct mode never
    /// downmixes (that would process the samples), so the app warns instead.
    var multichannelSourceChannels: Int? {
        guard let signal = output.signal, signal.sourceChannels > signal.channels else { return nil }
        return signal.sourceChannels
    }
    /// Total ring capacity in bytes; lets the UI render fill as a percentage.
    var ringCapacity: Int { Int(output.ringCapacity) }
    /// Latest spectrum frame from the render callback's read-only tap; nil
    /// when stopped. DoP streams are demodulated to the underlying DSD audio.
    var spectrum: SpectrumSnapshot? { output.spectrum }
    /// DoP words checked and marker violations since the current track
    /// started; nil in PCM mode. Zero violations proves the bytes handed to
    /// the DAC carried the exact 0x05/0xFA marker cadence DoP requires.
    var dopMarkerIntegrity: (checked: Int, violated: Int)? {
        guard let m = output.dopMarkerIntegrity else { return nil }
        return (Int(m.checked), Int(m.violated))
    }
    /// Live level meter from the render callback's read-only tap: true-peak,
    /// ~100 ms RMS and crest factor since the current track started. Nil
    /// before any audio has flowed.
    var levels: LevelSnapshot? { output.levels }
    /// Live stereo phase frame (Lissajous trail + correlation meter) from the
    /// render callback's read-only tap. Nil before the stream is configured;
    /// `isStereo` is false for mono streams.
    var phase: PhaseSnapshot? { output.phase }
    var currentEntryId: AudioEntryId? {
        queueLock.lock()
        defer { queueLock.unlock() }
        guard let index, entries.indices.contains(index) else { return nil }
        return entries[index].entryId
    }

    var currentStreamFormat: StreamFormat? {
        guard let signal = output.signal else { return nil }
        return StreamFormat(sampleRate: signal.sampleRate, channelCount: signal.channels, codec: signal.marker, bitrate: nil)
    }

    var queue: [AudioEntryId] {
        queueLock.lock()
        defer { queueLock.unlock() }
        return entries.map(\.entryId)
    }

    var hasQueuedSuccessor: Bool {
        queueLock.lock()
        defer { queueLock.unlock() }
        guard let index else { return false }
        return index + 1 < entries.count
    }

    func queueIndex(of entryId: AudioEntryId) -> Int? {
        queueLock.lock()
        defer { queueLock.unlock() }
        return entries.firstIndex { $0.entryId == entryId }
    }

    func playStream(url: URL, entryId: AudioEntryId) {
        fail(.engineError(DirectFailure(message: "Direct mode does not play internet radio")), entryId: entryId)
    }

    func setQueue(_ entries: [QueueEntry], startingAt index: Int, startPaused: Bool) {
        queueLock.lock()
        self.entries = entries
        let valid = entries.indices.contains(index)
        self.index = valid ? index : nil
        queueLock.unlock()
        guard valid else {
            stop()
            return
        }
        playCurrent(paused: startPaused)
    }

    func insert(_ entry: QueueEntry, at index: Int) {
        queueLock.lock()
        let clamped = min(max(index, 0), entries.count)
        entries.insert(entry, at: clamped)
        if let current = self.index, clamped <= current { self.index = current + 1 }
        queueLock.unlock()
    }

    func append(_ entry: QueueEntry) {
        queueLock.lock()
        entries.append(entry)
        queueLock.unlock()
    }

    func insertNext(_ entry: QueueEntry) {
        queueLock.lock()
        let at = min((index ?? -1) + 1, entries.count)
        entries.insert(entry, at: at)
        queueLock.unlock()
    }

    func move(from: Int, to: Int) {
        queueLock.lock()
        defer { queueLock.unlock() }
        guard entries.indices.contains(from), to >= 0, to <= entries.count else { return }
        let dest = to > from ? to - 1 : to
        guard dest != from, dest >= 0, dest < entries.count else { return }
        let entry = entries.remove(at: from)
        entries.insert(entry, at: dest)
        if let current = index {
            if current == from {
                index = dest
            } else if from < current && dest >= current {
                index = current - 1
            } else if from > current && dest <= current {
                index = current + 1
            }
        }
    }

    func removeQueueEntry(at index: Int) {
        queueLock.lock()
        guard entries.indices.contains(index) else {
            queueLock.unlock()
            return
        }
        let removingCurrent = index == self.index
        entries.remove(at: index)
        if let current = self.index, index < current { self.index = current - 1 }
        let canPlayReplacement = removingCurrent && entries.indices.contains(index)
        if removingCurrent {
            // Do not leave a stale numeric cursor that a later append could
            // make valid again without starting playback.
            self.index = canPlayReplacement ? index : nil
        }
        queueLock.unlock()
        if removingCurrent {
            if canPlayReplacement {
                playCurrent(paused: false)
            } else {
                stop()
            }
        }
    }

    func removeQueueEntry(id: AudioEntryId) {
        guard let index = queueIndex(of: id) else { return }
        removeQueueEntry(at: index)
    }

    func clearQueue() {
        stop()
        queueLock.lock()
        entries.removeAll()
        index = nil
        queueLock.unlock()
    }

    func playQueueEntry(at index: Int, startPaused: Bool) {
        interruptedEntryIndex = nil
        queueLock.lock()
        guard entries.indices.contains(index) else {
            queueLock.unlock()
            return
        }
        self.index = index
        queueLock.unlock()
        playCurrent(paused: startPaused)
    }

    func shuffleQueue() {
        queueLock.lock()
        defer { queueLock.unlock() }
        guard let index else { return }
        var rest = Array(entries.dropFirst(index + 1))
        rest.shuffle()
        entries = Array(entries.prefix(index + 1)) + rest
    }

    func pause() {
        guard playbackState == .playing else { return }
        output.pause()
        setState(.paused)
        publishNowPlaying()
    }

    func resume() {
        guard playbackState == .paused else { return }
        output.resume()
        setState(.playing)
        publishNowPlaying()
    }

    func stop() {
        interruptedEntryIndex = nil
        output.onFinished = nil
        output.stop()
        output.onFinished = { [weak self] in self?.noteFinished() }
        setState(.stopped)
    }

    func togglePlayPause() {
        if playbackState == .playing { pause() } else if playbackState == .paused { resume() }
    }

    func releaseForIdle() { stop() }
    func resumeFromIdle() {}

    @discardableResult
    func seek(to time: Double) -> Bool {
        let ok = output.seek(to: time)
        publishNowPlaying()
        return ok
    }

    @discardableResult
    func seekForward(_ seconds: Double) -> Bool { seek(to: output.progress + seconds) }

    @discardableResult
    func seekBackward(_ seconds: Double) -> Bool { seek(to: max(0, output.progress - seconds)) }

    func setNowPlayingMetadata(_ metadata: NowPlayingMetadata?) {
        nowPlaying = metadata
        publishNowPlaying()
    }

    func setStereoWidening(enabled: Bool) { stereoWidening = enabled }
    func isStereoWideningEnabled() -> Bool { stereoWidening }
    func setEQEnabled(_ enabled: Bool) { eqEnabled = enabled }
    func isEQEnabled() -> Bool { eqEnabled }
    func applyEQPreset(_ preset: EqualizerPreset) { eqGains = preset.gains }
    func applyEQCustom(gains: [Float]) { if gains.count == 10 { eqGains = gains } }
    func setPreamp(_ gain: Float) { preamp = gain }
    func getPreamp() -> Float { preamp }
    func setCrossfadeEnabled(_ enabled: Bool) { crossfade = enabled }
    func isCrossfadeEnabled() -> Bool { crossfade }
    func setCrossfadeDuration(_ duration: TimeInterval) { crossfadeDuration = duration }
    func getCrossfadeDuration() -> TimeInterval { crossfadeDuration }
    var crossfadeDurationRange: ClosedRange<TimeInterval> { 1...12 }
    func setReplayGainMode(_ mode: ReplayGainMode) { replayGain = mode }
    func getReplayGainMode() -> ReplayGainMode { replayGain }
    func setReplayGainPreamp(_ decibels: Float) { replayGainPreamp = decibels }
    func getReplayGainPreamp() -> Float { replayGainPreamp }
    var replayGainPreampRange: ClosedRange<Float> { -15...15 }

    private func playCurrent(paused: Bool) {
        queueLock.lock()
        let entry: QueueEntry? = index.flatMap { entries.indices.contains($0) ? entries[$0] : nil }
        queueLock.unlock()
        guard let entry else { return }
        output.nextEntry = { [weak self] afterId in self?.entryAfter(afterId) }
        do {
            applyBufferPreset()
            try output.start(entry.url, id: entry.entryId.id, deviceName: deviceName)
            noteMultichannelTruncation(url: entry.url)
            if paused { output.pause() }
            setState(paused ? .paused : .playing)
            publishNowPlaying()
            backendDelegate?.backendDidStartPlaying(with: entry.entryId)
        } catch {
            fail(.engineError(error), entryId: entry.entryId)
        }
    }

    private func entryAfter(_ id: String) -> (id: String, url: URL)? {
        queueLock.lock()
        defer { queueLock.unlock() }
        guard let pos = entries.firstIndex(where: { $0.entryId.id == id }),
              pos + 1 < entries.count else { return nil }
        let next = entries[pos + 1]
        return (id: next.entryId.id, url: next.url)
    }

    private func noteAdvance(finishedId: String, finishedDuration: Double, nextId: String, nextURL: URL) {
        queueLock.lock()
        let finishedEntry = entries.first { $0.entryId.id == finishedId }
        let nextIndex = entries.firstIndex { $0.entryId.id == nextId }
            ?? entries.firstIndex { $0.url == nextURL }
        let nextEntry = nextIndex.map { entries[$0] }
        if let nextIndex {
            index = nextIndex
        }
        queueLock.unlock()

        if let finishedEntry {
            backendDelegate?.backendDidFinishPlaying(
                entryId: finishedEntry.entryId,
                stopReason: .eof,
                progress: finishedDuration,
                duration: finishedDuration
            )
        }
        if let nextEntry {
            backendDelegate?.backendDidStartPlaying(with: nextEntry.entryId)
        }
    }

    private func noteFinished() {
        queueLock.lock()
        guard let currentIndex = index, entries.indices.contains(currentIndex) else {
            queueLock.unlock()
            return
        }
        let finished = entries[currentIndex]
        let nextIndex: Int?
        if let pendingId = output.pendingEntryId,
           let matched = entries.firstIndex(where: { $0.entryId.id == pendingId }) {
            nextIndex = matched
        } else if let pending = output.pendingURL,
                  let matched = entries[(currentIndex + 1)...].firstIndex(where: { $0.url == pending }) {
            nextIndex = matched
        } else if currentIndex + 1 < entries.count {
            nextIndex = currentIndex + 1
        } else {
            nextIndex = nil
        }
        if let nextIndex {
            self.index = nextIndex
        }
        queueLock.unlock()

        let finishedDuration = output.duration
        backendDelegate?.backendDidFinishPlaying(
            entryId: finished.entryId,
            stopReason: .eof,
            progress: finishedDuration,
            duration: finishedDuration
        )
        if nextIndex != nil {
            playCurrent(paused: false)
        } else {
            output.stop()
            setState(.stopped)
        }
    }

    /// Reacts to output hardware connecting or disconnecting (posted on the
    /// main queue by DACWatcher). When the DAC direct output is hogging goes
    /// away mid-playback, stop cleanly instead of leaking silence: restore the
    /// system default output, release the hog, tell the user, and remember the
    /// position so playback can resume when the same device comes back.
    private func handleDeviceChange(_ note: Notification) {
        let added = note.userInfo?[DACWatcher.addedKey] as? [String] ?? []
        let removed = note.userInfo?[DACWatcher.removedKey] as? [String] ?? []
        let chosen = deviceName ?? ""
        guard !chosen.isEmpty else { return }

        if removed.contains(chosen), playbackState == .playing || playbackState == .paused {
            queueLock.lock()
            interruptedEntryIndex = index
            queueLock.unlock()
            interruptedPosition = output.progress
            output.stop()
            Logger.warning("Direct-output device \(chosen) disconnected mid-playback")
            PlaybackStatusBanner.announce(
                String(localized: "\(chosen) disconnected - playback stopped. Plug it back in to resume.")
            )
            fail(.deviceDisconnected(chosen), entryId: currentEntryId)
            return
        }

        guard let savedIndex = interruptedEntryIndex, added.contains(chosen) else { return }
        queueLock.lock()
        let resumable = entries.indices.contains(savedIndex)
        queueLock.unlock()
        guard resumable else {
            interruptedEntryIndex = nil
            return
        }

        Logger.info("Direct-output device \(chosen) returned; resuming playback")
        playCurrent(paused: false)
        let position = interruptedPosition
        interruptedEntryIndex = nil
        if position > 1 { output.seek(to: position) }
        PlaybackStatusBanner.announceTransient(
            String(localized: "\(chosen) reconnected - resuming playback")
        )
    }

    private func fail(_ error: AudioPlayerError, entryId: AudioEntryId?) {
        setState(.stopped)
        backendDelegate?.backendUnexpectedError(entryId: entryId, error: error)
    }

    /// A source ended a track early on a decoder failure. The queue advance
    /// looks identical to a clean finish otherwise, so surface it: the
    /// persistent tray entry plus a transient banner name the track.
    private func handleDecodeError() {
        let detail: String
        if let title = nowPlaying?.title, !title.isEmpty {
            detail = String(localized: "Decode error in \(title) - the track ended early. The file may be corrupted.")
        } else {
            detail = String(localized: "Decode error - the track ended early. The file may be corrupted.")
        }
        Logger.warning(detail)
        NotificationManager.shared.addMessage(.error, detail)
        PlaybackStatusBanner.announceTransient(detail)
    }

    /// A Direct-mode session started on a device that exposes no hardware
    /// volume scalar: the volume slider has nothing to drive, so say so once
    /// per device instead of letting the slider look broken. Playback itself
    /// is unaffected - this is a warning, not an error.
    private func noteNoHardwareVolume(_ deviceName: String) {
        guard volumeNoticeDevice != deviceName else { return }
        volumeNoticeDevice = deviceName
        let detail = String(localized: "\(deviceName) doesn't expose hardware volume - use its own control, or switch to shared mode for software volume.")
        Logger.warning(detail)
        NotificationManager.shared.addMessage(.warning, detail)
        PlaybackStatusBanner.announceTransient(detail)
    }

    /// A Direct-mode file with more than two channels: the decoders keep
    /// front left and right and drop the rest (a downmix would process the
    /// samples and break the bit-perfect claim), so say so once per file
    /// instead of letting channels vanish silently. Playback itself is
    /// unaffected - this is a warning, not an error.
    private func noteMultichannelTruncation(url: URL) {
        guard let channels = multichannelSourceChannels, multichannelNoticeURL != url else { return }
        multichannelNoticeURL = url
        let detail = String(localized: "This file has \(channels) channels - direct output sends front left and right only. Switch to shared mode for a downmix.")
        Logger.warning(detail)
        NotificationManager.shared.addMessage(.warning, detail)
        PlaybackStatusBanner.announceTransient(detail)
    }

    /// Applies the Settings buffer-size policy: stored on the output for the
    /// next session, and pushed to a live one (no-op when nothing runs).
    /// Main-thread only, like the rest of the lifecycle.
    func applyBufferPreset() {
        output.bufferPreset = bufferPreset
        output.reapplyBufferFrames()
    }

    private func setState(_ newState: AudioPlayerState) {
        let previous = playbackState
        guard previous != newState else { return }
        playbackState = newState
        // Poll the device's stream format only while a session is live; the
        // render callback's byte layout only means something then.
        switch newState {
        case .playing, .paused:
            startFormatCheckTimer()
        case .stopped:
            stopFormatCheckTimer()
        case .ready, .buffering:
            break
        }
        backendDelegate?.backendStateChanged(entryId: currentEntryId, with: newState, previous: previous)
    }

    private func startFormatCheckTimer() {
        stopFormatCheckTimer()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in
            self?.checkDeviceFormat()
        }
        timer.resume()
        formatCheckTimer = timer
    }

    private func stopFormatCheckTimer() {
        formatCheckTimer?.cancel()
        formatCheckTimer = nil
    }

    /// The device moved its stream format underneath the running stream (a
    /// sleep/wake or a coreaudiod reconfiguration can do this even under hog
    /// mode). The render callback would write the wrong byte layout, so stop
    /// cleanly, restart the current entry, and restore the listening
    /// position. A device that stays wrong fails the restart and surfaces the
    /// error through the normal failure path.
    private func checkDeviceFormat() {
        guard playbackState == .playing || playbackState == .paused else { return }
        guard !output.verifyDeviceFormat() else { return }
        Logger.warning("Direct output device changed its stream format mid-playback; restarting the track")
        let position = output.progress
        let wasPaused = playbackState == .paused
        stop()
        playCurrent(paused: wasPaused)
        if !wasPaused, position > 1 { output.seek(to: position) }
        PlaybackStatusBanner.announceTransient(
            String(localized: "The output device changed format mid-playback - the track was restarted.")
        )
    }

    /// System wake: run the format verification immediately instead of
    /// waiting for the next poll tick, so a DAC that came back in a
    /// different format - or is gone - is repaired or surfaced without a
    /// silent zero-fill window. `checkDeviceFormat` owns the state guard and
    /// the restart logic.
    func verifySessionAfterWake() {
        checkDeviceFormat()
    }

    private func publishNowPlaying() {
        guard let metadata = nowPlaying else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPNowPlayingInfoPropertyElapsedPlaybackTime: output.progress,
            MPMediaItemPropertyPlaybackDuration: output.duration,
            MPNowPlayingInfoPropertyPlaybackRate: playbackState == .playing ? 1.0 : 0.0,
        ]
        if let title = metadata.title { info[MPMediaItemPropertyTitle] = title }
        if let artist = metadata.artist { info[MPMediaItemPropertyArtist] = artist }
        if let album = metadata.albumTitle { info[MPMediaItemPropertyAlbumTitle] = album }
        if let data = metadata.artworkData, let image = NSImage(data: data) {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}
