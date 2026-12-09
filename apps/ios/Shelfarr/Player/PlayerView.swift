import ShelfarrCore
import SwiftUI

@MainActor
final class PlayerModel: ObservableObject {
    enum State {
        case loading
        case chooseResume(ShelfarrCore.Publication, local: SavedPosition, server: ReadingProgress)
        case active(notice: String?)
        case failed(Error)
        case noAudio
    }

    @Published private(set) var state = State.loading
    @Published private(set) var syncStatus = SyncStatus.idle

    private let app: AppModel
    private let owner: Session?
    private let publicationId: String
    private let sync: ProgressSync?
    private var localFiles: [String: URL]?

    init(app: AppModel, publicationId: String) {
        self.app = app
        owner = app.session
        self.publicationId = publicationId
        sync = app.progressRegistry()?.sync(for: publicationId)
    }

    func start() async {
        guard let sync, let session = owner, app.isCurrent(session) else {
            state = .failed(APIError.unauthorized)
            return
        }
        await sync.observe { [weak self] status in
            Task { @MainActor in self?.syncStatus = status }
        }
        if app.playback.publication?.id == publicationId {
            state = .active(notice: nil)
            return
        }
        state = .loading
        do {
            var offline = false
            var online: ShelfarrCore.Publication?
            do {
                online = try await app.api(for: session).publication(server: session.server, id: publicationId)
            } catch let error as APIError where error.isPlainOffline {
                offline = true
            }
            guard app.isCurrent(session) else { throw CancellationError() }
            let downloads = app.downloadsForSession()
            var download = await downloads?.ready(publicationId)
            if let current = online, let found = download, !found.matches(current) { download = nil }
            guard let publication = online ?? download?.publication else { throw APIError.offline(certificate: false) }
            if publication.audioAssets.isEmpty {
                state = .noAudio
                return
            }
            if let download { localFiles = await downloads?.fileURLs(download) }
            if offline, localFiles == nil { throw APIError.offline(certificate: false) }
            let notice = offline ? "Playing the download on this device. Your place will sync when you're back online." : nil
            let local = await sync.snapshot()
            switch ResumeDecision.decide(publication: publication, server: publication.progress, local: local, offline: offline) {
            case .beginning:
                await play(publication, nil, baseVersion: 0, notice: notice)
            case let .resume(position, baseVersion, observedAt):
                await play(publication, position, baseVersion: baseVersion, observedAt: observedAt, notice: notice)
            case let .choose(local, server):
                state = .chooseResume(publication, local: local, server: server)
            case let .editionChanged(staleVersion):
                await play(
                    publication,
                    nil,
                    baseVersion: staleVersion,
                    notice: "These audio files were replaced, so your old place doesn't apply. Starting from the beginning."
                )
            }
        } catch is CancellationError {
            return
        } catch {
            state = .failed(error)
        }
    }

    func chooseResume(keepLocal: Bool) async {
        guard case let .chooseResume(publication, local, server) = state else { return }
        let position = keepLocal ? local : SavedPosition(server)
        await sync?.chooseAtOpen(position: position, server: server, keepLocal: keepLocal)
        await play(publication, position, baseVersion: server.version)
    }

    private func play(_ publication: ShelfarrCore.Publication, _ start: SavedPosition?, baseVersion: Int, observedAt: Int64? = nil, notice: String? = nil) async {
        guard let session = owner, app.isCurrent(session), let sync else { return }
        await sync.begin(position: start, baseVersion: baseVersion, observedAt: observedAt, assets: publication.audioAssets.map(\.id))
        app.playback.load(publication, server: session.server, api: app.api(for: session), sync: sync, start: start, localFiles: localFiles)
        state = .active(notice: notice)
    }

    func keepThisPlace() {
        guard let sync else { return }
        Task { await sync.keepLocal() }
    }

    func useOtherPlace() {
        guard let sync else { return }
        let playback = app.playback
        Task {
            if let position = await sync.useServer() { playback.jump(to: position) }
        }
    }
}

