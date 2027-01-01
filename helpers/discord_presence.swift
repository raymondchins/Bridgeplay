// Discord Rich Presence helper and daemon. Relays the Windows named-pipe bridge to the
// native macOS Discord client and holds a synthetic activity for games without their own
// RPC; it does not scan processes or patch Discord.
//
// Modes (all take --support-dir <dir>):
//   --daemon
//   register --pid <run-script pid> --appid <steam appid> [--name <game name>]
//   unregister --pid <run-script pid>

import AppKit
import Darwin
import Foundation

let detectableURL: String = ProcessInfo.processInfo.environment["BRIDGEPLAY_DISCORD_GAMES_URL"]
    ?? "https://discord.com/api/v9/applications/detectable"
let mapTTL: TimeInterval = 7 * 24 * 3600
let idleExitDelay: TimeInterval = 120
let synthRetryDelay: TimeInterval = 5

func nowStamp() -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return formatter.string(from: Date())
}

func appendLog(_ path: String, _ message: String) {
    let line = "\(nowStamp()) \(message)\n"
    let fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
    guard fd >= 0 else { return }
    let data = Data(line.utf8)
    data.withUnsafeBytes { raw in
        _ = write(fd, raw.baseAddress, raw.count)
    }
    close(fd)
}

func unixAddress(_ path: String) -> sockaddr_un? {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let capacity = MemoryLayout.size(ofValue: addr.sun_path)
    let bytes = Array(path.utf8CString)
    guard bytes.count <= capacity else { return nil }
    withUnsafeMutablePointer(to: &addr.sun_path) { pointer in
        pointer.withMemoryRebound(to: CChar.self, capacity: capacity) { destination in
            _ = strlcpy(destination, path, capacity)
        }
    }
    return addr
}

func setNoSigPipe(_ fd: Int32) {
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
}

func unixConnect(_ path: String) -> Int32 {
    guard var addr = unixAddress(path) else { return -1 }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return -1 }
    setNoSigPipe(fd)
    let rc = withUnsafePointer(to: &addr) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sock in
            connect(fd, sock, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    if rc != 0 {
        close(fd)
        return -1
    }
    return fd
}

func setSocketTimeouts(_ fd: Int32, seconds: Int) {
    var tv = timeval(tv_sec: seconds, tv_usec: 0)
    let size = socklen_t(MemoryLayout<timeval>.size)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, size)
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, size)
}

func clearSocketTimeouts(_ fd: Int32) {
    var tv = timeval(tv_sec: 0, tv_usec: 0)
    let size = socklen_t(MemoryLayout<timeval>.size)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, size)
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, size)
}

func monotonicMillis() -> UInt64 {
    var ts = timespec()
    clock_gettime(CLOCK_MONOTONIC, &ts)
    return UInt64(ts.tv_sec) * 1000 + UInt64(ts.tv_nsec) / 1_000_000
}

func setSocketTimeoutBefore(_ fd: Int32, option: Int32, deadline: UInt64) -> Bool {
    let now = monotonicMillis()
    guard now < deadline else { return false }
    let remaining = deadline - now
    var tv = timeval(tv_sec: Int(remaining / 1000), tv_usec: Int32((remaining % 1000) * 1000))
    let size = socklen_t(MemoryLayout<timeval>.size)
    setsockopt(fd, SOL_SOCKET, option, &tv, size)
    return true
}

func writeAll(_ fd: Int32, _ data: Data, deadline: UInt64? = nil) -> Bool {
    data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return true }
        var offset = 0
        while offset < raw.count {
            if let deadline,
               !setSocketTimeoutBefore(fd, option: SO_SNDTIMEO, deadline: deadline) { return false }
            let n = write(fd, base + offset, raw.count - offset)
            if n > 0 {
                offset += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }
}

