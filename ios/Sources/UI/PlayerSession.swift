import Foundation
import AVFoundation
import Combine
import UIKit
import CoreImage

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
    private var prerollTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var cacheTask: Task<Void, Never>?
    private var watchdog = PlaybackWatchdog()
    private var stallStart: (Date, TimeInterval, Double, String)?
    private var currentTrack: VideoTrack?
    private static let routeKey = "playback.lastCDNRoute"
    private static var routes: [String: String] {
        UserDefaults.standard.dictionary(forKey: routeKey) as? [String: String] ?? [:]
    }
    private var retrying = false
    private var recoveryPending = false
    private var seekID = UUID()
    private var seeking = false
    private var pendingRate: Float?
    private var output: AVPlayerItemVideoOutput?
    private let imageContext = CIContext()
    @Published private(set) var transitionFrame: UIImage?
    private var warmed: Warmed?
    private struct Warmed {
        let index: Int
        let track: VideoTrack
        let deadline: Date
        let stream: ProgressivePlayback
        let player: AVPlayer
    }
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
        load(index: target, startAt: startAt, recovery: nil)
    }

    private func load(index target: Int, startAt: Double?, recovery: VideoTrack?, recovering: Bool = false) {
        guard detail.episodes.indices.contains(target), !stopped else { return }
        if !recovering { watchdog = PlaybackWatchdog() }
        retrying = recovering
        recoveryPending = false
        if rendered { captureFrame() }
        finishStall(action: recovering ? "重新打开本集" : "切集或重新播放")
        saveProgress(flush: true)
        requestTask?.cancel()
        let nextEpisode = detail.episodes[target]
        let seriesID = detail.drama.id
        let ready = recovering ? nil : warmed.flatMap { $0.index == target && $0.deadline > Date() && $0.player.currentItem?.status != .failed ? $0 : nil }
        if let ready {
            ready.player.cancelPendingPrerolls()
            warmed = nil
        }
        let prefetched = self.prefetched.removeValue(forKey: target)
        let cached = recovering ? nil : prefetched.flatMap { $0.deadline > Date() ? $0 : nil }
        if cached == nil, let source = prefetched?.source { Task { await source.close() } }
        cancelWarm()
        prunePrefetch(around: target)
        releasePlayer()
        currentTrack = nil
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
                if let ready, !recovering {
                    await cached?.source?.close()
                    try await self.installProgressive(source: ready.stream.source, track: ready.track, stream: ready.stream,
                                                      warmedPlayer: ready.player, report: report, startAt: saved, ticket: ticket)
                    return
                }
                if let recovery {
                    await cached?.source?.close()
                    try await self.open(track: recovery, episodeID: nextEpisode.id, report: report,
                                        startAt: saved, ticket: ticket, preferPrimary: true)
                    return
                }
                if !recovering, let cached, let source = cached.source {
                    try await self.installProgressive(source: source, track: cached.track, report: report, startAt: saved, ticket: ticket)
                    return
                }
                if !recovering, let cached {
                    do {
                        try await self.open(track: cached.track, episodeID: nextEpisode.id, report: report, startAt: saved, ticket: ticket)
                        return
                    } catch { try Task.checkCancellation() }
                }
                let fetched = try await DramaAPI.shared.track(episodeID: nextEpisode.id, seriesID: seriesID)
                let route = Self.routes[seriesID]
                try await self.open(track: fetched.preferringRoute(route), episodeID: nextEpisode.id, report: report,
                                    startAt: saved, ticket: ticket, preferPrimary: route != nil)
            } catch is CancellationError {}
            catch {
                guard self.playID == ticket, !self.stopped else { return }
                if self.retrying, let next = self.watchdog.nextRecovery() {
                    await self.recover(next)
                    return
                }
                self.preparing = false; self.error = friendlyError(error); self.stage = "准备失败"
            }
        }
    }

    private func open(track: VideoTrack, episodeID: String, report: @escaping @Sendable (String, Double) -> Void,
                      startAt: Double, ticket: UUID, preferPrimary: Bool = false) async throws {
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
            guard track.playbackExpiry.map({ $0 > Date() }) ?? true else { throw MediaError.unavailable }
            let source = try await ProgressiveSource.open(track: track, episodeID: episodeID, preferPrimary: preferPrimary, progress: report)
            try await installProgressive(source: source, track: track, report: report, startAt: startAt, ticket: ticket)
        }
    }

    private func installProgressive(source: ProgressiveSource, track: VideoTrack, stream prepared: ProgressivePlayback? = nil,
                                    warmedPlayer: AVPlayer? = nil, report: @escaping @Sendable (String, Double) -> Void,
                                    startAt: Double, ticket: UUID) async throws {
        let stream: ProgressivePlayback
        if let prepared { stream = prepared }
        else { stream = try await ProgressivePlayback.make(source: source) }
        guard playID == ticket, !stopped, !Task.isCancelled else { stream.close(); throw CancellationError() }
        await source.activate(readAhead: foregroundReadAhead, onDemandMiss: { [weak self] in
            Task { @MainActor in
                guard let self, self.playID == ticket, self.rendered else { return }
                if self.warmed != nil || self.warmTask != nil { self.cancelWarm() }
            }
        }, progress: report)
        guard playID == ticket, !stopped, !Task.isCancelled else { stream.close(); throw CancellationError() }
        currentTrack = track
        currentStream = stream
        let next = warmedPlayer ?? AVPlayer(playerItem: AVPlayerItem(url: stream.url))
        next.isMuted = false
        guard let item = next.currentItem else { stream.close(); throw MediaError.unavailable }
        install(item: item, startAt: startAt, ticket: ticket, prepared: next, skipSeek: warmedPlayer != nil && startAt == 0)
        let episodeID = episode.id
        cacheTask = Task(priority: .utility) { [weak self] in
            try? await stream.cacheCompleted(track: track, episodeID: episodeID)
            if let host = await source.selectedRoute()?.host?.lowercased(), let self, self.playID == ticket, !Task.isCancelled {
                Self.rememberRoute(host, for: self.detail.drama.id)
            }
        }
    }

    private func install(item: AVPlayerItem, startAt: Double, ticket: UUID, prepared: AVPlayer? = nil, skipSeek: Bool = false) {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        let next = prepared ?? AVPlayer(playerItem: item)
        next.automaticallyWaitsToMinimizeStalling = true
        let videoOutput = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        item.add(videoOutput)
        output = videoOutput
        player = next; preparing = false; buffering = true
        observations.append(item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.playID == ticket else { return }
                if item.status == .failed { await self.playbackFailed(); return }
                let length = item.duration.seconds
                if length.isFinite && length > 0 { self.duration = length }
            }
        })
        observations.append(item.observe(\.presentationSize, options: [.initial, .new]) { [weak self] item, _ in
            let size = item.presentationSize
            Task { @MainActor in guard let self, self.playID == ticket, size.width > 0, size.height > 0 else { return }; self.videoSize = size }
        })
        observations.append(next.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, _ in
            Task { @MainActor in guard let self, self.playID == ticket else { return }; self.isPlaying = player.timeControlStatus == .playing; self.buffering = player.timeControlStatus == .waitingToPlayAtSpecifiedRate; if !self.isPlaying { self.endHold() }; await self.samplePlayback() }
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
        notifications.append(NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] _ in Task { @MainActor in guard let self, self.playID == ticket else { return }; await self.playbackFailed() } })
        notifications.append(NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] _ in Task { @MainActor in self?.pause(); self?.saveProgress(flush: true) } })
        if skipSeek || startAt == 0 { setRate(app.speed) }
        else { seek(to: startAt, then: app.speed) }
        watchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.playID == ticket, !Task.isCancelled else { return }
                await self.samplePlayback()
            }
        }
    }

    private func setRate(_ rate: Float) {
        if seeking { pendingRate = rate; if rate != 0 { return } }
        if rate == 0 { player?.pause() }
        else if let player { player.defaultRate = rate; player.play() }
    }

    private func seek(to seconds: Double, then rate: Float? = nil) {
        guard let player else { return }
        seekID = UUID()
        let id = seekID
        seeking = true
        if let rate { pendingRate = rate }
        player.currentItem?.cancelPendingSeeks()
        player.seek(to: CMTime(seconds: max(0, seconds), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.seekID == id else { return }
                self.seeking = false
                if let rate = self.pendingRate { self.pendingRate = nil; self.setRate(rate) }
            }
        }
    }

    private func captureFrame() {
        guard let output, let player,
              let buffer = output.copyPixelBuffer(forItemTime: player.currentTime(), itemTimeForDisplay: nil) else { return }
        let image = CIImage(cvPixelBuffer: buffer)
        if let frame = imageContext.createCGImage(image, from: image.extent) { transitionFrame = UIImage(cgImage: frame) }
    }

    private static func rememberRoute(_ host: String, for seriesID: String) {
        var latest = routes
        if latest[seriesID] == host { return }
        if latest.count >= 100, latest[seriesID] == nil, let evicted = latest.keys.first {
            latest.removeValue(forKey: evicted)
        }
        latest[seriesID] = host
        UserDefaults.standard.set(latest, forKey: routeKey)
    }

    private func samplePlayback() async {
        guard let player, error == nil, !recoveryPending else { return }
        let waiting = player.timeControlStatus == .waitingToPlayAtSpecifiedRate && !pausedByUser && !finished && !scrubbing && !seeking && !resumeAfterGesture
        let uptime = ProcessInfo.processInfo.systemUptime
        let current = player.currentTime().seconds
        let offset = current.isFinite ? current : position
        if waiting, stallStart == nil {
            let expired = currentTrack?.playbackExpiry.map { $0 <= Date() } ?? false
            let reason: String
            if expired { reason = "地址过期" }
            else if (player.currentItem?.error as NSError?)?.domain == NSURLErrorDomain { reason = "网络" }
            else if player.currentItem?.isPlaybackBufferEmpty == true, progress < 1 { reason = "缺数据" }
            else { reason = progress >= 1 ? "解码或系统缓冲" : "网络或系统缓冲" }
            stallStart = (Date(), uptime, offset, reason)
            cancelWarm()
        } else if !waiting {
            finishStall(action: player.timeControlStatus == .playing ? "自动恢复" : "暂停等待")
            if player.timeControlStatus == .playing { retrying = false }
        }
        if let action = watchdog.sample(waiting: waiting, position: offset, now: uptime) {
            await recover(action)
        } else if watchdog.exhausted {
            finishStall(action: "已达到恢复上限")
            error = "视频等待超时，请重试或选择其他集。"
            buffering = false
            pause()
        }
    }

    private func recover(_ action: PlaybackWatchdog.Action) async {
        guard !recoveryPending else { return }
        recoveryPending = true
        let ticket = playID
        cancelWarm()
        let current = player?.currentTime().seconds ?? position
        let offset = current.isFinite ? current : position
        var backup: VideoTrack?
        if action == .backup, let track = currentTrack, track.playbackExpiry.map({ $0 > Date() }) ?? true {
            let route = await currentStream?.source.selectedRoute()
            backup = track.switchingRoute(from: route ?? track.url)
        }
        guard playID == ticket else { return }
        recoveryPending = false
        guard !stopped, !pausedByUser else { return }
        finishStall(action: backup == nil ? "重新获取播放地址" : "尝试备用线路")
        load(index: index, startAt: offset, recovery: backup, recovering: true)
    }

    private func playbackFailed() async {
        guard error == nil, !recoveryPending else { return }
        finishStall(action: "播放器报错，尝试恢复")
        if let action = watchdog.nextRecovery() { await recover(action) }
        else { error = "视频播放中断，请重试或选择其他集。"; pause() }
    }

    private func finishStall(action: String) {
        guard let (date, uptime, offset, reason) = stallStart else { return }
        stallStart = nil
        PlaybackDiagnostics.append(PlaybackStall(time: date, drama: detail.drama.title, episode: episode.title,
                                                 position: offset, reason: reason,
                                                 duration: ProcessInfo.processInfo.systemUptime - uptime, action: action))
    }

    func firstFrame(ticket: UUID) {
        guard ticket == playID, !rendered, let player, !stopped else { return }
        rendered = true; buffering = false
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            if let self, self.playID == ticket { self.transitionFrame = nil }
        }
        prefetchIfReady()
        if let source = currentStream?.source {
            Task { [weak self] in
                guard let host = await source.selectedRoute()?.host?.lowercased(), let self, self.playID == ticket else { return }
                Self.rememberRoute(host, for: self.detail.drama.id)
            }
        }
        if recordsLocalHistory {
            let value = player.currentTime().seconds
            app.library.record(drama: detail.drama, episode: episode, position: value.isFinite ? max(0, value) : position)
            app.library.flush()
        }
    }

    func toggle() { if finished { load(index: index, startAt: 0) } else if isPlaying || (player?.rate ?? 0) > 0 { pause() } else { pausedByUser = false; endHold(); endMessage = nil; currentStream?.resume(); setRate(app.speed) } }
    func pause() { pausedByUser = true; cancelWarm(); endHold(); setRate(0); currentStream?.pause(); isPlaying = false; saveProgress(flush: true) }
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
    func setSpeed(_ speed: Float) { app.speed = speed; holding = false; if isPlaying { setRate(speed) } }
    func beginHold() { guard isPlaying, rendered, !scrubbing, !holding else { return }; holding = true; setRate(2); Haptics.holdSpeedBegan() }
    func endHold() { guard holding else { return }; holding = false; if (player?.rate ?? 0) > 0 { setRate(app.speed) } }
    func setSeeking(_ editing: Bool) {
        endHold()
        if editing { previewPosition = position; scrubbing = true }
        else { cancelWarm(); scrubbing = false; finished = false; endMessage = nil; currentStream?.seek(); seek(to: previewPosition); position = previewPosition; saveProgress() }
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
        if rendered { captureFrame() }
        endHold()
        if !resumeAfterGesture { resumeAfterGesture = isPlaying || (player?.rate ?? 0) > 0 }
        setRate(0)
        if resumeAfterGesture { currentStream?.pause() }
    }
    func releaseGesture() {
        let resume = resumeAfterGesture; resumeAfterGesture = false
        if rendered { transitionFrame = nil }
        guard resume, !stopped, !finished, error == nil, player != nil else { return }
        endMessage = nil; currentStream?.resume(); setRate(app.speed)
    }
    func retry() { load(index: index, startAt: position) }
    func suspend() {
        resumeAfterGesture = false; pause(); saveProgress(flush: true); cancelWarm()
        if preparing { requestTask?.cancel(); playID = UUID(); preparing = false; error = "播放准备已暂停，回到前台后可重试。" }
    }
    func setForegroundReadAhead(_ allowed: Bool) {
        foregroundReadAhead = allowed
        currentStream?.setReadAheadAllowed(allowed)
        if !allowed { cancelWarm() }
    }
    func qualityChanged() { cancelWarm(); prefetched.removeAll() }
    func preferencesChanged() { if !app.preloadNext { cancelWarm() } }

    private func ended() {
        if rendered { AccountService.shared.observePlayback(drama: detail.drama, episode: episode, position: duration, duration: duration, token: accountToken, force: true) }
        endHold(); currentStream?.pause(); isPlaying = false; position = 0; finished = true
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
              player?.timeControlStatus == .playing else { return }
        guard !retrying, !buffering else { return }
        let targets = [index + 1, index + 2].filter(detail.episodes.indices.contains)
        let lead = player?.currentItem?.loadedTimeRanges.compactMap { value -> Double? in
            let range = value.timeRangeValue
            guard range.start.seconds <= position + 0.1 else { return nil }
            return CMTimeRangeGetEnd(range).seconds - position
        }.max() ?? 0
        let fetchAddresses = !addressPrefetchStarted
        let fetchData = app.preloadNext && !prefetchStarted && (currentStream == nil || progress >= 1 || lead >= 5)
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
                    let preferred = track.preferringRoute(Self.routes[self.detail.drama.id])
                    self.prefetched[target] = PrefetchedTrack(track: preferred, deadline: track.prefetchDeadline())
                }
            }
            guard fetchData else { return }
            for target in targets.prefix(2) where target > self.index {
                guard !Task.isCancelled else { return }
                guard let entry = self.prefetched[target], entry.deadline > Date(), entry.source == nil else { continue }
                let episodeID = self.detail.episodes[target].id
                guard let source = try? await ProgressiveSource.open(track: entry.track, episodeID: episodeID, prefetch: true, preferPrimary: Self.routes[self.detail.drama.id] != nil) else { continue }
                guard !Task.isCancelled, entry.deadline > Date() else { await source.close(); continue }
                if target == self.index + 1, let stream = try? await ProgressivePlayback.make(source: source) {
                    guard !Task.isCancelled else { stream.close(); return }
                    await source.activate(readAhead: false, progress: { _, _ in })
                    guard !Task.isCancelled else { stream.close(); return }
                    let player = AVPlayer(playerItem: AVPlayerItem(url: stream.url))
                    player.isMuted = true
                    self.warmed = Warmed(index: target, track: entry.track, deadline: entry.deadline, stream: stream, player: player)
                    self.prerollTask = Task { [weak player] in
                        for _ in 0..<100 {
                            guard !Task.isCancelled, let player else { return }
                            if player.status == .readyToPlay {
                                player.preroll(atRate: 1) { _ in }
                                return
                            }
                            if player.status == .failed { return }
                            try? await Task.sleep(for: .milliseconds(50))
                        }
                    }
                } else if target != self.index + 1 {
                    self.prefetched[target]?.source = source
                }
            }
        }
        warmTask = task
    }

    private func cancelWarm() {
        warmTask?.cancel()
        prerollTask?.cancel(); prerollTask = nil
        discardPrefetchSources()
        if let ready = warmed {
            ready.player.cancelPendingPrerolls()
            ready.player.replaceCurrentItem(with: nil)
            ready.stream.close()
            warmed = nil
        }
        addressPrefetchStarted = false
        prefetchStarted = false
    }

    private func prunePrefetch(around target: Int) {
        for key in Array(prefetched.keys) where key <= target || key > target + 2 {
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
        watchdogTask?.cancel(); watchdogTask = nil
        cacheTask?.cancel(); cacheTask = nil
        seekID = UUID(); seeking = false; pendingRate = nil
        player?.currentItem?.cancelPendingSeeks()
        endHold(); player?.pause()
        if let output { player?.currentItem?.remove(output) }
        output = nil
        if let periodic, let player { player.removeTimeObserver(periodic) }; periodic = nil
        observations.removeAll(); notifications.forEach { NotificationCenter.default.removeObserver($0) }; notifications.removeAll()
        player?.replaceCurrentItem(with: nil); player = nil; isPlaying = false; buffering = false
        currentStream?.close(); currentStream = nil
        if let url = currentURL { Task { await MediaPreparer.shared.unpin(url) } }; currentURL = nil
    }

    func stop() { guard !stopped else { return }; saveProgress(flush: true); finishStall(action: "关闭播放器"); stopped = true; onSlide = nil; resumeAfterGesture = false; requestTask?.cancel(); requestTask = nil; cancelWarm(); prefetched.removeAll(); playID = UUID(); releasePlayer(); try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
}