struct PlayerView: View {
    @StateObject private var model: PlayerModel
    @ObservedObject private var playback: PlaybackEngine
    @Environment(\.dismiss) private var dismiss
    @State private var sheet: PlayerSheet?
    @State private var goTo: GoToScope?
    private let host: String?

    init(publicationId: String, app: AppModel) {
        _model = StateObject(wrappedValue: PlayerModel(app: app, publicationId: publicationId))
        playback = app.playback
        host = app.session?.server.host
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.down").frame(width: 44, height: 44)
                }
                .tint(Palette.ink)
                .accessibilityLabel("Close player")
                Spacer()
            }
            .padding(.horizontal, 4)
            content
        }
        .background(Palette.background.ignoresSafeArea())
        .task { await model.start() }
        .sheet(item: $sheet) { which in
            PlayerOptionsSheet(which: which, playback: playback).presentationDetents([.medium, .large])
        }
        .sheet(item: $goTo) { scope in
            GoToTimeSheet(scope: scope) { seconds in playback.seek(track: scope.trackIndex, to: seconds) }
                .presentationDetents([.medium])
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.state {
        case .loading:
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case let .chooseResume(_, local, server):
            Color.clear.alert("Where would you like to continue?", isPresented: .constant(true)) {
                Button("Use other device") { Task { await model.chooseResume(keepLocal: false) } }
                Button("Keep this device") { Task { await model.chooseResume(keepLocal: true) } }
            } message: {
                Text(choiceMessage(local, server))
            }
        case let .failed(error):
            let copy = errorCopy(error, host: host)
            MessageState(title: copy.title, message: copy.message, systemImage: "wifi.slash", action: copy.retryable ? "Try again" : nil) {
                Task { await model.start() }
            }
        case .noAudio:
            MessageState(title: "Nothing to play", message: "This publication has no audio file the app can play.")
        case let .active(notice):
            if let publication = playback.publication {
                nowPlaying(publication, notice)
                if case let .conflict(local?, server) = model.syncStatus {
                    Color.clear.frame(height: 0).alert("Where would you like to continue?", isPresented: .constant(true)) {
                        Button("Use other device", action: model.useOtherPlace)
                        Button("Keep this device", action: model.keepThisPlace)
                    } message: {
                        Text(choiceMessage(local, server))
                    }
                }
            } else {
                MessageState(title: "Playback stopped", message: "Open this audiobook again to carry on.")
            }
        }
    }

    private func choiceMessage(_ local: SavedPosition, _ server: ReadingProgress) -> String {
        "This device: \(describePlace(locator: local.locator, seconds: local.positionSeconds))\n"
            + "Other device: \(describePlace(locator: server.locator, seconds: server.positionSeconds))"
    }

    private func nowPlaying(_ publication: ShelfarrCore.Publication, _ notice: String?) -> some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 0) {
                    BookCover(publication: publication, corner: 8)
                        .frame(maxWidth: min(geometry.size.width - 72, geometry.size.height * 0.44, 420))
                    Text(publication.title)
                        .font(Typeface.display(22))
                        .foregroundStyle(Palette.ink)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .padding(.top, 24)
                    if let author = publication.author {
                        Text(author).font(.subheadline).foregroundStyle(Palette.inkMuted).lineLimit(1)
                    }
                    if let line = placeLine {
                        Text(line)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(Palette.accent)
                            .lineLimit(1)
                            .padding(.top, 8)
                            .accessibilityIdentifier("player-place-line")
                            .accessibilityValue(playback.tracks.count > 1 ? "Track \(playback.trackIndex + 1) of \(playback.tracks.count)" : "")
                    }
                    if notice == nil, playback.fromDevice {
                        Label("Playing the download on this device", systemImage: "checkmark.circle")
                            .font(.footnote)
                            .foregroundStyle(Palette.inkMuted)
                            .padding(.top, 10)
                    }
                    if let notice {
                        Text(notice).font(.footnote).foregroundStyle(Palette.inkMuted).multilineTextAlignment(.center).padding(.top, 10)
                    }
                    if let problem = playback.problem {
                        Text(problem.message).font(.footnote).foregroundStyle(Palette.danger).multilineTextAlignment(.center).padding(.top, 10)
                    }
                    if model.syncStatus == .storageFailed {
                        Text(storageFailedMessage)
                            .font(.footnote)
                            .foregroundStyle(Palette.danger)
                            .multilineTextAlignment(.center)
                            .padding(.top, 10)
                            .accessibilityIdentifier("progress-storage-failed")
                    }
                    Scrubber(playback: playback).padding(.top, 16)
                    Button("Go to time") {
                        goTo = GoToScope(
                            trackIndex: playback.trackIndex,
                            chapter: playback.activeChapter,
                            trackDuration: playback.trackDuration,
                            singleFile: playback.tracks.count == 1
                        )
                    }
                    .font(.subheadline.weight(.medium))
                    .tint(Palette.ink)
                    .disabled(playback.trackDuration == nil)
                    .padding(.top, 8)
                    Transport(playback: playback).padding(.top, 8)
                    HStack {
                        Spacer()
                        Button(speedLabel(playback.speed)) { sheet = .speed }
                        Spacer()
                        Button { sheet = .sleep } label: {
                            SleepCountdown(endsAt: playback.sleepEndsAt) { left in
                                if let left {
                                    Label(left, systemImage: "moon.fill")
                                        .font(.subheadline.weight(.medium).monospacedDigit())
                                        .foregroundStyle(Palette.accent)
                                        .accessibilityLabel("Sleep timer, \(left) remaining")
                                } else {
                                    Label("Sleep", systemImage: "moon")
                                }
                            }
                        }
                        Spacer()
                        if playback.tracks.count > 1 || !playback.chapters.isEmpty {
                            Button { sheet = .contents } label: {
                                Label(playback.chapters.isEmpty ? "Tracks" : "Chapters", systemImage: "list.bullet")
                            }
                            Spacer()
                        }
                    }
                    .font(.subheadline.weight(.medium))
                    .tint(Palette.ink)
                    .padding(.top, 20)
                }
                .padding(.horizontal, 28)
                .padding(.bottom, 16)
            }
        }
    }

    private var placeLine: String? {
        if let chapter = playback.activeChapter { return chapter.title }
        if playback.tracks.count > 1 {
            if playback.tracks.indices.contains(playback.trackIndex) {
                let name = ChapterTimeline.trackTitle(playback.tracks[playback.trackIndex].filename)
                if !name.isEmpty { return name }
            }
            return "Track \(playback.trackIndex + 1) of \(playback.tracks.count)"
        }
        return nil
    }
}

