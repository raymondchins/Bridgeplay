import Foundation
import Testing

struct StatusRowStyleTests {
    private func statusViewSource() throws -> String {
        let app = URL(filePath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: app.appending(path: "Sources/BridgeplayApp/Views/StatusView.swift"),
                          encoding: .utf8)
    }

    @Test(arguments: ["value", "detail", "trailing"])
    func secondaryTextUsesContrastAwareColorAndCaptionFont(field: String) throws {
        // Guard the modifiers on each Text, since a view can bypass the adaptive theme.
        let source = try statusViewSource()
        let row = try #require(source.components(separatedBy: "struct StatusRow: View {").last?
            .components(separatedBy: ".accessibilityElement(children: .combine)").first)
        let modifiers = try #require(row.range(of: #"Text\(\#(field)\)(?:\s*\.[^
]+)+"#,
                                               options: .regularExpression))
        #expect(row[modifiers].contains(".foregroundStyle(BP.fg2)"))
        #expect(row[modifiers].contains(".font(BP.sans(12))"))
    }

    @Test func engineWashesUseBrandAccentAndContinuousCorners() throws {
        let source = try statusViewSource()
        #expect(source.contains("RowWash(fill: BP.accent.opacity(0.2)"))
        #expect(source.contains("RoundedRectangle(cornerRadius: BP.rowRadius, style: .continuous)"))
    }
}
