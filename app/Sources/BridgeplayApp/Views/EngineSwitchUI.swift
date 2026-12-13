// The Games page's "Run With" menu and the Last Launch cards share one switcher: it asks before
// a game's first switch to the ARM64 engine, writes or queues the choice (EngineSwitch), and
// says when the choice waits for Steam to close.

import SwiftUI

@MainActor
@Observable
final class EngineSwitcher {

    static let shared = EngineSwitcher()

    struct Request: Equatable, Identifiable {
        let appID: String
        let title: String
        let tool: String?
        var id: String { "\(appID):\(tool ?? "default")" }

        func allowed(in platforms: SteamPlatforms?) -> Bool {
            tool == nil || SteamPlatforms.allowsTool(appID, in: platforms)
        }
    }

    // Steam's config.vdf, the queue and Steam's platform lists, read on refresh().
    private(set) var config: String?
    private(set) var pending: [String: String?] = [:]
    private(set) var facts: [String: GameFacts] = [:]
    private(set) var platforms: SteamPlatforms?
    private(set) var memory = EngineNudge.memory()
    var confirming: Request?
    var confirmingDefault: DefaultEngineChoice?
    private(set) var settingDefault = false
    private(set) var defaultFailure: String?
    // A choice waits for Steam to close.
    private(set) var waitsForSteam = false
    private(set) var failure: String?
    private(set) var isQuitting = false
    private(set) var quitBlocked = false
    @ObservationIgnored private var refreshID = 0
    @ObservationIgnored private var configID = 0

    @discardableResult
    func checkQueue() async -> Bool {
        let (wrote, changed, entries) = await Task.detached(priority: .utility) {
            let before = EngineSwitch.entries()
            let wrote = EngineSwitch.applyQueueIfSteamClosed()
            let after = EngineSwitch.entries()
            return (wrote, before != after, after)
        }.value
        // Reconciliation can drop a written choice without writing config.vdf.
        if wrote || changed || waitsForSteam || entries.mapValues(\.tool) != pending || EngineSwitch.waits(entries) {
            await refresh()
        }
        return wrote
    }

    func refresh() async {
        refreshID += 1
        configID += 1
        let (generation, configGeneration) = (refreshID, configID)
        let (config, pending, facts, platforms) = await Task.detached(priority: .utility) {
            (try? String(contentsOf: SteamDefaultTool.config, encoding: .utf8), EngineSwitch.entries(), GameFacts.load(),
             SteamPlatforms.read())
        }.value
        guard generation == refreshID else { return }
        if configGeneration == configID { self.config = config }
        self.pending = pending.mapValues(\.tool)
        self.facts = facts
        self.platforms = platforms
        waitsForSteam = EngineSwitch.waits(pending)
        if !waitsForSteam { quitBlocked = false }
        memory = EngineNudge.memory()
    }

    // Steam's default compatibility tool, for games without a choice of their own.
    var defaultTool: String? { config.flatMap { SteamDefaultTool.current(in: $0)?.name } }

    // Only config.vdf, for a page that shows the default and nothing per game.
    func refreshConfig(read: @Sendable () async -> String? = {
        await Task.detached(priority: .utility) {
            try? String(contentsOf: SteamDefaultTool.config, encoding: .utf8)
        }.value
    }) async {
        configID += 1
        let generation = configID
        let result = await read()
        if generation == configID { config = result }
    }

    func setDefault(_ choice: DefaultEngineChoice, status: SystemStatus) async {
        settingDefault = true
        defaultFailure = nil
        let before = status.failureCount
        await status.setDefaultEngine(choice)
        defaultFailure = status.failureCount != before ? status.failure : nil
        settingDefault = false
        await refresh()
    }

    // Steam lists the game for Windows only, or it is a non-Steam shortcut (SteamPlatforms).
    func allowsTool(_ appID: String) -> Bool {
        SteamPlatforms.allowsTool(appID, in: platforms)
    }

    func currentTool(_ appID: String) -> String? {
        EngineSwitch.currentTool(appID: appID, config: config, pending: pending)
    }

    func selectedTool(_ appID: String) -> String? {
        pending[appID] ?? config.flatMap { SteamDefaultTool.current(in: $0, key: appID)?.name }
    }

    // The first switch of a game to ARM64 asks first; anything else switches straight away.
    func request(_ tool: String, appID: String, title: String) {
        if EngineSwitch.isArm64(tool), !memory.confirmed.contains(appID) {
            confirming = Request(appID: appID, title: title, tool: tool)
        } else {
            Task { await perform(Request(appID: appID, title: title, tool: tool)) }
        }
    }

