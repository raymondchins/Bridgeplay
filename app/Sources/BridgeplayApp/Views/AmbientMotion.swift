import Foundation

enum AmbientMotion {
    static let frameInterval: TimeInterval = 1.0 / 30

    static func isPaused(reduceMotion: Bool, appearsActive: Bool) -> Bool {
        reduceMotion || !appearsActive
    }
}