func readExact(_ fd: Int32, _ count: Int, deadline: UInt64? = nil) -> Data? {
    if count == 0 { return Data() }
    var data = Data(count: count)
    let ok = data.withUnsafeMutableBytes { raw in
        var offset = 0
        while offset < count {
            if let deadline,
               !setSocketTimeoutBefore(fd, option: SO_RCVTIMEO, deadline: deadline) { return false }
            let n = read(fd, raw.baseAddress! + offset, count - offset)
            if n > 0 {
                offset += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }
    return ok ? data : nil
}

func readLine(_ fd: Int32, deadline: UInt64? = nil) -> String? {
    var bytes: [UInt8] = []
    var byte: UInt8 = 0
    while true {
        if let deadline,
           !setSocketTimeoutBefore(fd, option: SO_RCVTIMEO, deadline: deadline) { return nil }
        let n = read(fd, &byte, 1)
        if n <= 0 {
            if n < 0 && errno == EINTR { continue }
            if deadline != nil { return nil }
            return bytes.isEmpty ? nil : String(bytes: bytes, encoding: .utf8)
        }
        if byte == 10 { break }
        if byte != 13 { bytes.append(byte) }
        if bytes.count > 65536 { return nil }
    }
    return String(bytes: bytes, encoding: .utf8)
}

func writeLine(_ fd: Int32, _ line: String) {
    _ = writeAll(fd, Data((line + "\n").utf8))
}

func littleUInt32(_ data: Data, _ offset: Int) -> UInt32 {
    data.withUnsafeBytes { raw in
        raw.load(fromByteOffset: offset, as: UInt32.self).littleEndian
    }
}

func ipcFrame(opcode: UInt32, json: Any) -> Data? {
    guard let payload = try? JSONSerialization.data(withJSONObject: json) else { return nil }
    var op = opcode.littleEndian
    var length = UInt32(payload.count).littleEndian
    var out = Data(capacity: 8 + payload.count)
    out.append(Data(bytes: &op, count: 4))
    out.append(Data(bytes: &length, count: 4))
    out.append(payload)
    return out
}

func readFrame(_ fd: Int32, deadline: UInt64? = nil) -> (opcode: UInt32, payload: Data)? {
    guard let header = readExact(fd, 8, deadline: deadline) else { return nil }
    let opcode = littleUInt32(header, 0)
    let length = Int(littleUInt32(header, 4))
    guard length >= 0 && length <= 16 * 1024 * 1024 else { return nil }
    guard let payload = readExact(fd, length, deadline: deadline) else { return nil }
    return (opcode, payload)
}

func runGetconfTempDir() -> String? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/getconf")
    process.arguments = ["DARWIN_USER_TEMP_DIR"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    do {
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let value = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    } catch {
        return nil
    }
}

let discordDirs: [String] = {
    var dirs: [String] = []
    for key in ["XDG_RUNTIME_DIR", "TMPDIR", "TMP", "TEMP"] {
        if let value = ProcessInfo.processInfo.environment[key], !value.isEmpty {
            dirs.append(value.hasSuffix("/") ? String(value.dropLast()) : value)
        }
    }
    if dirs.isEmpty, let value = runGetconfTempDir() {
        dirs.append(value.hasSuffix("/") ? String(value.dropLast()) : value)
    }
    dirs.append("/tmp")
    var unique: [String] = []
    for dir in dirs where !unique.contains(dir) {
        unique.append(dir)
    }
    return unique
}()

func connectDiscordSocket(index: Int? = nil) -> (fd: Int32, path: String)? {
    for dir in discordDirs {
        let indices = index.map { [$0] } ?? Array(0..<10)
        for i in indices {
            let path = "\(dir)/discord-ipc-\(i)"
            let fd = unixConnect(path)
            if fd >= 0 { return (fd, path) }
        }
    }
    return nil
}

func processAlive(_ pid: Int32) -> Bool {
    if kill(pid, 0) == 0 { return true }
    return errno == EPERM
}

func gameAppID(bundleIdentifier: String?, bundlePath: String?) -> String? {
    if let bundle = bundleIdentifier, bundle.hasPrefix("com.notproton.launcher.") {
        let id = String(bundle.dropFirst("com.notproton.launcher.".count))
        if !id.isEmpty, id.allSatisfy({ $0.isNumber }) { return id }
    }
    if let path = bundlePath {
        let parts = path.split(separator: "/")
        if let index = parts.firstIndex(of: "launchers"), index + 1 < parts.count {
            let id = String(parts[index + 1])
            if !id.isEmpty, id.allSatisfy({ $0.isNumber }) { return id }
        }
    }
    return nil
}

struct FrontmostOverride {
    let bundleIdentifier: String?
    let bundlePath: String?
}

struct GameMapping {
    let id: String
    let name: String
}

final class RelayConnection {
    let gamePid: Int32
    let tcpFD: Int32
    let discordFD: Int32
    var activityActive = false

    init(gamePid: Int32, tcpFD: Int32, discordFD: Int32) {
        self.gamePid = gamePid
        self.tcpFD = tcpFD
        self.discordFD = discordFD
    }

    // Wakes the relay thread; it owns closing both descriptors once it has left the game's
    // connection table on the daemon queue.
    func shutdownBoth() {
        shutdown(tcpFD, SHUT_RDWR)
        shutdown(discordFD, SHUT_RDWR)
    }
}

final class FrameTap {
    var onSetActivity: ((Bool) -> Void)?
    private var buffer = Data()

    func feed(_ data: Data) {
        buffer.append(data)
        while buffer.count >= 8 {
            let opcode = littleUInt32(buffer, 0)
            let length = Int(littleUInt32(buffer, 4))
            if length < 0 || length > 16 * 1024 * 1024 {
                buffer.removeAll()
                return
            }
            if buffer.count < 8 + length { return }
            let payload = buffer.subdata(in: 8..<(8 + length))
            buffer.removeSubrange(0..<(8 + length))
            guard opcode == 1,
                  let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
                  let cmd = object["cmd"] as? String, cmd == "SET_ACTIVITY"
            else { continue }
            let args = object["args"] as? [String: Any]
            onSetActivity?(args?["activity"] is [String: Any])
        }
    }
}

final class Game {
    let pid: Int32
    let order: Int
    let appid: String
    let name: String
    let startedAt: Int
    let token: String
    var discordAppID: String?
    var listenerFD: Int32 = -1
    var listenerWakeWriteFD: Int32 = -1
    var relayPort: UInt16 = 0
    var connections: [ObjectIdentifier: RelayConnection] = [:]

    init(pid: Int32, order: Int, appid: String, name: String, startedAt: Int, token: String,
         discordAppID: String?) {
        self.pid = pid
        self.order = order
        self.appid = appid
        self.name = name
        self.startedAt = startedAt
        self.token = token
        self.discordAppID = discordAppID
    }

    var rpcLive: Bool {
        connections.values.contains { $0.activityActive }
    }
}

final class SynthConnection {
    let gamePid: Int32
    let appID: String
    let generation: Int
    let fd: Int32

    init(gamePid: Int32, appID: String, generation: Int, fd: Int32) {
        self.gamePid = gamePid
        self.appID = appID
        self.generation = generation
        self.fd = fd
    }
}

final class Daemon: @unchecked Sendable {
    let supportDir: String
    let logPath: String
    let socketPath: String
    let frontmostOverride: FrontmostOverride?
    let queue = DispatchQueue(label: "com.bridgeplay.discord-presence")
    var socketFD: Int32 = -1
    var games: [Int32: Game] = [:]
    var steamMap: [String: GameMapping] = [:]
    var mapUpdated = 0
    var refreshScheduled = false
    var focusedAppID: String?
    var synth: SynthConnection?
    var synthGeneration = 0
    var synthRetryKey: String?
    var synthRetryAt: Date?
    var nextOrder = 0
    var idleSince = Date()

    init(supportDir: String, frontmostOverride: FrontmostOverride? = nil) {
        self.supportDir = supportDir
        self.logPath = supportDir + "/discord-presence.log"
        self.socketPath = supportDir + "/discord-presence.sock"
        self.frontmostOverride = frontmostOverride
    }

    func log(_ message: String) {
        appendLog(logPath, message)
    }

    func run() -> Never {
        let lockFD = open(supportDir + "/discord-presence.lock", O_CREAT | O_RDWR, 0o600)
        guard lockFD >= 0 else { exit(1) }
        if flock(lockFD, LOCK_EX | LOCK_NB) != 0 { exit(0) }
        unlink(socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0, var addr = unixAddress(socketPath) else { exit(1) }
        let rc = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sock in
                bind(fd, sock, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else {
            close(fd)
            exit(0)
        }
        chmod(socketPath, 0o600)
        guard listen(fd, 16) == 0 else {
            close(fd)
            unlink(socketPath)
            exit(1)
        }
        socketFD = fd
        log("daemon started support=\(supportDir)")
        queue.sync { self.loadMap() }
        DispatchQueue.global().async { [weak self] in self?.acceptRequests(fd) }
        let timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.timerTick()
        }
        RunLoop.main.run()
        timer.invalidate()
        exit(0)
    }

    private func acceptRequests(_ fd: Int32) {
        while true {
            var addr = sockaddr()
            var length = socklen_t(MemoryLayout<sockaddr>.size)
            let client = accept(fd, &addr, &length)
            if client < 0 {
                if errno == EINTR { continue }
                break
            }
            DispatchQueue.global().async { [weak self] in
                self?.handleRequest(client)
            }
        }
    }

    private func handleRequest(_ fd: Int32) {
        setSocketTimeouts(fd, seconds: 5)
        defer { close(fd) }
        guard let line = readLine(fd),
              let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let cmd = object["cmd"] as? String
        else {
            writeLine(fd, "{\"error\":\"bad request\"}")
            return
        }
        let pid = Int32((object["pid"] as? NSNumber)?.intValue ?? 0)
        if cmd == "register" {
            let appid = object["appid"] as? String ?? ""
            let name = object["name"] as? String ?? ""
            var port: UInt16 = 0
            var token = ""
            var error: String?
            queue.sync {
                self.pruneGamesLocked()
                if let existing = self.games[pid] {
                    port = existing.relayPort
                    token = existing.token
                    self.idleSince = Date()
                    self.evaluateLocked()
                    return
                }
                guard pid > 0, !appid.isEmpty else {
                    error = "missing pid or appid"
                    return
                }
                guard let listener = self.openListenerLocked(pid: pid) else {
                    error = "relay listener failed"
                    return
                }
                let startedAt = Int(Date().timeIntervalSince1970 * 1000)
                self.nextOrder += 1
                let registeredToken = UUID().uuidString.replacingOccurrences(of: "-", with: "")
                let game = Game(pid: pid, order: self.nextOrder, appid: appid, name: name,
                                startedAt: startedAt, token: registeredToken,
                                discordAppID: self.steamMap[appid]?.id)
                game.listenerFD = listener.fd
                game.listenerWakeWriteFD = listener.wake
                game.relayPort = listener.port
                self.games[pid] = game
                self.idleSince = Date()
                self.log("register pid=\(pid) appid=\(appid) name=\(name) port=\(listener.port) discord=\(game.discordAppID ?? "none")")
                self.evaluateLocked()
                port = listener.port
                token = registeredToken
            }
            if let error {
                writeLine(fd, "{\"error\":\"\(error)\"}")
            } else {
                writeLine(fd, "{\"port\":\(port),\"token\":\"\(token)\"}")
            }
            return
        }
        if cmd == "unregister" {
            queue.sync {
                self.removeGameLocked(pid)
                self.evaluateLocked()
            }
            writeLine(fd, "{\"ok\":true}")
            return
        }
        writeLine(fd, "{\"error\":\"unknown cmd\"}")
    }

    private func openListenerLocked(pid: Int32) -> (fd: Int32, port: UInt16, wake: Int32)? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = UInt32(0x7f000001).bigEndian
        let bindRC = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sock in
                bind(fd, sock, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRC == 0, listen(fd, 16) == 0 else {
            close(fd)
            return nil
        }
        var wake = [Int32](repeating: -1, count: 2)
        let pipeRC = wake.withUnsafeMutableBufferPointer { buffer in
            pipe(buffer.baseAddress!)
        }
        guard pipeRC == 0 else {
            close(fd)
            return nil
        }
        var bound = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRC = withUnsafeMutablePointer(to: &bound) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sock in
                getsockname(fd, sock, &length)
            }
        }
        guard nameRC == 0 else {
            close(fd)
            close(wake[0])
            close(wake[1])
            return nil
        }
        let port = UInt16(bigEndian: bound.sin_port)
        DispatchQueue.global().async { [weak self] in
            self?.acceptRelay(fd, wakeRead: wake[0], wakeWrite: wake[1], gamePid: pid)
        }
        return (fd, port, wake[1])
    }

    private func acceptRelay(_ fd: Int32, wakeRead: Int32, wakeWrite: Int32, gamePid: Int32) {
        let events = Int16(POLLIN)
        let wakeEvents = Int16(POLLIN) | Int16(POLLHUP) | Int16(POLLERR) | Int16(POLLNVAL)
        while true {
            var fds = [pollfd(fd: fd, events: events, revents: 0),
                       pollfd(fd: wakeRead, events: events, revents: 0)]
            let ready = poll(&fds, nfds_t(fds.count), -1)
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if (fds[1].revents & wakeEvents) != 0 { break }
            if (fds[0].revents & wakeEvents) != 0 {
                var addr = sockaddr()
                var length = socklen_t(MemoryLayout<sockaddr>.size)
                let client = accept(fd, &addr, &length)
                if client < 0 {
                    if errno == EINTR { continue }
                    break
                }
                setNoSigPipe(client)
                DispatchQueue.global().async { [weak self] in
                    self?.relayConnection(gamePid: gamePid, tcpFD: client)
                }
            }
        }
        // Clear the table entry before closing, so removeGameLocked cannot touch a reused fd.
        queue.sync {
            if let game = games[gamePid], game.listenerFD == fd {
                game.listenerFD = -1
                game.listenerWakeWriteFD = -1
            }
        }
        close(fd)
        close(wakeRead)
        close(wakeWrite)
    }

    private func relayConnection(gamePid: Int32, tcpFD: Int32) {
        setSocketTimeouts(tcpFD, seconds: 10)
        guard let hello = readExact(tcpFD, 33) else {
            close(tcpFD)
            return
        }
        clearSocketTimeouts(tcpFD)
        let providedToken = String(decoding: hello.prefix(32), as: UTF8.self)
        let index = Int(hello[32])
        var authorized = false
        queue.sync {
            if let game = self.games[gamePid], game.token == providedToken {
                authorized = true
            }
        }
        guard authorized else {
            log("relay rejected pid=\(gamePid)")
            close(tcpFD)
            return
        }
        guard let discord = connectDiscordSocket(index: index) else {
            log("relay pid=\(gamePid) index=\(index) no Discord socket")
            close(tcpFD)
            return
        }
        let discordFD = discord.fd
        setSocketTimeouts(discordFD, seconds: 5)
        let connection = RelayConnection(gamePid: gamePid, tcpFD: tcpFD, discordFD: discordFD)
        var attached = false
        queue.sync {
            if let game = self.games[gamePid] {
                game.connections[ObjectIdentifier(connection)] = connection
                attached = true
            }
        }
        guard attached else {
            close(tcpFD)
            close(discordFD)
            return
        }
        log("relay pid=\(gamePid) index=\(index) -> \(discord.path)")
        clearSocketTimeouts(discordFD)

        let tap = FrameTap()
        tap.onSetActivity = { [weak self, weak connection] active in
            guard let self, let connection else { return }
            self.queue.async {
                if connection.activityActive != active {
                    connection.activityActive = active
                    self.log("rpc pid=\(gamePid) activity=\(active ? "on" : "off")")
                }
                self.evaluateLocked()
            }
        }
        var buffer = [UInt8](repeating: 0, count: 4096)
        let events = Int16(POLLIN)
        let wake = Int16(POLLIN) | Int16(POLLHUP) | Int16(POLLERR) | Int16(POLLNVAL)
        while true {
            var fds = [pollfd(fd: tcpFD, events: events, revents: 0),
                       pollfd(fd: discordFD, events: events, revents: 0)]
            let ready = poll(&fds, nfds_t(fds.count), -1)
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if (fds[0].revents & wake) != 0 {
                let n = recv(tcpFD, &buffer, buffer.count, 0)
                if n <= 0 { break }
                let chunk = Data(buffer[0..<n])
                tap.feed(chunk)
                if !writeAll(discordFD, chunk) { break }
            }
            if (fds[1].revents & wake) != 0 {
                let n = recv(discordFD, &buffer, buffer.count, 0)
                if n <= 0 { break }
                if !writeAll(tcpFD, Data(buffer[0..<n])) { break }
            }
        }
        // Drop the table entry before closing, so no queue block can shutdown a reused fd.
        queue.sync {
            if let game = self.games[gamePid] {
                game.connections.removeValue(forKey: ObjectIdentifier(connection))
            }
            self.evaluateLocked()
        }
        close(tcpFD)
        close(discordFD)
    }

    private func removeGameLocked(_ pid: Int32) {
        guard let game = games.removeValue(forKey: pid) else { return }
        for connection in game.connections.values {
            connection.shutdownBoth()
        }
        game.connections.removeAll()
        if game.listenerWakeWriteFD >= 0 {
            let wakeWrite = game.listenerWakeWriteFD
            game.listenerWakeWriteFD = -1
            game.listenerFD = -1
            var byte: UInt8 = 1
            _ = write(wakeWrite, &byte, 1)
        }
        log("unregister pid=\(pid) appid=\(game.appid)")
        if games.isEmpty { idleSince = Date() }
    }

    @discardableResult
    private func pruneGamesLocked() -> Bool {
        let dead = games.keys.filter { !processAlive($0) }
        for pid in dead {
            removeGameLocked(pid)
        }
        return !dead.isEmpty
    }

    private func timerTick() {
        let focused = currentFrontmostAppID()
        queue.async {
            if self.focusedAppID != focused {
                self.focusedAppID = focused
                self.evaluateLocked()
            }
            self.pruneGamesLocked()
            if let retryAt = self.synthRetryAt, Date() >= retryAt {
                self.synthRetryAt = nil
                self.synthRetryKey = nil
            }
            self.evaluateLocked()
            if self.games.isEmpty, Date().timeIntervalSince(self.idleSince) > idleExitDelay {
                self.log("daemon idle exit")
                self.cancelSynthLocked(reason: "idle")
                if self.socketFD >= 0 {
                    shutdown(self.socketFD, SHUT_RDWR)
                    close(self.socketFD)
                }
                unlink(self.socketPath)
                exit(0)
            }
        }
    }

    private func currentFrontmostAppID() -> String? {
        if let override = frontmostOverride {
            return gameAppID(bundleIdentifier: override.bundleIdentifier, bundlePath: override.bundlePath)
        }
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return gameAppID(bundleIdentifier: app.bundleIdentifier, bundlePath: app.bundleURL?.path)
    }

    private func evaluateLocked() {
        let current: Game?
        if let focused = focusedAppID, let game = games.values.first(where: { $0.appid == focused }) {
            current = game
        } else {
            current = games.values.max(by: { $0.order < $1.order })
        }
        var desired: (pid: Int32, appID: String, startedAt: Int)?
        if let game = current, !game.rpcLive, let appID = game.discordAppID {
            desired = (game.pid, appID, game.startedAt)
        }
        let key = desired.map { "\($0.pid):\($0.appID)" }
        if let synth {
            if let desired, synth.gamePid == desired.pid, synth.appID == desired.appID { return }
            cancelSynthLocked(reason: "selection changed")
        }
        guard let desired, let key else { return }
        if let retryKey = synthRetryKey, retryKey == key, let retryAt = synthRetryAt, Date() < retryAt {
            return
        }
        startSynthLocked(gamePid: desired.pid, appID: desired.appID, startedAt: desired.startedAt, key: key)
    }

    private func startSynthLocked(gamePid: Int32, appID: String, startedAt: Int, key: String) {
        guard let target = connectDiscordSocket() else {
            scheduleSynthRetry(key: key, reason: "no Discord socket")
            return
        }
        let fd = target.fd
        let handshakeDeadline = monotonicMillis() + 2000
        let handshake = ipcFrame(opcode: 0, json: ["v": 1, "client_id": appID])
        guard let handshake,
              writeAll(fd, handshake, deadline: handshakeDeadline),
              let reply = readFrame(fd, deadline: handshakeDeadline) else {
            close(fd)
            scheduleSynthRetry(key: key, reason: "handshake failed")
            return
        }
        guard reply.opcode == 1,
              let object = try? JSONSerialization.jsonObject(with: reply.payload) as? [String: Any],
              let event = object["evt"] as? String, event == "READY"
        else {
            close(fd)
            scheduleSynthRetry(key: key, reason: "handshake rejected")
            return
        }
        let activity: [String: Any] = ["timestamps": ["start": startedAt]]
        let command: [String: Any] = [
            "cmd": "SET_ACTIVITY",
            "args": ["pid": getpid(), "activity": activity],
            "nonce": "bridgeplay-1",
        ]
        let activityDeadline = monotonicMillis() + 2000
        guard let frame = ipcFrame(opcode: 1, json: command),
              writeAll(fd, frame, deadline: activityDeadline) else {
            close(fd)
            scheduleSynthRetry(key: key, reason: "activity write failed")
            return
        }
        var accepted = false
        var rejection: String?
        while let frame = readFrame(fd, deadline: activityDeadline) {
            if frame.opcode == 3 {
                if let pong = ipcFrame(opcode: 4, json: [:]) {
                    _ = writeAll(fd, pong, deadline: activityDeadline)
                }
                continue
            }
            guard frame.opcode == 1,
                  let object = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any],
                  (object["nonce"] as? String) == "bridgeplay-1"
            else { continue }
            if (object["evt"] as? String) == "ERROR" {
                rejection = "activity rejected"
                break
            }
            accepted = true
            break
        }
        guard accepted else {
            close(fd)
            scheduleSynthRetry(key: key, reason: rejection ?? "activity ack failed")
            return
        }
        clearSocketTimeouts(fd)
        synthGeneration += 1
        let generation = synthGeneration
        synth = SynthConnection(gamePid: gamePid, appID: appID, generation: generation, fd: fd)
        synthRetryKey = nil
        synthRetryAt = nil
        log("synthetic presence game=\(gamePid) appid=\(appID) -> \(target.path)")
        DispatchQueue.global().async { [weak self] in
            while true {
                guard let frame = readFrame(fd) else { break }
                if frame.opcode == 3 {
                    if let pong = ipcFrame(opcode: 4, json: [:]) {
                        _ = writeAll(fd, pong)
                    }
                }
            }
            if let self {
                self.queue.sync {
                    self.synthClosedLocked(generation: generation)
                }
            }
            close(fd)
        }
    }

    private func synthClosedLocked(generation: Int) {
        guard let current = synth, current.generation == generation else { return }
        let key = "\(current.gamePid):\(current.appID)"
        synth = nil
        scheduleSynthRetry(key: key, reason: "connection closed")
    }

    private func scheduleSynthRetry(key: String, reason: String) {
        log("synthetic presence retry in \(Int(synthRetryDelay))s (\(reason))")
        synthRetryKey = key
        synthRetryAt = Date().addingTimeInterval(synthRetryDelay)
    }

    private func cancelSynthLocked(reason: String) {
        guard let current = synth else { return }
        let clear = ipcFrame(opcode: 1, json: [
            "cmd": "SET_ACTIVITY",
            "args": ["pid": getpid(), "activity": NSNull()],
            "nonce": "bridgeplay-2",
        ])
        if let clear {
            _ = writeAll(current.fd, clear)
        }
        shutdown(current.fd, SHUT_RDWR)
        synth = nil
        synthRetryKey = nil
        synthRetryAt = nil
        log("synthetic presence cleared (\(reason))")
    }

    // MARK: - Discord game map

    private var cachePath: String { supportDir + "/discord-games.json" }

    private func loadMap() {
        let url = URL(fileURLWithPath: cachePath)
        if let data = try? Data(contentsOf: url),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let updated = (object["updated"] as? NSNumber)?.intValue ?? 0
            var map: [String: GameMapping] = [:]
            if let steam = object["steam"] as? [String: [String: Any]] {
                for (steamID, entry) in steam {
                    if let id = entry["id"] as? String, let name = entry["name"] as? String {
                        map[steamID] = GameMapping(id: id, name: name)
                    }
                }
            }
            steamMap = map
            mapUpdated = updated
            log("map loaded entries=\(map.count) updated=\(updated)")
        } else {
            log("map cache missing at \(cachePath)")
        }
        applyMapToGamesLocked()
        let age = Int(Date().timeIntervalSince1970) - mapUpdated
        if steamMap.isEmpty || age > Int(mapTTL) {
            scheduleRefreshLocked()
        }
    }

    private func applyMapToGamesLocked() {
        for game in games.values {
            game.discordAppID = steamMap[game.appid]?.id
        }
    }

    private func scheduleRefreshLocked() {
        if refreshScheduled { return }
        refreshScheduled = true
        DispatchQueue.global().async { [weak self] in self?.refreshMap() }
    }

    private func refreshMap() {
        do {
            guard let url = URL(string: detectableURL) else { return }
            let data = try Data(contentsOf: url)
            guard let list = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                throw NSError(domain: "discord-presence", code: 1, userInfo: [NSLocalizedDescriptionKey: "detectable response is not a list"])
            }
            var compact: [String: [String: String]] = [:]
            for entry in list {
                guard let id = entry["id"] as? String else { continue }
                let name = entry["name"] as? String ?? ""
                guard let skus = entry["third_party_skus"] as? [[String: Any]] else { continue }
                for sku in skus {
                    guard (sku["distributor"] as? String)?.lowercased() == "steam" else { continue }
                    let steamID: String
                    if let value = sku["id"] as? String {
                        steamID = value
                    } else if let value = sku["id"] as? NSNumber {
                        steamID = value.stringValue
                    } else {
                        continue
                    }
                    if compact[steamID] == nil {
                        compact[steamID] = ["id": id, "name": name]
                    }
                }
            }
            guard !compact.isEmpty else {
                throw NSError(domain: "discord-presence", code: 2, userInfo: [NSLocalizedDescriptionKey: "detectable response has no Steam entries"])
            }
            let updated = Int(Date().timeIntervalSince1970)
            let document: [String: Any] = ["updated": updated, "steam": compact]
            let out = try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys])
            try out.write(to: URL(fileURLWithPath: cachePath), options: .atomic)
            var map: [String: GameMapping] = [:]
            for (steamID, entry) in compact {
                if let id = entry["id"], let name = entry["name"] {
                    map[steamID] = GameMapping(id: id, name: name)
                }
            }
            queue.async {
                self.steamMap = map
                self.mapUpdated = updated
                self.refreshScheduled = false
                self.log("map refreshed entries=\(map.count)")
                self.applyMapToGamesLocked()
                self.evaluateLocked()
            }
        } catch {
            log("map refresh failed: \(error.localizedDescription)")
            queue.asyncAfter(deadline: .now() + 1800) {
                self.refreshScheduled = false
                self.scheduleRefreshLocked()
            }
        }
    }
}

