import Darwin
import Foundation
import FoundryServices

final class AgentEventSocketServer: Sendable {
    typealias Handler = @Sendable (AgentEventEnvelope) async -> AgentEventAck

    static var socketURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Foundry/agents.sock")
    }

    private static let maxConcurrentClients = 32
    private static let maxPayloadBytes = 1_048_576
    private static let clientTimeoutSeconds: TimeInterval = 2

    private let core: Core
    private let endpoint: URL

    init(socketURL: URL = AgentEventSocketServer.socketURL) {
        endpoint = socketURL
        core = Core()
    }

    deinit {
        if core.stop() {
            Self.removeSocket(at: endpoint.path)
        }
    }

    @discardableResult
    func start(handler: @escaping Handler) -> Bool {
        stop()
        let socketURL = endpoint
        let directory = socketURL.deletingLastPathComponent()

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        } catch {
            return false
        }

        Self.removeSocket(at: socketURL.path)
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        guard Self.configureNonBlocking(descriptor) else {
            close(descriptor)
            return false
        }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketURL.path.utf8) + [0]
        guard pathBytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            close(descriptor)
            return false
        }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: pathBytes)
        }

        let addressLength = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                Darwin.bind(descriptor, sockaddrPointer, addressLength)
            }
        }
        guard bound == 0, listen(descriptor, 64) == 0 else {
            close(descriptor)
            Self.removeSocket(at: socketURL.path)
            return false
        }
        chmod(socketURL.path, 0o600)

        core.startListening(descriptor: descriptor, handler: handler)
        return true
    }

    func stop() {
        _ = core.stop()
        Self.removeSocket(at: endpoint.path)
    }

    private static func configureNonBlocking(_ descriptor: Int32) -> Bool {
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else { return false }
        var noSigPipe: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        return true
    }

    private static func removeSocket(at path: String) {
        _ = path.withCString { pointer in
            Darwin.unlink(pointer)
        }
    }

    private final class ClientConnection {
        enum Phase {
            case reading
            case handling
            case writing
            case closed
        }

        let id: UInt64
        let generation: Int
        var fd: Int32
        var phase: Phase = .reading
        var buffer = Data()
        var exceededLimit = false
        var readSource: DispatchSourceRead?
        var readSourceActive = false
        var timeoutItem: DispatchWorkItem?
        var writeSource: DispatchSourceWrite?
        var writeSourceActive = false
        var writeTimeoutItem: DispatchWorkItem?
        var pendingWrite = Data()
        var writeOffset = 0
        var handlerTask: Task<Void, Never>?

        init(id: UInt64, fd: Int32, generation: Int) {
            self.id = id
            self.fd = fd
            self.generation = generation
        }

        func cancelReadAndTimeout() {
            timeoutItem?.cancel()
            timeoutItem = nil
            if let readSource {
                self.readSource = nil
                readSource.cancel()
            }
        }

        func cancelWriteAndTimeout() {
            writeTimeoutItem?.cancel()
            writeTimeoutItem = nil
            if let writeSource {
                self.writeSource = nil
                writeSource.cancel()
            }
        }

        func markClosedAndCancelAll() {
            phase = .closed
            handlerTask?.cancel()
            handlerTask = nil
            cancelReadAndTimeout()
            cancelWriteAndTimeout()
            closeFDIfReady()
        }

        func onReadSourceCancelled() {
            readSourceActive = false
            closeFDIfReady()
        }

        func onWriteSourceCancelled() {
            writeSourceActive = false
            closeFDIfReady()
        }

        func closeFDIfReady() {
            guard phase == .closed, !readSourceActive, !writeSourceActive, fd >= 0 else { return }
            close(fd)
            fd = -1
        }
    }

    private final class Core: @unchecked Sendable {
        private let queue = DispatchQueue(label: "com.foundry.agent-socket", qos: .utility)
        private var socketDescriptor: Int32 = -1
        private var acceptSource: DispatchSourceRead?
        private var clients: [UInt64: ClientConnection] = [:]
        private var generation = 0
        private var nextClientID: UInt64 = 1
        private var scratch = [UInt8](repeating: 0, count: 16_384)
        private let decoder = JSONDecoder()
        private let encoder = JSONEncoder()

        func startListening(descriptor: Int32, handler: @escaping Handler) {
            queue.sync {
                generation += 1
                let currentGeneration = generation
                socketDescriptor = descriptor

                let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
                source.setEventHandler { [weak self] in
                    self?.acceptPending(descriptor: descriptor, generation: currentGeneration, handler: handler)
                }
                source.setCancelHandler {
                    close(descriptor)
                }
                acceptSource = source
                source.resume()
            }
        }

        @discardableResult
        func stop() -> Bool {
            queue.sync {
                let wasActive = socketDescriptor >= 0 || acceptSource != nil || clients.isEmpty == false
                generation += 1
                socketDescriptor = -1
                if let acceptSource {
                    self.acceptSource = nil
                    acceptSource.cancel()
                }
                for connection in clients.values {
                    connection.markClosedAndCancelAll()
                }
                clients.removeAll()
                return wasActive
            }
        }

        private func acceptPending(descriptor: Int32, generation expectedGeneration: Int, handler: @escaping Handler) {
            guard generation == expectedGeneration, socketDescriptor == descriptor else { return }
            while true {
                let client = accept(descriptor, nil, nil)
                if client < 0 {
                    if errno == EINTR { continue }
                    break
                }
                guard clients.count < AgentEventSocketServer.maxConcurrentClients,
                      AgentEventSocketServer.configureNonBlocking(client) else {
                    close(client)
                    continue
                }
                registerClient(client, generation: expectedGeneration, handler: handler)
            }
        }

        private func registerClient(_ client: Int32, generation expectedGeneration: Int, handler: @escaping Handler) {
            let clientID = nextClientID
            nextClientID += 1
            let connection = ClientConnection(id: clientID, fd: client, generation: expectedGeneration)
            clients[clientID] = connection

            let readSource = DispatchSource.makeReadSource(fileDescriptor: client, queue: queue)
            connection.readSource = readSource
            connection.readSourceActive = true
            readSource.setEventHandler { [weak self] in
                self?.readAvailable(clientID: clientID, handler: handler)
            }
            readSource.setCancelHandler {
                connection.onReadSourceCancelled()
            }

            let timeoutItem = DispatchWorkItem { [weak self] in
                self?.handleReadTimeout(clientID: clientID, handler: handler)
            }
            connection.timeoutItem = timeoutItem
            queue.asyncAfter(deadline: .now() + AgentEventSocketServer.clientTimeoutSeconds, execute: timeoutItem)
            readSource.resume()
        }

        private func readAvailable(clientID: UInt64, handler: @escaping Handler) {
            guard let connection = clients[clientID], connection.phase == .reading else { return }
            while true {
                let count = scratch.withUnsafeMutableBytes { bytes in
                    Darwin.read(connection.fd, bytes.baseAddress, bytes.count)
                }
                if count > 0 {
                    if connection.buffer.count + count > AgentEventSocketServer.maxPayloadBytes {
                        connection.exceededLimit = true
                        finishReading(connection, predecoded: nil, handler: handler)
                        return
                    }
                    let sawNewline = scratch.prefix(count).contains(0x0A)
                    connection.buffer.append(scratch, count: count)
                    if sawNewline, let envelope = try? decoder.decode(AgentEventEnvelope.self, from: connection.buffer) {
                        finishReading(connection, predecoded: envelope, handler: handler)
                        return
                    }
                } else if count == 0 {
                    finishReading(connection, predecoded: nil, handler: handler)
                    return
                } else {
                    if errno == EINTR { continue }
                    if errno == EAGAIN || errno == EWOULDBLOCK { return }
                    abortClient(connection)
                    return
                }
            }
        }

        private func handleReadTimeout(clientID: UInt64, handler: @escaping Handler) {
            guard let connection = clients[clientID], connection.phase == .reading else { return }
            finishReading(connection, predecoded: nil, handler: handler)
        }

        private func finishReading(_ connection: ClientConnection, predecoded: AgentEventEnvelope?, handler: @escaping Handler) {
            guard connection.phase == .reading else { return }
            connection.phase = .handling
            connection.cancelReadAndTimeout()

            guard generation == connection.generation, socketDescriptor >= 0 else {
                abortClient(connection)
                return
            }

            if connection.exceededLimit {
                sendAck(.rejected(error: "Agent event exceeds payload limit"), to: connection)
                return
            }
            if connection.buffer.isEmpty {
                sendAck(.rejected(error: "Empty agent event"), to: connection)
                return
            }

            let envelope: AgentEventEnvelope
            do {
                envelope = try predecoded ?? decoder.decode(AgentEventEnvelope.self, from: connection.buffer)
                _ = try envelope.validated()
            } catch {
                sendAck(.rejected(error: "Invalid agent event: \(error.localizedDescription)"), to: connection)
                return
            }
            connection.buffer.removeAll(keepingCapacity: false)

            let clientID = connection.id
            let expectedGeneration = connection.generation
            connection.handlerTask = Task(priority: .utility) { [weak self] in
                let ack = await handler(envelope)
                guard let self else { return }
                self.queue.async {
                    self.completeHandling(clientID: clientID, generation: expectedGeneration, ack: ack)
                }
            }
        }

        private func completeHandling(clientID: UInt64, generation expectedGeneration: Int, ack: AgentEventAck) {
            guard let connection = clients[clientID], connection.phase == .handling else { return }
            connection.handlerTask = nil
            guard generation == expectedGeneration, socketDescriptor >= 0 else {
                abortClient(connection)
                return
            }
            sendAck(ack, to: connection)
        }

        private func sendAck(_ ack: AgentEventAck, to connection: ClientConnection) {
            let encoded = BestEffort.attempt("encode agent ack") {
                try encoder.encode(ack)
            }
            guard let encoded, encoded.isEmpty == false else {
                abortClient(connection)
                return
            }
            connection.phase = .writing
            connection.pendingWrite = encoded
            connection.writeOffset = 0
            flushWrite(for: connection)
        }

        private func flushWrite(for connection: ClientConnection) {
            guard connection.phase == .writing else { return }
            while connection.writeOffset < connection.pendingWrite.count {
                let sent = connection.pendingWrite.withUnsafeBytes { bytes -> Int in
                    guard let baseAddress = bytes.baseAddress else { return -1 }
                    return Darwin.send(
                        connection.fd,
                        baseAddress.advanced(by: connection.writeOffset),
                        connection.pendingWrite.count - connection.writeOffset,
                        MSG_NOSIGNAL
                    )
                }
                if sent > 0 {
                    connection.writeOffset += sent
                } else if sent < 0 && errno == EINTR {
                    continue
                } else if sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    scheduleWriteSource(for: connection)
                    return
                } else {
                    abortClient(connection)
                    return
                }
            }
            abortClient(connection)
        }

        private func scheduleWriteSource(for connection: ClientConnection) {
            guard connection.writeSource == nil else { return }
            let clientID = connection.id
            let writeSource = DispatchSource.makeWriteSource(fileDescriptor: connection.fd, queue: queue)
            connection.writeSource = writeSource
            connection.writeSourceActive = true
            writeSource.setEventHandler { [weak self] in
                guard let self, let current = self.clients[clientID] else { return }
                self.flushWrite(for: current)
            }
            writeSource.setCancelHandler {
                connection.onWriteSourceCancelled()
            }
            let timeoutItem = DispatchWorkItem { [weak self] in
                guard let self, let current = self.clients[clientID] else { return }
                self.abortClient(current)
            }
            connection.writeTimeoutItem = timeoutItem
            queue.asyncAfter(deadline: .now() + AgentEventSocketServer.clientTimeoutSeconds, execute: timeoutItem)
            writeSource.resume()
        }

        private func abortClient(_ connection: ClientConnection) {
            clients.removeValue(forKey: connection.id)
            connection.markClosedAndCancelAll()
        }
    }
}
