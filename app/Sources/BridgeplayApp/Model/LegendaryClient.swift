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

    enum CodingKeys: String, CodingKey {
        case appName = "app_name"
        case title
        case installPath = "install_path"
        case executable
        case version
        case installSize = "install_size"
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

    func syncSaves(
        appName: String,
        prefix: URL,
        runnerRoot: URL? = nil,
        mode: SaveSyncMode = .both
    ) async throws {
        if let runnerRoot {
            try await ensurePrefixInitialized(runnerRoot: runnerRoot, prefix: prefix)
        }
        var args = ["-y", "sync-saves", appName, "--accept-path"]
        switch mode {
        case .both: break
        case .downloadOnly: args.append("--skip-upload")
        case .uploadOnly: args.append("--skip-download")
        }
        var env = ProcessInfo.processInfo.environment
        env["WINEPREFIX"] = prefix.path(percentEncoded: false)
        _ = try await run(args, environment: env)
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
                if proc.terminationStatus == 0 {
                    continuation.resume(returning: outText)
                } else {
                    let finalMsg = Self.summarizeError(stderr: errText, stdout: outText)
                    let safeArgs = Self.redactedArgs(arguments)
                    AppLog.note("epic: \(executable.lastPathComponent) \(safeArgs) failed (\(proc.terminationStatus)): \(finalMsg)")
                    continuation.resume(throwing: LegendaryError.commandFailed(
                        code: proc.terminationStatus,
                        message: finalMsg
                    ))
                }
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
