// 'Install' logic for the Steam patch componen

import BridgeplayInstallerCore
import Foundation

enum InstallPhase: Sendable {
    case checkingPayload
    case stagingBridge
    case preflight
    case stoppingClient
    case copyingDylib
    case installingSignatures
    case installingOverlayShim
    case settingInsert
    case signing
    case registering
    case finished

    var label: String {
        switch self {
        case .checkingPayload: String(localized: "Preparing")
        case .stagingBridge: String(localized: "Staging components")
        case .preflight: String(localized: "Checking Steam")
        case .stoppingClient: String(localized: "Stopping Steam")
        case .copyingDylib: String(localized: "Installing")
        case .installingSignatures: String(localized: "Installing signatures")
        case .installingOverlayShim: String(localized: "Installing components")
        case .settingInsert: String(localized: "Configuring Steam")
        case .signing: String(localized: "Signing")
        case .registering: String(localized: "Finishing up")
        case .finished: String(localized: "Done")
        }
    }
}

struct InstallOutcome: Sendable {
    let stoppedClient: Bool
    let version: String
    let build: DeploymentContent.Build
    let signatureDatabases: Int
    let backedUpPlist: Bool
    // Input access services macOS refused to reset after Steam's signature changed. nil when
    // the signature didn't change, so no reset ran.
    var failedInputResets: [String]?
    // Steam's signature is broken and only another account can sign it again.
    var sealWarning: String?
}

enum SteamInstaller {
    static let step = String(localized: "Install Bridgeplay")

    typealias ClientStopper = @Sendable (URL, () -> Void) throws -> Bool
    typealias BundleRegistrar = @Sendable (URL) -> Void

    static let stopTheClient: ClientStopper = { app, onStopping in
        try SteamBundle.stopClient(app: app, step: step, onStopping: onStopping)
    }

    // For an install nobody asked for: it was decided while Steam was closed, and checking
    // again here, under the installation lock, keeps a Steam opened since then running.
    static let leaveTheClient: ClientStopper = { _, _ in
        if SteamBundle.isRunning { throw ClientStarted() }
        return false
    }

    struct ClientStarted: LocalizedError {
        var errorDescription: String? {
            String(localized: "Steam opened while Bridgeplay was getting ready to update it, so Steam was left alone.")
        }
    }

    // Typed so Setup can offer Repair Steam for it.
    struct ForeignInsert: LocalizedError {
        let tool: String

        var errorDescription: String? {
            StepFailure(step: SteamInstaller.step,
                        detail: String(localized: "\(tool) is already set up in Steam, and Bridgeplay won't install on top of it. Repair Steam to remove it, then try again."))
                .errorDescription
        }
    }

