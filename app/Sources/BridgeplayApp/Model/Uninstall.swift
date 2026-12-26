import Foundation
import ServiceManagement

enum UninstallPhase: Sendable {
    case stoppingClient
    case detaching
    case restoring(RepairPhase)
    case removing
    case finished

    var label: String {
        switch self {
        case .stoppingClient: String(localized: "Stopping Steam")
        case .detaching: String(localized: "Detaching from Steam")
        case .restoring(let phase): phase.label
        case .removing: String(localized: "Removing files")
        case .finished: String(localized: "Done")
        }
    }
}

struct UninstallOutcome: Sendable {
    let steamInstalled: Bool
    let restoredValveSignature: Bool
    let removed: [String]
    var unreachableSteam: [URL] = []
    // Where the user's own game fixes were moved, when there were any.
    var keptGamefixes: URL?
    // Steam's default compatibility tool was ours and was put back or cleared.
    var restoredDefaultTool = false
    // Prefixes the user picked, now in the Trash, and the ones that could not be moved.
    var trashed: [UninstallItem] = []
    var trashedPrefixes: [String] = []
    var notTrashed: [UninstallItem] = []
    // The login item macOS would not turn off.
    var loginItem: UninstallItem?

    var steamNeedsRedownload: Bool { steamInstalled && !restoredValveSignature }

    var keptGamefixesNote: String? {
        keptGamefixes.map {
            String(localized: "Your own game fixes were kept in \($0.path(percentEncoded: false)).")
        }
    }

    var partialRemoval: String? {
        guard !unreachableSteam.isEmpty else { return nil }
        return unreachableSteam.map {
            String(localized: "Bridgeplay has been partially removed, because Steam at \($0.path(percentEncoded: false)) cannot be found. Delete that copy of Steam and reinstall it to fully remove Bridgeplay.")
        }.joined(separator: "\n\n")
    }
}

enum Uninstall {
    static let step = String(localized: "Remove Bridgeplay")

    static func confirmation(modifications: SteamModifications = .shared) -> String {
        let missing = ((try? modifications.paths()) ?? []).filter { SupportPaths.Steam.isUnreachable($0) }
        guard !missing.isEmpty else {
            return String(localized: "Your games stay.")
        }
        return missing.map {
            String(localized: "Steam at \($0.path(percentEncoded: false)) isn't connected, so it keeps Bridgeplay.")
        }.joined(separator: "\n\n")
    }

    // The stopper runs after the download, right before Steam is replaced.
    typealias Repair = @Sendable (URL, SteamInstaller.ClientStopper, @escaping @Sendable (RepairPhase) -> Void) async throws -> Void

    // What Bridgeplay leaves outside the folders `directories` names, and where the user's own
    // game fixes go. No default in run(): the live paths are this Mac's, so tests name theirs.
    struct Leftovers: Sendable {
        var gamefixes: URL
        // The same folder under the name before 3.0, when the migration left one behind.
        var legacyGamefixes: URL?
        var keptGamefixes: URL
        var steamConfig: URL
        var defaultToolBackup: URL
        var files: [URL]
        var steamRunning: @Sendable () -> Bool
        // The password of Bridgeplay's signing keychain, kept in the login keychain.
        var forgetSigning: @Sendable () -> Void = {}
        var busyRunner: @Sendable () -> RunnerActivity? = { nil }
        // Login items: unloaded, then removed with `files`.
        var launchAgents: [URL] = []
        var unloadAgent: @Sendable (URL) -> Void = { _ in }
        // Settings › Check Steam in the Background, registered from inside the app (BackgroundItem).
        var unregisterLoginItem: @Sendable () throws -> Void = {}
        // An uninstall that stops half way must not be undone by the patch keeper.
        var pausePatchKeeper: @Sendable () -> Void = {}

