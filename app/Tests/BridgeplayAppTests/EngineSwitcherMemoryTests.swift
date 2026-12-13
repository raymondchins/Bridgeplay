import Foundation
import Testing

@testable import BridgeplayApp

@MainActor
struct EngineSwitcherMemoryTests {
    @Test func completedSwitchMergesInterveningChanges() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let request = EngineSwitcher.Request(appID: "1", title: "Game", tool: FreeEngineArm64.toolName)
        EngineNudge.save(.init(answered: ["2"], switched: ["3": "old"], confirmed: ["3"]), defaults)

        EngineSwitcher.recordSwitch(request, previous: "winecx", defaults: defaults)

        let saved = EngineNudge.memory(defaults)
        #expect(saved.answered == ["1", "2"])
        #expect(saved.confirmed == ["1", "3"])
        #expect(saved.switched == ["1": "winecx", "3": "old"])
    }
}
