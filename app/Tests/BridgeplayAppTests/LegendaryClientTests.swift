import Foundation
import Testing
@testable import BridgeplayApp

@Suite("LegendaryClient")
struct LegendaryClientTests {

    @Test("Decodes logged-in and logged-out status JSON")
    func decodesStatus() throws {
        let loggedIn = """
        {"account": "PlayerOne", "games_available": 42, "games_installed": 3}
        """
        let st1 = try JSONDecoder().decode(LegendaryStatus.self, from: Data(loggedIn.utf8))
        #expect(st1 == LegendaryStatus(account: "PlayerOne", gamesAvailable: 42, gamesInstalled: 3))

        let loggedOut = """
        {"account": "<not logged in>", "games_available": 0, "games_installed": 0}
        """
        let st2 = try JSONDecoder().decode(LegendaryStatus.self, from: Data(loggedOut.utf8))
        #expect(st2.account == nil)
    }

    @Test("Merges available and installed games with installed first")
    func mergesGames() {
        let available = [
            LegendaryGameEntry(appName: "Zeta", appTitle: "Zeta Quest", appVersion: "1.0"),
            LegendaryGameEntry(appName: "Alpha", appTitle: "Alpha World", appVersion: "2.0"),
        ]
        let installed = [
            LegendaryInstalledEntry(
                appName: "Zeta",
                title: "Zeta Quest",
                installPath: "/Users/test/Games/Zeta",
                executable: "Zeta.exe",
                version: "1.1",
                installSize: 1_000_000
            ),
        ]
        let merged = LegendaryClient.mergeGames(available: available, installed: installed)
        #expect(merged.count == 2)
        #expect(merged[0].appName == "Zeta")
        #expect(merged[0].isInstalled)
        #expect(merged[0].version == "1.1")
        #expect(merged[1].appName == "Alpha")
        #expect(!merged[1].isInstalled)
    }

    @Test("Extracts preferred cover URL from keyImages metadata")
    func extractsCoverURL() throws {
        let json = """
        {
          "app_name": "PCBS2",
          "app_title": "PC Building Simulator 2",
          "metadata": {
            "keyImages": [
              {"type": "DieselGameBox", "url": "https://cdn1.epicgames.com/wide.jpg"},
              {"type": "DieselGameBoxTall", "url": "https://cdn1.epicgames.com/tall.jpg"}
            ]
          }
        }
        """
        let entry = try JSONDecoder().decode(LegendaryGameEntry.self, from: Data(json.utf8))
        #expect(entry.coverURL?.absoluteString == "https://cdn1.epicgames.com/tall.jpg")
    }

    @Test("Parses download progress percentage from Legendary stderr")
    func parsesProgress() {
        let line = "[DLManager] INFO: = Progress: 42.5% (123/456), Running for 00:01:02"
        #expect(LegendaryClient.parseProgress(line: line) == 42.5)
        #expect(LegendaryClient.parseProgress(line: "[cli] INFO: Starting download...") == nil)
    }

    @Test("Standalone runner script executes dry-run with expected env")
    func standaloneRunnerDryRun() throws {
        let tmp = FileManager.default.temporaryDirectory.appending(path: "bp-standalone-\(UUID().uuidString).sh")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let script = try LegendaryClient.ensureStandaloneRunner(to: tmp)

        let proc = Process()
        proc.executableURL = script
        proc.arguments = ["Game.exe", "-epicportal"]
        var env = ProcessInfo.processInfo.environment
        env["BRIDGEPLAY_DRY_RUN"] = "1"
        env["BRIDGEPLAY_RUNNER_ROOT"] = "/tmp/runner"
        env["BRIDGEPLAY_PREFIX"] = "/tmp/pfx"
        env["BRIDGEPLAY_BACKEND"] = "dxmt"
        proc.environment = env

        let pipe = Pipe()
        proc.standardOutput = pipe
        try proc.run()
        proc.waitUntilExit()

        #expect(proc.terminationStatus == 0)
        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        #expect(output.contains("WINEPREFIX=/tmp/pfx"))
        #expect(output.contains("BACKEND=dxmt"))
        #expect(output.contains("EXEC=Game.exe -epicportal"))
    }
}