let storageFailedMessage = "Couldn't save your place on this device. It will still sync to your server."

func speedLabel(_ speed: Float) -> String {
    let text = String(format: "%.2f", speed)
    let trimmed = text.hasSuffix("0") ? String(text.dropLast()) : text
    return trimmed + "×"
}

private struct ScrubSegment: Equatable {
    let trackIndex: Int
    let start: Double
    let end: Double
    let chapterTitle: String?

    func clamp(_ position: Double) -> Double { min(max(position, start), end) }

    @MainActor static func current(_ playback: PlaybackEngine) -> ScrubSegment? {
        if let chapter = playback.activeChapter, let end = chapter.end {
            return ScrubSegment(trackIndex: playback.trackIndex, start: chapter.start, end: end, chapterTitle: chapter.title)
        }
        guard let duration = playback.trackDuration, duration > 0 else { return nil }
        return ScrubSegment(trackIndex: playback.trackIndex, start: 0, end: duration, chapterTitle: nil)
    }
}

private struct ScrubDrag {
    let segment: ScrubSegment
    var target: Double
}

private struct Scrubber: View {
    @ObservedObject var playback: PlaybackEngine
    @State private var drag: ScrubDrag?

    var body: some View {
        let segment = drag?.segment ?? ScrubSegment.current(playback)
        let shown = drag?.target ?? segment?.clamp(playback.position) ?? playback.position
        let elapsed = segment.map { shown - $0.start } ?? playback.activeChapter?.elapsed(at: shown) ?? shown
        let remaining = segment.map { $0.end - shown }
        let length = segment.map { $0.end - $0.start }
        let inChapter = segment.map { $0.chapterTitle != nil } ?? (playback.activeChapter != nil)
        let unit = inChapter ? "chapter" : "track"
        let showBook = segment?.chapterTitle != nil || playback.activeChapter != nil || playback.tracks.count > 1
        let bookRemaining = showBook ? playback.bookRemaining(track: segment?.trackIndex ?? playback.trackIndex, at: shown) : nil
        let spoken = "\(formatDuration(elapsed)) of \(length.map(formatDuration) ?? "unknown length")"
        VStack(spacing: 4) {
            Slider(
                value: Binding(get: { shown }, set: { value in
                    guard let frozen = drag?.segment ?? segment else { return }
                    drag = ScrubDrag(segment: frozen, target: frozen.clamp(value))
                }),
                in: (segment?.start ?? 0) ... (segment?.end ?? 1),
                onEditingChanged: { editing in
                    if editing {
                        if drag == nil, let segment { drag = ScrubDrag(segment: segment, target: shown) }
                    } else if let finished = drag {
                        playback.seek(track: finished.segment.trackIndex, to: finished.target)
                        drag = nil
                    }
                }
            )
            .disabled(segment == nil)
            .accessibilityLabel("Position")
            .accessibilityValue(segment?.chapterTitle.map { "\(spoken) in \($0)" } ?? spoken)
            HStack(spacing: 0) {
                Text(formatDuration(elapsed))
                    .fixedSize()
                    .accessibilityLabel("\(formatDuration(elapsed)) elapsed in \(unit)")
                Spacer(minLength: 8)
                if let bookRemaining {
                    Text(ListeningTime.bookTimeLeft(bookRemaining))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .accessibilityLabel("\(formatDuration(bookRemaining)) left in book")
                        .accessibilityIdentifier("player-book-time-left")
                    Spacer(minLength: 8)
                }
                Text(remaining.map { "-\(formatDuration($0))" } ?? "--:--")
                    .fixedSize()
                    .accessibilityLabel(remaining.map { "\(formatDuration($0)) left in \(unit)" } ?? "Time left in \(unit) unknown")
            }
            .font(.footnote.monospacedDigit())
            .foregroundStyle(Palette.inkMuted)
        }
    }
}

