import Foundation
import Testing
@testable import BridgeplayApp

@Suite("LegendaryClient")
struct LegendaryClientTests {

    @Test("Decodes logged-in and logged-out status JSON")
    func decodesStatus() throws {
        let loggedIn = """
        {"account": "PlayerOne", "games_available": 42, "games_installed": 3, "config_directory": "/tmp/legendary"}
        """
        let st1 = try JSONDecoder().decode(LegendaryStatus.self, from: Data(loggedIn.utf8))
        #expect(st1 == LegendaryStatus(
            account: "PlayerOne",
            gamesAvailable: 42,
            gamesInstalled: 3,
            configDirectory: "/tmp/legendary"
        ))

        let loggedOut = """
        {"account": "<not logged in>", "games_available": 0, "games_installed": 0}
        """
        let st2 = try JSONDecoder().decode(LegendaryStatus.self, from: Data(loggedOut.utf8))
        #expect(st2.account == nil)
    }

    @Test("Merges available and installed games, filtering Mac installs and DLC, and flags updates")
    func mergesGames() {
        let available = [
            LegendaryGameEntry(appName: "Zeta", appTitle: "Zeta Quest", appVersion: "1.2"),
            LegendaryGameEntry(appName: "Alpha", appTitle: "Alpha World", appVersion: "2.0"),
        ]
        let installed = [
            LegendaryInstalledEntry(
                appName: "Zeta",
                title: "Zeta Quest",
                installPath: "/Users/test/Games/Zeta",
                executable: "Zeta.exe",
                version: "1.1",
                installSize: 1_000_000,
                platform: "Windows",
                isDLC: false
            ),
            LegendaryInstalledEntry(
                appName: "MacNative",
                title: "Mac Game",
                installPath: "/Users/test/Games/MacGame",
                executable: "MacGame.app",
                version: "1.0",
                installSize: 500_000,
                platform: "Mac",
                isDLC: false
            ),
            LegendaryInstalledEntry(
                appName: "ZetaDLC",
                title: "Zeta Soundtrack DLC",
                installPath: "/Users/test/Games/ZetaDLC",
                executable: "",
                version: "1.0",
                installSize: 100_000,
                platform: "Windows",
                isDLC: true
            ),
            LegendaryInstalledEntry(
                appName: "ImportedWin",
                title: "Imported Windows Game",
                installPath: "/Users/test/Games/ImportedWin",
                executable: "Game.exe",
                version: "3.0",
                installSize: 2_000_000,
                platform: "Windows",
                isDLC: false
            ),
        ]
        let merged = LegendaryClient.mergeGames(available: available, installed: installed)
        #expect(merged.map(\.appName) == ["ImportedWin", "Zeta", "Alpha"])
        let zeta = merged.first { $0.appName == "Zeta" }!
        #expect(zeta.isInstalled)
        #expect(zeta.version == "1.1")
        #expect(zeta.latestVersion == "1.2")
        #expect(zeta.needsUpdate)
        #expect(!merged.contains { $0.appName == "MacNative" || $0.appName == "ZetaDLC" })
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

    @Test("Epic prefixes live outside SupportPaths.support and isolate accounts")
    func epicPrefixesOutsideSupportAndAccountScoped() {
        let supportPath = SupportPaths.support.standardizedFileURL.plainPath
        let pfxA = SupportPaths.epicPrefix(forAppName: "GameOne", accountID: "acct-aaa").standardizedFileURL.plainPath
        let pfxB = SupportPaths.epicPrefix(forAppName: "GameOne", accountID: "acct-bbb").standardizedFileURL.plainPath
        #expect(pfxA != supportPath)
        #expect(!pfxA.hasPrefix(supportPath + "/"))
        #expect(pfxA != pfxB)
        #expect(pfxA.contains("/acct-aaa/GameOne/pfx"))
        #expect(pfxB.contains("/acct-bbb/GameOne/pfx"))
    }

    @Test("preferredRunner selects WineCX over ARM64 FEX even when ARM64 sorts first")
    @MainActor
    func preferredRunnerSkipsArm64Fex() {
        let builds = [FreeEngineArm64.current.runner, FreeEngineWinecx.current.runner]
        let chosen = EpicModel.preferredRunner(from: builds)
        #expect(chosen?.id == FreeEngineWinecx.current.build)

        let armOnly = EpicModel.preferredRunner(from: [FreeEngineArm64.current.runner])
        #expect(armOnly == nil)
    }

    @Test("syncSaves restores symlinked local saves without replacing the symlink on exit-0 HTTP 500")
    func syncSavesRestoresSymlinkedSavesOnSilentDownloadError() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "bp-sync-link-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }

        let prefix = root.appending(path: "pfx")
        let installDir = root.appending(path: "game")
        let backupRoot = root.appending(path: "backups")
        let recoveryRoot = root.appending(path: "recovery")
        let realTarget = root.appending(path: "real-saves")
        let saveLink = prefix.appending(path: "drive_c/users/crossover/AppData/Local/TestGame/Saves")

        try fm.createDirectory(at: prefix, withIntermediateDirectories: true)
        try fm.createDirectory(at: installDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: realTarget, withIntermediateDirectories: true)
        try fm.createDirectory(at: saveLink.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("REGEDIT4\n".utf8).write(to: prefix.appending(path: "system.reg"))
        try fm.createSymbolicLink(at: saveLink, withDestinationURL: realTarget)

        let saveFile = realTarget.appending(path: "slot1.sav")
        try Data("original-progress".utf8).write(to: saveFile)

        let fakeBin = root.appending(path: "fake-legendary.sh")
        let script = """
        #!/bin/sh
        if [ "$1" = "list-installed" ]; then
          printf '[{"app_name":"TestGame","title":"Test Game","install_path":"%s","save_path":"%s"}]\n' \
            "\(installDir.plainPath)" "\(saveLink.plainPath)"
          exit 0
        fi
        if [ "$1" = "info" ]; then
          exit 1
        fi
        # Simulate Legendary clean_dir=True deleting target files, creating a partial file, then HTTP 500 exiting 0.
        rm -f "\(realTarget.plainPath)"/*
        printf 'corrupt-partial' > "\(realTarget.plainPath)/partial.sav"
        echo "[Core] ERROR: Download failed, status code: 500" >&2
        exit 0
        """
        try script.write(to: fakeBin, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeBin.plainPath)

        let client = LegendaryClient(binary: fakeBin)
        do {
            _ = try await client.syncSaves(
                appName: "TestGame",
                prefix: prefix,
                accountID: "acct-1",
                mode: .downloadOnly,
                backupRoot: backupRoot,
                recoveryRoot: recoveryRoot
            )
            Issue.record("Expected syncSaves to throw when stderr reports HTTP 500")
        } catch let error as LegendaryError {
            guard case .saveSyncIncomplete = error else {
                Issue.record("Unexpected LegendaryError: \(error)")
                return
            }
        }

        // Symlink itself is preserved, original save restored, partial cloud file removed!
        let isLink = (try? saveLink.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
        #expect(isLink)
        let restored = try String(contentsOf: saveFile, encoding: .utf8)
        #expect(restored == "original-progress")
        #expect(!fm.fileExists(atPath: realTarget.appending(path: "partial.sav").plainPath))
        let remainingBackups = (try? fm.contentsOfDirectory(at: backupRoot, includingPropertiesForKeys: nil)) ?? []
        #expect(remainingBackups.isEmpty)
    }

    @Test("syncSaves removes partial cloud files on rollback inside install dir without touching game files")
    func syncSavesRollbackInInstallDirRemovesPartialCloudFiles() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "bp-sync-instdir-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }

        let prefix = root.appending(path: "pfx")
        let installDir = root.appending(path: "game")
        let backupRoot = root.appending(path: "backups")
        let recoveryRoot = root.appending(path: "recovery")
        try fm.createDirectory(at: prefix, withIntermediateDirectories: true)
        try fm.createDirectory(at: installDir, withIntermediateDirectories: true)
        try Data("REGEDIT4\n".utf8).write(to: prefix.appending(path: "system.reg"))

        let gameExe = installDir.appending(path: "Game.exe")
        let existingSave = installDir.appending(path: "save1.dat")
        try Data("binary-data".utf8).write(to: gameExe)
        try Data("slot1-old".utf8).write(to: existingSave)

        let fakeBin = root.appending(path: "fake-legendary.sh")
        let script = """
        #!/bin/sh
        if [ "$1" = "list-installed" ]; then
          printf '[{"app_name":"TestGame","title":"Test Game","install_path":"%s","save_path":"%s"}]\n' \
            "\(installDir.plainPath)" "\(installDir.plainPath)"
          exit 0
        fi
        if [ "$1" = "info" ]; then
          exit 1
        fi
        rm -f "\(existingSave.plainPath)"
        printf 'new-partial-slot' > "\(installDir.plainPath)/slot2-partial.dat"
        echo "[Core] ERROR: Download failed, status code: 500" >&2
        exit 0
        """
        try script.write(to: fakeBin, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeBin.plainPath)

        let client = LegendaryClient(binary: fakeBin)
        do {
            _ = try await client.syncSaves(
                appName: "TestGame",
                prefix: prefix,
                mode: .downloadOnly,
                backupRoot: backupRoot,
                recoveryRoot: recoveryRoot
            )
            Issue.record("Expected syncSaves to throw")
        } catch is LegendaryError {}

        #expect(try String(contentsOf: gameExe, encoding: .utf8) == "binary-data")
        #expect(try String(contentsOf: existingSave, encoding: .utf8) == "slot1-old")
        #expect(!fm.fileExists(atPath: installDir.appending(path: "slot2-partial.dat").plainPath))
    }

    @Test("syncSaves cleans up backup snapshot after a successful download")
    func syncSavesCleansBackupOnSuccess() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "bp-sync-ok-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }

        let prefix = root.appending(path: "pfx")
        let saveDir = prefix.appending(path: "drive_c/users/crossover/Saves")
        let installDir = root.appending(path: "game")
        let backupRoot = root.appending(path: "backups")
        try fm.createDirectory(at: saveDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: installDir, withIntermediateDirectories: true)
        try Data("REGEDIT4\n".utf8).write(to: prefix.appending(path: "system.reg"))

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
        if [ "$1" = "info" ]; then
          exit 1
        fi
        printf 'new-cloud-save' > "\(saveFile.plainPath)"
        echo "[Core] INFO: Successfully completed savegame download." >&2
        exit 0
        """
        try script.write(to: fakeBin, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeBin.plainPath)

        let client = LegendaryClient(binary: fakeBin)
        let res = try await client.syncSaves(
            appName: "TestGame",
            prefix: prefix,
            mode: .both,
            backupRoot: backupRoot
        )
        #expect(res == .synced)
        #expect(try String(contentsOf: saveFile, encoding: .utf8) == "new-cloud-save")
        let remainingBackups = (try? fm.contentsOfDirectory(at: backupRoot, includingPropertiesForKeys: nil)) ?? []
        #expect(remainingBackups.isEmpty)
    }

    @Test("launch uses standalone runner status file even when Legendary exits 0")
    func launchDetectsWrapperFailureWhenLegendaryExitsZero() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "bp-launch-status-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        let wrapper = try LegendaryClient.ensureStandaloneRunner(to: root.appending(path: "standalone-run.sh"))
        let fakeBin = root.appending(path: "fake-legendary.sh")
        // Simulate Legendary running wrapper via Popen (missing wine under empty runnerRoot) and exiting 0.
        let script = """
        #!/bin/sh
        # $5 is the quoted wrapper path
        eval "$5 Game.exe" || true
        exit 0
        """
        try script.write(to: fakeBin, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeBin.plainPath)

        let client = LegendaryClient(binary: fakeBin)
        do {
            try await client.launch(
                appName: "TestGame",
                runnerRoot: root.appending(path: "empty-runner"),
                prefix: root.appending(path: "pfx"),
                backend: .d3dmetal,
                wrapper: wrapper
            )
            Issue.record("Expected launch to fail when standalone-run.sh fails with missing Wine")
        } catch let error as LegendaryError {
            guard case .runnerFailed = error else {
                Issue.record("Expected runnerFailed, got \(error)")
                return
            }
        }
    }

    @Test("authenticate reports exit-0 rejection without leaking the authorization code")
    func authenticateDetectsSilentRejectionAndRedactsCode() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "bp-auth-test-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        let fakeBin = root.appending(path: "fake-legendary.sh")
        let script = """
        #!/bin/sh
        echo "[Core] ERROR: Login failed for secret-code-999" >&2
        exit 0
        """
        try script.write(to: fakeBin, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeBin.plainPath)

        let client = LegendaryClient(binary: fakeBin)
        do {
            try await client.authenticate(code: "secret-code-999")
            Issue.record("Expected authenticate to fail on stderr error")
        } catch let error as LegendaryError {
            guard case .authFailed(let detail) = error else {
                Issue.record("Expected authFailed, got \(error)")
                return
            }
            #expect(!detail.contains("secret-code-999"))
        }
    }

    @Test("EpicModel rejects syncSaves, uninstall, and Play under pending recovery or active operations")
    @MainActor
    func epicModelGuardsRunningGameAndPendingRecovery() async throws {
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
        model.accountID = "test-acct-\(UUID().uuidString)"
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

        // Unresolved save recovery blocks Play even when Cloud Saves is turned off.
        model.runningAppName = nil
        model.cloudSavesEnabled = false
        let rec = SaveRecoveryRecord(
            appName: game.appName,
            accountID: model.accountID,
            savePath: root.appending(path: "saves").plainPath,
            backupPath: root.appending(path: "backup").plainPath,
            detail: "disk full"
        )
        LegendaryClient.recordPendingRecovery(rec)
        defer { LegendaryClient.clearPendingRecovery(forAppName: game.appName, accountID: model.accountID) }

        await model.play(game)
        #expect(!fm.fileExists(atPath: marker.plainPath))
        #expect(model.errorMessage?.contains(rec.backupPath) == true)
    }
}
