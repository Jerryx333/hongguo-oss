// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Network

/// The player owns this server for the lifetime of its HTTP item.
final class ProgressivePlayback: @unchecked Sendable {
    let source: ProgressiveSource
    let url: URL
    private let server: LoopbackMediaServer

    private init(source: ProgressiveSource, server: LoopbackMediaServer, url: URL) {
        self.source = source
        self.server = server
        self.url = url
    }

    static func open(track: VideoTrack, episodeID: String,
                     progress: @Sendable @escaping (String, Double) -> Void = { _, _ in }) async throws -> ProgressivePlayback {
        let source = try await ProgressiveSource.open(track: track, episodeID: episodeID, progress: progress)
        return try await make(source: source)
    }

    static func make(source: ProgressiveSource) async throws -> ProgressivePlayback {
        do {
            let length = await source.metrics().length
            let server = try LoopbackMediaServer(length: length) { offset, count in
                try await source.readForPlayback(at: offset, count: count)
            }
            let url = try await server.start()
            return ProgressivePlayback(source: source, server: server, url: url)
        } catch {
            await source.close()
            throw error
        }
    }

    func cacheCompleted(track: VideoTrack, episodeID: String, preparer: MediaPreparer = .shared) async throws {
        try await source.waitUntilComplete()
        try await preparer.storeCompleted(source: source, track: track, episodeID: episodeID)
    }

    func pause() { command { await $0.setPaused(true) } }
    func resume() { command { await $0.setPaused(false) } }
    func activatePreview(onDemandMiss: @escaping @Sendable () -> Void) async {
        await withCheckedContinuation { continuation in
            server.command(onClosed: { continuation.resume() }) { [source] in
                await source.activate(readAhead: true, onDemandMiss: onDemandMiss) { _, _ in }
                await source.setPaused(false)
                continuation.resume()
            }
        }
    }

    func parkForPreview() {
        command { await $0.parkForPreview() }
    }
    func seek() { command { await $0.prioritizeSeek() } }
    func setReadAheadAllowed(_ allowed: Bool) { command { await $0.setReadAheadAllowed(allowed) } }
    private func command(_ operation: @escaping @Sendable (ProgressiveSource) async -> Void) {
        server.command { [source] in await operation(source) }
    }
    func close() {
        server.close()
        let source = self.source
        Task { await source.close() }
    }
    deinit { close() }
}

