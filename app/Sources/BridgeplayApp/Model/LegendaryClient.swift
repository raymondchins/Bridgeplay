// Wraps the `legendary` CLI for Epic Games authentication, library management,
// Windows game downloads, and launching via Bridgeplay's standalone WineCX runner.

import Foundation

enum EpicBackend: String, CaseIterable, Identifiable, Sendable, Codable {
    case d3dmetal
    case dxmt
    case dxvk

    var id: String { rawValue }

    var label: String {
        switch self {
        case .d3dmetal: "D3DMetal"
        case .dxmt: "DXMT"
        case .dxvk: "DXVK"
        }
    }
}

struct LegendaryStatus: Decodable, Equatable, Sendable {
    let account: String?
    let gamesAvailable: Int
    let gamesInstalled: Int

    enum CodingKeys: String, CodingKey {
        case account
        case gamesAvailable = "games_available"
        case gamesInstalled = "games_installed"
    }

    init(account: String?, gamesAvailable: Int = 0, gamesInstalled: Int = 0) {
        self.account = account
        self.gamesAvailable = gamesAvailable
        self.gamesInstalled = gamesInstalled
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawAccount = try c.decodeIfPresent(String.self, forKey: .account)
        if let rawAccount, !rawAccount.isEmpty, rawAccount != "<not logged in>" {
            self.account = rawAccount
        } else {
            self.account = nil
        }
        self.gamesAvailable = try c.decodeIfPresent(Int.self, forKey: .gamesAvailable) ?? 0
        self.gamesInstalled = try c.decodeIfPresent(Int.self, forKey: .gamesInstalled) ?? 0
    }
}

struct LegendaryKeyImage: Decodable, Equatable, Sendable {
    let type: String?
    let url: String?
}

struct LegendaryGameMetadata: Decodable, Equatable, Sendable {
    let keyImages: [LegendaryKeyImage]?
}

struct LegendaryGameEntry: Decodable, Equatable, Sendable {
    let appName: String
    let appTitle: String
    let appVersion: String?
    let metadata: LegendaryGameMetadata?

    enum CodingKeys: String, CodingKey {
        case appName = "app_name"
        case appTitle = "app_title"
        case appVersion = "app_version"
        case metadata
    }

    init(
        appName: String,
        appTitle: String,
        appVersion: String? = nil,
        metadata: LegendaryGameMetadata? = nil
    ) {
        self.appName = appName
        self.appTitle = appTitle
        self.appVersion = appVersion
        self.metadata = metadata
    }

    var coverURL: URL? {
        guard let images = metadata?.keyImages, !images.isEmpty else { return nil }
        let preferred = ["DieselGameBoxTall", "Thumbnail", "DieselGameBox", "OfferImageTall", "OfferImageWide"]
        for kind in preferred {
            if let raw = images.first(where: { $0.type == kind })?.url, let url = URL(string: raw) {
                return url
            }
        }
        return images.compactMap(\.url).compactMap(URL.init(string:)).first
    }
}

struct LegendaryInstalledEntry: Decodable, Equatable, Sendable {
    let appName: String
    let title: String
    let installPath: String
    let executable: String?
    let version: String?
    let installSize: Int64?
    let savePath: String?

    enum CodingKeys: String, CodingKey {
        case appName = "app_name"
        case title
        case installPath = "install_path"
        case executable
        case version
        case installSize = "install_size"
        case savePath = "save_path"
    }

    init(
        appName: String,
        title: String,
        installPath: String,
        executable: String? = nil,
        version: String? = nil,
        installSize: Int64? = nil,
        savePath: String? = nil
    ) {
        self.appName = appName
        self.title = title
        self.installPath = installPath
        self.executable = executable
        self.version = version
        self.installSize = installSize
        self.savePath = savePath
    }
}

struct EpicGame: Identifiable, Equatable, Sendable {
    let appName: String
    let title: String
    let version: String?
    let installPath: String?
    let installSize: Int64?
    let coverURL: URL?

    var id: String { appName }
    var isInstalled: Bool { installPath != nil }
}

struct EpicInstallProgress: Equatable, Sendable {
    let id: UUID
    let appName: String
    let title: String
    var percent: Double?
    var statusLine: String
    var isCancelling: Bool

