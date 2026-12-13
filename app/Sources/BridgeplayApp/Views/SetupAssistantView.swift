import SwiftUI
import UniformTypeIdentifiers
import BridgeplayUI

// First-run Setup Assistant. Built from the Status page's own pieces (a grouped Form of
// StatusRows with StatusTone dots and StatusActions) so it reads as part of the same app.
// Each step checks first; buttons appear only for what a check could not do on its own.
struct SetupAssistantView: View {
    @Environment(SystemStatus.self) private var status
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var model: SetupAssistant
    // How many rows of the current step have resolved; the rest still show "Checking…".
    @State private var revealed: Int
    @State private var forward = true
    @State private var confirmingRepair = false
    @State private var showingRisks: Bool
    private let fixedReveal: Int?
    private let onClose: (() -> Void)?
    private let onOpenControllers: (() -> Void)?

    init(model: SetupAssistant = SetupAssistant(), revealed: Int? = nil, showingRisks: Bool = false,
         onOpenControllers: (() -> Void)? = nil, onClose: (() -> Void)? = nil) {
        self.onOpenControllers = onOpenControllers
        _model = State(initialValue: model)
        _revealed = State(initialValue: revealed ?? 0)
        _showingRisks = State(initialValue: showingRisks)
        fixedReveal = revealed
        self.onClose = onClose
    }

    private func close() {
        if let onClose { onClose() } else { dismiss() }
    }

    fileprivate static let pageSpring = Animation.spring(response: 0.42, dampingFraction: 0.86)
    static let rowSpring = Animation.spring(response: 0.32, dampingFraction: 0.8)

    static func pageAnimation(reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeOut(duration: 0.2) : pageSpring
    }