    static func run(
        payload suppliedPayload: InstallPayload.Located? = nil,
        bridgePayload suppliedBridge: BridgePayload.Located? = nil,
        version: String = AppVersion.bundled,
        app: URL = SupportPaths.Steam.app,
        bridge: URL = SupportPaths.bridge,
        signatures: URL = SupportPaths.signatures,
        fonts: URL = SupportPaths.fonts,
        overlayShim: URL = SupportPaths.overlayShim,
        iconmaker: URL = SupportPaths.iconmaker,
        appinfo: URL = SupportPaths.appinfo,
        deployedVersion: URL = SupportPaths.deployedVersion,
        backups: URL = SupportPaths.backups,
        compatTools: URL = SupportPaths.Steam.compatTools,
        holdingInstallationLock: Bool = false,
        lockFolder: URL = SupportPaths.applicationSupport,
        modifications: SteamModifications = .shared,
        runnerIsRunning: @Sendable (URL) -> Bool = { RunnerInstaller.isRunning(from: $0) },
        runnerProcesses: (String, URL) -> [RunnerProcess] = { RunnerInstaller.processes(under: [($0, $1)]) ?? [] },
        launchingBuild: (URL) -> String? = { RunnerInstaller.launchingBuild(tools: SupportPaths.Steam.ourTools(in: $0)) },
        verifyRunner: (RunnerBuild, URL) throws -> Void = RunnerInstaller.verifyClone,
        patchRunner: (RunnerBuild, URL, URL) throws -> Void = { build, root, bridge in
            _ = try NtdllPatcher.stage(build: build, runnerRoot: root, bridge: bridge)
            _ = try RunnerPatcher.install(build: build, root: root, bridge: bridge)
        },
        stopClient: ClientStopper = stopTheClient,
        unattended: Bool = false,
        steamClosed: () -> Bool = steamStaysClosed,
        register: BundleRegistrar = { SteamBundle.register($0) },
        resetInputAccess: () -> [String] = resetInputAccess,
        onInputReset: ([String]) -> Void = { _ in },
        // Tests pass { nil }: the real identity's keychain asks the user for each new test build.
        signingIdentity: () -> LocalSigning.Identity? = SteamInstaller.signingIdentity,
        // Gets Steam's designated requirement after Bridgeplay signed it (the Status page's ad hoc flag).
        recordSignature: (String?) -> Void = { LocalSigning.recordSteamSignature($0) },
        report: @escaping @Sendable (InstallPhase) -> Void = { _ in }
    ) throws -> InstallOutcome {
        report(.checkingPayload)
        let payload = try suppliedPayload ?? InstallPayload.locate()
        let bridgeLocated = try suppliedBridge ?? BridgePayload.locate()

        report(.preflight)
        let plist = app.appending(path: "Contents/Info.plist")
        let dylib = app.appending(path: "Contents/MacOS/\(SupportPaths.dylibName)")
        try assertBundleIsPresent(app)
        try assertInsertIsDeployedOrAbsent(at: plist, dylib: dylib)
        let installationLock = holdingInstallationLock
            ? nil : try DeploymentContent.acquireInstallationLock(in: lockFolder, steamFolder: app.deletingLastPathComponent())
        defer { installationLock?.release() }
        guard let dylibHashes = try MachOBuild.hashesIgnoringSignature(of: payload.dylib) else {
            throw StepFailure(step: step, detail: String(localized: "The bundled Bridgeplay dylib is invalid."))
        }
        let build = DeploymentContent.Build(version: version, builtAt: payload.builtAt,
                                            dylibHashes: dylibHashes)
        let record = DeploymentContent.record(beside: deployedVersion)
        let previousBuild = try DeploymentContent.readBuild(at: record)
        let support = deployedVersion.deletingLastPathComponent()
        let runners = support.appending(path: "runners")
        let tools = CompatToolList.installed(runners: runners, file: support.appending(path: "tools"))
        let files = DeploymentContent.files(
            payload: payload, bridgePayload: bridgeLocated, app: app, bridge: bridge,
            signatures: signatures, fonts: fonts, overlayShim: overlayShim, iconmaker: iconmaker, appinfo: appinfo,
            compatTools: compatTools, tools: tools, runners: runners,
            gamefixes: support.appending(path: "gamefixes-default"))
        let content = try DeploymentContent.inspect(files: files, bundled: build, installed: previousBuild,
                                                   legacyVersion: SteamBundle.deployedVersion(at: deployedVersion))
        guard content != .newerInstalled else {
            throw StepFailure(step: step, detail: String(localized: "A newer Bridgeplay build is installed. Use that build to update or repair the installed files."))
        }
        func refuseRunningRunners() throws {
            let starting = launchingBuild(compatTools)
            let running = RunnerStore.clonedBuilds(in: runners).compactMap { id -> (id: String, root: URL)? in
                let root = SupportPaths.runnerRoot(forBuild: id, runners: runners)
                return runnerIsRunning(root) ? (id, root) : nil
            }
            if let first = running.first {
                // Every busy clone's processes, so Status offers to stop all it names.
                let busy = RunnerActivity(build: first.id, processes: running.flatMap { runnerProcesses($0.id, $0.root) },
                                          launching: starting != nil)
                throw busy.refusal(
                    step: step,
                    plain: String(localized: "A game or Wine tool is running on build \(first.id). Quit it before updating Bridgeplay."),
                    named: String(localized: "A game or Wine tool is running on build \(busy.builds): \(busy.names). Quit it before updating Bridgeplay."))
            }
            if let id = starting {
                throw StepFailure(step: step, detail: String(localized: "A game or Wine tool is running on build \(id). Quit it before updating Bridgeplay."))
            }
        }
        try refuseRunningRunners()
        let builds = RunnerStore.installedBuilds(in: runners)
        for build in builds {
            try verifyRunner(build, SupportPaths.clonedRoot(forBuild: build.id, runners: runners))
        }
        var sealWarning: String?
        let identity = signingIdentity()
        let patching = try needsPatching(plist: plist, dylib: dylib, shipping: payload.dylib, app: app,
                                         identity: unattended ? nil : identity, onBrokenSeal: { sealWarning = $0 })
        let prompts = LocalSigning.promptsAllowed()
        let allowAdHoc = prompts && !unattended
        if unattended { LocalSigning.allowPrompts(false) }
        defer { if unattended { LocalSigning.allowPrompts(prompts) } }

        // An account-only sync does not sign Steam and needs no signing identity.
        if patching, identity == nil, !allowAdHoc { throw LocalSigning.unattendedRefusal() }
        return try LocalSigning.unlocked(patching ? identity : nil) { identity in
            if patching, !allowAdHoc, let identity {
                try preflightSigning(identity, using: payload.dylib)
            }
            try modifications.mark(app)
            let replacingFiles = try files.contains {
                try $0.needsClientStopped && !$0.matches() && FileManager.default.fileExists(atPath: $0.destination.path(percentEncoded: false))
            }
            let pinned = try DeploymentContent.pinnedFiles(bridge: bridge, runners: runners)
            let existingAccount = previousBuild != nil || SteamBundle.deployedVersion(at: deployedVersion) != nil
                || pinned.contains { FileManager.default.fileExists(atPath: $0.destination.path(percentEncoded: false)) }
            let replacingPinned = existingAccount && pinned.contains { Digest.sha256IfPresent($0.destination) != $0.hash }

            var stopped = false
            if patching || replacingFiles || replacingPinned {
                stopped = try stopClient(app) { report(.stoppingClient) }
            }
            try refuseRunningRunners()
            if patching {
                guard steamClosed() else { throw ClientStarted() }
                try assertBundleIsWritable(app)
            }
            _ = try CompatToolList.sync(runners: runners, bridge: bridge,
                                       file: support.appending(path: "tools"), compatTools: compatTools)

            report(.stagingBridge)
            _ = try BridgePayload.stage(located: bridgeLocated, bridge: bridge)
            for build in builds {
                try patchRunner(build, SupportPaths.clonedRoot(forBuild: build.id, runners: runners), bridge)
            }

            report(.installingSignatures)
            report(.installingOverlayShim)
            for file in files where file.destination != dylib {
                try installIfChanged(file)
            }
            pruneGamefixes(keeping: payload.gamefixes.map(\.lastPathComponent),
                           in: deployedVersion.deletingLastPathComponent().appending(path: "gamefixes-default"))
            seedControllerMappings(from: payload.dylib.deletingLastPathComponent(), in: support)
            // The shipped defaults now sit in gamefixes-default/, so the user's file keeps only their own.
            do {
                try GameDefaults.splitShipped(in: support)
            } catch {
                AppLog.note("game defaults: could not split the shipped defaults out: \(error.localizedDescription)")
            }
            // The CJK fonts come from their own download, so they aren't in the payload.
            try removeStaleFonts(in: fonts, keeping: payload.fonts + CJKFonts.files.keys + CJKFonts.licences)

            var backedUp = false
            var failedInputResets: [String]?
            if patching {
                report(.settingInsert)
                backedUp = try backUpPlist(plist, into: backups)

                let priorRequirement = designatedRequirement(of: app)
                let contents = app.appending(path: "Contents")
                let executable = contents.appending(path: "MacOS/steam_osx")
                let mainExecutable = Bundle(url: app)?.executableURL ?? executable
                var signedPaths = [plist, dylib, executable, contents.appending(path: "_CodeSignature"),
                                   contents.appending(path: "CodeResources")]
                if mainExecutable.standardizedFileURL != executable.standardizedFileURL {
                    signedPaths.append(mainExecutable)
                }
                try withSigningRollback(signedPaths, steamClosed: steamClosed, backupRoot: backups) {
                    guard steamClosed() else { throw ClientStarted() }
                    report(.copyingDylib)
                    try install(payload.dylib, at: dylib)
                    guard steamClosed() else { throw ClientStarted() }
                    try setInsert(at: plist, to: dylib)

                    report(.signing)
                    for target in [dylib, executable, app] {
                        try sign(target, identity: identity, allowAdHoc: allowAdHoc,
                                 detritusPaths: signedPaths, steamClosed: steamClosed)
                    }
                }
                let requirement = designatedRequirement(of: app)
                recordSignature(requirement)
                // macOS keys Steam's input access to the designated requirement. Ad hoc that is the
                // cdhash, which every new dylib changes; signed with the local identity it is the
                // certificate, so the approval survives updates and is only cleared on a change.
                if requirement != priorRequirement {
                    let failed = resetInputAccess()
                    failedInputResets = failed
                    // Told now: the reset stays done even if the install throws below.
                    onInputReset(failed)
                }
            }

            report(.registering)
            register(app)

            let landed = SteamBundle.currentInsert(at: plist)
            guard landed == dylib.path(percentEncoded: false) else {
                AppLog.note("install: bundle declares \(landed ?? "no insert")")
                throw StepFailure(
                    step: step,
                    detail: String(localized: "Steam is set up to inject a different dylib. Please repair Steam before installing Bridgeplay.")
                )
            }

            let remaining = try files.filter { try !$0.matches() }.map(\.name)
            guard remaining.isEmpty else {
                throw StepFailure(step: step, detail: String(localized: "These files did not update: \(remaining.joined(separator: ", "))."))
            }

            if let executable = Bundle.main.executableURL {
                do {
                    try RebuildPrefixCommand.recordExecutable(executable, in: support)
                } catch {
                    AppLog.note("install: could not record the rebuild app: \(error.localizedDescription)")
                }
            }
            report(.finished)
            return InstallOutcome(
                stoppedClient: stopped,
                version: version,
                build: build,
                signatureDatabases: payload.signatures.count,
                backedUpPlist: backedUp,
                failedInputResets: failedInputResets,
                sealWarning: sealWarning
            )
        }
    }

