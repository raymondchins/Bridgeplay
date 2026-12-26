// Logic behind Status view

import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers

enum AppVersion {
    static let fallback = "0.1.0-dev"

    // The label people see: X.Y.Z, or X.Y.Z-beta.N in a beta build. It went from 3.5.0 back to 0.7.0,
    // so it never orders installs.
    static var display: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? fallback
    }

    // What Steam's install records carry and compare (dylib.version, the build record).
    static var bundled: String { deployKey(build: ProductVersion.build, display: display) }

    // "4.0.<build>": the build counter only goes up, and 4 sorts past every 3.x record, so an
    // older app another macOS user still runs sees a newer install and leaves it alone.
    static func deployKey(build: String?, display: String) -> String {
        build.map { "4.0.\($0)" } ?? display
    }

    // A deploy key as people read it: "4.0.44" is "build 44"; older records are versions.
    static func label(deployed: String) -> String {
        guard deployed.hasPrefix("4.0."), let build = Int(deployed.dropFirst(4)) else { return deployed }
        return String(localized: "build \(build)")
    }
}

struct StatusSnapshot: Sendable {
    var steam: SteamDeployment
    var steamRunning: Bool
    var updateBlocked: Bool
    var crossOver: [CrossOverInstall]
    var crossOverLicense: [String: CrossOverLicense.Status] = [:]
    var runner: RunnerState
    var payload: PayloadState
    var installedRunners: [RunnerBuild] = []
    var arm64Ready = false
    var orphanedRunners: [String] = []
    var damagedRunners: [String] = []
    var installContent: DeploymentContent.Status = .unchecked
    // Free engine builds whose engine tree matches every pin, checked per engine.
    var currentFreeEngines: Set<String> = []
    // The Game Porting Toolkit folder linked into the WineCX engine, when one is.
    var gptkSource: String?
    // A toolkit on this Mac with no WineCX engine yet to link it into.
    var gptkWaiting: String?
    // This macOS user's Steam, the one the health files and Pause belong to.
    var steamRunningHere = false
    var health: HealthReading = .none
    var recentLaunches: [LastLaunch] = []

    static func capture(bundledVersion: String) -> StatusSnapshot {
        let installs = CrossOverSource.discover()
        var licenses: [String: CrossOverLicense.Status] = [:]
        for install in installs where install.isUsable {
            licenses[install.id] = CrossOverLicense.check(crossOverRoot: install.crossOverRoot)
        }

        let runner = RunnerStore.state()
        let installed = RunnerStore.installedBuilds()
        let engines = FreeEngineStatus.capture(installs)
        let steam = SteamBundle.deployment(bundledVersion: bundledVersion)
        var deployed: String?
        if case .installed(let version) = steam { deployed = version }

        return StatusSnapshot(
            steam: steam,
            steamRunning: SteamBundle.isRunning,
            updateBlocked: UpdateBlock.isPresent(),
            crossOver: installs,
            crossOverLicense: licenses,
            runner: runner,
            payload: PayloadInspector.inspect(builds: installed),
            installedRunners: installed,
            arm64Ready: CompatToolList.arm64Ready(tools: SupportedRunners.tools(for: installed))
                && FreeEngineArm64.runnerIsCurrent(),
            orphanedRunners: RunnerStore.orphanedClones(),
            damagedRunners: RunnerStore.damagedClones(),
            installContent: DeploymentContent.current(version: bundledVersion),
            currentFreeEngines: engines.current,
            gptkSource: engines.gptkSource,
            gptkWaiting: engines.hasWinecx ? nil : WinecxD3DMetal.locate().map { $0.libRoot.path(percentEncoded: false) },
            steamRunningHere: SteamBundle.isRunningForThisUser,
            health: SteamHealthStore.read(installedPatch: SteamHealthStore.patchBuild(deployed: deployed)),
            recentLaunches: LastLaunch.scan()
        )
    }
}

enum FreeEngineState: Sendable, Equatable {
    case missing
    // Unpacked, but not matching every pin of this Bridgeplay: "Update & Set Up".
    case outdated
    case current
}

enum FreeEngineStatus {

    static func buildID(of install: CrossOverInstall) -> String? {
        if case .supported(let build) = install.support { return build.id }
        return nil
    }

    // Each free engine is judged against its own pins.
    static func isCurrent(_ install: CrossOverInstall) -> Bool {
        guard let id = buildID(of: install) else { return false }
        return isCurrent(build: id, root: install.crossOverRoot)
    }

    private static func isCurrent(build id: String, root: URL) -> Bool {
        if id == FreeEngine.current.build { return FreeEngine.hasRenderer(root: root) }
        if let release = FreeEngineWinecx.release(build: id) {
            return FreeEngineWinecx.hasBackends(root: root, release: release)
        }
        if let release = FreeEngineArm64.release(build: id) {
            return FreeEngineArm64.isCurrent(root: root, release: release)
        }
        return false
    }

    static func capture(
        _ installs: [CrossOverInstall], runners: URL = SupportPaths.runners,
        sourceCurrent: (CrossOverInstall) -> Bool = isCurrent
    ) -> (current: Set<String>, gptkSource: String?, hasWinecx: Bool) {
        var current: Set<String> = []
        var winecxRoots: [URL] = []
        for install in installs where install.isFree {
            guard let id = buildID(of: install) else { continue }
            let runner = SupportPaths.clonedRoot(forBuild: id, runners: runners)
            let checkRunner = (id == FreeEngine.current.build || FreeEngineWinecx.release(build: id) != nil)
                && RunnerInstaller.hasClone(forBuild: id, runners: runners)
            if sourceCurrent(install), !checkRunner || isCurrent(build: id, root: runner) {
                current.insert(id)
            }
            if FreeEngineWinecx.release(build: id) != nil {
                winecxRoots.append(install.crossOverRoot)
            }
        }
        for release in FreeEngineWinecx.releases where RunnerInstaller.hasClone(forBuild: release.build, runners: runners) {
            winecxRoots.append(SupportPaths.clonedRoot(forBuild: release.build, runners: runners))
        }
        let linked = winecxRoots.compactMap { WinecxD3DMetal.linkedSource(root: $0) }
        return (current, linked.count == winecxRoots.count ? linked.first : nil, !winecxRoots.isEmpty)
    }

    static func state(build: String, installs: [CrossOverInstall], current: Set<String>) -> FreeEngineState {
        if current.contains(build) { return .current }
        return installs.contains { $0.isFree && buildID(of: $0) == build } ? .outdated : .missing
    }
}

@MainActor
@Observable
final class SystemStatus {

    var snapshot: StatusSnapshot?
    var isRefreshing = false
    var activity: String?
    private(set) var installingEngineBuild: String?
    var outcome: String?
    private(set) var highlightedRow: String?
    @ObservationIgnored private var highlightReset: Task<Void, Never>?
    private(set) var failure: String?
    private(set) var failureRemedy: Remedy?
    // Bumped by every failure set, so a view can tell whether its own action failed.
    @ObservationIgnored private(set) var failureCount = 0
    // Leftover Wine processes behind the failure, which Status offers to stop before it tries
    // the run again (#4777).
    private(set) var leftoverRunner: RunnerActivity?
    @ObservationIgnored private var leftoverRetry: (@MainActor () async -> Void)?
    // Prefixes of games Steam uninstalled, which Status offers to move to the Trash
    private(set) var leftoverPrefixes: [LeftoverPrefix] = []

    private var runInFlight = false
    // Tests replace the refresh so a run does not modify the real Steam/support folders
    // if run on an actual user's machine.
    @ObservationIgnored var refreshAfterRun: @MainActor (SystemStatus) async -> Void = { await $0.refresh() }
    private var checkingLicense = false
    // Setup's downloads, which run outside perform: busy, so no other action starts before
    // Setup's own steps do.
    var setupDownloading = false
    // Runs perform started. A caller compares it before and after its call to tell a run that
    // happened from one refused because another was in flight.
    @ObservationIgnored private(set) var runsStarted = 0

    var isBusy: Bool { activity != nil || runInFlight || checkingLicense || setupDownloading || trashingLeftovers }
    var isIdle: Bool { !isBusy && !isRefreshing }
    // A pending 3.0 folder move blocks every install: anything written now would land in
    // the new folders before the old ones are moved in.
    var canInstall: Bool {
        isIdle && snapshot?.installContent.blocksInstallation != true && !MigrationLaunch.shared.pending
    }