    static func rowAnimation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : rowSpring
    }

    private var rowAnimation: Animation? { Self.rowAnimation(reduceMotion: reduceMotion) }

    var body: some View {
        HStack(spacing: 0) {
            SetupArt(step: model.step, progress: finishedFraction, running: model.step == .finish && model.isWorking)
                .overlay(alignment: .topLeading) {
                    HStack(spacing: 4.4) {
                        BridgeplayMark(size: 22)
                        Text(verbatim: "Bridgeplay")
                            .font(BP.display(13))
                            .foregroundStyle(BP.iridescent)
                    }
                    .padding(22)
                }
                .frame(width: 240)
                .animation(Self.pageAnimation(reduceMotion: reduceMotion), value: model.step)
            Rectangle().fill(BP.line).frame(width: 1)
            main
        }
        .frame(width: 780, height: 580)
        .background(BP.bg)
        .foregroundStyle(BP.fg)
        .environment(\.colorScheme, .dark)
        .tint(BP.accent)
        .task(id: model.step) { await wave() }
        .onChange(of: reduceMotion) {
            if reduceMotion, fixedReveal == nil { revealed = .max }
        }
        .task { await model.locateSteam(status) }
        // Space freed or Steam moved while Setup was in the background.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            _ = model.refreshSpace()
            model.refreshSteam()
        }
    }

    private var finishedFraction: Double {
        switch model.step {
        case .mac, .graphics, .steam: 0
        case .finish: Double(model.tasks.filter { $0.state == .done }.count) / Double(max(model.tasks.count, 1))
        case .done: 1
        }
    }

    private var main: some View {
        VStack(spacing: 0) {
            StepBar(current: model.step)
                .padding(.horizontal, 28)
                .padding(.top, 26)
                .padding(.bottom, 4)
            ZStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        content
                        if let message = model.message {
                            let toolkitAbsent = model.step == .graphics
                                && model.toolkitPlan == .without(.notInDownload)
                                && message == model.toolkitPlan.message
                            SetupCard {
                                WizardRow(row: StatusRow(title: toolkitAbsent ? String(localized: "Game Porting Toolkit") : String(localized: "Something went wrong"),
                                          value: message, tone: toolkitAbsent ? .info : .bad,
                                          action: failureAction(message, in: "Setup")))
                            }
                        }
                    }
                    .padding(.horizontal, 28)
                    .padding(.top, 20)
                    .padding(.bottom, 24)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollIndicators(.never)
                .id(model.step)
                .transition(pageTransition)
            }
            .clipped()
            // Pinned above the footer, so it stays in view however long the step's content is.
            if DownloadMeter.shared.fraction != nil {
                Rectangle().fill(BP.line).frame(height: 1)
                DownloadStrip().padding(.horizontal, 28).padding(.vertical, 12)
            }
            Rectangle().fill(BP.line).frame(height: 1)
            footer
                .padding(.horizontal, 24)
                .padding(.vertical, 14)
        }
    }

    private var pageTransition: AnyTransition {
        if reduceMotion { return .opacity }
        return .asymmetric(
            insertion: .move(edge: forward ? .trailing : .leading).combined(with: .opacity),
            removal: .move(edge: forward ? .leading : .trailing).combined(with: .opacity)
        )
    }

    // Rows resolve one after another so the checks read as work being done, not a wall of
    // results. Reduce Motion shows them all at once.
    private func wave() async {
        if let fixedReveal { revealed = fixedReveal; return }
        guard !reduceMotion else { revealed = .max; return }
        revealed = 0
        try? await Task.sleep(for: .milliseconds(260))
        for index in 1...5 {
            guard !Task.isCancelled, revealed != .max else { return }
            withAnimation(rowAnimation) { revealed = index }
            try? await Task.sleep(for: .milliseconds(210))
        }
        if !Task.isCancelled { revealed = .max }
    }

    private func go(forward: Bool, _ change: () -> Void) {
        self.forward = forward
        withAnimation(Self.pageAnimation(reduceMotion: reduceMotion), change)
    }

    // One row of the wave: pending rows keep their title and show a spinner in place of the
    // result, then swap in the real value and tone.
    private func checked(_ index: Int, _ row: StatusRow) -> some View {
        let pending = index >= revealed
        var shown = row
        if pending {
            shown.value = String(localized: "Checking…")
            shown.tone = .neutral
            shown.detail = nil
            shown.action = nil
            shown.secondaryAction = nil
            shown.trailing = nil
        }
        return WizardRow(row: shown, pending: pending)
            .animation(rowAnimation, value: pending)
    }

    @ViewBuilder
    private var content: some View {
        switch model.step {
        case .mac: macStep
        case .graphics: graphicsStep
        case .steam: steamStep
        case .finish: finishStep
        case .done: doneStep
        }
    }

    // MARK: Steps

    @ViewBuilder
    private var macStep: some View {
        StepHeader(step: model.step, title: "Check your Mac", detail: String(localized: "A few quick checks first."))
        SetupCard {
            checked(0, StatusRow(title: String(localized: "Apple silicon"),
                      value: model.appleSilicon ? SetupChecks.chipName : String(localized: "Intel Macs aren't supported."),
                      tone: model.appleSilicon ? .ok : .bad))
            SetupHairline()
            checked(1, StatusRow(title: String(localized: "macOS \(SetupChecks.minimumMacOS) or later"),
                      value: model.macOSSupported ? SetupChecks.macOSDisplay : String(localized: "\(SetupChecks.macOSDisplay). Update macOS first."),
                      tone: model.macOSSupported ? .ok : .bad))
            SetupHairline()
            checked(2, spaceRow)
            SetupHairline()
            checked(3, StatusRow(title: String(localized: "Rosetta 2"),
                      value: model.rosettaInstalled ? String(localized: "Installed.") : model.rosettaNote ?? String(localized: "Asks for your Mac password."),
                      tone: model.rosettaInstalled ? .ok : .warning,
                      action: model.rosettaInstalled ? nil : StatusAction(
                        label: String(localized: "Install"), isProminent: true, isEnabled: !model.isWorking
                      ) { Task { await model.installRosetta() } }))
            if let note = SetupChecks.accessNote(model.steamAccess) {
                SetupHairline()
                checked(4, StatusRow(title: String(localized: "Steam"), value: note,
                                     tone: model.steamAccess.needsOtherAccount ? .warning : .info))
            }
        }
    }

    private var spaceRow: StatusRow {
        let needed = SetupChecks.size(SetupChecks.requiredBytes)
        let value = model.freeBytes.map { String(localized: "\(SetupChecks.size($0)) free, \(needed) needed.") }
        guard !model.hasSpace else { return StatusRow(title: String(localized: "Free space"), value: value, tone: .ok) }
        let short = SetupChecks.size(SetupChecks.requiredBytes - (model.freeBytes ?? 0))
        return StatusRow(title: String(localized: "Free space"), value: value, tone: .bad,
                         detail: String(localized: "Free up another \(short)."),
                         secondaryAction: StatusAction(label: String(localized: "Open Storage")) { model.openStorageSettings() },
                         action: StatusAction(label: String(localized: "Check Again"), isProminent: true) { _ = model.refreshSpace() })
    }

    // The size comes from the signature file published beside the zip; offline it is left out.
    private var componentsNote: String {
        switch (model.componentsBytes.map(SetupChecks.size), model.addsSteamWithComponents) {
        case (let size?, true): String(localized: "\(size). Adds Steam too.")
        case (let size?, false): String(localized: "\(size) download.")
        case (nil, true): String(localized: "Adds Steam too.")
        case (nil, false): String(localized: "Apple's files, unmodified.")
        }
    }

    @ViewBuilder
    private var graphicsStep: some View {
        StepHeader(step: model.step, title: "Add Apple's game graphics",
                   detail: String(localized: "Apple's toolkit for DirectX 11 and 12 games."))
        SetupCard {
            if let gptk = model.gptk {
                WizardRow(row: StatusRow(title: String(localized: "Game Porting Toolkit"),
                          value: String(localized: "Ready from \(gptk.libRoot.path(percentEncoded: false))."),
                          tone: .ok, trailing: gptk.version))
            } else {
                // Apple's files unmodified, from Bridgeplay's installer release; Steam comes along when it's missing.
                // Not offered again once a download came without a toolkit it could use.
                if model.toolkitPlan.offersComponentsDownload {
                    WizardRow(row: StatusRow(title: String(localized: "Download with Bridgeplay"),
                              value: DownloadMeter.shared.title ?? model.gptkProgress ?? componentsNote,
                              action: StatusAction(label: String(localized: "Download"), isProminent: true,
                                                   help: String(localized: "Apple's files, unmodified, under Apple's non-commercial license."),
                                                   isEnabled: !model.isWorking) {
                                  Task { await model.downloadGPTK() }
                              }), symbol: "arrow.down.circle")
                    SetupHairline()
                }
                WizardRow(row: StatusRow(title: model.toolkitPlan.offersComponentsDownload
                                         ? String(localized: "Or download it from Apple")
                                         : String(localized: "Download it from Apple"),
                          value: String(localized: "Sign in and download the latest .dmg."),
                          action: StatusAction(label: String(localized: "Open Apple Downloads")) {
                              NSWorkspace.shared.open(GPTKImport.appleDownloads)
                          }), number: 1)
                SetupHairline()
                if let image = model.gptkImages.first {
                    WizardRow(row: StatusRow(title: String(localized: "Use the one in Downloads"),
                              value: image.lastPathComponent,
                              action: StatusAction(label: String(localized: "Use This"), isEnabled: !model.isWorking) {
                                  Task { await model.importGPTK(image) }
                              }), number: 2)
                } else {
                    WizardRow(row: StatusRow(title: String(localized: "Add the disk image"),
                              value: String(localized: "Drag the .dmg here, or choose it."),
                              action: StatusAction(label: String(localized: "Choose…"), isEnabled: !model.isWorking) { chooseImage() }),
                              number: 2)
                }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !model.isWorking, let url = urls.first(where: { $0.pathExtension.lowercased() == "dmg" }) else { return false }
            Task { await model.importGPTK(url) }
            return true
        }
        .task { await model.loadComponentsSize() }
        if model.gptk == nil {
            Text(ToolkitPlan.withoutNote.keepingLastWordsTogether)
                .font(BP.sans(12))
                .foregroundStyle(BP.fg3)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 2)
        }
    }

    @ViewBuilder
    private var steamStep: some View {
        StepHeader(step: model.step, title: "Sign in to Steam", detail: String(localized: "Setup continues once you're signed in."))
        // Above the rows, so it is read before the Set Up step patches Steam.
        RisksNote(expanded: $showingRisks)
        SetupCard {
            // Choose… for a Steam somewhere Setup didn't look, such as an external drive.
            checked(0, StatusRow(title: String(localized: "Steam"),
                      value: model.steamInstalled ? SupportPaths.Steam.app.path(percentEncoded: false)
                        : DownloadMeter.shared.title ?? model.steamProgress ?? String(localized: "Not installed."),
                      tone: model.steamInstalled ? .ok : .warning,
                      detail: model.steamInstalled ? nil : SetupChecks.accessNote(model.steamAccess),
                      secondaryAction: model.steamInstalled ? nil : StatusAction(
                        label: String(localized: "Choose…"), isEnabled: !model.isWorking
                      ) { Task { await model.chooseSteam(status) } },
                      action: model.steamInstalled ? nil : StatusAction(
                        label: String(localized: "Install Steam"), isProminent: true, isEnabled: !model.isWorking
                      ) { Task { await model.installSteam(with: status) } }))
            SetupHairline()
            checked(1, StatusRow(title: String(localized: "Steam account"),
                      value: model.signedIn ? String(localized: "Signed in.") : String(localized: "Waiting for sign-in."),
                      tone: model.signedIn ? .ok : .info,
                      action: model.signedIn || !model.steamInstalled ? nil : StatusAction(label: String(localized: "Open Steam"), isProminent: true) { model.openSteam() }))
            SetupHairline()
            checked(2, trustRow)
        }
    }

    // Optional: Continue does not wait for it. No password is asked for.
    private var trustRow: StatusRow {
        let title = String(localized: "Trust Bridgeplay on this Mac")
        switch model.trust {
        case .unknown, .needed:
            return StatusRow(title: title,
                             value: String(localized: "Keeps controllers working after updates."),
                             tone: .info,
                             action: StatusAction(label: String(localized: "Trust"),
                                                  help: String(localized: "Adds a certificate for this Mac to your login keychain."),
                                                  isEnabled: !model.isWorking && model.trust == .needed) {
                                 Task { await model.trustThisMac() }
                             })
        case .working:
            return StatusRow(title: title, value: String(localized: "Adding the certificate…"), tone: .info)
        case .done:
            return StatusRow(title: title, value: String(localized: "Done."), tone: .ok)
        case .declined(let note):
            return StatusRow(title: title, value: note, tone: .warning,
                             action: StatusAction(label: String(localized: "Try Again"), isEnabled: !model.isWorking) {
                                 Task { await model.trustThisMac() }
                             })
        }
    }

    @ViewBuilder
    private var finishStep: some View {
        StepHeader(step: model.step, title: "Set up Bridgeplay", detail: String(localized: "Steam closes for a moment."))
        // Above the tasks, so the button is in view without scrolling.
        if model.needsAppManagement {
            SetupCard {
                WizardRow(row: StatusRow(title: String(localized: "App Management"),
                          value: String(localized: "Turn on Bridgeplay in App Management."),
                          tone: .warning,
                          detail: String(localized: "Already on? Turn it off and on, or remove and re-add Bridgeplay."),
                          action: StatusAction(label: Remedy.settingsButton, isProminent: true) { model.openAppManagement() }))
            }
        } else if let tool = model.needsSteamRepair {
            SetupCard {
                WizardRow(row: StatusRow(title: String(localized: "Steam needs repair"),
                          value: String(localized: "\(tool) is set up in Steam. Repair Steam to remove it."),
                          tone: .warning,
                          action: StatusAction(label: String(localized: "Repair Steam"), isProminent: true) { confirmingRepair = true }))
            }
            .confirmationDialog(String(localized: "Replace Steam with Valve's bundle?"),
                                isPresented: $confirmingRepair, titleVisibility: .visible) {
                Button("Replace Steam", role: .destructive) { Task { await model.repairSteamAndRetry(with: status) } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(String(localized: "\(tool) will stop working in Steam, and Steam may quit for a moment."))
            }
        } else if model.tasks.contains(where: { $0.state != .done }) {
            approvals
        }
        SetupCard {
            ForEach(Array(model.tasks.enumerated()), id: \.element.id) { index, task in
                if index > 0 { SetupHairline() }
                WizardRow(row: StatusRow(title: task.title, value: value(of: task), tone: tone(of: task),
                                         action: report(task)),
                          pending: task.state == .running)
                    .animation(rowAnimation, value: task.state)
            }
        }
        let done = model.tasks.filter { $0.state == .done }.count
        HStack(spacing: 12) {
            GradientProgress(fraction: Double(done) / Double(max(model.tasks.count, 1)))
                .animation(rowAnimation, value: done)
            Text("\(done) of \(model.tasks.count)")
                .font(BP.sans(12, .medium))
                .monospacedDigit()
                .contentTransition(.numericText(value: Double(done)))
                .animation(rowAnimation, value: done)
                .foregroundStyle(BP.fg3)
        }
        .padding(.horizontal, 2)
    }

    // Told before Set Up is pressed, so the macOS dialogs that follow are expected. An older
    // install's certificate in the login keychain makes macOS ask for the login password, once
    // per signed file, until the user picks Always Allow; one in Bridgeplay's own keychain
    // never asks (LocalSigning). App Management can ask too.
    @ViewBuilder
    private var approvals: some View {
        SetupCard {
            if model.trust == .done, model.trustInLoginKeychain {
                WizardRow(row: StatusRow(title: String(localized: "Confirm the Steam update"),
                          value: String(localized: "macOS asks for your password once. Choose Always Allow."),
                          tone: .info))
                SetupHairline()
            }
            WizardRow(row: StatusRow(title: String(localized: "Allow Bridgeplay in App Management"),
                      value: String(localized: "If macOS asks, turn the switch on."),
                      tone: .info))
        }
    }

    // Points people who own CrossOver at it, and the rest at buying it, since that funds Wine.
    private var crossOverRow: StatusRow {
        let title = String(localized: "CrossOver")
        if CrossOverSource.discover().contains(where: \.isUsable) {
            return StatusRow(title: title, value: String(localized: "Found. Set it up in Status."), tone: .ok)
        }
        return StatusRow(title: title,
                         value: String(localized: "Own CrossOver? Bridgeplay can use it. Buying it funds Wine."),
                         tone: .neutral,
                         action: .getCrossOver)
    }

    @ViewBuilder
    private var doneStep: some View {
        StepHeader(step: model.step, title: "You're all set",
                   detail: String(localized: "Install a Windows game in Steam and press Play."),
                   emphasized: true)
        SetupCard {
            checked(0, StatusRow(title: String(localized: "Bridgeplay"), value: String(localized: "Installed in Steam."), tone: .ok))
            SetupHairline()
            checked(1, StatusRow(title: FreeEngineWinecx.current.runner.releaseVersion,
                      value: String(localized: "Default for Windows games."), tone: .ok,
                      detail: FreeEngineWinecx.optimizedLabel))
            SetupHairline()
            checked(2, StatusRow(title: String(localized: "Game Porting Toolkit"),
                      value: model.toolkitPlan.doneValue,
                      tone: model.gptk == nil ? .neutral : .ok))
            SetupHairline()
            // Optional: finishes Setup and opens the Controllers page
            checked(3, StatusRow(title: String(localized: "Controllers"),
                      value: String(localized: "Connect, allow and test a controller, whenever you're ready."),
                      tone: .info,
                      action: StatusAction(label: String(localized: "Set Up a Controller")) {
                          model.dismiss(); onOpenControllers?(); close()
                      }))
            SetupHairline()
            checked(4, crossOverRow)
        }
        Text("For every game")
            .font(BP.sans(13, .semibold))
            .foregroundStyle(BP.fg)
            .padding(.horizontal, 2)
            .padding(.top, 8)
        SetupCard {
            WizardRow(row: StatusRow(title: String(localized: "Metal HUD"),
                      value: String(localized: "Frame rate and GPU stats while you play."),
                      toggle: Binding(get: { model.metalHUD }, set: { model.setGameDefault(.metalHUD, $0) })),
                      symbol: "gauge.with.dots.needle.33percent")
            SetupHairline()
            WizardRow(row: StatusRow(title: String(localized: "High Resolution"),
                      value: String(localized: "Sharper on Retina, but slower."),
                      toggle: Binding(get: { model.highResolution }, set: { model.setGameDefault(.highResolution, $0) })),
                      symbol: "display")
        }
        Text("For one game: Steam Properties › Bridgeplay.")
            .font(BP.sans(12))
            .foregroundStyle(BP.fg3)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 2)
    }

    private func value(of task: SetupAssistant.SetupTask) -> String? {
        switch task.state {
        case .waiting: nil
        case .running: DownloadMeter.shared.title ?? status.activity ?? String(localized: "Working…")
        case .done: String(localized: "Done.")
        case .failed(let reason): reason
        }
    }

    // App Management and Repair Steam have their own card and button.
    private func report(_ task: SetupAssistant.SetupTask) -> StatusAction? {
        guard case .failed(let reason) = task.state, !model.needsAppManagement, model.needsSteamRepair == nil
        else { return nil }
        return failureAction(reason, in: "Setup: \(task.title)")
    }

    private func failureAction(_ failure: String, in place: String) -> StatusAction {
        if model.isOutOfSpace(failure) {
            return StatusAction(label: String(localized: "Open Storage")) { model.openStorageSettings() }
        }
        return StatusAction(label: ErrorReport.reportLabel) { ErrorReport.open(failure, in: place) }
    }

    private func tone(of task: SetupAssistant.SetupTask) -> StatusTone {
        switch task.state {
        case .waiting: .neutral
        case .running: .info
        case .done: .ok
        case .failed: .bad
        }
    }

    private func chooseImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "dmg") ?? .diskImage]
        panel.directoryURL = GPTKImport.downloads
        panel.prompt = String(localized: "Use This")
        if panel.runModal() == .OK, let url = panel.url { Task { await model.importGPTK(url) } }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 10) {
            if model.step == .mac {
                Button("Not Now") { model.dismiss(); close() }
                    .buttonStyle(.pillPlain)
            } else if model.step != .done {
                Button("Back") { go(forward: false) { model.back() } }
                    .buttonStyle(.pillPlain)
                    .disabled(model.isWorking)
            } else {
                // Shown once, where it can't be scrolled past.
                Text("Built on [NotProton](https://github.com/NotProtonNot/NotProton) and CodeWeavers' Wine.\nSupport Wine: [buy CrossOver](https://www.codeweavers.com/crossover).")
                    .font(BP.sans(12))
                    .foregroundStyle(BP.fg3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if model.isWorking { ProgressView().controlSize(.small).padding(.trailing, 4) }
            switch model.step {
            case .mac:
                Button("Continue") { go(forward: true) { model.advance() } }
                    .buttonStyle(.pillLarge)
                    .disabled(!model.macReady || model.isWorking)
                    .keyboardShortcut(.defaultAction)
            case .graphics:
                if model.gptk == nil {
                    Button("Skip") { go(forward: true) { model.advance() } }
                        .buttonStyle(.pillSecondaryLarge)
                        .disabled(model.isWorking)
                }
                Button("Continue") { go(forward: true) { model.advance() } }
                    .buttonStyle(.pillLarge)
                    .disabled(model.gptk == nil || model.isWorking)
                    .keyboardShortcut(.defaultAction)
            case .steam:
                Button("Continue") { go(forward: true) { model.advance() } }
                    .buttonStyle(.pillLarge)
                    .disabled(!model.steamInstalled || !model.signedIn || model.isWorking)
                    .keyboardShortcut(.defaultAction)
            case .finish:
                // Secondary while the Repair Steam card leads, for a tool removed some other way.
                if model.needsSteamRepair == nil {
                    Button(model.failed ? "Try Again" : "Set Up") { Task { await model.finish(with: status) } }
                        .buttonStyle(.pillLarge)
                        .disabled(model.isWorking || !(model.failed || model.notStarted))
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Try Again") { Task { await model.finish(with: status) } }
                        .buttonStyle(.pillSecondaryLarge)
                        .disabled(model.isWorking)
                }
            case .done:
                Button("Close") { model.dismiss(); close() }
                    .buttonStyle(.pillSecondaryLarge)
                Button("Open Steam") { model.openSteamAndClose(); model.dismiss(); close() }
                    .buttonStyle(.pillLarge)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }
}

// MARK: - Pieces

// One continuous gradient across the five segments, revealed up to the current step.
private struct StepBar: View {
    let current: SetupAssistant.Step
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let steps = SetupAssistant.Step.allCases

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                segments { _ in BP.raise2 }
                BP.iridescent
                    .mask(segments { step in step.rawValue <= current.rawValue ? Color.white : Color.clear })
            }
            .frame(height: 3)
            .animation(reduceMotion ? nil : SetupAssistantView.pageSpring, value: current)
            HStack(spacing: 6) {
                ForEach(steps) { step in
                    Text(step.title)
                        .font(BP.sans(11, step == current ? .semibold : .medium))
                        .foregroundStyle(step == current ? BP.fg : (step.rawValue < current.rawValue ? BP.fg2 : BP.fg3))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .animation(.easeOut(duration: 0.2), value: current)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(current.rawValue + 1) of \(steps.count), \(current.title)")
    }

    private func segments(_ fill: @escaping (SetupAssistant.Step) -> Color) -> some View {
        HStack(spacing: 6) {
            ForEach(steps) { step in Capsule().fill(fill(step)) }
        }
    }
}

private struct StepHeader: View {
    let step: SetupAssistant.Step
    let title: LocalizedStringKey
    let detail: String
    var emphasized = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Step \(step.rawValue + 1) of \(SetupAssistant.Step.allCases.count)")
                .font(BP.sans(11, .semibold))
                .tracking(0.9)
                .textCase(.uppercase)
                .foregroundStyle(BP.fg3)
            Text(title)
                .font(BP.sans(28, .semibold))
                .tracking(-0.9)
                .foregroundStyle(emphasized ? AnyShapeStyle(BP.iridescent) : AnyShapeStyle(BP.fg))
            Text(detail.keepingLastWordsTogether)
                .font(BP.sans(14))
                .lineSpacing(2)
                .foregroundStyle(BP.fg2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.bottom, 6)
    }
}

// A StatusRow's content in the wizard's style: a tone badge, the title and value, and pill
// buttons on the right.
struct WizardRow: View {
    let row: StatusRow
    var pending = false
    // A step number in place of the tone, for rows that are instructions.
    var number: Int?
    // A symbol in place of the tone, for rows that are settings rather than checks.
    var symbol: String?

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            if let number {
                Text("\(number)")
                    .font(BP.sans(12, .semibold))
                    .foregroundStyle(.black)
                    .frame(width: 24, height: 24)
                    .background(BP.iridescentDiagonal, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            } else if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(BP.fg2)
                    .frame(width: 24, height: 24)
                    .background(BP.raise2, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .accessibilityHidden(true)
            } else {
                ToneBadge(tone: row.tone, pending: pending)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(row.title)
                        .font(BP.sans(14, .semibold))
                        .tracking(-0.2)
                        .foregroundStyle(BP.fg)
                    if let trailing = row.trailing {
                        Text(trailing)
                            .font(BP.sans(11, .semibold))
                            .foregroundStyle(BP.fg2)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(BP.raise2, in: Capsule())
                    }
                }
                if let value = row.value {
                    Text(value.keepingLastWordsTogether)
                        .font(BP.sans(13))
                        .foregroundStyle(BP.fg2)
                        .fixedSize(horizontal: false, vertical: true)
                        .contentTransition(.opacity)
                }
                if let detail = row.detail {
                    Text(detail.keepingLastWordsTogether)
                        .font(BP.sans(12))
                        .foregroundStyle(BP.fg3)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                if actionsBelowDetail {
                    actions.padding(.top, 5)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let toggle = row.toggle {
                Toggle(row.title, isOn: toggle)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .tint(BP.accent)
            }
            if !actionsBelowDetail && (row.secondaryAction != nil || row.action != nil) {
                actions
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
    }

    private var actionsBelowDetail: Bool { row.detail != nil && row.secondaryAction != nil }

    private var actions: some View {
        HStack(spacing: 8) {
            if let secondary = row.secondaryAction { button(secondary, prominent: false) }
            if let action = row.action { button(action, prominent: action.isProminent) }
        }
        .transition(.opacity)
    }

    private func button(_ action: StatusAction, prominent: Bool) -> some View {
        Button(action.label, role: action.role, action: action.perform)
            .buttonStyle(PillButtonStyle(kind: prominent ? .primary : .secondary))
            .fixedSize()
            .disabled(!action.isEnabled)
            .help(action.help ?? "")
    }
}

// Steam's risks in one line, with the full points a click away.
private struct RisksNote: View {
    @Binding var expanded: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : SetupAssistantView.rowSpring) { expanded.toggle() }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(BP.orange)
                        .accessibilityHidden(true)
                    Text(String(localized: "Risks: Valve doesn't support this, and anti-cheat games may not start.").keepingLastWordsTogether)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    // Under Reduce Motion the chevron swaps without turning.
                    Image(systemName: reduceMotion && expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .rotationEffect(.degrees(!reduceMotion && expanded ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(expanded ? String(localized: "Hides the risks") : String(localized: "Shows the risks"))
            if expanded {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Bridgeplay adds a library to Steam.app and re-signs Steam on this Mac.")
                    Text("It may go against Steam's terms.")
                    Text("Anti-cheat games may also flag Bridgeplay.")
                    Text("Repair Steam in Status undoes it.")
                }
                .padding(.leading, 18)
                .fixedSize(horizontal: false, vertical: true)
                .transition(.opacity)
            }
        }
        .font(BP.sans(12))
        .foregroundStyle(BP.fg3)
        .padding(.horizontal, 2)
    }
}

struct ToneBadge: View {
    let tone: StatusTone?
    var pending = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous).fill(fill)
            RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(border, lineWidth: 1)
            if pending {
                ProgressView().controlSize(.mini)
            } else if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(color)
                    .contentTransition(.symbolEffect(.replace))
            }
        }
        .frame(width: 24, height: 24)
        .accessibilityHidden(true)
    }

    private var color: Color {
        switch tone {
        case .ok: BP.green
        case .warning: BP.orange
        case .bad: BP.red
        case .info, .neutral, nil: BP.fg2
        }
    }

    private var fill: Color {
        switch tone {
        case .ok, .warning, .bad: color.opacity(pending ? 0 : 0.14)
        case .info, .neutral, nil: BP.raise2
        }
    }

    private var border: Color {
        switch tone {
        case .ok, .warning, .bad: pending ? BP.line : .clear
        case .info, .neutral, nil: BP.line
        }
    }

    private var symbol: String? {
        switch tone {
        case .ok: "checkmark"
        case .warning: "exclamationmark"
        case .bad: "xmark"
        case .info: "arrow.right"
        case .neutral, nil: nil
        }
    }
}

struct GradientProgress: View {
    let fraction: Double

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(BP.raise2)
                Capsule().fill(BP.iridescent)
                    .frame(width: max(4, proxy.size.width * fraction))
            }
        }
        .frame(height: 4)
    }
}
