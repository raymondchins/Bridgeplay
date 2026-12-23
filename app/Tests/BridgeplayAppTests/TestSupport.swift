import Foundation

@testable import BridgeplayApp

func scratchDirectory(_ label: String) throws -> URL {
    let url = URL.temporaryDirectory.appending(path: "np-\(label)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

// Valve's archives, each downloaded once per machine: with one download per test, Valve's
// servers stalled the connections and the run hung. obtain checks the pins again on every run.
private let valveBundle = Task {
    let manifest = try ValvePackageManifest.bundled()
    guard let bundle = manifest.bundle else { throw StepFailure(step: "Test setup", detail: "No bundle is pinned.") }
    return try await valveArchive(bundle.file, sha256: bundle.sha256, bases: manifest.bases,
                                  into: URL.cachesDirectory.appending(path: "com.bridgeplay.tests"))
}

// Where ValveFetcher.run looks for them.
let valvePackages = Task {
    let manifest = try ValvePackageManifest.bundled()
    for package in manifest.packages {
        _ = try await valveArchive(package.file, sha256: package.sha256, bases: manifest.bases,
                                   into: SupportPaths.packageDownloads)
    }
}

// The limit is long because a busy CI runner spends minutes of it on other tests.
func valveArchive(
    _ file: String, sha256: String, bases: [URL], into kept: URL, within limit: Duration = .seconds(300),
    session: URLSession = PinnedDownload.session
) async throws -> URL {
    try await withThrowingTaskGroup(of: URL.self) { group in
        group.addTask {
            try await PinnedDownload.obtain(file: file, sha256: sha256, bases: bases, into: kept,
                                            step: "Test setup", session: session)
        }
        group.addTask {
            try await Task.sleep(for: limit)
            throw StepFailure(step: "Test setup", detail: """
                Valve's \(file) did not arrive within \(limit). The tests need it once; \
                it is then kept in \(kept.path(percentEncoded: false)).
                """)
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}

func isolatedValveDownloads(in work: URL) async throws -> URL {
    let archive = try await valveBundle.value
    let downloads = work.appending(path: "downloads")
    try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
    let copy = downloads.appending(path: archive.lastPathComponent)
    if !FileManager.default.fileExists(atPath: copy.path) {
        try FileManager.default.copyItem(at: archive, to: copy)
    }
    return downloads
}

// A UserDefaults that lives in a temporary folder, not in ~/Library/Preferences. Even after
// removePersistentDomain, a named suite leaves its plist behind there, one file per test run.
// The folder is deleted when the test process exits; ScratchDefaultsTests checks the location.
func scratchDefaults() -> UserDefaults {
    scratchDefaultsAndPlist().defaults
}

// The same, with the path its plist will be written to.
func scratchDefaultsAndPlist() -> (defaults: UserDefaults, plist: String) {
    let name = ScratchDefaults.folder.appending(path: UUID().uuidString).path(percentEncoded: false)
    // An absolute path as the suite name keeps the plist at that path.
    guard let defaults = UserDefaults(suiteName: name) else {
        fatalError("UserDefaults refused the suite \(name)")
    }
    return (defaults, name + ".plist")
}

enum ScratchDefaults {
    static let folder: URL = {
        let fm = FileManager.default
        let url = URL.temporaryDirectory.appending(path: "np-defaults-\(UUID().uuidString)")
        atexit { try? FileManager.default.removeItem(at: ScratchDefaults.folder) }

        // A run that crashed or was killed never reached the exit hook; clear what it left.
        // A week is far longer than any test run.
        let stale = Date().addingTimeInterval(-7 * 24 * 3600)
        for old in (try? fm.contentsOfDirectory(
            at: URL.temporaryDirectory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        where old.lastPathComponent.hasPrefix("np-defaults-") {
            let modified = try? old.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            if let modified, modified < stale { try? fm.removeItem(at: old) }
        }
        do { try fm.createDirectory(at: url, withIntermediateDirectories: true) } catch {
            fatalError("Cannot create scratch defaults folder \(url.path): \(error)")
        }
        return url
    }()
}
