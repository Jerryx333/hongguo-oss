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
    private var warmDownloadAllowed = false
    private var warmDownloadCommand: Task<Void, Never>?
    private var nextPreparation: NextPreparation?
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
    private weak var installedItem: AVPlayerItem?
    private let imageContext = CIContext()
    @Published private(set) var transitionFrame: UIImage?
    private var fadingFrame: UIImage?
    var transitionCoverFrame: UIImage? { fadingFrame ?? transitionFrame }
    private var pictureInPicture = false
    private var pipPreparation: Task<Void, Never>?
    private var pipPreparationRetry = PictureInPicturePreparationRetry()
    var surfaceDisplayed: (() -> Bool)?
    private var pipBoundary: Task<Void, Never>?
    private var pipStartRecovery: Task<Void, Never>?
    private var queuedNext: QueuedNext?
    private struct QueuedNext {
        let item: AVPlayerItem
        let track: VideoTrack
        let stream: ProgressivePlayback?
        let localURL: URL?
    }
    private var warmed: Warmed?
    private var measurement: SwipeMeasurement?
    private var switchStarted: (target: Int, time: TimeInterval)?
    private var prerolledPlayer: AVPlayer?

    func markSwitch(to target: Int) {
        switchStarted = (target, SwipeTiming.now)
    }
    private struct Warmed {
        let index: Int
        let url: URL
        let player: AVPlayer
        let track: VideoTrack
        let addressTime: TimeInterval?
        let startupTiming: ProgressiveSource.StartupTiming?
    }
    private struct PrefetchedTrack {
        let track: VideoTrack
        let deadline: Date
        var source: ProgressiveSource?
        var addressTime: TimeInterval?
    }
    @MainActor private final class NextPreparation {
        let index: Int
        var entry: PrefetchedTrack?
        var task: Task<Void, Never>?
        var prefixPending = false

        init(index: Int, entry: PrefetchedTrack?) {
            self.index = index
            self.entry = entry
        }

        func cancel() {
            task?.cancel()
            if let source = entry?.source { Task { await source.close() } }
        }
    }
    private var prefetched: [Int: PrefetchedTrack] = [:]
    private var visibleEpisodes: Set<Int> = []
    private var episodeAddressTask: Task<Void, Never>?
    private static var detailSeed: (seriesID: String, episodeID: String, entry: PrefetchedTrack)?
    private static var detailSeedExpiry: Task<Void, Never>?
    @Published private(set) var pausedByUser = false
    private var currentURL: URL?
    private var foregroundReadAhead = true
    private var currentStream: ProgressivePlayback?
    private var periodic: Any?
    private var observations: [NSKeyValueObservation] = []
    private var notifications: [NSObjectProtocol] = []
    private var lastForegroundMiss = -Double.infinity
    private(set) var stopped = false
    private var lastSave = Date.distantPast
    private var resumeAfterGesture = false
    /// Set by the player screen: episode changes slide like a page instead of cutting. Cleared on stop to break the cycle.
    var onSlide: (@MainActor (Int) -> Void)?
    private let mediaPreparer: MediaPreparer
    private let blockCache: ProgressiveCache
    private let initialPosition: Double
    private let accountToken: UUID
    var episode: Episode { detail.episodes[index] }

    init(request: PlaybackRequest, app: AppModel) {
        detail = request.detail
        self.app = app
        accountToken = AccountService.shared.playbackToken
        #if DEBUG && targetEnvironment(simulator)
        if Self.switchProbeEnabled {
            index = 0
            initialPosition = 0
            recordsLocalHistory = false
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("switch-smoke-" + UUID().uuidString)
            probeCacheRoot = root
            mediaPreparer = MediaPreparer(root: root.appendingPathComponent("files"))
            blockCache = ProgressiveCache(root: root.appendingPathComponent("blocks"))
            return
        }
        #endif
        index = request.index
        initialPosition = request.position
        recordsLocalHistory = request.recordsLocalHistory
        mediaPreparer = .shared
        blockCache = .shared
    }

    private enum Takeover: String { case local, partial, index, cold }

    private func reportTakeover(_ mode: Takeover, track: VideoTrack) {
        #if DEBUG && targetEnvironment(simulator)
        guard Self.switchProbeEnabled else { return }
        probeMode = mode.rawValue
        probeDefinition = track.definition
        probeCandidates = track.candidateShortSides.map { String($0) }.joined(separator: ",")
        #endif
    }

    #if DEBUG && targetEnvironment(simulator)
    static let switchProbeEnabled = ProcessInfo.processInfo.arguments.contains("--live")
        && ProcessInfo.processInfo.arguments.contains("--switches")
    private var probeCacheRoot: URL?
    private var probeStart = 0.0
    private var probeSwitchRequest: (index: Int, time: Double)?
    private var probeFirstFrameAt: Double?
    @Published private var probePlayingAt: Double?
    private var probeMode = ""
    private var probeDefinition = ""
    private var probeCandidates = ""
    private var probeBytes = 0
    @Published private var probeReadIndex = false

    private func resetSwitchProbe() {
        guard Self.switchProbeEnabled else { return }
        probeStart = probeSwitchRequest.flatMap { $0.index == index ? $0.time : nil } ?? ProcessInfo.processInfo.systemUptime
        probeSwitchRequest = nil
        probeFirstFrameAt = nil
        probePlayingAt = nil
        probeMode = ""
        probeDefinition = ""
        probeCandidates = ""
        probeBytes = 0
        probeReadIndex = stage == "正在读取视频索引"
    }

    var switchProbeResult: String {
        guard let frame = probeFirstFrameAt, let playing = probePlayingAt else { return "等待首帧和起播" }
        return String(format: "mode=%@ first_frame_ms=%.1f playing_ms=%.1f read_index=%@ target=%d definition=%@ size=%dx%d bytes=%d candidates=%@ episode=%@",
                      probeMode, (frame - probeStart) * 1000, (playing - probeStart) * 1000,
                      probeReadIndex ? "true" : "false", app.prefersHD ? 1080 : 720, probeDefinition,
                      Int(videoSize.width), Int(videoSize.height), probeBytes,
                      probeCandidates.isEmpty ? "unknown" : probeCandidates, episode.id)
    }
    #endif

    func start() { stopped = false; load(index: index, startAt: initialPosition) }

    func load(index target: Int, startAt: Double? = nil) {
        load(index: target, startAt: startAt, recovery: nil)
    }

    private func load(index target: Int, startAt: Double?, recovery: VideoTrack?, recovering: Bool = false) {
        guard detail.episodes.indices.contains(target), !stopped else { return }
        if startAt == nil, recovery == nil, !recovering, adoptQueuedNext(requestedIndex: target) { return }
        if !recovering {
            watchdog = PlaybackWatchdog()
            if target != index {
                let start = switchStarted.flatMap { $0.target == target ? $0.time : nil } ?? SwipeTiming.now
                measurement = SwipeMeasurement(kind: "切集", started: start)
            } else {
                measurement = nil
            }
            switchStarted = nil
        }
        let timing = measurement
        retrying = recovering
        recoveryPending = false
        if rendered { captureFrame() }
        fadingFrame = nil
        finishStall(action: recovering ? "重新打开本集" : "切集或重新播放")
        saveProgress(flush: true)
        requestTask?.cancel(); requestTask = nil
        let nextEpisode = detail.episodes[target]
        let seriesID = detail.drama.id
        let ready = recovering ? nil : warmed.flatMap { warm -> Warmed? in
            guard warm.index == target, let item = warm.player.currentItem, item.status != .failed else { return nil }
            return warm
        }
        if let ready {
            ready.player.cancelPendingPrerolls()
            warmed = nil
        }
        let handoff = !recovering && nextPreparation?.index == target ? nextPreparation : nil
        if handoff != nil { nextPreparation = nil }
        let indexedSource = handoff?.entry?.source
        let candidate = prefetched.removeValue(forKey: target)
        let cached = recovering ? nil : candidate.flatMap { $0.deadline > Date() ? $0 : nil }
        let wasPrerolled = ready?.player === prerolledPlayer && prerolledPlayer != nil
        cancelWarm()
        cancelEpisodeAddresses()
        prefetched = prefetched.filter { $0.value.deadline > Date() }
        releasePlayer()
        currentTrack = nil
        index = target; playID = UUID(); resumeAfterGesture = false
        let ticket = playID
        let saved = startAt ?? (recordsLocalHistory ? app.library.progress(for: seriesID).flatMap { $0.episodeID == nextEpisode.id ? $0.position : nil } : nil) ?? 0
        position = saved; duration = 0; previewPosition = saved
        preparing = ready == nil
        stage = ready != nil ? "已读取缓存" : indexedSource != nil ? "边下边播" : handoff != nil || cached != nil ? "正在准备播放" : "正在获取播放地址"
        progress = ready == nil ? 0 : 1; error = nil
        rendered = false; endMessage = nil; holding = false; videoSize = .zero; scrubbing = false; pausedByUser = false; finished = false
        lastForegroundMiss = -.infinity
        #if DEBUG && targetEnvironment(simulator)
        resetSwitchProbe()
        #endif
        if let ready, let item = ready.player.currentItem {
            timing?.prepared(mode: wasPrerolled ? "prerolled" : "prefetched", quality: ready.track.definition,
                address: ready.addressTime, media: ready.startupTiming)
            currentURL = ready.url
            handoff?.cancel()
            timing?.takeover(Takeover.local.rawValue, readyBytes: Self.localBytes(ready.url))
            recordLocalBytes(ready.url)
            reportTakeover(.local, track: ready.track)
            install(item: item, startAt: saved, ticket: ticket, prepared: ready.player, local: true)
            startWarmup()
            return
        }
        requestTask = Task { [weak self] in
            guard let self else { handoff?.cancel(); return }
            let report: @Sendable (String, Double) -> Void = { [weak self] name, fraction in
                Task { @MainActor in
                    guard let self, self.playID == ticket, !self.stopped else { return }
                    #if DEBUG && targetEnvironment(simulator)
                    if Self.switchProbeEnabled, name == "正在读取视频索引" { self.probeReadIndex = true }
                    #endif
                    self.stage = name; self.progress = fraction.isFinite ? min(max(fraction, 0), 1) : 0
                }
            }
            do {
                if let recovery {
                    try await self.open(track: recovery, episodeID: nextEpisode.id, report: report,
                                        startAt: saved, ticket: ticket, useRememberedRoute: false)
                    return
                }
                let readiness = await indexedSource?.takeoverReadiness()
                if let handoff {
                    // The address/index task outlives the warmup observer when its episode is selected.
                    let waitStarted = SwipeTiming.now
                    await withTaskCancellationHandler {
                        await handoff.task?.value
                    } onCancel: {
                        Task { @MainActor in handoff.cancel() }
                    }
                    timing?.handoffWait(SwipeTiming.now - waitStarted)
                    if Task.isCancelled {
                        await handoff.entry?.source?.close()
                        throw CancellationError()
                    }
                }
                let prepared = handoff?.entry ?? cached
                if let prepared, let source = prepared.source {
                    self.stage = "边下边播"
                    do {
                        let mode = readiness.map { $0.beyondIndex ? Takeover.partial : .index } ?? .cold
                        try Task.checkCancellation()
                        self.reportTakeover(mode, track: prepared.track)
                        timing?.takeover(mode.rawValue, readyBytes: readiness?.bytes ?? 0)
                        timing?.prepared(mode: indexedSource != nil ? "prefetched" : "cold", quality: prepared.track.definition,
                            address: prepared.addressTime, media: await source.startupTiming)
                        try await self.installProgressive(source: source, track: prepared.track, report: report, startAt: saved, ticket: ticket)
                        return
                    } catch {
                        await source.close()
                        try Task.checkCancellation()
                    }
                }
                if let prepared, prepared.track.playbackExpiry.map({ $0 > Date() }) ?? true {
                    do {
                        try await self.open(track: prepared.track, episodeID: nextEpisode.id, report: report, startAt: saved, ticket: ticket,
                            addressTime: prepared.addressTime, prefetched: cached != nil)
                        return
                    } catch { try Task.checkCancellation() }
                }
                let addressStarted = SwipeTiming.now
                let fetched = try await DramaAPI.shared.track(episodeID: nextEpisode.id, seriesID: seriesID)
                try await self.open(track: fetched, episodeID: nextEpisode.id, report: report, startAt: saved, ticket: ticket,
                    addressTime: SwipeTiming.now - addressStarted)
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
        startWarmup()
    }

    private func open(track: VideoTrack, episodeID: String, report: @escaping @Sendable (String, Double) -> Void,
                      startAt: Double, ticket: UUID, useRememberedRoute: Bool = true, addressTime: TimeInterval? = nil,
                      prefetched: Bool = false) async throws {
        try Task.checkCancellation()
        let timing = measurement
        if let url = try await mediaPreparer.cachedPlayback(track: track, episodeID: episodeID) {
            await mediaPreparer.pin(url)
            guard playID == ticket, !stopped, !Task.isCancelled else {
                await mediaPreparer.unpin(url)
                throw CancellationError()
            }
            timing?.prepared(mode: "prefetched", quality: track.definition, address: addressTime)
            timing?.takeover(Takeover.local.rawValue, readyBytes: Self.localBytes(url))
            currentURL = url; progress = 1
            reportTakeover(.local, track: track)
            recordLocalBytes(url)
            install(item: AVPlayerItem(url: url), startAt: startAt, ticket: ticket, local: true)
        } else {
            guard track.playbackExpiry.map({ $0 > Date() }) ?? true else { throw MediaError.unavailable }
            let route = useRememberedRoute ? Self.routes[detail.drama.id] : nil
            let preferred = track.preferringRoute(route)
            reportTakeover(.cold, track: track)
            timing?.takeover(Takeover.cold.rawValue, readyBytes: 0)
            let source = try await ProgressiveSource.open(track: preferred, episodeID: episodeID, cache: blockCache,
                preferPrimary: !useRememberedRoute || (route != nil && preferred.url.host?.lowercased() == route),
                useRememberedRoute: useRememberedRoute, progress: report)
            timing?.prepared(mode: prefetched ? "prefetched" : "cold", quality: track.definition,
                address: addressTime, media: await source.startupTiming)
            try await installProgressive(source: source, track: track, report: report, startAt: startAt, ticket: ticket)
        }
    }

    private static func localBytes(_ url: URL) -> Int? {
        (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
    }

    private func recordLocalBytes(_ url: URL) {
        #if DEBUG && targetEnvironment(simulator)
        guard Self.switchProbeEnabled else { return }
        probeBytes = Self.localBytes(url) ?? 0
        #endif
    }

    private func installProgressive(source: ProgressiveSource, track: VideoTrack,
                                    report: @escaping @Sendable (String, Double) -> Void,
                                    startAt: Double, ticket: UUID) async throws {
        let stream = try await ProgressivePlayback.make(source: source)
        guard playID == ticket, !stopped, !Task.isCancelled else { stream.close(); throw CancellationError() }
        await source.activate(readAhead: foregroundReadAhead, onDemandMiss: { [weak self] in
            Task { @MainActor in
                guard let self, self.playID == ticket else { return }
                self.lastForegroundMiss = ProcessInfo.processInfo.systemUptime
                self.updateWarmDownload()
            }
        }, progress: report)
        let host = await source.selectedRoute()?.host?.lowercased()
        #if DEBUG && targetEnvironment(simulator)
        let bytes = Self.switchProbeEnabled ? await source.metrics().length : 0
        #endif
        guard playID == ticket, !stopped, !Task.isCancelled else { stream.close(); throw CancellationError() }
        #if DEBUG && targetEnvironment(simulator)
        probeBytes = bytes
        #endif
        if let host { Self.rememberRoute(host, for: detail.drama.id) }
        currentTrack = track
        currentStream = stream
        install(item: AVPlayerItem(url: stream.url), startAt: startAt, ticket: ticket)
        let episodeID = episode.id
        let preparer = mediaPreparer
        cacheTask = Task(priority: .utility) { [weak self] in
            try? await stream.cacheCompleted(track: track, episodeID: episodeID, preparer: preparer)
            if let host = await source.selectedRoute()?.host?.lowercased(), let self, self.playID == ticket, !Task.isCancelled {
                Self.rememberRoute(host, for: self.detail.drama.id)
            }
        }
    }

    private func install(item: AVPlayerItem, startAt: Double, ticket: UUID, prepared: AVPlayer? = nil, local: Bool = false, preservePause: Bool = false) {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        let next = prepared ?? AVQueuePlayer(items: [item])
        let shouldPlay = !preservePause || !pausedByUser
        next.isMuted = false
        next.automaticallyWaitsToMinimizeStalling = !local
        let videoOutput = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        item.add(videoOutput)
        output = videoOutput
        installedItem = item
        player = next; preparing = false; buffering = !local
        observations.append(item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.playID == ticket else { return }
                if item.status == .failed { await self.playbackFailed(); return }
                let length = item.duration.seconds
                if length.isFinite && length > 0 { self.duration = length }
                self.refreshFirstFrame(ticket: ticket)
            }
        })
        observations.append(item.observe(\.presentationSize, options: [.initial, .new]) { [weak self] item, _ in
            let size = item.presentationSize
            Task { @MainActor in guard let self, self.playID == ticket, size.width > 0, size.height > 0 else { return }; self.videoSize = size }
        })
        observations.append(next.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, change in
            let playedAt = change.newValue == .playing || player.timeControlStatus == .playing ? SwipeTiming.now : nil
            Task { @MainActor in
                guard let self, self.playID == ticket else { return }
                guard player.currentItem === item else { self.adoptQueuedNext(); return }
                if let playedAt { self.measurement?.playing(at: playedAt) }
                self.isPlaying = player.timeControlStatus == .playing
                self.buffering = (!local || self.rendered) && player.timeControlStatus == .waitingToPlayAtSpecifiedRate
                #if DEBUG && targetEnvironment(simulator)
                if Self.switchProbeEnabled, self.isPlaying, self.probePlayingAt == nil {
                    self.probePlayingAt = ProcessInfo.processInfo.systemUptime
                }
                #endif
                if !self.isPlaying { self.endHold() }
                await self.samplePlayback()
            }
        })
        periodic = next.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self, weak next] _ in
            Task { @MainActor in
                guard let self, self.playID == ticket else { return }
                guard next?.currentItem === item else { self.adoptQueuedNext(); return }
                let now = item.currentTime().seconds
                if now.isFinite { self.position = max(0, now) }
                self.updateWarmDownload()
                let total = self.player?.currentItem?.duration.seconds ?? 0
                if total.isFinite && total > 0 { self.duration = total }
                if Date().timeIntervalSince(self.lastSave) > 5 { self.saveProgress() }
                self.preparePictureInPictureNext()
                self.refreshFirstFrame(ticket: ticket)
            }
        }
        notifications.append(NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in Task { @MainActor in guard let self, self.playID == ticket else { return }; self.ended() } })
        notifications.append(NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] _ in Task { @MainActor in guard let self, self.playID == ticket else { return }; await self.playbackFailed() } })
        notifications.append(NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] _ in Task { @MainActor in self?.pause(); self?.saveProgress(flush: true) } })
        if let queue = next as? AVQueuePlayer {
            queue.actionAtItemEnd = .pause
            observations.append(queue.observe(\.currentItem, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in
                    guard let self, self.playID == ticket else { return }
                    self.adoptQueuedNext()
                }
            })
        }
        if startAt == 0 { setRate(shouldPlay ? app.speed : 0) }
        else { seek(to: startAt, then: shouldPlay ? app.speed : 0) }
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
        else if let player {
            player.defaultRate = rate
            if currentURL != nil { player.playImmediately(atRate: rate) }
            else { player.play() }
        }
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
        if player.currentItem !== installedItem { adoptQueuedNext(); return }
        let waiting = player.timeControlStatus == .waitingToPlayAtSpecifiedRate && !pausedByUser && !finished && !scrubbing && !seeking && !resumeAfterGesture
        let uptime = ProcessInfo.processInfo.systemUptime
        if player.timeControlStatus == .playing { measurement?.playing(at: uptime) }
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
        } else if !waiting {
            finishStall(action: player.timeControlStatus == .playing ? "自动恢复" : "暂停等待")
            if player.timeControlStatus == .playing { retrying = false }
        }
        updateWarmDownload()
        if let action = watchdog.sample(waiting: waiting, position: offset, now: uptime,
            playing: player.timeControlStatus == .playing && rendered && !pausedByUser && !finished && !scrubbing && !seeking && !resumeAfterGesture) {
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
        updateWarmDownload()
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

    private func refreshFirstFrame(ticket: UUID) {
        guard !rendered else { return }
        firstFrame(ticket: ticket, at: SwipeTiming.now, surfaceDisplayed: surfaceDisplayed?() == true)
    }

    func firstFrame(ticket: UUID, at time: TimeInterval, surfaceDisplayed: Bool = true) {
        guard ticket == playID, !rendered, error == nil, let player, !stopped,
              let item = installedItem, player.currentItem === item,
              PlayerSessionPolicy.canMarkFirstFrame(ready: item.status == .readyToPlay, preparing: preparing,
                  surfaceDisplayed: surfaceDisplayed, pictureInPicture: pictureInPicture,
                  position: item.currentTime().seconds) else { return }
        fadingFrame = transitionFrame
        rendered = true; buffering = false
        if player.timeControlStatus == .playing { measurement?.playing() }
        measurement?.frame(at: time)
        #if DEBUG && targetEnvironment(simulator)
        if Self.switchProbeEnabled { probeFirstFrameAt = time }
        #endif
        updateWarmDownload()
        if recordsLocalHistory {
            let value = player.currentTime().seconds
            app.library.record(drama: detail.drama, episode: episode, position: value.isFinite ? max(0, value) : position)
            app.library.flush()
        }
    }

    func finishTransitionFade(ticket: UUID) {
        guard playID == ticket, rendered else { return }
        if transitionFrame === fadingFrame { transitionFrame = nil }
        fadingFrame = nil
    }

    func toggle() { if finished { load(index: index, startAt: 0) } else if isPlaying || (player?.rate ?? 0) > 0 { pause() } else { pausedByUser = false; endHold(); endMessage = nil; currentStream?.resume(); setRate(app.speed); startWarmup() } }
    func pause() { pausedByUser = true; player?.pause(); adoptQueuedNext(); updateWarmDownload(); endHold(); setRate(0); currentStream?.pause(); isPlaying = false; saveProgress(flush: true) }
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
        if commit, abs(previewPosition - start) > 0.2 { setSeeking(false) } else { scrubbing = false; updateWarmDownload() }
    }
    func setSpeed(_ speed: Float) { app.speed = speed; holding = false; if isPlaying { setRate(speed) } }
    func beginHold() { guard isPlaying, rendered, !scrubbing, !holding else { return }; holding = true; setRate(2); Haptics.holdSpeedBegan() }
    func endHold() { guard holding else { return }; holding = false; if (player?.rate ?? 0) > 0 { setRate(app.speed) } }
    func setSeeking(_ editing: Bool) {
        endHold()
        if editing { pipStartRecovery?.cancel(); previewPosition = position; scrubbing = true }
        else { scrubbing = false; finished = false; endMessage = nil; currentStream?.seek(); seek(to: previewPosition); position = previewPosition; saveProgress() }
        updateWarmDownload()
    }
    func next() { guard index + 1 < detail.episodes.count else { endMessage = "已到最后一集"; return }; go(to: index + 1) }
    func previous() { guard index > 0 else { endMessage = "已经是第一集"; return }; go(to: index - 1) }
    /// Buttons, autoplay and the episode sheet all switch through here, so they slide like a user swipe when a screen is attached.
    func go(to target: Int) {
        guard detail.episodes.indices.contains(target), target != index, !stopped else { return }
        #if DEBUG && targetEnvironment(simulator)
        if Self.switchProbeEnabled { probeSwitchRequest = (target, ProcessInfo.processInfo.systemUptime) }
        #endif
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
        pausedByUser = true
        player?.pause()
        adoptQueuedNext()
        cancelPictureInPictureNext()
        resumeAfterGesture = false; pause(); saveProgress(flush: true); cancelWarm()
        transitionFrame = nil; fadingFrame = nil
        if preparing { requestTask?.cancel(); playID = UUID(); preparing = false; error = "播放准备已暂停，回到前台后可重试。" }
    }
    func setForegroundReadAhead(_ allowed: Bool) {
        foregroundReadAhead = allowed
        currentStream?.setReadAheadAllowed(allowed)
        if allowed { startWarmup() }
        else { cancelWarm(); cancelEpisodeAddresses() }
    }
    func qualityChanged() { adoptQueuedNext(); cancelPictureInPictureNext(); cancelWarm(); cancelEpisodeAddresses(); prefetched.removeAll(); Self.clearDetailSeed(); startWarmup() }
    func preferencesChanged() {
        if app.preloadNext { startWarmup() } else { cancelWarm() }
        if !app.autoNext { adoptQueuedNext(); cancelPictureInPictureNext() }
        else { preparePictureInPictureNext() }
    }

    func setPictureInPicture(_ active: Bool) {
        pictureInPicture = active
        if active { preparePictureInPictureNext() }
        else { adoptQueuedNext(); cancelPictureInPictureNext() }
    }

    private func preparePictureInPictureNext() {
        let target = index + 1
        guard pictureInPicture, app.autoNext, !stopped, !pausedByUser, !finished, rendered,
              duration > 0, duration - position <= 15 * Double(app.speed),
              detail.episodes.indices.contains(target), queuedNext == nil, pipPreparation == nil,
              pipPreparationRetry.allowsAttempt(at: ProcessInfo.processInfo.systemUptime),
              let queue = player as? AVQueuePlayer, let current = queue.currentItem else { return }
        let id = detail.episodes[target].id
        let seriesID = detail.drama.id
        let ticket = playID
        let local = warmed?.index == target ? warmed : nil
        let preparation = nextPreparation?.index == target ? nextPreparation : nil
        pipPreparation = Task { [weak self, weak queue] in
            guard let self else { return }
            var result: QueuedNext?
            defer {
                if !Task.isCancelled, self.playID == ticket {
                    self.pipPreparation = nil
                    if self.queuedNext == nil {
                        self.pipPreparationRetry.failed(at: ProcessInfo.processInfo.systemUptime)
                    }
                }
                if let result {
                    result.stream?.close()
                    if let url = result.localURL { Task { await self.mediaPreparer.unpin(url) } }
                }
            }
            guard let queue else { return }
            do {
                if let local {
                    await mediaPreparer.pin(local.url)
                    result = QueuedNext(item: AVPlayerItem(url: local.url), track: local.track, stream: nil, localURL: local.url)
                } else {
                    await preparation?.task?.value
                    try Task.checkCancellation()
                    let track: VideoTrack
                    if let entry = preparation?.entry, entry.deadline > Date() { track = entry.track }
                    else { track = try await DramaAPI.shared.track(episodeID: id, seriesID: seriesID) }
                    let source = try await Self.openIndex(track: track, episodeID: id, seriesID: seriesID, cache: blockCache)
                    do {
                        let stream = try await ProgressivePlayback.make(source: source)
                        let item = AVPlayerItem(url: stream.url)
                        item.preferredForwardBufferDuration = 3
                        result = QueuedNext(item: item, track: track, stream: stream, localURL: nil)
                    } catch {
                        await source.close()
                        throw error
                    }
                }
                guard let candidate = result, !Task.isCancelled, self.playID == ticket, self.pictureInPicture,
                      self.app.autoNext, queue.currentItem === current, queue.canInsert(candidate.item, after: current) else { return }
                self.queuedNext = candidate
                result = nil
                queue.insert(candidate.item, after: current)
                queue.actionAtItemEnd = .advance
            } catch {
                // The ordinary next-episode load remains available if the queue could not be prepared.
            }
        }
    }

    @discardableResult
    private func adoptQueuedNext(requestedIndex: Int? = nil) -> Bool {
        guard PlayerSessionPolicy.canAdoptQueuedNext(current: index, requested: requestedIndex),
              let next = queuedNext, let queue = player as? AVQueuePlayer,
              queue.currentItem === next.item, !stopped else { return false }
        queuedNext = nil
        let target = index + 1
        recordEpisodeEnd()
        finishStall(action: "画中画自动换集")
        cancelPictureInPictureNext()
        cancelWarm()
        cancelEpisodeAddresses()
        releasePlayer(keeping: queue)
        index = target
        playID = UUID()
        watchdog = PlaybackWatchdog()
        retrying = false; recoveryPending = false; finished = false; rendered = false
        error = nil; endMessage = nil; duration = 0; position = 0; previewPosition = 0
        scrubbing = false; lastForegroundMiss = -.infinity
        currentTrack = next.track; currentStream = next.stream; currentURL = next.localURL
        progress = next.stream == nil ? 1 : 0
        stage = next.stream == nil ? "已读取缓存" : "边下边播"
        measurement = nil
        if !app.autoNext || resumeAfterGesture { pausedByUser = true }
        resumeAfterGesture = false
        let ticket = playID
        install(item: next.item, startAt: 0, ticket: ticket, prepared: queue, local: next.localURL != nil, preservePause: true)
        if next.localURL != nil { watchPictureInPictureStart(ticket: ticket) }
        if let source = next.stream?.source {
            cacheTask = Task { [weak self] in
                guard let self, self.playID == ticket, !Task.isCancelled else { return }
                await source.activate(readAhead: self.foregroundReadAhead) { [weak self] _, fraction in
                    Task { @MainActor in
                        guard let self, self.playID == ticket, fraction.isFinite else { return }
                        self.progress = min(max(fraction, 0), 1)
                    }
                }
            }
        }
        startWarmup()
        return true
    }

    private func watchPictureInPictureStart(ticket: UUID, retried: Bool = false) {
        pipStartRecovery = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, !Task.isCancelled, self.playID == ticket, self.pictureInPicture,
                  !self.stopped, !self.pausedByUser, !self.scrubbing, !self.seeking,
                  !self.resumeAfterGesture, !self.finished, self.error == nil,
                  let queue = self.player as? AVQueuePlayer, queue.currentItem === self.installedItem,
                  queue.timeControlStatus != .paused, !(queue.currentTime().seconds >= 0.05),
                  let url = self.currentURL else { return }
            if retried {
                self.pause()
                self.buffering = false
                self.error = "下一集未能开始播放，请重试。"
                return
            }
            self.currentURL = nil
            self.releasePlayer(keeping: queue)
            let replacement = AVPlayerItem(url: url)
            queue.removeAllItems()
            queue.insert(replacement, after: nil)
            self.playID = UUID()
            self.rendered = false
            self.currentURL = url
            self.install(item: replacement, startAt: 0, ticket: self.playID, prepared: queue, local: true, preservePause: true)
            self.watchPictureInPictureStart(ticket: self.playID, retried: true)
        }
    }

    private func cancelPictureInPictureNext() {
        pipPreparation?.cancel(); pipPreparation = nil
        pipPreparationRetry = PictureInPicturePreparationRetry()
        pipBoundary?.cancel(); pipBoundary = nil
        pipStartRecovery?.cancel(); pipStartRecovery = nil
        if let queue = player as? AVQueuePlayer {
            queue.actionAtItemEnd = .pause
            if let next = queuedNext, queue.currentItem !== next.item { queue.remove(next.item) }
        }
        if let next = queuedNext {
            next.stream?.close()
            if let url = next.localURL { Task { await mediaPreparer.unpin(url) } }
        }
        queuedNext = nil
    }

    private func ended() {
        if let queuedNext, let queue = player as? AVQueuePlayer {
            if queue.currentItem === queuedNext.item { adoptQueuedNext(); return }
            let ticket = playID
            pipBoundary?.cancel()
            pipBoundary = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, self.playID == ticket, !Task.isCancelled else { return }
                if queue.currentItem === queuedNext.item { self.adoptQueuedNext() }
                else { self.cancelPictureInPictureNext(); self.finishEpisode() }
            }
            return
        }
        finishEpisode()
    }

    private func recordEpisodeEnd() {
        if rendered { AccountService.shared.observePlayback(drama: detail.drama, episode: episode, position: duration, duration: duration, token: accountToken, force: true) }
        if recordsLocalHistory { app.library.updatePosition(dramaID: detail.drama.id, episodeID: episode.id, position: 0); app.library.flush() }
    }

    private func finishEpisode() {
        guard !finished else { return }
        recordEpisodeEnd()
        endHold(); currentStream?.pause(); isPlaying = false; position = 0; finished = true
        if index + 1 < detail.episodes.count { if app.autoNext && !pausedByUser { next() } else { endMessage = "本集已播完，上滑观看下一集" } }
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

    static func prefetchFromDetail(_ detail: DramaDetail, after index: Int) async {
        guard detail.episodes.indices.contains(index + 1) else { return }
        let seriesID = detail.drama.id
        let episodeID = detail.episodes[index + 1].id
        if let seed = detailSeed, seed.seriesID == seriesID, seed.episodeID == episodeID,
           seed.entry.deadline > Date() { return }
        let addressStarted = SwipeTiming.now
        guard let track = try? await DramaAPI.shared.track(episodeID: episodeID, seriesID: seriesID),
              !Task.isCancelled else { return }
        let deadline = track.prefetchDeadline()
        let addressTime = SwipeTiming.now - addressStarted
        let source = try? await openIndex(track: track, episodeID: episodeID, seriesID: seriesID, cache: .shared)
        if let source { try? await source.prefetchEpisodePrefix() }
        guard !Task.isCancelled, deadline > Date() else { await source?.close(); return }
        clearDetailSeed()
        detailSeed = (seriesID, episodeID, PrefetchedTrack(track: track, deadline: deadline, source: source, addressTime: addressTime))
        // A completed seed survives the detail screen's disappearance when playback opens.
        detailSeedExpiry = Task {
            do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) }
            catch { return }
            guard !Task.isCancelled else { return }
            clearDetailSeed()
        }
    }

    private static func clearDetailSeed() {
        detailSeedExpiry?.cancel(); detailSeedExpiry = nil
        if let source = detailSeed?.entry.source { Task { await source.close() } }
        detailSeed = nil
    }

    private static func openIndex(track: VideoTrack, episodeID: String, seriesID: String, cache: ProgressiveCache) async throws -> ProgressiveSource {
        let route = routes[seriesID]
        let preferred = track.preferringRoute(route)
        let source = try await ProgressiveSource.open(track: preferred, episodeID: episodeID, cache: cache, prefetch: true,
            prefetchPrefix: false, preferPrimary: route != nil && preferred.url.host?.lowercased() == route,
            useRememberedRoute: true)
        if let host = await source.selectedRoute()?.host?.lowercased(), !Task.isCancelled { rememberRoute(host, for: seriesID) }
        return source
    }

    private func startWarmup() {
        let target = index + 1
        guard app.preloadNext, foregroundReadAhead, !pausedByUser, !stopped,
              nextPreparation == nil, warmed?.index != target,
              detail.episodes.indices.contains(target) else {
            updateWarmDownload()
            return
        }

        let episodeID = detail.episodes[target].id
        let seriesID = detail.drama.id
        let cached = prefetched.removeValue(forKey: target).flatMap { $0.deadline > Date() ? $0 : nil }
        let preparation = NextPreparation(index: target, entry: cached ?? takeDetailSeed(episodeID: episodeID))
        nextPreparation = preparation
        let cache = blockCache
        let preparer = mediaPreparer
        preparation.task = Task(priority: .utility) { [weak preparation] in
            guard let preparation else { return }
            do {
                if preparation.entry == nil {
                    let addressStarted = SwipeTiming.now
                    let track = try await DramaAPI.shared.track(episodeID: episodeID, seriesID: seriesID)
                    try Task.checkCancellation()
                    preparation.entry = PrefetchedTrack(track: track, deadline: track.prefetchDeadline(),
                        addressTime: SwipeTiming.now - addressStarted)
                }
                guard var entry = preparation.entry, entry.source == nil else { return }
                if try await preparer.cachedPlayback(track: entry.track, episodeID: episodeID) != nil { return }
                let source = try await Self.openIndex(track: entry.track, episodeID: episodeID, seriesID: seriesID, cache: cache)
                guard !Task.isCancelled else { await source.close(); return }
                entry.source = source
                preparation.prefixPending = true
                preparation.entry = entry
            } catch {
                // The selected address remains usable when index preparation fails.
            }
        }
        warmTask = Task(priority: .utility) { [weak self, weak preparation] in
            guard let self, let preparation else { return }
            await preparation.task?.value
            guard !Task.isCancelled, self.nextPreparation === preparation else { return }
            if preparation.prefixPending, let source = preparation.entry?.source {
                try? await source.prefetchEpisodePrefix()
                preparation.prefixPending = false
            }
            guard !Task.isCancelled, self.nextPreparation === preparation else { return }
            self.updateWarmDownload()
            do { try await self.warmNext(preparation, episodeID: episodeID) }
            catch {}
        }
    }

    private func updateWarmDownload() {
        guard let preparation = nextPreparation, !preparation.prefixPending, let source = preparation.entry?.source else { return }
        let now = player?.currentTime().seconds ?? .nan
        let ahead = player?.currentItem?.loadedTimeRanges.map { $0.timeRangeValue }.first {
            $0.start.seconds <= now && CMTimeRangeGetEnd($0).seconds >= now
        }.map { CMTimeRangeGetEnd($0).seconds - now } ?? 0
        let allowed = rendered && isPlaying && !buffering && !pausedByUser && !scrubbing && !seeking && !recoveryPending
            && (currentURL != nil || ahead >= 3)
            && ProcessInfo.processInfo.systemUptime - lastForegroundMiss >= 0.5
        guard allowed != warmDownloadAllowed else { return }
        warmDownloadAllowed = allowed
        let previous = warmDownloadCommand
        warmDownloadCommand = Task {
            await previous?.value
            await source.setPrefetchDownloadAllowed(allowed)
        }
    }

    private func warmNext(_ preparation: NextPreparation, episodeID: String) async throws {
        guard let entry = preparation.entry else { return }
        var local: URL?
        if let source = entry.source {
            try await source.waitUntilComplete()
            try Task.checkCancellation()
            local = try await mediaPreparer.storeCompleted(source: source, track: entry.track, episodeID: episodeID)
        } else {
            local = try await mediaPreparer.cachedPlayback(track: entry.track, episodeID: episodeID)
        }
        try Task.checkCancellation()
        guard let local else { return }
        await mediaPreparer.pin(local)
        guard !Task.isCancelled, nextPreparation === preparation else {
            await mediaPreparer.unpin(local)
            throw CancellationError()
        }
        let startup = await entry.source?.startupTiming
        guard !Task.isCancelled, nextPreparation === preparation else {
            await mediaPreparer.unpin(local)
            throw CancellationError()
        }
        let player = AVQueuePlayer(items: [AVPlayerItem(url: local)])
        player.isMuted = true
        player.automaticallyWaitsToMinimizeStalling = false
        warmed = Warmed(index: preparation.index, url: local, player: player, track: entry.track,
            addressTime: entry.addressTime, startupTiming: startup)
        nextPreparation = nil
        preparation.cancel()
        let speed = app.speed
        prerollTask = Task { [weak self, weak player] in
            await prerollPlayer(rate: speed, player: { player }) { [weak self, weak player] ready in
                Task { @MainActor in
                    if let self, let player, ready, self.warmed?.player === player { self.prerolledPlayer = player }
                }
            }
        }
    }

    private func address(for target: Int) async throws -> PrefetchedTrack {
        try Task.checkCancellation()
        if let existing = prefetched[target], existing.deadline > Date() { return existing }
        let episodeID = detail.episodes[target].id
        let addressStarted = SwipeTiming.now
        let track = try await DramaAPI.shared.track(episodeID: episodeID, seriesID: detail.drama.id)
        try Task.checkCancellation()
        if let existing = prefetched[target], existing.deadline > Date() { return existing }
        let entry = PrefetchedTrack(track: track, deadline: track.prefetchDeadline(), addressTime: SwipeTiming.now - addressStarted)
        prefetched[target] = entry
        return entry
    }

    private func takeDetailSeed(episodeID: String) -> PrefetchedTrack? {
        guard let seed = Self.detailSeed, seed.seriesID == detail.drama.id,
              seed.episodeID == episodeID, seed.entry.deadline > Date() else { return nil }
        Self.detailSeedExpiry?.cancel(); Self.detailSeedExpiry = nil
        Self.detailSeed = nil
        return seed.entry
    }

    func episodeVisibilityChanged(_ target: Int, visible: Bool) {
        if visible { visibleEpisodes.insert(target) } else { visibleEpisodes.remove(target) }
        guard visible, foregroundReadAhead, !stopped, episodeAddressTask == nil else { return }
        episodeAddressTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            var attempted: Set<Int> = []
            while !Task.isCancelled, let target = self.visibleEpisodes.subtracting(attempted).min() {
                attempted.insert(target)
                if target != self.index, !self.app.preloadNext || target != self.index + 1 {
                    _ = try? await self.address(for: target)
                }
            }
            if !Task.isCancelled { self.episodeAddressTask = nil }
        }
    }

    func cancelEpisodeAddresses() {
        visibleEpisodes.removeAll()
        episodeAddressTask?.cancel()
        episodeAddressTask = nil
    }

    private func cancelWarm() {
        warmTask?.cancel(); warmTask = nil
        nextPreparation?.cancel(); nextPreparation = nil
        warmDownloadAllowed = false
        warmDownloadCommand = nil
        prerollTask?.cancel(); prerollTask = nil
        prerolledPlayer = nil
        if let ready = warmed {
            ready.player.cancelPendingPrerolls()
            ready.player.replaceCurrentItem(with: nil)
            Task { await mediaPreparer.unpin(ready.url) }
            warmed = nil
        }
    }

    private func saveProgress(flush: Bool = false) {
        guard rendered, !finished else { return }
        let value = installedItem?.currentTime().seconds ?? position
        let current = value.isFinite ? max(0, value) : position
        if recordsLocalHistory {
            app.library.updatePosition(dramaID: detail.drama.id, episodeID: episode.id, position: current)
            if flush { app.library.flush() }
        }
        AccountService.shared.observePlayback(drama: detail.drama, episode: episode, position: current, duration: duration, token: accountToken, force: flush)
        lastSave = Date()
    }

    private func releasePlayer(keeping queue: AVQueuePlayer? = nil) {
        cancelPictureInPictureNext()
        watchdogTask?.cancel(); watchdogTask = nil
        cacheTask?.cancel(); cacheTask = nil
        seekID = UUID(); seeking = false; pendingRate = nil
        player?.currentItem?.cancelPendingSeeks()
        endHold()
        if queue == nil { player?.pause() }
        if let output { installedItem?.remove(output) }
        installedItem = nil
        output = nil
        if let periodic, let player { player.removeTimeObserver(periodic) }; periodic = nil
        observations.removeAll(); notifications.forEach { NotificationCenter.default.removeObserver($0) }; notifications.removeAll()
        if queue == nil { player?.replaceCurrentItem(with: nil); player = nil }
        isPlaying = false; buffering = false
        currentStream?.close(); currentStream = nil
        if let url = currentURL { Task { await mediaPreparer.unpin(url) } }; currentURL = nil
    }

    func stop() {
        guard !stopped else { return }
        saveProgress(flush: true); finishStall(action: "关闭播放器")
        stopped = true; onSlide = nil; resumeAfterGesture = false
        transitionFrame = nil; fadingFrame = nil
        requestTask?.cancel(); requestTask = nil
        cancelWarm(); cancelEpisodeAddresses(); prefetched.removeAll()
        playID = UUID(); releasePlayer()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #if DEBUG && targetEnvironment(simulator)
        if let root = probeCacheRoot { try? FileManager.default.removeItem(at: root) }
        #endif
    }
}