private struct SleepCountdown<Content: View>: View {
    let endsAt: ContinuousClock.Instant?
    @ViewBuilder let content: (String?) -> Content
    @Environment(\.scenePhase) private var scenePhase
    @State private var tick: UInt64 = 0

    var body: some View {
        let _ = tick
        let remaining = ListeningTime.sleepRemaining(endsAt: endsAt, now: ContinuousClock().now)
        content(remaining.flatMap(ListeningTime.sleepCountdown))
            .task(id: TickKey(endsAt: endsAt, active: scenePhase == .active)) {
                let clock = ContinuousClock()
                while !Task.isCancelled {
                    let current = clock.now
                    guard scenePhase == .active,
                          let endsAt,
                          let wait = ListeningTime.nextTick(endsAt: endsAt, now: current)
                    else { break }
                    try? await clock.sleep(until: current.advanced(by: wait))
                    if Task.isCancelled { break }
                    tick &+= 1
                }
            }
    }

    private struct TickKey: Equatable {
        let endsAt: ContinuousClock.Instant?
        let active: Bool
    }
}

private struct GoToScope: Identifiable {
    let id = UUID()
    let trackIndex: Int
    let chapter: ChapterSpan?
    let trackDuration: Double?
    let singleFile: Bool
}

private struct GoToTimeSheet: View {
    let scope: GoToScope
    let go: (Double) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var inChapter = true

    private var target: GoToTarget {
        GoToTime.resolve(text, chapter: inChapter ? scope.chapter : nil, trackDuration: scope.trackDuration, format: formatDuration)
    }