    init(
        id: UUID = UUID(),
        appName: String,
        title: String,
        percent: Double? = nil,
        statusLine: String,
        isCancelling: Bool = false
    ) {
        self.id = id
        self.appName = appName
        self.title = title
        self.percent = percent
        self.statusLine = statusLine
        self.isCancelling = isCancelling
    }
}

enum LegendaryError: LocalizedError, Equatable, Sendable {
    case binaryNotFound
    case noRunnerInstalled
    case runnerScriptMissing
    case commandFailed(code: Int32, message: String)
    case saveSyncIncomplete(String)
    case saveRestoreFailed(backupPath: String, detail: String)

    var blocksLaunch: Bool {
        if case .saveRestoreFailed = self { return true }
        return false
    }

    var errorDescription: String? {
        switch self {
        case .binaryNotFound:
            String(localized: "Legendary is not installed.")
        case .noRunnerInstalled:
            String(localized: "No Bridgeplay WineCX engine is installed. Set up an engine in Status first.")
        case .runnerScriptMissing:
            String(localized: "Bridgeplay's standalone runner script could not be found in the app bundle.")
        case .commandFailed(let code, let message):
            message.isEmpty ? String(localized: "Legendary exited with status \(code).") : message
        case .saveSyncIncomplete(let detail):
            detail.isEmpty
                ? String(localized: "Cloud save download did not complete; local saves were restored.")
                : String(localized: "Cloud save download did not complete; local saves were restored: \(detail)")
        case .saveRestoreFailed(let backupPath, _):
            String(localized: "Cloud save sync failed and local saves could not be restored automatically. Your backup is kept at \(backupPath).")
        }
    }
}

struct LegendaryClient: Sendable {

    static let epicLoginURL = URL(string: "https://legendary.gl/epiclogin")!

    let binary: URL

