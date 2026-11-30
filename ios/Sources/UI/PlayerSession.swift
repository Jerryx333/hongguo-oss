import Foundation
import AVFoundation
import Combine

@MainActor
final class PlayerSession: ObservableObject {
    let detail: DramaDetail
    let app: AppModel
    let recordsLocalHistory: Bool
    @Published private(set) var index: Int
    @Published private(set) var playID = UUID()
    @Published private(set) var player: AVPlayer?
    @Published private(set) var preparing = false
    @Published private(set) var stage = ""
    @Published private(set) var progress: Double = 0
    @Published private(set) var error: String?
    @Published private(set) var isPlaying = false
    @Published private(set) var buffering = false
    @Published private(set) var position: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var rendered = false
    @Published private(set) var holding = false
    @Published private(set) var endMessage: String?
    /// The picture's display size; zero until the first video format is known.
    @Published private(set) var videoSize: CGSize = .zero
    private var finished = false
    @Published var scrubbing = false
    @Published var previewPosition: Double = 0
    private var requestTask: Task<Void, Never>?
    private var warmTask: Task<Void, Never>?
    private var addressTask: Task<Void, Never>?
    private struct PrefetchedTrack {
        let track: VideoTrack
        let deadline: Date
        var source: ProgressiveSource?
    }
    private var prefetched: [Int: PrefetchedTrack] = [:]
    private var addressPrefetchStarted = false
    private var pausedByUser = false
    private var currentURL: URL?
    private var foregroundReadAhead = true
    private var currentStream: ProgressivePlayback?
    private var periodic: Any?
    private var observations: [NSKeyValueObservation] = []
    private var notifications: [NSObjectProtocol] = []
    private var prefetchStarted = false
    private var stopped = false
    private var lastSave = Date.distantPast
    private var resumeAfterGesture = false
    /// Set by the player screen: episode changes slide like a page instead of cutting. Cleared on stop to break the cycle.
    var onSlide: (@MainActor (Int) -> Void)?
    private let initialPosition: Double
    private let accountToken: UUID
    var episode: Episode { detail.episodes[index] }

    init(request: PlaybackRequest, app: AppModel) {
        detail = request.detail; index = request.index; initialPosition = request.position
        recordsLocalHistory = request.recordsLocalHistory; self.app = app
        accountToken = AccountService.shared.playbackToken
    }

    func start() { stopped = false; load(index: index, startAt: initialPosition) }

    func load(index target: Int, startAt: Double? = nil) {
        guard detail.episodes.indices.contains(target), !stopped else { return }
        saveProgress(flush: true)
        requestTask?.cancel()
        let nextEpisode = detail.episodes[target]
        let seriesID = detail.drama.id
        let prefetched = self.prefetched.removeValue(forKey: target)
        let cached = prefetched.flatMap { $0.deadline > Date() ? $0 : nil }
        if cached == nil, let source = prefetched?.source { Task { await source.close() } }
        cancelWarm()
        prunePrefetch(around: target)
        releasePlayer()
        index = target; playID = UUID(); resumeAfterGesture = false
        let ticket = playID
        let saved = startAt ?? (recordsLocalHistory ? app.library.progress(for: seriesID).flatMap { $0.episodeID == nextEpisode.id ? $0.position : nil } : nil) ?? 0
        position = saved; duration = 0; previewPosition = saved
        preparing = true; stage = "正在获取播放地址"; progress = 0; error = nil
        rendered = false; endMessage = nil; holding = false; videoSize = .zero; scrubbing = false; prefetchStarted = false; addressPrefetchStarted = false; pausedByUser = false; finished = false
        requestTask = Task { [weak self] in
            guard let self else { await cached?.source?.close(); return }
            let report: @Sendable (String, Double) -> Void = { [weak self] name, fraction in
                Task { @MainActor in
                    guard let self, self.playID == ticket, !self.stopped else { return }
                    self.stage = name; self.progress = fraction.isFinite ? min(max(fraction, 0), 1) : 0
                }
            }
            do {
                if let source = cached?.source {
                    try await self.installProgressive(source: source, report: report, startAt: saved, ticket: ticket)
                    return
                }
                if let cached {
                    do {
                        try await self.open(track: cached.track, episodeID: nextEpisode.id, report: report, startAt: saved, ticket: ticket)
                        return
                    } catch { try Task.checkCancellation() }
                }
                let track = try await DramaAPI.shared.track(episodeID: nextEpisode.id, seriesID: seriesID)
                try await self.open(track: track, episodeID: nextEpisode.id, report: report, startAt: saved, ticket: ticket)
            } catch is CancellationError {}
            catch {
                guard self.playID == ticket, !self.stopped else { return }
                self.preparing = false; self.error = friendlyError(error); self.stage = "准备失败"
            }
        }
    }

