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

    // Under the installation lock, prepare the engine before stopping Steam.
    // Replace the clone only after the final Steam and game checks in run().
    static func prepareArm64Update(
        runners: URL = SupportPaths.runners, engines: URL = SupportPaths.engines,
        preflight: () throws -> Void = {
            guard !DeploymentContent.current(version: AppVersion.bundled).blocksInstallation else {
                throw StepFailure(step: step, detail: String(localized: "A newer Bridgeplay build is installed. Use that build to update or repair the installed files."))
            }
            try RunnerInstaller.refuseIfBusy(step: step)
        },
        progress: @escaping @Sendable (String) -> Void
    ) async throws -> CrossOverInstall? {
        guard FreeEngineArm64.isSupportedHere,
              RunnerInstaller.hasClone(forBuild: FreeEngineArm64.current.build, runners: runners),
              !FreeEngineArm64.runnerIsCurrent(in: runners) else { return nil }
        try preflight()
        return try await FreeEngineArm64.prepare(engines: engines, progress: progress)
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
        discordPresence: URL = SupportPaths.discordPresence,
        discordBridge: URL = SupportPaths.discordBridge,
        deployedVersion: URL = SupportPaths.deployedVersion,
        backups: URL = SupportPaths.backups,
        compatTools: URL = SupportPaths.Steam.compatTools,
        holdingInstallationLock: Bool = false,
        arm64Update: CrossOverInstall? = nil,
        lockFolder: URL = SupportPaths.applicationSupport,
        modifications: SteamModifications = .shared,
        runnerIsRunning: @Sendable (URL) -> Bool = { RunnerInstaller.isRunning(from: $0) },
        runnerProcesses: (String, URL) -> [RunnerProcess]? = { RunnerInstaller.processes(under: [($0, $1)]) },
        launchingBuild: (URL) throws -> String? = { try RunnerInstaller.launchingScript(tools: SupportPaths.Steam.ourTools(in: $0)) },
        gameMayRun: () -> Bool = { RunnerInstaller.gameMayRun() },
        verifyRunner: (RunnerBuild, URL) throws -> Void = RunnerInstaller.verifyClone,
        patchRunner: (RunnerBuild, URL, URL) throws -> Void = { build, root, bridge in
            _ = try NtdllPatcher.stage(build: build, runnerRoot: root, bridge: bridge)
            _ = try RunnerPatcher.install(build: build, root: root, bridge: bridge)
        },
        stopClient: ClientStopper = stopTheClient,
        unattended: Bool = false,
        steamClosed: () -> Bool = steamStaysClosed,
        register: BundleRegistrar = { SteamBundle.register($0) },
        resetInputAccess: ([String]) -> [String] = { resetInputAccess($0) },
        onInputReset: ([String]) -> Void = { _ in },
        swapSupported: (URL) -> Bool = BundlePublisher.swapSupported,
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
        let installationLock = holdingInstallationLock
            ? nil : try DeploymentContent.acquireInstallationLock(in: lockFolder, steamFolder: app.deletingLastPathComponent())
        defer { installationLock?.release() }
        try? BundlePublisher.removeStaleStaging(of: app, keepIn: deployedVersion.deletingLastPathComponent())
        try assertBundleIsPresent(app)
        try assertInsertIsDeployedOrAbsent(at: plist, dylib: dylib)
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
            discordPresence: discordPresence, discordBridge: discordBridge,
            compatTools: compatTools, tools: tools, runners: runners,
            gamefixes: support.appending(path: "gamefixes-default"))
        let content = try DeploymentContent.inspect(files: files, bundled: build, installed: previousBuild,
                                                   legacyVersion: SteamBundle.deployedVersion(at: deployedVersion))
        guard content != .newerInstalled else {
            throw StepFailure(step: step, detail: String(localized: "A newer Bridgeplay build is installed. Use that build to update or repair the installed files."))
        }
        func refuseRunningRunners() throws {
            let starting: String?, maybeStarting: Bool
            do {
                starting = try launchingBuild(compatTools)
                maybeStarting = starting != nil
            } catch {
                starting = nil
                maybeStarting = true
            }
            let running = RunnerStore.clonedBuilds(in: runners).compactMap { id -> (id: String, root: URL)? in
                let root = SupportPaths.runnerRoot(forBuild: id, runners: runners)
                return runnerIsRunning(root) ? (id, root) : nil
            }
            if let first = running.first {
                // Every busy clone's processes, so Status offers to stop all it names.
                var found: [RunnerProcess] = []
                var unknown = false
                for clone in running {
                    if let list = runnerProcesses(clone.id, clone.root) {
                        found.append(contentsOf: list)
                    } else {
                        unknown = true
                    }
                }
                var busy = RunnerActivity(build: first.id, processes: unknown ? [] : found,
                                          launching: maybeStarting, processesUnknown: unknown)
                if starting != nil, !unknown { busy.noteSteam(gameMayRun: gameMayRun) }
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
            if let arm64Update, build.id == FreeEngineArm64.current.build {
                try verifyRunner(build, arm64Update.crossOverRoot)
            } else {
                try verifyRunner(build, SupportPaths.clonedRoot(forBuild: build.id, runners: runners))
            }
        }
        var sealWarning: String?
        let identity = signingIdentity()
        let patching = try needsPatching(plist: plist, dylib: dylib, shipping: payload.dylib, app: app,
                                         identity: unattended ? nil : identity, onBrokenSeal: { sealWarning = $0 })
        // Refused before Steam is stopped: it can only be replaced by an atomic exchange.
        if patching, !swapSupported(app.resolvingSymlinksInPath().deletingLastPathComponent()) {
            throw BundlePublisher.Unsupported()
        }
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
            let requiresClosedClient = patching || replacingFiles || replacingPinned || !builds.isEmpty
            if requiresClosedClient {
                stopped = try stopClient(app) { report(.stoppingClient) }
            }

            func checkForNewLaunch(beforeWrites: Bool = false) throws {
                if requiresClosedClient, !steamClosed() {
                    if beforeWrites { throw ClientStarted() }
                    throw StepFailure(step: step, detail: String(localized: "Close Steam before continuing."))
                }
                try refuseRunningRunners()
            }

            try checkForNewLaunch(beforeWrites: true)
            _ = try CompatToolList.sync(runners: runners, bridge: bridge,
                                       file: support.appending(path: "tools"), compatTools: compatTools)

            report(.stagingBridge)
            _ = try BridgePayload.stage(located: bridgeLocated, bridge: bridge) {
                try checkForNewLaunch()
            }
            for build in builds {
                try checkForNewLaunch()
                if let arm64Update, build.id == FreeEngineArm64.current.build {
                    // Keep the old runner live until the replacement has its Steam builtins.
                    _ = try RunnerInstaller.clone(from: arm64Update, replacingExisting: true, runners: runners,
                        prepareStaged: { root in
                            try patchRunner(build, root, bridge)
                            try verifyRunner(build, root)
                            let problems = RunnerPatcher.verify(build: build, root: root, bridge: bridge)
                            guard problems.isEmpty else {
                                throw StepFailure(step: RunnerPatcher.step, detail: problems.joined(separator: "\n"))
                            }
                            try checkForNewLaunch()
                        }, running: runnerIsRunning)
                } else {
                    try patchRunner(build, SupportPaths.clonedRoot(forBuild: build.id, runners: runners), bridge)
                }
            }

            report(.installingSignatures)
            report(.installingOverlayShim)
            for file in files where file.destination != dylib {
                if file.needsClientStopped, try !file.matches() { try checkForNewLaunch() }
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
            let signingStateFile = inputSigningStateFile(in: support)
            let signingKey = app.resolvingSymlinksInPath().path
            var signingState = try readInputSigningState(at: signingStateFile)
            var account = signingState[signingKey] ?? InputSigningState()
            if patching {
                report(.settingInsert)
                backedUp = try backUpPlist(plist, into: backups)

                let priorRequirement = designatedRequirement(of: app)
                if account.observed == nil { account.observed = priorRequirement }
                do {
                    try replaceWithSignedBundle(app, steamClosed: steamClosed, swapSupported: swapSupported, keepIn: support) { candidate in
                        let stagedDylib = SupportPaths.Steam.deployedDylib(inBundle: candidate)
                        let stagedPlist = SupportPaths.Steam.infoPlist(inBundle: candidate)
                        // Checked again on the clone: the preflight read can be stale by now.
                        try assertInsertIsDeployedOrAbsent(at: stagedPlist, dylib: dylib)
                        report(.copyingDylib)
                        try install(payload.dylib, at: stagedDylib)
                        try setInsert(at: stagedPlist, to: dylib)

                        report(.signing)
                        try sign(stagedDylib, identity: identity, allowAdHoc: allowAdHoc, steamClosed: { true })
                        try signStagedSteam(candidate, identity: identity, allowAdHoc: allowAdHoc)
                        _ = try Shell.check("/usr/bin/codesign", ["--verify", candidate.path])
                        let requirement = try requiredDesignatedRequirement(of: candidate)
                        // Recorded ahead of the exchange, so a crash right after it still
                        // leaves the ad hoc warning; a publish that fails is corrected below.
                        if !requirement.contains("certificate leaf") { recordSignature(requirement) }
                        if requirement != priorRequirement {
                            account.pending[requirement] = Set(inputAccessServices)
                            signingState[signingKey] = account
                            try atomicReplace(signingStateFile, with: JSONEncoder().encode(signingState), step: step)
                        }
                    }
                } catch {
                    // The staged signature was recorded ahead of the exchange; Steam kept its own.
                    recordSignature(designatedRequirement(of: app))
                    // A publish can also fail after the exchange with the signed copy left live:
                    // its dylib is ours now, so the record names it (#5928).
                    if var previousBuild, (try? MachOBuild.hashesIgnoringSignature(of: dylib)) == dylibHashes {
                        previousBuild.dylibHashes = dylibHashes
                        try? atomicReplace(record, with: JSONEncoder().encode(previousBuild), step: step)
                    }
                    if error is ClientStarted {
                        throw StepFailure(step: step, detail: String(localized: "Close Steam before continuing."))
                    }
                    throw error
                }
                // The version is recorded only once finished, but the hashes must name the dylib now
                // in Steam: if a later step fails, a stale record makes the next build read this
                // dylib as another app's and refuse to replace it (#5928).
                if var previousBuild {
                    previousBuild.dylibHashes = dylibHashes
                    try atomicReplace(record, with: JSONEncoder().encode(previousBuild), step: step)
                }
            }

            if let requirement = designatedRequirement(of: app) {
                recordSignature(requirement)
                // A deployed account upgrading from before the journal may hold an old grant.
                let changed = account.observed.map { $0 != requirement } ?? existingAccount
                let pending = changed ? Set(inputAccessServices) : (account.pending[requirement] ?? [])
                if !pending.isEmpty {
                    account.observed = requirement
                    account.pending[requirement] = pending
                    signingState[signingKey] = account
                    try atomicReplace(signingStateFile, with: JSONEncoder().encode(signingState), step: step)
                    let failed = resetInputAccess(inputAccessServices.filter(pending.contains))
                    failedInputResets = failed
                    onInputReset(failed)
                    account.pending[requirement] = failed.isEmpty ? nil : Set(failed)
                }
                account.observed = requirement
                if signingState[signingKey] != account {
                    signingState[signingKey] = account
                    try atomicReplace(signingStateFile, with: JSONEncoder().encode(signingState), step: step)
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
        guard access(directory, W_OK) != 0 else { return }
        let code = errno
        if code == EACCES || code == EPERM {
            throw WriteRefused(path: directory, errno: code)
        }
        throw StepFailure(step: step, detail: String(localized: "\(directory) could not be written. ")
                          + String(cString: strerror(code)))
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

    private struct InputSigningState: Codable, Equatable {
        var observed: String?
        var pending: [String: Set<String>] = [:]

        init() {}

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            observed = try fields.decodeIfPresent(String.self, forKey: .observed)
            if let old = try? fields.decode(Set<String>.self, forKey: .pending) {
                pending = Dictionary(uniqueKeysWithValues: old.map { ($0, Set(inputAccessServices)) })
            } else {
                pending = try fields.decode([String: Set<String>].self, forKey: .pending)
            }
        }
    }

    private static func inputSigningStateFile(in support: URL) -> URL {
        support.appending(path: "steam-input-signing-state.json")
    }

    // The caller holds the installation lock while performing and recording the manual reset.
    static func acknowledgeInputReset(app: URL = SupportPaths.Steam.app, support: URL = SupportPaths.support) throws {
        let key = app.resolvingSymlinksInPath().path
        let file = inputSigningStateFile(in: support)
        var signingState = try readInputSigningState(at: file)
        guard var account = signingState[key] else { return }
        let requirement = try requiredDesignatedRequirement(of: app)
        account.observed = requirement
        account.pending.removeValue(forKey: requirement)
        if signingState[key] != account {
            signingState[key] = account
            try atomicReplace(file, with: JSONEncoder().encode(signingState), step: step)
        }
    }

    private static func readInputSigningState(at file: URL) throws -> [String: InputSigningState] {
        do {
            return try JSONDecoder().decode([String: InputSigningState].self, from: Data(contentsOf: file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return [:]
        }
    }

    // Signs a staged copy of Steam and publishes it in one exchange (BundlePublisher).
    static func replaceWithSignedBundle(
        _ app: URL, steamClosed: () -> Bool,
        swapSupported: (URL) -> Bool = BundlePublisher.swapSupported,
        keepIn: URL = SupportPaths.support,
        _ signCandidate: (URL) throws -> Void
    ) throws {
        let signedPaths = ["Contents/Info.plist", "Contents/MacOS/steam_osx", "Contents/_CodeSignature/CodeResources",
                           "Contents/MacOS/\(SupportPaths.dylibName)",
                           "Contents/MacOS", "Contents/_CodeSignature", "Contents/CodeResources"]
        try BundlePublisher.publish(app, steamClosed: steamClosed, swapSupported: swapSupported, keepIn: keepIn, check: { candidate in
            let paths = signedPaths.map { candidate.appending(path: $0) }
                + [Bundle(url: candidate)?.executableURL].compactMap { $0 }
            guard paths.allSatisfy({ $0.resolvingSymlinksInPath().path.hasPrefix(candidate.path + "/") }) else {
                throw StepFailure(step: step, detail: String(localized: "Steam contains a signing path outside its application bundle. Repair or reinstall Steam before trying again."))
            }
        }, signCandidate)
    }

    static let retryPause: TimeInterval = 2

    // A retry waits a moment, and Steam may have opened since; its bundle is then left alone.
    // Also checked before publishing the signed copy.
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

    static func signStagedSteam(_ app: URL, identity: LocalSigning.Identity?, allowAdHoc: Bool) throws {
        let macOS = app.appending(path: "Contents/MacOS")
        func seal() throws {
            for target in [macOS.appending(path: "steam_osx"), app] {
                try sign(target, identity: identity, allowAdHoc: allowAdHoc, steamClosed: { true })
            }
        }
        do {
            try seal()
        } catch let failure as StepFailure where failure.detail.contains("code object is not signed at all")
            && failure.detail.contains("In subcomponent:") {
            // codesign treats every file in MacOS as nested code, even a cached image, and wants it signed.
            guard let walk = FileManager.default.enumerator(atPath: app.path) else { throw failure }
            var batch: [String] = []
            for case let relative as String in walk where relative.hasPrefix("Contents/MacOS/") {
                let path = app.appending(path: relative).path(percentEncoded: false)
                var info = stat()
                guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                      getxattr(path, "com.apple.cs.CodeDirectory", nil, 0, 0, XATTR_NOFOLLOW) == -1,
                      errno == ENOATTR, !InstallerComponents.isMachO(URL(filePath: path)) else { continue }
                // Signing data writes an extended attribute, which a read-only file refuses.
                if info.st_mode & S_IWUSR == 0 { chmod(path, info.st_mode & 0o7777 | S_IWUSR) }
                batch.append(path)
                if batch.count == 128 {
                    try Shell.check("/usr/bin/codesign", ["-s", "-"] + batch)
                    batch.removeAll()
                }
            }
            if !batch.isEmpty { try Shell.check("/usr/bin/codesign", ["-s", "-"] + batch) }
            try seal()
        }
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
                     steamClosed: () -> Bool = steamStaysClosed) throws {
        guard identity != nil || allowAdHoc else { throw LocalSigning.unattendedRefusal() }
        try sign(url, identity: identity?.hash ?? "-", keychain: identity?.keychain,
                 step: step, allowAdHoc: allowAdHoc,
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
        codesign: Codesign = { try Shell.run("/usr/bin/codesign", $0) },
        pause: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
        steamClosed: () -> Bool = steamStaysClosed
    ) throws {
        let path = url.path(percentEncoded: false)
        let lookup = keychain.map { ["--keychain", $0.path(percentEncoded: false)] } ?? []
        func attempt() throws -> CommandResult {
            var result = try codesign(["-f", "-s", identity] + lookup + [path])
            if !result.succeeded, result.stderr.contains("detritus not allowed") {
                clearFinderData(in: enclosingBundle(of: url))
                result = try codesign(["-f", "-s", identity] + lookup + [path])
            }
            if !result.succeeded, identity != "-", allowAdHoc {
                result = try codesign(["-f", "-s", "-", path])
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

    private static func requiredDesignatedRequirement(of url: URL) throws -> String {
        guard let requirement = designatedRequirement(of: url) else {
            throw StepFailure(step: step, detail: String(localized: "Could not read Steam’s signing requirement."), retryable: true)
        }
        return requirement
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

    static let controllerResetFailuresKey = "steamInputResetFailures"

    // Returns what macOS refused to reset, so the Status page can say so.
    static func resetInputAccess(_ services: [String], reset: ([String]) -> [String] = failedInputAccessResets,
                                 defaults: UserDefaults = .standard) -> [String] {
        guard !services.isEmpty else { return [] }
        // A failure this call does not retry still stands.
        let other = (defaults.stringArray(forKey: controllerResetFailuresKey) ?? []).filter { !services.contains($0) }
        let failed = other + reset(services)
        if failed.isEmpty {
            defaults.removeObject(forKey: controllerResetFailuresKey)
        } else {
            defaults.set(failed, forKey: controllerResetFailuresKey)
            AppLog.note("controller permission: macOS kept \(failed.joined(separator: ", ")) for Steam")
        }
        return failed
    }

    static func failedInputAccessResets(_ services: [String] = inputAccessServices) -> [String] {
        let failed = services.filter { service in
            let result = try? Shell.run("/usr/bin/tccutil", ["reset", service, "com.valvesoftware.steam"])
            return result?.succeeded != true
        }
        if services.contains("ListenEvent"), !failed.contains("ListenEvent") { ControllerSetup.clearAccess() }
        return failed
    }

}