    static func finish(
        _ outcome: InstallOutcome,
        deployedVersion: URL = SupportPaths.deployedVersion,
        isCurrent: (String) -> Bool = { DeploymentContent.current(version: $0) == .current }
    ) throws {
        guard isCurrent(outcome.version) else {
            throw StepFailure(step: step,
                              detail: String(localized: "Installed content could not be verified. Refresh the Status view for the files that still need attention."))
        }
        try write(outcome.version, to: deployedVersion)
        try atomicReplace(DeploymentContent.record(beside: deployedVersion),
                          with: JSONEncoder().encode(outcome.build), step: step)
    }

    // The shipped defaults are replaced as a set, so a fix dropped from the app stops applying.
    static func pruneGamefixes(keeping names: [String], in directory: URL) {
        let fm = FileManager.default
        let entries = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for entry in entries where !names.contains(entry.lastPathComponent) {
            try? fm.removeItem(at: entry)
        }
    }

    static func removeStaleFonts(in fonts: URL, keeping shipped: [String]) throws {
        let files = FileManager.default
        let keep = Set(shipped)
        for rel in files.subpaths(atPath: fonts.path(percentEncoded: false)) ?? [] where !keep.contains(rel) {
            let url = fonts.appending(path: rel)
            var isDirectory: ObjCBool = false
            if files.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &isDirectory), isDirectory.boolValue {
                continue
            }
            try WriteRefused.catching(url) { try files.removeItem(at: url) }
        }
    }

    // The user's own mappings stay; shipped ones they lack are appended. Without a mapping a pad
    // SDL does not know, such as the GameSir G7 Pro, reaches games in its raw button order.
    static func seedControllerMappings(from payload: URL, in support: URL) {
        let fm = FileManager.default
        let source = payload.appending(path: "gamecontrollerdb.txt")
        let mappings = support.appending(path: "gamecontrollerdb.txt")
        guard fm.fileExists(atPath: source.path(percentEncoded: false)) else { return }
        do {
            if fm.fileExists(atPath: mappings.path(percentEncoded: false)) {
                try ControllerMappings.update(mappings, from: source)
                return
            }
            try fm.createDirectory(at: support, withIntermediateDirectories: true)
            try fm.copyItem(at: source, to: mappings)
        } catch {
            AppLog.note("controllers: could not seed the mappings: \(error.localizedDescription)")
        }
    }

    static func installIfChanged(_ file: DeploymentContent.File) throws {
        if try file.matches() { return }
        try install(file.source, at: file.destination)
        if file.executable {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.destination.path(percentEncoded: false))
        }
    }


    static func assertBundleIsPresent(_ app: URL) throws {
        guard FileManager.default.fileExists(atPath: app.path(percentEncoded: false)) else {
            throw StepFailure(
                step: step,
                detail: String(localized: "\(app.path(percentEncoded: false)) is not there, so there is nothing to install into.")
            )
        }
    }

    static func assertInsertIsDeployedOrAbsent(at plist: URL, dylib: URL) throws {
        guard let insert = SteamBundle.currentInsert(at: plist), !insert.isEmpty else { return }

        if let tool = SteamBundle.foreignTool(in: insert, deployed: dylib.path(percentEncoded: false)) {
            throw ForeignInsert(tool: tool)
        }
    }

    static func needsPatching(
        plist: URL, dylib: URL, shipping: URL, app: URL,
        checkWritable: (URL) throws -> Void = checkBundlePermissions,
        identity: LocalSigning.Identity? = nil,
        requirement: (URL) -> String? = designatedRequirement,
        onBrokenSeal: (String) -> Void = { _ in }
    ) throws -> Bool {
        let deployed = SteamBundle.currentInsert(at: plist) == dylib.path(percentEncoded: false)
            && SteamBundle.currentControllerBlock(at: plist) == SteamBundle.controllerBlockValue
        let file = DeploymentContent.File(source: shipping, destination: dylib, name: "notproton.dylib", allowsResigning: true)
        if deployed, try file.matches() {
            if sealIsIntact(app) {
                // Signed ad hoc by an earlier run while the identity exists: signed again with it,
                // so the next updates keep Steam's controller permission.
                if identity != nil, requirement(app)?.hasPrefix("designated => cdhash ") == true,
                   (try? checkWritable(app)) != nil {
                    AppLog.note("install: Steam carries this dylib but not Bridgeplay's certificate, signing it again")
                    return true
                }
                AppLog.note("install: Steam already carries this dylib, installing for this account only")
                return false
            }
            // Signing failed and the plist could not be put back (#1931): sign it again.
            do {
                try checkWritable(app)
            } catch let refusal as WriteRefused {
                guard let detail = brokenSealDetail(refusal.remedy) else { throw refusal }
                // This account's own install doesn't depend on the seal, so it carries on.
                AppLog.note("install: Steam's signature no longer matches and this account can't sign it")
                onBrokenSeal(detail)
                return false
            }
            return true
        }

        do {
            try checkWritable(app)
        } catch let refusal as WriteRefused {
            guard let detail = refusalDetail(refusal.remedy, deployed: deployed) else { throw refusal }
            throw StepFailure(step: step, detail: detail)
        }
        return true
    }

    // A codesign that can't run says nothing about the seal, so it counts as intact.
    static func sealIsIntact(_ app: URL) -> Bool {
        guard let result = try? Shell.run("/usr/bin/codesign", ["--verify", app.path(percentEncoded: false)])
        else { return true }
        if !result.succeeded {
            AppLog.note("install: Steam's signature no longer matches: \(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return result.succeeded
    }

    // What to say when Steam's seal is broken and this account can't sign it again.
    static func brokenSealDetail(_ remedy: Remedy) -> String? {
        let lead = String(localized: "Steam's signature no longer matches its files, so Steam may not start, and this account cannot sign it again.")
        return switch remedy {
        case .otherAccount: lead + " " + String(localized: "Install Bridgeplay again from the account that owns Steam.")
        case .rootOwned: lead + " " + remedy.advice
        case .appManagement, .ownership: nil
        }
    }

    // What to say when Steam.app can't be written for a reason this account can't fix.
    static func refusalDetail(_ remedy: Remedy, deployed: Bool) -> String? {
        switch remedy {
        case .otherAccount: deployed ? mismatchAcrossAccounts : unpatchedAcrossAccounts
        case .rootOwned: deployed ? mismatchRootOwned + " " + remedy.advice : remedy.advice
        case .appManagement, .ownership: nil
        }
    }

    private static let mismatchAcrossAccounts =
        String(localized: "Steam has a different copy of Bridgeplay, installed by another account on this Mac. Update Bridgeplay from that account, then try again.")

    private static let mismatchRootOwned =
        String(localized: "Steam has a different copy of Bridgeplay, and this account cannot update it.")

    private static let unpatchedAcrossAccounts =
        String(localized: "Steam has not been set up for Bridgeplay, and this account cannot change it. Install from the account that owns Steam.")

    static func checkBundlePermissions(_ app: URL) throws {
        let directory = app.appending(path: "Contents/MacOS").path
        guard access(directory, W_OK) == 0 else {
            throw WriteRefused(path: directory, errno: errno)
        }
    }

    static func assertBundleIsWritable(_ app: URL) throws {
        let directory = app.appending(path: "Contents/MacOS")
        let probe = directory.appending(path: ".bridgeplay-write-probe-\(UUID().uuidString)")
        do {
            try Data().write(to: probe, options: .withoutOverwriting)
            defer { try? FileManager.default.removeItem(at: probe) }
            try FileManager.default.removeItem(at: probe)
        } catch let error as NSError where error.code == NSFileWriteNoPermissionError {
            throw WriteRefused(path: directory.path(percentEncoded: false), errno: WriteRefused.posixCode(of: error))
        } catch {
            throw StepFailure(
                step: step,
                detail: String(localized: "\(directory.path(percentEncoded: false)) could not be written. ")
                    + error.localizedDescription
            )
        }
    }

    static func install(_ source: URL, at destination: URL) throws {
        try WriteRefused.catching(destination) {
            try atomicReplace(destination, from: source, step: step)
        }
    }

    static func write(_ version: String, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data("\(version)\n".utf8).write(to: url)
    }

    static func backUpPlist(_ plist: URL, into backups: URL) throws -> Bool {
        let destination = backups.appending(path: SteamBundle.plistBackupName)
        let legacy = backups.appending(path: SteamBundle.legacyPlistBackupName)
        let files = FileManager.default
        guard !files.fileExists(atPath: destination.path(percentEncoded: false)),
              !files.fileExists(atPath: legacy.path(percentEncoded: false)) else { return false }
        guard files.fileExists(atPath: plist.path(percentEncoded: false)) else { return false }

        try files.createDirectory(at: backups, withIntermediateDirectories: true)
        try files.copyItem(at: plist, to: destination)
        return true
    }

    // The signing failure already names this step, so it is not said twice. Retryable as
    // the signing failure was: a later install puts the plist and signature right.
    static func revertFailed(_ error: Error, _ revertFailure: Error) -> StepFailure {
        let own = error as? StepFailure
        let cause = own.flatMap { $0.step == step ? $0.detail : nil } ?? error.localizedDescription
        // A refused write only says it could not write files, which leaves out the one part
        // the person can act on: what is holding the write off.
        let advice = (revertFailure as? WriteRefused).map { " " + $0.remedy.advice } ?? ""
        return StepFailure(
            step: step,
            detail: cause + " " + String(localized: "Putting Steam back as it was also failed, so Steam may not start: \(revertFailure.localizedDescription) Use Repair Steam to restore it.") + advice,
            retryable: own?.retryable == true)
    }

    static func withSigningRollback(
        _ paths: [URL], steamClosed: () -> Bool,
        backupRoot: URL,
        _ patch: () throws -> Void
    ) throws {
        let files = FileManager.default
        let work = backupRoot.appending(path: "steam-signing-\(UUID())")
        try files.createDirectory(at: work, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        var keepBackup = false
        defer { if !keepBackup { try? files.removeItem(at: work) } }

        let originals = try paths.enumerated().map { index, url -> (url: URL, saved: URL?, directory: Bool) in
            let saved = work.appending(path: String(index))
            let metadata: [FileAttributeKey: Any]
            do {
                metadata = try files.attributesOfItem(atPath: url.path)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                return (url, nil, false)
            }
            try files.copyItem(at: url, to: saved)
            return (url, saved, metadata[.type] as? FileAttributeType == .typeDirectory)
        }
        try JSONEncoder().encode(paths.map(\.path)).write(to: work.appending(path: "paths.json"))
        guard steamClosed() else { throw ClientStarted() }
        do {
            try patch()
        } catch {
            do {
                try restoreSigningFiles(steamClosed: steamClosed) {
                    for (url, saved, directory) in originals {
                        try WriteRefused.catching(url) {
                            if !directory, let saved {
                                try atomicReplace(url, from: saved, step: step)
                            } else {
                                do { try files.removeItem(at: url) }
                                catch let error as CocoaError where error.code == .fileNoSuchFile {}
                                if let saved { try files.copyItem(at: saved, to: url) }
                            }
                        }
                    }
                }
            } catch let revertFailure {
                keepBackup = true
                AppLog.note("install: restoring Steam's original signature failed: \(revertFailure.localizedDescription)")
                AppLog.note("install: Steam's original files were kept in \(work.path)")
                throw revertFailed(error, revertFailure)
            }
            throw error
        }
    }

    // Steam's updater can briefly hold the files that made signing fail (#1931).
    static func restoreSigningFiles(
        attempts: Int = 3,
        pause: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
        steamClosed: () -> Bool,
        restore: () throws -> Void
    ) throws {
        guard steamClosed() else { throw ClientStarted() }
        for attempt in 1... {
            do {
                try restore()
                return
            } catch where attempt < attempts {
                AppLog.note("install: restoring Steam files failed (try \(attempt)): \(error.localizedDescription)")
                pause(retryPause * Double(attempt))
                guard steamClosed() else { throw error }
            }
        }
    }

    static let retryPause: TimeInterval = 2

    // A retry waits a moment, and Steam may have opened since; its bundle is then left alone.
    // Checked again before putting the plist back.
    static func steamStaysClosed() -> Bool {
        guard SteamBundle.isRunning else { return true }
        AppLog.note("install: Steam opened, not trying again")
        return false
    }

    static func setInsert(at plist: URL, to dylib: URL) throws {
        guard var dict = SteamBundle.readInfoPlist(at: plist) else {
            throw StepFailure(
                step: step,
                detail: String(localized: "\(plist.path(percentEncoded: false)) could not be read as a property list.")
            )
        }

        var environment = dict[SteamBundle.environmentKey] as? [String: Any] ?? [:]
        environment[SteamBundle.insertKey] = dylib.path(percentEncoded: false)
        environment[SteamBundle.controllerBlockKey] = SteamBundle.controllerBlockValue
        dict[SteamBundle.environmentKey] = environment
        try SteamBundle.writeInfoPlist(dict, at: plist)
    }

    static func adHocSign(_ url: URL, step: String = step, steamClosed: () -> Bool = steamStaysClosed) throws {
        try sign(url, identity: "-", step: step, steamClosed: steamClosed)
    }

    // A self-signed code signing identity, in Bridgeplay's own keychain (or the login keychain
    // on older installs). When it exists Steam is signed with it instead of ad hoc, which keeps
    // its designated requirement, and with it the user's Input Monitoring approval, the same
    // across Bridgeplay updates.
    static let localSigningIdentity = "NotProton Local Signing"

    // LocalSigning creates it from the Setup Assistant or the Status page.
    static func signingIdentity() -> LocalSigning.Identity? {
        LocalSigning.existing()
    }

    private static func preflightSigning(_ identity: LocalSigning.Identity, using dylib: URL) throws {
        let work = FileManager.default.temporaryDirectory.appending(path: "bridgeplay-sign-test-\(UUID())")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: work) }
        let copy = work.appending(path: dylib.lastPathComponent)
        try FileManager.default.copyItem(at: dylib, to: copy)
        do {
            try sign(copy, identity: identity, allowAdHoc: false, steamClosed: { true })
        } catch {
            AppLog.note("install: unattended signing preflight failed: \(error.localizedDescription)")
            throw LocalSigning.unattendedRefusal()
        }
    }

    static func sign(_ url: URL, identity: LocalSigning.Identity?, step: String = step, allowAdHoc: Bool = true,
                     detritusPaths: [URL]? = nil, steamClosed: () -> Bool = steamStaysClosed) throws {
        guard identity != nil || allowAdHoc else { throw LocalSigning.unattendedRefusal() }
        try sign(url, identity: identity?.hash ?? "-", keychain: identity?.keychain,
                 step: step, allowAdHoc: allowAdHoc, detritusPaths: detritusPaths,
                 codesign: { try Shell.run("/usr/bin/codesign", $0, timeout: allowAdHoc ? nil : .seconds(30)) },
                 steamClosed: steamClosed)
    }

    typealias Codesign = ([String]) throws -> CommandResult

    // codesign says this when a file in the bundle changes under it, as when Steam's updater
    // is still writing into Steam.app (#1931). Another try a moment later usually works.
    static let transientSigningErrors = ["internal error in Code Signing subsystem"]
    static let signingRetries = 2

    static func isTransientSigningError(_ stderr: String) -> Bool {
        transientSigningErrors.contains { stderr.contains($0) }
    }

    static func sign(
        _ url: URL, identity: String, keychain: URL? = nil, step: String = step, allowAdHoc: Bool = true,
        detritusPaths: [URL]? = nil, codesign: Codesign = { try Shell.run("/usr/bin/codesign", $0) },
        pause: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
        steamClosed: () -> Bool = steamStaysClosed
    ) throws {
        let path = url.path(percentEncoded: false)
        let lookup = keychain.map { ["--keychain", $0.path(percentEncoded: false)] } ?? []
        func signWith(_ signer: String, lookup: [String]) throws -> CommandResult {
            guard steamClosed() else { throw ClientStarted() }
            return try codesign(["-f", "-s", signer] + lookup + [path])
        }
        func attempt() throws -> CommandResult {
            var result = try signWith(identity, lookup: lookup)
            if !result.succeeded, result.stderr.contains("detritus not allowed") {
                guard steamClosed() else { throw ClientStarted() }
                // When patching, touch only metadata covered by the signing rollback.
                (detritusPaths ?? [enclosingBundle(of: url)]).forEach { clearFinderData(in: $0) }
                result = try signWith(identity, lookup: lookup)
            }
            if !result.succeeded, identity != "-", allowAdHoc {
                result = try signWith("-", lookup: [])
            }
            return result
        }
        var result = try attempt()
        var retries = 0
        while !result.succeeded, isTransientSigningError(result.stderr), retries < signingRetries {
            retries += 1
            AppLog.note("install: codesign hit a transient error on \(url.lastPathComponent), trying again (\(retries))")
            pause(retryPause * Double(retries))
            guard steamClosed() else { break }
            result = try attempt()
        }
        guard result.succeeded else {
            throw StepFailure(
                step: step,
                detail: String(localized: "\(path) could not be signed. ")
                    + result.stderr.trimmingCharacters(in: .whitespacesAndNewlines),
                retryable: isTransientSigningError(result.stderr)
            )
        }
    }

    static func designatedRequirement(of url: URL) -> String? {
        guard let result = try? Shell.run("/usr/bin/codesign", ["-d", "-r-", url.path(percentEncoded: false)])
        else { return nil }
        // Ad hoc, codesign prints the implicit requirement as a comment: `# designated => cdhash H"…"`.
        return (result.stdout + result.stderr).split(separator: "\n")
            .map { $0.hasPrefix("# ") ? $0.dropFirst(2) : $0 }
            .first { $0.hasPrefix("designated => ") }
            .map(String.init)
    }

    static func enclosingBundle(of url: URL) -> URL {
        var candidate = url
        while candidate.pathComponents.count > 1 {
            if candidate.pathExtension == "app" { return candidate }
            candidate = candidate.deletingLastPathComponent()
        }
        return url
    }

    static func clearFinderData(in root: URL) {
        var paths = [root.path(percentEncoded: false)]
        if let walk = FileManager.default.enumerator(atPath: paths[0]) {
            while let relative = walk.nextObject() as? String {
                paths.append(root.appending(path: relative).path(percentEncoded: false))
            }
        }
        for path in paths {
            for name in ["com.apple.FinderInfo", "com.apple.ResourceFork"] {
                removexattr(path, name, XATTR_NOFOLLOW)
            }
        }
    }

    // macOS does not automatically clear a pre-existing input access approval, so it needs to be cleared
    // or Steam Input will silently not work.
    static let inputAccessServices = ["Accessibility", "PostEvent", "ListenEvent"]

    // Returns what macOS refused to reset, so the Status page can say so.
    static func resetInputAccess() -> [String] {
        let failed = failedInputAccessResets()
        for service in failed {
            AppLog.note("install: could not reset \(service) for Steam")
        }
        return failed
    }

    static func failedInputAccessResets() -> [String] {
        let failed = inputAccessServices.filter { service in
            let result = try? Shell.run("/usr/bin/tccutil", ["reset", service, "com.valvesoftware.steam"])
            return result?.succeeded != true
        }
        if !failed.contains("ListenEvent") { ControllerSetup.clearAccess() }
        return failed
    }

}
