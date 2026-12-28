import SwiftUI
import Testing

@testable import BridgeplayApp

@Suite("Page shortcuts")
struct PaneShortcutTests {

    @Test("⌘1 to ⌘6 follow the sidebar's order")
    func followSidebar() {
        #expect(Pane.allCases == [.status, .games, .epic, .gameDefaults, .controllers, .guide])
        #expect(Pane.allCases.map(\.shortcut.character) == ["1", "2", "3", "4", "5", "6"])
        #expect(GamesPane.Tab.allCases == [.installed, .storage, .backups])
    }

    @Test func steamMenuDialogsStayMountedAcrossPanes() throws {
        let views = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../Sources/BridgeplayApp/Views")
        let root = try String(contentsOf: views.appending(path: "RootView.swift"), encoding: .utf8)
        let status = try String(contentsOf: views.appending(path: "StatusView.swift"), encoding: .utf8)
        for action in ["blockUpdates", "replaceSteam"] {
            let binding = "isPresented: status.asking(.\(action))"
            #expect(root.components(separatedBy: binding).count == 2)
            #expect(!status.contains("asking(.\(action))"))
        }
    }

    @Test("The View menu builds its shortcuts from the sidebar's pages")
    func menuUsesPaneOrder() throws {
        let source = try String(contentsOf: URL(filePath: #filePath)
            .deletingLastPathComponent().appending(path: "../../Sources/BridgeplayApp/App.swift"), encoding: .utf8)
        #expect(source.contains(".keyboardShortcut(item.shortcut, modifiers: .command)"))
        #expect(!source.contains(#".keyboardShortcut("2", modifiers: .command)"#))
    }
}