// MARK: - CLI

func supportArgument(_ args: [String]) -> String? {
    guard let index = args.firstIndex(of: "--support-dir"), index + 1 < args.count else { return nil }
    return args[index + 1]
}

func intArgument(_ args: [String], _ name: String) -> Int32? {
    guard let index = args.firstIndex(of: name), index + 1 < args.count else { return nil }
    return Int32(args[index + 1])
}

func stringArgument(_ args: [String], _ name: String) -> String? {
    guard let index = args.firstIndex(of: name), index + 1 < args.count else { return nil }
    return args[index + 1]
}

func requestDaemon(_ supportDir: String, request: [String: Any]) -> [String: Any]? {
    let socketPath = supportDir + "/discord-presence.sock"
    let deadline = monotonicMillis() + 5000
    var fd: Int32 = -1
    for _ in 0..<75 {
        fd = unixConnect(socketPath)
        if fd >= 0 { break }
        if monotonicMillis() >= deadline { break }
        usleep(20_000)
    }
    guard fd >= 0 else {
        FileHandle.standardError.write(Data("discord-presence: daemon socket \(socketPath) unavailable\n".utf8))
        return nil
    }
    defer { close(fd) }
    guard let data = try? JSONSerialization.data(withJSONObject: request) else { return nil }
    let line = String(decoding: data, as: UTF8.self)
    guard writeAll(fd, Data((line + "\n").utf8), deadline: deadline),
          let response = readLine(fd, deadline: deadline),
          let object = try? JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any]
    else {
        FileHandle.standardError.write(Data("discord-presence: daemon request failed or timed out\n".utf8))
        return nil
    }
    return object
}

