import Foundation
import Testing

@testable import BridgeplayApp

@Suite("ARM64 engine introduction")
struct Arm64IntroTests {

    private static let winecx = "bridgeplay-proton-winecx-11.17"

    @Test("Shows once on a Mac that runs ARM64, after setup, while WineCX is the default")
    func showsAfterUpdate() {
        #expect(Arm64Intro.shouldShow(supported: true, hasRunner: true, defaultTool: Self.winecx, shownBuild: nil))
        // No default in config.vdf yet: Steam's own pick is not ARM64 either.
        #expect(Arm64Intro.shouldShow(supported: true, hasRunner: true, defaultTool: nil, shownBuild: nil))
    }

    @Test("Stays away on an older Mac, before setup, once ARM64 is the default, or once seen")
    func staysAway() {
        #expect(!Arm64Intro.shouldShow(supported: false, hasRunner: true, defaultTool: Self.winecx, shownBuild: nil))
        #expect(!Arm64Intro.shouldShow(supported: true, hasRunner: false, defaultTool: Self.winecx, shownBuild: nil))
        #expect(!Arm64Intro.shouldShow(supported: true, hasRunner: true, defaultTool: FreeEngineArm64.toolName,
                                       shownBuild: nil))
        #expect(!Arm64Intro.shouldShow(supported: true, hasRunner: true, defaultTool: Self.winecx,
                                       shownBuild: FreeEngineArm64.current.build))
    }

    @Test("A new engine build introduces itself again")
    func newBuildShowsAgain() {
        #expect(Arm64Intro.shouldShow(supported: true, hasRunner: true, defaultTool: Self.winecx,
                                      shownBuild: "arm64fex-11.0", build: "arm64fex-12.0"))
    }

    @Test("Closing the introduction records the current engine build")
    func markShownRecordsBuild() throws {
        let suite = "Arm64IntroTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        Arm64Intro.markShown(defaults)

        #expect(defaults.string(forKey: Arm64Intro.shownKey) == FreeEngineArm64.current.build)
        #expect(!Arm64Intro.shouldShow(supported: true, hasRunner: true, defaultTool: Self.winecx,
                                       shownBuild: defaults.string(forKey: Arm64Intro.shownKey)))
    }
}
