// SPDX-License-Identifier: GPL-3.0-only
import Foundation

struct MediaRangeReply: Sendable {
    let data: Data
    let total: Int
    var representationDigests: [String: Data] = [:]
    var startedAt: TimeInterval = 0
    var firstByteAt: TimeInterval = 0
    var completedAt: TimeInterval = 0
    var networkProtocol: String?
    var reusedConnection: Bool?
}

/// Share the connection pool across production ranges and credential-free HEAD requests.
enum MediaConnections {
    private static let recentKey = "playback.recentCDN.v1"
    private static let routesKey = "playback.cdnBySuffix.v1"
    private static let lock = NSLock()
    private static var warmed: [String: TimeInterval] = [:]
    static let userAgent = "Mozilla/5.0"
    static let session = URLSession(configuration: configuration(.ephemeral))
    static var http3: Bool { UserDefaults.standard.bool(forKey: "playback.tryHTTP3") }

    static func configuration(_ supplied: URLSessionConfiguration) -> URLSessionConfiguration {
        let config = supplied.copy() as! URLSessionConfiguration
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = .greatestFiniteMagnitude
        return config
    }

    static func warmRecent() {
        for host in UserDefaults.standard.stringArray(forKey: recentKey) ?? [] {
            if let url = URL(string: "https://\(host)/") { warm(url) }
        }
    }