    func perform(_ request: Request) async {
        failure = nil
        let previous = currentTool(request.appID)
        let refused = String(localized: "\(request.title) may have a Mac version in Steam, so its compatibility tool stays as it is.")
        let error = await Task.detached(priority: .userInitiated) { () -> String? in
            do {
                let needsLists = request.tool != nil && !SteamPlatforms.isShortcut(request.appID)
                let platforms = needsLists ? SteamPlatforms.read() : nil
                guard request.allowed(in: platforms) else { return refused }
                guard let lock = try? DeploymentContent.acquireInstallationLock() else {
                    try EngineSwitch.enqueue(request.tool, for: request.appID)
                    return nil
                }
                defer { lock.release() }
                let outcome = try EngineSwitch.choose(request.tool, for: request.appID)
                return outcome == .rejected ? refused : nil
            } catch {
                return error.localizedDescription
            }
        }.value
        AppLog.note("game tools: \(request.appID) -> \(request.tool ?? "default")\(error.map { ", failed: \($0)" } ?? "")")
        if error == nil {
            Self.recordSwitch(request, previous: previous)
            memory = EngineNudge.memory()
        }
        failure = error
        await refresh()
    }

    // Merge after the await so another game's answer or switch survives.
    static func recordSwitch(_ request: Request, previous: String?, defaults: UserDefaults = .standard) {
        var memory = EngineNudge.memory(defaults)
        if request.tool.map(EngineSwitch.isArm64) == true {
            memory.confirmed.insert(request.appID)
            memory.answered.insert(request.appID)
            if let previous, !EngineSwitch.isArm64(previous) {
                memory.switched[request.appID] = previous
                if memory.switchedAt == nil { memory.switchedAt = [:] }
                memory.switchedAt?[request.appID] = Date()
            }
        } else {
            memory.switched[request.appID] = nil
            memory.switchedAt?[request.appID] = nil
        }
        EngineNudge.save(memory, defaults)
    }

    func notNow(_ appID: String) {
        var memory = EngineNudge.memory()
        memory.answered.insert(appID)
        EngineNudge.save(memory)
        self.memory = memory
    }

    // The way back: the tool the game had before ARM64, else the current WineCX.
    func switchBack(appID: String, title: String) {
        let previous = memory.switched[appID]
        Task {
            let tool = await Task.detached(priority: .userInitiated) {
                EngineNudge.recoveryTool(previous: previous, installed: CompatToolList.installed().map(\.name))
            }.value
            guard let tool else {
                failure = String(localized: "Set up the WineCX engine first.")
                return
            }
            await perform(Request(appID: appID, title: title, tool: tool))
        }
    }

    func quitSteamNow() async {
        guard !isQuitting else { return }
        isQuitting = true
        failure = nil
        let (blocked, error) = await Task.detached(priority: .userInitiated) { () -> (Bool, String?) in
            guard RunnerInstaller.activity() == nil, !WineServer.isRunning() else { return (true, nil) }
            do {
                _ = try SteamBundle.stopClient(step: SteamDefaultTool.step)
                EngineSwitch.applyQueueIfSteamClosed()
                return (false, nil)
            } catch {
                return (false, error.localizedDescription)
            }
        }.value
        quitBlocked = blocked
        failure = error
        isQuitting = false
        await refresh()
    }
}

// The question before a game's first switch to ARM64.
struct EngineSwitchDialog: ViewModifier {
    @Bindable var switcher = EngineSwitcher.shared

    func body(content: Content) -> some View {
        content.confirmationDialog(
            String(localized: "Run \(switcher.confirming?.title ?? "") on the ARM64 engine?").keepingLastWordsTogether,
            isPresented: Binding(get: { switcher.confirming != nil }, set: { if !$0 { switcher.confirming = nil } }),
            titleVisibility: .visible,
            presenting: switcher.confirming
        ) { request in
            Button(String(localized: "Switch")) {
                switcher.confirming = nil
                Task { await switcher.perform(request) }
            }
            .keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) { switcher.confirming = nil }
        } message: { _ in
            Text(String(localized: "The first launch sets up a new Windows folder for this game and may ask you to confirm. It takes about a minute. Your current folder and saves are kept, and you can switch back any time.").keepingLastWordsTogether)
        }
    }
}

// The question before Steam's default engine changes, from Game Defaults or the Status page.
struct DefaultEngineDialog: ViewModifier {
    @Environment(SystemStatus.self) private var status
    @Bindable var switcher = EngineSwitcher.shared