        static var live: Leftovers {
            Leftovers(
                gamefixes: UninstallPaths.liveGamefixes.current,
                legacyGamefixes: UninstallPaths.liveGamefixes.legacy,
                keptGamefixes: SupportPaths.keptGamefixes,
                steamConfig: SteamDefaultTool.config,
                defaultToolBackup: SteamDefaultTool.backup,
                files: [SupportPaths.homeDir, SupportPaths.legacyHomeDir],
                steamRunning: { SteamBundle.isRunningForThisUser },
                forgetSigning: { LocalSigning.forgetPrivateKeychain() },
                busyRunner: { RunnerInstaller.activity() },
                launchAgents: UninstallPaths.live.ourLaunchAgents(),
                unloadAgent: { agent in
                    _ = try? Shell.run("/bin/launchctl", ["bootout", "gui/\(getuid())", agent.path(percentEncoded: false)])
                },
                unregisterLoginItem: {
                    UserDefaults.standard.set(BackgroundCheck.Mode.off.rawValue, forKey: BackgroundCheck.modeKey)
                    let agent = SMAppService.agent(plistName: BackgroundItem.plistName)
                    if agent.status == .enabled || agent.status == .requiresApproval { try agent.unregister() }
                },
                pausePatchKeeper: { SteamPatchKeeper.pause() })
        }
    }

