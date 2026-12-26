import Darwin
import Foundation

// Choosing a game's compatibility tool from the Games page ("Run With"), and the cards that
// suggest the ARM64 engine or offer the way back (docs/WINECX.md, "Bridgeplay ARM64 engine").
// A choice is Steam's per-game CompatToolMapping entry in config.vdf, which Steam rewrites when
// it quits: while it runs, the choice waits in a queue and is written once Steam is closed.

// What the maintainers' list (compat/games.json, cached by VerifiedGames) says about a game.
struct GameFacts: Equatable, Sendable {
    var api: String? = nil
    var anticheat: String? = nil
    // "arm64_faster_pct": how much faster the game ran on the ARM64 engine than on WineCX.
    var arm64FasterPercent: Int? = nil

    static func load(from file: URL = VerifiedGames.cache) -> [String: GameFacts] {
        (try? Data(contentsOf: file)).map(parse) ?? [:]
    }

    static func parse(_ data: Data) -> [String: GameFacts] {
        guard let games = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [:] }
        var facts: [String: GameFacts] = [:]
        for game in games {
            guard let appID = (game["appid"] as? Int).map(String.init) ?? game["appid"] as? String else { continue }
            let faster = (game["arm64_faster_pct"] as? Int).flatMap { (1...999).contains($0) ? $0 : nil }
            facts[appID] = GameFacts(api: game["api"] as? String, anticheat: game["anticheat"] as? String,
                                     arm64FasterPercent: faster)
        }
        return facts
    }

    // Kernel-level anti-cheat (CompatVerdicts ids); VAC and Denuvo's DRM run under Wine.
    static let kernelAnticheat: Set<String> = ["eac", "battleye", "ricochet", "vanguard", "ace", "xigncode3",
                                               "nprotect", "javelin"]

    var needsDirectX12: Bool {
        guard let api = api?.uppercased(), !api.contains("D3D11"), !api.contains("DX11") else { return false }
        return api.contains("D3D12") || api.contains("DX12")
    }

    var hasKernelAnticheat: Bool {
        (anticheat ?? "").split(separator: ",").compactMap { CompatVerdicts.anticheatID(String($0)) }
            .contains(where: Self.kernelAnticheat.contains)
    }
}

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

    struct Option: Equatable, Identifiable {
        let tool: InstalledTool
        let label: String
        let isCurrent: Bool
        // Why the tool can't run this game; nil when it can.
        let disabledReason: String?
        var id: String { tool.name }
    }

    static func isArm64(_ tool: String) -> Bool { FreeEngineArm64.toolNames.contains(tool) }

    static func reason(_ tool: String, facts: GameFacts?) -> String? {
        guard isArm64(tool), let facts else { return nil }
        if facts.needsDirectX12 { return String(localized: "Needs DirectX 12, which the ARM64 engine doesn't have yet") }
        if facts.hasKernelAnticheat { return String(localized: "Its anti-cheat doesn't run on Wine") }
        return nil
    }

    // The "Run With" items: every installed tool, the ARM64 one under its short name.
    static func options(tools: [InstalledTool], current: String?, facts: GameFacts?) -> [Option] {
        tools.map { tool in
            Option(tool: tool,
                   label: isArm64(tool.name) ? String(localized: "ARM64 (Experimental)") : tool.display,
                   isCurrent: tool.name == current,
                   disabledReason: reason(tool.name, facts: facts))
        }
    }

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

    enum Outcome: Equatable { case applied, queued, rejected }

    static var queueFile: URL { SupportPaths.support.appending(path: "pending-game-tools.json") }

    // A queued choice: a tool, or nil to drop the game's entry. A written one stays until Steam
    // has rewritten config.vdf (`written`: the sha256 of the file the write left). A Steam that
    // started during the write may restore an absent entry. Retry that case only, since
    // a restored explicit tool can also be the user's new selection in Steam.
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
            do { try FileManager.default.removeItem(at: file) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { return }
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
            throw StepFailure(step: SteamDefaultTool.step, detail: String(localized: "Could not lock \(path): \(String(cString: strerror(errno)))."))
        }
        defer { FileLock.release(fd) }
        while flock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else {
                throw StepFailure(step: SteamDefaultTool.step, detail: String(localized: "Could not lock \(path): \(String(cString: strerror(errno)))."))
            }
        }
        return try body()
    }

    static func installedArm64Ready() -> Bool {
        availableTools().contains { $0.name == FreeEngineArm64.toolName }
    }

    static func availableTools(runners: URL = SupportPaths.runners, file: URL = SupportPaths.toolList) -> [InstalledTool] {
        let tools = CompatToolList.installed(runners: runners, file: file)
        if CompatToolList.arm64Ready(tools: tools, file: file), FreeEngineArm64.runnerIsCurrent(in: runners) { return tools }
        return tools.filter { !isArm64($0.name) }
    }

    static func installedWinecxReady(_ name: String) -> Bool {
        SteamDefaultTool.explicitWinecxTool(name, installed: CompatToolList.installed().map(\.name)) != nil
    }

    private static func missingWinecx(_ tool: String?, ready: (String) -> Bool) -> Bool {
        guard let tool, SteamDefaultTool.winecxTools.contains(tool) || FreeEngineWinecx.candidateToolNames.contains(tool)
        else { return false }
        return !ready(tool)
    }

    static func enqueue(
        _ tool: String?, for appID: String, queue: URL = queueFile,
        winecxReady: (String) -> Bool = installedWinecxReady,
        arm64Ready: () -> Bool = installedArm64Ready
    ) throws {
        try withQueueLock(queue) {
            // Removal holds this same lock until the runner is gone.
            if missingWinecx(tool, ready: winecxReady) {
                throw StepFailure(step: SteamDefaultTool.step, detail: String(localized: "Set up the WineCX engine first."))
            }
            if tool == FreeEngineArm64.toolName, !arm64Ready() {
                throw StepFailure(step: SteamDefaultTool.step, detail: String(localized: "The ARM64 engine is not set up. Get it, then try again."))
            }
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
        winecxReady: (String) -> Bool = installedWinecxReady,
        arm64Ready: () -> Bool = installedArm64Ready,
        steamRunning: () -> Bool = { SteamBundle.mayBeRunningForThisUser },
        platforms: () -> SteamPlatforms? = { SteamPlatforms.read() }
    ) throws -> Outcome {
        try enqueue(tool, for: appID, queue: queue, winecxReady: winecxReady, arm64Ready: arm64Ready)
        try applyQueue(config: config, queue: queue, winecxReady: winecxReady, steamRunning: steamRunning, platforms: platforms)
        if let left = entries(queue)[appID], left.tool == tool, left.written == nil { return .queued }
        let text = try String(contentsOf: config, encoding: .utf8)
        return SteamDefaultTool.current(in: text, key: appID)?.name == tool ? .applied : .rejected
    }

    // Once Steam is closed: writes the queued choices, checks the written ones against what
    // Steam left in config.vdf, and keeps the queue until they are settled. A tool is written
    // for a Steam game only while Steam lists it for Windows and not macOS. Whether it wrote.
    @discardableResult
    static func applyQueue(
        config: URL = SteamDefaultTool.config, queue: URL = queueFile,
        winecxReady: (String) -> Bool = installedWinecxReady,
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
                    guard now == nil, choice.before == nil else {
                        pending[appID] = nil
                        continue
                    }
                }
                if now == choice.tool || missingWinecx(choice.tool, ready: winecxReady) {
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
                throw StepFailure(step: SteamDefaultTool.step, detail: SteamDefaultTool.missingSection)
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
        guard let header = lines.firstIndex(where: { BrandMigration.quotedKey($0)?.lowercased() == "compattoolmapping" }),
              header + 1 < lines.count, lines[header + 1].trimmingCharacters(in: .whitespaces) == "{"
        else { return ids.sorted() }
        var depth = 1
        var game: String?
        for line in lines[(header + 2)...] {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "{" { depth += 1; continue }
            if trimmed == "}" {
                depth -= 1
                if depth == 0 { break }
                continue
            }
            if depth == 1 { game = BrandMigration.quotedKey(line) }
            guard depth == 2, let appID = game, appID != "0", UInt32(appID) != nil, pending[appID] == nil,
                  let (key, value, _) = BrandMigration.keyValue(line), key.lowercased() == "name", tools.contains(value)
            else { continue }
            ids.insert(appID)
        }
        return ids.sorted()
    }
}

