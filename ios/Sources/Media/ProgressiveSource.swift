// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import CryptoKit

/// A random-access clear MP4 view over verified encrypted HTTP ranges.
actor ProgressiveSource {
    typealias Fetch = @Sendable (Range<Int>) async throws -> MediaRangeReply
    struct Metrics: Sendable { let length: Int; let networkBytes: Int; let availableBytes: Int }
    private struct Pending {
        let id: UUID
        let task: Task<Data, Error>
    }

    private let ranges: MediaRangeSession?
    private var transfer: Task<Void, Never>?
    private var transferID: UUID?
    private var promotedTransferID: UUID?
    private var transferCursor = 0
    private var transferEnd = 0
    private var prioritizeNextMiss = false
    private var streamWaiters: [Int: CheckedContinuation<Data, Error>] = [:]
    private var persisted: Set<Int> = []
    private var blockReady: [Int: TimeInterval] = [:]
    private var fullyStoredAt: TimeInterval?
    private var completionWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private let fetch: Fetch
    private let cache: ProgressiveCache
    private var onDemandMiss: (@Sendable () -> Void)?
    private var progress: @Sendable (String, Double) -> Void
    private var cacheKey: String?
    private var fileType = Data()
    private var firstBlock = Data()
    private var plan: MP4Processor.StreamPlan?
    private var memory: [Int: Data] = [:]
    private var order: [Int] = []
    private var pending: [Int: Pending] = [:]
    private var readers: [UUID: CheckedContinuation<Data, Error>] = [:]
    private var available: Set<Int> = []
    private var readAheadAllowed = true
    private var prefetchBlocksRemaining: Int?
    private var prefetching = false
    private var indexBytes = 0
    private var firstMediaRange: Range<Int>?
    private let streamControl = MediaRangeHTTP.StreamControl()
    private var sampleMemory: [Int: Data] = [:]
    private var sampleOrder: [Int] = []
    private var paused = false
    private var waiters: [UUID: (requireActivation: Bool, continuation: CheckedContinuation<Void, Error>)] = [:]
    private var closed = false
    private var length = 0
    private var networkBytes = 0

    private init(cache: ProgressiveCache, ranges: MediaRangeSession?, fetch: @escaping Fetch, progress: @Sendable @escaping (String, Double) -> Void) {
        self.cache = cache; self.ranges = ranges; self.fetch = fetch; self.progress = progress
    }
    private var defersUncachedReads = false

    struct StartupTiming: Sendable {
        let route: TimeInterval?
        let index: TimeInterval
        let firstBlock: TimeInterval
        let firstByte: TimeInterval?
        let networkProtocol: String?
        let reusedConnection: Bool?
    }

    private(set) var startupTiming: StartupTiming?

    static func open(track: VideoTrack, episodeID: String, cache: ProgressiveCache = .shared,
                     fetch: Fetch? = nil, configuration: URLSessionConfiguration? = nil,
                     prefetch: Bool = false, prefetchPrefix: Bool = true, preferPrimary: Bool = false, retryPreferredUnavailable: Bool = false,
                     useRememberedRoute: Bool = false,
                     bootstrapTiming: @escaping @Sendable (TimeInterval) -> Void = { _ in },
                     indexTiming: @escaping @Sendable (TimeInterval) -> Void = { _ in },
                     routeTiming: @escaping @Sendable (Int, TimeInterval?) -> Void = { _, _ in },
                     progress: @Sendable @escaping (String, Double) -> Void = { _, _ in }) async throws -> ProgressiveSource {
        guard !episodeID.isEmpty, episodeID.count <= 64, MediaRangeHTTP.allowed(track.url) else { throw MediaError.unavailable }
        let remembered = fetch == nil && configuration == nil && useRememberedRoute
            ? MediaConnections.remembered(for: track.url) : nil
        let routed = track.preferringRoute(remembered)
        let ranges = MediaRangeSession(url: routed.url, backups: routed.backupURLs, configuration: configuration)
        let provider: Fetch = fetch ?? { range in try await ranges.read(range) }
        let source = ProgressiveSource(cache: cache, ranges: fetch == nil ? ranges : nil, fetch: provider, progress: progress)
        return try await withTaskCancellationHandler(operation: {
            do {
                try await source.initialize(track: track, episodeID: episodeID, prefetch: prefetch, prefetchPrefix: prefetchPrefix, preferPrimary: preferPrimary || (remembered != nil && routed.url.host?.lowercased() == remembered), retryPreferredUnavailable: retryPreferredUnavailable, bootstrapTiming: bootstrapTiming, indexTiming: indexTiming, routeTiming: routeTiming)
                try Task.checkCancellation()
                if fetch == nil, configuration == nil, useRememberedRoute, let chosen = await source.selectedRoute() {
                    MediaConnections.remember(chosen, for: track.url)
                }
                return source
            } catch { await source.close(); throw error }
        }, onCancel: { Task { await source.close() } })
    }
    private func initialize(track: VideoTrack, episodeID: String, prefetch: Bool, prefetchPrefix: Bool, preferPrimary: Bool, retryPreferredUnavailable: Bool, bootstrapTiming: @escaping @Sendable (TimeInterval) -> Void,
                            indexTiming: @escaping @Sendable (TimeInterval) -> Void,
                            routeTiming: @escaping @Sendable (Int, TimeInterval?) -> Void) async throws {
        prefetching = prefetch
        readAheadAllowed = !prefetch
        prefetchBlocksRemaining = prefetch ? 7 : nil
        progress("正在读取视频索引", 0)
        let initial = 0..<ProgressiveCache.blockSize
        let bootstrapStarted = ProcessInfo.processInfo.systemUptime
        let first: MediaRangeReply
        if let ranges { first = try await ranges.bootstrap(initial, bounded: prefetch, preferPrimary: preferPrimary, retryPreferredUnavailable: retryPreferredUnavailable, timing: routeTiming) }
        else { first = try await fetch(initial) }
        bootstrapTiming(ProcessInfo.processInfo.systemUptime - bootstrapStarted)
        let indexStarted = ProcessInfo.processInfo.systemUptime
        try Task.checkCancellation()
        guard first.total >= 16, first.total <= MP4Processor.maximumBytes,
              first.data.count == min(first.total, ProgressiveCache.blockSize) else { throw MediaError.invalidMedia }
        length = first.total; networkBytes = first.data.count
        firstBlock = first.data
        remember(first.data, block: 0); available.insert(0)
        var at = 0, count = 0, moovOffset: Int?, moov = Data(), media: [Range<Int>] = [], pssh: [Int] = []
        while at < length {
            try Task.checkCancellation(); count += 1
            guard count <= 4096, length - at >= 8 else { throw MediaError.invalidMedia }
            let header = try await raw(at: at, count: min(16, length - at))
            var size = try integer(header, at: 0, width: 4), width = 8
            if size == 1 { size = try integer(header, at: 8, width: 8); width = 16 }
            else if size == 0 { size = length - at }
            guard size >= width, size <= length - at else { throw MediaError.invalidMedia }
            let type = String(data: header.subdata(in: 4..<8), encoding: .isoLatin1) ?? ""
            if at == 0 {
                guard type == "ftyp", size <= ProgressiveCache.blockSize else { throw MediaError.invalidMedia }
                fileType = first.data.subdata(in: 0..<size)
            }
            if ["moof", "mfra", "sidx"].contains(type) { throw MediaError.unsupported }
            if type == "moov" {
                guard moovOffset == nil, size <= 32 * 1024 * 1024 else { throw MediaError.invalidMedia }
                moovOffset = at; moov = try await raw(at: at, count: size)
            } else if type == "mdat" { media.append((at + width)..<(at + size)) }
            else if type == "pssh" { pssh.append(at) }
            at += size
        }
        guard let moovOffset else { throw MediaError.invalidMedia }
        let descriptor = try MP4Processor.streamPlan(length: length, moovOffset: moovOffset, moov: moov,
            media: media, psshOffsets: pssh, encrypted: track.encrypted, spade: track.spadeA, expectedDuration: track.expectedDuration)
        let identity = Data((episodeID + ":" + track.definition + ":" + String(length) + ":" + track.spadeA).utf8) + moov + Data(SHA256.hash(data: first.data))
        let key = SHA256.hash(data: identity + (first.representationDigests["sha-256"] ?? first.representationDigests["sha-512"] ?? Data())).map { String(format: "%02x", $0) }.joined()
        await cache.acquire(key)
        guard !closed else { await cache.release(key); throw CancellationError() }
        cacheKey = key
        try Task.checkCancellation()
        for (index, bytes) in memory {
            if (try? await cache.store(bytes, key: key, block: index)) == true { noteStored(index) }
        }
        plan = descriptor
        firstMediaRange = media.first(where: { !$0.isEmpty })
        startTransferIfNeeded()
        if let probe = descriptor.probe, let key = descriptor.key {
            let cipher = try await raw(at: probe.offset, count: probe.size)
            let plain = try HGCrypto.aesCTR(cipher, key: key, iv: probe.iv)
            try MP4Processor.validateStreamProbe(plain, plan: descriptor)
        }
        let indexDuration = ProcessInfo.processInfo.systemUptime - indexStarted
        indexTiming(indexDuration)
        startupTiming = StartupTiming(route: ranges == nil ? nil : max(0, first.firstByteAt - bootstrapStarted),
            index: indexDuration, firstBlock: max(0, first.completedAt - first.firstByteAt),
            firstByte: ranges == nil ? nil : max(0, first.firstByteAt - first.startedAt),
            networkProtocol: first.networkProtocol, reusedConnection: first.reusedConnection)
        if prefetch, prefetchPrefix {
            for index in 1..<min(4, blockCount) { _ = try await block(index) }
        }
        indexBytes = metrics().availableBytes
        report()
    }

    func cacheStartupPrefix() async throws {
        // initialize already verified and stored block zero.
        if blockCount > 1 { _ = try await block(1) }
    }

    func prefetchEpisodePrefix() async throws {
        guard let media = firstMediaRange else { return }
        let size = ProgressiveCache.blockSize
        let first = media.lowerBound / size
        let end = min(first + 3, (media.upperBound - 1) / size + 1)
        let missing = (first..<end).filter { !available.contains($0) }.prefix(2)
        for index in missing {
            do { _ = try await block(index) }
            catch {
                try Task.checkCancellation()
                break // Keep the validated index if this optional range is unavailable.
            }
        }
    }

    func takeoverReadiness() -> (bytes: Int, beyondIndex: Bool) {
        let bytes = metrics().availableBytes
        return (bytes, bytes > indexBytes)
    }

    func setPrefetchDownloadAllowed(_ allowed: Bool) {
        guard prefetching, !closed else { return }
        streamControl.setPaused(!allowed)
        guard allowed else { return }
        prefetchBlocksRemaining = nil
        readAheadAllowed = true
        startTransferIfNeeded()
    }

    func deferUncachedReads() { defersUncachedReads = true }

    func parkForPreview() {
        paused = true
        defersUncachedReads = true
        readAheadAllowed = false
        stopTransfer()
    }

    func activate(readAhead: Bool, onDemandMiss: (@Sendable () -> Void)? = nil, progress: @escaping @Sendable (String, Double) -> Void) async {
        if prefetching { promotedTransferID = transferID }
        prefetching = false
        defersUncachedReads = false
        streamControl.setPaused(false)
        prefetchBlocksRemaining = nil
        self.progress = progress
        self.onDemandMiss = onDemandMiss
        report()
        await setReadAheadAllowed(readAhead)
    }

    func metrics() -> Metrics {
        let bytes = available.reduce(0) { $0 + min(ProgressiveCache.blockSize, length - $1 * ProgressiveCache.blockSize) }
        return Metrics(length: length, networkBytes: networkBytes, availableBytes: bytes)
    }
    private(set) var lastNetworkReadFailure: TimeInterval?

    func readForPlayback(at offset: Int, count: Int) async throws -> Data {
        do { return try await read(at: offset, count: count) }
        catch {
            if let media = error as? MediaError, media == .transport || media == .temporaryCDNFailure {
                lastNetworkReadFailure = ProcessInfo.processInfo.systemUptime
            }
            throw error
        }
    }

    func read(at offset: Int, count: Int, respectPause: Bool = true) async throws -> Data {
        if respectPause { try await waitUntilResumed() }
        guard !closed, let plan, offset >= 0, count >= 0, count <= ProgressiveCache.blockSize,
              offset <= length, count <= length - offset else { throw MediaError.invalidMedia }
        if count == 0 { return Data() }
        let end = offset + count
        if end <= fileType.count { return fileType.subdata(in: offset..<end) }
        let moov = plan.patches[0]
        if offset >= moov.offset, end <= moov.offset + moov.data.count {
            return moov.data.subdata(in: (offset - moov.offset)..<(end - moov.offset))
        }
        var output = try await raw(at: offset, count: count, respectPause: respectPause)
        try Task.checkCancellation()
        if let key = plan.key {
            var low = 0, high = plan.samples.count
            while low < high {
                let middle = (low + high) / 2, sample = plan.samples[middle]
                if sample.offset + sample.size <= offset { low = middle + 1 } else { high = middle }
            }
            var index = low
            while index < plan.samples.count && plan.samples[index].offset < end {
                try Task.checkCancellation()
                let sample = plan.samples[index]
                let plain: Data
                if let cached = sampleMemory[sample.offset] { plain = cached }
                else {
                    let cipher = try await raw(at: sample.offset, count: sample.size, respectPause: respectPause)
                    plain = try HGCrypto.aesCTR(cipher, key: key, iv: sample.iv)
                    sampleMemory[sample.offset] = plain; sampleOrder.append(sample.offset)
                    var used = sampleMemory.values.reduce(0) { $0 + $1.count }
                    while used > 8 * 1024 * 1024 && sampleOrder.count > 1 {
                        let oldest = sampleOrder.removeFirst(); used -= sampleMemory.removeValue(forKey: oldest)?.count ?? 0
                    }
                }
                let start = max(offset, sample.offset), stop = min(end, sample.offset + sample.size)
                output.replaceSubrange((start - offset)..<(stop - offset), with: plain.subdata(in: (start - sample.offset)..<(stop - sample.offset)))
                index += 1
            }
        }
        for patch in plan.patches {
            let start = max(offset, patch.offset), stop = min(end, patch.offset + patch.data.count)
            if start < stop {
                output.replaceSubrange((start - offset)..<(stop - offset), with: patch.data.subdata(in: (start - patch.offset)..<(stop - patch.offset)))
            }
        }
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        return output
    }
    private func raw(at offset: Int, count: Int, respectPause: Bool = true) async throws -> Data {
        guard offset >= 0, count >= 0, offset <= length, count <= length - offset else { throw MediaError.invalidMedia }
        var output = Data(); output.reserveCapacity(count)
        var position = offset
        while position < offset + count {
            if respectPause { try await waitUntilResumed() }
            let index = position / ProgressiveCache.blockSize
            let bytes: Data
            if respectPause, defersUncachedReads {
                do {
                    bytes = try await block(index, cacheOnly: true)
                } catch MediaError.invalidMedia {
                    try await waitUntilResumed(requireActivation: true)
                    bytes = try await block(index)
                }
            } else {
                bytes = try await block(index, cacheOnly: !respectPause)
            }
            let local = position % ProgressiveCache.blockSize, amount = min(bytes.count - local, offset + count - position)
            guard amount > 0 else { throw MediaError.invalidMedia }
            output.append(bytes.subdata(in: local..<(local + amount))); position += amount
        }
        return output
    }
    private func block(_ index: Int, cacheOnly: Bool = false) async throws -> Data {
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        if index == 0, !firstBlock.isEmpty { return firstBlock }
        if let data = memory[index] { return data }
        if cacheOnly {
            let expected = min(ProgressiveCache.blockSize, length - index * ProgressiveCache.blockSize)
            guard let key = cacheKey, let data = await cache.read(key: key, block: index, expected: expected) else {
                throw MediaError.invalidMedia
            }
            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }
            remember(data, block: index)
            return data
        }
        let loading = startBlock(index)
        let reader = UUID()
        let data = try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                guard !Task.isCancelled, !closed else { continuation.resume(throwing: CancellationError()); return }
                readers[reader] = continuation
                Task { finishReader(reader, result: await loading.result) }
            }
        }, onCancel: { Task { await self.finishReader(reader, result: .failure(CancellationError())) } })
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        return data
    }

    private func finishReader(_ reader: UUID, result: Result<Data, Error>) {
        readers.removeValue(forKey: reader)?.resume(with: result)
    }

    private func startBlock(_ index: Int) -> Task<Data, Error> {
        if let existing = pending[index] { return existing.task }
        let start = index * ProgressiveCache.blockSize
        let end = min(start + ProgressiveCache.blockSize, length)
        let identifier = UUID()
        let task = Task {
            do {
                try Task.checkCancellation()
                if let key = cacheKey, let cached = await cache.read(key: key, block: index, expected: end - start) {
                    try await completed(cached, block: index, identifier: identifier, downloaded: false)
                    return cached
                }
                try Task.checkCancellation()
                if ranges != nil, plan != nil, prefetchBlocksRemaining == nil {
                    let data = try await streamedBlock(index)
                    pending.removeValue(forKey: index)
                    return data
                }
                let reply: MediaRangeReply
                if let remaining = prefetchBlocksRemaining, let ranges {
                    guard remaining > 0 else { throw MediaError.unavailable }
                    prefetchBlocksRemaining = remaining - 1
                    reply = try await ranges.read(start..<end, attempts: 1)
                } else {
                    reply = try await fetch(start..<end)
                }
                guard reply.total == length, reply.data.count == end - start else { throw MediaError.invalidMedia }
                try await completed(reply.data, block: index, identifier: identifier, downloaded: true)
                return reply.data
            } catch {
                if let current = pending[index], current.id == identifier {
                    pending.removeValue(forKey: index)
                }
                throw error
            }
        }
        pending[index] = Pending(id: identifier, task: task)
        return task
    }

    private func completed(_ data: Data, block: Int, identifier: UUID, downloaded: Bool) async throws {
        try Task.checkCancellation()
        guard !closed, pending[block]?.id == identifier else { throw CancellationError() }
        if downloaded { networkBytes += data.count }
        else { noteStored(block) }
        remember(data, block: block); available.insert(block); report()
        if downloaded, let key = cacheKey, (try? await cache.store(data, key: key, block: block)) == true {
            noteStored(block)
        }
        try Task.checkCancellation()
        guard !closed, pending[block]?.id == identifier else { throw CancellationError() }
        pending.removeValue(forKey: block)
    }

    private var blockCount: Int { (length + ProgressiveCache.blockSize - 1) / ProgressiveCache.blockSize }

    private func noteStored(_ index: Int) {
        persisted.insert(index)
        if persisted.count == blockCount, fullyStoredAt == nil {
            fullyStoredAt = ProcessInfo.processInfo.systemUptime
            let completions = completionWaiters.values
            completionWaiters.removeAll()
            for completion in completions { completion.resume() }
        }
    }

    func waitUntilComplete() async throws {
        let id = UUID()
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if closed || Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else if fullyStoredAt != nil { continuation.resume() }
                else { completionWaiters[id] = continuation }
            }
        }, onCancel: { Task { await self.cancelCompletionWaiter(id) } })
    }

    private func cancelCompletionWaiter(_ id: UUID) {
        completionWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    func selectedRoute() async -> URL? { await ranges?.selectedURL() }

    func writeCompleted(to url: URL) async throws {
        guard persisted.count == blockCount, length > 0 else { throw MediaError.unavailable }
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw MediaError.transport }
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        for offset in stride(from: 0, to: length, by: ProgressiveCache.blockSize) {
            try Task.checkCancellation()
            try file.write(contentsOf: await read(at: offset, count: min(ProgressiveCache.blockSize, length - offset), respectPause: false))
        }
    }

    func downloadTiming() -> (completedAt: TimeInterval?, readyAt: [Int: TimeInterval]) {
        (fullyStoredAt, blockReady)
    }

    private func streamedBlock(_ index: Int) async throws -> Data {
        try await waitUntilResumed(requireActivation: true)
        if let bytes = memory[index] { return bytes }
        onDemandMiss?()
        // Preserve outstanding readers when a seek changes the transfer's starting block.
        if transfer != nil, index != transferCursor,
           prioritizeNextMiss || index < transferCursor || (index >= transferEnd && transferID != promotedTransferID) {
            stopTransfer()
        }
        prioritizeNextMiss = false
        available.remove(index)
        persisted.remove(index)
        startTransferIfNeeded(at: index)
        return try await withCheckedThrowingContinuation { streamWaiters[index] = $0 }
    }

    private func startTransferIfNeeded(at requested: Int? = nil) {
        guard let ranges, transfer == nil, !closed, !defersUncachedReads, readAheadAllowed || requested != nil, plan != nil else { return }
        guard let start = requested ?? (0..<blockCount).first(where: { !available.contains($0) }) else { return }
        let id = UUID()
        transferID = id
        transferCursor = start
        transferEnd = endOfGap(from: start)
        transfer = Task { await self.runTransfer(ranges, id: id) }
    }

    private func endOfGap(from start: Int) -> Int {
        ((start + 1)..<blockCount).first(where: { available.contains($0) }) ?? blockCount
    }

    private func runTransfer(_ ranges: MediaRangeSession, id: UUID) async {
        let size = ProgressiveCache.blockSize
        var failures = 0
        do {
            while transferID == id {
                if (!readAheadAllowed || promotedTransferID == id), let requested = streamWaiters.keys.min() {
                    transferCursor = requested
                }
                else if !readAheadAllowed, failures == 0, streamWaiters.isEmpty { break }
                guard let start = (transferCursor..<blockCount).first(where: { !available.contains($0) })
                    ?? (0..<blockCount).first(where: { !available.contains($0) }) else { break }
                transferCursor = start
                transferEnd = endOfGap(from: start)
                if let key = cacheKey, let bytes = await cache.read(key: key, block: start, expected: min(size, length - start * size)) {
                    guard transferID == id else { return }
                    noteStored(start)
                    publish(bytes, at: start)
                    transferCursor += 1
                    continue
                }
                guard transferID == id else { return }
                if !readAheadAllowed { transferEnd = start + 1 }
                let span = (start * size)..<min(transferEnd * size, length)
                do {
                    try await ranges.stream(span, useBackup: failures >= 2, control: streamControl) { offset, data in
                        try await self.consume(data, index: offset / size, id: id)
                    }
                    failures = 0
                    report()
                } catch let error as MediaError where [.transport, .invalidMedia, .temporaryCDNFailure].contains(error) {
                    guard transferID == id else { return }
                    failures = transferCursor > start ? 1 : failures + 1
                    if prefetching {
                        failures = min(failures, 3)
                        try await Task.sleep(for: .seconds(1 << (failures - 1)))
                    } else {
                        guard failures < 3 else { throw error }
                        try await Task.sleep(nanoseconds: failures == 1 ? 250_000_000 : 600_000_000)
                    }
                }
            }
            if transferID == id { cancelTransfer(error: MediaError.transport) }
        } catch {
            if transferID == id { cancelTransfer(error: error) }
        }
    }

    private func consume(_ bytes: Data, index: Int, id: UUID) async throws {
        guard transferID == id, transferCursor == index, let key = cacheKey else { throw CancellationError() }
        let stored = (try? await cache.store(bytes, key: key, block: index)) == true
        guard transferID == id else { throw CancellationError() }
        if stored { noteStored(index) }
        networkBytes += bytes.count
        publish(bytes, at: index)
        transferCursor += 1
    }

    private func publish(_ bytes: Data, at index: Int) {
        remember(bytes, block: index)
        available.insert(index)
        report()
        streamWaiters.removeValue(forKey: index)?.resume(returning: bytes)
    }

    private func stopTransfer() {
        transferID = nil
        promotedTransferID = nil
        transfer?.cancel()
        transfer = nil
    }

    private func cancelTransfer(error: Error = CancellationError()) {
        stopTransfer()
        let waiting = streamWaiters.values
        streamWaiters.removeAll()
        for waiter in waiting { waiter.resume(throwing: error) }
    }

    func prioritizeSeek() {
        prioritizeNextMiss = true
        setPaused(false)
    }

    func setReadAheadAllowed(_ allowed: Bool) async {
        readAheadAllowed = allowed
        if !allowed {
            stopTransfer()
            startTransferIfNeeded(at: streamWaiters.keys.min())
            await ranges?.cancelProbes()
        } else {
            startTransferIfNeeded(at: streamWaiters.keys.min())
            resumeWaitingReads()
        }
    }

    private func remember(_ data: Data, block: Int) {
        if blockReady[block] == nil { blockReady[block] = ProcessInfo.processInfo.systemUptime }
        memory[block] = data; order.removeAll { $0 == block }; order.append(block)
        while order.count > ProgressiveCache.memoryBlockLimit { memory.removeValue(forKey: order.removeFirst()) }
    }
    private func report() { let value = metrics(); progress("边下边播", min(1, Double(value.availableBytes) / Double(max(1, length)))) }
    private func integer(_ bytes: Data, at: Int, width: Int) throws -> Int {
        guard at >= 0, width <= bytes.count - at else { throw MediaError.invalidMedia }
        var value: UInt64 = 0
        for byte in bytes.subdata(in: at..<(at + width)) { value = (value << 8) | UInt64(byte) }
        guard value <= UInt64(Int.max) else { throw MediaError.invalidMedia }; return Int(value)
    }
    func setPaused(_ value: Bool) {
        guard !closed else { return }
        paused = value
        resumeWaitingReads()
    }
    private var readingAllowed: Bool { !paused }

    private func resumeWaitingReads() {
        guard readingAllowed else { return }
        let ready = waiters.filter { !($0.value.requireActivation && defersUncachedReads) }
        for (id, waiter) in ready {
            waiters.removeValue(forKey: id)
            waiter.continuation.resume()
        }
    }
    private func waitUntilResumed(requireActivation: Bool = false) async throws {
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        guard !readingAllowed || (requireActivation && defersUncachedReads) else { return }
        let id = UUID()
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled || closed { continuation.resume(throwing: CancellationError()) }
                else if readingAllowed && !(requireActivation && defersUncachedReads) { continuation.resume() }
                else { waiters[id] = (requireActivation, continuation) }
            }
        }, onCancel: { Task { await self.cancelWaiter(id) } })
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
    }
    private func cancelWaiter(_ id: UUID) { waiters.removeValue(forKey: id)?.continuation.resume(throwing: CancellationError()) }
    func close() async {
        guard !closed else { return }
        closed = true
        cancelTransfer()
        let values = waiters.values; waiters.removeAll(); for waiter in values { waiter.continuation.resume(throwing: CancellationError()) }
        let completions = completionWaiters.values; completionWaiters.removeAll()
        for completion in completions { completion.resume(throwing: CancellationError()) }
        let waitingReaders = readers.values; readers.removeAll()
        for reader in waitingReaders { reader.resume(throwing: CancellationError()) }
        for value in pending.values { value.task.cancel() }; pending.removeAll()
        memory.removeAll(); sampleMemory.removeAll(); firstBlock = Data(); fileType = Data(); plan = nil
        await ranges?.cancelProbes()
        if let key = cacheKey { cacheKey = nil; await cache.release(key) }
    }
}
