// Clones CrossOver, throws it in bridge, invokes ntdll patch,

import Foundation

enum RunnerSetup {

    enum Phase: Sendable {
        case cloning
        case staging
        case patching
        case finished

        var label: String {
            switch self {
            case .cloning: String(localized: "Copying Wine")
            case .staging: String(localized: "Patching")
            case .patching: String(localized: "Installing compatibility tool")
            case .finished: String(localized: "Done")
            }
        }
    }

    struct Outcome: Sendable {
        let staged: [WineArch]
        let installed: RunnerPatcher.Outcome
        var toolsChanged = false

        var stagedNothing: Bool { staged.isEmpty && installed.wroteNothing && !toolsChanged }
    }

    static func run(
        from install: CrossOverInstall,
        replacingExisting: Bool = false,
        report: @Sendable (Phase) -> Void = { _ in }
    ) throws -> Outcome {
        try CrossOverLicense.requireValid(for: install)

        report(.cloning)
        let build = try RunnerInstaller.supportedBuild(for: install)
        return try prepare(build, copying: install, replacingExisting: replacingExisting, report: report)
    }

    static let prepareStep = String(localized: "Set up compatibility tool")

    static func prepare(
        _ build: RunnerBuild,
        copying install: CrossOverInstall? = nil,
        replacingExisting: Bool = false,
        runners: URL = SupportPaths.runners,
        bridge: URL = SupportPaths.bridge,
        toolList: URL = SupportPaths.toolList,
        compatTools: URL = SupportPaths.Steam.compatTools,
        runScript: () throws -> URL = { try InstallPayload.locate().run },
        license: (URL) -> CrossOverLicense.Status = { CrossOverLicense.check(crossOverRoot: $0) },
        verify: (RunnerBuild, URL) throws -> Void = RunnerInstaller.verifyClone,
        stage: (RunnerBuild, URL, URL) throws -> [WineArch] = {
            try NtdllPatcher.stage(build: $0, runnerRoot: $1, bridge: $2)
        },
        stageBridge: (URL) throws -> Void = { _ = try BridgePayload.stageMissing(in: $0) },
        patch: (RunnerBuild, URL, URL) throws -> RunnerPatcher.Outcome = {
            try RunnerPatcher.install(build: $0, root: $1, bridge: $2)
        },
        report: @Sendable (Phase) -> Void = { _ in }
    ) throws -> Outcome {
        func patchCopy(at root: URL) throws -> Outcome {
            let status = license(root)
            guard status.licensed else {
                throw StepFailure(step: String(localized: "Verify CrossOver license"), detail: status.detail)
            }
            try verify(build, root)
            report(.staging)
            let staged = try stage(build, root, bridge)
            report(.patching)
            try stageBridge(bridge)
            return Outcome(staged: staged, installed: try patch(build, root, bridge))
        }

        var prepared: Outcome?
        if let install {
            _ = try RunnerInstaller.clone(from: install, replacingExisting: replacingExisting, runners: runners,
                prepareStaged: { root in
                    prepared = try patchCopy(at: root)
                    try verify(build, root)
                    let problems = RunnerPatcher.verify(build: build, root: root, bridge: bridge)
                    guard problems.isEmpty else {
                        throw StepFailure(step: RunnerPatcher.step, detail: problems.joined(separator: "\n"))
                    }
                })
        } else if !RunnerInstaller.hasClone(forBuild: build.id, runners: runners) {
            throw StepFailure(
                step: prepareStep, detail: String(localized: "Build \(build.displayVersion) has not been set up.")
            )
        }

        let root = SupportPaths.clonedRoot(forBuild: build.id, runners: runners)
        var outcome = try prepared ?? patchCopy(at: root)
        outcome.toolsChanged = try CompatToolList.sync(
            runners: runners, bridge: bridge, file: toolList, compatTools: compatTools
        )
        for tool in CompatToolList.installed(runners: runners, file: toolList) {
            let run = compatTools.appending(path: "\(tool.name)/run")
            if FileManager.default.fileExists(atPath: run.path(percentEncoded: false)) { continue }
            try SteamInstaller.installIfChanged(DeploymentContent.File(
                source: try runScript(), destination: run, name: "\(tool.name)/run", executable: true))
        }

        let id = build.id
        if runners == SupportPaths.runners, id == FreeEngineWinecx.v1117.build || id == FreeEngineWinecx.v1123.build {
            DispatchQueue.global(qos: .utility).async {
                warmMediaCache(root: root, build: id)
            }
        }
        report(.finished)
        return outcome
    }

    private static func warmMediaCache(root: URL, build: String) {
        guard let helper = Bundle.main.url(forAuxiliaryExecutable: "gst-warm") else { return }
        let lib = root.appending(path: "lib")
        let gst = lib.appending(path: "libgstreamer-1.0.0.dylib")
        let plugins = lib.appending(path: "gstreamer-1.0")
        let base = root.resolvingSymlinksInPath().path + "/"
        guard [gst, plugins].allSatisfy({ $0.resolvingSymlinksInPath().path.hasPrefix(base) }) else { return }
        let registry = SupportPaths.caches.appending(path: "\(build)-gst.bin")
        let environment = [
            "HOME": SupportPaths.home.path,
            "GST_REGISTRY_1_0": registry.path
        ]
        do {
            try FileManager.default.createDirectory(at: SupportPaths.caches, withIntermediateDirectories: true)
            let result = try Shell.run(helper.path, [gst.path], environment: environment, timeout: .seconds(150))
            if !result.succeeded || !FileManager.default.fileExists(atPath: registry.path) {
                AppLog.note("WineCX media cache unavailable. GStreamer will scan on first use.")
            }
        } catch {
            AppLog.note("Could not warm WineCX media cache: \(error.localizedDescription)")
        }
    }
}
