import BridgeplayUI
import SwiftUI

struct DefaultEnginePicker: View {
    @Environment(SystemStatus.self) private var status
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var expanded: Bool
    let buildSize: (String) -> String?
    private var switcher: EngineSwitcher { .shared }
    var openGames: (() -> Void)?

    var body: some View {
        let tools = SupportedRunners.tools(for: status.snapshot?.installedRunners ?? [])
        let active = tools.first { $0.name == switcher.defaultTool }
        let arm = active.map { EngineSwitch.isArm64($0.name) } == true
        let wine = FreeEngineWinecx.current
        let preview = active.map { FreeEngineWinecx.candidateToolNames.contains($0.name) } == true
        let recommended = active?.build == wine.build
        let title = active.flatMap { FreeEngineWinecx.release(build: $0.build)?.runner.releaseVersion }
            ?? active?.display ?? String(localized: "Not set")
        let change = StatusAction(label: expanded ? String(localized: "Done") : String(localized: "Change Engine"),
                                  isEnabled: status.installingEngineBuild == nil) {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                expanded.toggle()
            }
        }

        VStack(alignment: .leading, spacing: 12) {
            StatusRow(
                title: arm ? "ARM64" : title,
                value: (preview ? previewAdvice : recommended ? wineAdvice : arm ? armAdvice : String(localized: "For games without their own choice in Steam.")).keepingLastWordsTogether,
                tag: recommended ? FreeEngineWinecx.optimizedLabel : arm || preview ? String(localized: "Experimental") : nil,
                tone: active == nil ? .neutral : .ok,
                trailing: expanded ? nil : active.flatMap { buildSize($0.build) },
                action: change
            )
            if expanded, let openGames {
                Divider()
                StatusRow(
                    title: String(localized: "Try one game first"),
                    value: String(localized: "In Games, right-click a game and choose Run With. Your default stays the same.").keepingLastWordsTogether,
                    action: StatusAction(label: String(localized: "Open Games"), perform: openGames)
                )
            }
        }
        .font(BP.sans(12))
        .padding(.vertical, 4)
        .onChange(of: switcher.defaultTool) { _, _ in expanded = false }
    }

    private var wineAdvice: String {
        String(localized: "Recommended for DirectX 11 and 12 games. Uses Rosetta.")
    }

    private var armAdvice: String {
        String(localized: "Try ARM64 if a DirectX 11 game stutters on WineCX. It skips Rosetta, but some games run slower. DirectX 12 still uses WineCX.")
    }

    private var previewAdvice: String {
        String(localized: "This version is experimental. Some games may run slower or fail to start. You can switch back in Status.")
    }
}
