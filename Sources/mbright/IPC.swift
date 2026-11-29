// CLI -> daemon channel for software-dimmed displays: gamma only lasts while its owner lives,
// so the daemon applies it. One JSON line per request/response over a Unix domain socket.
import Foundation

private struct Request: Codable {
    var op: String      // "get" or "set"
    var id: UInt32      // CGDirectDisplayID
    var value: Int?
}

private struct Response: Codable {
    var ok: Bool
    var value: Int?
    var error: String?
}

enum IPC {
    static var socketURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/mbright/daemon.sock")
    }

    private static func makeSocket() -> Int32? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }

    private static func withAddress<T>(_ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let path = Array(socketURL.path.utf8CString)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, c) in path.prefix(buf.count - 1).enumerated() { buf[i] = UInt8(bitPattern: c) }
        }
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }

    private static func readLine(_ fd: Int32) -> Data? {
        var data = Data()
        var byte: UInt8 = 0
        while read(fd, &byte, 1) == 1 {
            if byte == 10 { return data }
            data.append(byte)
        }
        return nil
    }

    private static func writeLine<T: Encodable>(_ fd: Int32, _ value: T) {
        guard var data = try? JSONEncoder().encode(value) else { return }
        data.append(10)
        _ = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }

    // MARK: Daemon side

    /// Listens on the socket on a background thread; requests run on `ddcQueue` through the controller.
    static func startServer(_ controller: BrightnessController) {
        let dir = socketURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        unlink(socketURL.path)
        guard let fd = makeSocket(), withAddress({ bind(fd, $0, $1) }) == 0, listen(fd, 8) == 0 else {
            log("ipc: could not listen on \(socketURL.path)"); return
        }
        chmod(socketURL.path, 0o600)
        Thread.detachNewThread {
            while case let client = accept(fd, nil, nil), client >= 0 {
                defer { close(client) }
                var tv = timeval(tv_sec: 2, tv_usec: 0)
                setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                guard let line = readLine(client), let req = try? JSONDecoder().decode(Request.self, from: line) else {
                    writeLine(client, Response(ok: false, value: nil, error: "bad request")); continue
                }
                let value: Int?
                switch req.op {
                case "get": value = controller.value(cgID: req.id)
                case "set": value = req.value.flatMap { controller.apply(cgID: req.id, value: $0) }
                default: value = nil
                }
                writeLine(client, Response(ok: value != nil, value: value, error: value == nil ? "failed" : nil))
            }
        }
        log("ipc: listening on \(socketURL.path)")
    }

    // MARK: Client side

    /// Sends one request to the daemon. Returns nil if the daemon is unreachable or the request failed.
    private static func request(_ req: Request) -> Int? {
        guard let fd = makeSocket() else { return nil }
        defer { close(fd) }
        guard withAddress({ connect(fd, $0, $1) }) == 0 else { return nil }
        writeLine(fd, req)
        guard let line = readLine(fd), let res = try? JSONDecoder().decode(Response.self, from: line), res.ok else { return nil }
        return res.value
    }

    static func get(_ id: UInt32) -> Int? { request(Request(op: "get", id: id)) }
    static func set(_ id: UInt32, _ value: Int) -> Int? { request(Request(op: "set", id: id, value: value)) }

    static var daemonRunning: Bool {
        guard let fd = makeSocket() else { return false }
        defer { close(fd) }
        return withAddress { connect(fd, $0, $1) } == 0
    }
}