final class LoopbackMediaServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "hongguo.loopback-media")
    private let path = "/\(UUID().uuidString)/video.mp4"
    private let length: Int
    private let read: @Sendable (Int, Int) async throws -> Data
    private var clients: [UUID: Client] = [:]
    private var startup: CheckedContinuation<URL, Error>?
    private var closed = false
    private var sourceCommand: Task<Void, Never>?

    private final class Client {
        let connection: NWConnection
        var task: Task<Void, Never>?
        init(_ connection: NWConnection) { self.connection = connection }
    }

    init(length: Int, read: @escaping @Sendable (Int, Int) async throws -> Data) throws {
        self.length = length
        self.read = read
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> URL {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    guard !closed else { continuation.resume(throwing: CancellationError()); return }
                    startup = continuation
                    listener.stateUpdateHandler = { [weak self] state in self?.stateChanged(state) }
                    listener.newConnectionHandler = { [weak self] connection in
                        guard let self else { connection.cancel(); return }
                        self.accept(connection)
                    }
                    listener.start(queue: queue)
                }
            }
        }, onCancel: { self.close() })
    }

    private func stateChanged(_ state: NWListener.State) {
        switch state {
        case .ready:
            guard let port = listener.port,
                  let url = URL(string: "http://127.0.0.1:\(port.rawValue)\(path)") else { close(); return }
            startup?.resume(returning: url)
            startup = nil
        case .waiting, .failed, .cancelled: close()
        default: break
        }
    }

    private func accept(_ connection: NWConnection) {
        guard !closed, clients.count < 16 else { connection.cancel(); return }
        let id = UUID()
        clients[id] = Client(connection)
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.finish(id)
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 10) { [weak self] in
            if let client = self?.clients[id], client.task == nil { self?.finish(id) }
        }
        receive(id, header: Data())
    }

    private func receive(_ id: UUID, header: Data) {
        guard let client = clients[id] else { return }
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: 8192 - header.count) { [weak self] bytes, _, done, error in
            guard let self, let client = self.clients[id] else { return }
            let header = header + (bytes ?? Data())
            if let end = header.range(of: Data("\r\n\r\n".utf8)) {
                self.respond(id, client: client, header: String(decoding: header[..<end.lowerBound], as: UTF8.self))
            } else if done || error != nil || header.count >= 8192 { self.finish(id) }
            else { self.receive(id, header: header) }
        }
    }

    private func respond(_ id: UUID, client: Client, header: String) {
        let lines = header.components(separatedBy: "\r\n")
        let request = lines[0].split(separator: " ")
        let ranges = (request.first == "HEAD" ? [] : Array(lines.dropFirst())).compactMap { line -> String? in
            guard let colon = line.firstIndex(of: ":"), line[..<colon].lowercased() == "range" else { return nil }
            return line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let range = ranges.isEmpty ? 0..<length : (ranges.count == 1 ? Self.parseRange(ranges[0], length: length) : nil)
        let status: String
        if request.count != 3 { status = "400 Bad Request" }
        else if request[1] != path { status = "404 Not Found" }
        else if request[0] != "GET", request[0] != "HEAD" { status = "405 Method Not Allowed" }
        else if range == nil { status = "416 Range Not Satisfiable" }
        else { status = ranges.isEmpty ? "200 OK" : "206 Partial Content" }
        let body = status.hasPrefix("20") ? range : nil
        var response = "HTTP/1.1 \(status)\r\nConnection: close\r\nAccept-Ranges: bytes\r\nContent-Type: video/mp4\r\nContent-Length: \(body?.count ?? 0)\r\n"
        if status.hasPrefix("206"), let body {
            response += "Content-Range: bytes \(body.lowerBound)-\(body.upperBound - 1)/\(length)\r\n"
        } else if status.hasPrefix("416") { response += "Content-Range: bytes */\(length)\r\n" }
        else if status.hasPrefix("405") { response += "Allow: GET, HEAD\r\n" }
        let connection = client.connection
        let isHead = request.first == "HEAD"
        client.task = Task { [weak self, read, sourceCommand, response] in
            do {
                try await Self.send(Data((response + "\r\n").utf8), to: connection)
                if !isHead, let body {
                    await sourceCommand?.value
                    var offset = body.lowerBound
                    while offset < body.upperBound {
                        try Task.checkCancellation()
                        let blockRemainder = ProgressiveCache.blockSize - offset % ProgressiveCache.blockSize
                        let count = min(blockRemainder, body.upperBound - offset)
                        let bytes = try await read(offset, count)
                        guard bytes.count == count else { throw MediaError.invalidMedia }
                        try Task.checkCancellation()
                        try await Self.send(bytes, to: connection)
                        offset += count
                    }
                }
                try await Self.send(nil, to: connection)
            } catch {}
            self?.queue.async { [weak self] in self?.finish(id) }
        }
        // The client can abandon a blocked Range while the source is waiting for the CDN.
        // Keep receiving so TCP closure cancels that reader even before the next send.
        if !isHead, body != nil {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, _, _ in self?.finish(id) }
        }
    }

    private static func send(_ bytes: Data?, to connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: bytes, contentContext: bytes == nil ? .finalMessage : .defaultMessage,
                            isComplete: true, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }

    static func parseRange(_ header: String, length: Int) -> Range<Int>? {
        guard length > 0, header.lowercased().hasPrefix("bytes=") else { return nil }
        let endpoints = header.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard endpoints.count == 2 else { return nil }
        func number(_ text: Substring) -> Int? {
            guard !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int(text)
        }
        if endpoints[0].isEmpty {
            guard let suffix = number(endpoints[1]), suffix > 0 else { return nil }
            return max(0, length - suffix)..<length
        }
        guard let start = number(endpoints[0]), start < length else { return nil }
        if endpoints[1].isEmpty { return start..<length }
        guard let end = number(endpoints[1]), end >= start else { return nil }
        return start..<(min(end, length - 1) + 1)
    }

    private func finish(_ id: UUID) {
        guard let client = clients.removeValue(forKey: id) else { return }
        client.task?.cancel()
        client.connection.cancel()
    }

    func command(onClosed: @escaping @Sendable () -> Void = {}, _ operation: @escaping @Sendable () async -> Void) {
        queue.async { [self] in
            guard !closed else { onClosed(); return }
            let previous = sourceCommand
            sourceCommand = Task { await previous?.value; await operation() }
        }
    }

    func close() {
        queue.async { [self] in
            guard !closed else { return }
            closed = true
            startup?.resume(throwing: CancellationError())
            startup = nil
            listener.cancel()
            for id in Array(clients.keys) { finish(id) }
        }
    }
}
