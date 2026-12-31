import Darwin
import Foundation

/// The viewers, each one TCP connection on loopback (loom-node's tunnel, or
/// its WebRTC bridge, is what dials in). Every viewer gets the same picture;
/// input from any of them is posted.
///
/// A viewer that can't keep up — its oldest unsent frame more than `behind`
/// old — is skipped until it has caught up, then sent the next keyframe,
/// asked for only then: H.264 can't drop a frame in the middle and decode
/// what follows, and keyframes asked for while it is still behind would
/// only queue behind each other. Time, not bytes: on a slow relay a few
/// hundred KB is already seconds, and a stale picture is worse than fewer
/// frames. The wait behind a keyframe is forgiven once it is out: on a slow
/// line one takes a second or two by itself, and counting that would ask
/// for keyframes for ever.
///
/// That is the last resort. A viewer that acks its frames is kept from ever
/// getting there: while frames take much longer to arrive than the line needs
/// when empty, `clear` is false and the capture encodes nothing, so frames
/// are dropped where dropping costs nothing, before the encoder, and the rate
/// falls to what the line carries with no keyframe and no stale picture.
final class Server {
    final class Viewer {
        let fd: Int32
        let queue: DispatchQueue
        /// When each frame still being written was queued, oldest first.
        var unsent: [(at: UInt64, key: Bool)] = []
        var waitingKey = true
        var askedKey = false
        /// Frames sent and not yet acked, oldest first; empty for a viewer that never acks.
        var flying: [(pts: Int64, at: UInt64)] = []
        var acks = false
        /// Too much is on the way; until it has drained, not just dipped under.
        var full = false
        /// The quickest ack of this minute and the last: the line when empty.
        var base: (now: UInt64, before: UInt64, since: UInt64) = (.max, .max, 0)
        init(fd: Int32) {
            self.fd = fd
            queue = DispatchQueue(label: "viewer-\(fd)")
        }
    }

    private let lock = NSLock()
    private var viewers: [Int32: Viewer] = [:]
    /// Runs `onFirst` and `onLast` in the order the viewers came and went:
    /// queued under `lock`, with the change itself. Called straight from each
    /// viewer's thread, one viewer's "last" could land after the next one's
    /// "first" and stop the capture just started, for good: with someone
    /// there, no later viewer is the first.
    private let turns = DispatchQueue(label: "first-last", qos: .userInteractive)
    private let behind: UInt64 = 500_000_000  // ns
    /// How much longer than on an empty line a frame may be on its way.
    private let slack: UInt64 = 120_000_000, drained: UInt64 = 50_000_000  // ns
    /// Frames written to viewers, and held back from them, since last logged.
    private var sent = (written: 0, held: 0)
    /// What the kernel may hold for a viewer: a little, so `unsent` sees a
    /// slow one soon. Loopback drains a fast one at once.
    private let socketBuffer: Int32 = 128 << 10

    var onFirst: () -> Void = {}
    /// A viewer has just fallen behind.
    var onBehind: () -> Void = {}
    /// Any viewer has come, the first included.
    var onJoin: () -> Void = {}
    var onLast: () -> Void = {}
    /// A frame arrived, or a viewer left: the line may be clear again.
    var onAck: () -> Void = {}
    var onKeyframe: () -> Void = {}
    var onInput: (Data) -> Void = { _ in }
    var onSettings: (Data) -> Void = { _ in }
    var onPaste: (Data) -> Void = { _ in }
    var onAsk: (Data) -> Void = { _ in }
    /// Where viewers of the phone's desktop are passed on to (loopback); nil in that process itself.
    var phonePort: UInt16?
    private var passed = 0

    /// Viewers, those passed on included: they are carried by this process.
    var count: Int { lock.withLock { viewers.count + passed } }

