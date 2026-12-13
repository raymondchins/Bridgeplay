import Foundation
import Testing

@testable import BridgeplayApp

struct ExplicitWinecxTests {
    private let candidate = "bridgeplay-proton-winecx-11.23"
    private let recommended = "bridgeplay-proton-winecx-11.17"
    private let older = "bridgeplay-proton-winecx"

    @Test func confirmationRetainsTheSelectedBuild() {
        let selected = DefaultEngineChoice.winecx("winecx-11.23")
        #expect(selected.experimentalWine)
        #expect(selected.release?.runner.tools.first?.name == candidate)
        #expect(!DefaultEngineChoice.winecx("winecx-11.17").experimentalWine)
        #expect(DefaultEngineChoice.winecx("missing").release == nil)
        #expect(DefaultEngineChoice.arm64.release == nil)
    }

    @Test func exactInstalledReleaseOnly() throws {
        let dir = try scratchDirectory("explicit-winecx")
        defer { try? FileManager.default.removeItem(at: dir) }
        let installed = [candidate, recommended, older]
        func choice(_ name: String, from tools: [String]) -> String? {
            SteamDefaultTool.explicitWinecxTool(name, installed: tools, compatTools: dir)
        }
        for name in [recommended, older, candidate] {
            let folder = dir.appending(path: name)
            #expect(choice(name, from: installed) == nil)
            try Data().write(to: folder)
            #expect(choice(name, from: installed) == nil)
            try FileManager.default.removeItem(at: folder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            #expect(choice(name, from: installed.filter { $0 != name }) == nil)
            #expect(choice(name, from: installed) == name)
        }
        for name in [FreeEngineArm64.toolName, "bridgeplay-proton-winecx-11.99"] {
            try FileManager.default.createDirectory(at: dir.appending(path: name), withIntermediateDirectories: false)
            #expect(choice(name, from: installed + [name]) == nil)
        }
        #expect(SteamDefaultTool.winecxTool(installed: installed, compatTools: dir) == recommended)
        #expect(SteamDefaultTool.winecxTool(installed: [candidate], compatTools: dir) == nil)
    }

    @Test func refreshPreservesExplicitDefaultAndGameOverrides() throws {
        let dir = try scratchDirectory("explicit-winecx-refresh")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "config.vdf")
        let backup = dir.appending(path: "backup.json")
        let installed = [candidate, recommended, older]
        for name in installed {
            try FileManager.default.createDirectory(at: dir.appending(path: name), withIntermediateDirectories: false)
        }
        let text = try #require(EngineSwitch.applying(["10": older, "20": candidate], to: "\"CompatToolMapping\"\n{\n}\n"))
        try text.write(to: file, atomically: true, encoding: .utf8)
        let selected = try #require(SteamDefaultTool.explicitWinecxTool(candidate, installed: installed, compatTools: dir))
        try SteamDefaultTool.set(selected, in: file, backup: backup, explicitChoice: true) { false }
        #expect(try SteamDefaultTool.followSuccessors(
            installed: installed, in: file, compatTools: dir, steamRunning: { false }) == .unchanged)
        #expect(try SteamDefaultTool.followRemovedArm64(
            installed: installed, in: file, backup: backup, compatTools: dir, steamRunning: { false }) == .unchanged)
        #expect(try SteamDefaultTool.followCurrentWinecx(
            current: FreeEngineWinecx.currentTool, older: FreeEngineWinecx.olderTools,
            previous: FreeEngineWinecx.previousTool, installed: installed, in: file,
            backup: backup, compatTools: dir, steamRunning: { false }) == .unchanged)
        let refreshed = try String(contentsOf: file, encoding: .utf8)
        #expect(SteamDefaultTool.current(in: refreshed)?.name == candidate)
        #expect(SteamDefaultTool.current(in: refreshed, key: "10")?.name == older)
        #expect(SteamDefaultTool.current(in: refreshed, key: "20")?.name == candidate)
        #expect(EngineSwitch.currentTool(appID: "30", config: refreshed, pending: [:]) == candidate)
        let future = "bridgeplay-proton-winecx-11.25"
        try FileManager.default.createDirectory(at: dir.appending(path: future), withIntermediateDirectories: false)
        #expect(try SteamDefaultTool.followCurrentWinecx(
            current: future, older: [candidate], previous: candidate, installed: installed + [future],
            in: file, backup: backup, compatTools: dir, steamRunning: { false }) == .unchanged)
    }

    @Test func manualChoiceSurvivesRefreshWhileSetupAndLegacyDefaultsUpgrade() throws {
        let dir = try scratchDirectory("explicit-winecx-older")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "config.vdf")
        let backup = dir.appending(path: "backup.json")
        for name in [older, recommended] {
            try FileManager.default.createDirectory(at: dir.appending(path: name), withIntermediateDirectories: false)
        }
        func refresh() throws -> SteamDefaultTool.FollowResult {
            try SteamDefaultTool.followCurrentWinecx(
                current: recommended, older: [older], previous: older, installed: [older, recommended],
                in: file, backup: backup, compatTools: dir, steamRunning: { false })
        }
        let original = try #require(SteamDefaultTool.updated("\"CompatToolMapping\"\n{\n}\n", tool: "GE-Proton"))
        try original.write(to: file, atomically: true, encoding: .utf8)
        try SteamDefaultTool.set(recommended, in: file, backup: backup) { false }
        let before = try Data(contentsOf: backup)
        var checks = 0
        #expect(throws: SteamDefaultTool.SteamRunning.self) {
            try SteamDefaultTool.set(older, in: file, backup: backup, explicitChoice: true) {
                checks += 1
                return checks > 1
            }
        }
        #expect(try Data(contentsOf: backup) == before)
        try SteamDefaultTool.set(older, in: file, backup: backup, explicitChoice: true) { false }
        #expect(try refresh() == .unchanged)
        #expect(SteamDefaultTool.readBackup(backup)?.previous?.name == "GE-Proton")
        try SteamDefaultTool.set(recommended, in: file, backup: backup) { false }
        try SteamDefaultTool.set(older, in: file, backup: backup) { false }
        #expect(try refresh() == .updated)
        try SteamDefaultTool.set(older, in: file, backup: backup) { false }
        try SteamDefaultTool.set(older, in: file, backup: backup, explicitChoice: true) { false }
        #expect(try refresh() == .unchanged)
        #expect(try SteamDefaultTool.restore(in: file, backup: backup) { false })
        #expect(try String(contentsOf: file, encoding: .utf8) == original)

        try SteamDefaultTool.set(older, in: file, backup: backup) { false }
        try Data(#"{"applied":"bridgeplay-proton-winecx"}"#.utf8).write(to: backup)
        #expect(try refresh() == .updated)
    }
}
