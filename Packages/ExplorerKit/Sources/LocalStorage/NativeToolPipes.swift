import Darwin
import Foundation

/// Cancellation owns one exact read-only child until that process is reaped.
/// This control is never attached to a submitted storage mutation.
package final class ReadOnlyToolChildControl: @unchecked Sendable {
    private let lock = NSLock()
    private var child: Process?
    private var requested = false
    private var termTime: TimeInterval?
    private var escalated = false

    package init() {}

    package var stopRequested: Bool { lock.withLock { requested } }

    package func attach(_ process: Process) {
        lock.withLock {
            precondition(child == nil)
            child = process
            if requested { signalLocked() }
        }
    }

    package func requestStop() {
        lock.withLock {
            requested = true
            signalLocked()
        }
    }

    private func signalLocked() {
        guard termTime == nil, let child, child.isRunning else { return }
        if Darwin.kill(child.processIdentifier, SIGTERM) == 0 {
            termTime = ProcessInfo.processInfo.systemUptime
        }
    }

    package func escalateIfNeeded() {
        lock.withLock {
            guard let child, child.isRunning, let termTime, !escalated,
                  ProcessInfo.processInfo.systemUptime - termTime >= 2 else { return }
            escalated = true
            _ = Darwin.kill(child.processIdentifier, SIGKILL)
        }
    }

    package func detachAfterReap() {
        lock.withLock {
            precondition(child?.isRunning == false)
            child = nil
        }
    }
}

/// Drains a fixed Apple tool or an admitted health worker. Read-only deadlines
/// and cancellation stay active after EOF. A submitted mutation instead keeps
/// draining bounded prefixes and waits for its actual exit without signals.
package enum NativeToolPipes {
    package struct Query {
        package let control: ReadOnlyToolChildControl
        package let timeout: TimeInterval?
        package let shouldStop: () -> Bool

        package init(control: ReadOnlyToolChildControl, timeout: TimeInterval?, shouldStop: @escaping () -> Bool = { false }) {
            self.control = control
            self.timeout = timeout
            self.shouldStop = shouldStop
        }
    }

    package struct Output {
        package let stdout, stderr: Data
        package let stdoutTruncated, stderrTruncated: Bool
        package let complete, stopped: Bool
        package let status: Int32
    }

    package struct Input {
        package let pipe: Pipe
        package let bytes: Data

        package init(pipe: Pipe, bytes: Data) {
            self.pipe = pipe
            self.bytes = bytes
        }
    }

    private struct Stream {
        let reader: FileHandle
        let limit: Int?
        var bytes = Data()
        var truncated = false

        mutating func append(_ buffer: [UInt8], count: Int) {
            guard let limit else { return }
            let available = limit - bytes.count
            bytes.append(contentsOf: buffer.prefix(min(count, available)))
            truncated = truncated || count > available
        }
    }

    package static func collect(_ child: Process, output: Pipe?, outputLimit: Int,
                        errors: Pipe? = nil, errorLimit: Int? = nil, query: Query? = nil,
                        input: Input? = nil) -> Output {
        var streams = output.map { [Stream(reader: $0.fileHandleForReading, limit: outputLimit)] } ?? []
        if let errors { streams.append(Stream(reader: errors.fileHandleForReading, limit: errorLimit)) }
        var descriptors = streams.map { pollfd(fd: $0.reader.fileDescriptor, events: Int16(POLLIN), revents: 0) }
        let activity = Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL)
        let began = ProcessInfo.processInfo.systemUptime
        var buffer = [UInt8](repeating: 0, count: 16_384)
        var readFailed = false
        var reapWait: Int32 = 1
        var offered = 0
        let writer = input?.pipe.fileHandleForWriting
        let writerIndex = descriptors.count
        if let writer, let input, !input.bytes.isEmpty {
            precondition(query != nil)
            let fd = writer.fileDescriptor
            let flags = fcntl(fd, F_GETFL)
            if flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0, fcntl(fd, F_SETNOSIGPIPE, 1) == 0 {
                descriptors.append(pollfd(fd: fd, events: Int16(POLLOUT), revents: 0))
            } else {
                try? writer.close()
                readFailed = true
            }
        } else { try? writer?.close() }

        while true {
            let allClosed = descriptors.allSatisfy { $0.fd < 0 }
            if let query {
                let timedOut = query.timeout.map { ProcessInfo.processInfo.systemUptime - began >= $0 } ?? false
                if timedOut || query.shouldStop() || streams.contains(where: \.truncated) || readFailed { query.control.requestStop() }
                query.control.escalateIfNeeded()
                if query.control.stopRequested, descriptors.indices.contains(writerIndex), descriptors[writerIndex].fd >= 0 {
                    try? writer?.close()
                    descriptors[writerIndex].fd = -1
                }
                if !child.isRunning && (allClosed || query.control.stopRequested) { break }
            } else if allClosed { break }

            // EOF can arrive just before Foundation observes the exit. Check
            // that common gap promptly, then back off for a child that closed
            // its streams early. Deadlines still apply while it is running.
            let wait = allClosed ? reapWait : 100
            if allClosed { reapWait = min(100, reapWait * 2) }
            let ready = Darwin.poll(&descriptors, nfds_t(descriptors.count), wait)
            if ready < 0 {
                if errno == EINTR { continue }
                readFailed = true
                query?.control.requestStop()
                break
            }
            if ready == 0 { continue }
            for index in streams.indices where descriptors[index].revents & activity != 0 {
                let count = Darwin.read(descriptors[index].fd, &buffer, buffer.count)
                if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                if count > 0 { streams[index].append(buffer, count: count) }
                else {
                    readFailed = readFailed || count < 0
                    try? streams[index].reader.close()
                    descriptors[index].fd = -1
                }
            }
            if let input, let writer, descriptors.indices.contains(writerIndex), descriptors[writerIndex].fd >= 0,
               query?.control.stopRequested != true,
               descriptors[writerIndex].revents & Int16(POLLOUT | POLLHUP | POLLERR | POLLNVAL) != 0 {
                let remaining = input.bytes.count - offered
                let count = input.bytes.withUnsafeBytes { bytes in
                    guard let base = bytes.baseAddress else { return 0 }
                    return Darwin.write(descriptors[writerIndex].fd, base.advanced(by: offered), min(remaining, 16_384))
                }
                if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                if count > 0 { offered += count }
                if count <= 0 || offered == input.bytes.count {
                    readFailed = readFailed || count <= 0
                    try? writer.close()
                    descriptors[writerIndex].fd = -1
                }
            }
        }
        let complete = !readFailed && descriptors.allSatisfy { $0.fd < 0 }
        for index in streams.indices where descriptors[index].fd >= 0 { try? streams[index].reader.close() }
        if descriptors.indices.contains(writerIndex), descriptors[writerIndex].fd >= 0 { try? writer?.close() }
        if let query, query.control.stopRequested {
            // A poll failure can retire the readers before the child exits.
            while child.isRunning {
                query.control.escalateIfNeeded()
                usleep(10_000)
            }
        }
        child.waitUntilExit()
        let outputStream = output == nil ? nil : streams.first
        let errorStream = errors == nil ? nil : streams.last
        return .init(stdout: outputStream?.bytes ?? Data(), stderr: errorStream?.bytes ?? Data(),
            stdoutTruncated: outputStream?.truncated ?? false, stderrTruncated: errorStream?.truncated ?? false,
            complete: complete, stopped: query?.control.stopRequested == true,
            status: child.terminationReason == .exit ? child.terminationStatus : -1)
    }
}