    private func open(track: VideoTrack, episodeID: String, report: @escaping @Sendable (String, Double) -> Void,
                      startAt: Double, ticket: UUID) async throws {
        try Task.checkCancellation()
        if let url = try await MediaPreparer.shared.cachedPlayback(track: track, episodeID: episodeID) {
            await MediaPreparer.shared.pin(url)
            guard playID == ticket, !stopped, !Task.isCancelled else {
                await MediaPreparer.shared.unpin(url)
                throw CancellationError()
            }
            currentURL = url; progress = 1
            install(item: AVPlayerItem(url: url), startAt: startAt, ticket: ticket)
        } else {
            let source = try await ProgressiveSource.open(track: track, episodeID: episodeID, progress: report)
            try await installProgressive(source: source, report: report, startAt: startAt, ticket: ticket)
        }
    }

    private func installProgressive(source: ProgressiveSource, report: @escaping @Sendable (String, Double) -> Void,
                                    startAt: Double, ticket: UUID) async throws {
        let stream = await ProgressivePlayback.make(source: source)
        guard playID == ticket, !stopped, !Task.isCancelled else { stream.close(); throw CancellationError() }
        await source.activate(readAhead: foregroundReadAhead, progress: report)
        guard playID == ticket, !stopped, !Task.isCancelled else { stream.close(); throw CancellationError() }
        currentStream = stream
        let item = AVPlayerItem(asset: stream.asset)
        item.preferredForwardBufferDuration = 3
        install(item: item, startAt: startAt, ticket: ticket)
    }

