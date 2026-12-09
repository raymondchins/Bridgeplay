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

    @Test("Epic prefixes live outside SupportPaths.support so Remove Everything keeps saves")
    func epicPrefixesOutsideSupport() {
        let supportPath = SupportPaths.support.standardizedFileURL.plainPath
        let epicPath = SupportPaths.epicPrefixes.standardizedFileURL.plainPath
        #expect(epicPath != supportPath)
        #expect(!epicPath.hasPrefix(supportPath + "/"))
    }

    @Test("syncSaves restores local saves when Legendary deletes them and logs HTTP 500 with exit 0")
    func syncSavesRestoresOnSilentDownloadError() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "bp-sync-test-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }

        let saveDir = root.appending(path: "saves")
        let installDir = root.appending(path: "game")
        let backupRoot = root.appending(path: "backups")
        let prefix = root.appending(path: "pfx")
        try fm.createDirectory(at: saveDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: installDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: prefix, withIntermediateDirectories: true)

        let saveFile = saveDir.appending(path: "slot1.sav")
        try Data("original-progress".utf8).write(to: saveFile)

        let fakeBin = root.appending(path: "fake-legendary.sh")
        let script = """
        #!/bin/sh
        if [ "$1" = "list-installed" ]; then
          printf '[{"app_name":"TestGame","title":"Test Game","install_path":"%s","save_path":"%s"}]\n' \
            "\(installDir.plainPath)" "\(saveDir.plainPath)"
          exit 0
        fi
        # Simulate Legendary clean_dir=True deleting local saves, then HTTP 500 returning exit 0.
        rm -f "\(saveDir.plainPath)"/*
        echo "[Core] ERROR: Download failed, status code: 500" >&2
        exit 0
        """
        try script.write(to: fakeBin, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeBin.plainPath)

        let client = LegendaryClient(binary: fakeBin)
        do {
            try await client.syncSaves(
                appName: "TestGame",
                prefix: prefix,
                mode: .downloadOnly,
                backupRoot: backupRoot
            )
            Issue.record("Expected syncSaves to throw when stderr reports HTTP 500")
        } catch let error as LegendaryError {
            guard case .saveSyncIncomplete = error else {
                Issue.record("Unexpected LegendaryError: \(error)")
                return
            }
        }

        let restored = try String(contentsOf: saveFile, encoding: .utf8)
        #expect(restored == "original-progress")
        let remainingBackups = (try? fm.contentsOfDirectory(at: backupRoot, includingPropertiesForKeys: nil)) ?? []
        #expect(remainingBackups.isEmpty)
    }

    @Test("syncSaves cleans up backup snapshot after a successful download")
    func syncSavesCleansBackupOnSuccess() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "bp-sync-ok-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }

        let saveDir = root.appending(path: "saves")
        let installDir = root.appending(path: "game")
        let backupRoot = root.appending(path: "backups")
        let prefix = root.appending(path: "pfx")
        try fm.createDirectory(at: saveDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: installDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: prefix, withIntermediateDirectories: true)

        let saveFile = saveDir.appending(path: "slot1.sav")
        try Data("old-save".utf8).write(to: saveFile)

        let fakeBin = root.appending(path: "fake-legendary.sh")
        let script = """
        #!/bin/sh
        if [ "$1" = "list-installed" ]; then
          printf '[{"app_name":"TestGame","title":"Test Game","install_path":"%s","save_path":"%s"}]\n' \
            "\(installDir.plainPath)" "\(saveDir.plainPath)"
          exit 0
        fi
        printf 'new-cloud-save' > "\(saveFile.plainPath)"
        echo "[Core] INFO: Successfully completed savegame download." >&2
        exit 0
        """
        try script.write(to: fakeBin, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeBin.plainPath)

        let client = LegendaryClient(binary: fakeBin)
        try await client.syncSaves(
            appName: "TestGame",
            prefix: prefix,
            mode: .both,
            backupRoot: backupRoot
        )

        let updated = try String(contentsOf: saveFile, encoding: .utf8)
        #expect(updated == "new-cloud-save")
        let remainingBackups = (try? fm.contentsOfDirectory(at: backupRoot, includingPropertiesForKeys: nil)) ?? []
        #expect(remainingBackups.isEmpty)
    }

    @Test("EpicModel rejects syncSaves and uninstall while a game is running")
    @MainActor
    func epicModelGuardsRunningGame() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "bp-model-guard-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        let marker = root.appending(path: "invoked")
        let fakeBin = root.appending(path: "fake-legendary.sh")
        let script = """
        #!/bin/sh
        echo "$@" >> "\(marker.plainPath)"
        exit 0
        """
        try script.write(to: fakeBin, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeBin.plainPath)

        let model = EpicModel()
        model.legendaryPath = fakeBin
        model.runningAppName = "RunningGame"

        let game = EpicGame(
            appName: "RunningGame",
            title: "Running Game",
            version: "1.0",
            installPath: root.plainPath,
            installSize: 100,
            coverURL: nil
        )
        await model.syncSaves(game)
        await model.uninstall(game)

        #expect(!fm.fileExists(atPath: marker.plainPath))
    }
}