    static func findBinary(env: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = [
            SupportPaths.support.appending(path: "tools/legendary"),
            SupportPaths.home.appending(path: ".local/bin/legendary"),
            URL(filePath: "/opt/homebrew/bin/legendary"),
            URL(filePath: "/usr/local/bin/legendary"),
        ]
        let pythonUserBase = SupportPaths.home.appending(path: "Library/Python")
        if let versions = try? fm.contentsOfDirectory(at: pythonUserBase, includingPropertiesForKeys: nil) {
            for dir in versions.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }) {
                candidates.append(dir.appending(path: "bin/legendary"))
            }
        }
        if let path = env["PATH"] {
            for dir in path.split(separator: ":") where !dir.isEmpty {
                candidates.append(URL(filePath: String(dir)).appending(path: "legendary"))
            }
        }
        for url in candidates where fm.isExecutableFile(atPath: url.path(percentEncoded: false)) {
            return url
        }
        return nil
    }

    static func ensureStandaloneRunner(to destination: URL = SupportPaths.standaloneRun) throws -> URL {
        guard let bundled = Bundle.module.url(forResource: "standalone-run", withExtension: "sh") else {
            throw LegendaryError.runnerScriptMissing
        }
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path(percentEncoded: false)) {
            try fm.removeItem(at: destination)
        }
        try fm.copyItem(at: bundled, to: destination)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination.path(percentEncoded: false))
        return destination
    }

    static func mergeGames(
        available: [LegendaryGameEntry],
        installed: [LegendaryInstalledEntry]
    ) -> [EpicGame] {
        let installedByApp = Dictionary(uniqueKeysWithValues: installed.map { ($0.appName, $0) })
        var seen = Set<String>()
        var result: [EpicGame] = []

        for entry in available {
            seen.insert(entry.appName)
            let inst = installedByApp[entry.appName]
            result.append(EpicGame(
                appName: entry.appName,
                title: entry.appTitle.isEmpty ? entry.appName : entry.appTitle,
                version: inst?.version ?? entry.appVersion,
                installPath: inst?.installPath,
                installSize: inst?.installSize,
                coverURL: entry.coverURL
            ))
        }
        for inst in installed where !seen.contains(inst.appName) {
            result.append(EpicGame(
                appName: inst.appName,
                title: inst.title.isEmpty ? inst.appName : inst.title,
                version: inst.version,
                installPath: inst.installPath,
                installSize: inst.installSize,
                coverURL: nil
            ))
        }
        return result.sorted { lhs, rhs in
            if lhs.isInstalled != rhs.isInstalled { return lhs.isInstalled }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
    }

    /// Parses download percentage from a Legendary stderr line, e.g.
    /// `[DLManager] INFO: = Progress: 42.5% (123/456), Running for 00:01:02`
    static func parseProgress(line: String) -> Double? {
        guard let range = line.range(of: #"Progress:\s*([0-9]+(?:\.[0-9]+)?)%"#, options: .regularExpression) else {
            return nil
        }
        let matched = line[range]
        let digits = matched.drop { !$0.isNumber }.prefix { $0.isNumber || $0 == "." }
        return Double(digits)
    }

    func status() async throws -> LegendaryStatus {
        let out = try await run(["status", "--json"])
        return try JSONDecoder().decode(LegendaryStatus.self, from: Data(out.utf8))
    }

    func authenticate(code: String) async throws {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try await run(["auth", "--code", trimmed])
    }

    func logout() async throws {
        _ = try await run(["auth", "--delete"])
    }

    func listGames() async throws -> [LegendaryGameEntry] {
        let out = try await run(["list", "--platform", "Windows", "--json"])
        return try JSONDecoder().decode([LegendaryGameEntry].self, from: Data(out.utf8))
    }

    func listInstalled() async throws -> [LegendaryInstalledEntry] {
        let out = try await run(["list-installed", "--json"])
        return try JSONDecoder().decode([LegendaryInstalledEntry].self, from: Data(out.utf8))
    }

    func uninstall(appName: String) async throws {
        _ = try await run(["uninstall", appName, "-y"])
    }

    func install(
        appName: String,
        basePath: URL,
        onProgress: @escaping @Sendable (Double?, String) -> Void
    ) async throws {
        try FileManager.default.createDirectory(at: basePath, withIntermediateDirectories: true)
        let args = [
            "install", appName,
            "--base-path", basePath.path(percentEncoded: false),
            "--platform", "Windows",
            "-y",
        ]
        try await runStreaming(args, onStderrLine: { line in
            let pct = Self.parseProgress(line: line)
            onProgress(pct, line)
        })
    }

    enum SaveSyncMode: Sendable {
        case both
        case downloadOnly
        case uploadOnly
    }

    func ensurePrefixInitialized(
        runnerRoot: URL,
        prefix: URL,
        wrapper: URL? = nil
    ) async throws {
        let reg = prefix.appending(path: "system.reg")
        if FileManager.default.fileExists(atPath: reg.path(percentEncoded: false)) {
            return
        }
        let script = try wrapper ?? Self.ensureStandaloneRunner()
        var env = ProcessInfo.processInfo.environment
        env["BRIDGEPLAY_RUNNER_ROOT"] = runnerRoot.path(percentEncoded: false)
        env["BRIDGEPLAY_PREFIX"] = prefix.path(percentEncoded: false)
        env["BRIDGEPLAY_INIT_ONLY"] = "1"
        _ = try await runProcess(executable: script, arguments: [], environment: env)
    }

    static func syncDownloadIncomplete(stderr: String) -> Bool {
        let indicators = [
            "] ERROR:",
            "] CRITICAL:",
            "] FATAL:",
            "Download failed",
            "Manifest is empty",
            "No chunks were available",
            "file may be corrupted",
            "save data may be incomplete",
        ]
        return stderr.split(whereSeparator: \.isNewline).contains { raw in
            let line = String(raw)
            return indicators.contains { line.contains($0) }
        }
    }

    func syncSaves(
        appName: String,
        prefix: URL,
        runnerRoot: URL? = nil,
        mode: SaveSyncMode = .both,
        backupRoot: URL = SupportPaths.epicSaveBackups
    ) async throws {
        if let runnerRoot {
            try await ensurePrefixInitialized(runnerRoot: runnerRoot, prefix: prefix)
        }
        var env = ProcessInfo.processInfo.environment
        env["WINEPREFIX"] = prefix.path(percentEncoded: false)

        if mode == .uploadOnly {
            _ = try await run(["-y", "sync-saves", appName, "--accept-path", "--skip-download"], environment: env)
            return
        }

        // Resolve save_path before any download-capable sync so we can snapshot local saves first.
        // Legendary's download_saves(clean_dir=True) deletes matching local saves before fetching
        // the manifest and returns exit 0 on HTTP errors, which would otherwise lose local saves.
        var installedEntry = try await listInstalled().first(where: { $0.appName == appName })
        if installedEntry?.savePath?.isEmpty != false {
            _ = try await run(
                ["-y", "sync-saves", appName, "--accept-path", "--skip-download", "--skip-upload"],
                environment: env
            )
            installedEntry = try await listInstalled().first(where: { $0.appName == appName })
        }

        guard let rawSavePath = installedEntry?.savePath, !rawSavePath.isEmpty else {
            return
        }

        let fm = FileManager.default
        let saveURL = URL(filePath: rawSavePath)
        let installURL = installedEntry.map { URL(filePath: $0.installPath) }
        var backupURL: URL?

        var isDir: ObjCBool = false
        if fm.fileExists(atPath: saveURL.path(percentEncoded: false), isDirectory: &isDir), isDir.boolValue {
            try fm.createDirectory(at: backupRoot, withIntermediateDirectories: true)
            let snapshot = backupRoot.appending(path: "\(appName)-\(UUID().uuidString)")
            try fm.copyItem(at: saveURL, to: snapshot)
            backupURL = snapshot
        }

        var args = ["-y", "sync-saves", appName, "--accept-path"]
        if mode == .downloadOnly {
            args.append("--skip-upload")
        }

        let output = try await runCapturingOutput(executable: binary, arguments: args, environment: env)
        let incomplete = output.exitCode != 0 || Self.syncDownloadIncomplete(stderr: output.stderr)

        if incomplete {
            let detail = Self.summarizeError(stderr: output.stderr, stdout: output.stdout)
            AppLog.note("epic: sync-saves incomplete for \(appName) (exit \(output.exitCode)): \(detail)")
            if let snapshot = backupURL {
                do {
                    try Self.restoreSaveSnapshot(backup: snapshot, destination: saveURL, installPath: installURL)
                    AppLog.note("epic: restored local saves for \(appName) at \(saveURL.plainPath)")
                } catch {
                    AppLog.note("epic: failed to restore local saves for \(appName); backup kept at \(snapshot.plainPath): \(error.localizedDescription)")
                    throw LegendaryError.saveRestoreFailed(backupPath: snapshot.plainPath, detail: error.localizedDescription)
                }
                throw LegendaryError.saveSyncIncomplete(detail)
            }
            if output.exitCode != 0 {
                throw LegendaryError.commandFailed(code: output.exitCode, message: detail)
            }
            throw LegendaryError.saveSyncIncomplete(detail)
        }

        if let snapshot = backupURL {
            try? fm.removeItem(at: snapshot)
        }
    }

    private static func path(_ candidate: URL, overlapsInstall installPath: URL?) -> Bool {
        guard let installPath else { return false }
        let saveStd = candidate.standardizedFileURL.resolvingSymlinksInPath().plainPath
        let installStd = installPath.standardizedFileURL.resolvingSymlinksInPath().plainPath
        return saveStd == installStd || installStd.hasPrefix(saveStd + "/")
    }

    private static func restoreSaveSnapshot(backup: URL, destination: URL, installPath: URL?) throws {
        let fm = FileManager.default
        if path(destination, overlapsInstall: installPath) {
            try fm.createDirectory(at: destination, withIntermediateDirectories: true)
            let backupRoot = backup.standardizedFileURL.plainPath
            guard let enumerator = fm.enumerator(
                at: backup,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: []
            ) else {
                throw CocoaError(.fileReadUnknown)
            }
            for case let item as URL in enumerator {
                let itemPath = item.standardizedFileURL.plainPath
                guard itemPath.hasPrefix(backupRoot + "/") else { continue }
                let rel = String(itemPath.dropFirst(backupRoot.count + 1))
                let target = destination.appending(path: rel)
                let values = try item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                if values.isDirectory == true && values.isSymbolicLink != true {
                    try fm.createDirectory(at: target, withIntermediateDirectories: true)
                } else {
                    try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if fm.fileExists(atPath: target.path(percentEncoded: false))
                        || (try? fm.attributesOfItem(atPath: target.path(percentEncoded: false))) != nil {
                        try fm.removeItem(at: target)
                    }
                    try fm.copyItem(at: item, to: target)
                }
            }
            try? fm.removeItem(at: backup)
            return
        }

        let parent = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        var incomplete: URL?
        if fm.fileExists(atPath: destination.path(percentEncoded: false)) {
            let parked = parent.appending(path: ".\(destination.lastPathComponent).incomplete-\(UUID().uuidString)")
            try fm.moveItem(at: destination, to: parked)
            incomplete = parked
        }
        do {
            try fm.moveItem(at: backup, to: destination)
        } catch {
            if let incomplete, !fm.fileExists(atPath: destination.path(percentEncoded: false)) {
                try? fm.moveItem(at: incomplete, to: destination)
            }
            throw error
        }
        if let incomplete {
            try? fm.removeItem(at: incomplete)
        }
    }

    func launch(
        appName: String,
        runnerRoot: URL,
        prefix: URL,
        backend: EpicBackend,
        retinaMode: Bool = true,
        syncSavesOnExit: Bool = true,
        overlayShim: URL? = nil,
        wrapper: URL? = nil
    ) async throws {
        let script = try wrapper ?? Self.ensureStandaloneRunner()
        let scriptPath = script.path(percentEncoded: false)
        let quotedScript = "'" + scriptPath.replacingOccurrences(of: "'", with: "'\\''") + "'"
        var env = ProcessInfo.processInfo.environment
        env["BRIDGEPLAY_RUNNER_ROOT"] = runnerRoot.path(percentEncoded: false)
        env["BRIDGEPLAY_PREFIX"] = prefix.path(percentEncoded: false)
        env["BRIDGEPLAY_BACKEND"] = backend.rawValue
        env["BRIDGEPLAY_RETINA"] = retinaMode ? "1" : "0"
        if syncSavesOnExit {
            env["BRIDGEPLAY_SYNC_SAVES"] = "1"
            env["BRIDGEPLAY_LEGENDARY_BIN"] = binary.path(percentEncoded: false)
            env["BRIDGEPLAY_APP_NAME"] = appName
        }
        if let overlayShim, FileManager.default.fileExists(atPath: overlayShim.path(percentEncoded: false)) {
            env["BRIDGEPLAY_OVERLAY_SHIM"] = overlayShim.path(percentEncoded: false)
        }
        _ = try await run(
            ["launch", appName, "--no-wine", "--wrapper", quotedScript],
            environment: env
        )
    }

    private static func summarizeError(stderr: String, stdout: String) -> String {
        let lines = stderr
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let nonInfo = lines.filter { !$0.contains("] INFO:") }
        if let last = nonInfo.last {
            return last
        }
        if let last = lines.last {
            return last
        }
        return stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func baseEnvironment(_ overrides: [String: String]? = nil) -> [String: String] {
        var env = overrides ?? ProcessInfo.processInfo.environment
        if env["LANG"] == nil { env["LANG"] = "en_US.UTF-8" }
        if env["LC_ALL"] == nil { env["LC_ALL"] = "en_US.UTF-8" }
        return env
    }

    private static func redactedArgs(_ arguments: [String]) -> String {
        var out: [String] = []
        var redactNext = false
        for arg in arguments {
            if redactNext {
                out.append("<redacted>")
                redactNext = false
                continue
            }
            if arg == "--code" {
                out.append(arg)
                redactNext = true
            } else if arg.hasPrefix("--code=") {
                out.append("--code=<redacted>")
            } else {
                out.append(arg)
            }
        }
        return out.joined(separator: " ")
    }

    private func run(
        _ arguments: [String],
        environment: [String: String]? = nil
    ) async throws -> String {
        try await runProcess(executable: binary, arguments: arguments, environment: environment)
    }

    private func runProcess(
        executable: URL,
        arguments: [String],
        environment: [String: String]? = nil
    ) async throws -> String {
        let output = try await runCapturingOutput(executable: executable, arguments: arguments, environment: environment)
        if output.exitCode == 0 {
            return output.stdout
        }
        let finalMsg = Self.summarizeError(stderr: output.stderr, stdout: output.stdout)
        let safeArgs = Self.redactedArgs(arguments)
        AppLog.note("epic: \(executable.lastPathComponent) \(safeArgs) failed (\(output.exitCode)): \(finalMsg)")
        throw LegendaryError.commandFailed(
            code: output.exitCode,
            message: finalMsg
        )
    }

    private func runCapturingOutput(
        executable: URL,
        arguments: [String],
        environment: [String: String]? = nil
    ) async throws -> (stdout: String, stderr: String, exitCode: Int32) {
        try await withCheckedThrowingContinuation { continuation in
            let proc = Process()
            proc.executableURL = executable
            proc.arguments = arguments
            proc.environment = Self.baseEnvironment(environment)

            let stdout = Pipe()
            let stderr = Pipe()
            proc.standardOutput = stdout
            proc.standardError = stderr

            do {
                try proc.run()
            } catch {
                continuation.resume(throwing: error)
                return
            }

            // Drain stdout and stderr concurrently so large JSON outputs (e.g. `legendary list --json`)
            // never block on the 64 KB pipe buffer before the process can exit.
            DispatchQueue.global(qos: .userInitiated).async {
                let outBox = LockedData()
                let errBox = LockedData()
                let group = DispatchGroup()

                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    outBox.set(stdout.fileHandleForReading.readDataToEndOfFile())
                    group.leave()
                }

                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    errBox.set(stderr.fileHandleForReading.readDataToEndOfFile())
                    group.leave()
                }

                proc.waitUntilExit()
                group.wait()

                let outText = String(data: outBox.get(), encoding: .utf8) ?? ""
                let errText = String(data: errBox.get(), encoding: .utf8) ?? ""
                continuation.resume(returning: (outText, errText, proc.terminationStatus))
            }
        }
    }

    private func runStreaming(
        _ arguments: [String],
        onStderrLine: @escaping @Sendable (String) -> Void
    ) async throws {
        let holder = LockedProcess()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let proc = Process()
                proc.executableURL = binary
                proc.arguments = arguments
                proc.environment = Self.baseEnvironment()

                let stdout = Pipe()
                let stderr = Pipe()
                proc.standardOutput = stdout
                proc.standardError = stderr

                stdout.fileHandleForReading.readabilityHandler = { handle in
                    _ = handle.availableData
                }

                let lastError = LockedString()
                stderr.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
                    for raw in chunk.split(whereSeparator: \.isNewline) {
                        let line = String(raw).trimmingCharacters(in: .whitespaces)
                        if !line.isEmpty {
                            lastError.set(line)
                            onStderrLine(line)
                        }
                    }
                }

                proc.terminationHandler = { process in
                    stdout.fileHandleForReading.readabilityHandler = nil
                    stderr.fileHandleForReading.readabilityHandler = nil
                    let wasCancelled = holder.markExited()
                    if process.terminationStatus == 0 {
                        continuation.resume()
                    } else if wasCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        continuation.resume(throwing: LegendaryError.commandFailed(
                            code: process.terminationStatus,
                            message: lastError.get()
                        ))
                    }
                }

                if holder.setIfNotCancelled(proc) {
                    do {
                        try proc.run()
                        holder.terminateIfCancelled()
                    } catch {
                        stdout.fileHandleForReading.readabilityHandler = nil
                        stderr.fileHandleForReading.readabilityHandler = nil
                        _ = holder.markExited()
                        continuation.resume(throwing: error)
                    }
                } else {
                    stdout.fileHandleForReading.readabilityHandler = nil
                    stderr.fileHandleForReading.readabilityHandler = nil
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            holder.cancel()
        }
    }
}

private final class LockedString: @unchecked Sendable {
    private let lock = NSLock()
    private var value = ""

    func set(_ newValue: String) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> String {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class LockedData: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Data()

    func set(_ newValue: Data) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class LockedProcess: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    func setIfNotCancelled(_ proc: Process) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { return false }
        process = proc
        return true
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let proc = process
        lock.unlock()
        if let proc, proc.isRunning {
            proc.terminate()
        }
    }

    func terminateIfCancelled() {
        lock.lock()
        let proc = cancelled ? process : nil
        lock.unlock()
        if let proc, proc.isRunning {
            proc.terminate()
        }
    }

    func markExited() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        process = nil
        return cancelled
    }
}
