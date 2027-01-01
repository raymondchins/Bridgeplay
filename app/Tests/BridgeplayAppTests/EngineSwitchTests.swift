import Foundation
import Testing

@testable import BridgeplayApp

@Suite("Run With and the ARM64 engine cards")
struct EngineSwitchTests {

    static let config = """
    "InstallConfigStore"
    {
    \t"Software"
    \t{
    \t\t"Valve"
    \t\t{
    \t\t\t"Steam"
    \t\t\t{
    \t\t\t\t"CompatToolMapping"
    \t\t\t\t{
    \t\t\t\t\t"0"
    \t\t\t\t\t{
    \t\t\t\t\t\t"name"\t\t"bridgeplay-proton-winecx-11.17"
    \t\t\t\t\t\t"config"\t\t""
    \t\t\t\t\t\t"priority"\t\t"75"
    \t\t\t\t\t}
    \t\t\t\t}
    \t\t\t}
    \t\t}
    \t}
    }
    """

    private let winecx = InstalledTool(
        tool: CompatTool(name: "bridgeplay-proton-winecx-11.17", flavor: .rosetta, display: "WineCX 11.17 (msync, D3DMetal)"),
        build: "winecx-11.17")
    private let arm64 = InstalledTool(
        tool: CompatTool(name: FreeEngineArm64.toolName, flavor: .fex, display: "Bridgeplay ARM64 (FEX)"),
        build: FreeEngineArm64.current.build)

