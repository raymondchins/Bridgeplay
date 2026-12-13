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
        let date = try #require(saved.switchedAt?["1"])
        let prefix = WinePrefix(appID: "1", name: "Game", library: SteamLibrary(root: .temporaryDirectory), lastUsed: nil)
        func launch(_ seconds: TimeInterval, _ verdict: LaunchVerdict) -> LastLaunch {
            LastLaunch(prefix: prefix, verdict: verdict, seconds: 1, ended: date.addingTimeInterval(seconds),
                       hasPrefix: true, engine: FreeEngineArm64.current.build)
        }
        #expect(saved.relevantLaunches([launch(-1, .ok)]).isEmpty)
        let failure = launch(3, .crashed)
        #expect(saved.relevantLaunches([failure, launch(1, .ok)]) == [failure])
        EngineNudge.settle([launch(2, .untracked), launch(1, .stoppedFromSteam), launch(-1, .ok)], defaults: defaults)
        #expect(EngineNudge.memory(defaults) == saved)
        EngineNudge.settle([failure, launch(1, .ok)], defaults: defaults)
        let settled = EngineNudge.memory(defaults)
        #expect(settled.switched == ["3": "old"])
        #expect(settled.switchedAt?["1"] == nil)
    }
}
