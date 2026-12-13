import Foundation

// Sets up the opt-in Bridgeplay ARM64 (FEX) engine for scripts: unpacks the pinned archive,
// clones the runner and lists its tool for Steam. Steam's default tool and every prefix stay
// as they are. `--archive <path>` (or BRIDGEPLAY_ARM64_ENGINE_ARCHIVE) installs a local copy,
// still checked against the pin; the archive is not hosted yet. Steam must be closed.
enum SetupArm64Command {
    static let flag = "--setup-arm64"
    static let archiveFlag = "--archive"

    static func run() -> Never {
        Task.detached { exit(AppLog.finished(await perform())) }
        dispatchMain()
    }

    // The path after --archive, nil without the flag; "" when the flag has no value.
    static func archive(arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: archiveFlag) else { return nil }
        let next = arguments.index(after: index)
        return next < arguments.endIndex ? arguments[next] : ""
    }

    private static func perform() async -> Int32 {
        let step = FreeEngineArm64.step
        do {
            guard FreeEngineArm64.isSupportedHere else {
                throw StepFailure(step: step, detail: "Bridgeplay ARM64 needs macOS 27 or later on Apple Silicon.")
            }
            let local = archive(arguments: CommandLine.arguments)
            if local == "" { throw StepFailure(step: step, detail: "\(archiveFlag) needs a path.") }
            if SteamBundle.isRunningForThisUser {
                throw StepFailure(step: step, detail: "Steam is running. Quit Steam and run this again.")
            }
            if DeploymentContent.current(version: AppVersion.bundled).blocksInstallation {
                throw StepFailure(step: step, detail: "Installation is blocked. Use the Bridgeplay app that installed this build.")
            }
            if RunnerInstaller.runningBuild() != nil {
                throw StepFailure(step: step, detail: "A game or Wine tool is running. Quit it before setting the engine up.")
            }
            let lock = try DeploymentContent.acquireInstallationLock()
            defer { lock.release() }

            let install: CrossOverInstall
            if let local {
                install = try await FreeEngineArm64.install(archive: URL(filePath: local)) { say($0.label) }
            } else {
                install = try await FreeEngineArm64.install { say($0.label) }
            }
            _ = try RunnerSetup.run(from: install, replacingExisting: true) { say($0.label) }
            say("Bridgeplay ARM64 is set up beside your other engines; Steam's default compatibility tool is unchanged.")
            say("Pick Bridgeplay ARM64 (FEX) per game in Steam (Properties, Compatibility) after restarting Steam.")
            return 0
        } catch {
            return RemoveEverythingCommand.failed(error)
        }
    }

    private static func say(_ line: String) {
        FileHandle.standardOutput.write(Data("\(line)\n".utf8))
    }
}
