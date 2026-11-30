import BridgeplayUI
import SwiftUI
import Testing

@testable import BridgeplayApp

@MainActor
struct SetupMotionTests {
    @Test func ambientMotionRunsOnlyInAnActiveWindowWithMotionEnabled() {
        #expect(!AmbientMotion.isPaused(reduceMotion: false, appearsActive: true))
        #expect(AmbientMotion.isPaused(reduceMotion: false, appearsActive: false))
        #expect(AmbientMotion.isPaused(reduceMotion: true, appearsActive: true))
        #expect(AmbientMotion.isPaused(reduceMotion: true, appearsActive: false))
        #expect(AmbientMotion.frameInterval == 1.0 / 30)
    }

    @Test func pillPressOnlyScalesWithMotionEnabled() {
        #expect(PillButtonStyle.pressScale(isPressed: true, reduceMotion: false) == 0.97)
        #expect(PillButtonStyle.pressScale(isPressed: true, reduceMotion: true) == 1)
        #expect(PillButtonStyle.pressScale(isPressed: false, reduceMotion: false) == 1)
    }

    @Test func wizardUsesFadeTimingAndNoRowSpringUnderReduceMotion() {
        #expect(SetupAssistantView.pageAnimation(reduceMotion: true) == .easeOut(duration: 0.2))
        #expect(SetupAssistantView.pageAnimation(reduceMotion: false) == .spring(response: 0.42, dampingFraction: 0.86))
        #expect(SetupAssistantView.rowAnimation(reduceMotion: true) == nil)
        #expect(SetupAssistantView.rowAnimation(reduceMotion: false) == .spring(response: 0.32, dampingFraction: 0.8))
    }
}