    static func warm(_ url: URL) {
        guard MediaRangeHTTP.allowed(url), let host = url.host?.lowercased(),
              let origin = URL(string: "https://\(host)/") else { return }
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        defer { lock.unlock() }
        warmed = warmed.filter { now - $0.value < 30 }
        guard warmed[host] == nil else { return }
        warmed[host] = now
        var request = URLRequest(url: origin, timeoutInterval: 3)
        request.httpMethod = "HEAD"
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.assumesHTTP3Capable = http3
        let task = session.dataTask(with: request) { _, _, _ in }
        task.delegate = NoRedirect.shared
        task.priority = URLSessionTask.lowPriority
        task.resume()
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        static let shared = NoRedirect()
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static func suffix(_ host: String) -> String {
        host.split(separator: ".").suffix(2).joined(separator: ".")
    }

    static func remembered(for url: URL) -> String? {
        guard let host = url.host?.lowercased() else { return nil }
        return (UserDefaults.standard.dictionary(forKey: routesKey) as? [String: String])?[suffix(host)]
    }

    static func remember(_ chosen: URL, for original: URL) {
        guard MediaRangeHTTP.allowed(chosen), let host = chosen.host?.lowercased(),
              let originalHost = original.host?.lowercased() else { return }
        lock.lock()
        defer { lock.unlock() }
        let recent = UserDefaults.standard.stringArray(forKey: recentKey) ?? []
        if recent.first != host {
            UserDefaults.standard.set(Array(([host] + recent.filter { $0 != host }).prefix(4)), forKey: recentKey)
        }
        let routes = UserDefaults.standard.dictionary(forKey: routesKey) as? [String: String] ?? [:]
        if routes[suffix(originalHost)] != host {
            var updated = routes
            updated[suffix(originalHost)] = host
            UserDefaults.standard.set(updated, forKey: routesKey)
        }
    }
}

/// One session per selected rendition. After the first read, a mirror must identify
/// the same complete representation. A digest of the current 206 body is insufficient.
actor MediaRangeSession {
    private let urls: [URL]
    private let configuration: URLSessionConfiguration?
    private var preferred = 0
    private var total: Int?
    private var origin = 0
    private var digests: [String: Data] = [:]
    private var stopped = false
    private var probeTasks: [Task<Void, Never>] = []

    init(url: URL, backups: [URL] = [], configuration: URLSessionConfiguration? = nil) {
        self.urls = [url] + backups.filter(MediaRangeHTTP.allowed).prefix(2)
        self.configuration = configuration
    }

    private enum ProbeEvent: Sendable {
        case firstByte(Int)
        case finished(Int, Result<MediaRangeReply, Error>)
    }

    func bootstrap(_ range: Range<Int>, bounded: Bool = false, preferPrimary: Bool = false, retryPreferredUnavailable: Bool = false, timing: @escaping @Sendable (Int, TimeInterval?) -> Void) async throws -> MediaRangeReply {
        if urls.count == 1 {
            let reply = try await read(range, attempts: bounded ? 1 : 5)
            timing(0, reply.firstByteAt - reply.startedAt)
            return reply
        }
        if preferPrimary {
            do {
                let reply = try await MediaRangeHTTP.fetch(urls[0], range: range, configuration: configuration, firstByteTimeout: 0.6)
                timing(0, reply.firstByteAt - reply.startedAt)
                origin = 0; preferred = 0; total = reply.total; digests = reply.representationDigests
                return reply
            } catch is CancellationError { throw CancellationError() }
            catch MediaError.unavailable where !retryPreferredUnavailable { stopped = true; throw MediaError.unavailable }
            catch { try Task.checkCancellation() }
        }
        let (events, sink) = AsyncStream<ProbeEvent>.makeStream()
        let tasks = urls.enumerated().map { index, url in
            Task { [configuration] in
                do {
                    let reply = try await MediaRangeHTTP.fetch(url, range: range, configuration: configuration, firstByte: {
                        timing(index, $0)
                        sink.yield(.firstByte(index))
                    })
                    sink.yield(.finished(index, .success(reply)))
                } catch {
                    timing(index, nil)
                    sink.yield(.finished(index, .failure(error)))
                }
            }
        }
        probeTasks = tasks
        defer { sink.finish(); cancelProbes() }
        var order: [Int] = []
        var results: [Int: Result<MediaRangeReply, Error>] = [:]
        for await event in events {
            try Task.checkCancellation()
            switch event {
            case let .firstByte(index):
                order.append(index)
            case let .finished(index, result):
                results[index] = result
            }
            if let index = order.first(where: {
                if case .failure? = results[$0] { return false }
                return true
            }), case let .success(reply)? = results[index] {
                preferred = index
                origin = index
                total = reply.total
                digests = reply.representationDigests
                return reply
            }
            if results.count == urls.count { break }
        }
        try Task.checkCancellation()
        if case .failure(MediaError.unavailable)? = results[0] { throw MediaError.unavailable }
        // The established retry policy also covers a transient failure of every probe.
        guard !bounded else { throw MediaError.transport }
        return try await read(range)
    }

    func cancelProbes() {
        for task in probeTasks { task.cancel() }
        probeTasks.removeAll()
    }

    func stream(_ range: Range<Int>, useBackup: Bool = false, control: MediaRangeHTTP.StreamControl? = nil, consume: @escaping MediaRangeHTTP.ChunkConsumer) async throws {
        guard !stopped, let total else { throw MediaError.unavailable }
        let index = useBackup && !digests.isEmpty ? (preferred + 1) % urls.count : preferred
        let identity = digests
        let isOrigin = index == origin
        do {
            _ = try await MediaRangeHTTP.fetch(urls[index], range: range, configuration: configuration,
                validate: { actualTotal, actualDigests in
                    guard total == actualTotal else { return false }
                    let common = identity.keys.filter { actualDigests[$0] != nil }
                    return (isOrigin && (identity.isEmpty || actualDigests.isEmpty)) ||
                        (!common.isEmpty && common.allSatisfy { identity[$0] == actualDigests[$0] })
                }, consume: consume, control: control)
            preferred = index
        } catch MediaError.unavailable {
            stopped = true
            throw MediaError.unavailable
        }
    }

    func selectedURL() -> URL { urls[preferred] }

    func read(_ range: Range<Int>, attempts: Int = 5) async throws -> MediaRangeReply {
        var index = preferred
        var delay: UInt64 = 250_000_000
        for attempt in 1...max(1, attempts) {
            try Task.checkCancellation()
            guard !stopped else { throw MediaError.unavailable }
            let reply: MediaRangeReply
            do {
                reply = try await MediaRangeHTTP.fetch(urls[index], range: range, configuration: configuration)
            } catch MediaError.unavailable {
                stopped = true
                throw MediaError.unavailable
            } catch let error as MediaError {
                guard attempt < attempts, [.transport, .invalidMedia, .temporaryCDNFailure].contains(error) else { throw error }
                if error == .temporaryCDNFailure && urls.count > 1 && (total == nil || !digests.isEmpty) {
                    index = (index + 1) % urls.count
                }
                try await Task.sleep(nanoseconds: delay)
                delay = 600_000_000
                continue
            }
            try Task.checkCancellation()
            guard !stopped else { throw MediaError.unavailable }
            if let total {
                guard reply.total == total else { throw MediaError.invalidMedia }
                if urls.count > 1 && (index != origin || (!digests.isEmpty && !reply.representationDigests.isEmpty)) {
                    let common = digests.keys.filter { reply.representationDigests[$0] != nil }
                    guard !common.isEmpty, common.allSatisfy({ digests[$0] == reply.representationDigests[$0] }) else {
                        throw MediaError.invalidMedia
                    }
                }
            } else {
                total = reply.total
                origin = index
                digests = reply.representationDigests
            }
            preferred = index
            return reply
        }
        throw MediaError.transport
    }
}

/// Bounded HTTP 206 reads. Never downloads a whole response from a server ignoring Range.
final class MediaRangeHTTP: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    typealias ChunkConsumer = @Sendable (Int, Data) async throws -> Void

