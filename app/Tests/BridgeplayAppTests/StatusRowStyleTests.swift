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
        let start = try #require(source.range(of: "struct StatusRow: View {"))
        let body = source[start.upperBound...]
        let end = try #require(body.range(of: ".accessibilityElement(children: .combine)"))
        let row = body[..<end.lowerBound]
        let pattern = #"Text\(\#(field)\)(?:[ \t]*\n[ \t]*\.[^\n]+)+"#
        let modifiers = try #require(row.range(of: pattern, options: .regularExpression))
        #expect(row[modifiers].contains(".foregroundStyle(BP.fg2)"))
        #expect(row[modifiers].contains(".font(BP.sans(12))"))
    }

    @Test func engineWashesUseBrandAccentAndContinuousCorners() throws {
        let source = try statusViewSource()
        #expect(source.contains("RowWash(fill: BP.accent.opacity(0.2)"))
        let start = try #require(source.range(of: "private struct RowWash<"))
        let wash = source[start.upperBound...]
        #expect(wash.contains("RoundedRectangle(cornerRadius: BP.rowRadius, style: .continuous)"))
        #expect(!source.contains("RowWash(fill: Color.accentColor"))
        #expect(!wash.contains("RoundedRectangle(cornerRadius: 6)"))
    }
}
