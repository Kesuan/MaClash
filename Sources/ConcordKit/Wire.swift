import Foundation
import Darwin

public enum WireError: Error, LocalizedError, CustomStringConvertible {
    case posix(operation: String, code: Int32)
    case timeout(String)
    case connectionClosed
    case malformedFrame(String)
    case handshake(String)
    case protocolError(String)

    public var description: String {
        switch self {
        case .posix(let operation, let code):
            return "\(operation) failed: errno \(code) (\(String(cString: strerror(code))))"
        case .timeout(let message): return "timeout: \(message)"
        case .connectionClosed: return "connection closed"
        case .malformedFrame(let message): return "malformed frame: \(message)"
        case .handshake(let message): return "handshake: \(message)"
        case .protocolError(let message): return "protocol error: \(message)"
        }
    }

    public var errorDescription: String? { description }
}

public func waitReadable(_ fd: Int32, timeoutMs: Int) -> Bool {
    guard fd >= 0 else { return false }
    let clamped = max(0, min(timeoutMs, Int(Int32.max)))
    var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
    while true {
        let result = poll(&descriptor, 1, Int32(clamped))
        if result < 0 && errno == EINTR { continue }
        return result > 0 && (descriptor.revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0
    }
}

private func configureSocketFlags(_ fd: Int32) {
    var one: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    let flags = fcntl(fd, F_GETFD)
    if flags >= 0 {
        _ = fcntl(fd, F_SETFD, flags | FD_CLOEXEC)
    }
}

/// One length-prefixed connection to the Concord core: u32 little-endian length, then bytes.
public final class WireConnection: @unchecked Sendable {
    public static let defaultMaxFrameBytes = 64 * 1024 * 1024

    public let fileDescriptor: Int32
    private let writeLock = NSLock()
    private var closed = false

    public init(fileDescriptor: Int32) {
        self.fileDescriptor = fileDescriptor
        configureSocketFlags(fileDescriptor)
    }

    deinit { close() }

    public func readFrame(timeoutMs: Int? = nil, maxBytes: Int = WireConnection.defaultMaxFrameBytes) throws -> Data {
        let deadline: Date? = timeoutMs.map { Date().addingTimeInterval(Double($0) / 1000.0) }
        let header = try readExactly(4, deadline: deadline, timeoutLabel: timeoutMs)
        let length = header.withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
        guard length <= UInt32(maxBytes) else {
            throw WireError.malformedFrame("length \(length) exceeds \(maxBytes)")
        }
        if length == 0 { return Data() }
        return try readExactly(Int(length), deadline: deadline, timeoutLabel: timeoutMs)
    }

    public func writeFrame(_ body: Data, maxBytes: Int = WireConnection.defaultMaxFrameBytes) throws {
        guard body.count <= maxBytes else {
            throw WireError.malformedFrame("outgoing frame length \(body.count) exceeds \(maxBytes)")
        }
        writeLock.lock()
        defer { writeLock.unlock() }
        guard !closed else { throw WireError.connectionClosed }
        var length = UInt32(body.count).littleEndian
        let header = withUnsafeBytes(of: &length) { Data($0) }
        try writeAll(header)
        if !body.isEmpty {
            try writeAll(body)
        }
    }

    public func close() {
        writeLock.lock()
        defer { writeLock.unlock() }
        if !closed {
            closed = true
            // Shut down before close so any thread blocked in recv() wakes immediately.
            _ = Darwin.shutdown(fileDescriptor, SHUT_RDWR)
            Darwin.close(fileDescriptor)
        }
    }

    public var isClosed: Bool {
        writeLock.lock()
        defer { writeLock.unlock() }
        return closed
    }

    private func readExactly(_ count: Int, deadline: Date?, timeoutLabel: Int?) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: count)
        var received = 0
        while received < count {
            if let deadline {
                let remainingMs = Int(ceil(deadline.timeIntervalSinceNow * 1000.0))
                if remainingMs <= 0 || !waitReadable(fileDescriptor, timeoutMs: remainingMs) {
                    throw WireError.timeout("no frame within \(timeoutLabel ?? 0) ms")
                }
            }
            let n = buffer.withUnsafeMutableBytes { raw -> Int in
                recv(fileDescriptor, raw.baseAddress!.advanced(by: received), count - received, 0)
            }
            if n < 0 {
                if errno == EINTR { continue }
                if isClosed { throw WireError.connectionClosed }
                throw WireError.posix(operation: "recv", code: errno)
            }
            if n == 0 { throw WireError.connectionClosed }
            received += n
        }
        return Data(buffer)
    }

    private func writeAll(_ data: Data) throws {
        var sent = 0
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while sent < data.count {
                let n = send(fileDescriptor, base.advanced(by: sent), data.count - sent, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw WireError.posix(operation: "send", code: errno)
                }
                if n == 0 { throw WireError.connectionClosed }
                sent += n
            }
        }
    }
}

/// A minimally scoped Unix-domain-socket listener (0700 directory by the caller, 0600 socket).
public final class UnixSocketListener: @unchecked Sendable {
    public let path: String
    private let lock = NSLock()
    private var listenFD: Int32 = -1

    public init(path: String) { self.path = path }

    deinit { close() }

    public func start() throws {
        lock.lock()
        defer { lock.unlock() }
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw WireError.posix(operation: "socket", code: errno) }
        configureSocketFlags(fd)

        var address = sockaddr_un()
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        let pathSize = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8.count < pathSize else {
            Darwin.close(fd)
            throw WireError.malformedFrame("socket path is too long: \(path)")
        }
        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: pathSize) { destination in
                _ = strlcpy(destination, path, pathSize)
            }
        }
        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let code = errno
            Darwin.close(fd)
            throw WireError.posix(operation: "bind(\(path))", code: code)
        }
        guard chmod(path, 0o600) == 0 else {
            let code = errno
            Darwin.close(fd)
            unlink(path)
            throw WireError.posix(operation: "chmod(\(path))", code: code)
        }
        guard listen(fd, 8) == 0 else {
            let code = errno
            Darwin.close(fd)
            unlink(path)
            throw WireError.posix(operation: "listen", code: code)
        }
        listenFD = fd
    }

    public func accept(timeoutMs: Int = 10_000) throws -> WireConnection {
        lock.lock()
        let fd = listenFD
        lock.unlock()
        guard fd >= 0 else { throw WireError.protocolError("listener not started") }
        guard waitReadable(fd, timeoutMs: timeoutMs) else {
            throw WireError.timeout("core did not connect within \(timeoutMs) ms")
        }
        let clientFD = Darwin.accept(fd, nil, nil)
        guard clientFD >= 0 else { throw WireError.posix(operation: "accept", code: errno) }
        return WireConnection(fileDescriptor: clientFD)
    }

    public func close() {
        lock.lock()
        let fd = listenFD
        listenFD = -1
        lock.unlock()
        if fd >= 0 {
            Darwin.close(fd)
            unlink(path)
        }
    }
}

public enum PrivateDirectory {
    public static func create(_ path: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(atPath: path, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
    }
}