    /// The source can yield a live request without discarding the response or its partial block.
    final class StreamControl: @unchecked Sendable {
        private let lock = NSLock()
        private weak var transfer: MediaRangeHTTP?
        private var paused = false

        func setPaused(_ value: Bool) {
            lock.lock()
            defer { lock.unlock() }
            paused = value
            transfer?.setSuspended(value)
        }

        fileprivate func attach(_ transfer: MediaRangeHTTP) {
            lock.lock()
            defer { lock.unlock() }
            self.transfer = transfer
            transfer.setSuspended(paused)
        }
    }

    private let range: Range<Int>
    private let firstByte: (@Sendable (TimeInterval) -> Void)?
    private let validate: (@Sendable (Int, [String: Data]) -> Bool)?
    private let consume: ChunkConsumer?
    private var received = 0
    private var emitted = 0
    private let lock = NSLock()
    private var continuation: CheckedContinuation<MediaRangeReply, Error>?
    private var ownedSession: URLSession?
    private var task: URLSessionDataTask?
    private var cancelled = false
    private var suspended = false
    private var pendingWrites = 0
    private var readsPausedForWrites = false
    // Updated on the delegate queue. Each batch waits for the preceding batch off that queue.
    private var writeTail: Task<Void, Error>?
    private var idleTimeout = false
    private var lastDataAt: TimeInterval = 0
    private var idleTimer: DispatchSourceTimer?
    private var failure: Error?
    private var bytes = Data()
    private var total = 0
    private var startedAt: TimeInterval = 0
    private var lastByteAt: TimeInterval = 0
    private var firstByteAt: TimeInterval = 0
    private var expected = 0
    private var networkProtocol: String?
    private var reusedConnection: Bool?
    private var representationDigests: [String: Data] = [:]

    private init(range: Range<Int>, firstByte: (@Sendable (TimeInterval) -> Void)?,
                 validate: (@Sendable (Int, [String: Data]) -> Bool)?, consume: ChunkConsumer?) {
        self.range = range
        self.firstByte = firstByte
        self.validate = validate
        self.consume = consume
    }
    static func allowed(_ url: URL) -> Bool {
        VideoTrack.allowsMediaURL(url)
    }
    /// An allowed media host may answer 302 to another CDN for load balancing. Seen so far: *.vegslb.com, *.bdcgslb.com
    /// (2026-11-06), *.idouyinvod.com and *.smtcdns.com (2026-11-08). The set changes without notice and rejecting an
    /// unlisted CDN made episodes fail at random, so any public HTTPS host name is followed. The first URL must still be
    /// allowed(); credentials are never forwarded, and every reply is checked for an exact 206 range and the same total.
    static func allowedAfterRedirect(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              let host = url.host?.lowercased(), url.port == nil || url.port == 443 else { return false }
        if allowed(url) { return true }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, labels.allSatisfy({ !$0.isEmpty }), host.count <= 253,
              !host.contains(":"), !labels.allSatisfy({ $0.allSatisfy(\.isNumber) }),
              let top = labels.last, top.contains(where: \.isLetter) else { return false }
        return !["localhost", "local", "internal", "lan", "home", "arpa"].contains(String(top))
    }

