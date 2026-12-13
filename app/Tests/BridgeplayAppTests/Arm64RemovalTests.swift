import Foundation
import Testing

@testable import BridgeplayApp

struct Arm64RemovalTests {
    @Test func checksActiveAndQueuedChoicesBeforeDeleting() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let config = folder.appending(path: "config.vdf")
        let queue = folder.appending(path: "queue.json")
        let release = FreeEngineArm64.current
        let tool = try #require(release.runner.tools.first?.name)
        var removed = false
        func attempt() throws -> Bool {
            try SystemStatus.withUnusedArm64Engine(release, config: config, queue: queue) {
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
        #expect(throws: StepFailure.self) { try attempt() }
        try EngineSwitchTests.config.write(to: config, atomically: true, encoding: .utf8)
        try EngineSwitch.enqueue(tool, for: "42", queue: queue, arm64Ready: { !removed })
        #expect(throws: StepFailure.self) { try attempt() }
        try Data("{".utf8).write(to: queue)
        #expect(throws: (any Error).self) { try attempt() }
        #expect(!removed)
        try FileManager.default.removeItem(at: queue)
        #expect(try attempt())
        #expect(removed)
        #expect(throws: StepFailure.self) {
            try EngineSwitch.enqueue(tool, for: "42", queue: queue) {
                let fd = open(queue.path + ".lock", O_RDWR)
                defer { if fd >= 0 { close(fd) } }
                #expect(fd >= 0)
                #expect(flock(fd, LOCK_EX | LOCK_NB) == -1)
                #expect(errno == EWOULDBLOCK)
                return !removed
            }
        }
        #expect(EngineSwitch.entries(queue).isEmpty)
    }
}