    enum Confirmation: Identifiable, Hashable {
        case replaceSteam
        case blockUpdates
        case installUnlicensed
        case toolUnlicensed
        case removeBuild
        case stopLeftovers
        case trashLeftoverPrefixes

        var id: Self { self }
    }

    // A second ask replaces the first rather than queueing behind it, so the dialog on screen
    // is always the one that will run if it is confirmed.
    var pendingConfirmation: Confirmation?
    var generation = 0

    func beginRun(_ label: String) -> Int {
        activity = label
        AppLog.note("run begin: \(label)")
        return generation
    }

    func report(_ run: Int, _ label: String) {
        guard run == generation else { return }
        activity = label
        AppLog.note("run step: \(label)")
    }

    func endRun() {
        generation += 1
        activity = nil
        installingEngineBuild = nil
        DownloadMeter.shared.clear()
        AppLog.note("run end\(failure == nil ? "" : " (failed)")")
    }

    // What the last run threw, for callers that treat some failures as something else.
    @ObservationIgnored private(set) var lastRunError: Error?

    private func record(_ error: Error) {
        lastRunError = error
        setFailure(error)
        if let refusal = error as? WriteRefused {
            AppLog.note("run failed: cannot write \(refusal.path)")
        } else {
            AppLog.note("run failed: \(error.localizedDescription)")
        }
    }

    func setFailure(_ message: String) {
        failure = message
        failureCount &+= 1
        failureRemedy = nil
        clearLeftovers()
    }

    func setFailure(_ error: Error) {
        let report = FailureReport([error])
        failure = report?.message
        failureRemedy = report?.remedy
        failureCount &+= 1
        clearLeftovers()
    }

    func clearFailure() {
        failure = nil
        failureRemedy = nil
        clearLeftovers()
    }

    private func clearLeftovers() {
        leftoverRunner = nil
        leftoverRetry = nil
    }

    // Only leftovers with Steam closed: stopping Wine under an open Steam can take a game with it.
    private func offerStoppingLeftovers(_ error: Error, retry: (@MainActor () async -> Void)?) async {
        guard let retry, let busy = (error as? StepFailure)?.busyRunner, busy.isLeftover else { return }
        let steamOpen = await Task.detached(priority: .utility) { SteamBundle.isRunning }.value
        guard !steamOpen, failure != nil else { return }
        leftoverRunner = busy
        leftoverRetry = retry
    }

    func stopLeftoversAndRetry() async {
        guard let retry = leftoverRetry, let confirmed = leftoverRunner else { return }
        await perform(from: RunnerInstaller.stopStep) { _ in
            try await Task.detached(priority: .userInitiated) { try RunnerInstaller.stopLeftovers(confirmed) }.value
            return nil
        }
        guard failure == nil else { return }
        await retry()
    }

    var usableCrossOver: CrossOverInstall? {
        snapshot?.crossOver.first(where: \.isUsable)
    }

    var usableCrossOvers: [CrossOverInstall] {
        snapshot?.crossOver.filter(\.isUsable) ?? []
    }

    var crossOverRows: [CrossOverRow] {
        guard let snapshot else { return [] }
        var unpatched: [String] = []
        if case .unpatched(let builds, _) = snapshot.runner { unpatched = builds }
        return CrossOverRow.rows(
            installs: snapshot.crossOver,
            licenses: snapshot.crossOverLicense,
            installed: snapshot.installedRunners,
            damaged: snapshot.damagedRunners,
            orphaned: snapshot.orphanedRunners,
            unpatched: unpatched
        )
    }

    var repairSource: CrossOverInstall? {
        let builds = snapshot?.runner.builds ?? []
        for wanted in builds {
            let found = usableCrossOvers.first { install in
                if case .supported(let build) = install.support { return build.id == wanted }
                return false
            }
            if let found { return found }
        }
        return nil
    }

    var setupSource: CrossOverInstall? { repairSource ?? usableCrossOver }

    func checkLicense(for chosen: CrossOverInstall? = nil) async -> CrossOverLicense.Status? {
        guard let install = chosen ?? usableCrossOver else { return nil }
        let status = await Task.detached(priority: .userInitiated) {
            CrossOverLicense.check(crossOverRoot: install.crossOverRoot)
        }.value
        snapshot?.crossOverLicense[install.id] = status
        return status
    }

    enum Request {
        case install
        case compatibilityTool
    }

    nonisolated static func activationQuestion(
        _ request: Request, licensed: Bool?, runner: RunnerState
    ) -> Confirmation? {
        guard licensed == false else { return nil }
        switch request {
        case .install: return runner == RunnerState.none ? .installUnlicensed : nil
        case .compatibilityTool: return .toolUnlicensed
        }
    }

    func requestInstall(unattended: Bool = false, leaveClientRunning: Bool = false) async {
        guard canInstall else { return }
        checkingLicense = true
        defer { checkingLicense = false }
        if let question = Self.activationQuestion(
            .install,
            licensed: await checkLicense()?.licensed,
            runner: snapshot?.runner ?? RunnerState.none
        ) {
            pendingConfirmation = question
        } else {
            await installIntoSteam(unattended: unattended, leaveClientRunning: leaveClientRunning)
        }
    }

    func requestCompatibilityTool(
        from chosen: CrossOverInstall? = nil, replacingExisting: Bool = false
    ) async {
        guard canInstall else { return }
        checkingLicense = true
        defer { checkingLicense = false }
        let install = chosen ?? setupSource
        if let question = Self.activationQuestion(
            .compatibilityTool,
            licensed: await checkLicense(for: install)?.licensed,
            runner: snapshot?.runner ?? RunnerState.none
        ) {
            pendingConfirmation = question
        } else {
            await setUpRunner(from: install, replacingExisting: replacingExisting)
        }
    }

    nonisolated static func removalBlock(_ build: String, defaultTool: String?, installed: @autoclosure () -> [String],
                                         compatTools: URL = SupportPaths.Steam.compatTools,
                                         runners: URL = SupportPaths.runners) -> String? {
        guard let release = FreeEngineWinecx.release(build: build) else { return nil }
        if release.runner.tools.contains(where: { $0.name == defaultTool }) {
            return String(localized: "Choose another default engine before removing this version.")
        }
        guard let defaultTool, EngineSwitch.isArm64(defaultTool),
              FreeEngineWinecx.upgradePath.contains(where: { $0.build == build }) else { return nil }
        // Match fallback_tool in compat_run.sh after the runner list is rebuilt.
        for other in FreeEngineWinecx.upgradePath where other.build != build {
            guard let name = other.runner.tools.first?.name, installed().contains(name) else { continue }
            let run = compatTools.appending(path: name).appending(path: "run")
            let root = SupportPaths.clonedRoot(forBuild: other.build, runners: runners)
            var directory: ObjCBool = false
            if FileManager.default.isExecutableFile(atPath: run.path),
               FileManager.default.fileExists(atPath: root.appending(path: "lib/wine/x86_64-unix").path,
                                              isDirectory: &directory), directory.boolValue { return nil }
        }
        return String(localized: "Keep a standard WineCX version installed. ARM64 needs it for DirectX 12 games.")
    }

    private(set) var pendingRemoval: String?

    func requestBuildRemoval(_ build: String) {
        guard canInstall else { return }
        pendingRemoval = build
        pendingConfirmation = .removeBuild
    }

    func cancelBuildRemoval() {
        pendingRemoval = nil
    }

    func removePendingBuild() async {
        guard let build = pendingRemoval else { return }
        pendingRemoval = nil
        await perform(from: RunnerInstaller.removeStep) { _ in
            let lock = try DeploymentContent.acquireInstallationLock()
            defer { lock.release() }
            try await requireUnblockedContent()
            let changed = try await Task.detached(priority: .userInitiated) {
                let arm64 = FreeEngineArm64.release(build: build)
                guard let runner = arm64?.runner ?? FreeEngineWinecx.release(build: build)?.runner else {
                    return try RunnerInstaller.removeClone(forBuild: build)
                }
                // Before Steam's first run there is no config, so no game can use a WineCX copy yet.
                if arm64 == nil, !FileManager.default.fileExists(atPath: SteamDefaultTool.config.path) {
                    return try RunnerInstaller.removeClone(forBuild: build)
                }
                return try Self.withUnusedEngine(runner) {
                    let changed = try RunnerInstaller.removeClone(forBuild: build)
                    if let release = arm64 {
                        let bundle = FreeEngineArm64.bundle(for: release)
                        if FileManager.default.fileExists(atPath: bundle.path(percentEncoded: false)) {
                            try FileManager.default.removeItem(at: bundle)
                        }
                    }
                    return changed
                }
            }.value
            let removed = String(localized: "Removed build \(SupportedRunners.displayVersion(forID: build)).")
            return changed && SteamBundle.isRunning ? "\(removed) \(Self.toolsRestartHint)" : removed
        }
    }

