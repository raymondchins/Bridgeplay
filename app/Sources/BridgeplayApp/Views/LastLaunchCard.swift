import SwiftUI

// Under the Status hero: the games whose last launch went wrong in the past three days, each
// with why in one sentence and what to do next.
struct LastLaunchSection: View {
    let launches: [LastLaunch]
    var openPane: ((Pane) -> Void)?
    @Environment(PrefixesModel.self) private var prefixes
    @Environment(SystemStatus.self) private var status
    @State private var hidden = LastLaunchDismissals.hidden()
    private var switcher: EngineSwitcher { .shared }

    var body: some View {
        let nudges = engineCards
        let switching = Set(nudges.filter { $0.nudge == .switchBack }.map(\.launch.id))
        let shown = LastLaunchDismissals.visible(launches, hidden: hidden).filter { !switching.contains($0.id) }
        Group {
            if !shown.isEmpty || !nudges.isEmpty || switcher.waitsForSteam || switcher.failure != nil {
                Section("Last Launch") {
                    ForEach(nudges, id: \.launch.id) { card in engineRow(card.launch, card.nudge) }
                    ForEach(shown) { launch in row(launch) }
                    EngineSwitchBar(switcher: switcher)
                }
            }
        }
        .engineSwitchDialog()
        .task(id: launches) { await settle() }
    }

    // At most one card per game, newest launch first, only on Macs the engine runs on.
    private var engineCards: [(launch: LastLaunch, nudge: EngineNudge)] {
        guard status.canOfferArm64 else { return [] }
        var seen = Set<String>()
        let installed = status.freeEngineState(FreeEngineArm64.current.build) != .missing
        return launches.compactMap { launch in
            guard seen.insert(launch.prefix.appID).inserted, switcher.allowsTool(launch.prefix.appID),
                  let nudge = EngineNudge.card(appID: launch.prefix.appID, lastEngine: launch.engine, verdict: launch.verdict,
                                               facts: switcher.facts[launch.prefix.appID], engineInstalled: installed,
                                               memory: switcher.memory)
            else { return nil }
            return (launch, nudge)
        }
    }

    // A game that has launched fine on ARM64 needs no way back any more.
    private func settle() async {
        await switcher.refresh()
        var memory = EngineNudge.memory()
        let before = memory
        for launch in launches {
            memory = EngineNudge.settled(memory, appID: launch.prefix.appID, lastEngine: launch.engine, verdict: launch.verdict)
        }
        if memory != before {
            EngineNudge.save(memory)
            await switcher.refresh()
        }
    }

    private func engineRow(_ launch: LastLaunch, _ nudge: EngineNudge) -> some View {
        let game = launch.prefix
        switch nudge {
        case .switchBack:
            let hasLog = PrefixTools.hasLog(.launch, for: game)
            return StatusRow(
                title: game.title,
                value: String(localized: "\(game.title) didn't start on the ARM64 engine."),
                tone: .warning,
                secondaryAction: StatusAction(label: String(localized: "Open Log"),
                                              help: hasLog ? nil : String(localized: "This launch left no log."),
                                              isEnabled: hasLog) {
                    PrefixTools.openLastRun(for: game)
                },
                action: StatusAction(label: String(localized: "Switch Back")) {
                    switcher.switchBack(appID: game.appID, title: game.title)
                }
            )
        case .tryArm64(let percent), .getEngine(let percent):
            let installed = nudge != .getEngine(percent: percent)
            return StatusRow(
                title: game.title,
                value: String(localized: "\(game.title) ran \(percent)% faster on the ARM64 engine in our tests."),
                tone: .info,
                secondaryAction: StatusAction(label: String(localized: "Not Now")) {
                    switcher.notNow(game.appID)
                },
                action: installed
                    ? StatusAction(label: String(localized: "Try ARM64")) {
                        switcher.request(FreeEngineArm64.toolName, appID: game.appID, title: game.title)
                    }
                    : StatusAction(label: String(localized: "Get ARM64 Engine"), isEnabled: status.canInstall) {
                        Task { await status.installArm64Engine() }
                    }
            )
        }
    }

    private func row(_ launch: LastLaunch) -> some View {
        let hide = StatusAction(label: String(localized: "Hide")) {
            LastLaunchDismissals.hide(launch)
            hidden = LastLaunchDismissals.hidden()
        }
        var menu: [StatusAction] = []
        if launch.hasPrefix, launch.verdict.offersRebuild {
            menu.append(StatusAction(label: String(localized: "Rebuild Prefix\u{2026}"), isEnabled: !prefixes.isBusy) {
                Task {
                    await prefixes.askRebuild(launch.prefix)
                    openPane?(.games)
                }
            })
        }
        let hasLog = PrefixTools.hasLog(.launch, for: launch.prefix)
        return StatusRow(
            title: launch.prefix.title,
            value: launch.verdict.sentence,
            tone: .warning,
            detail: [launch.duration, launch.ended.formatted(.relative(presentation: .named))]
                .joined(separator: " · "),
            secondaryAction: StatusAction(label: String(localized: "Open Log"),
                                          help: hasLog ? nil : String(localized: "This launch left no log."),
                                          isEnabled: hasLog) {
                PrefixTools.openLastRun(for: launch.prefix)
            },
            action: StatusAction(label: String(localized: "Report")) {
                PlayReports.shared.ask(about: launch.prefix)
            },
            menu: menu,
            dismiss: hide
        )
    }
}
