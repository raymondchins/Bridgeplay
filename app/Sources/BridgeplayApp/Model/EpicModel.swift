// Observable state for the Epic Games (Legendary) pane.

import Foundation
import Observation

@Observable
@MainActor
final class EpicModel {

    private static let backendPrefixKey = "epicBackend."
    private static let retinaPrefixKey = "epicRetina."
    private static let cloudSavesKey = "epicCloudSavesEnabled"

    var legendaryPath: URL?
    var account: String?
    var accountID: String?
    var games: [EpicGame] = []
    var hasLoaded = false
    private var loadingOperations = 0
    var isLoading: Bool { loadingOperations > 0 }
    var activeInstall: EpicInstallProgress?
    /// What the Legendary download is doing; nil when none is running.
    private(set) var legendaryInstallStatus: String?
    var runningAppName: String?
    var syncingAppName: String?
    var uninstallingAppName: String?
    var activityMessage: String?
    var errorMessage: String? {
        didSet { errorFolder = nil }
    }
    /// A folder the current error tells the player to check.
    private(set) var errorFolder: String?
    var statusMessage: String?
    var recoveryRevision: UInt64 = 0
    var cloudSavesEnabled: Bool {
        didSet { UserDefaults.standard.set(cloudSavesEnabled, forKey: Self.cloudSavesKey) }
    }

    private var installTask: Task<Void, Never>?
    private var libraryGeneration: UInt64 = 0
    private var signOutGeneration: UInt64 = 0
    private let findBinary: () -> URL?

    init(findBinary: @escaping () -> URL? = { LegendaryClient.findBinary() }) {
        self.findBinary = findBinary
        cloudSavesEnabled = UserDefaults.standard.object(forKey: Self.cloudSavesKey) as? Bool ?? true
    }

    var isSignedIn: Bool { account != nil }

    /// Picks a supported x86_64 WineCX / CrossOver engine for the standalone Epic runner.
    /// Explicitly excludes ARM64 FEX engines (`arm64fex-*`), whose 64-bit DLL layout differs.
    static func preferredRunner(from builds: [RunnerBuild] = RunnerStore.installedBuilds()) -> RunnerBuild? {
        let supported = builds.filter { build in
            !build.id.hasPrefix("arm64fex-") && build.tools.contains { $0.flavor == .rosetta }
        }
        if let currentWinecx = supported.first(where: { $0.id == FreeEngineWinecx.current.build }) {
            return currentWinecx
        }
        if let anyWinecx = supported.first(where: { $0.id.hasPrefix("winecx-") }) {
            return anyWinecx
        }
        return supported.first
    }

    func prefixURL(for appName: String) -> URL {
        SupportPaths.epicPrefix(forAppName: appName, accountID: accountID)
    }

    func pendingSaveRecovery(for appName: String) -> SaveRecoveryRecord? {
        _ = recoveryRevision
        // A running sync keeps a record on disk until it is done; that one is not pending.
        guard syncingAppName != appName else { return nil }
        return LegendaryClient.pendingRecovery(forAppName: appName, accountID: accountID)
    }

    func clearSaveRecovery(for appName: String) {
        LegendaryClient.clearPendingRecovery(forAppName: appName, accountID: accountID)
        recoveryRevision &+= 1
        errorMessage = nil
    }

