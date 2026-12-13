// Self-explanatory

import SwiftUI

struct BridgeplayApp: App {

    @State private var status = SystemStatus()
    @State private var prefixes = PrefixesModel()
    @State private var games = GamesModel()
    @State private var pane: Pane = .status
    @State private var showsSetup = false
    @Environment(\.openWindow) private var openWindow
    private let updater = AppUpdater.shared

    var body: some Scene {
        Window("Bridgeplay", id: "main") {
            RootView(pane: $pane, showsSetup: showsSetup)
                .environment(status)
                .environment(prefixes)
                .environment(games)
                .frame(minWidth: 800, minHeight: 600)
                .onChange(of: pane) { prefixes.forgetOutcome() }
                .onChange(of: status.snapshot?.installedRunners.map(\.id)) {
                    if prefixes.hasLoaded { Task { await prefixes.load() } }
                }
                .task { await MigrationLaunch.shared.finishWhenPossible(status) }
                .onChange(of: status.snapshot == nil, initial: true) {
                    if MigrationLaunch.shared.pending { return }
                    if SetupAssistant.shouldShow(status.snapshot) {
                        showsSetup = true
                    } else if status.snapshot != nil {
                        checkSteamPatch("launch")
                    }
                }
                // A Steam client update rewrites Steam.app and drops Bridgeplay with it, so
                // look again whenever the user comes back and every few minutes.
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    checkSteamPatch("foreground")
                    // Steam may have started or quit, or a game ended, while the app was behind
                    Task { await status.refreshHealth() }
                    PlayReports.shared.scan()
                    Task { await StarPrompt.shared.check() }
                }
                // A "Run With" choice queued while Steam ran is written once Steam quits, not at the next timer tick.
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)) { note in
                    guard (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?
                        .bundleIdentifier == SteamRepair.valveIdentifier else { return }
                    Task {
                        // Steam's helpers can outlive steam_osx for a moment.
                        for _ in 0..<3 {
                            try? await Task.sleep(for: .seconds(2))
                            if await Task.detached(priority: .utility, operation: { EngineSwitch.applyQueueIfSteamClosed() }).value {
                                await EngineSwitcher.shared.refresh()
                                return
                            }
                        }
                    }
                }
                .task {
                    PlayReports.shared.scan()
                    await StarPrompt.shared.check()
                }
                .task {
                    while !Task.isCancelled {
                        try? await Task.sleep(for: SteamPatchKeeper.pollInterval)
                        checkSteamPatch("timer")
                    }
                }
                .onChange(of: status.snapshot?.steam, initial: true) { refreshAfterUpdate() }
                .onChange(of: status.isIdle) { refreshAfterUpdate() }
                .sheet(isPresented: $showsSetup) {
                    SetupAssistantView(onOpenControllers: { pane = .controllers })
                        .environment(status)
                        .interactiveDismissDisabled()
                        .overlay(alignment: .top) { UpdateNotice(onlyWhenAsked: true) }
                }
        }
        .defaultSize(width: 900, height: 760)
        .commands { menus }

        Settings {
            SettingsView()
                .environment(status)
        }
    }

    private func checkSteamPatch(_ trigger: String) {
        guard status.snapshot != nil, !MigrationLaunch.shared.pending else { return }
        Task { await status.checkSteamPatch(trigger: trigger, setupShowing: showsSetup) }
    }

    @CommandsBuilder
    private var menus: some Commands {
        CommandGroup(replacing: .newItem) {}

        CommandGroup(replacing: .appInfo) {
            Button("About Bridgeplay") { AboutPanel.show() }
            Button("Check for Updates…") { updater.check() }
        }

        CommandGroup(after: .sidebar) {
            ForEach(Pane.allCases) { item in
                Button(item.label) { pane = item }
                    .keyboardShortcut(item.shortcut, modifiers: .command)
            }

            Divider()

            Button("Refresh") {
                Task {
                    switch pane {
                    case .status, .guide, .gameDefaults, .controllers: await status.refresh()
                    case .prefixes: await prefixes.load()
                    case .games:
                        await games.load()
                        await prefixes.load()
                    }
                }
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(pane == .status || pane == .guide || pane == .gameDefaults || pane == .controllers ? !status.isIdle : prefixes.isLoading || games.isLoading)

            Divider()
        }

        // Help › Guide (⌘?) opens the Guide page, and the window if it was closed
        CommandGroup(replacing: .help) {
            Button("Guide") {
                pane = .guide
                openWindow(id: "main")
            }
                .keyboardShortcut("?", modifiers: .command)

            Divider()

            Button("Online Guides") { HelpLinks.open(HelpLinks.guides) }
            Button("FAQ") { HelpLinks.open(HelpLinks.faq) }
            Button("Compatibility List") { HelpLinks.open(HelpLinks.compatibility) }
            Button("Release Notes") { HelpLinks.open(HelpLinks.releaseNotes) }

            Divider()

            Button("Report a Problem…") { HelpLinks.reportProblem() }
            Button("Reveal Log in Finder") { ErrorReport.showLog() }
        }

        CommandMenu("Setup") {
            Button("Setup Assistant…") { showsSetup = true }
                .disabled(!status.isIdle || MigrationLaunch.shared.pending)

            Divider()

            Button("Install") { Task { await status.requestInstall() } }
                .keyboardShortcut("i", modifiers: .command)
                .disabled(!status.canInstall)

            Button("Set Up Compatibility Tool") { Task { await status.requestCompatibilityTool() } }
                .disabled(!status.canInstall || status.setupSource == nil)

            Button("Fetch Valve Binaries") { Task { await status.fetchValveBinaries() } }
                .disabled(!status.canInstall)

            Divider()

            updateBlockCommand

            Button("Repair Steam") { status.pendingConfirmation = .replaceSteam }
                .disabled(!status.isIdle)

            Divider()

            Button("Reveal Log in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([AppLog.file])
            }
        }

        prefixMenu
    }

    // After Sparkle relaunches into a newer build, bring the patch in Steam up to date
    // once it is safe to; the setup assistant handles a first install itself.
    private func refreshAfterUpdate() {
        guard !showsSetup, !MigrationLaunch.shared.pending else { return }
        Task { await PostUpdateRefresh.runIfNeeded(status) }
    }

    @CommandsBuilder
    private var prefixMenu: some Commands {
        CommandMenu("Prefix") {
            Button("Run Program…") {
                if let prefix = prefixTarget { prefixes.chooseExecutable(for: prefix) }
            }
            .disabled(prefixTarget == nil)

            Divider()

            ForEach(WineTool.allCases, id: \.self) { tool in
                Button(tool.label) {
                    if let prefix = prefixes.selectedPrefix { prefixes.open(tool, for: prefix) }
                }
                .disabled(prefixTarget == nil)
            }

            Divider()

            Button("Reveal in Finder") {
                if let prefix = prefixes.selectedPrefix { prefixes.reveal(prefix) }
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(prefixes.selectedPrefix == nil)

            Button("Report Your Games…") { PlayReports.shared.openBulk() }
            Toggle("Share Play Reports Automatically", isOn: Binding(
                get: { PlayReports.shared.autoShare }, set: { PlayReports.shared.setAutoShare($0) }))

            Divider()

            Button(PrefixPrompt.backUpButton(selectionTargets)) {
                if !selectionTargets.isEmpty {
                    prefixes.pendingConfirmation = .backUp(selectionTargets)
                }
            }
            .disabled(selectionTargets.isEmpty)

            if prefixes.tools.count > 1 {
                Menu(PrefixPrompt.rebuildButton(selectionTargets)) {
                    ForEach(prefixes.tools) { tool in
                        Button(tool.display) {
                            prefixes.pendingConfirmation = .rebuild(selectionTargets, tool)
                        }
                    }
                }
                .disabled(selectionTargets.isEmpty)
            } else {
                Button(PrefixPrompt.rebuildButton(selectionTargets)) {
                    if let tool = prefixes.tools.first, !selectionTargets.isEmpty {
                        prefixes.pendingConfirmation = .rebuild(selectionTargets, tool)
                    }
                }
                .disabled(selectionTargets.isEmpty || prefixes.tools.isEmpty)
            }

            Button(PrefixPrompt.deleteButton(selectionTargets)) {
                if !selectionTargets.isEmpty {
                    prefixes.pendingConfirmation = .delete(selectionTargets)
                }
            }
            .disabled(selectionTargets.isEmpty)
        }
    }

    private var prefixTarget: WinePrefix? {
        prefixes.isBusy ? nil : prefixes.selectedPrefix
    }

    private var selectionTargets: [WinePrefix] {
        prefixes.isBusy ? [] : prefixes.selectedPrefixes
    }

    @ViewBuilder
    private var updateBlockCommand: some View {
        if status.snapshot?.updateBlocked == true {
            Button("Allow Client Updates") { Task { await status.setUpdateBlock(false) } }
                .disabled(!status.isIdle)
        } else {
            Button("Block Client Updates") { status.pendingConfirmation = .blockUpdates }
                .disabled(!status.isIdle || status.snapshot == nil)
        }
    }
}
