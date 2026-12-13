import Darwin
import Foundation

// A choice is Steam's per-game CompatToolMapping entry in config.vdf, which Steam rewrites when
// it quits: while it runs, the choice waits in a queue and is written once Steam is closed.

// Steam's platform lists from appinfo.vdf, read with the appinfo helper as
// scripts/np-test-game.sh reads them. A game with a native Mac version stays native: a tool
// mapped to it makes Steam swap the Windows depot in over the Mac install. So Run With is only
// for a game Steam lists for Windows and not for macOS, and for non-Steam shortcuts.
struct SteamPlatforms: Equatable, Sendable {
    var mac: Set<String> = []
    var windows: Set<String> = []

    static var appinfo: URL { SupportPaths.Steam.userData.appending(path: "appcache/appinfo.vdf") }

    static func parse(_ output: String) -> SteamPlatforms? {
        var lists: [Substring: Set<String>] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            guard let equals = line.firstIndex(of: "=") else { continue }
            lists[line[..<equals]] = Set(line[line.index(after: equals)...].split(separator: ",").map(String.init))
        }
        guard let mac = lists["mac"], let windows = lists["windows"] else { return nil }
        return SteamPlatforms(mac: mac, windows: windows)
    }

    // nil when the helper or Steam's app info can't be read.
    static func read(helper: URL = SupportPaths.appinfo, appinfo: URL = appinfo) -> SteamPlatforms? {
        guard let result = try? Shell.run(helper.path(percentEncoded: false), [appinfo.path(percentEncoded: false), "--platforms"],
                                          timeout: .seconds(30)),
              result.succeeded else { return nil }
        return parse(result.stdout)
    }

    // A non-Steam shortcut: its appid has the top bit set, and Steam has no app info for it.
    static func isShortcut(_ appID: String) -> Bool { UInt32(appID).map { $0 & 0x8000_0000 != 0 } ?? false }

    func windowsOnly(_ appID: String) -> Bool { windows.contains(appID) && !mac.contains(appID) }

    // Whether a tool may be set for the game; without the lists, only for a shortcut.
    static func allowsTool(_ appID: String, in platforms: SteamPlatforms?) -> Bool {
        isShortcut(appID) || platforms?.windowsOnly(appID) == true
    }
}

enum EngineSwitch {

    // The tool a game runs with: a queued choice, else its own entry, else Steam's default.
    static func currentTool(appID: String, config: String?, pending: [String: String?]) -> String? {
        if let queued = pending[appID] { return queued ?? config.flatMap { SteamDefaultTool.current(in: $0)?.name } }
        guard let config else { return nil }
        return (SteamDefaultTool.current(in: config, key: appID) ?? SteamDefaultTool.current(in: config))?.name
    }

    // Steam's own per-game choices carry priority 250.
    static let gamePriority = "250"

    // config.vdf with every queued choice written: a tool, or nil to drop the game's entry.
    static func applying(_ pending: [String: String?], to text: String) -> String? {
        var result = text
        for (appID, tool) in pending.sorted(by: { $0.key < $1.key }) {
            let mapping = tool.map { SteamDefaultTool.Mapping(name: $0, priority: gamePriority) }
            guard let next = SteamDefaultTool.replacingDefault(result, with: mapping, key: appID) else { return nil }
            result = next
        }
        return result
    }

    enum Outcome: Equatable { case applied, queued }

    static var queueFile: URL { SupportPaths.support.appending(path: "pending-game-tools.json") }

    // A queued choice: a tool, or nil to drop the game's entry. A written one stays until Steam
    // has rewritten config.vdf (`written`: the sha256 of the file the write left). A Steam that
    // started between the last check and the write still holds the old file and puts `before`,
    // the entry the write replaced, back when it quits; the choice is then written again.
    struct Pending: Equatable, Sendable {
        var tool: String?
        var before: String? = nil
        var written: String? = nil
    }

    static func entries(_ file: URL = queueFile) -> [String: Pending] {
        guard let data = try? Data(contentsOf: file),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return raw.reduce(into: [:]) { result, item in
            // Before `written`, a value was just the tool name (or null).
            guard let fields = item.value as? [String: Any] else {
                result[item.key] = Pending(tool: item.value as? String)
                return
            }
            result[item.key] = Pending(tool: fields["tool"] as? String, before: fields["before"] as? String,
                                       written: fields["written"] as? String)
        }
    }

    // Each game's queued tool, written or not.
    static func queued(_ file: URL = queueFile) -> [String: String?] {
        entries(file).mapValues(\.tool)
    }

    // Some choice is not in config.vdf yet.
    static func waits(_ pending: [String: Pending]) -> Bool {
        pending.values.contains { $0.written == nil }
    }

