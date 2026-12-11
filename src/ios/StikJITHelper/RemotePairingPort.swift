// Copyright (c) 2026 EspressU (https://espressu.dev). EspressU Licence: non-commercial use only.
// Anything that contains or is derived from this file must be fully open source, keep this file
// under the EspressU Licence, keep this notice in every copy, and credit EspressU (https://espressu.dev).
// Full text: LICENSES/EspressU-Licence.txt. Not covered by MPL-2.0.

import Darwin
import Foundation

/// Finds the port remotepairingd listens on. It takes the first free port iOS hands out at boot, which is
/// often 49152 but not always (another service that starts first takes it), so StikJIT's fixed default can
/// miss it. The port that answered last time is tried first, then 49152, then the dynamic ports are knocked
/// on for the one that answers the RemotePairing handshake.
enum RemotePairingPort {
    private static let rememberedKey = "RemotePairingPort"
    private static let usual: UInt16 = 49152

    static var remembered: UInt16? {
        let value = UserDefaults.standard.integer(forKey: rememberedKey)
        return value > 0 && value <= Int(UInt16.max) ? UInt16(value) : nil
    }

    static func remember(_ port: UInt16) {
        UserDefaults.standard.set(Int(port), forKey: rememberedKey)
    }

    /// The port that answers as remotepairingd, or nil when none does (LocalDevVPN off, Developer Mode off).
    static func find(host: String) -> UInt16? {
        var tried = Set<UInt16>()
        var reachable = false
        for port in [remembered, usual].compactMap({ $0 }) where tried.insert(port).inserted {
            switch probe(host: host, port: port, connectTimeout: 1.5) {
            case .pairing: return port
            case .other: reachable = true
            case .unreachable: break
            }
        }
        // The dynamic ports, lockdownd's 62078 aside, 64 at a time. When nothing came back at all, not even a
        // refused connection, the device is most likely out of reach (LocalDevVPN off): then only the first 64
        // are tried, where a port taken at boot lands, instead of a two-minute wait for the same failure.
        var candidates = (UInt32(usual)...UInt32(UInt16.max)).map(UInt16.init).filter { $0 != 62078 && !tried.contains($0) }
        if !reachable { candidates = Array(candidates.prefix(64)) }
        let lock = NSLock()
        var found: UInt16?
        for start in stride(from: 0, to: candidates.count, by: 64) {
            let chunk = Array(candidates[start..<min(start + 64, candidates.count)])
            DispatchQueue.concurrentPerform(iterations: chunk.count) { i in
                lock.lock(); let done = found != nil; lock.unlock()
                if done { return }
                if answers(host: host, port: chunk[i], connectTimeout: 0.5) {
                    lock.lock(); if found == nil || chunk[i] < found! { found = chunk[i] }; lock.unlock()
                }
            }
            if let found { return found }
        }
        return nil
    }

    enum Probe {
        /// remotepairingd answered.
        case pairing
        /// The host answered, but not as remotepairingd (a refused connection counts: the device is there).
        case other
        /// No answer at all within the timeout.
        case unreachable
    }

    /// Whether the port answers RemotePairing's opening request (only remotepairingd does).
    static func answers(host: String, port: UInt16, connectTimeout: TimeInterval) -> Bool {
        probe(host: host, port: port, connectTimeout: connectTimeout) == .pairing
    }

    static func probe(host: String, port: UInt16, connectTimeout: TimeInterval) -> Probe {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else { return .unreachable }

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return .unreachable }
        defer { close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if connected != 0 {
            let connectError = errno
            if connectError == ECONNREFUSED { return .other }
            guard connectError == EINPROGRESS, wait(fd, events: Int16(POLLOUT), timeout: connectTimeout) else { return .unreachable }
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length)
            if error == ECONNREFUSED { return .other }
            guard error == 0 else { return .unreachable }
        }

        // RemotePairing frames: "RPPairing", a big-endian length, then JSON
        let body: [String: Any] = [
            "message": ["plain": ["_0": ["request": ["_0": ["handshake": ["_0": [
                "hostOptions": ["attemptPairVerify": true], "wireProtocolVersion": 19,
            ]]]]]]],
            "originatedBy": "host",
            "sequenceNumber": 0,
        ]
        guard let json = try? JSONSerialization.data(withJSONObject: body) else { return .other }
        var frame = Data("RPPairing".utf8)
        frame.append(UInt8(json.count >> 8))
        frame.append(UInt8(json.count & 0xff))
        frame.append(json)
        let sent = frame.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
        guard sent == frame.count, wait(fd, events: Int16(POLLIN), timeout: 2) else { return .other }
        var reply = [UInt8](repeating: 0, count: 9)
        var received = 0
        while received < reply.count {
            let want = reply.count - received
            let n = reply.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + received, want, 0) }
            if n > 0 { received += n; continue }
            if n < 0 && errno == EAGAIN, wait(fd, events: Int16(POLLIN), timeout: 1) { continue }
            return .other
        }
        return Data(reply) == Data("RPPairing".utf8) ? .pairing : .other
    }

    private static func wait(_ fd: Int32, events: Int16, timeout: TimeInterval) -> Bool {
        var p = pollfd(fd: fd, events: events, revents: 0)
        return poll(&p, 1, Int32(timeout * 1000)) > 0 && (p.revents & events) != 0
    }
}
