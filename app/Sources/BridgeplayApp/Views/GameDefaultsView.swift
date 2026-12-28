// 'Game Defaults' view: the settings every game gets unless it has its own, see GameDefaults
import AppKit
import BridgeplayUI
import SwiftUI

struct GameDefaultsView: View {
    @Environment(SystemStatus.self) private var status
    // gamefixes/default.conf and gamefixes-default/default.conf, read when the page opens;
    // every change writes the user's file straight away.
    @State private var user = ""
    @State private var shipped = ""
    @State private var dllDraft = ""
    @State private var overrides: [GameDefaults.Override] = []
    @State private var failure: String?
    @State private var confirmsReset = false
    @State private var clearing: GameDefaults.Override?
    // The frame rate limit while its slider is dragged; written when the drag ends
    @State private var limitDraft: Double?
    @State private var limitDragging = false
    @State private var showsAdvanced = false
    // Steam's small library icon per app id, for the per-game list
    @State private var icons: [String: NSImage] = [:]

    private var hasD3DMetal: Bool { status.snapshot?.gptkSource != nil }
    private var switcher: EngineSwitcher { .shared }

    var body: some View {
        Form {
            engineSection
            Section {
                choiceRow(.backend)
                toggleRow(.metalFX)
                toggleRow(.highResolution)
            } header: {
                header("Graphics")
            } footer: {
                footer("Changes apply the next time a game starts. Per-game settings in Steam win.")
            }
            Section {
                overlayRow
                frameLimitRow
                choiceRow(.frameGen)
                if frameGenOn {
                    choiceRow(.frameGenQuality)
                }
            } header: {
                header("Performance")
            }
            Section {
                DisclosureGroup(isExpanded: $showsAdvanced) {
                    toggleRow(.vsync)
                    choiceRow(.scalingFilter)
                    if frameGenOn {
                        toggleRow(.frameGenUI)
                        toggleRow(.frameGenFallback)
                        choiceRow(.frameGenEngine)
                    }
                    toggleRow(.dlssFrameGen)
                    toggleRow(.nvapi)
                    choiceRow(.msync)
                    toggleRow(.advertiseAVX)
                    dllRow
                    ForEach(Array(GameDefaults.problems(in: user).enumerated()), id: \.offset) { _, problem in
                        StatusRow(title: Self.title(problem.setting),
                                  value: String(localized: "Ignored: \(problem.reason)"), tone: .warning)
                    }

                } label: {
                    Text("Advanced")
                        .font(BP.sans(13, .semibold))
                        .tracking(-0.1)
                }
            }
            if !overrides.isEmpty {
                overridesSection
            }
            if let failure {
                Section {
                    StatusRow(title: String(localized: "Something went wrong"), value: failure, tone: .bad,
                              menu: ErrorReport.actions(failure, in: "Game Defaults"))
                }
            }
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .top, spacing: 0) {
            DefaultsHero(customized: GameDefaults.resettingAll(in: user) != user, chips: heroChips)
        }
        // One readable column: on a wide window the controls stay near their labels.
        .frame(maxWidth: BP.pageWidth, maxHeight: .infinity)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Game Defaults")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Reset All") { confirmsReset = true }
                    .disabled(GameDefaults.resettingAll(in: user) == user)
                    .help(String(localized: "Every setting on this page goes back to Bridgeplay's default."))
            }
        }
        .confirmationDialog(String(localized: "Reset every game default?"), isPresented: $confirmsReset,
                            titleVisibility: .visible) {
            Button("Reset All", role: .destructive) { resetAll() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Every setting on this page goes back to Bridgeplay's default.")
        }
        .confirmationDialog(String(localized: "Use the defaults for this game?"),
                            isPresented: Binding(get: { clearing != nil }, set: { if !$0 { clearing = nil } }),
                            titleVisibility: .visible, presenting: clearing) { item in
            Button("Use Defaults", role: .destructive) { clear(item) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Bridgeplay removes these settings from the game's conf and keeps a copy in its backups folder.")
        }
        .defaultEngineDialog()
        .task { await load() }
    }

    // Steam's default compatibility tool as an engine. A change asks first (DefaultEngineDialog):
    // Steam quits for it, and ARM64 may download first.
    private var engineSection: some View {
        let current = switcher.defaultTool
        let tools = SupportedRunners.tools(for: status.snapshot?.installedRunners ?? [])
        let installed = Set(tools.map(\.build))
        let releases = FreeEngineWinecx.releases.filter { installed.contains($0.build) }
        let active = FreeEngineWinecx.releases.first { release in
            release.runner.tools.contains { $0.name == current }
        }
        let selectedWine = releases.first { $0.build == active?.build }
        let selection = current.map(EngineSwitch.isArm64) == true ? "arm64" : selectedWine?.build ?? "other"
        let hasWinecx = status.defaultWinecx != nil
        return Section {
            row(String(localized: "Default Engine"),
                !releases.isEmpty ? String(localized: "For games without their own choice in Steam.")
                    : String(localized: "Set up the WineCX engine first."),
                changed: false, reset: {}) {
                menu(String(localized: "Default Engine"), selection: Binding(get: { selection }, set: { picked in
                    guard picked != selection else { return }
                    if picked == "arm64", hasWinecx {
                        switcher.confirmingDefault = .arm64
                    } else if let release = releases.first(where: { $0.build == picked }) {
                        switcher.confirmingDefault = .winecx(release.build)
                    }
                })) {
                    if selection == "other" {
                        Text(active?.runner.releaseVersion ?? current ?? String(localized: "Not set")).tag("other")
                    }
                    ForEach(releases, id: \.build) { release in
                        Text(verbatim: winecxLabel(release)).tag(release.build)
                    }
                    if status.canOfferArm64 {
                        Text("ARM64 (Experimental)").tag("arm64").selectionDisabled(!hasWinecx)
                    }
                }
                .disabled(!status.canInstall)
            }
            if switcher.settingDefault, let activity = status.activity {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text(DownloadMeter.shared.title ?? activity)
                        .foregroundStyle(.secondary)
                }
                DownloadStrip()
            } else if let failure = switcher.defaultFailure {
                StatusRow(title: String(localized: "Something went wrong"), value: failure, tone: .bad,
                          menu: ErrorReport.actions(failure, in: "Game Defaults"))
            }
        } header: {
            header("Engine")
        }
    }

    private func winecxLabel(_ release: WinecxRelease) -> String {
        let name = release.runner.releaseVersion
        if release.build == FreeEngineWinecx.current.build {
            return "\(name) (\(String(localized: "Recommended")))"
        }
        if FreeEngineWinecx.candidates.contains(where: { $0.build == release.build }) {
            return "\(name) (\(String(localized: "Experimental")))"
        }
        return name
    }

    // What every game gets right now, in a few words: the backend and whatever is switched on.
    private var heroChips: [String] {
        var chips = [Self.optionLabel(resolved(.backend).value ?? "", for: .backend)]
        if chips[0].isEmpty { chips[0] = hasD3DMetal ? "D3DMetal" : "DXMT" }
        if resolved(.highResolution).value == "1" { chips.append(Self.title(.highResolution)) }
        if overlayChoice != "0" { chips.append(Self.optionLabel(overlayChoice, for: .perfOverlay)) }
        if !limitOff { chips.append("\(limitValue) FPS") }
        if frameGenOn { chips.append(Self.title(.frameGen)) }
        return chips
    }

    // MARK: Rows
    //
    // Each row is a title, at most one short line under it, and its control. A setting you
    // changed shows a small reset arrow; Bridgeplay's own defaults show nothing.

    private func resolved(_ setting: GameDefaults.Setting) -> GameDefaults.Resolved {
        GameDefaults.resolve(setting, user: user, shipped: shipped)
    }

    private var frameGenOn: Bool { (resolved(.frameGen).value ?? "0") != "0" }

    private func caption(_ setting: GameDefaults.Setting) -> String {
        let needsD3DMetal = setting.requirement == .d3dmetal || (setting == .backend && resolved(setting).value == "d3dmetal")
        if needsD3DMetal, !hasD3DMetal {
            return String(localized: "Needs the Game Porting Toolkit. Without it, games use DXMT.")
        }
        return Self.summary(setting)
    }

    private func resetActions(_ setting: GameDefaults.Setting) -> [StatusAction] {
        guard resolved(setting).source == .user else { return [] }
        return [StatusAction(label: String(localized: "Reset to Bridgeplay's Default")) { save(setting, nil) }]
    }

    private func row(_ title: String, _ caption: String, changed: Bool,
                     reset: @escaping () -> Void, @ViewBuilder control: () -> some View) -> some View {
        HStack(alignment: .center, spacing: 8) {
            label(title, caption)
            Spacer(minLength: 12)
            if changed { ResetButton(title: title, action: reset) }
            control()
        }
        .contextMenu {
            if changed {
                Button(String(localized: "Reset to Bridgeplay's Default"), action: reset)
            }
        }
    }

    private func row(_ setting: GameDefaults.Setting, @ViewBuilder control: () -> some View) -> some View {
        row(Self.title(setting), caption(setting), changed: resolved(setting).source == .user,
            reset: { save(setting, nil) }, control: control)
    }

    private func toggleRow(_ setting: GameDefaults.Setting) -> some View {
        row(setting) {
            Toggle(Self.title(setting), isOn: Binding(get: { resolved(setting).value == "1" },
                                                      set: { save(setting, $0 ? "1" : "0") }))
                .toggleStyle(.switch)
                .labelsHidden()
        }
    }

    // MARK: Frame rate limit
    //
    // One row: a switch that applies the limit, and under it, while on, a slider in whole
    // frames per second from 15 to the fastest display's rate. Off keeps the slider's value.
    // overlay-shim holds the limit to the display a game is on.

    private var maxFPS: Int {
        min(360, max(GameDefaults.minFrameLimit, NSScreen.screens.map(\.maximumFramesPerSecond).max() ?? 60))
    }

    private var limitValue: Int {
        GameDefaults.frameLimitValue(resolved(.frameLimit).value, maxFPS: maxFPS) ?? maxFPS
    }

    private var limitOff: Bool {
        GameDefaults.frameLimitIsOff(limit: resolved(.frameLimit).value, off: resolved(.frameLimitOff).value)
    }

    private var frameLimitRow: some View {
        let shown = Int(limitDraft ?? Double(limitValue))
        let changed = resolved(.frameLimit).source == .user || resolved(.frameLimitOff).source == .user
        return VStack(alignment: .leading, spacing: 8) {
            row(Self.title(.frameLimit), "", changed: changed, reset: {
                save(.frameLimit, nil)
                save(.frameLimitOff, nil)
            }) {
                if !limitOff {
                    Text(verbatim: "\(shown) FPS")
                        .monospacedDigit()
                        .foregroundStyle(BP.fg2)
                }
                Toggle(Self.title(.frameLimitOff), isOn: Binding(get: { !limitOff }, set: { setLimitOff(!$0) }))
                    .toggleStyle(.switch)
                    .labelsHidden()
            }
            if !limitOff {
                // Whole numbers come from rounding, not step:, which draws a tick for every one of them
                Slider(value: Binding(get: { limitDraft ?? Double(limitValue) }, set: { value in
                    let rounded = value.rounded()
                    guard rounded != (limitDraft ?? Double(limitValue)) else { return }
                    limitDraft = rounded
                    // Arrow keys and VoiceOver change the value without a drag to end
                    if !limitDragging { commitLimit() }
                }), in: Double(GameDefaults.minFrameLimit)...Double(maxFPS)) {
                    Text(Self.title(.frameLimit))
                } minimumValueLabel: {
                    Text(verbatim: "\(GameDefaults.minFrameLimit)")
                } maximumValueLabel: {
                    Text(verbatim: "\(maxFPS)")
                } onEditingChanged: { editing in
                    limitDragging = editing
                    if !editing { commitLimit() }
                }
                .labelsHidden()
                .foregroundStyle(BP.fg3)
            }
        }
    }

    private func commitLimit() {
        guard let draft = limitDraft else { return }
        limitDraft = nil
        save(.frameLimit, String(Int(draft)))
    }

    // On with no value set takes the slider's, the display's rate.
    private func setLimitOff(_ off: Bool) {
        if !off, GameDefaults.frameLimitValue(resolved(.frameLimit).value, maxFPS: maxFPS) == nil {
            save(.frameLimit, String(limitValue))
        }
        save(.frameLimitOff, off ? "1" : "0")
    }

    private func label(_ title: String, _ caption: String) -> some View {
        HStack(alignment: .center, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(BP.sans(13, .semibold))
                    .tracking(-0.1)
                    .foregroundStyle(BP.fg)
                if !caption.isEmpty {
                    Text(caption)
                        .font(BP.sans(12))
                        .foregroundStyle(BP.fg2)
                }
            }
        }
    }

    private func header(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(BP.sans(12, .semibold))
            .tracking(0.2)
            .foregroundStyle(BP.fg2)
    }

    private func footer(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(BP.sans(11))
            .foregroundStyle(BP.fg3)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    // A neutral menu: the value in near-white, not the accent.
    private func menu<Content: View>(_ title: String, selection: Binding<String>,
                                     @ViewBuilder content: () -> Content) -> some View {
        Picker(title, selection: selection, content: content)
            .labelsHidden()
            .fixedSize()
            .tint(BP.fg)
            // The menu button draws ~10pt of empty bezel before its text; pull it in so the
            // reset arrow sits as close to a menu as it does to a switch or a value.
            .padding(.leading, -10)
    }

    // Bridgeplay's performance overlay and Apple's Metal HUD are one choice, as in Steam
    // Properties › Bridgeplay; overlay-shim shows the Metal HUD when a conf turns on both.
    private var overlayChoice: String {
        resolved(.metalHUD).value == "1" ? "hud" : (resolved(.perfOverlay).value ?? "0")
    }

    private var overlayRow: some View {
        let changed = resolved(.perfOverlay).source == .user || resolved(.metalHUD).source == .user
        return row(Self.title(.perfOverlay), "", changed: changed, reset: {
            save(.perfOverlay, nil)
            save(.metalHUD, nil)
        }) {
            menu(Self.title(.perfOverlay), selection: Binding(get: { overlayChoice }, set: saveOverlay)) {
                ForEach(Self.options(.perfOverlay) + ["hud"], id: \.self) { option in
                    Text(Self.optionLabel(option, for: .perfOverlay)).tag(option)
                }
            }
        }
    }

    private func saveOverlay(_ choice: String) {
        let hud = choice == "hud"
        save(.perfOverlay, hud ? "0" : choice)
        save(.metalHUD, hud ? "1" : "0")
    }

    private func choiceRow(_ setting: GameDefaults.Setting) -> some View {
        row(setting) {
            menu(Self.title(setting), selection: Binding(
                get: { resolved(setting).value ?? "" },
                set: { save(setting, $0.isEmpty ? nil : $0) }
            )) {
                if setting.fallback == nil {
                    Text("Automatic").tag("")
                }
                ForEach(choices(setting), id: \.self) { option in
                    Text(Self.optionLabel(option, for: setting)).tag(option)
                }
            }
        }
    }

    // The page's options, plus a valid value the conf sets that the page does not list
    // (FRAMEGEN=1 written by hand), so the picker shows what games actually get.
    private func choices(_ setting: GameDefaults.Setting) -> [String] {
        let options = Self.options(setting)
        guard let current = resolved(setting).value, !options.contains(current) else { return options }
        return options + [current]
    }

    private var dllRow: some View {
        row(.dllOverrides) {
            TextField(Self.title(.dllOverrides), text: $dllDraft, prompt: Text(verbatim: "dinput8=n,b"))
                .labelsHidden()
                .frame(maxWidth: 200)
                .onSubmit(saveDLLOverrides)
            Button("Apply", action: saveDLLOverrides)
                .disabled(dllDraft == (resolved(.dllOverrides).value ?? ""))
                .help(String(localized: "Edit the DLL overrides, then click Apply to save."))
        }
    }

    private var overridesSection: some View {
        Section {
            ForEach(overrides) { item in
                let name = item.name ?? String(localized: "App \(item.appID)")
                HStack(alignment: .center, spacing: 12) {
                    gameIcon(item.appID)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name)
                            .font(BP.sans(13, .semibold))
                            .tracking(-0.1)
                            .foregroundStyle(BP.fg)
                        Text(item.settings.map(Self.overrideTitle).joined(separator: ", "))
                            .font(BP.sans(12))
                            .foregroundStyle(BP.fg2)
                    }
                    .help(Self.place(item.place))
                    Spacer(minLength: 12)
                    Button("Open in Steam") { Self.openInSteam(item.appID) }
                        .controlSize(.small)
                        .accessibilityLabel(Text("\(String(localized: "Open in Steam")), \(name)"))
                        .accessibilityActions {
                            if item.place == .conf {
                                Button(String(localized: "Use Defaults…")) { clearing = item }
                            }
                        }
                }
                .contextMenu {
                    if item.place == .conf {
                        Button(String(localized: "Use Defaults…")) { clearing = item }
                    }
                }
            }
        } header: {
            header("Games with Their Own Settings")
        } footer: {
            footer("Reset a game's own settings in its Steam Properties › Bridgeplay.")
        }
    }

    private func gameIcon(_ appID: String) -> some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        return Group {
            if let image = icons[appID] {
                Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fill)
            } else {
                BP.raise2.overlay(Image(systemName: "gamecontroller").font(.system(size: 13)).foregroundStyle(BP.fg3))
            }
        }
        .frame(width: 32, height: 32)
        .clipShape(shape)
        .overlay(shape.strokeBorder(BP.line, lineWidth: 1))
        .accessibilityHidden(true)
    }

    // Steam's small icon at appcache/librarycache/<appid>/<hash>.jpg, as the Guide's list reads it.
    nonisolated private static func steamIcons(for ids: [String]) -> [String: NSImage] {
        let fm = FileManager.default
        let cache = SupportPaths.Steam.userData.appending(path: "appcache/librarycache")
        var found: [String: NSImage] = [:]
        for id in Set(ids) {
            let file = ((try? fm.contentsOfDirectory(at: cache.appending(path: id), includingPropertiesForKeys: nil)) ?? [])
                .first { $0.pathExtension.lowercased() == "jpg" }
            if let file, let image = NSImage(contentsOf: file) { found[id] = image }
        }
        return found
    }

    // MARK: Actions

    private func load() async {
        user = GameDefaults.read(GameDefaults.file)
        shipped = GameDefaults.read(GameDefaults.shippedFile)
        dllDraft = resolved(.dllOverrides).value ?? ""
        await switcher.refreshConfig()
        overrides = await Task.detached(priority: .utility) { GameDefaults.overrides() }.value
        let ids = overrides.map(\.appID)
        icons = await Task.detached(priority: .utility) { Self.steamIcons(for: ids) }.value
    }

    static func dllDraftAfterSaving(_ setting: GameDefaults.Setting, draft: String, user: String, shipped: String) -> String {
        guard setting == .dllOverrides else { return draft }
        return GameDefaults.resolve(.dllOverrides, user: user, shipped: shipped).value ?? ""
    }

    private func save(_ setting: GameDefaults.Setting, _ value: String?) {
        do {
            try GameDefaults.set(setting, to: value)
            user = GameDefaults.read(GameDefaults.file)
            dllDraft = Self.dllDraftAfterSaving(setting, draft: dllDraft, user: user, shipped: shipped)
            failure = nil
        } catch {
            failure = String(localized: "Bridgeplay could not save this setting. \(error.localizedDescription)")
        }
    }

    private func saveDLLOverrides() {
        let text = dllDraft.trimmingCharacters(in: .whitespaces)
        save(.dllOverrides, text.isEmpty ? nil : text)
    }

    private func resetAll() {
        do {
            try GameDefaults.resetAll()
            user = GameDefaults.read(GameDefaults.file)
            dllDraft = resolved(.dllOverrides).value ?? ""
            failure = nil
        } catch {
            failure = String(localized: "Bridgeplay could not save this setting. \(error.localizedDescription)")
        }
    }

    private func clear(_ item: GameDefaults.Override) {
        do {
            try GameDefaults.clearConf(appID: item.appID)
            overrides.removeAll { $0.id == item.id }
            failure = nil
        } catch {
            failure = String(localized: "Bridgeplay could not save this setting. \(error.localizedDescription)")
        }
    }

    private static func openInSteam(_ appID: String) {
        if let url = URL(string: "steam://nav/games/details/\(appID)") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Names

    static func title(_ setting: GameDefaults.Setting) -> String {
        switch setting {
        case .backend: String(localized: "Graphics Backend")
        case .highResolution: String(localized: "High Resolution")
        case .metalHUD: String(localized: "Metal HUD")
        case .perfOverlay: String(localized: "Performance Overlay")
        case .nvapi: String(localized: "Report an NVIDIA GPU")
        case .metalFX: "DLSS"
        case .dlssFrameGen: String(localized: "DLSS Frame Generation")
        case .advertiseAVX: String(localized: "Advertise AVX2 to Rosetta")
        case .msync: "MSync"
        case .vsync: String(localized: "Force VSync")
        case .frameLimit: String(localized: "Frame Rate Limit")
        case .frameLimitOff: String(localized: "Enable Frame Limit")
        case .scalingFilter: String(localized: "Scaling Filter")
        case .frameGen: String(localized: "Frame Generation")
        case .frameGenQuality: String(localized: "Quality")
        case .frameGenUI: String(localized: "Protect UI")
        case .frameGenFallback: String(localized: "Fast-Motion Fallback")
        case .frameGenEngine: String(localized: "Frame Generation Engine")
        case .dllOverrides: String(localized: "DLL Overrides")
        }
    }

    // Listed beside other settings, "Quality" alone reads as the value.
    static func overrideTitle(_ setting: GameDefaults.Setting) -> String {
        switch setting {
        case .frameGenQuality: String(localized: "Frame Generation Quality")
        default: title(setting)
        }
    }

    static func summary(_ setting: GameDefaults.Setting) -> String {
        switch setting {
        case .highResolution: String(localized: "Sharper, but slower.")
        case .metalFX: String(localized: "Uses MetalFX when a game turns DLSS on.")
        case .nvapi: String(localized: "Lets games offer DLSS. Some take NVIDIA-only paths.")
        case .dlssFrameGen: String(localized: "Experimental. Can freeze some Macs.")
        case .advertiseAVX: String(localized: "Many games need it.")
        case .vsync: String(localized: "Even when a game turns it off.")
        case .scalingFilter: String(localized: "How games scale up when High Resolution is off.")
        case .frameGen: String(localized: "Experimental. Adds input lag.")
        case .frameGenUI: String(localized: "Keeps HUD and menus sharp.")
        case .frameGenFallback: String(localized: "Skips frames that would smear.")
        case .dllOverrides: String(localized: "Wine syntax.")
        case .backend, .metalHUD, .perfOverlay, .msync, .frameLimit, .frameLimitOff,
             .frameGenQuality, .frameGenEngine: ""
        }
    }

    static func options(_ setting: GameDefaults.Setting) -> [String] {
        if case .choice(let values) = setting.kind { return values }
        return []
    }

    static func optionLabel(_ option: String, for setting: GameDefaults.Setting) -> String {
        switch (setting, option) {
        case (.backend, "d3dmetal"): "D3DMetal"
        case (.backend, "wined3d"): "WineD3D"
        case (.backend, _): option.uppercased()
        case (.msync, "1"): String(localized: "On")
        case (.msync, _), (.frameGen, "0"): String(localized: "Off")
        case (.frameGen, "adaptive"): String(localized: "Adaptive")
        case (.frameGen, _): "\(option)x"
        case (.frameGenQuality, "performance"): String(localized: "Performance")
        case (.frameGenQuality, "quality"): String(localized: "Quality")
        case (.frameGenQuality, _): String(localized: "Balanced")
        case (.frameGenEngine, "metalfx"): "MetalFX"
        case (.frameGenEngine, _): String(localized: "Built-in optical flow")
        case (.perfOverlay, "fps"): "FPS"
        case (.perfOverlay, "summary"): String(localized: "Summary")
        case (.perfOverlay, "detailed"): String(localized: "Detailed")
        case (.perfOverlay, "hud"): String(localized: "Metal HUD")
        case (.perfOverlay, _): String(localized: "Off")
        case (.scalingFilter, "nearest"): String(localized: "Nearest")
        case (.scalingFilter, "integer"): String(localized: "Integer")
        case (.scalingFilter, "linear"): String(localized: "Linear")
        case (.scalingFilter, _): String(localized: "Automatic")
        default: option
        }
    }

    static func place(_ place: GameDefaults.Override.Place) -> String {
        switch place {
        case .conf: String(localized: "Own conf")
        case .launchOptions(let account): String(localized: "Launch options, account \(account)")
        }
    }
}