    private func install(item: AVPlayerItem, startAt: Double, ticket: UUID) {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        let next = AVPlayer(playerItem: item)
        next.automaticallyWaitsToMinimizeStalling = currentStream == nil
        player = next; preparing = false; buffering = true
        observations.append(item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.playID == ticket else { return }
                if item.status == .failed { self.error = "视频播放失败，请重试或选择其他集。"; self.buffering = false; self.isPlaying = false; self.currentStream?.pause() }
                let length = item.duration.seconds
                if length.isFinite && length > 0 { self.duration = length }
            }
        })
        observations.append(item.observe(\.presentationSize, options: [.initial, .new]) { [weak self] item, _ in
            let size = item.presentationSize
            Task { @MainActor in guard let self, self.playID == ticket, size.width > 0, size.height > 0 else { return }; self.videoSize = size }
        })
        observations.append(next.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, _ in
            Task { @MainActor in guard let self, self.playID == ticket else { return }; self.isPlaying = player.timeControlStatus == .playing; self.buffering = player.timeControlStatus == .waitingToPlayAtSpecifiedRate; if !self.isPlaying { self.endHold() } }
        })
        periodic = next.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self, self.playID == ticket else { return }
                let now = time.seconds
                if now.isFinite { self.position = max(0, now) }
                let total = self.player?.currentItem?.duration.seconds ?? 0
                if total.isFinite && total > 0 { self.duration = total }
                if Date().timeIntervalSince(self.lastSave) > 5 { self.saveProgress() }
                self.prefetchIfReady()
            }
        }
        notifications.append(NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in Task { @MainActor in guard let self, self.playID == ticket else { return }; self.ended() } })
        notifications.append(NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] _ in Task { @MainActor in guard let self, self.playID == ticket else { return }; self.error = "视频播放中断，请重试或选择其他集。"; self.pause() } })
        notifications.append(NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] _ in Task { @MainActor in self?.pause(); self?.saveProgress(flush: true) } })
        let position = CMTime(seconds: max(0, startAt), preferredTimescale: 600)
        next.seek(to: position, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in guard let self, self.playID == ticket, !self.stopped else { return }; self.player?.playImmediately(atRate: self.app.speed) }
        }
    }

    func firstFrame(ticket: UUID) {
        guard ticket == playID, !rendered, let player, !stopped else { return }
        rendered = true; buffering = false
        prefetchIfReady()
        if recordsLocalHistory {
            let value = player.currentTime().seconds
            app.library.record(drama: detail.drama, episode: episode, position: value.isFinite ? max(0, value) : position)
            app.library.flush()
        }
    }

    func toggle() { if finished { load(index: index, startAt: 0) } else if isPlaying || (player?.rate ?? 0) > 0 { pause() } else { pausedByUser = false; endHold(); endMessage = nil; currentStream?.resume(); player?.playImmediately(atRate: app.speed) } }
    func pause() { pausedByUser = true; cancelWarm(); endHold(); player?.pause(); currentStream?.pause(); isPlaying = false; saveProgress(flush: true) }
    /// A drag across the full width moves through the whole episode, or through this much of a longer one.
    nonisolated static let dragSeekSpan: Double = 180
    /// Where a sideways drag of `fraction` of the width (negative to the left) lands from `start`, held a second short of the end.
    nonisolated static func dragSeekTarget(start: Double, duration: Double, fraction: Double) -> Double {
        guard duration > 0 else { return start }
        return min(max(0, start + min(duration, dragSeekSpan) * fraction), max(0, duration - 1))
    }
    /// A sideways drag across the picture previews like the slider; releasing seeks only when the position really moved.
    func beginDragSeek() -> Bool {
        // A seek starts from a hold, so a 2× hold in progress is ended (by setSeeking) rather than refused.
        guard player != nil, rendered, !scrubbing, duration > 0, error == nil else { return false }
        setSeeking(true); return true
    }
    func endDragSeek(from start: Double, commit: Bool) {
        guard scrubbing else { return }
        if commit, abs(previewPosition - start) > 0.2 { setSeeking(false) } else { scrubbing = false }
    }
    func setSpeed(_ speed: Float) { app.speed = speed; holding = false; if isPlaying { player?.rate = speed } }
    func beginHold() { guard isPlaying, rendered, !scrubbing, !holding else { return }; holding = true; player?.rate = 2; Haptics.holdSpeedBegan() }
    func endHold() { guard holding else { return }; holding = false; if (player?.rate ?? 0) > 0 { player?.rate = app.speed } }
    func setSeeking(_ editing: Bool) {
        endHold()
        if editing { previewPosition = position; scrubbing = true }
        else { scrubbing = false; finished = false; endMessage = nil; currentStream?.seek(); player?.seek(to: CMTime(seconds: max(0, previewPosition), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero); position = previewPosition; saveProgress() }
    }
    func next() { guard index + 1 < detail.episodes.count else { endMessage = "已到最后一集"; return }; go(to: index + 1) }
    func previous() { guard index > 0 else { endMessage = "已经是第一集"; return }; go(to: index - 1) }
    /// Buttons, autoplay and the episode sheet all switch through here, so they slide like a user swipe when a screen is attached.
    func go(to target: Int) {
        guard detail.episodes.indices.contains(target), target != index, !stopped else { return }
        if let onSlide { onSlide(target) } else { load(index: target, startAt: 0) }
    }
    /// A page drag or slide pauses the picture without changing the user's pause intent; coming back to the same episode resumes it.
    func holdForGesture() {
        endHold()
        if !resumeAfterGesture { resumeAfterGesture = isPlaying || (player?.rate ?? 0) > 0 }
        player?.pause()
        if resumeAfterGesture { currentStream?.pause() }
    }
    func releaseGesture() {
        let resume = resumeAfterGesture; resumeAfterGesture = false
        guard resume, !stopped, !finished, error == nil, let player else { return }
        endMessage = nil; currentStream?.resume(); player.playImmediately(atRate: app.speed)
    }
    func retry() { load(index: index, startAt: position) }
    func suspend() {
        resumeAfterGesture = false; pause(); saveProgress(flush: true); cancelWarm()
        if preparing { requestTask?.cancel(); playID = UUID(); preparing = false; error = "播放准备已暂停，回到前台后可重试。" }
    }
    func setForegroundReadAhead(_ allowed: Bool) {
        foregroundReadAhead = allowed
        currentStream?.setReadAheadAllowed(allowed)
        if !allowed { cancelWarm(); discardPrefetchSources() }
    }
    func qualityChanged() { cancelWarm(); discardPrefetchSources(); prefetched.removeAll() }
    func preferencesChanged() { if !app.preloadNext { cancelWarm(); discardPrefetchSources() } }

    private func ended() {
        if rendered { AccountService.shared.observePlayback(drama: detail.drama, episode: episode, position: duration, duration: duration, token: accountToken, force: true) }
        cancelWarm(); endHold(); currentStream?.pause(); isPlaying = false; position = 0; finished = true
        if recordsLocalHistory { app.library.updatePosition(dramaID: detail.drama.id, episodeID: episode.id, position: 0); app.library.flush() }
        if index + 1 < detail.episodes.count { if app.autoNext { next() } else { endMessage = "本集已播完，上滑观看下一集" } }
        else { endMessage = "已播完最后一集"; Task { await advanceSeason() } }
    }

    /// After the last episode, continues with the next season when it is on line and autoplay is on.
    private func advanceSeason() async {
        guard let works = try? await DramaAPI.shared.related(id: detail.drama.id), let next = RelatedWorks.nextSeason(works), !stopped, finished else { return }
        if next.upcoming {
            let release = (try? await DramaAPI.shared.upcomingRelease(id: next.id, title: next.drama.title)) ?? ""
            guard !stopped, finished else { return }
            endMessage = "已播完最后一集，\(next.season)\(release.isEmpty ? "待上线" : release)，可在详情页预约"
        }
        else if app.autoNext { app.play(next.drama) }
        else { endMessage = "已播完最后一集，\(next.season)可在详情页观看" }
    }

    private func prefetchIfReady() {
        guard foregroundReadAhead, rendered, !pausedByUser, !finished,
              isPlaying || (player?.rate ?? 0) > 0 else { return }
        let targets = [index + 1, index + 2, index + 3, index - 1].filter(detail.episodes.indices.contains)
        let fetchAddresses = !addressPrefetchStarted
        let fetchData = app.preloadNext && !prefetchStarted && (currentStream == nil || progress >= 1)
        guard fetchAddresses || fetchData else { return }
        addressPrefetchStarted = true
        if fetchData { prefetchStarted = true }
        let previous = warmTask
        let task = Task { [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled else { return }
            for target in targets {
                guard !Task.isCancelled else { return }
                if self.prefetched[target]?.deadline ?? .distantPast <= Date() {
                    if let source = self.prefetched.removeValue(forKey: target)?.source { await source.close() }
                    guard !Task.isCancelled else { return }
                    let episodeID = self.detail.episodes[target].id
                    guard let track = try? await DramaAPI.shared.track(episodeID: episodeID, seriesID: self.detail.drama.id),
                          !Task.isCancelled else { continue }
                    self.prefetched[target] = PrefetchedTrack(track: track, deadline: track.prefetchDeadline())
                }
            }
            guard fetchData else { return }
            for target in targets.prefix(2) where target > self.index {
                guard !Task.isCancelled else { return }
                guard let entry = self.prefetched[target], entry.deadline > Date(), entry.source == nil else { continue }
                let episodeID = self.detail.episodes[target].id
                guard let source = try? await ProgressiveSource.open(track: entry.track, episodeID: episodeID, prefetch: true) else { continue }
                guard !Task.isCancelled, entry.deadline > Date() else { await source.close(); continue }
                self.prefetched[target]?.source = source
            }
        }
        warmTask = task
        if fetchAddresses { addressTask = task }
    }

    private func cancelWarm() {
        warmTask?.cancel(); addressTask?.cancel()
        addressPrefetchStarted = false
        prefetchStarted = false
    }

    private func prunePrefetch(around target: Int) {
        for key in Array(prefetched.keys) where key < target - 1 || key > target + 3 {
            if let source = prefetched.removeValue(forKey: key)?.source { Task { await source.close() } }
        }
    }

    private func discardPrefetchSources() {
        for key in Array(prefetched.keys) {
            if let source = prefetched[key]?.source { Task { await source.close() } }
            prefetched[key]?.source = nil
        }
    }

    private func saveProgress(flush: Bool = false) {
        guard rendered, !finished else { return }
        let value = player?.currentTime().seconds ?? position
        let current = value.isFinite ? max(0, value) : position
        if recordsLocalHistory {
            app.library.updatePosition(dramaID: detail.drama.id, episodeID: episode.id, position: current)
            if flush { app.library.flush() }
        }
        AccountService.shared.observePlayback(drama: detail.drama, episode: episode, position: current, duration: duration, token: accountToken, force: flush)
        lastSave = Date()
    }

    private func releasePlayer() {
        endHold(); player?.pause()
        if let periodic, let player { player.removeTimeObserver(periodic) }; periodic = nil
        observations.removeAll(); notifications.forEach { NotificationCenter.default.removeObserver($0) }; notifications.removeAll()
        player?.replaceCurrentItem(with: nil); player = nil; isPlaying = false; buffering = false
        currentStream?.close(); currentStream = nil
        if let url = currentURL { Task { await MediaPreparer.shared.unpin(url) } }; currentURL = nil
    }

    func stop() { guard !stopped else { return }; saveProgress(flush: true); stopped = true; onSlide = nil; resumeAfterGesture = false; requestTask?.cancel(); requestTask = nil; cancelWarm(); discardPrefetchSources(); prefetched.removeAll(); playID = UUID(); releasePlayer(); try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
}
