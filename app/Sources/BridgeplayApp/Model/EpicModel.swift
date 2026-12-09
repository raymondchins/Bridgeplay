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
    var games: [EpicGame] = []
    var hasLoaded = false
    private var loadingOperations = 0
    var isLoading: Bool { loadingOperations > 0 }
    var activeInstall: EpicInstallProgress?
    var runningAppName: String?
    var syncingAppName: String?
    var uninstallingAppName: String?
    var activityMessage: String?
    var errorMessage: String?
    var statusMessage: String?
    var cloudSavesEnabled: Bool {
        didSet { UserDefaults.standard.set(cloudSavesEnabled, forKey: Self.cloudSavesKey) }
    }

    private var installTask: Task<Void, Never>?

    init() {
        cloudSavesEnabled = UserDefaults.standard.object(forKey: Self.cloudSavesKey) as? Bool ?? true
    }

    var isSignedIn: Bool { account != nil }

    func refresh() async {
        loadingOperations += 1
        errorMessage = nil
        defer {
            loadingOperations = max(0, loadingOperations - 1)
            hasLoaded = true
        }

        legendaryPath = LegendaryClient.findBinary()
        guard let binary = legendaryPath else {
            account = nil
            games = []
            return
        }

        let client = LegendaryClient(binary: binary)
        do {
            let st = try await client.status()
            account = st.account
            if st.account != nil {
                async let available = client.listGames()
                async let installed = client.listInstalled()
                games = LegendaryClient.mergeGames(available: try await available, installed: try await installed)
            } else {
                games = []
            }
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
            statusMessage = String(localized: "Signed in to Epic Games.")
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
            account = nil
            games = []
            hasLoaded = true
            statusMessage = String(localized: "Signed out of Epic Games.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func install(_ game: EpicGame) {
        guard let binary = legendaryPath, activeInstall == nil else { return }
        errorMessage = nil
        statusMessage = nil
        let attemptID = UUID()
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
                await self.refreshInstalledState()
                self.statusMessage = String(localized: "Installed \(title).")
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

        do {
            try await LegendaryClient(binary: binary).uninstall(appName: game.appName)
            await refreshInstalledState()
            statusMessage = String(localized: "Uninstalled \(game.title).")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func refreshInstalledState() async {
        guard let binary = legendaryPath else { return }
        if games.isEmpty {
            await refresh()
            return
        }
        do {
            let installed = try await LegendaryClient(binary: binary).listInstalled()
            let installedByApp = Dictionary(uniqueKeysWithValues: installed.map { ($0.appName, $0) })
            games = games.map { existing in
                let inst = installedByApp[existing.appName]
                return EpicGame(
                    appName: existing.appName,
                    title: existing.title,
                    version: inst?.version ?? existing.version,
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
              uninstallingAppName != game.appName else { return }
        guard let binary = legendaryPath else {
            errorMessage = LegendaryError.binaryNotFound.localizedDescription
            return
        }
        guard let build = RunnerStore.installedBuilds().first else {
            errorMessage = LegendaryError.noRunnerInstalled.localizedDescription
            return
        }

        errorMessage = nil
        statusMessage = nil
        runningAppName = game.appName
        defer { runningAppName = nil }

        let runnerRoot = SupportPaths.clonedRoot(forBuild: build.id)
        let prefix = SupportPaths.epicPrefix(forAppName: game.appName)
        let chosenBackend = backend(for: game.appName)
        let retina = retinaMode(for: game.appName)
        let syncSaves = cloudSavesEnabled
        let client = LegendaryClient(binary: binary)

        if syncSaves {
            syncingAppName = game.appName
            activityMessage = String(localized: "Syncing cloud saves for \(game.title)…")
            var blockedLaunch = false
            do {
                try await client.syncSaves(
                    appName: game.appName,
                    prefix: prefix,
                    runnerRoot: runnerRoot,
                    mode: .downloadOnly
                )
            } catch let error as LegendaryError where error.blocksLaunch {
                errorMessage = error.localizedDescription
                blockedLaunch = true
            } catch {
                // Non-fatal: many Epic games do not have cloud saves enabled,
                // and any pre-existing local saves were already restored if download failed.
                AppLog.note("epic: pre-launch save sync skipped for \(game.appName): \(error.localizedDescription)")
            }
            syncingAppName = nil
            activityMessage = nil
            if blockedLaunch { return }
        }

        do {
            try await client.launch(
                appName: game.appName,
                runnerRoot: runnerRoot,
                prefix: prefix,
                backend: chosenBackend,
                retinaMode: retina,
                syncSavesOnExit: syncSaves,
                overlayShim: SupportPaths.overlayShim
            )
            statusMessage = String(localized: "Launched \(game.title).")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func syncSaves(_ game: EpicGame) async {
        guard let binary = legendaryPath,
              runningAppName == nil,
              syncingAppName == nil,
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

        let prefix = SupportPaths.epicPrefix(forAppName: game.appName)
        let runnerRoot = RunnerStore.installedBuilds().first.map { SupportPaths.clonedRoot(forBuild: $0.id) }
        do {
            try await LegendaryClient(binary: binary).syncSaves(
                appName: game.appName,
                prefix: prefix,
                runnerRoot: runnerRoot,
                mode: .both
            )
            statusMessage = String(localized: "Cloud saves synced for \(game.title).")
        } catch {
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
        guard let build = RunnerStore.installedBuilds().first else { return true }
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
