import Foundation
import Testing

@testable import BridgeplayApp

struct Arm64RemovalTests {
    @Test func keepsStandardFallbackForArm64Default() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let standard = FreeEngineWinecx.current.build
        let previous = try #require(FreeEngineWinecx.previous.runner.tools.first?.name)
        let candidate = try #require(FreeEngineWinecx.candidates.first)
        let installed = SteamDefaultTool.winecxTools + FreeEngineWinecx.candidateToolNames
        func blocked(_ build: String) -> Bool {
            SystemStatus.removalBlock(build, defaultTool: FreeEngineArm64.toolName,
                                      installed: installed, compatTools: folder, runners: folder) != nil
        }
        for tool in installed where tool != previous {
            try FileManager.default.createDirectory(at: folder.appending(path: tool), withIntermediateDirectories: true)
        }
        #expect(blocked(standard))
        #expect(!blocked(candidate.build))
        let tool = folder.appending(path: previous)
        try FileManager.default.createDirectory(at: tool, withIntermediateDirectories: true)
        let run = tool.appending(path: "run")
        try Data().write(to: run)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: run.path)
        #expect(blocked(standard))
        let root = SupportPaths.clonedRoot(forBuild: FreeEngineWinecx.previous.build, runners: folder)
        try FileManager.default.createDirectory(at: root.appending(path: "lib/wine/x86_64-unix"), withIntermediateDirectories: true)
        #expect(!blocked(standard))
    }

    @Test(arguments: [FreeEngineArm64.current.runner, FreeEngineWinecx.v1123.runner])
    func checksActiveAndQueuedChoicesBeforeDeleting(_ runner: RunnerBuild) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let config = folder.appending(path: "config.vdf")
        let queue = folder.appending(path: "queue.json")
        let tool = try #require(runner.tools.first?.name)
        var removed = false
        var installed = true
        func attempt() throws -> Bool {
            try SystemStatus.withUnusedEngine(runner, config: config, queue: queue, installedTitle: { installed ? "Game \($0)" : nil }) {
                removed = true
                return true
            }
        }

        #expect(throws: (any Error).self) { try attempt() }
        let active = try #require(SteamDefaultTool.updated(EngineSwitchTests.config, tool: tool))
        try active.write(to: config, atomically: true, encoding: .utf8)
        #expect(throws: StepFailure.self) { try attempt() }
        try active.replacingOccurrences(of: "\t", with: "  ").write(to: config, atomically: true, encoding: .utf8)
        #expect(throws: StepFailure.self) { try attempt() }
        let game = try #require(SteamDefaultTool.replacingDefault(EngineSwitchTests.config, with: .init(name: tool), key: "42"))
        try game.write(to: config, atomically: true, encoding: .utf8)
        try EngineSwitch.enqueue(nil, for: "42", queue: queue)
        #expect { try attempt() } throws: { ($0 as? StepFailure)?.localizedDescription.contains("Game 42") == true }
        installed = false
        #expect(try attempt())
        installed = true
        removed = false
        try EngineSwitchTests.config.write(to: config, atomically: true, encoding: .utf8)
        try EngineSwitch.enqueue(tool, for: "42", queue: queue, winecxReady: { _ in !removed }, arm64Ready: { !removed })
        #expect(throws: StepFailure.self) { try attempt() }
        #expect(try EngineSwitch.applyQueue(config: config, queue: queue, winecxReady: { _ in true },
                                            steamRunning: { false }, platforms: { SteamPlatforms(windows: ["42"]) }))
        try EngineSwitchTests.config.write(to: config, atomically: true, encoding: .utf8)
        #expect(throws: StepFailure.self) { try attempt() }
        try Data("{".utf8).write(to: queue)
        #expect(throws: (any Error).self) { try attempt() }
        #expect(!removed)
        try FileManager.default.removeItem(at: queue)
        #expect(try attempt())
        #expect(removed)
        func ready() -> Bool {
            let fd = open(queue.path + ".lock", O_RDWR)
            defer { if fd >= 0 { close(fd) } }
            #expect(fd >= 0)
            #expect(flock(fd, LOCK_EX | LOCK_NB) == -1)
            #expect(errno == EWOULDBLOCK)
            return !removed
        }
        #expect(throws: StepFailure.self) {
            try EngineSwitch.enqueue(tool, for: "42", queue: queue, winecxReady: { _ in ready() }, arm64Ready: ready)
        }
        #expect(EngineSwitch.entries(queue).isEmpty)
    }
}