    static func run(
        app: URL = SupportPaths.Steam.app,
        innerPlist: URL = SupportPaths.Steam.innerInfoPlist,
        updateBlocks: [URL] = UpdateBlock.paths,
        legacyCompat: URL = SupportPaths.Steam.legacyCompat,
        compatTools: [URL] = SupportPaths.Steam.ourTools(),
        directories: [URL] = [
            SupportPaths.support,
            SupportPaths.caches,
            SupportPaths.legacyApplicationSupport,
            SupportPaths.legacyCaches,
        ],
        libraries: [SteamLibrary] = PrefixStore.libraries(),
        modifications: SteamModifications = .shared,
        lockFolder: URL = SupportPaths.applicationSupport,
        leftovers: Leftovers,
        report: @escaping @Sendable (UninstallPhase) -> Void = { _ in },
        repair: Repair? = nil,
        stop: @escaping SteamInstaller.ClientStopper = { app, onStopping in try SteamBundle.stopClient(app: app, step: step, onStopping: onStopping) },
        verifySignature: (URL) throws -> Void = { try SteamRepair.verifyValveSignature($0) },
        // Only the prefixes the user picked; they go to the Trash, never deleted outright.
        trashPrefixes: [WinePrefix] = [],
        trash: @escaping PrefixTools.Trash = PrefixTools.systemTrash
    ) async throws -> UninstallOutcome {
        let lock = try DeploymentContent.acquireInstallationLock(in: lockFolder, steamFolder: nil)
        defer { lock.release() }
        try refuseRunningGame(leftovers)
        // Checked before each stop: a game can start during a restore's download.
        let quitSteam: SteamInstaller.ClientStopper = { app, onStopping in
            do {
                try refuseRunningGame(leftovers)
                return try stop(app, onStopping)
            } catch { throw QuitRefused(reason: error) }
        }
        try modifications.prepare()
        let tracked = try modifications.paths()
        let targets = Set((tracked + [app]).map { $0.standardizedFileURL.path }).sorted()
            .map { URL(filePath: $0, directoryHint: .notDirectory) }
        // The Steam the patch keeper looks after.
        let selected = URL(filePath: app.standardizedFileURL.path, directoryHint: .notDirectory).resolvingSymlinksInPath()
        var checkedClient = false
        var missing: [URL] = []
        // Without Valve's signature: recorded until the end, so a try after a failure restores them.
        var unsigned: [URL] = []
        var failures: [any Error] = []

        for target in targets {
            do {
                let bundleLock = try DeploymentContent.acquireSteamLock(for: target, holding: lock)
                defer { bundleLock.release() }
                switch try SteamModifications.inspect(target) {
                case .unreachable:
                    if tracked.contains(target) { missing.append(target) }
                    continue
                case .clean where tracked.contains(target) && SteamModifications.awaitsRestore(target, verify: verifySignature):
                    break
                case .absent, .clean:
                    if tracked.contains(target), try !modifications.retireIfClean(target) {
                        throw StepFailure(step: step, detail: String(localized: "Steam could not be fully restored. Please run Repair Steam again."))
                    }
                    continue
                case .modified: break
                }
                try modifications.mark(target)
                _ = try quitSteam(target) { report(.stoppingClient) }
                checkedClient = true
                report(.detaching)
                _ = try detach(from: target, innerPlist: innerPlist, updateBlocks: updateBlocks,
                               onDetached: { if target.resolvingSymlinksInPath() == selected { leftovers.pausePatchKeeper() } })
                var signed = true
                do {
                    if let repair {
                        try await repair(target, quitSteam) { report(.restoring($0)) }
                    } else {
                        _ = try await SteamRepair.run(app: target, innerPlist: innerPlist,
                                                     updateBlocks: updateBlocks, modifications: modifications,
                                                     stopClient: quitSteam,
                                                     busyRunner: { nil },
                                                     report: { report(.restoring($0)) })
                    }
                } catch let error as SteamInstaller.ClientStarted {
                    throw error
                } catch let refused as QuitRefused {
                    throw refused
                } catch { signed = false }
                if !signed, try SteamModifications.inspect(target) == .clean,
                   SteamModifications.awaitsRestore(target, verify: verifySignature) {
                    unsigned.append(target)
                    continue
                }
                guard try modifications.retireIfClean(target) else {
                    throw StepFailure(step: step, detail: String(localized: "Steam could not be fully restored. Please run Repair Steam again."))
                }
            } catch let error as SteamInstaller.ClientStarted {
                throw error
            } catch let refused as QuitRefused {
                failures.forEach { AppLog.note("uninstall: \($0.localizedDescription)") }
                throw refused.reason
            } catch {
                if let refusal = error as? WriteRefused {
                    failures.append(refusal)
                } else {
                    failures.append(StepFailure(step: step,
                                                detail: "\(target.path(percentEncoded: false)): \(error.localizedDescription)"))
                }
            }
        }

        if failures.count == 1 { throw failures[0] }
        if !failures.isEmpty {
            throw StepFailure(step: step, detail: failures.map(\.localizedDescription).joined(separator: "\n"))
        }
        if !checkedClient {
            let bundleLock = try DeploymentContent.acquireSteamLock(for: app, holding: lock)
            defer { bundleLock.release() }
            try refuseRunningGame(leftovers)
            do {
                _ = try stop(app) { report(.stoppingClient) }
            } catch is SteamBundle.OpenInAnotherAccount {
                // Steam.app is left as it is from here on, and another account's Steam does
                // not use this account's files.
            }
        }
        // Also when the restore's download failed, which skips the check before its stop.
        try refuseRunningGame(leftovers)
        // Also when Steam had already lost Bridgeplay, which the keeper would put back.
        leftovers.pausePatchKeeper()
        guard !leftovers.steamRunning() else { throw SteamInstaller.ClientStarted() }
        _ = try SteamRepair.clearInsert(at: innerPlist)
        guard !leftovers.steamRunning() else { throw SteamInstaller.ClientStarted() }
        _ = try UpdateBlock.remove(from: updateBlocks)
        // Before the support folder, which holds the backup, goes: a default naming a tool
        // that is about to be deleted would leave Steam pointing at nothing.
        let restoredDefault = try SteamDefaultTool.restore(
            in: leftovers.steamConfig, backup: leftovers.defaultToolBackup, steamRunning: leftovers.steamRunning)
        try SteamDefaultTool.removeGameEntries(in: leftovers.steamConfig, steamRunning: leftovers.steamRunning)
        report(.removing)
        // Steam has quit by now, so no game holds these.
        var trashed: [UninstallItem] = []
        var trashedPrefixes: [String] = []
        var notTrashed: [UninstallItem] = []
        for prefix in trashPrefixes {
            let bytes = PrefixStore.directoryBytes(prefix.root)
            do {
                try PrefixTools.delete(prefix, trash: trash)
                trashed.append(UninstallItem(url: prefix.root, bytes: bytes))
                trashedPrefixes.append(prefix.id)
                AppLog.note("uninstall: moved \(prefix.root.path(percentEncoded: false)) to the Trash")
            } catch {
                notTrashed.append(UninstallItem(url: prefix.root, bytes: bytes, note: error.localizedDescription))
            }
        }
        let kept = try keepGamefixes(leftovers.gamefixes, in: leftovers.keptGamefixes)
        if let legacy = leftovers.legacyGamefixes {
            _ = try keepGamefixes(legacy, in: leftovers.keptGamefixes)
        }
        leftovers.launchAgents.forEach(leftovers.unloadAgent)
        var loginItem: UninstallItem?
        do {
            try leftovers.unregisterLoginItem()
        } catch {
            AppLog.note("uninstall: login item stays: \(error.localizedDescription)")
            loginItem = UninstallItem(
                url: Bundle.main.bundleURL.appending(path: "Contents/Library/LaunchAgents/\(BackgroundItem.plistName)"),
                note: String(localized: "Still opens at login: \(error.localizedDescription). Turn it off in System Settings › General › Login Items."))
        }
        AppLog.stopMakingFolder()
        var removed = try remove(
            legacyCompat: legacyCompat, compatTools: compatTools,
            directories: directories + leftovers.files + leftovers.launchAgents
        )
        leftovers.forgetSigning()
        removed += try removeSteamDLLLinks(to: legacyCompat, in: libraries)
        let templateFailures = RunnerInstaller.removePrefixTemplates(
            keeping: [], libraries: libraries, removingFolder: true)
        if !templateFailures.isEmpty {
            throw StepFailure(step: step, detail: templateFailures.map(\.detail).joined(separator: "\n"))
        }
        for target in unsigned { try modifications.retireIfClean(target) }
        // The record of modified bundles is kept while one is out of reach, so a later
        // removal still finds it.
        if missing.isEmpty, try modifications.paths().isEmpty {
            removed += try removeItems([modifications.file] + [modifications.legacyFile].compactMap { $0 })
        }
        report(.finished)
        return UninstallOutcome(
            steamInstalled: checkedClient,
            restoredValveSignature: unsigned.isEmpty,
            removed: removed,
            unreachableSteam: missing,
            keptGamefixes: kept,
            restoredDefaultTool: restoredDefault,
            trashed: trashed,
            trashedPrefixes: trashedPrefixes,
            notTrashed: notTrashed,
            loginItem: loginItem
        )
    }