// What the Last Launch section shows about the ARM64 engine for one game, at most one card.
enum EngineNudge: Equatable {
    case tryArm64(percent: Int)
    case getEngine(percent: Int)
    case switchBack

    // Per-game memory, in UserDefaults: games whose suggestion was answered, and games switched
    // to ARM64 from Bridgeplay (with the tool they had before) not yet launched there.
    struct Memory: Codable, Equatable {
        var answered: Set<String> = []
        var switched: [String: String] = [:]
        var switchedAt: [String: Date]?
        var confirmed: Set<String> = []

        // LastLaunch.scan returns newest first, including duplicate games across libraries.
        func relevantLaunches(_ launches: [LastLaunch]) -> [LastLaunch] {
            var seen = Set<String>()
            return launches.filter { launch in
                let id = launch.prefix.appID
                return seen.insert(id).inserted && launch.ended > (switchedAt?[id] ?? .distantPast)
            }
        }
    }

    static let key = "arm64EngineMemory"

    static func recoveryTool(previous: String?, installed: [String], compatTools: URL = SupportPaths.Steam.compatTools) -> String? {
        let choices = [previous].compactMap { $0 }.filter { !EngineSwitch.isArm64($0) } + SteamDefaultTool.winecxTools
        return SteamDefaultTool.winecxTool(choices, installed: installed, compatTools: compatTools)
    }

