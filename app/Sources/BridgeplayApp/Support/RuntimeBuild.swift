import Foundation

// Assemble the same bundle as Setup from verified cache inputs, without linking local GPTK.
enum RuntimeBuild {
    static let flag = "--build-runtime"

    #if DEBUG
    static func run(_ arguments: [String]) -> Never {
        do {
            guard arguments.count == 1, !arguments[0].isEmpty else {
                throw StepFailure(step: flag, detail: "Expected one new output directory.")
            }
            let output = URL(filePath: arguments[0], directoryHint: .isDirectory).standardizedFileURL
            try assemble(at: output)
            print("WineCX \(FreeEngineWinecx.patchedVersion(for: FreeEngineWinecx.current)) · \(output.path)")
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    static func assemble(at output: URL) throws {
        let release = FreeEngineWinecx.current
        let fm = FileManager.default
        guard !fm.fileExists(atPath: output.path) else {
            throw StepFailure(step: flag, detail: "Output already exists.")
        }
        let archive = FreeEngineWinecx.downloads(for: release).appending(path: release.archive)
        let renderer = FreeEngine.downloads.appending(path: release.renderer.archive)
        for (url, pin) in [(archive, release.sha256), (renderer, release.renderer.sha256)] {
            guard Digest.sha256IfPresent(url) == pin else {
                throw StepFailure(step: flag, detail: "Missing or mismatched input: \(url.path)")
            }
        }
        try stage(at: output) { staging in
            try FreeEngineWinecx.unpack(archive, renderer: renderer, release: release,
                                        engines: staging, gptkRoots: []).crossOverRoot
        }
    }

    static func stage(at output: URL, unpack: (URL) throws -> URL) throws {
        let fm = FileManager.default
        let parent = output.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = parent.appending(path: ".runtime-\(UUID().uuidString)")
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        let problems = try FreeEngineWinecx.layoutProblems(root: unpack(staging))
        guard problems.isEmpty else {
            throw StepFailure(step: flag, detail: "Invalid runtime files: \(problems.joined(separator: ", "))")
        }
        try fm.moveItem(at: staging, to: output)
    }
    #endif
}
