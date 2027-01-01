import Darwin
import Dispatch
import Foundation

/// One accepted (or, for `SocketClient`, dialled) stream socket. All socket I/O and all changes to the outbox head,
/// write offset and source state happen on the owner's serial queue. `send` (any thread) only appends to the bounded
/// outbox under a lock and returns.
public final class Connection: @unchecked Sendable {
    /// How long `sendFinal` / `overflowLine` waits for a client that is not reading before closing anyway.
    static let finalDeadline: DispatchTimeInterval = .seconds(5)

    public let id: Int

    private let queue: DispatchQueue
    private let group: DispatchGroup?
    private let maxBuffered: Int
    let fd: Int32

    private let lock = NSLock()
    // Guarded by `lock`. The queue is the only writer of `headOffset`, and it removes `outbox.first` only itself.
    private var lineHandler: (@Sendable (Data) -> Void)?
    private var closeHandler: (@Sendable () -> Void)?
    private var overflow: Data?
    private var outbox: [Data] = []
    private var headOffset = 0
    private var buffered = 0
    /// No further `send` is accepted (overflow, final line queued, or closing).
    private var refusing = false
    private var failure: Error?
    /// Bytes still taken in before the peer has greeted; nil once it has, or when nothing limits it.
    private var allowance: Int?
    private var ended = false

    // Touched on `queue` only.
    private var greetingTimeout: TimeInterval?
    private var framer = LineFramer()
    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var finished = false
    /// A final line is in the outbox: close as soon as the outbox drains.
    private var closeWhenDrained = false
    private var heldLines: [Data] = []
    private var heldBytes = 0
    var onFinish: (@Sendable () -> Void)?

    init(fd: Int32, id: Int, queue: DispatchQueue, maxBuffered: Int, group: DispatchGroup? = nil,
         maxLine: Int = 32 * 1024 * 1024) {
        self.fd = fd
        self.framer = LineFramer(maxLine: maxLine)
        self.id = id
        self.queue = queue
        self.maxBuffered = maxBuffered
        self.group = group
    }

    /// Until `greeted()` at most `bytes` are taken in, and the connection closes after `timeout` seconds. Set before
    /// `start`, on the queue.
    func awaitGreeting(bytes: Int, timeout: TimeInterval) {
        lock.withLock { allowance = bytes }
        greetingTimeout = timeout
    }

    /// The peer said who it is: the limits of `awaitGreeting` end.
    public func greeted() { lock.withLock { allowance = nil } }

    var awaitsGreeting: Bool { lock.withLock { allowance != nil } }

    public var isClosed: Bool { lock.withLock { ended } }

    private func admit(_ count: Int) -> Bool {
        lock.withLock {
            guard let left = allowance else { return true }
            allowance = left - count
            return left >= count
        }
    }

    /// Closes at once, on the queue.
    func drop() { finish() }

    /// Bytes accepted and not yet written, for tests.
    var queuedBytes: Int { lock.withLock { buffered } }

    /// Lines that arrive before a handler is set are held and delivered, in order, once it is.
    public var onLine: (@Sendable (Data) -> Void)? {
        get { lock.withLock { lineHandler } }
        set {
            lock.withLock { lineHandler = newValue }
            if newValue != nil { queue.async { self.deliverHeld() } }
        }
    }

    public var onClose: (@Sendable () -> Void)? {
        get { lock.withLock { closeHandler } }
        set { lock.withLock { closeHandler = newValue } }
    }

    /// Written (when set) instead of a plain close when a `send` exceeds the bound: the backlog is dropped, this line
    /// is written, then the connection closes.
    public var overflowLine: Data? {
        get { lock.withLock { overflow } }
        set { lock.withLock { overflow = newValue } }
    }

    /// Why the connection closed, if not a clean end of stream. Valid inside `onClose`.
    var closeError: Error? { lock.withLock { failure } }

    /// Queues one line (a newline is appended). Returns false when the unsent backlog would exceed the bound; the
    /// connection then drops its backlog, writes `overflowLine` if set, and closes. Also false once refusing.
    public func send(_ line: Data) -> Bool {
        enum Outcome { case queued, overflowed, refused }
        let outcome: Outcome = lock.withLock {
            if refusing { return .refused }
            if buffered + line.count + 1 > maxBuffered {
                refusing = true
                return .overflowed
            }
            outbox.append(line + Data([0x0A]))
            buffered += line.count + 1
            return .queued
        }
        switch outcome {
        case .queued: queue.async { self.flush() }
        case .overflowed: queue.async { self.replaceBacklog(with: self.overflowLine) }
        case .refused: break
        }
        return outcome == .queued
    }

    /// Drops the queued backlog, writes this one line (ignoring the bound), then closes (after at most 5 s if the
    /// peer is not reading). A line already partly on the wire is completed first so the stream stays framed.
    public func sendFinal(_ line: Data) {
        let accepted = lock.withLock { () -> Bool in
            if refusing { return false }
            refusing = true
            return true
        }
        if accepted { queue.async { self.replaceBacklog(with: line) } }
    }

