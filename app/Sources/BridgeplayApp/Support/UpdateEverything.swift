import Foundation

// Brings everything this Bridgeplay ships up to date in one go: the patch inside Steam, then
// every engine that is unpacked but no longer matches this build's pins (a release that
// rebuilt a Wine file). It uses the Status page's own buttons, so it refuses what they
// refuse, and it does nothing while Steam, a game or a Wine tool runs; the Status rows keep
// offering the update until then. An engine the user never set up is left alone, and so is
// a newer runtime: it has a new build id, so it reads as missing.
extension SystemStatus {

    enum UpdatePlan: Equatable, Sendable {
        case steamPatch
        case winecx
        case winehq
        case arm64
    }

    nonisolated static func updatePlan(
        steam: SteamDeployment,
        hasRunner: Bool,
        winecx: FreeEngineState,
        winehq: FreeEngineState,
        arm64: FreeEngineState = .missing,
        arm64Hosted: Bool = FreeEngineArm64.isHosted
    ) -> [UpdatePlan] {
        var plan: [UpdatePlan] = []
        if hasRunner, case .outdated(let deployed, let bundled) = steam, !deployed.isEmpty, deployed != bundled {
            plan.append(.steamPatch)
        }
        if winecx == .outdated { plan.append(.winecx) }
        if winehq == .outdated { plan.append(.winehq) }
        // Until the archive is hosted an update would only fail on the missing download.
        if arm64 == .outdated, arm64Hosted { plan.append(.arm64) }
        return plan
    }

    // The launch passes includingSteamPatch false: PostUpdateRefresh owns that, with its
    // stricter rule about which version may re-patch Steam unasked.
    func updateEverything(includingSteamPatch: Bool = true) async {
        guard canInstall, let snapshot else { return }
        let plan = Self.updatePlan(
            steam: snapshot.steam,
            hasRunner: snapshot.runner != .none,
            winecx: freeEngineState(FreeEngineWinecx.current.build),
            winehq: freeEngineState(FreeEngine.current.build),
            arm64: FreeEngineArm64.isSupportedHere && snapshot.installedRunners.contains(where: { $0.id == FreeEngineArm64.current.build })
                ? arm64SetupState : .missing
        ).filter { includingSteamPatch || $0 != .steamPatch }
        guard !plan.isEmpty else { return }

        // pgrep and ps can take seconds, so neither runs on the main actor.
        let (steamOpen, runner) = await Task.detached(priority: .utility) {
            (SteamBundle.isRunning, RunnerInstaller.activity())
        }.value
        if snapshot.steamRunning || steamOpen || runner != nil {
            // What keeps it waiting, so a report shows whether a game or a leftover held it (#5664).
            let what = runner.map { " (build \($0.builds): \($0.names.isEmpty ? "run script" : $0.names)\($0.isLeftover ? ", leftover" : ""))" } ?? ""
            AppLog.note("update: \(plan) waiting for Steam and games to close\(what)")
            return
        }

        AppLog.note("update: \(plan)")
        for step in plan {
            guard canInstall else { return }
            switch step {
            case .steamPatch: await requestInstall(leaveClientRunning: true)
            case .winecx: await installWinecxEngine()
            case .winehq: await installFreeEngine()
            case .arm64:
                if arm64SetupState == .outdated { await installArm64Engine() }
            }
        }
    }
}