    /// Accepts on `listener` for good, each viewer on its own thread.
    func serve(_ listener: Int32) {
        Thread.detachNewThread {
            while true {
                let fd = accept(listener, nil, nil)
                if fd < 0 {
                    if errno == EINTR { continue }
                    log("accept: \(String(cString: strerror(errno)))")
                    return
                }
                var one: Int32 = 1
                setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                var size = self.socketBuffer
                setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size))
                self.add(Viewer(fd: fd))
            }
        }
    }

    private func add(_ v: Viewer) {
        lock.withLock {
            viewers[v.fd] = v
            if viewers.count == 1 { turns.async { self.onFirst() } }
        }
        log("viewer \(v.fd) connected")
        // Before its settings are read: a stop still to come would undo them.
        turns.sync {}
        onJoin()
        onKeyframe()
        Thread.detachNewThread { self.read(v) }
    }

    private func drop(_ v: Viewer) {
        // From the reader and a failed write alike; only the first closes,
        // or a second close could hit the next viewer given the same number.
        let removed = lock.withLock { () -> Bool in
            guard viewers.removeValue(forKey: v.fd) != nil else { return false }
            if viewers.isEmpty { turns.async { self.onLast() } }
            return true
        }
        guard removed else { return }
        shutdown(v.fd, SHUT_RDWR)
        v.queue.async { close(v.fd) }
        log("viewer \(v.fd) gone")
        onAck()
    }

    private func ack(_ v: Viewer, _ data: Data) {
        guard data.count == 8 else { return }
        let pts = Int64(bitPattern: data.reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
        let now = DispatchTime.now().uptimeNanoseconds
        lock.withLock {
            v.acks = true
            guard let i = v.flying.firstIndex(where: { $0.pts == pts }) else { return }
            let took = now - v.flying[i].at
            v.flying.removeFirst(i + 1)
            // Not turned over while full: a queue that stands would pass for the line itself.
            if now - v.base.since > 60_000_000_000, !v.full { v.base = (.max, v.base.now, now) }
            v.base.now = min(v.base.now, took)
        }
        onAck()
    }

    /// Whether another frame would go out without waiting behind others:
    /// for the best placed viewer, as one that stalls must not stop the rest
    /// (it is skipped by itself, see `send`).
    var clear: Bool {
        let now = DispatchTime.now().uptimeNanoseconds
        return lock.withLock {
            viewers.isEmpty || viewers.values.contains { v in
                guard v.acks, let oldest = v.flying.first else {
                    v.full = false
                    return true
                }
                let base = min(v.base.now, v.base.before)
                guard base != .max else { return true }
                v.full = now - oldest.at > base + (v.full ? drained : slack)
                return !v.full
            }
        }
    }

    /// Whether every viewer acks, so that `clear` can be trusted to climb by.
    var acked: Bool { lock.withLock { !viewers.isEmpty && viewers.values.allSatisfy(\.acks) } }

    private func read(_ v: Viewer) {
        var header = [UInt8](repeating: 0, count: 5)
        while readFull(v.fd, &header, 5) {
            let n = Int(header[1]) << 24 | Int(header[2]) << 16 | Int(header[3]) << 8 | Int(header[4])
            guard n <= Wire.maxIncoming else { break }
            var body = [UInt8](repeating: 0, count: n)
            if n > 0, !readFull(v.fd, &body, n) { break }
            let data = Data(body)
            switch header[0] {
            case Wire.input: onInput(data)
            case Wire.keyframe: onKeyframe()
            case Wire.settings: onSettings(data)
            case Wire.paste: onPaste(data)
            case Wire.ack: ack(v, data)
            case Wire.ask: onAsk(data)
            case Wire.phone where phonePort != nil: return pass(v, to: phonePort!)
            default: break
            }
        }
        drop(v)
    }

    /// The connection handed to the phone's desktop, bytes both ways from here
    /// on. Not a viewer of this screen any more, which stops if it was the last.
    private func pass(_ v: Viewer, to port: UInt16) {
        lock.withLock {
            passed += 1
            viewers.removeValue(forKey: v.fd)
            if viewers.isEmpty { turns.async { self.onLast() } }
        }
        onAck()
        // What was already queued for it goes first, whole.
        v.queue.sync {}
        let up = connect(port)
        log("viewer \(v.fd) passed on to the phone's desktop\(up < 0 ? ", which is not there" : "")")
        if up >= 0 {
            let done = DispatchSemaphore(value: 0)
            for (a, b) in [(v.fd, up), (up, v.fd)] {
                Thread.detachNewThread {
                    var buf = [UInt8](repeating: 0, count: 65536)
                    loop: while true {
                        let n = recv(a, &buf, buf.count, 0)
                        if n < 0, errno == EINTR { continue }
                        guard n > 0 else { break }
                        var at = 0
                        while at < n {
                            let w = buf.withUnsafeBytes { Darwin.send(b, $0.baseAddress! + at, n - at, 0) }
                            if w > 0 { at += w } else if w < 0 && errno == EINTR { continue } else { break loop }
                        }
                    }
                    shutdown(a, SHUT_RDWR)
                    shutdown(b, SHUT_RDWR)
                    done.signal()
                }
            }
            done.wait()
            done.wait()
            close(up)
        }
        shutdown(v.fd, SHUT_RDWR)
        close(v.fd)
        log("viewer \(v.fd) of the phone's desktop gone")
        lock.withLock {
            passed -= 1
            if viewers.isEmpty { turns.async { self.onLast() } }
        }
    }

    private func connect(_ port: UInt16) -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard ok == 0 else { close(fd); return -1 }
        var one: Int32 = 1, size = socketBuffer
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        return fd
    }

    private func readFull(_ fd: Int32, _ buf: inout [UInt8], _ n: Int) -> Bool {
        var got = 0
        while got < n {
            let r = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + got, n - got, 0) }
            if r > 0 { got += r } else if r < 0 && errno == EINTR { continue } else { return false }
        }
        return true
    }

    /// To every viewer that can take it.
    func send(frame: Encoder.Frame) {
        var payload = Data(capacity: 9 + frame.annexB.count)
        payload.append(frame.key ? 1 : 0)
        withUnsafeBytes(of: frame.pts.bigEndian) { payload.append(contentsOf: $0) }
        payload.append(frame.annexB)
        var message = Data()
        if frame.key, let codec = frame.codec {
            message.append(Wire.json(Wire.config, ["codec": codec, "width": frame.width, "height": frame.height]))
        }
        message.append(Wire.message(Wire.frame, payload))

        let now = DispatchTime.now().uptimeNanoseconds
        var ask = false, fell = false
        for v in lock.withLock({ Array(viewers.values) }) {
            let send: Bool = lock.withLock {
                if let oldest = v.unsent.first, now - oldest.at > behind {
                    if !v.waitingKey { fell = true }
                    v.waitingKey = true
                    v.askedKey = false
                    return false
                }
                guard v.waitingKey else { return true }
                if frame.key {
                    v.waitingKey = false
                    return true
                }
                // Caught up, and waiting for a keyframe: ask, once.
                if !v.askedKey {
                    v.askedKey = true
                    ask = true
                }
                return false
            }
            lock.withLock { if send { sent.written += 1 } else { sent.held += 1 } }
            guard send else { continue }
            lock.withLock {
                v.flying.append((frame.pts, now))
                // Never acked: not kept.
                if !v.acks, v.flying.count > 120 { v.flying.removeFirst() }
            }
            write(v, message, frame: true, key: frame.key)
        }
        if fell { onBehind() }
        if ask { onKeyframe() }
    }

    func tally() -> String {
        lock.withLock {
            defer { sent = (0, 0) }
            return "\(sent.written) sent, \(sent.held) held to \(viewers.count) viewers"
        }
    }

    func send(clipboard text: String) {
        let data = Wire.json(Wire.clipboard, ["text": text])
        for v in lock.withLock({ Array(viewers.values) }) { write(v, data) }
    }

    func send(displays: [[String: Any]]) {
        let data = Wire.json(Wire.displays, ["displays": displays])
        for v in lock.withLock({ Array(viewers.values) }) { write(v, data) }
    }

    func send(desk: [String: Any]) {
        let data = Wire.json(Wire.desk, desk)
        for v in lock.withLock({ Array(viewers.values) }) { write(v, data) }
    }

    func send(error message: String) {
        let data = Wire.json(Wire.error, ["message": message])
        for v in lock.withLock({ Array(viewers.values) }) { write(v, data) }
    }

    private func write(_ v: Viewer, _ data: Data, frame: Bool = false, key: Bool = false) {
        if frame { lock.withLock { v.unsent.append((DispatchTime.now().uptimeNanoseconds, key)) } }
        v.queue.async {
            let ok = data.withUnsafeBytes { raw -> Bool in
                var sent = 0
                while sent < data.count {
                    let r = Darwin.send(v.fd, raw.baseAddress! + sent, data.count - sent, 0)
                    if r > 0 { sent += r } else if r < 0 && errno == EINTR { continue } else { return false }
                }
                return true
            }
            // All sent while waiting for a keyframe: ask now, or a screen
            // that has stopped changing never sends the frame that asks.
            let ask = frame && self.lock.withLock { () -> Bool in
                let done = v.unsent.removeFirst()
                if done.key {
                    let now = DispatchTime.now().uptimeNanoseconds
                    v.unsent = v.unsent.map { (now, $0.key) }
                }
                guard v.unsent.isEmpty, v.waitingKey, !v.askedKey else { return false }
                v.askedKey = true
                return true
            }
            if ask { self.onKeyframe() }
            if !ok { self.drop(v) }
        }
    }
}