    // Every copy is the same running Steam, so this ends the removal; the next try carries on.
    private struct QuitRefused: Error {
        let reason: any Error
    }

    // Quitting Steam can take a running game with it, and its runner is deleted later.
    private static func refuseRunningGame(_ leftovers: Leftovers) throws {
        guard let busy = leftovers.busyRunner() else { return }
        throw busy.refusal(
            step: step,
            plain: String(localized: "A game or Wine tool is running on build \(busy.build). Quit it before removing Bridgeplay."),
            named: String(localized: "A game or Wine tool is running on build \(busy.builds): \(busy.names). Quit it before removing Bridgeplay."))
    }

    // `onDetached` runs as soon as Steam no longer loads Bridgeplay, even if a later step fails.
    static func detach(from app: URL, innerPlist: URL, updateBlocks: [URL],
                       onDetached: () -> Void = {},
                       steamClosed: () -> Bool = SteamInstaller.steamStaysClosed) throws -> Bool {
        let files = FileManager.default
        let plist = app.appending(path: "Contents/Info.plist")
        let dylib = app.appending(path: "Contents/MacOS/\(SupportPaths.dylibName)")
        let executable = app.appending(path: "Contents/MacOS/steam_osx")

        _ = try SteamRepair.clearInsert(at: innerPlist)
        _ = try UpdateBlock.remove(from: updateBlocks)

        let cleared = try SteamRepair.clearInsert(at: plist)
        onDetached()
        var droppedDylib = false
        do {
            if files.fileExists(atPath: dylib.path(percentEncoded: false)) {
                try files.removeItem(at: dylib)
                droppedDylib = true
            }

            guard cleared || droppedDylib else { return false }

            try SteamInstaller.adHocSign(executable, step: step, steamClosed: steamClosed)
            try SteamInstaller.adHocSign(app, step: step, steamClosed: steamClosed)
        } catch {
            // Signing a Steam that opened meanwhile can get it killed, so it is left alone;
            // checked before each, since the first can pause for a retry.
            if cleared || droppedDylib {
                for target in [executable, app] where steamClosed() {
                    try? SteamInstaller.adHocSign(target, step: step, steamClosed: steamClosed)
                }
            }
            throw error
        }
        return true
    }

