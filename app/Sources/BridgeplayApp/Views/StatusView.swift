// 'Status' view, see SystemStatus for actual logic
import BridgeplayUI

import SwiftUI

enum StatusTone: Sendable {
    case ok, info, warning, bad, neutral

    var symbol: String {
        switch self {
        case .ok: "circle.fill"
        case .info: "circle"
        case .warning: "circle.fill"
        case .bad: "circle.fill"
        case .neutral: "circle"
        }
    }

    var color: Color {
        switch self {
        case .ok: BP.green
        case .info: BP.fg2
        case .warning: BP.orange
        case .bad: BP.red
        case .neutral: BP.fg3
        }
    }
}

struct StatusAction {
    let label: String
    var isProminent = false
    var role: ButtonRole?
    var help: String?
    var isEnabled = true
    var startsGroup = false
    var disabledReason: String?
    let perform: () -> Void

    static var getCrossOver: StatusAction {
        StatusAction(label: String(localized: "Get CrossOver")) {
            NSWorkspace.shared.open(URL(string: "https://www.codeweavers.com/crossover")!)
        }
    }
}

enum StatusMetrics {
    static let symbolWidth: CGFloat = 10
    static let symbolSpacing: CGFloat = 8
    static var textInset: CGFloat { symbolWidth + symbolSpacing }
}

struct StatusRow: View {

    let title: String
    var value: String?
    // A small label beside the title, such as "Experimental".
    var tag: String?

    var tone: StatusTone?
    var detail: String?
    var trailing: String?
    var secondaryAction: StatusAction?
    var action: StatusAction?
    var menu: [StatusAction] = []
    var toggle: Binding<Bool>?
    // An × at the end of the row, for an action that only closes it (Hide).
    var dismiss: StatusAction?

    var body: some View {
        HStack(alignment: .center, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: StatusMetrics.symbolSpacing) {
                if let tone {
                    Image(systemName: tone.symbol)
                        .font(.system(size: 8))
                        .foregroundStyle(tone.color)
                        .shadow(color: tone.color.opacity(tone == .ok || tone == .warning || tone == .bad ? 0.7 : 0), radius: 3)
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: StatusMetrics.symbolWidth)
                        .accessibilityHidden(true)
                } else {
                    Color.clear.frame(width: StatusMetrics.symbolWidth, height: 1)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(BP.sans(13, .semibold))
                            .tracking(-0.1)
                        if let tag {
                            Text(tag)
                                .font(BP.sans(11, .medium))
                                .foregroundStyle(BP.fg2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(BP.chipFill, in: Capsule())
                                .overlay(Capsule().strokeBorder(BP.chipLine, lineWidth: 1))
                        }
                    }
                    if let value {
                        Text(value)
                            .font(BP.sans(12))
                            .foregroundStyle(BP.fg2)
                            .contentTransition(.opacity)
                    }
                    if let detail {
                        Text(detail)
                            .font(BP.sans(12))
                            .foregroundStyle(BP.fg2)
                            .textSelection(.enabled)
                    }
                }
            }

            if secondaryAction != nil || action != nil || !menu.isEmpty || toggle != nil || trailing != nil || dismiss != nil {
                Spacer(minLength: 12)
            }
            if let trailing {
                Text(trailing)
                    .font(BP.sans(12))
                    .monospacedDigit()
                    .foregroundStyle(BP.fg2)
                    .multilineTextAlignment(.trailing)
                    .padding(.trailing, action == nil && menu.isEmpty ? 0 : 8)
            }
            if let toggle {
                Toggle(title, isOn: toggle)
                    .toggleStyle(.switch)
                    .labelsHidden()
            }
            if let secondaryAction {
                button(secondaryAction)
                    .disabled(!secondaryAction.isEnabled)
                    .help(secondaryAction.help ?? "")
                    .accessibilityLabel("\(secondaryAction.label), \(title)")
                    .padding(.trailing, 8)
            }
            if let action {
                button(action)
                    .disabled(!action.isEnabled)
                    .help(action.help ?? "")
                    .accessibilityLabel("\(action.label), \(title)")
            }
            if !menu.isEmpty {
                Menu {
                    menuItems(menu, hidingUnavailable: false)
                } label: {
                    Label("More", systemImage: "ellipsis")
                        .labelStyle(.iconOnly)
                }
                .menuStyle(.button)
                .buttonStyle(.pillSecondary)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("More actions")
                .accessibilityLabel("More actions, \(title)")
                .padding(.leading, action == nil ? 0 : 8)
            }
            if let dismiss {
                Button(dismiss.label, systemImage: "xmark", action: dismiss.perform)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(BP.fg3)
                    .help(dismiss.label)
                    .accessibilityLabel("\(dismiss.label), \(title)")
                    .padding(.leading, action == nil && menu.isEmpty ? 0 : 12)
            }
        }
        .accessibilityElement(children: .combine)
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .contextMenu {
            menuItems([action, secondaryAction].compactMap { $0 } + menu + [dismiss].compactMap { $0 }, hidingUnavailable: true)
        }
    }

    @ViewBuilder
    private func menuItems(_ items: [StatusAction], hidingUnavailable: Bool) -> some View {
        let shown = hidingUnavailable ? items.filter(\.isEnabled) : items
        ForEach(Array(shown.enumerated()), id: \.offset) { index, item in
            if item.startsGroup && index > 0 { Divider() }
            Button(item.label, role: item.role, action: item.perform)
                .disabled(!item.isEnabled)
            if let reason = item.disabledReason { Text(reason) }
        }
    }

    @ViewBuilder
    private func button(_ action: StatusAction) -> some View {
        if action.isProminent {
            Button(action.label, role: action.role, action: action.perform)
                .buttonStyle(.pill)
        } else {
            Button(action.label, role: action.role, action: action.perform)
                .buttonStyle(.pillSecondary)
        }
    }
}