// The top of Game Defaults, in the Status page's frame: the aurora behind what every game
// starts with, and the settings in force as chips.
private struct DefaultsHero: View {
    let customized: Bool
    let chips: [String]

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // Ambient motion stops while the window is in the background
    @Environment(\.appearsActive) private var appearsActive

    var body: some View {
        ZStack(alignment: .leading) {
            // Only the aurora redraws per frame; the grid and the text stay put
            TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion || !appearsActive)) { context in
                let t = reduceMotion ? 1.2 : context.date.timeIntervalSinceReferenceDate * 0.6
                Aurora(t: t, lean: customized ? 0.65 : 0.35)
            }
            GridLines()
                VStack(alignment: .leading, spacing: 8) {
                    Text("Your Game Defaults")
                        .font(BP.sans(24, .semibold))
                        .tracking(-0.7)
                        .foregroundStyle(BP.fg)
                        .accessibilityAddTraits(.isHeader)
                    Text("Every game starts with these, unless it has its own settings in Steam.")
                        .font(BP.sans(13))
                        .foregroundStyle(BP.fg2)
                        .lineLimit(2)
                        .help(String(localized: "Every game starts with these, unless it has its own settings in Steam."))
                    HeroChips(chips: chips)
                }
                .padding(.horizontal, 24)
        }
        .frame(height: 148)
        .clipShape(RoundedRectangle(cornerRadius: BP.radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: BP.radius, style: .continuous).strokeBorder(BP.line, lineWidth: 1))
        .padding(.horizontal, BP.pageMargin)
        .padding(.top, 14)
        .padding(.bottom, 4)
        .background(BP.bg)
    }
}

// A changed setting's way back: a small arrow, quiet until the pointer is on it.
private struct ResetButton: View {
    // The setting's name, so VoiceOver says which one resets
    let title: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.counterclockwise")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(hovered ? BP.fg : BP.fg3)
                .frame(width: 16, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .onHover { hovered = $0 }
        .help(String(localized: "Reset to Bridgeplay's Default"))
        .accessibilityLabel(Text("\(String(localized: "Reset to Bridgeplay's Default")), \(title)"))
    }
}
