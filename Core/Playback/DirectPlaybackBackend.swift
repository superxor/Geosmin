import AppKit
import DirectAudio
import Foundation
import MediaPlayer

/// Integer PCM and DoP output. EQ, crossfade, ReplayGain and software volume are
/// stored so the settings UI can read them back, and none of them touch the samples.
final class DirectPlaybackBackend: PlaybackBackend {
    weak var backendDelegate: PlaybackBackendDelegate?

    private let output = DirectOutput()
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

    init() {
        DirectOutput.restoreIfNeeded()
        output.onSpliced = { [weak self] url in
            self?.noteSplice(to: url)
        }
        output.onFinished = { [weak self] in
            self?.noteFinished()
        }
    }

    var volume: Float {
        get { output.volume }
        set { output.volume = newValue }
    }

    var state: AudioPlayerState { playbackState }
    var currentPlaybackProgress: Double { output.progress }
    var duration: Double { output.duration }
    var currentEntryId: AudioEntryId? {
        guard let index, entries.indices.contains(index) else { return nil }
        return entries[index].entryId
    }

    var currentStreamFormat: StreamFormat? {
        guard let signal = output.signal else { return nil }
        return StreamFormat(sampleRate: signal.sampleRate, channelCount: signal.channels, codec: signal.summary, bitrate: nil)
    }

    var queue: [AudioEntryId] { entries.map(\.entryId) }
    var hasQueuedSuccessor: Bool {
        guard let index else { return false }
        return index + 1 < entries.count
    }

    func queueIndex(of entryId: AudioEntryId) -> Int? {
        entries.firstIndex { $0.entryId == entryId }
    }

    func playStream(url: URL, entryId: AudioEntryId) {
        fail(.engineError(DirectFailure(message: "Direct mode does not play internet radio")), entryId: entryId)
    }

    func setQueue(_ entries: [QueueEntry], startingAt index: Int, startPaused: Bool) {
        self.entries = entries
        guard entries.indices.contains(index) else {
            stop()
            return
        }
        self.index = index
        playCurrent(paused: startPaused)
    }

    func insert(_ entry: QueueEntry, at index: Int) {
        let clamped = min(max(index, 0), entries.count)
        entries.insert(entry, at: clamped)
        if let current = self.index, clamped <= current { self.index = current + 1 }
    }

    func append(_ entry: QueueEntry) { entries.append(entry) }

    func insertNext(_ entry: QueueEntry) {
        let at = (index ?? -1) + 1
        insert(entry, at: min(at, entries.count))
    }

    func move(from: Int, to: Int) {
        guard entries.indices.contains(from), to >= 0, to < entries.count, from != to else { return }
        let entry = entries.remove(at: from)
        entries.insert(entry, at: to)
        if index == from { index = to }
    }

    func removeQueueEntry(at index: Int) {
        guard entries.indices.contains(index) else { return }
        let removingCurrent = index == self.index
        entries.remove(at: index)
        if let current = self.index, index < current { self.index = current - 1 }
        if removingCurrent {
            if entries.indices.contains(index) {
                self.index = index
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
        entries.removeAll()
        index = nil
    }

    func playQueueEntry(at index: Int, startPaused: Bool) {
        guard entries.indices.contains(index) else { return }
        self.index = index
        playCurrent(paused: startPaused)
    }

    func shuffleQueue() {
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
        guard let index, entries.indices.contains(index) else { return }
        let entry = entries[index]
        output.nextURL = { [weak self] in self?.urlAfterCurrent() }
        do {
            try output.start(entry.url, deviceName: deviceName)
            if paused { output.pause() }
            setState(paused ? .paused : .playing)
            publishNowPlaying()
            backendDelegate?.backendDidStartPlaying(with: entry.entryId)
        } catch {
            fail(.engineError(error), entryId: entry.entryId)
        }
    }

    private func urlAfterCurrent() -> URL? {
        guard let index, index + 1 < entries.count else { return nil }
        return entries[index + 1].url
    }

    private func noteSplice(to url: URL) {
        guard let next = entries.firstIndex(where: { $0.url == url }) else { return }
        index = next
        publishNowPlaying()
        backendDelegate?.backendDidStartPlaying(with: entries[next].entryId)
    }

    private func noteFinished() {
        guard let index else { return }
        let finished = entries[index]
        if let pending = output.pendingURL, let next = entries.firstIndex(where: { $0.url == pending }) {
            backendDelegate?.backendDidFinishPlaying(entryId: finished.entryId, stopReason: .eof, progress: output.duration, duration: output.duration)
            self.index = next
            playCurrent(paused: false)
            return
        }
        let next = index + 1
        backendDelegate?.backendDidFinishPlaying(entryId: finished.entryId, stopReason: .eof, progress: output.duration, duration: output.duration)
        if next < entries.count {
            self.index = next
            playCurrent(paused: false)
        } else {
            output.stop()
            setState(.stopped)
        }
    }

    private func fail(_ error: AudioPlayerError, entryId: AudioEntryId?) {
        setState(.stopped)
        backendDelegate?.backendUnexpectedError(entryId: entryId, error: error)
    }

    private func setState(_ newState: AudioPlayerState) {
        let previous = playbackState
        guard previous != newState else { return }
        playbackState = newState
        backendDelegate?.backendStateChanged(entryId: currentEntryId, with: newState, previous: previous)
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