    private var position: Double? {
        if case let .position(seconds) = target { return seconds }
        return nil
    }

    private var problem: String? {
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty, case let .invalid(message) = target else { return nil }
        return message
    }

    var body: some View {
        NavigationStack {
            Form {
                if scope.chapter != nil {
                    Picker("Measure from", selection: $inChapter) {
                        Text("Chapter start").tag(true)
                        Text(scope.singleFile ? "Book start" : "File start").tag(false)
                    }
                    .pickerStyle(.segmented)
                }
                Section {
                    TextField("M:SS or H:MM:SS", text: $text)
                        .keyboardType(.numbersAndPunctuation)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .onSubmit(submit)
                        .accessibilityLabel("Time")
                } footer: {
                    if let problem {
                        Text(problem).foregroundStyle(Palette.danger)
                    }
                }
            }
            .navigationTitle("Go to time")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Go", action: submit).disabled(position == nil) }
            }
        }
    }

    private func submit() {
        guard let position else { return }
        go(position)
        dismiss()
    }
}

private struct Transport: View {
    @ObservedObject var playback: PlaybackEngine

    private var canStep: Bool { !playback.chapters.isEmpty || playback.tracks.count > 1 }

    var body: some View {
        HStack {
            if canStep {
                Button(action: previous) { Image(systemName: "backward.end").font(.title3).frame(width: 44, height: 44) }
                    .disabled(playback.chapters.isEmpty && playback.trackIndex == 0)
                    .accessibilityLabel("Previous")
            }
            Spacer()
            Button { playback.skip(by: -PlaybackEngine.skipBack) } label: {
                Image(systemName: "gobackward.15").font(.title).frame(width: 56, height: 56)
            }
            .accessibilityLabel("Back 15 seconds")
            Spacer()
            Button(action: playback.togglePlay) {
                ZStack {
                    Circle().fill(Palette.accent)
                    if playback.isBuffering {
                        ProgressView().tint(Palette.onAccent)
                    } else {
                        Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                            .font(.title)
                            .foregroundStyle(Palette.onAccent)
                    }
                }
                .frame(width: 76, height: 76)
            }
            .accessibilityLabel(playback.isPlaying ? "Pause" : "Play")
            .accessibilityIdentifier("player-toggle")
            Spacer()
            Button { playback.skip(by: PlaybackEngine.skipForward) } label: {
                Image(systemName: "goforward.30").font(.title).frame(width: 56, height: 56)
            }
            .accessibilityLabel("Forward 30 seconds")
            Spacer()
            if canStep {
                Button(action: next) { Image(systemName: "forward.end").font(.title3).frame(width: 44, height: 44) }
                    .disabled(!hasNext)
                    .accessibilityLabel("Next")
            }
        }
        .tint(Palette.ink)
    }

    private var hasNext: Bool {
        (playback.chapterIndex ?? -1) + 1 < playback.chapters.count || playback.trackIndex < playback.tracks.count - 1
    }

    private func previous() {
        if !playback.chapters.isEmpty {
            playback.playChapter(playback.chapters[max((playback.chapterIndex ?? 0) - 1, 0)])
        } else {
            playback.playTrack(playback.trackIndex - 1)
        }
    }

    private func next() {
        let index = (playback.chapterIndex ?? -1) + 1
        if playback.chapters.indices.contains(index) {
            playback.playChapter(playback.chapters[index])
        } else {
            playback.playTrack(playback.trackIndex + 1)
        }
    }
}

private enum PlayerSheet: String, Identifiable {
    case contents, speed, sleep
    var id: String { rawValue }
}

private struct PlayerOptionsSheet: View {
    let which: PlayerSheet
    @ObservedObject var playback: PlaybackEngine
    @Environment(\.dismiss) private var dismiss

    private let speeds: [Float] = [0.8, 1, 1.2, 1.5, 1.75, 2, 2.5, 3]
    private let sleepMinutes = [0, 15, 30, 45, 60]

