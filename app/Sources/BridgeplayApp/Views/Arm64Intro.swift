import BridgeplayUI
import SwiftUI

enum Arm64Intro {
    static let shownKey = "Arm64IntroShownBuild"

    // Once per engine build, on a Mac that runs it, with WineCX set up for the games ARM64
    // hands back, and while ARM64 is not already the default.
    static func shouldShow(
        supported: Bool = FreeEngineArm64.isSupportedHere,
        hasRunner: Bool,
        defaultTool: String?,
        shownBuild: String?,
        build: String = FreeEngineArm64.current.build
    ) -> Bool {
        supported && hasRunner && shownBuild != build && !(defaultTool.map(EngineSwitch.isArm64) ?? false)
    }

    static func markShown(_ defaults: UserDefaults = .standard) {
        defaults.set(FreeEngineArm64.current.build, forKey: shownKey)
    }
}

struct Arm64IntroSheet: View {
    // Called after the sheet closes with Make ARM64 Default, so the Status page shows the progress.
    let onMakeDefault: () -> Void

    @Environment(SystemStatus.self) private var status
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text("Run DirectX 11 games without Rosetta").font(BP.sans(17, .semibold))
                    Text("Experimental")
                        .font(BP.sans(11, .medium))
                        .foregroundStyle(BP.fg2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(BP.chipFill, in: Capsule())
                        .overlay(Capsule().strokeBorder(BP.chipLine, lineWidth: 1))
                }
                Text(String(localized: "The new ARM64 engine runs Wine, DXMT and Metal natively on Apple silicon. FEX translates only the game's own code.").keepingLastWordsTogether)
                    .font(BP.sans(14))
                    .foregroundStyle(BP.fg2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            section(String(localized: "What stays the same"), points: [
                ("arrow.triangle.branch", String(localized: "DirectX 12 and anti-cheat games keep running on WineCX on their own.")),
                ("externaldrive", String(localized: "A game's first launch on ARM64 sets up a new prefix. Saves are kept, and the old prefix stays in Backups.")),
                ("arrow.uturn.backward", String(localized: "Any game can go back with Run With, and the Status page switches the default back.")),
            ])

            VStack(alignment: .leading, spacing: 4) {
                Text(String(localized: "Experimental: some older 32-bit games can run slower than on WineCX, and some games use more CPU.").keepingLastWordsTogether)
                Text(footnote.keepingLastWordsTogether)
            }
            .font(BP.sans(12))
            .foregroundStyle(BP.fg3)
            .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("Not Now") { close() }
                    .buttonStyle(.pillPlain)
                    .keyboardShortcut(.cancelAction)
                Button("Make ARM64 Default") {
                    close()
                    onMakeDefault()
                }
                .buttonStyle(.pill)
                .keyboardShortcut(.defaultAction)
                .disabled(!status.canInstall)
                .help(status.canInstall ? "" : String(localized: "Bridgeplay is busy. Try again in a moment."))
            }
        }
        .padding(BP.pageMargin)
        .frame(width: 460)
    }

    private var footnote: String {
        let quits = String(localized: "Steam quits to make the change.")
        let release = FreeEngineArm64.current
        guard FreeEngineArm64.isHosted, status.freeEngineState(release.build) != .current else { return quits }
        let size = release.archiveBytes.formatted(.byteCount(style: .file))
        return String(localized: "Bridgeplay downloads the engine first (\(size)).") + " " + quits
    }

    private func close() {
        Arm64Intro.markShown()
        dismiss()
    }

    private func section(_ title: String, points: [(String, String)]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(BP.sans(12, .semibold)).tracking(0.2).foregroundStyle(BP.fg2)
            ForEach(points, id: \.1) { symbol, text in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: symbol)
                        .foregroundStyle(BP.fg3)
                        .frame(width: 16)
                        .accessibilityHidden(true)
                    Text(text.keepingLastWordsTogether)
                        .font(BP.sans(13))
                        .foregroundStyle(BP.fg2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}