    private var introducesArm64: Bool {
        switcher.confirmingDefault == .arm64 && Arm64Intro.shouldShow(
            supported: status.canOfferArm64, hasRunner: status.defaultWinecx != nil,
            defaultTool: switcher.defaultTool, shownBuild: UserDefaults.standard.string(forKey: Arm64Intro.shownKey))
    }

    func body(content: Content) -> some View {
        content.sheet(isPresented: Binding(
            get: { introducesArm64 },
            set: { if !$0 { switcher.confirmingDefault = nil } }
        )) {
            Arm64IntroSheet {
                switcher.confirmingDefault = nil
                Task { await switcher.setDefault(.arm64, status: status) }
            }
        }
        .confirmationDialog(
            switcher.confirmingDefault == .arm64
                ? String(localized: "Make ARM64 the default engine?")
                : String(localized: "Make \(switcher.confirmingDefault?.release?.runner.releaseVersion ?? "WineCX") the default engine?"),
            isPresented: Binding(get: { switcher.confirmingDefault != nil && !introducesArm64 },
                                 set: { if !$0 { switcher.confirmingDefault = nil } }),
            titleVisibility: .visible,
            presenting: switcher.confirmingDefault
        ) { choice in
            Button(choice == .arm64 ? String(localized: "Make ARM64 Default") : String(localized: "Make WineCX Default")) {
                switcher.confirmingDefault = nil
                Task { await switcher.setDefault(choice, status: status) }
            }
            .keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) { switcher.confirmingDefault = nil }
        } message: { choice in
            Text(message(choice).keepingLastWordsTogether)
        }
    }

    private func message(_ choice: DefaultEngineChoice) -> String {
        guard choice == .arm64 else {
            let notice = String(localized: "Steam will quit to apply this change. Games with their own engine selection keep it.")
            guard choice.experimentalWine else { return notice }
            return String(localized: "This version is experimental. Some games may run slower or fail to start. You can switch back in Status.") + " " + notice
        }
        let message = String(localized: "New games, and games without their own choice in Steam, run on the ARM64 engine without Rosetta. DirectX 12 and anti-cheat games keep running on WineCX on their own. A game's first launch on ARM64 sets up a new Windows folder, and its saves are kept. Any game can go back with Run With. Steam quits to make the change.")
        let release = FreeEngineArm64.current
        guard FreeEngineArm64.isHosted, status.freeEngineState(release.build) != .current else { return message }
        let size = release.archiveBytes.formatted(.byteCount(style: .file))
        return String(localized: "Bridgeplay downloads the engine first (\(size)).") + " " + message
    }
}

extension View {
    func engineSwitchDialog() -> some View { modifier(EngineSwitchDialog()) }
    func defaultEngineDialog() -> some View { modifier(DefaultEngineDialog()) }
}

// The "Run With" submenu for one game.
struct RunWithMenu: View {
    let game: InstalledGame
    let tools: [InstalledTool]
    let switcher: EngineSwitcher

    var body: some View {
        let selected = switcher.selectedTool(game.appID)
        let options = EngineSwitch.options(tools: tools, current: selected,
                                           facts: switcher.facts[game.appID])
        Menu(String(localized: "Run With")) {
            Toggle("Default Engine", isOn: Binding(
                get: { selected == nil },
                set: { _ in
                    guard selected != nil else { return }
                    let request = EngineSwitcher.Request(appID: game.appID, title: game.title, tool: nil)
                    Task { await switcher.perform(request) }
                }))
            ForEach(options) { option in
                Toggle(option.label, isOn: Binding(
                    get: { option.isCurrent },
                    set: { _ in
                        guard !option.isCurrent else { return }
                        switcher.request(option.tool.name, appID: game.appID, title: game.title)
                    }))
                .disabled(option.disabledReason != nil)
                .help(option.disabledReason ?? "")
            }
        }
    }
}

// Shown while a choice waits for Steam, or when one failed.
struct EngineSwitchBar: View {
    let switcher: EngineSwitcher

    var body: some View {
        if let failure = switcher.failure {
            StatusRow(title: String(localized: "Failed"), value: failure, tone: .bad)
        } else if switcher.waitsForSteam {
            StatusRow(
                title: String(localized: "Run With"),
                value: switcher.quitBlocked ? String(localized: "Quit your game first.") : String(localized: "Applies when Steam closes"),
                tone: .info,
                action: StatusAction(label: String(localized: "Quit Steam Now"), isEnabled: !switcher.isQuitting) {
                    Task { await switcher.quitSteamNow() }
                }
            )
        }
    }
}