    func refresh() async {
        loadingOperations += 1
        errorMessage = nil
        let startSignOut = signOutGeneration
        defer {
            loadingOperations = max(0, loadingOperations - 1)
            hasLoaded = true
        }

        legendaryPath = findBinary()
        guard let binary = legendaryPath else {
            account = nil
            accountID = nil
            games = []
            return
        }

        let client = LegendaryClient(binary: binary)
        do {
            let st = try await client.status()
            guard signOutGeneration == startSignOut else { return }
            account = st.account
            accountID = st.account != nil
                ? LegendaryClient.resolveAccountID(configDirectory: st.configDirectory, fallbackDisplayName: st.account)
                : nil
            if st.account != nil {
                var generation = libraryGeneration
                async let available = client.listGames()
                async let firstInstalled = client.listInstalled()
                let catalog = try await available
                var installed = try await firstInstalled
                // An install or uninstall finished meanwhile: keep the new catalog, read what's installed again.
                while libraryGeneration != generation, signOutGeneration == startSignOut {
                    generation = libraryGeneration
                    installed = try await client.listInstalled()
                }
                guard signOutGeneration == startSignOut else { return }
                games = LegendaryClient.mergeGames(available: catalog, installed: installed)
            } else {
                games = []
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func installLegendary(obtain: LegendaryTool.Obtain? = nil, to destination: URL = SupportPaths.legendary) async {
        guard legendaryInstallStatus == nil else { return }
        legendaryInstallStatus = LegendaryTool.step
        errorMessage = nil
        defer { legendaryInstallStatus = nil }
        do {
            try await LegendaryTool.install(to: destination, obtain: obtain ?? { downloads in
                try await LegendaryTool.download(into: downloads) { progress in
                    Task { @MainActor [weak self] in
                        guard let self, self.legendaryInstallStatus != nil else { return }
                        self.legendaryInstallStatus = progress.label
                    }
                }
            })
            await refresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func signIn(code: String) async {
        guard let binary = legendaryPath else { return }
        loadingOperations += 1
        defer { loadingOperations = max(0, loadingOperations - 1) }
        errorMessage = nil
        statusMessage = nil

        do {
            try await LegendaryClient(binary: binary).authenticate(code: code)
            hasLoaded = false
            await refresh()
            if account != nil {
                statusMessage = String(localized: "Signed in to Epic Games.")
            } else if errorMessage == nil {
                errorMessage = LegendaryError.authFailed("").localizedDescription
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func signOut() async {
        guard let binary = legendaryPath,
              runningAppName == nil,
              syncingAppName == nil,
              activeInstall == nil,
              uninstallingAppName == nil else { return }
        loadingOperations += 1
        errorMessage = nil
        statusMessage = nil
        defer { loadingOperations = max(0, loadingOperations - 1) }

        do {
            try await LegendaryClient(binary: binary).logout()
            signOutGeneration &+= 1
            libraryGeneration &+= 1
            account = nil
            accountID = nil
            games = []
            hasLoaded = true
            statusMessage = String(localized: "Signed out of Epic Games.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func install(_ game: EpicGame) {
        guard let binary = legendaryPath,
              activeInstall == nil,
              uninstallingAppName == nil,
              runningAppName != game.appName,
              syncingAppName != game.appName else { return }
        errorMessage = nil
        statusMessage = nil
        let attemptID = UUID()
        let isUpdate = game.isInstalled
        activeInstall = EpicInstallProgress(
            id: attemptID,
            appName: game.appName,
            title: game.title,
            percent: nil,
            statusLine: String(localized: "Starting download…")
        )

        let client = LegendaryClient(binary: binary)
        let basePath = SupportPaths.defaultEpicGamesDir
        let appName = game.appName
        let title = game.title
        installTask = Task { [self] in
            do {
                try await client.install(appName: appName, basePath: basePath) { [weak self] pct, line in
                    Task { @MainActor in
                        guard let self, var current = self.activeInstall,
                              current.id == attemptID, !current.isCancelling else { return }
                        if let pct { current.percent = pct }
                        current.statusLine = line
                        self.activeInstall = current
                    }
                }
                guard self.activeInstall?.id == attemptID else { return }
                self.activeInstall = nil
                self.installTask = nil
                self.libraryGeneration &+= 1
                await self.refreshInstalledState()
                let nowInstalled = self.games.first(where: { $0.appName == appName })?.isInstalled == true
                if !nowInstalled {
                    self.errorMessage = LegendaryError.installLockBusy("").localizedDescription
                } else if isUpdate {
                    self.statusMessage = String(localized: "Updated \(title).")
                } else {
                    self.statusMessage = String(localized: "Installed \(title).")
                }
            } catch {
                guard self.activeInstall?.id == attemptID else { return }
                self.activeInstall = nil
                self.installTask = nil
                if !(error is CancellationError) && !Task.isCancelled {
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    func cancelInstall() {
        guard var current = activeInstall, !current.isCancelling else { return }
        current.isCancelling = true
        current.statusLine = String(localized: "Cancelling…")
        activeInstall = current
        installTask?.cancel()
    }

    func uninstall(_ game: EpicGame) async {
        guard let binary = legendaryPath,
              activeInstall == nil,
              runningAppName != game.appName,
              syncingAppName != game.appName,
              uninstallingAppName == nil else { return }
        loadingOperations += 1
        uninstallingAppName = game.appName
        errorMessage = nil
        statusMessage = nil
        defer {
            uninstallingAppName = nil
            loadingOperations = max(0, loadingOperations - 1)
        }

        let client = LegendaryClient(binary: binary)
        var backupNote = ""
        do {
            if let backup = try await client.backUpSavesInGameFolder(appName: game.appName, accountID: accountID) {
                backupNote = " " + String(localized: "Saves from the game folder were backed up to \(backup.plainPath).")
            }
            try await client.uninstall(
                appName: game.appName,
                installPath: game.installPath
            )
            libraryGeneration &+= 1
            await refreshInstalledState()
            statusMessage = String(localized: "Uninstalled \(game.title).") + backupNote
        } catch {
            libraryGeneration &+= 1
            await refreshInstalledState()
            errorMessage = error.localizedDescription + backupNote
            if case .uninstallIncomplete(let path, _) = error as? LegendaryError, !path.isEmpty {
                errorFolder = path
            }
        }
    }

    private func refreshInstalledState() async {
        guard let binary = legendaryPath else { return }
        if games.isEmpty {
            await refresh()
            return
        }
        let startGeneration = libraryGeneration
        do {
            let installed = try await LegendaryClient(binary: binary).listInstalled()
                .filter(\.isLaunchableWindowsGame)
            guard libraryGeneration == startGeneration else { return }
            let installedByApp = Dictionary(uniqueKeysWithValues: installed.map { ($0.appName, $0) })
            games = games.map { existing in
                let inst = installedByApp[existing.appName]
                return EpicGame(
                    appName: existing.appName,
                    title: existing.title,
                    version: inst?.version ?? existing.latestVersion ?? existing.version,
                    latestVersion: existing.latestVersion,
                    installPath: inst?.installPath,
                    installSize: inst?.installSize,
                    coverURL: existing.coverURL
                )
            }.sorted { lhs, rhs in
                if lhs.isInstalled != rhs.isInstalled { return lhs.isInstalled }
                return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
            }
        } catch {
            await refresh()
        }
    }

    func play(_ game: EpicGame) async {
        guard runningAppName == nil,
              syncingAppName == nil,
              activeInstall?.appName != game.appName,
              uninstallingAppName != game.appName else { return }
        guard let binary = legendaryPath else {
            errorMessage = LegendaryError.binaryNotFound.localizedDescription
            return
        }
        if let pending = pendingSaveRecovery(for: game.appName) {
            errorMessage = LegendaryError.saveRestoreFailed(
                backupPath: pending.backupPath,
                detail: pending.detail
            ).localizedDescription
            return
        }
        guard let build = Self.preferredRunner() else {
            errorMessage = LegendaryError.noRunnerInstalled.localizedDescription
            return
        }

        errorMessage = nil
        statusMessage = nil
        runningAppName = game.appName
        defer { runningAppName = nil }

        let runnerRoot = SupportPaths.clonedRoot(forBuild: build.id)
        let prefix = prefixURL(for: game.appName)
        let chosenBackend = backend(for: game.appName)
        let retina = retinaMode(for: game.appName)
        let syncSaves = cloudSavesEnabled
        let currentAccountID = accountID
        let client = LegendaryClient(binary: binary)
        var downloadFailed = false

        if syncSaves {
            syncingAppName = game.appName
            activityMessage = String(localized: "Syncing cloud saves for \(game.title)…")
            var blockedLaunch = false
            do {
                _ = try await client.syncSaves(
                    appName: game.appName,
                    prefix: prefix,
                    accountID: currentAccountID,
                    runnerRoot: runnerRoot,
                    mode: .downloadOnly
                )
            } catch let error as LegendaryError where error.blocksLaunch {
                recoveryRevision &+= 1
                errorMessage = error.localizedDescription
                blockedLaunch = true
            } catch {
                // Non-fatal: many Epic games do not have cloud saves enabled,
                // and any pre-existing local saves were already restored if download failed.
                downloadFailed = true
                AppLog.note("epic: pre-launch save sync skipped for \(game.appName): \(error.localizedDescription)")
            }
            syncingAppName = nil
            activityMessage = nil
            if blockedLaunch { return }
        }

        let exitCode: Int32
        do {
            exitCode = try await client.launch(
                appName: game.appName,
                runnerRoot: runnerRoot,
                prefix: prefix,
                backend: chosenBackend,
                retinaMode: retina,
                overlayShim: SupportPaths.overlayShim
            )
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        // Uploading now could put a new game over the cloud save that never arrived.
        if downloadFailed {
            errorMessage = String(
                localized: "Cloud saves for \(game.title) were not uploaded, because they could not be downloaded before launch. Check your progress in the game, then use Sync Cloud Saves."
            )
            return
        }

        // The game ran, so its saves are uploaded even if it exited with an error.
        if syncSaves {
            syncingAppName = game.appName
            activityMessage = String(localized: "Uploading cloud saves for \(game.title)…")
            defer {
                syncingAppName = nil
                activityMessage = nil
            }
            do {
                _ = try await client.syncSaves(
                    appName: game.appName,
                    prefix: prefix,
                    accountID: currentAccountID,
                    runnerRoot: runnerRoot,
                    mode: .uploadOnly
                )
            } catch {
                errorMessage = String(
                    localized: "Game exited, but cloud save upload failed: \(error.localizedDescription). Use Sync Cloud Saves to retry."
                )
                return
            }
        }
        if exitCode == 0 {
            statusMessage = String(localized: "Launched \(game.title).")
        } else {
            errorMessage = String(localized: "\(game.title) exited with status \(exitCode).")
        }
    }

    func syncSaves(_ game: EpicGame) async {
        guard let binary = legendaryPath,
              runningAppName == nil,
              syncingAppName == nil,
              activeInstall?.appName != game.appName,
              uninstallingAppName != game.appName else { return }
        loadingOperations += 1
        syncingAppName = game.appName
        errorMessage = nil
        statusMessage = nil
        activityMessage = String(localized: "Syncing cloud saves for \(game.title)…")
        defer {
            activityMessage = nil
            syncingAppName = nil
            loadingOperations = max(0, loadingOperations - 1)
        }

        let prefix = prefixURL(for: game.appName)
        let runnerRoot = Self.preferredRunner().map { SupportPaths.clonedRoot(forBuild: $0.id) }
        do {
            let result = try await LegendaryClient(binary: binary).syncSaves(
                appName: game.appName,
                prefix: prefix,
                accountID: accountID,
                runnerRoot: runnerRoot,
                mode: .both
            )
            switch result {
            case .synced:
                recoveryRevision &+= 1
                statusMessage = String(localized: "Cloud saves synced for \(game.title).")
            case .skippedUnsupported:
                errorMessage = String(localized: "Cloud saves are not supported for \(game.title).")
            case .skippedNeedsEngine:
                errorMessage = String(localized: "Set up a WineCX engine in Status before syncing cloud saves.")
            case .skippedUnresolvedPath:
                errorMessage = String(localized: "Could not determine the save folder for \(game.title) in this prefix.")
            case .skippedUnsafeFolder:
                errorMessage = String(localized: "Cloud saves for \(game.title) were not synced, because they are stored among the game's own files and a download could delete the game.")
            }
        } catch {
            recoveryRevision &+= 1
            errorMessage = error.localizedDescription
        }
    }

    func retinaMode(for appName: String) -> Bool {
        UserDefaults.standard.object(forKey: Self.retinaPrefixKey + appName) as? Bool ?? true
    }

    func setRetinaMode(_ enabled: Bool, for appName: String) {
        UserDefaults.standard.set(enabled, forKey: Self.retinaPrefixKey + appName)
    }

    var isD3DMetalAvailable: Bool {
        guard let build = Self.preferredRunner() else { return true }
        let root = SupportPaths.clonedRoot(forBuild: build.id)
        let fm = FileManager.default
        let backendsDir = root.appending(path: "lib/notproton-backends")
        guard fm.fileExists(atPath: backendsDir.path(percentEncoded: false)) else { return true }
        if fm.fileExists(atPath: backendsDir.appending(path: "d3dmetal.enabled").path(percentEncoded: false)) {
            return true
        }
        return fm.fileExists(atPath: root.appending(path: "lib64/apple_gptk/external/libd3dshared.dylib").path(percentEncoded: false))
    }

    func backend(for appName: String) -> EpicBackend {
        guard let raw = UserDefaults.standard.string(forKey: Self.backendPrefixKey + appName),
              let value = EpicBackend(rawValue: raw) else {
            return .d3dmetal
        }
        return value
    }

    func setBackend(_ backend: EpicBackend, for appName: String) {
        UserDefaults.standard.set(backend.rawValue, forKey: Self.backendPrefixKey + appName)
    }
}
