import Testing

@testable import BridgeplayApp

@MainActor
struct EngineSwitcherUITests {
    @Test func onlyResetAllowedForNativeOrUnknownGame() {
        let reset = EngineSwitcher.Request(appID: "1", title: "Game", tool: nil)
        let set = EngineSwitcher.Request(appID: "1", title: "Game", tool: "winecx")
        let native = SteamPlatforms(mac: ["1"], windows: ["1"])
        #expect(reset.allowed(in: native))
        #expect(reset.allowed(in: nil))
        #expect(!set.allowed(in: native))
        #expect(!set.allowed(in: nil))
        #expect(set.allowed(in: SteamPlatforms(windows: ["1"])))
    }

    @Test func earlierReadCannotOverwriteLaterConfig() async {
        let switcher = EngineSwitcher()
        await switcher.refreshConfig {
            await switcher.refreshConfig { "new" }
            return "old"
        }
        #expect(switcher.config == "new")
    }
}