    var body: some View {
        NavigationStack {
            List {
                switch which {
                case .speed:
                    ForEach(speeds, id: \.self) { value in
                        row(speedLabel(value), selected: value == playback.speed) { playback.setSpeed(value) }
                    }
                case .sleep:
                    if playback.sleepEndsAt != nil {
                        SleepCountdown(endsAt: playback.sleepEndsAt) { left in
                            Text(left.map { "Pausing in \($0)" } ?? "Pausing now")
                                .font(.headline.monospacedDigit())
                                .foregroundStyle(Palette.accent)
                                .accessibilityIdentifier("sleep-timer-countdown")
                        }
                        .listRowSeparator(.hidden)
                    }
                    ForEach(sleepMinutes, id: \.self) { minutes in
                        row(sleepLabel(minutes), selected: false) { playback.setSleepTimer(minutes: minutes) }
                    }
                case .contents:
                    if !playback.chapters.isEmpty {
                        ForEach(Array(playback.chapters.enumerated()), id: \.element.id) { index, chapter in
                            let duration = ChapterTimeline.span(playback.chapters, index: index, trackDuration: playback.trackDuration)?.duration
                            row(chapter.title ?? "Chapter \(index + 1)", selected: chapter.id == playback.activeChapter?.chapter.id, duration: duration) {
                                playback.playChapter(chapter)
                            }
                        }
                    }
                    if playback.chapters.isEmpty || playback.tracks.count > 1 {
                        Section {
                            ForEach(Array(playback.tracks.enumerated()), id: \.element.id) { index, asset in
                                let name = ChapterTimeline.trackTitle(asset.filename)
                                row(name.isEmpty ? "Track \(index + 1)" : name, selected: index == playback.trackIndex) {
                                    playback.playTrack(index)
                                }
                            }
                        } header: {
                            if !playback.chapters.isEmpty { Text("Tracks") }
                        }
                    }
                }
            }
            .listStyle(.plain)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var title: String {
        switch which {
        case .speed: return "Playback speed"
        case .sleep: return "Sleep timer"
        case .contents: return playback.chapters.isEmpty ? "Tracks" : "Chapters"
        }
    }

    private func sleepLabel(_ minutes: Int) -> String {
        if minutes > 0 { return "\(minutes) minutes" }
        return playback.sleepEndsAt == nil ? "Off" : "Turn off"
    }

    private func row(_ label: String, selected: Bool, duration: Double? = nil, action: @escaping () -> Void) -> some View {
        Button {
            action()
            dismiss()
        } label: {
            HStack {
                Text(label).foregroundStyle(selected ? Palette.accent : Palette.ink)
                Spacer()
                if let duration { Text(formatDuration(duration)).foregroundStyle(Palette.inkMuted) }
                if selected { Image(systemName: "checkmark").foregroundStyle(Palette.accent) }
            }
        }
    }
}

struct MiniPlayer: View {
    @EnvironmentObject private var playback: PlaybackEngine
    let open: () -> Void

    var body: some View {
        if let publication = playback.publication {
            VStack(spacing: 0) {
                ProgressRule(fraction: playback.duration > 0 ? playback.position / playback.duration : 0)
                HStack(spacing: 12) {
                    BookCover(publication: publication).frame(width: 40)
                    VStack(alignment: .leading) {
                        Text(publication.title).font(Typeface.serifBold(15)).foregroundStyle(Palette.ink).lineLimit(1)
                        if let author = publication.author {
                            Text(author).font(.footnote).foregroundStyle(Palette.inkMuted).lineLimit(1)
                        }
                    }
                    Spacer()
                    Button(action: playback.togglePlay) {
                        Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill").frame(width: 44, height: 44)
                    }
                    .tint(Palette.ink)
                    .accessibilityLabel(playback.isPlaying ? "Pause" : "Play")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            .background(Palette.surface)
            .contentShape(Rectangle())
            .onTapGesture(perform: open)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Now playing: \(publication.title)")
        }
    }
}