    public func close() {
        lock.withLock { refusing = true }
        queue.async { self.finish() }
    }

    // MARK: Queue-side

    func start() {
        guard !finished else { return }
        group?.enter()
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.readAvailable() }
        source.setCancelHandler { [fd, group] in
            Darwin.close(fd)
            group?.leave()
        }
        readSource = source
        source.resume()
        if let greetingTimeout {
            queue.asyncAfter(deadline: .now() + greetingTimeout) { [weak self] in
                guard let self, self.awaitsGreeting else { return }
                self.finish()
            }
        }
    }

    private func replaceBacklog(with line: Data?) {
        guard !finished else { return }
        lock.withLock {
            // The queue is serial and the only place a write is in flight, so head/offset are stable here.
            let head = headOffset > 0 ? outbox.first : nil
            outbox.removeAll()
            if let head { outbox.append(head) } else { headOffset = 0 }
            if let line { outbox.append(line + Data([0x0A])) }
            buffered = outbox.reduce(0) { $0 + $1.count } - headOffset
        }
        closeWhenDrained = true
        queue.asyncAfter(deadline: .now() + Connection.finalDeadline) { [weak self] in self?.finish() }
        flush()
    }

    private func deliverHeld() {
        guard !finished, !heldLines.isEmpty, let handler = onLine else { return }
        let held = heldLines
        heldLines = []
        heldBytes = 0
        for line in held { handler(line) }
    }

    private func deliver(_ lines: [Data]) {
        guard let handler = onLine else {
            heldLines += lines
            heldBytes += lines.reduce(0) { $0 + $1.count + 1 }
            if heldBytes > maxBuffered { finish(error: LineFramer.Overflow()) }
            return
        }
        deliverHeld()
        for line in lines { handler(line) }
    }

    private func readAvailable() {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while !finished {
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                guard admit(count) else { finish(error: LineFramer.Overflow()); return }
                let lines: [Data]
                do { lines = try framer.append(Data(buffer[0..<count])) } catch { finish(error: error); return }
                if !lines.isEmpty { deliver(lines) }
                if count < buffer.count { return }
            } else if count == 0 {
                finish()
                return
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                return
            } else if errno != EINTR {
                finish(error: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
                return
            }
        }
    }

    private func flush() {
        while !finished {
            guard let (chunk, offset) = lock.withLock({ outbox.first.map { ($0, headOffset) } }) else {
                if closeWhenDrained { finish() }
                return
            }
            let written = chunk.withUnsafeBytes { raw in
                raw.baseAddress.map { write(fd, $0 + offset, raw.count - offset) } ?? -1
            }
            if written > 0 {
                lock.withLock {
                    buffered -= written
                    headOffset += written
                    if headOffset >= chunk.count {
                        outbox.removeFirst()
                        headOffset = 0
                    }
                }
            } else if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                armWriteSource()
                return
            } else if written < 0 && errno == EINTR {
                continue
            } else {
                finish(error: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
                return
            }
        }
    }

    private func armWriteSource() {
        guard writeSource == nil else { return }
        let source = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.writeSource?.cancel()
            self.writeSource = nil
            self.flush()
        }
        writeSource = source
        source.resume()
    }

    private func finish(error: Error? = nil) {
        guard !finished else { return }
        finished = true
        lock.withLock { refusing = true; ended = true; failure = error; outbox.removeAll(); buffered = 0 }
        writeSource?.cancel()
        writeSource = nil
        if let readSource {
            readSource.cancel() // its cancel handler closes the fd
            self.readSource = nil
        } else {
            Darwin.close(fd)
        }
        let handler = onClose
        lock.withLock { closeHandler = nil; lineHandler = nil }
        heldLines = []
        onFinish?()
        onFinish = nil
        handler?()
    }
}

public final class SocketServer: @unchecked Sendable {
    public enum StartError: Error, Equatable {
        case alreadyServed
        case pathTooLong
        case system(String, Int32)
    }

    /// True when a server holds the liveness lock for `path` (a full accept backlog looks like a refusal, so a
    /// connect probe cannot tell a live server from a stale file).
    public static func isServed(path: URL) -> Bool {
        let fd = open(lockPath(path), O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            flock(fd, LOCK_UN)
            return false
        }
        return errno == EWOULDBLOCK
    }

    static func lockPath(_ path: URL) -> String { path.path + ".lock" }

    public static func sameUser(_ fd: Int32) -> Bool {
        var uid: uid_t = 0
        var gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 && uid == getuid()
    }

    private let path: URL
    private let peerCheck: @Sendable (Int32) -> Bool
    private let maxBuffered: Int
    private let queue = DispatchQueue(label: "bismuth.socket-server")
    private let group = DispatchGroup()

    // Touched on `queue` only (and in start/stop through queue.sync).
    private var acceptSource: DispatchSourceRead?
    private var connections: [Int: Connection] = [:]
    private var nextID = 1
    private var onConnect: (@Sendable (Connection) -> Void)?
    private var lockFD: Int32 = -1
    private var acceptPaused = false