    private func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "np-switch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("ARM64 requires both the runner and its registered tool")
    func arm64Readiness() throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "tools")
        #expect(!CompatToolList.arm64Ready(tools: [arm64], file: file))
        try CompatToolList.contents([winecx, arm64]).write(to: file, atomically: true, encoding: .utf8)
        #expect(!CompatToolList.arm64Ready(tools: [winecx], file: file))
        #expect(CompatToolList.arm64Ready(tools: [arm64], file: file))
    }

    @Test("Game mappings allow fields before name and respect queued overrides")
    func reorderedMapping() {
        let config = """
        "CompatToolMapping"
        {
            "0"
            {
                "name" "old"
            }
            "374320"
            {
                "config" ""
                "priority" "250"
                "name" "old"
            }
        }
        "123"
        {
            "name" "old"
        }
        """
        #expect(EngineSwitch.games(using: ["old"], config: config, pending: [:]) == ["374320"])
        #expect(EngineSwitch.games(using: ["old"], config: config, pending: ["374320": nil, "42": "old"]) == ["42"])
    }

    @Test("Failure to remove a settled queue reaches the caller")
    func queueRemovalFailure() throws {
        let directory = try makeDirectory()
        let manager = FileManager.default
        defer {
            try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? manager.removeItem(at: directory)
        }
        let config = directory.appending(path: "config.vdf")
        let queue = directory.appending(path: "queue.json")
        try Self.config.write(to: config, atomically: true, encoding: .utf8)
        try EngineSwitch.enqueue(nil, for: "374320", queue: queue)
        try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        #expect(throws: CocoaError.self) {
            try EngineSwitch.applyQueue(config: config, queue: queue, steamRunning: { false })
        }
    }

    @Test("The maintainers' list gives the API, anti-cheat and the ARM64 gain")
    func parsesFacts() {
        let data = Data("""
        [{"appid": 1, "api": "D3D12", "anticheat": "none known"},
         {"appid": 2, "api": "D3D11", "anticheat": "Easy Anti-Cheat"},
         {"appid": 3, "api": "D3D11", "anticheat": "none known", "arm64_faster_pct": 23},
         {"appid": 4, "api": "D3D11", "anticheat": "VAC", "arm64_faster_pct": 0}]
        """.utf8)
        let facts = GameFacts.parse(data)
        #expect(facts["1"]?.needsDirectX12 == true)
        #expect(facts["2"]?.hasKernelAnticheat == true)
        #expect(facts["3"]?.arm64FasterPercent == 23)
        #expect(facts["4"]?.hasKernelAnticheat == false)
        #expect(facts["4"]?.arm64FasterPercent == nil)
    }

    @Test func mixedDirectXAllowsArm64() {
        for api in ["D3D11+D3D12", "dx12+dx11"] {
            var facts = GameFacts(api: api, arm64FasterPercent: 23)
            #expect(EngineSwitch.options(tools: [arm64], current: nil, facts: facts)[0].disabledReason == nil)
            #expect(EngineNudge.card(appID: "548430", lastEngine: winecx.build, verdict: .ok, facts: facts,
                                     engineInstalled: true, memory: .init()) == .tryArm64(percent: 23))
            facts.anticheat = "BattlEye"
            #expect(EngineSwitch.reason(arm64.name, facts: facts) == "Its anti-cheat doesn't run on Wine")
        }
    }

    @Test("Only the ARM64 item is disabled, and it says why")
    func options() {
        let dx12 = EngineSwitch.options(tools: [winecx, arm64], current: winecx.name, facts: GameFacts(api: "D3D12"))
        #expect(dx12.map(\.label) == ["WineCX 11.17 (msync, D3DMetal)", "ARM64 (Experimental)"])
        #expect(dx12.map(\.isCurrent) == [true, false])
        #expect(dx12[0].disabledReason == nil)
        #expect(dx12[1].disabledReason == "Needs DirectX 12, which the ARM64 engine doesn't have yet")

        let anticheat = EngineSwitch.options(tools: [winecx, arm64], current: nil,
                                             facts: GameFacts(api: "D3D11", anticheat: "BattlEye"))
        #expect(anticheat[1].disabledReason == "Its anti-cheat doesn't run on Wine")
        // Not on the list, or nothing in the way: it can be picked.
        #expect(EngineSwitch.options(tools: [arm64], current: nil, facts: nil)[0].disabledReason == nil)
        #expect(EngineSwitch.options(tools: [arm64], current: nil, facts: GameFacts(api: "D3D11", anticheat: "VAC"))[0]
            .disabledReason == nil)
    }

    // Steam's lists for the tests: 374320 and 500 Windows-only, 620 on both, 730 nowhere known.
    static let platforms = SteamPlatforms(mac: ["620"], windows: ["374320", "500", "620"])

    @Test func dropsRemovedWinecxAfterQuit() throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = dir.appending(path: "config.vdf")
        let queue = dir.appending(path: "pending.json")
        try Self.config.write(to: config, atomically: true, encoding: .utf8)
        let tool = "bridgeplay-proton-winecx-11.23"
        try EngineSwitch.enqueue(tool, for: "374320", queue: queue, winecxReady: { _ in true })
        #expect(try !EngineSwitch.applyQueue(config: config, queue: queue, winecxReady: { _ in false },
                                             steamRunning: { false }, platforms: { Self.platforms }))
        #expect(try String(contentsOf: config, encoding: .utf8) == Self.config)
        #expect(EngineSwitch.entries(queue).isEmpty)
    }

    @Test("While Steam runs a choice is queued and config.vdf stays as it was; once closed it is written")
    func queuesWhileSteamRuns() throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = dir.appending(path: "config.vdf")
        let queue = dir.appending(path: "pending.json")
        try Self.config.write(to: config, atomically: true, encoding: .utf8)
        let lists = { Self.platforms }

        let outcome = try EngineSwitch.choose("bridgeplay-proton-winecx-11.23", for: "374320", config: config, queue: queue, winecxReady: { _ in true },
                                              steamRunning: { true }, platforms: lists)
        #expect(outcome == .queued)
        #expect(try String(contentsOf: config, encoding: .utf8) == Self.config)
        #expect(EngineSwitch.queued(queue) == ["374320": .some("bridgeplay-proton-winecx-11.23")])
        #expect(EngineSwitch.waits(EngineSwitch.entries(queue)))
        #expect(EngineSwitch.currentTool(appID: "374320", config: Self.config, pending: EngineSwitch.queued(queue))
            == "bridgeplay-proton-winecx-11.23")
        #expect(try !EngineSwitch.applyQueue(config: config, queue: queue, winecxReady: { _ in true }, steamRunning: { true }, platforms: lists))

        #expect(try EngineSwitch.applyQueue(config: config, queue: queue, winecxReady: { _ in true }, steamRunning: { false }, platforms: lists))
        let written = try String(contentsOf: config, encoding: .utf8)
        #expect(SteamDefaultTool.current(in: written, key: "374320")
            == SteamDefaultTool.Mapping(name: "bridgeplay-proton-winecx-11.23", priority: "250"))
        #expect(SteamDefaultTool.current(in: written)?.name == "bridgeplay-proton-winecx-11.17")
        // Written, so nothing waits for Steam; kept until Steam has rewritten config.vdf.
        #expect(!EngineSwitch.waits(EngineSwitch.entries(queue)))
        #expect(EngineSwitch.entries(queue)["374320"]?.written == Digest.sha256(of: Data(written.utf8)))
        #expect(EngineSwitch.games(using: ["bridgeplay-proton-winecx-11.23"], config: written, pending: [:]) == ["374320"])

        // Clearing the choice gives the game Steam's default again.
        #expect(try EngineSwitch.choose(nil, for: "374320", config: config, queue: queue, steamRunning: { false },
                                        platforms: lists) == .applied)
        let cleared = try String(contentsOf: config, encoding: .utf8)
        #expect(SteamDefaultTool.current(in: cleared, key: "374320") == nil)
        #expect(EngineSwitch.currentTool(appID: "374320", config: cleared, pending: [:]) == "bridgeplay-proton-winecx-11.17")
    }

    @Test("Run With and pending tools agree on confirmed 32-bit Mac ports")
    func legacyMacTools() throws {
        let lists = try #require(SteamPlatforms.parse(
            "mac=620,1,2,3\nwindows=620,2,3\nmac64=2\nmac32=620,1,2\n"))
        #expect(SteamPlatforms.allowsTool("620", in: lists))
        for app in ["1", "2", "3"] { #expect(!SteamPlatforms.allowsTool(app, in: lists)) }

        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = dir.appending(path: "config.vdf")
        let queue = dir.appending(path: "pending.json")
        try Self.config.write(to: config, atomically: true, encoding: .utf8)
        let tool = "bridgeplay-proton-winecx-11.23"
        #expect(try EngineSwitch.choose(tool, for: "620", config: config, queue: queue,
                                        winecxReady: { _ in true }, steamRunning: { true }, platforms: { lists }) == .queued)
        #expect(try EngineSwitch.applyQueue(config: config, queue: queue, winecxReady: { _ in true },
                                             steamRunning: { false }, platforms: { lists }))
        let written = try String(contentsOf: config, encoding: .utf8)
        #expect(SteamDefaultTool.current(in: written, key: "620")?.name == tool)
    }

    @Test("A compatible or unverified Mac game stays native")
    func nativeMacGamesStayNative() throws {
        let lists = try #require(SteamPlatforms.parse("mac=620,1\nwindows=374320,500,620\n"))
        #expect(lists == SteamPlatforms(mac: ["620", "1"], windows: ["374320", "500", "620"]))
        #expect(SteamPlatforms.parse("appinfo: cannot parse") == nil)
        #expect(SteamPlatforms.parse("mac=\nwindows=\n") == SteamPlatforms())
        #expect(SteamPlatforms.allowsTool("374320", in: lists))
        #expect(!SteamPlatforms.allowsTool("620", in: lists))
        #expect(!SteamPlatforms.allowsTool("1", in: lists))
        #expect(!SteamPlatforms.allowsTool("730", in: lists))
        #expect(!SteamPlatforms.allowsTool("374320", in: nil))
        let shortcut = String(0x8000_0001 as UInt32)
        #expect(SteamPlatforms.allowsTool(shortcut, in: nil))

        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = dir.appending(path: "config.vdf")
        let queue = dir.appending(path: "pending.json")
        let mapped = try #require(SteamDefaultTool.replacingDefault(
            Self.config, with: SteamDefaultTool.Mapping(name: winecx.name, priority: "250"), key: "620"))
        try mapped.write(to: config, atomically: true, encoding: .utf8)
        #expect(try EngineSwitch.choose(arm64.name, for: "620", config: config, queue: queue,
                                        arm64Ready: { true }, steamRunning: { false }, platforms: { lists }) == .rejected)
        for appID in ["620", "730", "374320", shortcut] { try EngineSwitch.enqueue("bridgeplay-proton-winecx-11.23", for: appID, queue: queue, winecxReady: { _ in true }) }

        // Without Steam's lists only the shortcut is written; the others wait.
        #expect(try EngineSwitch.applyQueue(config: config, queue: queue, winecxReady: { _ in true }, steamRunning: { false }, platforms: { nil }))
        var text = try String(contentsOf: config, encoding: .utf8)
        #expect(SteamDefaultTool.current(in: text, key: shortcut)?.name == "bridgeplay-proton-winecx-11.23")
        #expect(SteamDefaultTool.current(in: text, key: "374320") == nil)
        #expect(Set(EngineSwitch.entries(queue).filter { $0.value.written == nil }.keys) == ["620", "730", "374320"])

        // With them: the Mac game and the unknown one are dropped and never written.
        #expect(try EngineSwitch.applyQueue(config: config, queue: queue, winecxReady: { _ in true }, steamRunning: { false }, platforms: { lists }))
        text = try String(contentsOf: config, encoding: .utf8)
        #expect(SteamDefaultTool.current(in: text, key: "374320")?.name == "bridgeplay-proton-winecx-11.23")
        #expect(SteamDefaultTool.current(in: text, key: "620")?.name == winecx.name)
        #expect(SteamDefaultTool.current(in: text, key: "730") == nil)
        #expect(Set(EngineSwitch.entries(queue).keys) == ["374320", shortcut])

        // Taking a tool away is always allowed: the Mac game gets Steam's own choice back.
        #expect(try EngineSwitch.choose(nil, for: "620", config: config, queue: queue, steamRunning: { false },
                                        platforms: { lists }) == .applied)
        #expect(SteamDefaultTool.current(in: try String(contentsOf: config, encoding: .utf8), key: "620") == nil)

        // The helper as scripts/np-test-game.sh runs it; missing or failing, nothing is known.
        let helper = dir.appending(path: "appinfo")
        try "#!/bin/sh\n[ \"$2\" = --platforms ] || exit 2\nprintf 'mac=620\\nwindows=374320,620\\n'\n"
            .write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path(percentEncoded: false))
        #expect(SteamPlatforms.read(helper: helper, appinfo: dir) == SteamPlatforms(mac: ["620"], windows: ["374320", "620"]))
        #expect(SteamPlatforms.read(helper: dir.appending(path: "absent"), appinfo: dir) == nil)
        try "#!/bin/sh\nexit 1\n".write(to: helper, atomically: true, encoding: .utf8)
        #expect(SteamPlatforms.read(helper: helper, appinfo: dir) == nil)
    }

    @Test("No choice is lost: enqueues from many threads all land, and a check writing the queue holds them off")
    func queueIsSerialized() throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = dir.appending(path: "config.vdf")
        let queue = dir.appending(path: "pending.json")
        try Self.config.write(to: config, atomically: true, encoding: .utf8)

        DispatchQueue.concurrentPerform(iterations: 40) { index in
            try? EngineSwitch.enqueue("bridgeplay-proton-winecx-11.23", for: String(1000 + index), queue: queue, winecxReady: { _ in true })
        }
        #expect(EngineSwitch.entries(queue).count == 40)

        // A choice made while a check writes the queue waits for it, then is kept.
        let added = DispatchSemaphore(value: 0)
        var seenDuring: EngineSwitch.Pending?
        var calls = 0
        let lists = SteamPlatforms(windows: Set((0..<40).map { String(1000 + $0) } + ["777"]))
        #expect(try EngineSwitch.applyQueue(config: config, queue: queue, winecxReady: { _ in true }, steamRunning: {
            calls += 1
            if calls == 1 {
                Thread.detachNewThread {
                    try? EngineSwitch.enqueue("bridgeplay-proton-winecx-11.23", for: "777", queue: queue, winecxReady: { _ in true })
                    added.signal()
                }
                Thread.sleep(forTimeInterval: 0.3)
                seenDuring = EngineSwitch.entries(queue)["777"]
            }
            return false
        }, platforms: { lists }))
        added.wait()
        #expect(seenDuring == nil)
        let after = EngineSwitch.entries(queue)
        #expect(after["777"] == EngineSwitch.Pending(tool: "bridgeplay-proton-winecx-11.23"))
        #expect(after.filter { $0.value.written != nil }.count == 40)
    }

    @Test("A choice stays until Steam has rewritten config.vdf, and is written again if Steam put the old entry back")
    func survivesSteamRestartRace() throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = dir.appending(path: "config.vdf")
        let queue = dir.appending(path: "pending.json")
        try Self.config.write(to: config, atomically: true, encoding: .utf8)
        let lists = { Self.platforms }
        func apply() throws -> Bool {
            try EngineSwitch.applyQueue(config: config, queue: queue, winecxReady: { _ in true }, steamRunning: { false }, platforms: lists)
        }
        func mapping(_ appID: String) throws -> String? {
            SteamDefaultTool.current(in: try String(contentsOf: config, encoding: .utf8), key: appID)?.name
        }

        #expect(try EngineSwitch.choose("bridgeplay-proton-winecx-11.23", for: "374320", config: config, queue: queue, winecxReady: { _ in true },
                                        steamRunning: { false }, platforms: lists) == .applied)
        // Nothing has rewritten the file yet: the choice waits, and nothing is written.
        #expect(try !apply())
        #expect(EngineSwitch.entries(queue)["374320"]?.before == nil)

        // A Steam that loaded the old file quits and writes it back.
        try Self.config.write(to: config, atomically: true, encoding: .utf8)
        #expect(try apply())
        #expect(try mapping("374320") == "bridgeplay-proton-winecx-11.23")
        #expect(EngineSwitch.entries(queue)["374320"] != nil)

        // A Steam started after the write quits with the choice in place: settled.
        try (String(contentsOf: config, encoding: .utf8) + "\n").write(to: config, atomically: true, encoding: .utf8)
        #expect(try !apply())
        #expect(EngineSwitch.entries(queue).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: queue.path(percentEncoded: false)))

        // A tool picked in Steam since the write wins: the choice is dropped, not written over it.
        #expect(try EngineSwitch.choose("bridgeplay-proton-winecx-11.23", for: "500", config: config, queue: queue, winecxReady: { _ in true },
                                        steamRunning: { false }, platforms: lists) == .applied)
        let picked = try #require(SteamDefaultTool.replacingDefault(
            String(contentsOf: config, encoding: .utf8), with: SteamDefaultTool.Mapping(name: winecx.name, priority: "250"), key: "500"))
        try picked.write(to: config, atomically: true, encoding: .utf8)
        #expect(try !apply())
        #expect(try mapping("500") == winecx.name)
        #expect(EngineSwitch.entries(queue).isEmpty)

        // Steam may explicitly select the same tool that preceded the queued switch.
        try EngineSwitch.choose(arm64.name, for: "500", config: config, queue: queue,
                                arm64Ready: { true }, steamRunning: { false }, platforms: lists)
        try picked.write(to: config, atomically: true, encoding: .utf8)
        #expect(try !apply())
        #expect(try mapping("500") == winecx.name)
        #expect(EngineSwitch.entries(queue).isEmpty)

        // A replay must recheck platform support if the game now has a native version.
        try Self.config.write(to: config, atomically: true, encoding: .utf8)
        try EngineSwitch.choose(winecx.name, for: "374320", config: config, queue: queue, winecxReady: { _ in true },
                                steamRunning: { false }, platforms: lists)
        try Self.config.write(to: config, atomically: true, encoding: .utf8)
        #expect(try !EngineSwitch.applyQueue(config: config, queue: queue, winecxReady: { _ in true }, steamRunning: { false },
                                             platforms: { SteamPlatforms(mac: ["374320"], windows: ["374320"]) }))
        #expect(try mapping("374320") == nil)
        #expect(EngineSwitch.entries(queue).isEmpty)

        // A queue from before `written` reads as choices not yet written.
        try Data(#"{"374320": "bridgeplay-proton-winecx-11.23", "1": null}"#.utf8).write(to: queue)
        #expect(EngineSwitch.entries(queue) == ["374320": EngineSwitch.Pending(tool: "bridgeplay-proton-winecx-11.23"),
                                                "1": EngineSwitch.Pending(tool: nil)])
    }

    @Test("The suggestion shows after a WineCX session and never again once answered")
    func nudgeShowsOnce() {
        let facts = GameFacts(api: "D3D11", anticheat: "none known", arm64FasterPercent: 30)
        var memory = EngineNudge.Memory()
        func card(engine: String = "winecx-11.17", verdict: LaunchVerdict = .ok, installed: Bool = true) -> EngineNudge? {
            EngineNudge.card(appID: "1", lastEngine: engine, verdict: verdict, facts: facts,
                             engineInstalled: installed, memory: memory)
        }
        #expect(card() == .tryArm64(percent: 30))
        #expect(card(installed: false) == .getEngine(percent: 30))
        #expect(card(verdict: .crashed) == nil)
        #expect(card(verdict: .untracked) == nil)
        #expect(card(verdict: .stoppedFromSteam) == nil)
        #expect(card(engine: "27.0.0.41303-fex") == nil)
        #expect(EngineNudge.card(appID: "1", lastEngine: "winecx-11.17", verdict: .ok,
                                 facts: GameFacts(api: "D3D12", arm64FasterPercent: 30),
                                 engineInstalled: true, memory: memory) == nil)
        memory.answered.insert("1")
        #expect(card() == nil)
        #expect(card(installed: false) == nil)
    }

    @Test("Switch Back needs an installed runner and tool folder")
    func recoveryTool() throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = "bridgeplay-proton-winecx-11.23"
        let both = [old, winecx.name]
        #expect(EngineNudge.recoveryTool(previous: old, installed: both, compatTools: dir) == nil)
        try FileManager.default.createDirectory(at: dir.appending(path: winecx.name), withIntermediateDirectories: true)
        #expect(EngineNudge.recoveryTool(previous: old, installed: both, compatTools: dir) == winecx.name)
        try FileManager.default.createDirectory(at: dir.appending(path: old), withIntermediateDirectories: true)
        #expect(EngineNudge.recoveryTool(previous: old, installed: [winecx.name], compatTools: dir) == winecx.name)
        #expect(EngineNudge.recoveryTool(previous: old, installed: both, compatTools: dir) == old)
    }

    @Test("A failed first launch on ARM64 offers the way back until a launch there works")
    func switchBack() {
        let arm = FreeEngineArm64.current.build
        var memory = EngineNudge.Memory()
        #expect(EngineNudge.card(appID: "1", lastEngine: arm, verdict: .crashed, facts: nil,
                                 engineInstalled: true, memory: memory) == nil)
        memory.switched["1"] = "bridgeplay-proton-winecx-11.17"
        #expect(EngineNudge.card(appID: "1", lastEngine: arm, verdict: .crashed, facts: nil,
                                 engineInstalled: true, memory: memory) == .switchBack)
        #expect(EngineNudge.card(appID: "1", lastEngine: arm, verdict: .ok, facts: nil,
                                 engineInstalled: true, memory: memory) == nil)
        #expect(EngineNudge.settled(memory, appID: "1", lastEngine: arm, verdict: .crashed) == memory)
        #expect(EngineNudge.settled(memory, appID: "1", lastEngine: arm, verdict: .untracked) == memory)
        #expect(EngineNudge.settled(memory, appID: "1", lastEngine: arm, verdict: .stoppedFromSteam) == memory)
        #expect(EngineNudge.settled(memory, appID: "1", lastEngine: arm, verdict: .ok).switched.isEmpty)
    }
}