    private static func save(_ pending: [String: Pending], to file: URL) throws {
        if pending.isEmpty {
            try? FileManager.default.removeItem(at: file)
            return
        }
        let object = pending.mapValues { choice in
            ["tool": choice.tool as Any? ?? NSNull(), "before": choice.before as Any? ?? NSNull(),
             "written": choice.written as Any? ?? NSNull()]
        }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: file, options: .atomic)
    }

    // The app, its background agent and the command line each read and rewrite the queue: one at
    // a time, so no choice is lost to another's write.
    static func withQueueLock<T>(_ queue: URL, _ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: queue.deletingLastPathComponent(), withIntermediateDirectories: true)
        let path = queue.path(percentEncoded: false) + ".lock"
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else {
            throw StepFailure(step: SteamDefaultTool.step, detail: "Could not lock \(path): \(String(cString: strerror(errno))).")
        }
        defer { FileLock.release(fd) }
        while flock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else {
                throw StepFailure(step: SteamDefaultTool.step, detail: "Could not lock \(path): \(String(cString: strerror(errno))).")
            }
        }
        return try body()
    }

    static func enqueue(_ tool: String?, for appID: String, queue: URL = queueFile) throws {
        try withQueueLock(queue) {
            var pending = entries(queue)
            pending[appID] = Pending(tool: tool)
            try save(pending, to: queue)
        }
    }

    // Queues the choice, then writes the queue unless Steam runs for this account. The caller
    // holds the installation lock, as every config.vdf write does.
    @discardableResult
    static func choose(
        _ tool: String?, for appID: String, config: URL = SteamDefaultTool.config, queue: URL = queueFile,
        steamRunning: () -> Bool = { SteamBundle.mayBeRunningForThisUser },
        platforms: () -> SteamPlatforms? = { SteamPlatforms.read() }
    ) throws -> Outcome {
        try enqueue(tool, for: appID, queue: queue)
        try applyQueue(config: config, queue: queue, steamRunning: steamRunning, platforms: platforms)
        let left = entries(queue)[appID]
        return left == nil || left?.written != nil ? .applied : .queued
    }

    // Once Steam is closed: writes the queued choices, checks the written ones against what
    // Steam left in config.vdf, and keeps the queue until they are settled. A tool is written
    // for a Steam game only while Steam lists it for Windows and not macOS. Whether it wrote.
    @discardableResult
    static func applyQueue(
        config: URL = SteamDefaultTool.config, queue: URL = queueFile,
        steamRunning: () -> Bool = { SteamBundle.mayBeRunningForThisUser },
        platforms: () -> SteamPlatforms? = { SteamPlatforms.read() }
    ) throws -> Bool {
        try withQueueLock(queue) {
            let start = entries(queue)
            guard !start.isEmpty, !steamRunning() else { return false }
            let text = try String(contentsOf: config, encoding: .utf8)
            let stamp = Digest.sha256(of: Data(text.utf8))
            var pending = start
            var writes: [String: String?] = [:]
            var listed: SteamPlatforms??
            for (appID, choice) in start.sorted(by: { $0.key < $1.key }) {
                let now = SteamDefaultTool.current(in: text, key: appID)?.name
                if let written = choice.written {
                    // Steam has not rewritten the file since: wait.
                    guard written != stamp else { continue }
                    guard now == choice.before else {
                        pending[appID] = nil
                        continue
                    }
                }
                if now == choice.tool {
                    pending[appID] = nil
                    continue
                }
                if choice.tool != nil, !SteamPlatforms.isShortcut(appID) {
                    if listed == nil { listed = .some(platforms()) }
                    // Steam's app info can't be read: try again on the next check.
                    guard let known = listed ?? nil else { continue }
                    guard known.windowsOnly(appID) else {
                        AppLog.note("game tools: \(appID) is not Windows-only in Steam's app info, \(choice.tool ?? "") not written")
                        pending[appID] = nil
                        continue
                    }
                }
                writes[appID] = .some(choice.tool)
            }
            guard !writes.isEmpty else {
                if pending != start { try save(pending, to: queue) }
                return false
            }
            guard let result = applying(writes, to: text) else {
                throw StepFailure(step: SteamDefaultTool.step, detail: "config.vdf has no InstallConfigStore > Software > Valve > Steam section.")
            }
            // Atomic replacement still can't rule out Steam starting between the check and the
            // write; the choices stay queued until Steam has rewritten the file (Pending).
            guard !steamRunning() else {
                if pending != start { try save(pending, to: queue) }
                return false
            }
            try WriteRefused.catching(config) { try result.write(to: config, atomically: true, encoding: .utf8) }
            let left = Digest.sha256(of: Data(result.utf8))
            for (appID, choice) in pending where choice.written == stamp {
                pending[appID]?.written = left
            }
            for (appID, tool) in writes {
                pending[appID] = Pending(tool: tool, before: SteamDefaultTool.current(in: text, key: appID)?.name, written: left)
            }
            try save(pending, to: queue)
            AppLog.note("game tools: wrote \(writes.count) queued choice(s) to config.vdf")
            return true
        }
    }

    // For the Steam-closed checks: never throws, and skips while setup holds the lock. Whether it wrote.
    @discardableResult
    static func applyQueueIfSteamClosed() -> Bool {
        // Written choices wait for Steam to rewrite config.vdf, maybe for days: until then the
        // installation lock, which a setup starting now needs, is left alone.
        let pending = entries()
        let stamp = (try? Data(contentsOf: SteamDefaultTool.config)).map { Digest.sha256(of: $0) }
        guard pending.values.contains(where: { $0.written == nil || $0.written != stamp }),
              let lock = try? DeploymentContent.acquireInstallationLock() else { return false }
        defer { lock.release() }
        do { return try applyQueue() } catch {
            AppLog.note("game tools: queue not written: \(error.localizedDescription)")
            return false
        }
    }

    // Games whose choice, queued or written, names a tool among `tools`.
    static func games(using tools: Set<String>, config: String?, pending: [String: String?]) -> [String] {
        var ids = Set(pending.compactMap { $0.value.map { tools.contains($0) } == true ? $0.key : nil })
        let lines = (config ?? "").components(separatedBy: "\n")
        for (index, line) in lines.enumerated() {
            guard let (key, value, _) = BrandMigration.keyValue(line), key.lowercased() == "name", tools.contains(value),
                  index >= 2, let appID = BrandMigration.quotedKey(lines[index - 2]), appID != "0",
                  appID.allSatisfy(\.isNumber), pending[appID] == nil else { continue }
            ids.insert(appID)
        }
        return ids.sorted()
    }
}
