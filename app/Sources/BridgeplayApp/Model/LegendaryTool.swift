// Downloads the Legendary CLI for people who don't have it, so Epic Games needs no Homebrew or Python.

import Foundation

enum LegendaryTool {
    static let step = String(localized: "Installing Legendary")

    // The project's own standalone build. Raise these together; the sha256 is on its release page.
    static let version = "0.21.1"
    static let file = "legendary_macOS_arm64"
    static let sha256 = "d87978321dba9cb731fab40c72f0a30bed55baca8b5341ab21024c5733cd837e"
    static let bases = [URL(string: "https://github.com/legendary-gl/legendary/releases/download/\(version)")!]

    /// `LegendaryClient.findBinary` looks here first. Remove Everything deletes it with the support folder.
    static var destination: URL { SupportPaths.support.appending(path: "tools/legendary") }

    typealias Obtain = @Sendable (_ downloads: URL) async throws -> URL

    static func install(
        to destination: URL = destination,
        downloads: URL = FreeEngine.downloads,
        obtain: Obtain
    ) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: downloads, withIntermediateDirectories: true)
        let download = try await obtain(downloads)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: download.plainPath)
        // A build that can't run here must not replace one that can.
        try await LegendaryClient(binary: download).checkRuns()
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = try fm.replaceItemAt(destination, withItemAt: download)
        AppLog.note("epic: installed Legendary \(version)")
    }

    static func download(
        into downloads: URL,
        report: @escaping @Sendable (PinnedDownload.Progress) -> Void
    ) async throws -> URL {
        try await PinnedDownload.obtain(file: file, sha256: sha256, bases: bases, into: downloads,
                                        step: step, from: "GitHub", report: report)
    }
}