struct StatusView: View {
    @State private var managingEngines = false
    @Environment(SystemStatus.self) private var status
    private var switcher: EngineSwitcher { .shared }
    var openPane: ((Pane) -> Void)?
    // Two of the Game Defaults (GameDefaults), read when the page opens; the switches write them straight away.

    private static let updateBlockPrompt =
        String(localized: "Steam client updates may break Bridgeplay. If you don't want to wait for Bridgeplay to be updated to be compatible with future Steam versions at the cost of not getting updates to the Steam client, you can stop the Steam client from updating itself. You also miss Steam's security fixes.")

    var body: some View {
        Group {
            if let snapshot = status.snapshot {
                statusForm(snapshot)
            } else {
                SkeletonPage(label: String(localized: "Checking"))
            }
        }
        .navigationTitle("Status")
        .toolbar {
            if #available(macOS 26.1, *) {
                ToolbarItem(placement: .primaryAction) { refreshButton }
                    .visibilityPriority(.high)
            } else {
                ToolbarItem(placement: .primaryAction) { refreshButton }
            }
        }
        .confirmationDialog(
            String(localized: "Block Steam client updates?"),
            isPresented: asking(.blockUpdates),
            titleVisibility: .visible
        ) {
            Button("Block Updates", role: .destructive) {
                Task { await status.setUpdateBlock(true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(Self.updateBlockPrompt)
        }
        .confirmationDialog(
            String(localized: "Replace Steam with Valve's bundle?"),
            isPresented: asking(.replaceSteam),
            titleVisibility: .visible
        ) {
            Button("Replace Steam", role: .destructive) {
                Task { await status.repairSteam() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                String(localized: "This will restore Steam itself to its original state but does not remove the support components used by Bridgeplay.")
            )
        }
        .confirmationDialog(
            status.pendingRemoval.map {
                String(localized: "Remove the \(SupportedRunners.displayVersion(forID: $0)) copy?")
            } ?? "",
            isPresented: asking(.removeBuild),
            titleVisibility: .visible
        ) {
            Button("Remove Copy", role: .destructive) {
                Task { await status.removePendingBuild() }
            }
            Button("Cancel", role: .cancel) { status.cancelBuildRemoval() }
        } message: {
            Text("CrossOver itself is not removed.")
        }
        .sheet(isPresented: Binding(get: { status.uninstallPlan != nil },
                                    set: { if !$0 { status.uninstallPlan = nil } })) {
            if let plan = status.uninstallPlan {
                UninstallPlanSheet(plan: plan) { trashing in
                    Task { await status.removeEverything(plan: plan, trashing: trashing) }
                }
            }
        }
        .sheet(isPresented: Binding(get: { status.uninstallChecklist != nil },
                                    set: { if !$0 { status.uninstallChecklist = nil } })) {
            if let checklist = status.uninstallChecklist {
                UninstallChecklistSheet(checklist: checklist) { await status.verifyUninstall() }
            }
        }
        .confirmationDialog(
            String(localized: "Move these prefixes to the Trash?"),
            isPresented: asking(.trashLeftoverPrefixes),
            titleVisibility: .visible
        ) {
            Button("Move to Trash", role: .destructive) {
                Task { await status.trashLeftoverPrefixes() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Saves a game keeps in its prefix go with it. You can put them back from the Trash until you empty it.")
        }
        .confirmationDialog(
            String(localized: "Stop the leftover Wine processes?"),
            isPresented: asking(.stopLeftovers),
            titleVisibility: .visible
        ) {
            Button("Stop Processes", role: .destructive) {
                Task { await status.stopLeftoversAndRetry() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(status.leftoverRunner.map {
                String(localized: "Bridgeplay stops \($0.names) from build \($0.builds), then tries again. Unsaved progress in a game or Wine tool that is still open is lost.")
            } ?? "")
        }
        .confirmationDialog(
            CrossOverLicense.notActivatedTitle,
            isPresented: asking(.installUnlicensed),
            titleVisibility: .visible
        ) {
            Button("Continue Anyway") {
                Task { await status.installIntoSteam() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                CrossOverLicense.notActivatedAdvice
                    + String(localized: " Bridgeplay can be deployed, but the CrossOver compatibility tool cannot be installed without a valid license.")
            )
        }
        .task {
            if status.snapshot == nil { await status.refresh() }
            else { await switcher.refreshConfig() }
        }
        .confirmationDialog(
            CrossOverLicense.notActivatedTitle,
            isPresented: asking(.toolUnlicensed),
            titleVisibility: .visible
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(CrossOverLicense.notActivatedAdvice)
        }
        .defaultEngineDialog()
    }

    private func asking(_ confirmation: SystemStatus.Confirmation) -> Binding<Bool> {
        Binding(
            get: { status.pendingConfirmation == confirmation },
            set: { shown in
                if !shown, status.pendingConfirmation == confirmation {
                    status.pendingConfirmation = nil
                }
            }
        )
    }

    private func statusForm(_ snapshot: StatusSnapshot) -> some View {
        ScrollViewReader { proxy in
            form(snapshot)
                .onChange(of: status.highlightedRow) { _, row in
                    guard let row else { return }
                    withAnimation { proxy.scrollTo(row, anchor: .center) }
                }
        }
    }

    @ViewBuilder
    private func activityRow(for build: String? = nil) -> some View {
        if status.installingEngineBuild == build, let activity = status.activity {
            if DownloadMeter.shared.fraction != nil {
                DownloadStrip()
            } else {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(DownloadMeter.shared.title ?? activity)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func form(_ snapshot: StatusSnapshot) -> some View {
        Form {
            migrationRows

            if let failure = status.failure {
                StatusRow(
                    title: String(localized: "Failed"),
                    value: failure,
                    tone: .bad,
                    action: status.leftoverRunner != nil
                        ? StatusAction(label: String(localized: "Stop Wine Processes"), isEnabled: status.isIdle) {
                            status.pendingConfirmation = .stopLeftovers
                        }
                        : status.failureRemedy?.settingsPane.map { pane in
                            StatusAction(label: Remedy.settingsButton) {
                                Remedy.openSettings(pane)
                            }
                        },
                    menu: ErrorReport.actions(failure, in: "Status")
                )
            } else if let outcome = status.outcome {
                StatusRow(title: String(localized: "Done"), value: outcome, tone: .ok)
            }

            if let failure = status.templateCleanupFailure {
                StatusRow(title: String(localized: "Template cleanup incomplete"), value: failure, tone: .warning)
            }

            activityRow()

            let showEngines = managingEngines
                || status.installingEngineBuild != nil || status.highlightedRow != nil
            Section("Default Engine") {
                if !snapshot.installedRunners.isEmpty {
                    DefaultEnginePicker(expanded: $managingEngines, buildSize: buildSize,
                                        openGames: openPane.map { open in { open(.games) } })
                }
                if showEngines || status.freeEngineState(FreeEngineWinecx.current.build) != .current
                    || status.defaultWinecx == nil {
                    winecxRows(snapshot)
                }
                if snapshot.installedRunners.isEmpty {
                    Button(managingEngines ? String(localized: "Done") : String(localized: "Other Engines")) {
                        managingEngines.toggle()
                    }
                }
            }
            if showEngines {
                engineSections(snapshot)
            }

            LastLaunchSection(launches: snapshot.recentLaunches, openPane: openPane)

            Section("Steam") {
                StatusRow(
                    title: String(localized: "Location"),
                    value: SupportPaths.Steam.app.path(percentEncoded: false),
                    action: StatusAction(
                        label: String(localized: "Choose\u{2026}"),
                        help: String(localized: "Use a copy of Steam from another folder or drive."),
                        isEnabled: status.isIdle
                    ) { Task { await status.chooseSteam() } }
                )
                steamRow(snapshot.steam, payload: snapshot.payload)
                if snapshot.steamRunning && !HeroState.make(snapshot).ready {
                    StatusRow(
                        title: String(localized: "Steam is running"),
                        value: String(localized: "Close Steam before continuing."),
                        tone: .info
                    )
                }
                updateBlockRow(snapshot.updateBlocked)
                controllerRow
                if !status.leftoverPrefixes.isEmpty {
                    leftoverPrefixesRow
                }
                if status.steamSignedAdHoc {
                    adHocSteamRow
                } else if status.signingIdentityReady == false {
                    StatusRow(
                        title: String(localized: "Trust Bridgeplay on this Mac"),
                        value: String(localized: "Keeps your controller working after Bridgeplay updates. Adds a certificate for this Mac to your login keychain. If macOS then asks for your password, choose Always Allow."),
                        tone: .info,
                        action: StatusAction(
                            label: String(localized: "Trust"),
                            isEnabled: status.isIdle
                        ) { Task { await status.trustThisMac() } }
                    )
                }
            }

            BetaUpdatesSection()

            Section("Graphics") {
                graphicsRows(snapshot)
            }
            componentsSection(snapshot.payload)

            dangerSection
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .top, spacing: 0) { StatusHero(snapshot: snapshot) }
        // The same readable column as Game Defaults and the Guide
        .frame(maxWidth: BP.pageWidth, maxHeight: .infinity)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // The 3.0 folder move: a failure blocks installing until it is tried again or skipped,
    // and files it could not move are named so they are not lost track of.
    @ViewBuilder
    private var migrationRows: some View {
        let migration = MigrationLaunch.shared
        if let failure = migration.failure {
            StatusRow(
                title: String(localized: "Moving to the Bridgeplay folders failed"),
                value: failure,
                tone: .bad,
                detail: String(localized: "Installing and setting up wait until the move is done. Skipping leaves your files in the old notproton folders and tries again at the next launch."),
                secondaryAction: StatusAction(
                    label: String(localized: "Skip"),
                    isEnabled: !migration.isRunning
                ) { migration.skip() },
                action: StatusAction(
                    label: String(localized: "Try Again"),
                    isProminent: true,
                    isEnabled: !migration.isRunning
                ) { Task { await migration.retry(status) } },
                menu: ErrorReport.actions(failure, in: "Folder move")
            )
        }
        if !migration.keptNotes.isEmpty {
            StatusRow(
                title: String(localized: "Some files stayed in the old folders"),
                value: String(localized: "The new Bridgeplay folders already had files with these names, so nothing was overwritten."),
                tone: .warning,
                detail: migration.keptNotes.joined(separator: "\n")
            )
        }
    }

    // Games Steam uninstalled whose prefixes are still on disk
    private var leftoverPrefixesRow: some View {
        let items = status.leftoverPrefixes
        let size = SetupChecks.size(items.reduce(0) { $0 + $1.bytes })
        let value = items.count == 1
            ? String(localized: "\(items[0].prefix.title) was uninstalled. Its prefix still uses \(size).")
            : String(localized: "Prefixes of uninstalled games still use \(size): \(ListFormatter.localizedString(byJoining: items.map(\.prefix.title))).")
        return StatusRow(
            title: String(localized: "Uninstalled games"),
            value: value,
            tone: .info,
            secondaryAction: StatusAction(label: String(localized: "Keep"), isEnabled: status.isIdle) {
                status.keepLeftoverPrefixes()
            },
            action: StatusAction(label: String(localized: "Move to Trash…"), isEnabled: status.isIdle) {
                status.askToTrashLeftoverPrefixes()
            }
        )
    }

    // A summary: the Controllers page does the setup. A reset macOS refused leaves Steam's old
    // approval in place, and macOS then blocks the controller without asking.
    private var controllerRow: some View {
        let blocked = !status.controllerResetFailures.isEmpty
        return StatusRow(
            title: blocked ? String(localized: "Controllers may not work") : String(localized: "Controllers"),
            value: blocked
                ? String(localized: "macOS kept Steam's old controller permission. Open Controllers to fix it.")
                : String(localized: "Connect, allow and test a controller."),
            tone: blocked ? .warning : nil,
            action: openPane.map { open in
                StatusAction(label: String(localized: "Open Controllers"), isProminent: blocked) { open(.controllers) }
            }
        )
    }

    // Steam was last signed ad hoc, which drops its controller permission. Signing it with the
    // identity first (Trust makes one), then allowing Steam once, keeps it across updates.
    private var adHocSteamRow: some View { Self.adHocSteamRow(status) }

    // Also shown in the Controllers page's Allow Steam step.
    static func adHocSteamRow(_ status: SystemStatus) -> StatusRow {
        let trusted = status.signingIdentityReady != false
        return StatusRow(
            title: String(localized: "Controllers need permission again"),
            value: trusted
                ? String(localized: "Steam was signed without Bridgeplay's certificate, so macOS forgot its controller permission. Sign Steam again, then turn Steam on in Input Monitoring and restart Steam.")
                : String(localized: "Steam was signed without a certificate, so macOS forgets its controller permission after every update. Trust Bridgeplay, install again, then turn Steam on in Input Monitoring."),
            tone: .warning,
            secondaryAction: trusted
                ? StatusAction(label: String(localized: "Sign Again"), isEnabled: status.isIdle) {
                    Task { await status.installIntoSteam() }
                }
                : StatusAction(label: String(localized: "Trust"), isEnabled: status.isIdle) {
                    Task { await status.trustThisMac() }
                },
            action: StatusAction(label: String(localized: "Open Input Monitoring"), isProminent: true) {
                SystemStatus.openInputMonitoring()
            }
        )
    }

    private var dangerSection: some View {
        Section {
            StatusRow(
                title: String(localized: "Repair Steam"),
                value: String(localized: "Restore Steam to its original state."),
                action: StatusAction(
                    label: String(localized: "Repair"),
                    role: .destructive,
                    isEnabled: status.isIdle
                ) { status.pendingConfirmation = .replaceSteam }
            )
            StatusRow(
                title: String(localized: "Remove Everything"),
                value: String(localized: "Remove Bridgeplay and restore Steam to its original state."),
                action: StatusAction(
                    label: String(localized: "Remove"),
                    role: .destructive,
                    isEnabled: status.isIdle && !status.isPlanningUninstall
                ) { Task { await status.planUninstall() } }
            )
        }
    }

    private var refreshButton: some View {
        Button("Refresh", systemImage: "arrow.clockwise") {
            AppUpdater.shared.checkInBackground()
            Task {
                await status.refresh()
                await status.updateEverything()
            }
        }
        .help(String(localized: "Check for a Bridgeplay update and bring Steam and the engines up to date"))
        .disabled(!status.isIdle)
    }

    private func installAction(prominent: Bool, label: String = String(localized: "Install")) -> StatusAction {
        StatusAction(
            label: label,
            isProminent: prominent,
            help: String(localized: "Install Bridgeplay into Steam."),
            isEnabled: status.canInstall
        ) {
            Task { await status.requestInstall() }
        }
    }

    @ViewBuilder
    private func steamRow(_ deployment: SteamDeployment, payload: PayloadState) -> some View {
        switch deployment {
        case .notInstalled:
            if let content = status.snapshot?.installContent, content.blocksInstallation {
                installedContentRow(content, deployment: deployment, payload: payload)
            } else {
                deploymentRow(deployment, payload: payload)
            }
        case .installed, .outdated:
            if let content = status.snapshot?.installContent, content != .unchecked {
                installedContentRow(content, deployment: deployment, payload: payload)
            } else {
                deploymentRow(deployment, payload: payload)
            }
        default:
            deploymentRow(deployment, payload: payload)
        }
    }

    @ViewBuilder
    private func installedContentRow(_ content: DeploymentContent.Status, deployment: SteamDeployment, payload: PayloadState) -> some View {
        switch content {
        case .unchecked, .current:
            let version: String? = switch deployment {
            case .installed(let version): version
            case .outdated(let deployed, _): deployed
            default: nil
            }
            deploymentRow(.installed(version: version), payload: payload)
        case .newerInstalled:
            StatusRow(title: "Bridgeplay", value: String(localized: "A newer build is installed."), tone: .neutral,
                      detail: String(localized: "Use the newer Bridgeplay app to update or repair the installed files."))
        case .unavailable(let reason):
            StatusRow(title: "Bridgeplay", value: String(localized: "Could not check installed files."), tone: .warning, detail: reason)
        case .update(let files):
            StatusRow(title: "Bridgeplay", value: String(localized: "Update available."), tone: .warning,
                      detail: String(localized: "This app includes newer files than those installed for Steam."),
                      action: installAction(prominent: true, label: String(localized: "Update")))
                .help(files.joined(separator: "\n"))
        case .repair(let files):
            StatusRow(title: "Bridgeplay", value: String(localized: "Installed files differ from this build."), tone: .warning,
                      detail: String(localized: "Restore the files included with this app."),
                      action: installAction(prominent: true, label: String(localized: "Repair")))
                .help(files.joined(separator: "\n"))
        case .unrecorded(let files):
            StatusRow(title: "Bridgeplay", value: String(localized: "Update available."), tone: .warning,
                      detail: String(localized: "This app includes updated files for Steam."),
                      action: installAction(prominent: true, label: String(localized: "Update")))
                .help(files.joined(separator: "\n"))
        }
    }

    @ViewBuilder
    private func deploymentRow(_ deployment: SteamDeployment, payload: PayloadState) -> some View {
        switch deployment {
        case .steamMissing:
            StatusRow(title: "Bridgeplay", value: String(localized: "Steam not found."), tone: .bad)
        case .notInstalled:
            StatusRow(
                title: "Bridgeplay",
                value: String(localized: "Not installed."),
                tone: .neutral,
                action: installAction(prominent: true)
            )
        case .installed(let version):
            if payload.isSteamComplete {
                StatusRow(
                    title: "Bridgeplay",
                    value: String(localized: "Installed") + (version.map { " (\(AppVersion.label(deployed: $0)))" } ?? ""),
                    tone: .ok
                )
            } else {
                StatusRow(
                    title: "Bridgeplay",
                    value: String(localized: "Steam integration needs repair."),
                    tone: .warning,
                    detail: steamRepairDetail(payload),
                    action: installAction(prominent: true)
                )
            }
        case .outdated:
            StatusRow(
                title: "Bridgeplay",
                value: String(localized: "Update available (\(ProductVersion.short))."),
                tone: .warning,
                action: installAction(prominent: true)
            )
        case .foreign(let insert):
            let tool = SteamBundle.foreignTool(in: insert, deployed: SupportPaths.Steam.deployedDylib.path(percentEncoded: false))
                ?? insert
            StatusRow(
                title: "Bridgeplay",
                value: String(localized: "\(tool) is already set up in Steam."),
                tone: .warning,
                detail: String(localized: "Repair Steam to remove it, then install Bridgeplay.")
            )
        }
    }

    private func updateBlockRow(_ blocked: Bool) -> some View {
        StatusRow(
            title: String(localized: "Block Steam Updates"),
            value: blocked
                ? String(localized: "Steam updates are blocked, security fixes included.")
                : String(localized: "A Steam client update may break Bridgeplay."),
            tone: blocked ? .warning : nil,
            toggle: blockUpdates
        )
        .disabled(!status.isIdle)
        .help("Steam client updates may break Bridgeplay.")
    }

    private var blockUpdates: Binding<Bool> {
        Binding(
            get: { status.snapshot?.updateBlocked ?? false },
            set: { wanted in
                if wanted {
                    status.pendingConfirmation = .blockUpdates
                } else {
                    Task { await status.setUpdateBlock(false) }
                }
            }
        )
    }

    @ViewBuilder
    private func engineSections(_ snapshot: StatusSnapshot) -> some View {
        let rows = status.crossOverRows
        let crossOvers = rows.filter { !$0.isFreeEngine }
        // Bridgeplay ARM64 has its own row below.
        let freeEngines = rows.filter { $0.isFreeEngine && FreeEngineArm64.release(build: $0.buildID) == nil }
        let tools = SupportedRunners.tools(for: snapshot.installedRunners)
        Section("Other Engines") {
            if status.canOfferArm64 {
                arm64Row
                activityRow(for: FreeEngineArm64.current.build)
            }
            ForEach(freeEngines.filter { FreeEngineWinecx.release(build: $0.buildID) == nil }) { row in
                engineRow(row, snapshot: snapshot, tools: tools)
            }
            otherEngines(snapshot, rows: crossOvers, tools: tools)
        }
    }

    @ViewBuilder
    private func otherEngines(_ snapshot: StatusSnapshot, rows crossOvers: [CrossOverRow], tools: [InstalledTool]) -> some View {
        if crossOvers.isEmpty {
            StatusRow(
                title: String(localized: "CrossOver"),
                value: String(localized: "Use your own licensed copy of CrossOver. It's sold separately by CodeWeavers."),
                tone: .neutral,
                action: addCrossOverAction(label: String(localized: "Add\u{2026}")),
                menu: [.getCrossOver]
            )
            .background { RowWash.crossOver }
        }
        ForEach(crossOvers) { row in
            engineRow(row, snapshot: snapshot, tools: tools)
        }
        let winehq = status.freeEngineState(FreeEngine.current.build)
        if Self.offersWineHQSetup(state: winehq, hasRunner: tools.contains { $0.build == FreeEngine.current.build }) {
            let outdated = winehq == .outdated
            StatusRow(
                title: "WineHQ",
                value: outdated
                    ? String(localized: "Needs \(FreeEngine.current.renderer.name) for fast Direct3D 11.")
                    : String(localized: "\(FreeEngine.current.bundleName.replacingOccurrences(of: ".app", with: "")) with \(FreeEngine.current.renderer.name), no CrossOver license needed."),
                tone: outdated ? .warning : .neutral,
                action: StatusAction(
                    label: outdated ? String(localized: "Update & Set Up") : String(localized: "Download & Set Up"),
                    isProminent: false,
                    help: String(localized: "Download WineHQ and set it up."),
                    isEnabled: status.canInstall
                ) { Task { await status.installFreeEngine() } }
            )
        }
        activityRow(for: FreeEngine.current.build)
    }

    nonisolated static func offersWineHQSetup(state: FreeEngineState, hasRunner: Bool) -> Bool {
        state == .outdated || (state == .missing && hasRunner)
    }

    @ViewBuilder
    private func winecxRows(_ snapshot: StatusSnapshot) -> some View {
        let rows = status.crossOverRows
        let tools = SupportedRunners.tools(for: snapshot.installedRunners)
        let winecx = status.freeEngineState(FreeEngineWinecx.current.build)
        let releases = FreeEngineWinecx.visibleReleases(installedBuilds: Set(rows.map(\.buildID)))
        if winecx == .missing, let offer = WinecxUpgrade.offer(snapshot) {
            // An older release is set up: it keeps running until this one is laid out.
            let new = StatusHero.engineName(offer.to)
            let old = StatusHero.engineName(offer.from)
            StatusRow(
                title: String(localized: "Update to \(new)"),
                value: String(localized: "\(new) is available. Games keep \(old) until you update."),
                tone: .warning,
                action: StatusAction(
                    label: String(localized: "Update to \(new)"),
                    help: String(localized: "Download \(new) and set it up. \(old) stays installed."),
                    isEnabled: status.canInstall
                ) { Task { await status.installWinecxEngine() } }
            )
        } else if winecx != .current {
            let outdated = winecx == .outdated
            StatusRow(
                title: FreeEngineWinecx.current.runner.releaseVersion,
                value: String(localized: "\(FreeEngineWinecx.current.runner.releaseVersion) with msync and D3DMetal, no CrossOver license needed."),
                tone: outdated ? .warning : .neutral,
                action: StatusAction(
                    label: outdated ? String(localized: "Update & Set Up") : String(localized: "Download & Set Up"),
                    isProminent: true,
                    help: String(localized: "Download WineCX and set it up."),
                    isEnabled: status.canInstall
                ) { Task { await status.installWinecxEngine() } }
            )
        }
        ForEach(releases, id: \.build) { release in
            if let row = rows.first(where: { $0.buildID == release.build }),
               release.build != FreeEngineWinecx.current.build || winecx == .current {
                engineRow(row, snapshot: snapshot, tools: tools)
            }
            activityRow(for: release.build)
        }
    }

    @ViewBuilder
    private func graphicsRows(_ snapshot: StatusSnapshot) -> some View {
        if let source = snapshot.gptkSource {
            StatusRow(
                title: "Game Porting Toolkit",
                value: String(localized: "Linked from \(source)."),
                tone: .ok
            )
        } else if snapshot.gptkWaiting != nil {
            StatusRow(
                title: "Game Porting Toolkit",
                value: String(localized: "Added. It's used once the WineCX Engine is set up."),
                tone: .neutral,
                action: StatusAction(
                    label: String(localized: "Rescan"),
                    help: String(localized: "Look for the Game Porting Toolkit again."),
                    isEnabled: status.canInstall
                ) { Task { await status.rescanGameportingToolkit() } }
            )
        } else {
            StatusRow(
                title: "Game Porting Toolkit",
                value: String(localized: "Not added. Needed for DirectX 12, DLSS and ray tracing. Get the .dmg from Apple, then click Rescan."),
                tone: .neutral,
                secondaryAction: StatusAction(
                    label: String(localized: "Get It from Apple"),
                    help: String(localized: "Open Apple's downloads page. Sign in, then download the latest Game Porting Toolkit .dmg.")
                ) { NSWorkspace.shared.open(GPTKImport.appleDownloads) },
                action: StatusAction(
                    label: String(localized: "Rescan"),
                    help: String(localized: "Look for the Game Porting Toolkit again."),
                    isEnabled: status.canInstall
                ) { Task { await status.rescanGameportingToolkit() } }
            )
        }
        if case .ready = snapshot.runner, !snapshot.payload.missing(origin: .patched).isEmpty {
            StatusRow(
                title: String(localized: "Compatibility Tool"),
                value: String(localized: "Patched components are missing."),
                tone: .warning,
                action: StatusAction(
                    label: String(localized: "Repair"),
                    isProminent: true,
                    help: String(localized: "Set up the compatibility tool again."),
                    isEnabled: status.isIdle && status.setupSource != nil
                ) { Task { await status.requestCompatibilityTool() } }
            )
        }
    }

    private var arm64Row: some View {
        let release = FreeEngineArm64.current
        let state = status.arm64SetupState
        let isDefault = switcher.defaultTool.map(EngineSwitch.isArm64) == true
        let update = StatusAction(
            label: String(localized: "Update & Set Up"),
            help: FreeEngineArm64.isHosted ? String(localized: "Download Bridgeplay ARM64 and set it up.") : FreeEngineArm64.step,
            isEnabled: status.canInstall
        ) { Task { await status.installArm64Engine() } }
        let remove = removeCopyAction(release.build, label: String(localized: "Remove\u{2026}"))
        let action: StatusAction? = switch state {
        case .missing:
            StatusAction(label: String(localized: "Get"),
                         help: FreeEngineArm64.isHosted ? String(localized: "Download Bridgeplay ARM64 and set it up.") : FreeEngineArm64.step,
                         isEnabled: status.canInstall) { Task { await status.installArm64Engine() } }
        case .outdated: update
        case .current:
            isDefault ? nil : StatusAction(
                label: String(localized: "Make Default"),
                isEnabled: status.canInstall && status.defaultWinecx != nil && !switcher.settingDefault
            ) { switcher.confirmingDefault = .arm64 }
        }
        return StatusRow(
            title: String(localized: "ARM64 engine"),
            value: state == .missing
                ? String(localized: "Play DirectX 11 games without Rosetta. DirectX 12 games switch to WineCX automatically.")
                : isDefault ? String(localized: "Build \(SupportedRunners.displayVersion(forID: release.build)), Steam's default engine")
                : String(localized: "Build \(SupportedRunners.displayVersion(forID: release.build))"),
            tag: String(localized: "Experimental"),
            tone: state == .current ? .ok : state == .outdated ? .warning : .neutral,
            trailing: state == .missing ? release.archiveBytes.formatted(.byteCount(style: .file)) : nil,
            action: action,
            menu: state == .missing ? [] : [remove]
        )
    }

    private func engineRow(_ row: CrossOverRow, snapshot: StatusSnapshot, tools: [InstalledTool]) -> some View {
        let highlighted = status.highlightedRow == row.id
        let isCrossOver = !row.isFreeEngine
        let wine = FreeEngineWinecx.release(build: row.buildID)
        let active = tools.contains { $0.build == row.buildID && $0.name == switcher.defaultTool }
        let preview = FreeEngineWinecx.candidates.contains { $0.build == row.buildID }
        let recommended = row.buildID == FreeEngineWinecx.current.build
        let refresh = preview && status.freeEngineState(row.buildID) != .current
        let canChoose = row.copy == .ready && wine != nil && !active
        let choose = StatusAction(label: switcher.settingDefault ? String(localized: "Switching…") : String(localized: "Make Default"), isEnabled: status.canInstall && !switcher.settingDefault) {
            switcher.confirmingDefault = .winecx(row.buildID)
        }
        let games = openPane.map { open in
            StatusAction(label: String(localized: "Open Games")) { open(.games) }
        }
        let action: StatusAction?
        if refresh, let wine {
            action = StatusAction(label: String(localized: "Update & Set Up"), isEnabled: status.canInstall) {
                Task { await status.installWinecxEngine(wine) }
            }
        } else {
            action = crossOverAction(row, prominent: snapshot.runner == .none)
        }
        return StatusRow(
            title: wine?.runner.releaseVersion ?? row.title,
            value: wine != nil && row.copy == .ready
                ? (active ? String(localized: "Steam's default engine") : String(localized: "Installed"))
                : crossOverValue(row),
            tag: preview ? String(localized: "Experimental") : recommended ? String(localized: "Recommended") : nil,
            tone: refresh ? .warning : crossOverTone(row),
            detail: wine != nil && row.copy == .ready
                ? (recommended ? FreeEngineWinecx.optimizedLabel : nil)
                : crossOverDetail(row, tools: tools),
            trailing: row.copy == .ready && !preview ? buildSize(row.buildID) : nil,
            secondaryAction: refresh ? (canChoose ? choose : nil) : (preview && row.copy == .ready ? games : nil),
            action: canChoose && !refresh ? choose : action,
            menu: crossOverMenu(row)
        )
        // The app's folder shows on hover rather than as a line on the row.
        .help(row.install?.bundle.plainPath ?? "")
        .background {
            if isCrossOver { RowWash.crossOver }
            RowWash(fill: BP.accent.opacity(0.2), opacity: highlighted ? 1 : 0)
        }
        .animation(.easeInOut(duration: 0.3), value: highlighted)
        .id(row.id)
    }

    private func addCrossOverAction(label: String) -> StatusAction {
        StatusAction(
            label: label,
            help: String(localized: "Add a copy of CrossOver from another folder."),
            isEnabled: status.isIdle
        ) { Task { await status.addCrossOver() } }
    }

    private func crossOverValue(_ row: CrossOverRow) -> String {
        if let version = row.unsupportedVersion {
            let use = row.isFreeEngine ? SupportedRunners.freeEngineVersions : SupportedRunners.crossOverVersions
            return String(localized: "Version \(version) isn't supported. Use \(use).")
        }
        let build = String(localized: "Build \(SupportedRunners.displayVersion(forID: row.buildID))")
        switch row.copy {
        case .ready: return build
        case .none: return build + (row.licensed == false ? String(localized: ", not set up or activated") : String(localized: ", not set up"))
        case .unpatched: return build + String(localized: ", not patched")
        case .damaged: return build + String(localized: ", copy damaged")
        case .unsupported: return build + String(localized: ", not supported")
        }
    }

    private func crossOverTone(_ row: CrossOverRow) -> StatusTone {
        if row.unsupportedVersion != nil { return .neutral }
        switch row.copy {
        case .none: return row.licensed == false ? .warning : .neutral
        case .ready: return .ok
        case .unpatched, .damaged, .unsupported: return .warning
        }
    }

    private func crossOverDetail(_ row: CrossOverRow, tools: [InstalledTool]) -> String? {
        var lines: [String] = []
        if row.copy == .ready || row.copy == .unpatched {
            let names = tools.filter { $0.build == row.buildID }.map(\.display)
            lines.append(contentsOf: names)
        }
        if row.copy == .none, row.licensed == false { lines.append("\(String(localized: "Open CrossOver to activate it.")) \(CrossOverLicense.trialUnsupported)") }
        if row.install == nil, row.copy != .unsupported {
            lines.append(String(localized: "CrossOver app not found."))
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    private func crossOverAction(_ row: CrossOverRow, prominent: Bool) -> StatusAction? {
        let install = row.install
        switch row.copy {
        case .none where row.canSetUp:
            return StatusAction(
                label: String(localized: "Set Up"),
                isProminent: prominent,
                help: String(localized: "Copy \(row.title) and set up its compatibility tool."),
                isEnabled: status.canInstall
            ) { Task { await status.requestCompatibilityTool(from: install, replacingExisting: row.replaceOnSetup) } }
        case .unpatched where row.canSetUp, .damaged where row.canSetUp:
            return StatusAction(
                label: String(localized: "Repair"),
                isProminent: true,
                help: String(localized: "Copy \(row.title) again."),
                isEnabled: status.canInstall
            ) { Task { await status.requestCompatibilityTool(from: install, replacingExisting: row.replaceOnSetup) } }
        case .unsupported:
            return removeCopyAction(row.buildID, label: String(localized: "Remove\u{2026}"))
        default:
            return nil
        }
    }

    private func crossOverMenu(_ row: CrossOverRow) -> [StatusAction] {
        var items: [StatusAction] = []
        let install = row.install
        if row.copy == .ready {
            items.append(StatusAction(
                label: String(localized: "Reinstall"),
                help: String(localized: "Copy \(row.title) again."),
                isEnabled: status.canInstall && row.canSetUp
            ) { Task { await status.requestCompatibilityTool(from: install, replacingExisting: true) } })
        }
        let shown = install?.bundle
            ?? (row.copy == .none ? nil : SupportPaths.runnerRoot(forBuild: row.buildID))
        if let shown {
            items.append(StatusAction(label: String(localized: "Show in Finder")) {
                NSWorkspace.shared.activateFileViewerSelecting([shown])
            })
        }
        if [.ready, .unpatched, .damaged].contains(row.copy) {
            var remove = removeCopyAction(row.buildID, label: String(localized: "Remove Copy\u{2026}"))
            remove.startsGroup = true
            items.append(remove)
        }
        if let install, row.isManual {
            items.append(StatusAction(
                label: String(localized: "Remove from List"),
                isEnabled: status.isIdle,
                startsGroup: !items.contains(where: \.startsGroup)
            ) { Task { await status.removeFromList(install) } })
        }
        if !row.isFreeEngine {
            var add = addCrossOverAction(label: String(localized: "Add CrossOver\u{2026}"))
            add.startsGroup = true
            items.append(add)
        }
        return items
    }

    private func buildSize(_ build: String) -> String? {
        guard let runner = status.runnerSizes[build] else { return nil }
        let flavors = SupportedRunners.build(id: build)?.tools.map(\.flavor) ?? []
        return Self.sizeText(runner: runner, templates: status.templateSizes[build] ?? [:], flavors: flavors)
    }

    nonisolated static func sizeText(runner: Int64, templates: [CompatTool.Flavor: Int64], flavors: [CompatTool.Flavor]) -> String {
        let lines: [String]
        if flavors.count > 1 {
            lines = flavors.compactMap { flavor in
                guard let bytes = templates[flavor], bytes > 0 else { return nil }
                return String(localized: "\(flavor.name) templates \(bytes.formatted(.byteCount(style: .file)))")
            }
        } else {
            let bytes = templates.values.reduce(0, +)
            lines = bytes > 0 ? [String(localized: "Templates \(bytes.formatted(.byteCount(style: .file)))")] : []
        }
        return ([String(localized: "Runner \(runner.formatted(.byteCount(style: .file)))")] + lines).joined(separator: "\n")
    }

    private func removeCopyAction(_ build: String, label: String) -> StatusAction {
        let installed = SupportedRunners.tools(for: status.snapshot?.installedRunners ?? [])
        let reason = SystemStatus.removalBlock(build, defaultTool: switcher.defaultTool, installed: installed.map(\.name))
        return StatusAction(
            label: label,
            role: .destructive,
            help: reason ?? String(localized: "Delete Bridgeplay's copy of this build."),
            isEnabled: status.canInstall && reason == nil,
            disabledReason: reason
        ) {
            status.requestBuildRemoval(build)
        }
    }

    private func steamRepairDetail(_ payload: PayloadState) -> String {
        if let problem = payload.manifestProblem { return problem }
        var names = payload.missingSteamFiles
        if payload.signatureDatabase == nil { names.append(String(localized: "Signature database")) }
        return String(localized: "Missing: \(names.joined(separator: ", ")). Install to restore these files for your macOS user.")
    }

    private func fetchAction() -> StatusAction {
        StatusAction(
            label: String(localized: "Fetch Valve Binaries"),
            isProminent: true,
            help: String(localized: "Download missing Valve binaries."),
            isEnabled: status.canInstall
        ) { Task { await status.fetchValveBinaries() } }
    }

    @ViewBuilder
    private func componentsSection(_ payload: PayloadState) -> some View {
        if let problem = payload.manifestProblem {
            Section("Bridgeplay Components") {
                StatusRow(title: String(localized: "Components"), value: String(localized: "Component list unreadable."), tone: .bad, detail: problem)
            }
        } else if payload.isComplete {
            Section("Bridgeplay Components") {
                StatusRow(
                    title: String(localized: "Components"), value: String(localized: "Ready."), tone: .ok,
                    trailing: status.bridgeCopyBytes > 0
                        ? String(localized: "Copies on other drives \(status.bridgeCopyBytes.formatted(.byteCount(style: .file)))") : nil
                )
            }
        } else if payload.isEmpty {
            Section("Bridgeplay Components") {
                StatusRow(title: String(localized: "Components"), value: String(localized: "Not yet deployed."), tone: .neutral)
            }
        } else {
            Section("Bridgeplay Components") {
                if !payload.missing.isEmpty {
                    let names = payload.missing.map(\.path).joined(separator: ", ")
                    StatusRow(
                        title: String(localized: "Missing."),
                        value: names,
                        tone: .bad,
                        action: payload.missing.contains(where: { $0.origin.isFetchable })
                            ? fetchAction() : nil
                    )
                }
                if !payload.overlayShimPresent {
                    StatusRow(title: String(localized: "Overlay shim"), value: String(localized: "Missing."), tone: .bad)
                }
                if payload.signatureDatabase == nil {
                    StatusRow(title: String(localized: "Signature database"), value: String(localized: "Missing."), tone: .bad)
                }
            }
        }
    }
}

// Shown above every pane when Steam lost Bridgeplay (or has an older copy) and Bridgeplay
// could not put it back on its own. One button; the install flow does the rest.
struct PatchBanner: View {
    @Environment(SystemStatus.self) private var status
    let banner: SteamPatchKeeper.Banner

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(banner.title).font(.headline)
                Text(banner.message)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            if status.activity != nil {
                ProgressView().controlSize(.small)
            }
            Button(banner.button) { Task { await status.reapplyFromBanner() } }
                .buttonStyle(.borderedProminent)
                .disabled(!banner.canApply || !status.isIdle)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .combine)
    }
}

// A rounded wash drawn just outside a row: the faint brand tint behind CrossOver rows, and
// the highlight a re-added copy gets.
private struct RowWash<Fill: ShapeStyle>: View {
    let fill: Fill
    var opacity: Double

    var body: some View {
        RoundedRectangle(cornerRadius: BP.rowRadius, style: .continuous)
            .fill(fill)
            .opacity(opacity)
            .padding(-6)
            .accessibilityHidden(true)
    }
}

extension RowWash<LinearGradient> {
    static var crossOver: Self { Self(fill: BP.iridescent, opacity: 0.07) }
}
