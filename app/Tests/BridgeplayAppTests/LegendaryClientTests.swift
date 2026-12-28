import Foundation
import Testing
@testable import BridgeplayApp

@Suite("LegendaryClient")
struct LegendaryClientTests {

    /// A Legendary config folder with one installed game, so no test reads the developer's own.
    private func makeConfig(in root: URL, installDir: URL, savePath: String?, include: String? = nil) throws -> URL {
        let dir = root.appending(path: "legendary-config")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var entry: [String: Any] = ["app_name": "TestGame", "title": "Test Game", "install_path": installDir.plainPath]
        if let savePath { entry["save_path"] = savePath }
        try JSONSerialization.data(withJSONObject: ["TestGame": entry])
            .write(to: dir.appending(path: "installed.json"))
        if let include {
            try FileManager.default.createDirectory(at: dir.appending(path: "metadata"), withIntermediateDirectories: true)
            let metadata = ["customAttributes": ["CloudIncludeList": ["value": include]]]
            try JSONSerialization.data(withJSONObject: ["app_name": "TestGame", "metadata": metadata])
                .write(to: dir.appending(path: "metadata/TestGame.json"))
        }
        return dir
    }

    private func writeScript(_ text: String, to url: URL) throws {
        try text.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.plainPath)
    }

    /// A prefix and a game with one local save, and a fake Legendary that runs `sync` for `sync-saves`.
    private struct SyncFixture {
        let root, prefix, installDir, saveDir, saveFile, backupRoot, recoveryRoot, config: URL
        let client: LegendaryClient
    }

    private func makeSyncFixture(
        info: String = "exit 1",
        savePath: String? = nil,
        sync: (URL) -> String
    ) throws -> SyncFixture {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "bp-sync-\(UUID().uuidString)")
        let prefix = root.appending(path: "pfx")
        let installDir = root.appending(path: "game")
        let saveDir = prefix.appending(path: "drive_c/users/crossover/AppData/LocalLow/TestGame/Saves")
        let saveFile = saveDir.appending(path: "slot1.sav")
        try fm.createDirectory(at: saveDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: installDir, withIntermediateDirectories: true)
        try Data("REGEDIT4\n".utf8).write(to: prefix.appending(path: "system.reg"))
        try Data("local".utf8).write(to: saveFile)
        let recorded = savePath ?? saveDir.plainPath
        let config = try makeConfig(in: root, installDir: installDir, savePath: recorded)
        let fakeBin = root.appending(path: "fake-legendary.sh")
        try writeScript("""
        #!/bin/sh
        if [ "$1" = "list-installed" ]; then
          printf '[{"app_name":"TestGame","title":"Test Game","install_path":"%s","save_path":"%s"}]\n' \
            "\(installDir.plainPath)" "\(recorded)"
          exit 0
        fi
        if [ "$1" = "info" ]; then
          \(info)
        fi
        echo "$@" >> "\(root.plainPath)/synced"
        \(sync(root))
        """, to: fakeBin)
        return SyncFixture(
            root: root, prefix: prefix, installDir: installDir, saveDir: saveDir, saveFile: saveFile,
            backupRoot: root.appending(path: "backups"), recoveryRoot: root.appending(path: "recovery"),
            config: config, client: LegendaryClient(binary: fakeBin)
        )
    }

    private func sync(_ f: SyncFixture, mode: LegendaryClient.SaveSyncMode = .both) async throws -> SaveSyncResult {
        try await f.client.syncSaves(
            appName: "TestGame", prefix: f.prefix, accountID: "0123abcd", mode: mode,
            backupRoot: f.backupRoot, recoveryRoot: f.recoveryRoot, configRoot: f.config
        )
    }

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
                recoveryRoot: recoveryRoot,
                configRoot: try makeConfig(in: root, installDir: installDir, savePath: saveLink.plainPath)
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
          printf '[{"app_name":"TestGame","title":"Test Game","install_path":"%s","save_path":"%s","executable":"Game.exe"}]\n' \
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
                recoveryRoot: recoveryRoot,
                configRoot: try makeConfig(in: root, installDir: installDir, savePath: installDir.plainPath, include: "*.dat")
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
            backupRoot: backupRoot,
            recoveryRoot: root.appending(path: "recovery"),
            configRoot: try makeConfig(in: root, installDir: installDir, savePath: saveDir.plainPath)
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
            _ = try await client.launch(
                appName: "TestGame",
                runnerRoot: root.appending(path: "empty-runner"),
                prefix: root.appending(path: "pfx"),
                backend: .d3dmetal,
                wrapper: wrapper
            )
            Issue.record("Expected launch to fail when standalone-run.sh fails with missing Wine")
        } catch let error as LegendaryError {
            guard case .runnerFailed(_, let message) = error else {
                Issue.record("Expected runnerFailed, got \(error)")
                return
            }
            // Only the wrapper's own status file carries this text.
            #expect(message.contains("no wine binary found"))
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
        let previousCloudSaves = UserDefaults.standard.object(forKey: "epicCloudSavesEnabled")
        defer { UserDefaults.standard.set(previousCloudSaves, forKey: "epicCloudSavesEnabled") }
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
        try LegendaryClient.recordPendingRecovery(rec)
        defer { LegendaryClient.clearPendingRecovery(forAppName: game.appName, accountID: model.accountID) }

        await model.play(game)
        #expect(!fm.fileExists(atPath: marker.plainPath))
        #expect(model.errorMessage?.contains(rec.backupPath) == true)

        // Neither may a manual sync, which would replace the recorded backup.
        await model.syncSaves(game)
        #expect(!fm.fileExists(atPath: marker.plainPath))
        #expect(model.pendingSaveRecovery(for: game.appName) == rec)
        model.syncingAppName = game.appName
        #expect(model.pendingSaveRecovery(for: game.appName) == nil)
    }

    @Test("The latest version comes from the Windows asset in Legendary's catalog JSON")
    func decodesWindowsBuildVersion() throws {
        let json = """
        [{"app_name": "Zeta", "app_title": "Zeta Quest", "metadata": {},
          "asset_infos": {"Mac": {"build_version": "9.9"}, "Windows": {"build_version": "1.2"}}},
         {"app_name": "NoAsset", "app_title": "No Asset", "metadata": {}, "asset_infos": {}}]
        """
        let entries = try JSONDecoder().decode([LegendaryGameEntry].self, from: Data(json.utf8))
        #expect(entries.map(\.appVersion) == ["1.2", nil])
        let installed = LegendaryInstalledEntry(
            appName: "Zeta", title: "Zeta Quest", installPath: "/Games/Zeta", executable: "Zeta.exe", version: "1.1"
        )
        let zeta = LegendaryClient.mergeGames(available: entries, installed: [installed]).first { $0.appName == "Zeta" }
        #expect(zeta?.needsUpdate == true)
    }

    @Test("launch returns the exit code of a game that ran", arguments: [Int32(0), 3])
    func launchReturnsGameExitCode(code: Int32) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "bp-launch-ran-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let runner = root.appending(path: "runner")
        try fm.createDirectory(at: runner.appending(path: "bin"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appending(path: "pfx"), withIntermediateDirectories: true)
        try Data("REGEDIT4\n".utf8).write(to: root.appending(path: "pfx/system.reg"))
        try writeScript("""
        #!/bin/sh
        [ "$1" = "Game.exe" ] && exit \(code)
        exit 0
        """, to: runner.appending(path: "bin/wine"))
        let fakeBin = root.appending(path: "fake-legendary.sh")
        try writeScript("""
        #!/bin/sh
        eval "$5 Game.exe" || true
        exit 0
        """, to: fakeBin)

        let result = try await LegendaryClient(binary: fakeBin).launch(
            appName: "TestGame",
            runnerRoot: runner,
            prefix: root.appending(path: "pfx"),
            backend: .d3dmetal,
            wrapper: try LegendaryClient.ensureStandaloneRunner(to: root.appending(path: "standalone-run.sh"))
        )
        #expect(result == code)
    }

    @Test("The save folder comes from Legendary's info, and the player's own save path is left alone")
    func syncUsesInfoFolderWithoutChangingTheRegistry() async throws {
        let f = try makeSyncFixture(
            info: """
            printf '{"game":{"cloud_saves_supported":true,"cloud_save_folder":"{AppData}/../LocalLow/testgame/Saves/"}}'
              exit 0
            """,
            savePath: "/Users/someone/OtherPrefix/Saves",
            sync: { "cp \"$LEGENDARY_CONFIG_PATH/installed.json\" \"\($0.plainPath)/seen.json\"; exit 0" }
        )
        defer { try? FileManager.default.removeItem(at: f.root) }
        let registry = f.config.appending(path: "installed.json")
        let before = try Data(contentsOf: registry)

        #expect(try await sync(f) == .synced)

        let seen = try JSONSerialization.jsonObject(
            with: Data(contentsOf: f.root.appending(path: "seen.json"))) as? [String: [String: Any]]
        let used = try #require(seen?["TestGame"]?["save_path"] as? String)
        #expect(used.lowercased() == f.saveDir.plainPath.lowercased())
        #expect(try Data(contentsOf: registry) == before)
        #expect(try !String(contentsOf: f.root.appending(path: "synced"), encoding: .utf8).contains("--save-path"))
    }

    @Test("A title without Windows cloud saves is reported as unsupported")
    func syncReportsUnsupportedTitle() async throws {
        let f = try makeSyncFixture(
            info: """
            printf '{"game":{"cloud_saves_supported":false,"cloud_save_folder":null}}'
              exit 0
            """,
            sync: { _ in "exit 0" }
        )
        defer { try? FileManager.default.removeItem(at: f.root) }
        #expect(try await sync(f) == .skippedUnsupported)
        #expect(!FileManager.default.fileExists(atPath: f.root.appending(path: "synced").plainPath))
    }

    @Test("The recovery record is on disk while saves can change, and gone after a good sync")
    func recoveryRecordCoversTheDownload() async throws {
        let f = try makeSyncFixture(sync: { "ls \"\($0.plainPath)/recovery\" > \"\($0.plainPath)/during\"; exit 0" })
        defer { try? FileManager.default.removeItem(at: f.root) }
        #expect(try await sync(f) == .synced)
        let during = try String(contentsOf: f.root.appending(path: "during"), encoding: .utf8)
        #expect(during.contains("0123abcd-TestGame.json"))
        #expect(LegendaryClient.pendingRecovery(
            forAppName: "TestGame", accountID: "0123abcd", recoveryRoot: f.recoveryRoot) == nil)
    }

    @Test("Nothing is downloaded when the recovery record can't be written")
    func syncStopsWithoutRecoveryRecord() async throws {
        let f = try makeSyncFixture(sync: { _ in "exit 0" })
        defer { try? FileManager.default.removeItem(at: f.root) }
        try Data().write(to: f.recoveryRoot)   // a file where the folder should go

        do {
            _ = try await sync(f)
            Issue.record("Expected syncSaves to throw")
        } catch let error as LegendaryError {
            guard case .saveBackupFailed = error else {
                Issue.record("Expected saveBackupFailed, got \(error)")
                return
            }
            #expect(!error.blocksLaunch)
        }
        #expect(!FileManager.default.fileExists(atPath: f.root.appending(path: "synced").plainPath))
        #expect(try String(contentsOf: f.saveFile, encoding: .utf8) == "local")
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.backupRoot.plainPath).isEmpty)
    }

    @Test("No sync runs while a recovery is pending, and its record stays")
    func pendingRecoveryBlocksEverySync() async throws {
        let f = try makeSyncFixture(sync: { _ in "exit 0" })
        defer { try? FileManager.default.removeItem(at: f.root) }
        let record = SaveRecoveryRecord(
            appName: "TestGame", accountID: "0123abcd", savePath: f.saveDir.plainPath,
            backupPath: "/backups/original", detail: "disk full"
        )
        try LegendaryClient.recordPendingRecovery(record, recoveryRoot: f.recoveryRoot)

        for mode in [LegendaryClient.SaveSyncMode.both, .downloadOnly, .uploadOnly] {
            await #expect(throws: LegendaryError.saveRestoreFailed(backupPath: "/backups/original", detail: "disk full")) {
                try await sync(f, mode: mode)
            }
        }
        #expect(!FileManager.default.fileExists(atPath: f.root.appending(path: "synced").plainPath))
        #expect(LegendaryClient.pendingRecovery(
            forAppName: "TestGame", accountID: "0123abcd", recoveryRoot: f.recoveryRoot) == record)
    }

    @Test("A refresh keeps the new catalog when an uninstall finishes during it, and the error names the folder")
    @MainActor
    func refreshKeepsCatalogAcrossUninstall() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "bp-refresh-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let installDir = root.appending(path: "Old")
        try fm.createDirectory(at: installDir, withIntermediateDirectories: true)
        try Data().write(to: root.appending(path: "installed"))
        let fakeBin = root.appending(path: "fake-legendary.sh")
        try writeScript("""
        #!/bin/sh
        cd "\(root.plainPath)"
        case "$1" in
          status) printf '{"account":"Player","config_directory":"%s"}' "$PWD" ;;
          list) touch listing; n=0
            while [ ! -f go ] && [ $n -lt 300 ]; do sleep 0.1; n=$((n+1)); done
            printf '[{"app_name":"Old","app_title":"Old"},{"app_name":"New","app_title":"New"}]' ;;
          list-installed)
            if [ -f installed ]; then
              printf '[{"app_name":"Old","title":"Old","install_path":"%s","executable":"a.exe"}]' "$PWD/Old"
            else printf '[]'; fi ;;
          uninstall) rm installed; echo '[Core] ERROR: Deleting failed, please remove manually.' >&2 ;;
        esac
        """, to: fakeBin)

        let model = EpicModel(findBinary: { fakeBin })
        model.legendaryPath = fakeBin
        let old = EpicGame(
            appName: "Old", title: "Old", version: nil, installPath: installDir.plainPath, installSize: nil, coverURL: nil
        )
        model.games = [old]
        let refresh = Task { await model.refresh() }
        for _ in 0..<300 where !fm.fileExists(atPath: root.appending(path: "listing").plainPath) {
            try await Task.sleep(for: .milliseconds(100))
        }
        await model.uninstall(old)
        #expect(model.errorFolder == installDir.plainPath)
        #expect(model.errorMessage?.contains("local saves") == true)
        try Data().write(to: root.appending(path: "go"))
        await refresh.value

        #expect(Set(model.games.map(\.appName)) == ["Old", "New"])
        #expect(!model.games.contains { $0.isInstalled })
        model.errorMessage = nil
        #expect(model.errorFolder == nil)
    }

    @Test("Installing Legendary puts a working build in place, and keeps the old one when the new one can't run")
    @MainActor
    func installsLegendary() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "bp-legendary-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let tool = root.appending(path: "tools/legendary")
        let working = """
        #!/bin/sh
        [ "$1" = "status" ] && printf '{"account":"<not logged in>"}'
        exit 0
        """
        let model = EpicModel(findBinary: { fm.isExecutableFile(atPath: tool.plainPath) ? tool : nil })

        await model.installLegendary(obtain: { _ in
            let file = root.appending(path: "download")
            try Data(working.utf8).write(to: file)
            return file
        }, to: tool)
        #expect(model.legendaryPath == tool)
        #expect(model.errorMessage == nil)
        #expect(model.legendaryInstallStatus == nil)

        await model.installLegendary(obtain: { _ in
            let file = root.appending(path: "download")
            try Data("#!/bin/sh\nexit 1\n".utf8).write(to: file)
            return file
        }, to: tool)
        #expect(model.errorMessage != nil)
        #expect(try String(contentsOf: tool, encoding: .utf8) == working)
    }

    @Test("The pinned Legendary build downloads and runs",
          .enabled(if: ProcessInfo.processInfo.environment["BRIDGEPLAY_LIVE_DOWNLOAD"] != nil))
    func downloadsPinnedLegendary() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "bp-legendary-live-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let tool = root.appending(path: "tools/legendary")
        try await LegendaryTool.install(to: tool, downloads: root.appending(path: "downloads")) { downloads in
            try await LegendaryTool.download(into: downloads) { _ in }
        }
        #expect(Digest.sha256IfPresent(tool) == LegendaryTool.sha256)
    }

    @Test("The Legendary install doesn't share a path with the Steam compatibility tool list")
    func legendaryPathIsNotTheToolList() {
        let legendary = SupportPaths.legendary.plainPath, list = SupportPaths.toolList.plainPath
        #expect(legendary != list)
        #expect(!legendary.hasPrefix(list + "/"))
        #expect(!list.hasPrefix(legendary + "/"))
    }

    /// A game that keeps its saves beside its executable, with a fake Legendary that notes every sync.
    private func makeInstallDirGame(folder: String, include: String?, sync: String = "") throws -> (root: URL, install: URL, config: URL, client: LegendaryClient) {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "bp-installdir-\(UUID().uuidString)")
        let install = root.appending(path: "game")
        try fm.createDirectory(at: install.appending(path: "Saves"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appending(path: "pfx"), withIntermediateDirectories: true)
        try Data("REGEDIT4\n".utf8).write(to: root.appending(path: "pfx/system.reg"))
        for name in ["Game.exe", "slot.sav", "Saves/one.sav"] {
            try Data(name.utf8).write(to: install.appending(path: name))
        }
        let fakeBin = root.appending(path: "fake-legendary.sh")
        try writeScript("""
        #!/bin/sh
        case "$1" in
          list-installed) printf '[{"app_name":"TestGame","title":"T","install_path":"%s","executable":"Game.exe"}]' "\(install.plainPath)" ;;
          info) printf '{"game":{"cloud_saves_supported":true,"cloud_save_folder":"%s"}}' "\(folder)" ;;
          *) touch "\(root.plainPath)/synced"; cd "\(install.plainPath)"; \(sync) ;;
        esac
        """, to: fakeBin)
        let config = try makeConfig(in: root, installDir: install, savePath: nil, include: include)
        return (root, install, config, LegendaryClient(binary: fakeBin))
    }

    @Test("A sync never runs where the download could delete the game", arguments: [
        ("{InstallDir}/", nil, false),
        ("{InstallDir}/", "*", false),
        ("{InstallDir}/", "*.sav,", false),      // the empty pattern matches everything
        ("{InstallDir}/", "*.sav", true),
        ("{InstallDir}/Saves/", nil, true),
    ] as [(String, String?, Bool)])
    func syncRefusesUnprotectedGameFolder(folder: String, include: String?, allowed: Bool) async throws {
        let g = try makeInstallDirGame(folder: folder, include: include)
        defer { try? FileManager.default.removeItem(at: g.root) }
        for mode in [LegendaryClient.SaveSyncMode.downloadOnly, .uploadOnly] {
            let result = try await g.client.syncSaves(
                appName: "TestGame", prefix: g.root.appending(path: "pfx"), accountID: "0123abcd", mode: mode,
                backupRoot: g.root.appending(path: "backups"), recoveryRoot: g.root.appending(path: "recovery"),
                configRoot: g.config
            )
            #expect(result == (allowed ? .synced : .skippedUnsafeFolder))
        }
        #expect(FileManager.default.fileExists(atPath: g.root.appending(path: "synced").plainPath) == allowed)
    }

    @Test("A download puts back the game files it deleted, and keeps the cloud's saves")
    func downloadPutsBackGameFiles() async throws {
        let g = try makeInstallDirGame(
            folder: "{InstallDir}/", include: "*.sav", sync: "rm slot.sav; printf cloud > Saves/one.sav")
        defer { try? FileManager.default.removeItem(at: g.root) }
        let backups = g.root.appending(path: "backups"), recovery = g.root.appending(path: "recovery")
        #expect(try await g.client.syncSaves(
            appName: "TestGame", prefix: g.root.appending(path: "pfx"), accountID: "0123abcd", mode: .downloadOnly,
            backupRoot: backups, recoveryRoot: recovery, configRoot: g.config) == .synced)
        #expect(try String(contentsOf: g.install.appending(path: "slot.sav"), encoding: .utf8) == "slot.sav")
        #expect(try String(contentsOf: g.install.appending(path: "Saves/one.sav"), encoding: .utf8) == "cloud")
        #expect(try FileManager.default.contentsOfDirectory(atPath: backups.plainPath).isEmpty)
        #expect(LegendaryClient.pendingRecovery(
            forAppName: "TestGame", accountID: "0123abcd", recoveryRoot: recovery) == nil)
    }

    @Test("A failed first download leaves no partial saves behind")
    func failedFirstDownloadLeavesNothing() async throws {
        let f = try makeSyncFixture(sync: { _ in "mkdir -p \"$SAVES\"; printf part > \"$SAVES/slot1.sav\"; exit 1" })
        defer { try? FileManager.default.removeItem(at: f.root) }
        try FileManager.default.removeItem(at: f.saveDir)
        let script = f.root.appending(path: "fake-legendary.sh")
        let text = try String(contentsOf: script, encoding: .utf8)
        try writeScript(text.replacingOccurrences(of: "$SAVES", with: f.saveDir.plainPath), to: script)
        await #expect(throws: LegendaryError.self) { try await sync(f, mode: .downloadOnly) }
        #expect(FileManager.default.fileExists(atPath: f.root.appending(path: "synced").plainPath))
        #expect(!FileManager.default.fileExists(atPath: f.saveDir.plainPath))
    }

    @Test("A recovery record that can't be read still blocks a sync, and names itself")
    func unreadableRecoveryRecordBlocks() async throws {
        let f = try makeSyncFixture(sync: { _ in "exit 0" })
        defer { try? FileManager.default.removeItem(at: f.root) }
        let url = LegendaryClient.recoveryFileURL(
            forAppName: "TestGame", accountID: "0123abcd", recoveryRoot: f.recoveryRoot)
        try FileManager.default.createDirectory(at: f.recoveryRoot, withIntermediateDirectories: true)
        try Data("{".utf8).write(to: url)
        do {
            _ = try await sync(f)
            Issue.record("Expected syncSaves to throw")
        } catch let error as LegendaryError {
            guard case .saveRestoreFailed(let path, _) = error else {
                Issue.record("Expected saveRestoreFailed, got \(error)")
                return
            }
            #expect(path == url.plainPath)
            #expect(error.blocksLaunch)
        }
        #expect(!FileManager.default.fileExists(atPath: f.root.appending(path: "synced").plainPath))
        #expect(try Data(contentsOf: url) == Data("{".utf8))
    }

    @Test("Only Epic's own pages can hand over a sign-in code", arguments: [
        ("https://www.epicgames.com/id/api/redirect?clientId=x", true),
        ("https://epicgames.com/id", true),
        ("http://www.epicgames.com/id/api/redirect", false),
        ("https://epicgames.com.example.org/id/api/redirect", false),
        ("https://notepicgames.com/", false),
        ("https://legendary.gl/epiclogin", false),
    ])
    func loginCodeOrigin(url: String, allowed: Bool) {
        #expect(LegendaryClient.isEpicPage(URL(string: url)) == allowed)
    }

    @Test("Uninstall backs up the saves in the game's folder", arguments: [
        ("{InstallDir}/", "*.sav", ["Saves", "Saves/one.sav", "slot.sav"]),
        ("{InstallDir}/", nil, ["Game.exe", "Saves", "Saves/one.sav", "slot.sav"]),
        ("{InstallDir}/", "*.sav,", ["Game.exe", "Saves", "Saves/one.sav", "slot.sav"]),
        ("{InstallDir}/Saves/", nil, ["one.sav"]),
        ("{AppData}/TestGame", nil, nil),
    ] as [(String, String?, [String]?)])
    func backsUpSavesBeforeUninstall(folder: String, include: String?, expected: [String]?) async throws {
        let g = try makeInstallDirGame(folder: folder, include: include)
        defer { try? FileManager.default.removeItem(at: g.root) }
        let backup = try await g.client.backUpSavesInGameFolder(
            appName: "TestGame", accountID: "0123abcd", backupRoot: g.root.appending(path: "backups"), configRoot: g.config)
        let files = try backup.map { try FileManager.default.subpathsOfDirectory(atPath: $0.plainPath).sorted() }
        #expect(files == expected)
    }

    @Test("A failed backup stops the uninstall")
    func failedBackupStopsUninstall() async throws {
        let g = try makeInstallDirGame(folder: "{InstallDir}/Saves/", include: nil)
        defer { try? FileManager.default.removeItem(at: g.root) }
        let blocked = g.root.appending(path: "backups")
        try Data().write(to: blocked)   // a file where the folder should go
        await #expect(throws: LegendaryError.self) {
            _ = try await g.client.backUpSavesInGameFolder(
                appName: "TestGame", accountID: "0123abcd", backupRoot: blocked, configRoot: g.config)
        }
    }
}
