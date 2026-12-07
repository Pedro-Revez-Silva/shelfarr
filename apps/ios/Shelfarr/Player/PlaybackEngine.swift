import Combine
import AVFoundation
import Foundation
import MediaPlayer
import ShelfarrCore

enum PlaybackProblem {
    case connection, unsupported

    var message: String {
        switch self {
        case .connection: return "Lost the connection to your server. Press play to try again."
        case .unsupported: return "This device can't play this audio file."
        }
    }
}

struct ReadAlongProgram {
    struct Track {
        let key: String
        let local: URL?
        let remote: URL?
    }

    let title: String
    let author: String?
    let tracks: [Track]
    let next: (Int) -> Int?
}

@MainActor
protocol ReadAlongListener: AnyObject {
    func narration(heard track: Int, seconds: Double, observedAt: Int64, flush: Bool)
    func narrationNeedsFlush()
    func narrationResumeRequested() -> Bool
    func narrationPauseRequested()
    func narration(at track: Int, seconds: Double, playing: Bool)
    func narrationEnded()
    func narrationFailed(_ problem: PlaybackProblem)
}

@MainActor
final class PlaybackEngine: ObservableObject {
    @Published private(set) var publication: ShelfarrCore.Publication?
    @Published private(set) var tracks: [ShelfarrCore.Asset] = []
    @Published private(set) var trackIndex = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var isBuffering = false
    @Published private(set) var position = 0.0
    @Published private(set) var duration = 0.0
    @Published private(set) var speed: Float = 1
    @Published private(set) var chapters: [AudioChapter] = []
    @Published private(set) var problem: PlaybackProblem?
    @Published private(set) var sleepEndsAt: Date?
    @Published private(set) var fromDevice = false
    @Published private(set) var readAlongActive = false

    private let player = AVPlayer()
    private var api: ConsumerAPI?
    private var server: ServerAddress?
    private var sync: ProgressSync?
    private var loader: AuthenticatedAudioLoader?
    private var localFiles: [String: URL] = [:]
    private var timeObserver: Any?
    private var observations: [NSKeyValueObservation] = []
    private var itemStatusObservation: NSKeyValueObservation?
    private var notifications: [NSObjectProtocol] = []
    private var sleepTask: Task<Void, Never>?
    private var remoteConfigured = false
    private var checkpoints = ListeningCheckpoints()
    private var lastWrite: Task<Void, Never>?
    private var seeking = false
    private var seekGeneration = 0
    private var program: ReadAlongProgram?
    private weak var listener: ReadAlongListener?
    private var fineObserver: Any?

    static let skipBack = 15.0
    static let skipForward = 30.0

    var chapterIndex: Int? { chapters.lastIndex { $0.start <= position } }

    var trackDuration: Double? {
        if duration > 0 { return duration }
        guard program == nil, tracks.indices.contains(trackIndex) else { return nil }
        return tracks[trackIndex].audioTimeline?.duration
    }

    var activeChapter: ChapterSpan? {
        ChapterTimeline.active(chapters, position: position, trackDuration: trackDuration)
    }

    var bookPosition: Double? {
        guard program == nil else { return nil }
        let durations = tracks.indices.map { $0 == trackIndex ? trackDuration : tracks[$0].audioTimeline?.duration }
        return ChapterTimeline.bookPosition(trackDurations: durations, trackIndex: trackIndex, position: position)
    }

    var bookRemaining: Double? {
        guard program == nil else { return nil }
        let durations = tracks.indices.map { $0 == trackIndex ? trackDuration : tracks[$0].audioTimeline?.duration }
        return ChapterTimeline.bookRemaining(trackDurations: durations, trackIndex: trackIndex, position: position)
    }

    private func serverChapters(_ track: Int) -> [AudioChapter] {
        guard program == nil, tracks.indices.contains(track) else { return [] }
        return tracks[track].audioTimeline?.chapters ?? []
    }