    public init(path: URL,
                peerCheck: @escaping @Sendable (Int32) -> Bool = SocketServer.sameUser,
                maxBuffered: Int = 8 << 20) {
        self.path = path
        self.peerCheck = peerCheck
        self.maxBuffered = maxBuffered
    }

    /// Must not be called on the server's own queue (from `onLine`, `onClose` or `onConnect`).
    public func start(onConnect: @escaping @Sendable (Connection) -> Void) throws {
        dispatchPrecondition(condition: .notOnQueue(queue))
        try queue.sync {
            defer { if acceptSource == nil { releaseLock() } }
            guard acceptSource == nil else { return }
            let socketPath = path.path
            var address = try SocketAddress.make(socketPath)

            // The lock, not a connect probe, decides liveness: if we hold it, any file at the path is stale.
            let lock = open(Self.lockPath(path), O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            guard lock >= 0 else { throw StartError.system("lock", errno) }
            // `isServed` probes by taking this lock briefly, so retry for ~200 ms before concluding another server has it.
            var locked = flock(lock, LOCK_EX | LOCK_NB) == 0
            var attempts = 0
            while !locked && attempts < 20 {
                usleep(10_000)
                attempts += 1
                locked = flock(lock, LOCK_EX | LOCK_NB) == 0
            }
            guard locked else {
                Darwin.close(lock)
                throw StartError.alreadyServed
            }
            lockFD = lock
            unlink(socketPath)

            let listener = try SocketAddress.newSocket()
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            let bindError = errno
            guard bound == 0 else {
                Darwin.close(listener)
                throw StartError.system("bind", bindError)
            }
            // Owner-only before `listen`, so nothing can connect earlier. Not `umask`: it applies to the whole process, and a
            // folder another thread makes at that moment would come out without permission to open it.
            guard chmod(socketPath, 0o600) == 0 else {
                let error = errno
                Darwin.close(listener)
                unlink(socketPath)
                throw StartError.system("chmod", error)
            }
            guard listen(listener, 16) == 0 else {
                let error = errno
                Darwin.close(listener)
                unlink(socketPath)
                throw StartError.system("listen", error)
            }

            self.onConnect = onConnect
            group.enter()
            let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: queue)
            source.setEventHandler { [weak self] in self?.acceptPending(listener) }
            source.setCancelHandler { [group] in
                Darwin.close(listener)
                group.leave()
            }
            acceptSource = source
            source.resume()
        }
    }

    private func releaseLock() {
        if lockFD >= 0 {
            flock(lockFD, LOCK_UN)
            Darwin.close(lockFD)
            lockFD = -1
        }
    }

    /// Closes every connection and waits until their descriptors are closed. Must not be called on the server's own
    /// queue, nor from a handler that blocks on the thread calling `stop()`.
    public func stop() {
        dispatchPrecondition(condition: .notOnQueue(queue))
        let doomed: [Connection] = queue.sync {
            guard let source = acceptSource else { return [] }
            if acceptPaused { acceptPaused = false; source.resume() }
            source.cancel()
            acceptSource = nil
            onConnect = nil
            unlink(path.path)
            return Array(connections.values)
        }
        for connection in doomed { connection.close() }
        group.wait()
        queue.sync { releaseLock() }
    }

    /// Out of descriptors: the pending connection stays queued and the source would spin, so back off briefly.
    private func pauseAccepting() {
        guard let source = acceptSource, !acceptPaused else { return }
        acceptPaused = true
        source.suspend()
        queue.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
            guard let self, self.acceptPaused, let source = self.acceptSource else { return }
            self.acceptPaused = false
            source.resume()
        }
    }

    private func acceptPending(_ listener: Int32) {
        while true {
            let fd = accept(listener, nil, nil)
            if fd < 0 {
                if errno == EMFILE || errno == ENFILE { pauseAccepting() }
                return // EAGAIN, or the listener went away
            }
            guard SocketAddress.configure(fd), peerCheck(fd) else {
                Darwin.close(fd)
                continue
            }
            let id = nextID
            nextID += 1
            let connection = Connection(fd: fd, id: id, queue: queue, maxBuffered: maxBuffered, group: group)
            connection.onFinish = { [weak self] in self?.connections[id] = nil }
            connections[id] = connection
            onConnect?(connection)
            connection.start()
        }
    }
}

/// Shared POSIX plumbing for the server and the client.
enum SocketAddress {
    static func make(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < capacity else { throw SocketServer.StartError.pathTooLong }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            for (index, byte) in bytes.enumerated() { raw[index] = byte }
            raw[bytes.count] = 0
        }
        return address
    }

    /// Non-blocking, close-on-exec, no SIGPIPE.
    static func configure(_ fd: Int32) -> Bool {
        var on: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0,
              fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { return false }
        let flags = fcntl(fd, F_GETFL)
        return flags >= 0 && fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0
    }

    static func newSocket() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketServer.StartError.system("socket", errno) }
        guard configure(fd) else {
            let error = errno
            Darwin.close(fd)
            throw SocketServer.StartError.system("configure", error)
        }
        return fd
    }
}
