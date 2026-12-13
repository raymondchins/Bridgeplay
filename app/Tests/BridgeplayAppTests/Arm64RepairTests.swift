import Foundation
import Testing

@testable import BridgeplayApp

struct Arm64RepairTests {
    private let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let fm = FileManager.default

    @Test func restoresOnlyPinnedOriginals() throws {
        defer { try? fm.removeItem(at: dir) }
        let release = FreeEngineArm64.current
        let source = SupportPaths.crossOverRoot(inBundle: FreeEngineArm64.bundle(engines: dir))
        let clone = dir.appending(path: "clone")
        let paths = release.files.keys.filter { $0.hasSuffix("/ntdll.dll") }.sorted()
        try #require(paths.count == 2)
        let pins = Dictionary(uniqueKeysWithValues: paths.map { ($0, Digest.sha256(of: Data($0.utf8))) })
        let fixture = Arm64Release(build: release.build, archive: "", sha256: "", bases: [],
                                   bundleName: release.bundleName, files: pins, runner: release.runner)
        func repair() throws -> [WineArch] {
            try RunnerPatcher.installNtdll(build: release.runner, root: clone, bridge: dir, arm64: fixture, engines: dir)
        }
        for path in paths {
            let file = source.appending(path: path)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(path.utf8).write(to: file)
        }
        let damaged = clone.appending(path: paths[0])
        try fm.createDirectory(at: damaged.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: damaged)
        #expect(try Set(repair()) == [.aarch64Windows, .i386Windows])
        for path in paths {
            #expect(Digest.sha256IfPresent(clone.appending(path: path)) == pins[path])
        }
        try Data().write(to: source.appending(path: paths[0]))
        #expect(try repair().isEmpty)
        try fm.removeItem(at: damaged)
        #expect(throws: StepFailure.self) { try repair() }
        #expect(!fm.fileExists(atPath: damaged.path))
    }

    @Test func failedExchangeKeepsInstalledEngine() throws {
        defer { try? fm.removeItem(at: dir) }
        let target = dir.appending(path: "engine")
        let staged = dir.appending(path: "staged")
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        try Data().write(to: target.appending(path: "old"))
        #expect(throws: POSIXError.self) { try FreeEngineArm64.publish(staged, to: target) }
        #expect(fm.fileExists(atPath: target.appending(path: "old").path))
        try fm.createDirectory(at: staged, withIntermediateDirectories: true)
        try Data().write(to: staged.appending(path: "new"))
        try FreeEngineArm64.publish(staged, to: target)
        #expect(fm.fileExists(atPath: target.appending(path: "new").path))
        #expect(fm.fileExists(atPath: staged.appending(path: "old").path))
    }

    @Test func absentCloneStillChecksActivityAndRemovesStaleRegistration() throws {
        defer { try? fm.removeItem(at: dir) }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let list = dir.appending(path: "tools")
        let release = FreeEngineArm64.current
        let tools = SupportedRunners.tools(for: [release.runner], fexAvailable: true, arm64Available: true)
        try CompatToolList.contents(tools).write(to: list, atomically: true, encoding: .utf8)
        func remove(_ build: String, busy: Bool) throws -> Bool {
            try RunnerInstaller.removeClone(forBuild: build, runners: dir.appending(path: "runners"),
                bridge: dir.appending(path: "bridge"), toolList: list, compatTools: dir.appending(path: "tools.d"),
                libraries: [], running: { _ in busy })
        }
        #expect(throws: StepFailure.self) { try remove("unknown", busy: false) }
        #expect(throws: StepFailure.self) { try remove(release.build, busy: true) }
        #expect(try remove(release.build, busy: false))
        #expect(try Data(contentsOf: list).isEmpty)
    }
}