    static func memory(_ defaults: UserDefaults = .standard) -> Memory {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Memory.self, from: $0) } ?? Memory()
    }

    static func save(_ memory: Memory, _ defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(memory) { defaults.set(data, forKey: key) }
    }

    // The card for a game's last launch: the way back after a failed first ARM64 launch, or the
    // suggestion after a session on WineCX when the list says ARM64 is faster, once per game.
    static func card(appID: String, lastEngine: String?, verdict: LaunchVerdict, facts: GameFacts?,
                     engineInstalled: Bool, memory: Memory) -> EngineNudge? {
        if let lastEngine, FreeEngineArm64.release(build: lastEngine) != nil {
            return verdict.failed && memory.switched[appID] != nil ? .switchBack : nil
        }
        guard let lastEngine, FreeEngine.family(ofBuild: lastEngine) == FreeEngine.families["winecx"],
              verdict == .ok, !memory.answered.contains(appID),
              let percent = facts?.arm64FasterPercent, EngineSwitch.reason(FreeEngineArm64.toolName, facts: facts) == nil
        else { return nil }
        return engineInstalled ? .tryArm64(percent: percent) : .getEngine(percent: percent)
    }

    // A launch on ARM64 that worked ends the first-launch watch.
    static func settled(_ memory: Memory, appID: String, lastEngine: String?, verdict: LaunchVerdict) -> Memory {
        guard verdict == .ok, let lastEngine, FreeEngineArm64.release(build: lastEngine) != nil else { return memory }
        var next = memory
        next.switched[appID] = nil
        next.switchedAt?[appID] = nil
        return next
    }

    @MainActor
    static func settle(_ launches: [LastLaunch], defaults: UserDefaults = .standard) {
        let before = memory(defaults)
        var next = before
        for launch in launches where launch.verdict == .ok {
            let id = launch.prefix.appID
            guard next.switched[id] != nil, launch.ended > (next.switchedAt?[id] ?? .distantPast) else { continue }
            next = settled(next, appID: id, lastEngine: launch.engine, verdict: launch.verdict)
        }
        if next != before { save(next, defaults) }
    }
}