    init() {
        player.automaticallyWaitsToMinimizeStalling = true
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated { self?.tick(time) }
        }
        observations.append(player.observe(\.timeControlStatus) { [weak self] player, _ in
            let status = player.timeControlStatus
            Task { @MainActor in self?.statusChanged(status) }
        })
        let center = NotificationCenter.default
        notifications.append(center.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] note in
            let item = note.object as? AVPlayerItem
            Task { @MainActor in self?.itemEnded(item) }
        })
        notifications.append(center.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: nil, queue: .main) { [weak self] note in
            let item = note.object as? AVPlayerItem
            Task { @MainActor in
                guard let self, item == nil || item === self.player.currentItem else { return }
                self.failed(.connection)
            }
        })
        notifications.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            Task { @MainActor in self?.interrupted(type: type, options: raw) }
        })
    }

    func load(
        _ publication: ShelfarrCore.Publication,
        server: ServerAddress,
        api: ConsumerAPI,
        sync: ProgressSync,
        start: SavedPosition?,
        localFiles: [String: URL]? = nil
    ) {
        if self.publication != nil || program != nil { recordAndFlush() }
        endReadAlong()
        self.api = api
        self.server = server
        self.sync = sync
        self.publication = publication
        tracks = publication.audioAssets
        let ordered = publication.audioAssets
        let local = localFiles.flatMap { files in ordered.allSatisfy { files[$0.id] != nil } ? files : nil }
        self.localFiles = local ?? [:]
        fromDevice = local != nil
        problem = nil
        configureSession()
        configureRemoteCommands()
        let found = tracks.firstIndex { $0.id == start?.assetId }
        let saved = found == nil ? nil : start
        let at = checkpoints.open(saved, firstTrack: tracks.first?.id ?? "")
        open(track: found ?? 0, at: at, play: true)
    }

    private func configureSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio)
        try? session.setActive(true)
    }

    enum ReadAlongStart { case resume, adopted, deliberate }

    func loadReadAlong(_ program: ReadAlongProgram, listener: ReadAlongListener, server: ServerAddress, api: ConsumerAPI, track: Int, seconds: Double, start: ReadAlongStart) {
        if self.publication != nil || self.program != nil { recordAndFlush() }
        publication = nil
        tracks = []
        localFiles = [:]
        sync = nil
        self.api = api
        self.server = server
        self.program = program
        self.listener = listener
        readAlongActive = true
        fromDevice = program.tracks.allSatisfy { $0.local != nil }
        problem = nil
        configureSession()
        configureRemoteCommands()
        installFineObserver()
        let index = program.tracks.indices.contains(track) ? track : 0
        let saved = SavedPosition(assetId: program.tracks[index].key, positionSeconds: max(0, seconds))
        var at = checkpoints.open(saved, firstTrack: program.tracks[index].key)
        switch start {
        case .resume: break
        case .adopted:
            checkpoints.hold(saved)
            at = max(0, seconds)
        case .deliberate:
            checkpoints.movedDeliberately()
            at = max(0, seconds)
        }
        open(track: index, at: at, play: true)
        if start == .deliberate { recordAndFlush(narrationActivity: true) }
    }

    func readAlongMove(track: Int, seconds: Double, play: Bool) {
        guard let program, program.tracks.indices.contains(track) else { return }
        checkpoints.movedDeliberately()
        if track == trackIndex {
            position = max(0, seconds)
            exactSeek(to: position)
        } else {
            open(track: track, at: max(0, seconds), play: play)
        }
        if play { player.playImmediately(atRate: speed) }
        recordAndFlush(narrationActivity: true)
        updateNowPlaying()
    }

    func stopReadAlong() async {
        guard program != nil else { return }
        recordAndFlush()
        api = nil
        server = nil
        itemStatusObservation = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        loader?.cancelAll()
        loader = nil
        fromDevice = false
        position = 0
        duration = 0
        endReadAlong()
        problem = nil
        setSleepTimer(minutes: nil)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        await lastWrite?.value
    }

    private func endReadAlong() {
        if let fineObserver { player.removeTimeObserver(fineObserver) }
        fineObserver = nil
        program = nil
        listener = nil
        readAlongActive = false
    }

    private func installFineObserver() {
        guard fineObserver == nil else { return }
        fineObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.1, preferredTimescale: 600), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.program != nil, time.isNumeric, !self.seeking else { return }
                self.listener?.narration(at: self.trackIndex, seconds: time.seconds, playing: self.isPlaying)
            }
        }
    }

    func isNarrating(for listener: ReadAlongListener) -> Bool {
        program != nil && self.listener === listener
    }

    private var trackCount: Int { program?.tracks.count ?? tracks.count }

    private func trackKey(_ index: Int) -> String {
        program?.tracks[index].key ?? tracks[index].id
    }

    private var isLoaded: Bool { publication != nil || program != nil }

    private func open(track index: Int, at seconds: Double, play: Bool) {
        guard (0 ..< trackCount).contains(index) else {
            failed(.connection)
            return
        }
        loader?.cancelAll()
        loader = nil
        let asset: AVURLAsset
        if let program {
            let track = program.tracks[index]
            if let file = track.local {
                asset = AVURLAsset(url: file)
            } else if let server, let api, let source = track.remote, server.contains(source) {
                let loader = AuthenticatedAudioLoader(source: source, api: api)
                self.loader = loader
                asset = AVURLAsset(url: loader.assetURL)
                asset.resourceLoader.setDelegate(loader, queue: loader.queue)
            } else {
                failed(.connection)
                return
            }
        } else if let file = localFiles[tracks[index].id] {
            asset = AVURLAsset(url: file)
        } else {
            guard let server, let api, let source = server.resolve(tracks[index].contentUrl), server.contains(source) else {
                failed(.connection)
                return
            }
            let loader = AuthenticatedAudioLoader(source: source, api: api)
            self.loader = loader
            asset = AVURLAsset(url: loader.assetURL)
            asset.resourceLoader.setDelegate(loader, queue: loader.queue)
        }
        let item = AVPlayerItem(asset: asset)
        item.audioTimePitchAlgorithm = .timeDomain
        itemStatusObservation = item.observe(\.status) { [weak self] item, _ in
            let failed = item.status == .failed
            Task { @MainActor in
                guard let self, item === self.player.currentItem else { return }
                if failed { self.failed(.unsupported) }
            }
        }

        trackIndex = index
        position = seconds
        duration = 0
        chapters = serverChapters(index)
        player.replaceCurrentItem(with: item)
        if seconds > 0 { exactSeek(to: seconds) }
        if play {
            player.playImmediately(atRate: speed)
        }
        Task { await loadDetails(asset, track: index) }
        updateNowPlaying()
    }

    private func loadDetails(_ asset: AVURLAsset, track: Int) async {
        if let length = try? await asset.load(.duration),
           trackIndex == track,
           (player.currentItem?.asset as? AVURLAsset) === asset,
           length.isNumeric {
            duration = length.seconds
            updateNowPlaying()
        }
        let groups = (try? await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: Locale.preferredLanguages)) ?? []
        var found: [AudioChapter] = []
        for (index, group) in groups.enumerated() {
            let titles = AVMetadataItem.metadataItems(from: group.items, filteredByIdentifier: .commonIdentifierTitle)
            let title = try? await titles.first?.load(.stringValue)
            let start = group.timeRange.start.seconds
            let end = group.timeRange.end.seconds
            found.append(AudioChapter(id: index, title: title ?? nil, start: start, end: end.isFinite && end > start ? end : nil))
        }
        if trackIndex == track, (player.currentItem?.asset as? AVURLAsset) === asset, serverChapters(track).isEmpty { chapters = found }
    }

    private func exactSeek(to seconds: Double) {
        seeking = true
        seekGeneration += 1
        let generation = seekGeneration
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.seekGeneration == generation else { return }
                self.seeking = false
            }
        }
    }

    private func tick(_ time: CMTime) {
        guard isLoaded, time.isNumeric, !seeking else { return }
        position = time.seconds
        let elapsed = ProcessInfo.processInfo.systemUptime
        if isPlaying, checkpoints.due(at: elapsed) {
            checkpoints.checkpointed(at: elapsed)
            record()
        }
    }

    private func statusChanged(_ status: AVPlayer.TimeControlStatus) {
        let wasPlaying = isPlaying
        isPlaying = status == .playing
        isBuffering = status == .waitingToPlayAtSpecifiedRate
        updateNowPlaying()
        if wasPlaying, status == .paused {
            checkpoints.paused()
            recordAndFlush(narrationActivity: true)
        }
        if program != nil, wasPlaying != isPlaying {
            listener?.narration(at: trackIndex, seconds: position, playing: isPlaying)
        }
    }

    private func itemEnded(_ item: AVPlayerItem?) {
        guard item === player.currentItem else { return }
        if let program {
            if let next = program.next(trackIndex) {
                checkpoints.carriedOn()
                recordAndFlush(narrationActivity: true)
                open(track: next, at: 0, play: true)
                record()
            } else {
                recordAndFlush(narrationActivity: true)
                listener?.narrationEnded()
            }
            return
        }
        if tracks.indices.contains(trackIndex + 1) {
            checkpoints.carriedOn()
            open(track: trackIndex + 1, at: 0, play: true)
            record()
        } else {
            recordAndFlush()
        }
    }

    private func interrupted(type: UInt?, options: UInt) {
        guard type == AVAudioSession.InterruptionType.ended.rawValue, isLoaded else { return }
        if AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) {
            if program != nil, listener?.narrationResumeRequested() == true { return }
            configureSession()
            checkpoints.carriedOn()
            player.playImmediately(atRate: speed)
        }
    }

    private func failed(_ reason: PlaybackProblem) {
        problem = reason
        isBuffering = false
        recordAndFlush()
        if program != nil { listener?.narrationFailed(reason) }
    }

    func togglePlay() {
        if !isPlaying, program != nil, listener?.narrationResumeRequested() == true { return }
        if problem != nil {
            problem = nil
            let at = currentPosition().flatMap { checkpoints.resumed(at: $0) } ?? position
            open(track: trackIndex, at: at, play: true)
        } else if isPlaying {
            player.pause()
        } else {
            resume()
        }
    }

    private func resume() {
        guard !isPlaying, isLoaded else { return }
        if program != nil, listener?.narrationResumeRequested() == true { return }
        configureSession()
        if let current = currentPosition(), let target = checkpoints.resumed(at: current) {
            position = target
            exactSeek(to: target)
            updateNowPlaying()
        }
        player.playImmediately(atRate: speed)
    }

    func seek(to seconds: Double) {
        let target = max(0, duration > 0 ? min(seconds, duration) : seconds)
        checkpoints.movedDeliberately()
        position = target
        exactSeek(to: target)
        record()
        updateNowPlaying()
    }

    func seek(track: Int, to seconds: Double) {
        guard track != trackIndex else { return seek(to: seconds) }
        guard tracks.indices.contains(track) else { return }
        record()
        checkpoints.movedDeliberately()
        open(track: track, at: max(0, seconds), play: isPlaying)
        record()
    }

    func skip(by seconds: Double) {
        seek(to: position + seconds)
    }

    func play() {
        if !isPlaying { togglePlay() }
    }

    func pause() {
        if program != nil { listener?.narrationPauseRequested() }
        player.pause()
    }

    func playTrack(_ index: Int) {
        record()
        checkpoints.movedDeliberately()
        open(track: index, at: 0, play: true)
        record()
    }

    func playChapter(_ chapter: AudioChapter) {
        seek(to: chapter.start)
        player.playImmediately(atRate: speed)
    }

    func setSpeed(_ value: Float) {
        speed = value
        if isPlaying { player.rate = value }
        updateNowPlaying()
    }

    func setSleepTimer(minutes: Int?) {
        sleepTask?.cancel()
        sleepTask = nil
        guard let minutes, minutes > 0 else {
            sleepEndsAt = nil
            return
        }
        sleepEndsAt = Date().addingTimeInterval(TimeInterval(minutes * 60))
        sleepTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(minutes) * 60_000_000_000)
            if Task.isCancelled { return }
            self?.player.pause()
            self?.sleepEndsAt = nil
        }
    }

    func jump(to saved: SavedPosition) {
        guard let index = tracks.firstIndex(where: { $0.id == saved.assetId }) else { return }
        checkpoints.hold(saved)
        open(track: index, at: saved.positionSeconds ?? 0, play: isPlaying)
    }

    func checkpointNow() {
        recordAndFlush()
    }

    func stop(flush: Bool = true) async {
        if program != nil { return await stopReadAlong() }
        let observedAt = ActivityTime.now()
        let last = currentPosition().flatMap { checkpoints.isActivity($0) ? $0 : nil }
        let previousWrite = lastWrite
        let target = sync
        sync = nil
        api = nil
        server = nil
        itemStatusObservation = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        loader?.cancelAll()
        loader = nil
        localFiles = [:]
        fromDevice = false
        publication = nil
        tracks = []
        chapters = []
        position = 0
        duration = 0
        problem = nil
        setSleepTimer(minutes: nil)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        await previousWrite?.value
        if let target {
            if let last { await target.update(last, observedAt: observedAt) }
            if flush { await target.flush() }
        }
    }

    private func currentPosition() -> SavedPosition? {
        guard (0 ..< trackCount).contains(trackIndex), isLoaded else { return nil }
        return SavedPosition(assetId: trackKey(trackIndex), positionSeconds: position)
    }

    private func catchUpPosition() {
        guard isLoaded, !seeking, player.currentItem != nil else { return }
        let time = player.currentTime()
        if time.isNumeric { position = time.seconds }
    }

    private func record() {
        let observedAt = ActivityTime.now()
        catchUpPosition()
        if program != nil {
            guard let saved = currentPosition(), checkpoints.isActivity(saved) else { return }
            listener?.narration(heard: trackIndex, seconds: saved.positionSeconds ?? 0, observedAt: observedAt, flush: false)
            return
        }
        guard let saved = currentPosition(), let sync, checkpoints.isActivity(saved) else { return }
        enqueue { await sync.update(saved, observedAt: observedAt) }
    }

    private func recordAndFlush(narrationActivity: Bool? = nil) {
        let observedAt = ActivityTime.now()
        catchUpPosition()
        if program != nil {
            guard narrationActivity ?? isPlaying,
                  let saved = currentPosition(), checkpoints.isActivity(saved) else {
                listener?.narrationNeedsFlush()
                return
            }
            listener?.narration(heard: trackIndex, seconds: saved.positionSeconds ?? 0, observedAt: observedAt, flush: true)
            return
        }
        guard let sync else { return }
        let saved = currentPosition().flatMap { checkpoints.isActivity($0) ? $0 : nil }
        enqueue {
            if let saved { await sync.update(saved, observedAt: observedAt) }
            await sync.requestFlush()
        }
    }

    private func enqueue(_ work: @escaping @Sendable () async -> Void) {
        let previous = lastWrite
        lastWrite = Task {
            await previous?.value
            await work()
        }
    }

    private func updateNowPlaying() {
        guard let title = publication?.title ?? program?.title else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(speed) : 0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: Double(speed),
        ]
        if let author = publication?.author ?? program?.author { info[MPMediaItemPropertyArtist] = author }
        if program != nil { info[MPMediaItemPropertyAlbumTitle] = "Read along" }
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        if trackCount > 1 {
            info[MPNowPlayingInfoPropertyChapterNumber] = trackIndex + 1
            info[MPNowPlayingInfoPropertyChapterCount] = trackCount
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func configureRemoteCommands() {
        guard !remoteConfigured else { return }
        remoteConfigured = true
        let commands = MPRemoteCommandCenter.shared()
        commands.playCommand.addTarget { [weak self] _ in
            self?.resume()
            return .success
        }
        commands.pauseCommand.addTarget { [weak self] _ in
            self?.pause()
            return .success
        }
        commands.togglePlayPauseCommand.addTarget { [weak self] _ in
            self?.togglePlay()
            return .success
        }
        commands.skipBackwardCommand.preferredIntervals = [NSNumber(value: Self.skipBack)]
        commands.skipBackwardCommand.addTarget { [weak self] _ in
            self?.skip(by: -Self.skipBack)
            return .success
        }
        commands.skipForwardCommand.preferredIntervals = [NSNumber(value: Self.skipForward)]
        commands.skipForwardCommand.addTarget { [weak self] _ in
            self?.skip(by: Self.skipForward)
            return .success
        }
        commands.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            self?.seek(to: event.positionTime)
            return .success
        }
    }
}