    static func remove(legacyCompat: URL, compatTools: [URL], directories: [URL]) throws -> [String] {
        try removeItems([legacyCompat] + compatTools + directories)
    }

    private static func removeItems(_ targets: [URL]) throws -> [String] {
        let files = FileManager.default
        var removed: [String] = []

        for target in targets {
            let path = target.path(percentEncoded: false)
            guard files.fileExists(atPath: path) else { continue }
            try WriteRefused.catching(path) { try files.removeItem(at: target) }
            removed.append(target.lastPathComponent)
        }
        return removed
    }

    // A folder with anything in it besides Finder's .DS_Store is worth keeping.
    static func hasGamefixes(_ folder: URL) -> Bool {
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        return entries.contains { $0 != ".DS_Store" }
    }

    // The user's own overrides are theirs: they are moved out of the folder about to be
    // deleted rather than deleted with it. An empty folder is not worth keeping. A previous
    // removal's copy is never overwritten; this one gets a dated name beside it.
    static func keepGamefixes(_ gamefixes: URL, in kept: URL, now: Date = Date()) throws -> URL? {
        let files = FileManager.default
        guard hasGamefixes(gamefixes) else { return nil }
        var destination = kept
        if files.fileExists(atPath: destination.path(percentEncoded: false)) {
            let format = DateFormatter()
            format.locale = Locale(identifier: "en_US_POSIX")
            format.dateFormat = "yyyy-MM-dd HH.mm.ss"
            let stamp = format.string(from: now)
            let base = "\(kept.lastPathComponent) \(stamp)"
            destination = kept.deletingLastPathComponent().appending(path: base)
            // Two moves in the same second (current and legacy fixes) each get their own folder.
            var count = 2
            while UninstallPaths.exists(destination) {
                destination = kept.deletingLastPathComponent().appending(path: "\(base) \(count)")
                count += 1
            }
        }
        try WriteRefused.catching(destination) { try files.moveItem(at: gamefixes, to: destination) }
        AppLog.note("uninstall: kept the user's game fixes in \(destination.path(percentEncoded: false))")
        return destination
    }

    // Links the run script made point at legacycompat. Anything else at that name is left alone.
    static func removeSteamDLLLinks(to legacyCompat: URL, in libraries: [SteamLibrary]) throws -> [String] {
        let files = FileManager.default
        let target = legacyCompat.appending(path: "Steam.dll").path(percentEncoded: false)
        var removed: [String] = []
        for library in libraries {
            let link = library.steamapps.appending(path: "common/Steam.dll")
            let path = link.path(percentEncoded: false)
            guard (try? files.destinationOfSymbolicLink(atPath: path)) == target else { continue }
            try WriteRefused.catching(path) { try files.removeItem(at: link) }
            removed.append(link.lastPathComponent)
        }
        return removed
    }
}
