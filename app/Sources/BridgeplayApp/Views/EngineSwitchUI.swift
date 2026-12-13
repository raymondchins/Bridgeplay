import SwiftUI

@MainActor
@Observable
final class EngineSwitcher {

    static let shared = EngineSwitcher()

    // Steam's config.vdf, the queue and Steam's platform lists, read on refresh().
    private(set) var config: String?
    private(set) var pending: [String: String?] = [:]
    private(set) var platforms: SteamPlatforms?
    var confirmingDefault: DefaultEngineChoice?
    private(set) var settingDefault = false
    private(set) var defaultFailure: String?
    // A choice waits for Steam to close.
    private(set) var waitsForSteam = false
    private(set) var failure: String?
    private(set) var isQuitting = false

    func refresh() async {
        let (config, pending, platforms) = await Task.detached(priority: .utility) {
            (try? String(contentsOf: SteamDefaultTool.config, encoding: .utf8), EngineSwitch.entries(),
             SteamPlatforms.read())
        }.value
        self.config = config
        self.pending = pending.mapValues(\.tool)
        self.platforms = platforms
        waitsForSteam = EngineSwitch.waits(pending)
    }

    // Steam's default compatibility tool, for games without a choice of their own.
    var defaultTool: String? { config.flatMap { SteamDefaultTool.current(in: $0)?.name } }

    // Only config.vdf, for a page that shows the default and nothing per game.
    func refreshConfig() async {
        config = await Task.detached(priority: .utility) {
            try? String(contentsOf: SteamDefaultTool.config, encoding: .utf8)
        }.value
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

    func perform(_ tool: String?, for game: InstalledGame) async {
        failure = nil
        // Never a Windows tool for a game with a Mac version: checked again here, and once more
        // before the queue is written to config.vdf.
        guard allowsTool(game.appID) else {
            AppLog.note("game tools: \(game.appID) -> \(tool ?? "default") refused, not Windows-only in Steam's app info")
            failure = String(localized: "\(game.title) may have a Mac version in Steam, so its compatibility tool stays as it is.")
            return
        }
        // Queued first, so a choice made while setup holds the lock is written on the next check.
        // The queue has its own lock, so neither this nor a check writing it elsewhere loses a choice.
        let error = await Task.detached(priority: .userInitiated) { () -> String? in
            do {
                try EngineSwitch.enqueue(tool, for: game.appID)
                guard let lock = try? DeploymentContent.acquireInstallationLock() else { return nil }
                defer { lock.release() }
                try EngineSwitch.applyQueue()
                return nil
            } catch {
                return error.localizedDescription
            }
        }.value
        AppLog.note("game tools: \(game.appID) -> \(tool ?? "default")\(error.map { ", failed: \($0)" } ?? "")")
        failure = error
        await refresh()
    }

    func quitSteamNow() async {
        isQuitting = true
        failure = nil
        let error = await Task.detached(priority: .userInitiated) { () -> String? in
            do {
                _ = try SteamBundle.stopClient(step: SteamDefaultTool.step)
                EngineSwitch.applyQueueIfSteamClosed()
                return nil
            } catch {
                return error.localizedDescription
            }
        }.value
        failure = error
        isQuitting = false
        await refresh()
    }
}

// The "Run With" submenu for one game.
struct RunWithMenu: View {
    let game: InstalledGame
    let tools: [InstalledTool]
    let switcher: EngineSwitcher

    var body: some View {
        let selected = switcher.pending[game.appID]
            ?? switcher.config.flatMap { SteamDefaultTool.current(in: $0, key: game.appID)?.name }
        Menu("Run With") {
            Picker("Run With", selection: Binding(
                get: { selected },
                set: { tool in Task { await switcher.perform(tool, for: game) } }
            )) {
                Text("Default Engine").tag(String?.none)
                ForEach(tools, id: \.name) { tool in
                    Text(verbatim: tool.display).tag(Optional(tool.name))
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
    }
}

struct DefaultEngineDialog: ViewModifier {
    @Environment(SystemStatus.self) private var status
    @Bindable var switcher = EngineSwitcher.shared

    func body(content: Content) -> some View {
        content.confirmationDialog(
            String(localized: "Make \(switcher.confirmingDefault?.release?.runner.releaseVersion ?? "WineCX") the default engine?"),
            isPresented: Binding(get: { switcher.confirmingDefault != nil },
                                 set: { if !$0 { switcher.confirmingDefault = nil } }),
            titleVisibility: .visible,
            presenting: switcher.confirmingDefault
        ) { choice in
            Button(String(localized: "Make WineCX Default")) {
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
        let notice = String(localized: "Steam will quit to apply this change. Games with their own engine selection keep it.")
        guard choice.experimentalWine else { return notice }
        return String(localized: "This version is experimental. Some games may run slower or fail to start. You can switch back in Status.") + " " + notice
    }
}

extension View {
    func defaultEngineDialog() -> some View { modifier(DefaultEngineDialog()) }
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
                value: String(localized: "Applies when Steam closes"),
                tone: .info,
                action: StatusAction(label: String(localized: "Quit Steam Now"), isEnabled: !switcher.isQuitting) {
                    Task { await switcher.quitSteamNow() }
                }
            )
        }
    }
}