    static func fetch(_ url: URL, range: Range<Int>, configuration: URLSessionConfiguration? = nil,
                      validate: (@Sendable (Int, [String: Data]) -> Bool)? = nil,
                      consume: ChunkConsumer? = nil,
                      control: StreamControl? = nil,
                      firstByteTimeout: TimeInterval? = nil,
                      firstByte: (@Sendable (TimeInterval) -> Void)? = nil) async throws -> MediaRangeReply {
        guard allowed(url), range.lowerBound >= 0, !range.isEmpty, range.count <= 32 * 1024 * 1024,
              range.upperBound <= MP4Processor.maximumBytes else { throw MediaError.invalidMedia }
        let transfer = MediaRangeHTTP(range: range, firstByte: firstByte, validate: validate, consume: consume)
        control?.attach(transfer)
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { transfer.start(url, configuration: configuration, firstByteTimeout: firstByteTimeout, continuation: $0) }
        }, onCancel: { transfer.cancel() })
    }
    private func start(_ url: URL, configuration supplied: URLSessionConfiguration?, firstByteTimeout: TimeInterval?, continuation: CheckedContinuation<MediaRangeReply, Error>) {
        lock.lock()
        if cancelled { lock.unlock(); continuation.resume(throwing: CancellationError()); return }
        self.continuation = continuation
        let session: URLSession
        if let supplied {
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 1
            session = URLSession(configuration: MediaConnections.configuration(supplied), delegate: self, delegateQueue: queue)
            ownedSession = session
        } else {
            session = MediaConnections.session
        }
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        request.assumesHTTP3Capable = supplied == nil && MediaConnections.http3
        request.setValue(MediaConnections.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
        let task = session.dataTask(with: request)
        if supplied == nil { task.delegate = self }
        self.task = task
        startedAt = ProcessInfo.processInfo.systemUptime
        lastDataAt = startedAt
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + .seconds(15), repeating: .milliseconds(250))
        timer.setEventHandler { [weak self] in self?.checkIdle() }
        idleTimer = timer
        timer.resume()
        if let firstByteTimeout {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + firstByteTimeout) { [weak self] in
                self?.checkFirstByte()
            }
        }
        if !suspended { task.resume() }
        lock.unlock()
    }

    private func setSuspended(_ value: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard suspended != value, !cancelled, !idleTimeout else { return }
        suspended = value
        guard !readsPausedForWrites else { return }
        if value { task?.suspend() }
        else {
            lastDataAt = ProcessInfo.processInfo.systemUptime
            task?.resume()
        }
    }

    private func checkFirstByte() {
        lock.lock()
        guard let task, !cancelled, firstByteAt == 0 else { lock.unlock(); return }
        idleTimeout = true
        lock.unlock()
        task.cancel()
    }

    private func checkIdle() {
        lock.lock()
        guard let task, !cancelled, !idleTimeout, !suspended, pendingWrites == 0, ProcessInfo.processInfo.systemUptime - lastDataAt >= 15 else {
            lock.unlock()
            return
        }
        idleTimeout = true
        lock.unlock()
        task.cancel()
    }

    private func cancel() { lock.lock(); cancelled = true; let task = task; lock.unlock(); task?.cancel() }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard response.value(forHTTPHeaderField: "Retry-After") == nil,
              let url = request.url, Self.allowedAfterRedirect(url) else {
            failure = MediaError.unavailable; completionHandler(nil); return
        }
        var safe = request; safe.httpShouldHandleCookies = false
        safe.assumesHTTP3Capable = request.assumesHTTP3Capable || (ownedSession == nil && MediaConnections.http3)
        safe.setValue(nil, forHTTPHeaderField: "Cookie"); safe.setValue(nil, forHTTPHeaderField: "Authorization")
        safe.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
        completionHandler(safe)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard failure == nil else { completionHandler(.cancel); return }
        guard let http = response as? HTTPURLResponse, let address = http.url, Self.allowedAfterRedirect(address) else {
            failure = MediaError.unavailable; completionHandler(.cancel); return
        }
        if http.value(forHTTPHeaderField: "Retry-After") != nil || (400..<500).contains(http.statusCode) {
            failure = MediaError.unavailable; completionHandler(.cancel); return
        }
        if [500, 502, 503, 504].contains(http.statusCode) {
            failure = MediaError.temporaryCDNFailure; completionHandler(.cancel); return
        }
        guard http.statusCode == 206,
              let header = http.value(forHTTPHeaderField: "Content-Range"),
              let parsed = Self.contentRange(header), parsed.start == range.lowerBound,
              parsed.total > 0, parsed.total <= MP4Processor.maximumBytes,
              parsed.end == min(range.upperBound, parsed.total) - 1,
              parsed.end >= parsed.start else {
            failure = MediaError.transport; completionHandler(.cancel); return
        }
        total = parsed.total; expected = parsed.end - parsed.start + 1
        guard response.expectedContentLength < 0 || response.expectedContentLength == Int64(expected),
              http.value(forHTTPHeaderField: "Content-Encoding").map({ $0.lowercased() == "identity" }) ?? true else {
            failure = MediaError.invalidMedia; completionHandler(.cancel); return
        }
        representationDigests = Self.fullDigests(http.value(forHTTPHeaderField: "Repr-Digest"))
        guard validate?(total, representationDigests) ?? true else {
            failure = MediaError.invalidMedia; completionHandler(.cancel); return
        }
        completionHandler(.allow)
    }
    /// RFC 9530 Repr-Digest covers the full representation, including on a partial response.
    private static func fullDigests(_ header: String?) -> [String: Data] {
        guard let header, header.utf8.count <= 4096 else { return [:] }
        var digests: [String: Data] = [:]
        for item in header.split(separator: ",") {
            let pair = item.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
            guard let raw = pair.first, raw == "sha-256" || raw == "sha-512" else { continue }
            let algorithm = String(raw)
            guard pair.count == 2, pair[1].first == ":", pair[1].last == ":", pair[1].count > 2,
                  let value = Data(base64Encoded: String(pair[1].dropFirst().dropLast())),
                  value.count == (algorithm == "sha-256" ? 32 : 64), digests[algorithm] == nil else { return [:] }
            digests[algorithm] = value
        }
        return digests
    }
    static func contentRange(_ text: String) -> (start: Int, end: Int, total: Int)? {
        guard text.hasPrefix("bytes "), text.count <= 100 else { return nil }
        let parts = text.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let total = Int(parts[1]) else { return nil }
        let limits = parts[0].split(separator: "-", omittingEmptySubsequences: false)
        guard limits.count == 2, let start = Int(limits[0]), let end = Int(limits[1]), start >= 0, end >= start, end < total else { return nil }
        return (start, end, total)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        guard !data.isEmpty else { return }
        guard data.count <= expected - received else { failure = MediaError.invalidMedia; dataTask.cancel(); return }
        lock.lock()
        lastDataAt = ProcessInfo.processInfo.systemUptime
        lastByteAt = lastDataAt
        if received == 0 { firstByteAt = lastByteAt }
        lock.unlock()
        if received == 0 { firstByte?(firstByteAt - startedAt) }
        received += data.count
        guard let consume else { bytes.append(data); return }
        var blocks: [(offset: Int, bytes: Data)] = []
        var cursor = data.startIndex
        while cursor < data.endIndex {
            let blockLength = min(ProgressiveCache.blockSize, expected - emitted)
            let count = min(blockLength - bytes.count, data.endIndex - cursor)
            bytes.append(contentsOf: data[cursor..<(cursor + count)])
            cursor += count
            guard bytes.count == blockLength else { continue }
            blocks.append((range.lowerBound + emitted, bytes))
            bytes = Data()
            emitted += blockLength
        }
        guard !blocks.isEmpty else { return }
        enqueueWrite(blocks, consume: consume)
    }

    private func enqueueWrite(_ blocks: [(offset: Int, bytes: Data)], consume: @escaping ChunkConsumer) {
        lock.lock()
        guard !cancelled, !idleTimeout else { lock.unlock(); return }
        // The final batch only needs a completion barrier. Pausing here can
        // delay delivery of the network completion for a fully received range.
        if received < expected, !readsPausedForWrites {
            readsPausedForWrites = true
            if !suspended { task?.suspend() }
        }
        pendingWrites += 1
        lock.unlock()

        let previous = writeTail
        writeTail = Task {
            defer { self.finishWrite() }
            do {
                try await previous?.value
                for block in blocks {
                    guard !self.transferCancelled else { throw CancellationError() }
                    try await consume(block.offset, block.bytes)
                }
            } catch {
                self.lock.withLock { self.task?.cancel() }
                throw error
            }
        }
    }

    private var transferCancelled: Bool {
        lock.withLock { cancelled || idleTimeout }
    }

    private func finishWrite() {
        lock.withLock {
            pendingWrites -= 1
            if pendingWrites == 0, readsPausedForWrites {
                readsPausedForWrites = false
                guard !cancelled, !idleTimeout, !suspended else { return }
                lastDataAt = ProcessInfo.processInfo.systemUptime
                task?.resume()
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        networkProtocol = metrics.transactionMetrics.last?.networkProtocolName
        reusedConnection = metrics.transactionMetrics.last?.isReusedConnection
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.withLock {
            self.task = nil
            idleTimer?.cancel()
            idleTimer = nil
        }
        let writes = writeTail
        writeTail = nil
        guard let writes else {
            complete(networkError: error, writeError: nil)
            return
        }
        Task {
            let result = await writes.result
            session.delegateQueue.addOperation {
                switch result {
                case .success: self.complete(networkError: error, writeError: nil)
                case .failure(let writeError): self.complete(networkError: error, writeError: writeError)
                }
            }
        }
    }

    private func complete(networkError error: Error?, writeError: Error?) {
        lock.lock()
        let completion = continuation
        continuation = nil
        let wasCancelled = cancelled
        let timedOut = idleTimeout
        let completedAt = lastByteAt
        lock.unlock()
        if wasCancelled { completion?.resume(throwing: CancellationError()) }
        else if timedOut { completion?.resume(throwing: MediaError.temporaryCDNFailure) }
        else if let failure = failure ?? writeError { completion?.resume(throwing: failure) }
        else if let error {
            let code = (error as? URLError)?.code
            if code == .cancelled { completion?.resume(throwing: CancellationError()) }
            else if code == .notConnectedToInternet { completion?.resume(throwing: MediaError.transport) }
            else if let code, [URLError.Code.timedOut, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed].contains(code) {
                completion?.resume(throwing: MediaError.temporaryCDNFailure)
            } else { completion?.resume(throwing: MediaError.unavailable) }
        }
        else if total > 0, received == expected {
            completion?.resume(returning: MediaRangeReply(data: bytes, total: total, representationDigests: representationDigests,
                startedAt: startedAt, firstByteAt: firstByteAt, completedAt: completedAt,
                networkProtocol: networkProtocol, reusedConnection: reusedConnection))
        }
        else { completion?.resume(throwing: MediaError.invalidMedia) }
        ownedSession?.finishTasksAndInvalidate()
        ownedSession = nil
    }
}
