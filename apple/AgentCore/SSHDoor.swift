import Foundation
import GluonCore
import Synchronization

/// The socket where git finds its SSH agent. It only carries messages: Rust reads them, and the vault's
/// rules decide. Any program of this user can connect, so nothing here counts as proof.
package final class SSHDoor: Sendable {
    /// More than git ever needs at once. The one that came first has to go when another comes.
    static let guestsMax = 32
    static let messageMax = 16 * 1024

    struct Guest: Equatable {
        let socket: Int32
        /// Told to go, but its thread has not ended yet.
        var leaving = false
    }
    private struct Place: Equatable {
        let device: dev_t
        let number: ino_t
        /// Of a socket that is ours alone. A link is not followed.
        init?(socket path: String) {
            var s = stat()
            guard lstat(path, &s) == 0, s.st_mode & S_IFMT == S_IFSOCK, s.st_uid == geteuid() else { return nil }
            (device, number) = (s.st_dev, s.st_ino)
        }
    }
    private struct State {
        /// Held for as long as we serve, so that a second agent leaves the first one's socket alone.
        var lock: Int32?
        var place: Place?
        var source: (any DispatchSourceRead)?
        /// In the order they came. A socket is closed only after it has left this list.
        var guests: [Guest] = []
    }

    private let agent: Agent
    private let folder: String
    private let path: String
    private let life: Double
    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "ssh")

    /// `life` is how long one connection may last, however it is used.
    package init(_ agent: Agent, in folder: URL, life: Double = 10) {
        (self.agent, self.life) = (agent, life)
        // Without a slash at the end, which would follow a link.
        self.folder = folder.path
        path = folder.path + "/agent.sock"
    }

    /// Starts serving, or starts again if the socket was taken away. Returns whether we serve now. To be
    /// called again and again: another agent may still be on its way out.
    @discardableResult package func tend() -> Bool {
        state.withLock { s in
            if let place = s.place, place == Place(socket: path) { return true }
            Self.stop(&s)
            do { try start(&s) } catch { Self.stop(&s) }
            return s.source != nil
        }
    }

    package func close() {
        state.withLock { s in
            if let place = s.place, place == Place(socket: path) { unlink(path) }
            Self.stop(&s)
            for g in s.guests { shutdown(g.socket, SHUT_RDWR) }
        }
    }

    private static func stop(_ s: inout State) {
        s.source?.cancel() // which closes the socket
        if let lock = s.lock { Darwin.close(lock) }
        (s.lock, s.place, s.source) = (nil, nil, nil)
    }

    private struct NotOurs: Error {}

    private func start(_ s: inout State) throws {
        func must(_ result: Int32) throws { if result < 0 { throw NotOurs() } }
        if mkdir(folder, 0o700) != 0, errno != EEXIST { throw NotOurs() }
        let here = open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        try must(here)
        defer { Darwin.close(here) }
        var info = stat()
        guard fstat(here, &info) == 0, info.st_uid == geteuid() else { throw NotOurs() }
        try must(fchmod(here, 0o700))

        let lock = openat(here, "lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK, 0o600)
        try must(lock)
        s.lock = lock

        // What a crash left is a socket. Anything else, also a link, was put there by somebody else.
        // Binding would follow a link that leads nowhere, so the path has to be free.
        if Place(socket: path) != nil { unlink(path) }
        var found = stat()
        guard lstat(path, &found) != 0, errno == ENOENT else { throw NotOurs() }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let name = Array(path.utf8)
        guard name.count < MemoryLayout.size(ofValue: address.sun_path) else { throw NotOurs() }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: name) }
        let door = socket(AF_UNIX, SOCK_STREAM, 0)
        try must(door)
        let source = DispatchSource.makeReadSource(fileDescriptor: door, queue: queue)
        source.setEventHandler { [weak self] in self?.welcome(at: door) }
        source.setCancelHandler { Darwin.close(door) }
        source.activate()
        s.source = source
        _ = fcntl(door, F_SETFD, FD_CLOEXEC)
        try must(fcntl(door, F_SETFL, O_NONBLOCK))
        try must(withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(door, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        })
        guard let place = Place(socket: path) else { throw NotOurs() }
        s.place = place
        // Nobody can connect before the last step.
        try must(chmod(path, 0o600))
        try must(listen(door, 64))
    }

    private func welcome(at door: Int32) {
        while true {
            let socket = accept(door, nil, nil)
            guard socket >= 0 else {
                if errno != EAGAIN, errno != ECONNABORTED { Thread.sleep(forTimeInterval: 0.1) } // no more files: do not spin
                return
            }
            _ = fcntl(socket, F_SETFD, FD_CLOEXEC)
            _ = fcntl(socket, F_SETFL, O_NONBLOCK)
            var yes: Int32 = 1
            // Without this, a caller that hangs up would end the agent.
            guard setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0, let caller = CallerChain(socket),
                  state.withLock({ Self.admit(socket, to: &$0.guests) { shutdown($0, SHUT_RDWR) } })
            else {
                Darwin.close(socket)
                continue
            }
            // A thread of its own: a slow one then holds up nobody else.
            Thread.detachNewThread { [self] in
                serve(socket, caller)
                state.withLock { $0.guests.removeAll { $0.socket == socket } }
                Darwin.close(socket)
            }
        }
    }

    /// The oldest one goes if there is no room. Its thread takes a moment to end, so there is a second limit
    /// for all of them together: whoever comes even faster is not let in.
    static func admit(_ socket: Int32, to guests: inout [Guest], sendingAway: (Int32) -> Void) -> Bool {
        if guests.count(where: { !$0.leaving }) >= guestsMax, let first = guests.firstIndex(where: { !$0.leaving }) {
            guests[first].leaving = true
            sendingAway(guests[first].socket)
        }
        guard guests.count < guestsMax * 2 else { return false }
        guests.append(Guest(socket: socket))
        return true
    }

    private func serve(_ socket: Int32, _ caller: CallerChain) {
        let end = DispatchTime.now() + life
        while let head = Self.read(socket, 4, until: end) {
            let size = head.reduce(0) { $0 << 8 | Int($1) }
            guard (1...Self.messageMax).contains(size), let message = Self.read(socket, size, until: end) else { return }
            let (answer, done) = (Answer(), DispatchSemaphore(value: 0))
            Task { [agent] in
                let a = await agent.ssh(message, from: caller) { !answer.late.withLock { $0 } }
                answer.data.withLock { $0 = a }
                done.signal()
            }
            while done.wait(timeout: min(end, .now() + 0.2)) == .timedOut {
                guard DispatchTime.now() < end, !Self.hungUp(socket) else {
                    // The vault must not go on working for somebody who has left.
                    return answer.late.withLock { $0 = true }
                }
            }
            let reply = answer.data.withLock { $0 }
            guard Self.write(socket, withUnsafeBytes(of: UInt32(reply.count).bigEndian) { Data($0) } + reply, until: end) else { return }
        }
    }

    private final class Answer: Sendable {
        let data = Mutex(Data())
        let late = Mutex(false)
    }

    private static func hungUp(_ socket: Int32) -> Bool {
        var byte: UInt8 = 0
        return recv(socket, &byte, 1, MSG_PEEK) == 0
    }

    private static func wait(_ socket: Int32, _ what: Int32, until end: DispatchTime) -> Bool {
        let now = DispatchTime.now()
        guard now < end else { return false }
        var p = pollfd(fd: socket, events: Int16(what), revents: 0)
        return poll(&p, 1, Int32(clamping: (end.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000 + 1)) >= 0 || errno == EINTR
    }

    /// Nil if it ends or takes too long before all of it came.
    private static func read(_ socket: Int32, _ count: Int, until end: DispatchTime) -> Data? {
        var (all, at) = ([UInt8](repeating: 0, count: count), 0)
        while at < count {
            guard wait(socket, POLLIN, until: end) else { return nil }
            let n = all.withUnsafeMutableBytes { recv(socket, $0.baseAddress! + at, count - at, 0) }
            if n > 0 { at += n } else if n == 0 || errno != EAGAIN && errno != EINTR { return nil }
        }
        return Data(all)
    }

    private static func write(_ socket: Int32, _ data: Data, until end: DispatchTime) -> Bool {
        var rest = data[...]
        while !rest.isEmpty {
            guard wait(socket, POLLOUT, until: end) else { return false }
            let n = rest.withUnsafeBytes { send(socket, $0.baseAddress!, $0.count, 0) }
            if n >= 0 { rest = rest.dropFirst(n) } else if errno != EAGAIN && errno != EINTR { return false }
        }
        return true
    }
}