let args = CommandLine.arguments
guard let supportDir = supportArgument(args) else {
    FileHandle.standardError.write(Data("usage: discord-presence --support-dir <dir> (--daemon | register --pid <pid> --appid <appid> [--name <name>] | unregister --pid <pid>)\n".utf8))
    exit(2)
}

signal(SIGPIPE, SIG_IGN)

if args.contains("--daemon") {
    let bundleID = stringArgument(args, "--frontmost-bundle-id")
    let bundlePath = stringArgument(args, "--frontmost-bundle-path")
    let override = (bundleID == nil && bundlePath == nil)
        ? nil : FrontmostOverride(bundleIdentifier: bundleID, bundlePath: bundlePath)
    let daemon = Daemon(supportDir: supportDir, frontmostOverride: override)
    daemon.run()
}

if args.contains("register") {
    guard let pid = intArgument(args, "--pid"), let appid = stringArgument(args, "--appid") else {
        FileHandle.standardError.write(Data("discord-presence: register needs --pid and --appid\n".utf8))
        exit(2)
    }
    let name = stringArgument(args, "--name") ?? ""
    guard let response = requestDaemon(supportDir, request: [
        "cmd": "register", "pid": pid, "appid": appid, "name": name,
    ]), let port = (response["port"] as? NSNumber)?.uint16Value,
        let token = response["token"] as? String else {
        exit(1)
    }
    print("\(port) \(token)")
    exit(0)
}

if args.contains("unregister") {
    guard let pid = intArgument(args, "--pid") else { exit(2) }
    _ = requestDaemon(supportDir, request: ["cmd": "unregister", "pid": pid])
    exit(0)
}

FileHandle.standardError.write(Data("discord-presence: unknown mode\n".utf8))
exit(2)