    // Choices can be queued even while the caller holds the installation lock.
    nonisolated static func withUnusedEngine(
        _ runner: RunnerBuild, config: URL = SteamDefaultTool.config, queue: URL = EngineSwitch.queueFile,
        remove: () throws -> Bool
    ) throws -> Bool {
        try EngineSwitch.withQueueLock(queue) {
            let text = try String(contentsOf: config, encoding: .utf8)
            let tools = Set(runner.tools.map(\.name))
            let inUse = StepFailure(step: RunnerInstaller.removeStep, detail: String(localized: "Choose another default engine before removing this version."))
            // An unrecognized default layout cannot prove the engine is unused.
            if let current = SteamDefaultTool.current(in: text) {
                if let reason = removalBlock(runner.id, defaultTool: current.name, installed: CompatToolList.installed().map(\.name)) {
                    throw StepFailure(step: RunnerInstaller.removeStep, detail: reason)
                }
                guard !tools.contains(current.name) else { throw inUse }
            } else if tools.contains(where: { text.contains("\"\($0)\"") }) {
                throw inUse
            }
            let mapped = StepFailure(step: RunnerInstaller.removeStep, detail: String(localized: "A game still uses this engine. Change its Run With setting before removing this version."))
            // A queued switch away does not release a mapping still active in Steam.
            guard SteamDefaultTool.updated(text, tool: "") != nil else { throw inUse }
            guard EngineSwitch.games(using: tools, config: text, pending: [:]).isEmpty else { throw mapped }

            // The display reader treats an unreadable queue as empty. Only a missing file is safe here.
            do {
                let data = try Data(contentsOf: queue)
                guard let choices = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw inUse }
                for choice in choices.values {
                    let tool = (choice as? [String: Any])?["tool"] ?? choice
                    guard tool is NSNull || (tool as? String).map({ !tools.contains($0) }) == true else { throw mapped }
                }
            } catch CocoaError.fileReadNoSuchFile {}
            return try remove()
        }
    }

    func addCrossOver() async {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.application]
        panel.prompt = String(localized: "Add")
        panel.message = String(localized: "Select a copy of CrossOver.")
        panel.directoryURL = URL(filePath: "/Applications", directoryHint: .isDirectory)

        guard panel.runModal() == .OK, let picked = panel.url else { return }

        clearFailure()
        outcome = nil

        guard CrossOverSource.looksLikeCrossOver(picked) else {
            setFailure(String(localized: "\(picked.lastPathComponent) is not a valid copy of CrossOver."))
            AppLog.note("crossOver choice refused: \(picked.path(percentEncoded: false))")
            return
        }

        await refresh()
        if let row = CrossOverRow.listing(CrossOverSource.inspect(bundle: picked), in: crossOverRows) {
            AppLog.note("crossOver already listed: \(picked.path(percentEncoded: false))")
            highlight(row)
            return
        }
        CrossOverSource.addManualBundle(picked)
        AppLog.note("crossOver added: \(picked.path(percentEncoded: false))")
        await refresh()
    }

    func chooseSteam() async {
        let current = SupportPaths.Steam.app
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.application]
        panel.prompt = String(localized: "Choose")
        panel.message = String(localized: "Select your copy of Steam.")
        panel.directoryURL = current.deletingLastPathComponent()

        guard panel.runModal() == .OK, let url = panel.url else { return }
        await useSteam(URL(filePath: url.path))
    }

    // Also what Setup calls for a Steam it found, or installed, outside /Applications.
    func useSteam(_ picked: URL) async {
        let current = SupportPaths.Steam.app
        clearFailure()
        outcome = nil

        guard !CrossOverSource.same(picked, current) else { return }
        if SupportPaths.Steam.isUnreachable(current) {
            let alert = NSAlert()
            alert.messageText = String(localized: "Steam at \(current.path(percentEncoded: false)) isn't connected.")
            alert.informativeText = String(localized: "If Bridgeplay is installed there, it will stay installed. Continue anyway?")
            alert.addButton(withTitle: String(localized: "Continue Anyway"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        do {
            let lock = try DeploymentContent.acquireInstallationLock()
            defer { lock.release() }
            if let refusal = Self.steamChoiceRefusal(picked, current: current) {
                setFailure(refusal)
                AppLog.note("steam choice refused: \(picked.path(percentEncoded: false))")
                return
            }

            if CrossOverSource.same(picked, SupportPaths.Steam.defaultApp) {
                UserDefaults.standard.removeObject(forKey: SupportPaths.Steam.appPathKey)
            } else {
                UserDefaults.standard.set(picked.path(percentEncoded: false), forKey: SupportPaths.Steam.appPathKey)
            }
        } catch {
            setFailure(error)
            return
        }
        AppLog.note("steam chosen: \(picked.path(percentEncoded: false))")
        await refresh()
    }

    static func steamChoiceRefusal(
        _ picked: URL, current: URL, insert: String? = SteamBundle.currentInsert()
    ) -> String? {
        guard Bundle(url: picked)?.bundleIdentifier == SteamRepair.valveIdentifier else {
            return String(localized: "\(picked.lastPathComponent) is not Steam.")
        }
        guard !picked.path(percentEncoded: false).contains(":") else {
            return String(localized: "Bridgeplay cannot use Steam from a folder with a colon in its name.")
        }
        let deployed = SupportPaths.Steam.deployedDylib(inBundle: current).path(percentEncoded: false)
        if let insert, insert.split(separator: ":").contains(Substring(deployed)) {
            return String(localized: "Bridgeplay is installed in \(current.path(percentEncoded: false)). Use Repair Steam to remove it before choosing another copy of Steam.")
        }
        return nil
    }

    private func highlight(_ row: CrossOverRow) {
        AccessibilityNotification.Announcement(String(localized: "\(row.title) is already listed.")).post()
        highlightReset?.cancel()
        highlightedRow = row.id
        highlightReset = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.highlightedRow = nil
        }
    }

    func removeFromList(_ install: CrossOverInstall) async {
        guard isIdle else { return }
        clearFailure()
        outcome = nil
        CrossOverSource.removeManualBundle(install.bundle)
        AppLog.note("crossOver removed from list: \(install.id)")
        await refresh()
    }

    private static let toolsRestartHint = String(localized: "Restart Steam to update its list of compatibility tools.")

    @ObservationIgnored private var defaultToolRetryPending = false

    // The caller holds the installation lock while reading the installed tools and config.vdf.
    nonisolated private static func followDefaultTool() -> SteamDefaultTool.FollowResult {
        let installed = CompatToolList.installed().map(\.name)
        let successors: SteamDefaultTool.FollowResult
        do {
            successors = try SteamDefaultTool.followSuccessors(installed: installed)
            if successors == .updated {
                AppLog.note("default tool: pointed Steam's compatibility tool choices at the installed successor")
            }
        } catch {
            AppLog.note("default tool: could not follow the updated engine: \(error.localizedDescription)")
            return .failed
        }
        guard successors != .steamRunning else { return successors }
        let arm64: SteamDefaultTool.FollowResult
        do {
            arm64 = try SteamDefaultTool.followRemovedArm64(installed: installed)
            if arm64 == .updated {
                AppLog.note("default tool: Bridgeplay ARM64 is gone, so Steam's default went back to WineCX")
            }
        } catch {
            AppLog.note("default tool: could not move the default off the removed ARM64 engine: \(error.localizedDescription)")
            return .failed
        }
        guard arm64 != .steamRunning else { return arm64 }
        do {
            let winecx = try SteamDefaultTool.followCurrentWinecx(
                current: FreeEngineWinecx.currentTool, older: FreeEngineWinecx.olderTools,
                previous: FreeEngineWinecx.previousTool, installed: installed)
            if winecx == .updated {
                AppLog.note("default tool: moved Steam's default to \(FreeEngineWinecx.currentTool ?? "?")")
            }
            return winecx != .unchanged ? winecx : arm64 != .unchanged ? arm64 : successors
        } catch {
            AppLog.note("default tool: could not move the default to the current WineCX: \(error.localizedDescription)")
            return .failed
        }
    }

    // Stays pending until a check completes, so an attempt skipped for a run in flight or a
    // held lock is retried on the next patch check.
    func followDefaultToolWhenIdle() async {
        defaultToolRetryPending = true
        guard canInstall, !UserDefaults.standard.bool(forKey: SteamPatchKeeper.pausedKey) else { return }
        runInFlight = true
        defer { runInFlight = false }
        let version = AppVersion.bundled
        let result = await Task.detached(priority: .utility) { () -> SteamDefaultTool.FollowResult? in
            // Checked before the lock too, so a long Steam session doesn't hold setup up on every poll.
            if SteamBundle.isRunningForThisUser { return .steamRunning }
            guard let lock = try? DeploymentContent.acquireInstallationLock() else { return nil }
            defer { lock.release() }
            guard !DeploymentContent.current(version: version).blocksInstallation else { return nil }
            return Self.followDefaultTool()
        }.value
        if let result { defaultToolRetryPending = result.needsRetry }
    }

    private func runnerOutcome(_ result: RunnerSetup.Outcome) async -> String {
        let (follow, needsRestart) = await Task.detached(priority: .utility) {
            let follow = Self.followDefaultTool()
            return (follow, result.toolsChanged && SteamBundle.isRunning)
        }.value
        defaultToolRetryPending = follow.needsRetry
        if result.stagedNothing { return String(localized: "Compatibility tool is already set up.") }
        guard needsRestart else { return String(localized: "Compatibility tool ready.") }
        return String(localized: "Compatibility tool ready. \(Self.toolsRestartHint)")
    }

    // `holdBack` keeps a failure out of the Status page (it is still logged and kept in
    // lastRunError) when the caller is about to try again.
    func perform(
        from first: String,
        engineBuild: String? = nil,
        holdBack: (Error) -> Bool = { _ in false },
        retryAfterStoppingLeftovers retry: (@MainActor () async -> Void)? = nil,
        _ body: (_ progress: @escaping @Sendable (String) -> Void) async throws -> String?
    ) async {
        guard !runInFlight else {
            AppLog.note("run refused: '\(first)' overlaps a run already in flight")
            return
        }
        runInFlight = true
        runsStarted += 1
        defer { runInFlight = false }

        clearFailure()
        outcome = nil
        lastRunError = nil
        installingEngineBuild = engineBuild
        let run = beginRun(first)
        defer { endRun() }

        do {
            outcome = try await body { label in
                Task { @MainActor in self.report(run, label) }
            }
        } catch where holdBack(error) {
            lastRunError = error
            AppLog.note("run failed, trying again: \(error.localizedDescription)")
        } catch {
            record(error)
            await offerStoppingLeftovers(error, retry: retry)
        }

        await refreshAfterRun(self)
    }

    private func setUpRunner(from install: CrossOverInstall?, replacingExisting: Bool = false) async {
        if let refusal = MigrationLaunch.shared.refusal {
            setFailure(refusal)
            return
        }
        guard let install else {
            setFailure(String(localized: "No supported Wine engine found. Download the free WineHQ or WineCX engine first."))
            AppLog.note("run refused: no supported CrossOver")
            outcome = nil
            return
        }

        await perform(from: RunnerSetup.Phase.cloning.label, retryAfterStoppingLeftovers: {
            await self.setUpRunner(from: install, replacingExisting: replacingExisting)
        }) { progress in
            let lock = try DeploymentContent.acquireInstallationLock()
            defer { lock.release() }
            try await requireInstallableContent(step: RunnerSetup.Phase.cloning.label)
            let result = try await Task.detached(priority: .userInitiated) {
                try RunnerSetup.run(from: install, replacingExisting: replacingExisting) {
                    progress($0.label)
                }
            }.value

            return await runnerOutcome(result)
        }
    }

    var defaultWinecx: WinecxRelease? {
        FreeEngineWinecx.defaultRelease(installed: SupportedRunners.tools(for: snapshot?.installedRunners ?? []).map(\.name))
    }

    func freeEngineState(_ build: String) -> FreeEngineState {
        guard let snapshot else { return .missing }
        return FreeEngineStatus.state(
            build: build, installs: snapshot.crossOver, current: snapshot.currentFreeEngines)
    }

    // Downloads the free WineHQ engine and sets the compatibility tool up from it,
    // so no CrossOver install or license is needed.
    func installFreeEngine() async {
        guard canInstall else { return }
        await perform(from: FreeEngine.step, engineBuild: FreeEngine.current.build, retryAfterStoppingLeftovers: { await self.installFreeEngine() }) { progress in
            let lock = try DeploymentContent.acquireInstallationLock()
            defer { lock.release() }
            try await requireInstallableContent(step: FreeEngine.step)
            let install = try await FreeEngine.install { progress($0.label) }
            let result = try await Task.detached(priority: .userInitiated) {
                try RunnerSetup.run(from: install, replacingExisting: true) { progress($0.label) }
            }.value
            return await runnerOutcome(result)
        }
    }

    // The same for WineCX. The engine links a Game Porting Toolkit while it is unpacked,
    // and the runner is cloned from it afterwards, so the copy carries the same links.
    func installWinecxEngine(_ release: WinecxRelease = FreeEngineWinecx.current) async {
        guard canInstall else { return }
        await perform(from: FreeEngineWinecx.step, engineBuild: release.build, retryAfterStoppingLeftovers: { await self.installWinecxEngine(release) }) { progress in
            let lock = try DeploymentContent.acquireInstallationLock()
            defer { lock.release() }
            try await requireInstallableContent(step: FreeEngineWinecx.step)
            let install = try await FreeEngineWinecx.install(release) { progress($0.label) }
            let result = try await Task.detached(priority: .userInitiated) {
                try RunnerSetup.run(from: install, replacingExisting: true) { progress($0.label) }
            }.value
            if release.build != FreeEngineWinecx.current.build {
                return String(localized: "\(release.runner.releaseVersion) is set up beside the current WineCX; Steam's default compatibility tool is unchanged.")
            }
            return await runnerOutcome(result)
        }
    }

    var canOfferArm64: Bool {
        FreeEngineArm64.isSupportedHere && (FreeEngineArm64.isHosted
            || ProcessInfo.processInfo.environment[FreeEngineArm64.archiveVariable]?.isEmpty == false
            || freeEngineState(FreeEngineArm64.current.build) != .missing)
    }

    var arm64SetupState: FreeEngineState {
        let state = freeEngineState(FreeEngineArm64.current.build)
        if state == .missing, snapshot?.installedRunners.contains(where: { $0.id == FreeEngineArm64.current.build }) == true {
            return .outdated
        }
        return state == .current && snapshot?.arm64Ready != true ? .outdated : state
    }

    nonisolated private static func prepareArm64(progress: @escaping @Sendable (String) -> Void) async throws -> CrossOverInstall {
        try await Task.detached(priority: .userInitiated) {
            try await FreeEngineArm64.prepare(progress: progress)
        }.value
    }

    func installArm64Engine() async {
        guard canInstall else { return }
        await perform(from: FreeEngineArm64.step, engineBuild: FreeEngineArm64.current.build, retryAfterStoppingLeftovers: { await self.installArm64Engine() }) { progress in
            let lock = try DeploymentContent.acquireInstallationLock()
            defer { lock.release() }
            try await requireInstallableContent(step: FreeEngineArm64.step)
            let install = try await Self.prepareArm64(progress: progress)
            let result = try await Task.detached(priority: .userInitiated) {
                try RunnerSetup.run(from: install, replacingExisting: true) { progress($0.label) }
            }.value
            return await runnerOutcome(result)
        }
    }

    nonisolated static let arm64DefaultStep = String(localized: "Make ARM64 Steam's default")

    nonisolated static func requireArm64Integration(_ steam: SteamDeployment) throws {
        guard case .installed(version: .some) = steam else {
            throw StepFailure(step: arm64DefaultStep, detail: String(localized: "Install Bridgeplay into Steam."))
        }
    }

    // Makes Bridgeplay ARM64 or WineCX Steam's default compatibility tool, for games without a
    // choice of their own. ARM64 is set up first when it is missing or outdated, and needs a
    // WineCX tool for the games it hands on (compat_run.sh's arm64_fallback). Steam is quit the
    // way Setup does it; per-game choices stay.
    func setDefaultEngine(_ choice: DefaultEngineChoice) async {
        let arm64 = choice == .arm64
        guard canInstall else { return }
        // Steam writes each tool's run script from the Bridgeplay in Steam.app, and only this
        // build's knows ARM64 and hands it what it can't run. Right after an update Steam may
        // still carry the older one, so it goes first (that install quits Steam too).
        if arm64, case .outdated? = snapshot?.steam {
            await requestInstall()
            guard case .installed? = snapshot?.steam else { return }
        }
        let step = arm64 ? Self.arm64DefaultStep : SetupAssistant.winecxDefaultStep(choice.release ?? FreeEngineWinecx.current)
        let version = AppVersion.bundled
        let needsEngine = arm64 && arm64SetupState != .current
        await perform(from: step, retryAfterStoppingLeftovers: {
            await self.setDefaultEngine(choice)
        }) { progress in
            let lock = try DeploymentContent.acquireInstallationLock()
            defer { lock.release() }
            try await requireInstallableContent(step: step)
            if arm64 { try Self.requireArm64Integration(SteamBundle.deployment(bundledVersion: version)) }
            // Checked before the download too: ARM64 hands the games it can't run to WineCX.
            if needsEngine {
                _ = try await Task.detached(priority: .userInitiated) { try Self.winecxDefault(step: step, choice: choice) }.value
                let install = try await Self.prepareArm64(progress: progress)
                _ = try await Task.detached(priority: .userInitiated) {
                    try RunnerSetup.run(from: install, replacingExisting: true) { progress($0.label) }
                }.value
                progress(step)
            }
            let tool = try await Task.detached(priority: .userInitiated) { () throws -> String in
                let winecx = try Self.winecxDefault(step: step, choice: choice)
                let tool = arm64 ? FreeEngineArm64.toolName : winecx
                if arm64 && !EngineSwitch.installedArm64Ready() {
                    throw StepFailure(step: step, detail: String(localized: "The ARM64 engine is not set up. Get it, then try again."))
                }
                try SetupAssistant.makeDefault(tool, step: step, explicitChoice: true,
                                               stop: { try SteamBundle.stopClient(step: step) }) {
                    if arm64 { try Self.requireArm64Integration(SteamBundle.deployment(bundledVersion: version)) }
                    try SteamDefaultTool.set($0, explicitChoice: true)
                }
                return tool
            }.value
            AppLog.note("default tool: Steam's default is \(tool)")
            return arm64
                ? String(localized: "ARM64 is Steam's default engine. Games it can't run go to WineCX.")
                : String(localized: "\(choice.release?.runner.releaseVersion ?? "WineCX") is Steam's default engine.")
        }
    }

    // The WineCX tool Steam's default goes to.
    nonisolated private static func winecxDefault(step: String, choice: DefaultEngineChoice) throws -> String {
        let installed = CompatToolList.installed().map(\.name)
        let resolved = choice == .arm64 ? SteamDefaultTool.winecxTool(installed: installed)
            : choice.release?.runner.tools.first.flatMap { SteamDefaultTool.explicitWinecxTool($0.name, installed: installed) }
        guard let tool = resolved else {
            throw StepFailure(step: step, detail: choice == .arm64
                ? String(localized: "Set up the WineCX engine first. Games the ARM64 engine can't run go to it.")
                : String(localized: "Set up the WineCX engine first."))
        }
        return tool
    }

    nonisolated static let rescanStep = String(localized: "Look for the Game Porting Toolkit")

    // Looks for a Game Porting Toolkit again and links or unlinks it in the WineCX engine
    // and in the runner copied from it, so both always carry the same Direct3D. With none on
    // this Mac, Apple's .dmg in Downloads is copied in first. Prefixes and saves are not touched.
    func rescanGameportingToolkit() async {
        guard canInstall else { return }
        // The toolkit is copied into the support folder, which the 3.0 move has to find untouched.
        let mayImport = MigrationLaunch.shared.refusal == nil
        await perform(from: Self.rescanStep, retryAfterStoppingLeftovers: { await self.rescanGameportingToolkit() }) { _ in
            let lock = try DeploymentContent.acquireInstallationLock()
            defer { lock.release() }
            try await requireInstallableContent(step: Self.rescanStep)
            let added = await Task.detached(priority: .userInitiated) {
                Self.addGameportingToolkit(downloads: { mayImport ? GPTKImport.candidates() : [] })
            }.value
            if let failure = added.failure {
                AppLog.note("status: toolkit import failed: \(failure)")
                // Nothing linked: show it as a failed step, not under "Done".
                if added.linked == nil { throw StepFailure(step: Self.rescanStep, detail: added.message) }
            }
            return added.message
        }
    }

    struct ToolkitAdded: Equatable {
        var linked: String?; var imported: URL?; var failure: String?
        // On this Mac but linked nowhere: no WineCX engine is set up yet.
        var found: String?

        nonisolated var message: String {
            linked.map { "Game Porting Toolkit linked from \($0)." }
                ?? failure.map { String(localized: "The Game Porting Toolkit wasn't added. \($0)") }
                ?? found.map { _ in String(localized: "Game Porting Toolkit added. It's used once the WineCX Engine is set up.") }
                ?? "Game Porting Toolkit not found."
        }
    }

    // Adding the toolkit to an engine set up without it: copy Apple's image in when there is
    // no toolkit yet, then relink the installed trees in place. A failed copy still relinks,
    // so the engine matches whatever toolkit is on disk.
    nonisolated static func addGameportingToolkit(
        located: () -> WinecxD3DMetal.Payload? = { WinecxD3DMetal.locate() },
        downloads: () -> [URL] = { GPTKImport.candidates() },
        importImage: (URL) throws -> WinecxD3DMetal.Payload = { try GPTKImport.importImage($0) },
        relink: () throws -> String? = { try SystemStatus.relinkGameportingToolkit() },
        hasEngine: () -> Bool = { FreeEngineStatus.capture(CrossOverSource.discover()).hasWinecx }
    ) -> ToolkitAdded {
        var added = ToolkitAdded()
        if located() == nil, let image = downloads().first {
            do {
                _ = try importImage(image)
                added.imported = image
            } catch {
                added.failure = error.localizedDescription
            }
        }
        do {
            added.linked = try relink()
        } catch {
            added.failure = error.localizedDescription
            return added
        }
        if added.linked == nil, let payload = located() {
            // With a WineCX Engine installed (as Status counts it), no link means the link failed.
            if hasEngine() {
                added.failure = added.failure ?? String(localized: "It couldn't be linked into the installed WineCX Engine.")
            } else {
                added.found = payload.libRoot.path(percentEncoded: false)
            }
        }
        return added
    }

    // Every WineCX release's tree, engine and runner, so each carries the same Direct3D.
    nonisolated static func winecxTrees(engines: URL = SupportPaths.engines,
                                        runners: URL = SupportPaths.runners) -> [URL] {
        FreeEngineWinecx.releases.flatMap { release in
            [SupportPaths.crossOverRoot(inBundle: FreeEngineWinecx.bundle(for: release, engines: engines)),
             SupportPaths.clonedRoot(forBuild: release.build, runners: runners)]
        }
    }

    nonisolated static func relinkGameportingToolkit(
        engines: URL = SupportPaths.engines,
        runners: URL = SupportPaths.runners,
        roots: [URL] = WinecxD3DMetal.searchRoots(),
        refresh: (URL, [URL]) -> WinecxD3DMetal.Payload? = { WinecxD3DMetal.refresh(root: $0, roots: $1) }
    ) throws -> String? {
        var linked: String?
        var failed: [String] = []
        for root in winecxTrees(engines: engines, runners: runners)
            where FileManager.default.fileExists(atPath: root.appending(path: "lib/wine").path(percentEncoded: false)) {
            if let payload = refresh(root, roots) {
                linked = linked ?? payload.libRoot.standardizedFileURL.path(percentEncoded: false)
            } else {
                failed.append(root.path(percentEncoded: false))
            }
        }
        if !failed.isEmpty, WinecxD3DMetal.locate(in: roots) != nil {
            let message = String(localized: "It couldn't be linked into the installed WineCX Engine.")
            throw StepFailure(step: rescanStep, detail: ([message] + failed).joined(separator: "\n"))
        }
        return linked
    }

    func fetchValveBinaries() async {
        guard canInstall else { return }
        await perform(from: ValveFetcher.Phase.verifying.label,
                      retryAfterStoppingLeftovers: { await self.fetchValveBinaries() }) { progress in
            let lock = try DeploymentContent.acquireInstallationLock()
            defer { lock.release() }
            try await requireInstallableContent(step: ValveFetcher.step)
            let result = try await ValveFetcher.run { progress($0.label) }
            return result.wroteNothing ? nil : String(localized: "Downloaded missing components.")
        }
    }

    private static let restartHint = String(localized: "Steam was stopped, so start it again.")

    private static let toolNotActivated =
        String(localized: "The compatibility tool was not set up because CrossOver is not activated.")

    private func requireInstallableContent(step: String) async throws {
        try await requireUnblockedContent()
        try await Task.detached(priority: .utility) { try RunnerInstaller.refuseIfBusy(step: step) }.value
    }

    private func requireUnblockedContent() async throws {
        let version = AppVersion.bundled
        let content = await Task.detached(priority: .utility) {
            DeploymentContent.current(version: version)
        }.value
        snapshot?.installContent = content
        guard !content.blocksInstallation else {
            throw StepFailure(step: SteamInstaller.step,
                              detail: String(localized: "Installation is blocked. Refresh Status and use the Bridgeplay app that installed this build."))
        }
    }

    // unattended: nobody pressed anything, so a Steam that opened since the decision to
    // install is left running and the install stops instead.
    // Steam's signature is broken and only another account can sign it again. The install
    // itself finished, so Setup carries on, but it shows as a failure until an install clears it.
    private(set) var sealWarning: String?

    func installIntoSteam(unattended: Bool = false, leaveClientRunning: Bool = false, holdBack: (Error) -> Bool = { _ in false }) async {
        if let refusal = MigrationLaunch.shared.refusal {
            setFailure(refusal)
            AppLog.note("run refused: install waits for the 3.0 folder move")
            return
        }
        sealWarning = nil
        var retry: (@MainActor () async -> Void)?
        if !unattended { retry = { @MainActor in await self.installIntoSteam(leaveClientRunning: leaveClientRunning) } }
        await perform(from: InstallPhase.checkingPayload.label, holdBack: holdBack,
                      retryAfterStoppingLeftovers: retry) { progress in
            let lock = try DeploymentContent.acquireInstallationLock()
            defer { lock.release() }
            let stopClient = unattended || leaveClientRunning ? SteamInstaller.leaveTheClient : SteamInstaller.stopTheClient
            let result = try await Task.detached(priority: .userInitiated) {
                // Only an install that changed Steam's signature tried a reset, so only it decides.
                let update = try await SteamInstaller.prepareArm64Update(progress: progress)
                return try SteamInstaller.run(holdingInstallationLock: true, arm64Update: update, stopClient: stopClient, unattended: unattended,
                                       onInputReset: { failed in
                                           Task { @MainActor in self.controllerResetFailures = failed }
                                       },
                                       report: { progress($0.label) })
            }.value

            var parts = [String(localized: "Bridgeplay successfully installed.")]
            if result.stoppedClient { parts.append(Self.restartHint) }
            let install = usableCrossOver
            let state = await Task.detached(priority: .userInitiated) {
                (runner: RunnerStore.state(),
                 payload: PayloadInspector.inspect(),
                 license: install.map { CrossOverLicense.check(crossOverRoot: $0.crossOverRoot) })
            }.value

            if let install, state.license?.licensed == true, state.runner == .none {
                progress(String(localized: "Setting up compatibility tool"))
                // A tool that came up is the expected case and goes unsaid. Failure
                // throws, and an unactivated CrossOver is reported below.
                _ = try await Task.detached(priority: .userInitiated) {
                    try RunnerSetup.run(from: install) { progress($0.label) }
                }.value
            } else if install != nil, state.license?.licensed == false, state.runner == .none {
                // Not a failure, Bridgeplay was installed but without a compatibility tool
                parts.append(Self.toolNotActivated)
            }

            // Fetch binaries from Valve
            let valve = try ValvePackageManifest.bundled()
            let needsValve = await Task.detached(priority: .utility) {
                valve.files.contains { Digest.sha256IfPresent(SupportPaths.bridge.appending(path: $0.bridgePath)) != $0.sha256 }
            }.value
            if needsValve {
                progress(String(localized: "Downloading missing components"))
                _ = try await ValveFetcher.run { progress($0.label) }
            }

            try await Task.detached(priority: .userInitiated) {
                try SteamInstaller.finish(result)
            }.value
            await SteamRepair.keepForOffline { progress($0.label) }

            // Set last, so a step that fails above is not read as a finished install.
            sealWarning = result.sealWarning
            return parts.joined(separator: " ")
        }
        if failure == nil {
            UserDefaults.standard.removeObject(forKey: SteamPatchKeeper.pausedKey)
            if let sealWarning { setFailure(sealWarning) }
        }
    }

    // MARK: Controller permission

    static let inputMonitoringPane =
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!

    static func openInputMonitoring() {
        AppLog.note("opening Input Monitoring settings")
        NSWorkspace.shared.open(inputMonitoringPane)
    }

    private static let controllerResetFailuresKey = "steamInputResetFailures"

    // What macOS refused to reset after the last install changed Steam's signature. Kept
    // across launches: until it is fixed, controllers stay silently blocked.
    var controllerResetFailures: [String] = UserDefaults.standard.stringArray(forKey: SystemStatus.controllerResetFailuresKey) ?? [] {
        didSet {
            if controllerResetFailures.isEmpty {
                UserDefaults.standard.removeObject(forKey: Self.controllerResetFailuresKey)
            } else {
                UserDefaults.standard.set(controllerResetFailures, forKey: Self.controllerResetFailuresKey)
                AppLog.note("controller permission: macOS kept \(controllerResetFailures.joined(separator: ", ")) for Steam")
            }
        }
    }

    // MARK: Signing identity

    // nil until checked.
    private(set) var signingIdentityReady: Bool?

    // Bridgeplay last signed Steam ad hoc (any process, the command line too), so macOS dropped
    // Steam's controller permission. Cleared once an install signs Steam with the identity.
    private(set) var steamSignedAdHoc = LocalSigning.steamSignedAdHoc()

    func refreshSigningIdentity() async {
        signingIdentityReady = await Task.detached(priority: .utility) { LocalSigning.existing() != nil }.value
        steamSignedAdHoc = LocalSigning.steamSignedAdHoc()
    }

    func trustThisMac() async {
        guard isIdle else { return }
        await perform(from: LocalSigning.step) { _ in
            _ = try await Task.detached(priority: .userInitiated) { try LocalSigning.ensure() }.value
            return String(localized: "Bridgeplay is trusted on this Mac. Controllers keep their permission after the next update.")
        }
        await refreshSigningIdentity()
    }

    // MARK: Keeping Bridgeplay in Steam

    var patchBanner: SteamPatchKeeper.Banner?
    @ObservationIgnored private var lastPatchCheck: Date?
    @ObservationIgnored private var lastAutoReapply: Date?
    @ObservationIgnored private var autoReapplyFailed = false
    @ObservationIgnored private var autoReapplying = false

    // Called at launch, when the app comes to the front and every few minutes. Re-applies
    // Bridgeplay on its own only while Steam and every game are closed; otherwise it shows
    // a banner with one button.
    func checkSteamPatch(trigger: String, setupShowing: Bool = false, now: Date = Date()) async {
        if let last = lastPatchCheck, now.timeIntervalSince(last) < SteamPatchKeeper.checkInterval { return }
        guard isIdle, !setupShowing else { return }
        lastPatchCheck = now
        let version = AppVersion.bundled
        let seen = await Task.detached(priority: .utility) { SteamPatchKeeper.capture(bundledVersion: version) }.value
        // Steam open under another macOS account doesn't block this user's config, so the
        // per-user check inside the follow decides.
        if defaultToolRetryPending {
            await followDefaultToolWhenIdle()
        }
        // Games' "Run With" choices made while Steam ran.
        await EngineSwitcher.shared.checkQueue()
        let decision = SteamPatchKeeper.decide(SteamPatchKeeper.Inputs(
            deployment: seen.deployment,
            previouslyDeployed: seen.previouslyDeployed,
            steamRunning: seen.steamRunning,
            gameRunning: seen.gameRunning,
            paused: UserDefaults.standard.bool(forKey: SteamPatchKeeper.pausedKey),
            installBlocked: snapshot?.installContent.blocksInstallation == true,
            lastAttempt: lastAutoReapply,
            lastAttemptFailed: autoReapplyFailed,
            now: now))

        switch decision {
        case .nothing:
            let deployment = seen.deployment
            let failed = autoReapplyFailed
            let app = SupportPaths.Steam.app
            let stands = await Task.detached(priority: .utility) {
                SteamPatchKeeper.failureStands(deployment, lastAttemptFailed: failed) {
                    SteamInstaller.sealIsIntact(app)
                }
            }.value
            if stands { return }
            if patchBanner != nil { AppLog.note("patch keeper (\(trigger)): Steam carries Bridgeplay again") }
            patchBanner = nil
            autoReapplyFailed = false
        case .ask(let kind, let blocker):
            let banner = SteamPatchKeeper.Banner(kind: kind, blocker: blocker)
            if banner != patchBanner { AppLog.note("patch keeper (\(trigger)): \(kind) waits, \(blocker)") }
            patchBanner = banner
        case .reapply(let kind):
            guard isIdle, !autoReapplying else { return }
            autoReapplying = true
            defer { autoReapplying = false }
            // A failure kept back for a retry that never ran is reported after all: it can
            // leave a Steam that still declares Bridgeplay but whose seal is broken.
            var heldBack: Error?
            var heldBackRun = generation
            await SteamPatchKeeper.reapply(kind) { retrying in
                await waitForSteamToSettle(trigger: trigger, retryingAfter: retrying ? heldBackRun : nil)
            } attempt: { number, mayRetry in
                // The wait gave the user time to start something of their own.
                guard isIdle else { return false }
                AppLog.note("patch keeper (\(trigger)): re-applying on its own, \(kind)\(number > 1 ? ", try \(number)" : "")")
                lastAutoReapply = Date()
                await installIntoSteam(unattended: true) { mayRetry && SteamPatchKeeper.isRetryable($0) }
                if lastRunError is SteamInstaller.ClientStarted {
                    // Not a failure: Steam opened in the meantime, so ask as if it had been open.
                    AppLog.note("patch keeper (\(trigger)): Steam opened before re-applying, asking instead")
                    clearFailure()
                    patchBanner = SteamPatchKeeper.Banner(kind: kind, blocker: .steamRunning)
                    // This try changed nothing, so an earlier held-back failure still stands.
                    heldBackRun = generation
                    return false
                }
                if failure == nil, let error = lastRunError {
                    AppLog.note("patch keeper (\(trigger)): Steam was still changing, trying again")
                    heldBack = error
                    heldBackRun = generation
                    return true
                }
                heldBack = nil
                settleReapply(kind)
                return false
            }
            // A run since then, or one still going (Repair Steam, an install, Remove
            // Everything), has its own outcome on show. A refresh is not a run.
            if let heldBack {
                if heldBackRun == generation, !runInFlight {
                    AppLog.note("patch keeper (\(trigger)): no later try ran, reporting the held-back failure")
                    record(heldBack)
                    settleReapply(kind)
                } else {
                    AppLog.note("patch keeper (\(trigger)): another run followed, dropping the held-back failure")
                }
            }
        }
    }

    // False when Steam.app is still changing after the wait, or no longer needs Bridgeplay
    // put back (Steam or a game started, or the user installed it meanwhile). A retry goes
    // ahead even when the plist still declares Bridgeplay, since a failed try can leave it
    // there with the signature broken, but only if no run (Repair Steam, Remove Everything)
    // has happened since the try that failed.
    private func waitForSteamToSettle(trigger: String, retryingAfter failedRun: Int?) async -> Bool {
        let app = SupportPaths.Steam.app
        let settled = await SteamPatchKeeper.waitForSteamToSettle {
            await Task.detached(priority: .utility) { SteamPatchKeeper.lastChange(in: app) }.value
        }
        guard settled else {
            AppLog.note("patch keeper (\(trigger)): Steam.app is still changing, trying again later")
            return false
        }
        let version = AppVersion.bundled
        let seen = await Task.detached(priority: .utility) { SteamPatchKeeper.capture(bundledVersion: version) }.value
        // Repair Steam may have paused the keeper while it waited.
        let paused = UserDefaults.standard.bool(forKey: SteamPatchKeeper.pausedKey)
        let installBlocked = snapshot?.installContent.blocksInstallation == true
        let decision = SteamPatchKeeper.decide(SteamPatchKeeper.Inputs(
            deployment: seen.deployment,
            previouslyDeployed: seen.previouslyDeployed,
            steamRunning: seen.steamRunning,
            gameRunning: seen.gameRunning,
            paused: paused,
            installBlocked: installBlocked))
        if case .reapply = decision { return true }
        if let failedRun, failedRun == generation, !runInFlight, seen.previouslyDeployed,
           !paused, !installBlocked, !seen.steamRunning, !seen.gameRunning {
            return true
        }
        AppLog.note("patch keeper (\(trigger)): nothing to re-apply after waiting for Steam, \(decision)")
        return false
    }

    func reapplyFromBanner() async {
        guard isIdle, let banner = patchBanner, banner.canApply else { return }
        AppLog.note("patch keeper: re-applying on request, \(banner.kind)")
        let wasRunning = await Task.detached(priority: .userInitiated) { SteamBundle.isRunning }.value
        await installIntoSteam()
        settleReapply(banner.kind)
        if failure == nil, wasRunning {
            let stillRunning = await Task.detached(priority: .userInitiated) { SteamBundle.isRunning }.value
            if !stillRunning { NSWorkspace.shared.open(SupportPaths.Steam.app) }
        }
    }

    private func settleReapply(_ kind: SteamPatchKeeper.Kind) {
        autoReapplyFailed = failure != nil
        if autoReapplyFailed {
            AppLog.note("patch keeper: re-apply failed")
            patchBanner = SteamPatchKeeper.Banner(kind: kind, blocker: .lastTryFailed)
        } else {
            patchBanner = nil
            outcome = kind == .removedBySteam
                ? String(localized: "Steam updated, so Bridgeplay put itself back into Steam.")
                : String(localized: "Bridgeplay updated its files in Steam.")
        }
    }

    func setUpdateBlock(_ blocked: Bool) async {
        await perform(from: blocked ? String(localized: "Blocking Steam client updates")
                                    : String(localized: "Allowing Steam client updates")) { _ in
            if blocked {
                try UpdateBlock.write()
                return String(localized: "Steam client updates are blocked.")
            }

            try UpdateBlock.remove()
            return String(localized: "Steam client updates are allowed.")
        }
    }

    func repairSteam() async {
        await perform(from: RepairPhase.checking.label,
                      retryAfterStoppingLeftovers: { await self.repairSteam() }) { progress in
            let lock = try DeploymentContent.acquireInstallationLock()
            defer { lock.release() }
            let result = try await SteamRepair.run(report: { progress($0.label) })
            UserDefaults.standard.set(true, forKey: SteamPatchKeeper.pausedKey)
            AppLog.note("patch keeper: paused until Bridgeplay is installed again")

            var parts = [String(localized: "Steam restored to its original state.")]
            if result.stoppedClient { parts.append(Self.restartHint) }
            return parts.joined(separator: " ")
        }
    }

    func resetControllerPermission() async {
        await perform(from: String(localized: "Resetting Steam's controller permission")) { _ in
            let lock = try DeploymentContent.acquireInstallationLock()
            defer { lock.release() }
            let failed = SteamInstaller.failedInputAccessResets()
            controllerResetFailures = failed
            guard failed.isEmpty else {
                throw StepFailure(
                    step: String(localized: "Reset controller permission"),
                    detail: String(localized: "macOS did not reset \(failed.joined(separator: ", ")) for Steam.")
                )
            }
            try SteamInstaller.acknowledgeInputReset()
            return SteamBundle.isRunning
                ? String(localized: "Controller permission reset. Restart Steam so macOS asks again.")
                : String(localized: "Controller permission reset. macOS asks again when Steam starts.")
        }
    }

    // Remove Everything: the plan sheet first, then the checklist sheet.
    var uninstallPlan: UninstallPlan?
    var uninstallChecklist: UninstallChecklist?
    var isPlanningUninstall = false

    func planUninstall() async {
        guard !isPlanningUninstall else { return }
        isPlanningUninstall = true
        defer { isPlanningUninstall = false }
        uninstallChecklist = nil
        uninstallPlan = await Task.detached(priority: .userInitiated) {
            UninstallPlan.make(paths: .live)
        }.value
    }

    func verifyUninstall() async {
        guard uninstallChecklist != nil else { return }
        let verification = await Task.detached(priority: .userInitiated) {
            UninstallVerification.run(paths: .live)
        }.value
        uninstallChecklist?.verification = verification
    }

    func removeEverything(plan: UninstallPlan, trashing: Set<String>) async {
        uninstallPlan = nil
        let picked = plan.prefixes.map(\.prefix).filter { trashing.contains($0.id) }
        await perform(from: UninstallPhase.stoppingClient.label,
                      retryAfterStoppingLeftovers: { await self.removeEverything(plan: plan, trashing: trashing) }) { progress in
            defaultToolRetryPending = false
            let result = try await Uninstall.run(leftovers: .live, report: { progress($0.label) }, trashPrefixes: picked)
            let paths = UninstallPaths.live
            let checklist = await Task.detached(priority: .userInitiated) {
                UninstallChecklist.make(plan: plan, outcome: result, paths: paths,
                                        verification: .run(paths: paths))
            }.value
            AppLog.note("uninstall: verify \(checklist.verification.passed ? "passed" : "failed")")
            uninstallChecklist = checklist

            let summary = result.partialRemoval ?? (result.steamNeedsRedownload
                ? String(localized: "Bridgeplay has been removed. Steam could not be restored. Reinstall Steam from steampowered.com before using it again.")
                : String(localized: "Bridgeplay has been removed."))
            return [summary, result.keptGamefixesNote].compactMap { $0 }.joined(separator: " ")
        }
    }

    func refresh() async {
        isRefreshing = true
        defer { isRefreshing = false }

        let version = AppVersion.bundled
        let captured = await Task.detached(priority: .userInitiated) {
            StatusSnapshot.capture(bundledVersion: version)
        }.value
        await EngineSwitcher.shared.refreshConfig()
        snapshot = captured
        EngineNudge.settle(captured.recentLaunches)
        AppLog.note(captured)
        if !captured.installContent.blocksInstallation { CJKFonts.fetchIfNeeded() }
        await refreshSigningIdentity()
        await refreshRunnerStorage(cleanTemplates: !captured.installContent.blocksInstallation)
        await refreshLeftoverPrefixes()
    }

    func refreshLeftoverPrefixes() async {
        let found = await Task.detached(priority: .utility) { LeftoverPrefixes.load() }.value
        // A Keep made while this scan ran still holds
        let kept = LeftoverPrefixes.kept()
        leftoverPrefixes = found.filter { !kept.contains($0.id) }
    }

    // What the dialog names, so a scan that ends while it's open can't add to it
    @ObservationIgnored private var leftoversToTrash: [LeftoverPrefix] = []
    private(set) var trashingLeftovers = false

    func askToTrashLeftoverPrefixes() {
        leftoversToTrash = leftoverPrefixes
        pendingConfirmation = .trashLeftoverPrefixes
    }

    // Only to the Trash: a prefix can hold a game's only saves.
    func trashLeftoverPrefixes() async {
        guard !trashingLeftovers else { return }
        let items = leftoversToTrash
        leftoversToTrash = []
        trashingLeftovers = true
        defer { trashingLeftovers = false }
        let errors = await Task.detached(priority: .userInitiated) { () -> [Error] in
            // A game reinstalled since the scan keeps its prefix
            guard let still = LeftoverPrefixes.currentIDs() else {
                AppLog.note("leftover prefix: libraryfolders.vdf unreadable, nothing moved")
                return [StepFailure(
                    step: String(localized: "Move to Trash"),
                    detail: String(localized: "Steam's library list couldn't be read, so nothing was moved."))]
            }
            return items.compactMap { item -> Error? in
                guard still.contains(item.id) else {
                    AppLog.note("leftover prefix: \(item.prefix.appID) is installed again, kept")
                    return nil
                }
                do {
                    try PrefixTools.delete(item.prefix)
                    AppLog.note("leftover prefix: moved \(item.prefix.root.path(percentEncoded: false)) to the Trash")
                    return nil
                } catch {
                    return error
                }
            }
        }.value
        if let error = errors.first { setFailure(error) }
        await refreshLeftoverPrefixes()
    }

    func keepLeftoverPrefixes() {
        LeftoverPrefixes.keep(leftoverPrefixes.map(\.id))
        let ids = leftoverPrefixes.map(\.prefix.appID).joined(separator: " ")
        AppLog.note("leftover prefix: kept \(ids)")
        leftoverPrefixes = []
    }

    // The hero's Steam state and the last-launch card only: no engine or Steam bundle checks.
    func refreshHealth() async {
        guard let current = snapshot else { return }
        var deployed: String?
        if case .installed(let version) = current.steam { deployed = version }
        let patch = SteamHealthStore.patchBuild(deployed: deployed)
        let (health, runningHere, launches) = await Task.detached(priority: .userInitiated) {
            (SteamHealthStore.read(installedPatch: patch), SteamBundle.isRunningForThisUser, LastLaunch.scan())
        }.value
        snapshot?.health = health
        snapshot?.steamRunningHere = runningHere
        snapshot?.recentLaunches = launches
        EngineNudge.settle(launches)
        // A game uninstalled in Steam while Bridgeplay was in the background
        await refreshLeftoverPrefixes()
    }

    func openSteam() {
        NSWorkspace.shared.open(SupportPaths.Steam.app)
    }

    // Writes only the paused file in the support folder; Steam reads it at its next start.
    func setSteamPaused(_ paused: Bool) async {
        do {
            try SteamHealthStore.setPaused(paused)
            AppLog.note(paused ? "steam: paused at the next start" : "steam: resumed at the next start")
        } catch {
            setFailure(error)
        }
        await refreshHealth()
    }

    // After the breaker tripped. Only with this user's Steam closed: a running Steam still
    // holds its boot record.
    func tryAgainInSteam() async {
        let running = await Task.detached(priority: .userInitiated) { SteamBundle.isRunningForThisUser }.value
        if running {
            setFailure(String(localized: "Quit Steam first, then choose Try Again."))
            await refreshHealth()
            return
        }
        do {
            try SteamHealthStore.clearStrikes()
            AppLog.note("steam: breaker strikes cleared by Try Again")
        } catch {
            setFailure(error)
        }
        await refreshHealth()
    }

    private(set) var runnerSizes: [String: Int64] = [:]
    private(set) var templateSizes: [String: [CompatTool.Flavor: Int64]] = [:]
    private(set) var templateCleanupFailure: String?
    private(set) var bridgeCopyBytes: Int64 = 0

    func refreshRunnerStorage(
        runners: URL = SupportPaths.runners, libraries: [SteamLibrary] = PrefixStore.libraries(),
        cleanTemplates: Bool = true,
        acquireInstallationLock: @escaping @Sendable () throws -> DeploymentContent.InstallationLock = {
            try DeploymentContent.acquireInstallationLock()
        }
    ) async {
        let known = runnerSizes
        let measured = await Task.detached(priority: .utility) {
            let failures: [StepFailure]
            if cleanTemplates, let lock = try? acquireInstallationLock() {
                defer { lock.release() }
                RunnerInstaller.removeLeftoverRemovals(runners: runners)
                failures = RunnerInstaller.removeStalePrefixTemplates(
                    runners: runners, libraries: libraries, reportBusy: false)
            } else {
                failures = []
            }
            var sizes: [String: Int64] = [:]
            var templates: [String: [CompatTool.Flavor: Int64]] = [:]
            let bridgeCopies = libraries.reduce(Int64(0)) { total, library in
                let folder = library.compatdata.appending(path: SupportPaths.prefixTemplateFolder)
                var info = stat()
                guard lstat(folder.path(percentEncoded: false), &info) == 0,
                    info.st_mode & S_IFMT == S_IFDIR else { return total }
                return total + PrefixStore.directoryBytes(
                    folder.appending(path: SupportPaths.bridgeCacheFolder), metric: .allocated)
            }
            for build in RunnerStore.clonedBuilds(in: runners) {
                sizes[build] = known[build] ?? RunnerStore.cloneSize(forBuild: build, runners: runners)
                templates[build] = libraries.reduce(into: [:]) { totals, library in
                    let folder = library.compatdata.appending(path: SupportPaths.prefixTemplateFolder)
                    var info = stat()
                    guard lstat(folder.path(percentEncoded: false), &info) == 0,
                        info.st_mode & S_IFMT == S_IFDIR else { return }
                    for flavor in CompatTool.Flavor.allCases {
                        let template = SupportPaths.prefixTemplate(forBuild: build, flavor: flavor, in: library)
                        totals[flavor, default: 0] += PrefixStore.directoryBytes(template, metric: .allocated)
                    }
                }
            }
            return (sizes, templates, failures, bridgeCopies)
        }.value
        runnerSizes = measured.0
        templateSizes = measured.1
        templateCleanupFailure = measured.2.isEmpty ? nil : measured.2.map(\.detail).joined(separator: "\n")
        bridgeCopyBytes = measured.3
    }
}
