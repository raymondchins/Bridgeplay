import Foundation
import Testing
@testable import BridgeplayApp

struct StatusRowStyleTests {
    @Test func statusRefreshDoesNotStartAnInteractiveUpdateCheck() throws {
        let source = try statusViewSource()
        let start = try #require(source.range(of: "private var refreshButton: some View {"))
        let button = try #require(source[start.upperBound...].components(separatedBy: "\n    }").first)
        #expect(button.contains("AppUpdater.shared.checkInBackground()"))
        #expect(!button.contains("AppUpdater.shared.check()"))
        #expect(button.contains("await status.refresh()"))
        #expect(button.contains("await status.updateEverything()"))
    }

    @Test func wineHQSetupOnlyRepairsExistingInstalls() {
        #expect(!StatusView.offersWineHQSetup(state: .missing, hasRunner: false))
        #expect(StatusView.offersWineHQSetup(state: .missing, hasRunner: true))
        #expect(StatusView.offersWineHQSetup(state: .outdated, hasRunner: false))
        #expect(!StatusView.offersWineHQSetup(state: .current, hasRunner: true))
    }

    private func statusViewSource() throws -> String {
        let app = URL(filePath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: app.appending(path: "Sources/BridgeplayApp/Views/StatusView.swift"),
                          encoding: .utf8)
    }

    private func declaration(_ marker: String, in source: String) throws -> Substring {
        let start = try #require(source.range(of: marker))
        let remainder = source[start.upperBound...]
        let end = try #require(remainder.range(of: "\n}"))
        return remainder[..<end.lowerBound]
    }

    @Test(arguments: ["value", "detail", "trailing"])
    func secondaryTextUsesContrastAwareColorAndCaptionFont(field: String) throws {
        // Guard the modifiers on each Text, since a view can bypass the adaptive theme.
        let source = try statusViewSource()
        let row = try declaration("struct StatusRow: View {", in: source)
        let pattern = #"Text\(\#(field)\)(?:\s*\.[^\n]+)+"#
        let modifiers = try #require(row.range(of: pattern, options: .regularExpression))
        #expect(row[modifiers].contains(".foregroundStyle(BP.fg2)"))
        #expect(row[modifiers].contains(".font(BP.sans(12))"))
    }

    @Test func engineWashesUseBrandAccentAndContinuousCorners() throws {
        let source = try statusViewSource()
        let statusView = try declaration("struct StatusView: View {", in: source)
        let wash = try declaration("private struct RowWash<", in: source)
        #expect(statusView.contains("RowWash(fill: BP.accent.opacity(0.2)"))
        #expect(!statusView.contains("RowWash(fill: Color.accentColor"))
        #expect(wash.contains("RoundedRectangle(cornerRadius: BP.rowRadius, style: .continuous)"))
    }
}
