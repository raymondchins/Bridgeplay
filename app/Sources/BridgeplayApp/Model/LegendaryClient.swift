// Wraps the `legendary` CLI for Epic Games authentication, library management,
// Windows game downloads, and launching via Bridgeplay's standalone WineCX runner.

import CryptoKit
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
    let configDirectory: String?

    enum CodingKeys: String, CodingKey {
        case account
        case gamesAvailable = "games_available"
        case gamesInstalled = "games_installed"
        case configDirectory = "config_directory"
    }

    init(
        account: String?,
        gamesAvailable: Int = 0,
        gamesInstalled: Int = 0,
        configDirectory: String? = nil
    ) {
        self.account = account
        self.gamesAvailable = gamesAvailable
        self.gamesInstalled = gamesInstalled
        self.configDirectory = configDirectory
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
        self.configDirectory = try c.decodeIfPresent(String.self, forKey: .configDirectory)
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
        case assetInfos = "asset_infos"
        case metadata
    }

    private struct AssetInfo: Decodable {
        let buildVersion: String?
        enum CodingKeys: String, CodingKey {
            case buildVersion = "build_version"
        }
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

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.appName = try c.decode(String.self, forKey: .appName)
        self.appTitle = try c.decode(String.self, forKey: .appTitle)
        self.appVersion = try c.decodeIfPresent([String: AssetInfo].self, forKey: .assetInfos)?["Windows"]?.buildVersion
        self.metadata = try c.decodeIfPresent(LegendaryGameMetadata.self, forKey: .metadata)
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
    let platform: String?
    let isDLC: Bool

    enum CodingKeys: String, CodingKey {
        case appName = "app_name"
        case title
        case installPath = "install_path"
        case executable
        case version
        case installSize = "install_size"
        case savePath = "save_path"
        case platform
        case isDLC = "is_dlc"
    }

    init(
        appName: String,
        title: String,
        installPath: String,
        executable: String? = nil,
        version: String? = nil,
        installSize: Int64? = nil,
        savePath: String? = nil,
        platform: String? = "Windows",
        isDLC: Bool = false
    ) {
        self.appName = appName
        self.title = title
        self.installPath = installPath
        self.executable = executable
        self.version = version
        self.installSize = installSize
        self.savePath = savePath
        self.platform = platform
        self.isDLC = isDLC
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.appName = try c.decode(String.self, forKey: .appName)
        self.title = try c.decodeIfPresent(String.self, forKey: .title) ?? appName
        self.installPath = try c.decode(String.self, forKey: .installPath)
        self.executable = try c.decodeIfPresent(String.self, forKey: .executable)
        self.version = try c.decodeIfPresent(String.self, forKey: .version)
        self.installSize = try c.decodeIfPresent(Int64.self, forKey: .installSize)
        self.savePath = try c.decodeIfPresent(String.self, forKey: .savePath)
        self.platform = try c.decodeIfPresent(String.self, forKey: .platform)
        self.isDLC = try c.decodeIfPresent(Bool.self, forKey: .isDLC) ?? false
    }

    var isLaunchableWindowsGame: Bool {
        let isWindows = (platform ?? "Windows").caseInsensitiveCompare("Windows") == .orderedSame
        guard isWindows, !isDLC else { return false }
        if let executable {
            return !executable.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return true
    }
}

struct EpicGame: Identifiable, Equatable, Sendable {
    let appName: String
    let title: String
    let version: String?
    let latestVersion: String?
    let installPath: String?
    let installSize: Int64?
    let coverURL: URL?

    init(
        appName: String,
        title: String,
        version: String?,
        latestVersion: String? = nil,
        installPath: String?,
        installSize: Int64?,
        coverURL: URL?
    ) {
        self.appName = appName
        self.title = title
        self.version = version
        self.latestVersion = latestVersion
        self.installPath = installPath
        self.installSize = installSize
        self.coverURL = coverURL
    }

    var id: String { appName }
    var isInstalled: Bool { installPath != nil }
    var needsUpdate: Bool {
        guard isInstalled, let version, let latestVersion, !version.isEmpty, !latestVersion.isEmpty else {
            return false
        }
        return version != latestVersion
    }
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

struct SaveRecoveryRecord: Codable, Equatable, Sendable {
    let appName: String
    let accountID: String?
    let savePath: String
    let backupPath: String
    let detail: String
}

enum SaveSyncResult: Equatable, Sendable {
    case synced
    case skippedUnsupported
    case skippedNeedsEngine
    case skippedUnresolvedPath
    case skippedUnsafeFolder
}

enum LegendaryError: LocalizedError, Equatable, Sendable {
    case binaryNotFound
    case noRunnerInstalled
    case runnerScriptMissing
    case commandFailed(code: Int32, message: String)
    case authFailed(String)
    case installLockBusy(String)
    case uninstallIncomplete(installPath: String, detail: String)
    case prefixInitFailed(String)
    case runnerFailed(code: Int32, message: String)
    case saveSyncIncomplete(String)
    case saveBackupFailed(String)
    case uninstallBackupFailed(String)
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
        case .authFailed(let detail):
            detail.isEmpty
                ? String(localized: "Epic sign-in was rejected. Check your authorization code and try again.")
                : String(localized: "Epic sign-in failed: \(detail)")
        case .installLockBusy(let detail):
            detail.isEmpty
                ? String(localized: "Legendary is busy with another operation. Wait for it to finish and try again.")
                : detail
        case .uninstallIncomplete(let installPath, let detail):
            if installPath.isEmpty {
                detail.isEmpty
                    ? String(localized: "Uninstall did not remove all game files.")
                    : String(localized: "Uninstall did not remove all game files: \(detail)")
            } else {
                String(localized: "Uninstall left files behind at \(installPath). They may include local saves, so check or back them up before deleting the folder.")
            }
        case .prefixInitFailed(let detail):
            detail.isEmpty
                ? String(localized: "Could not initialize the Wine prefix.")
                : String(localized: "Could not initialize the Wine prefix: \(detail)")
        case .runnerFailed(let code, let message):
            message.isEmpty
                ? String(localized: "Game launch failed (runner exited with status \(code)).")
                : message
        case .saveSyncIncomplete(let detail):
            detail.isEmpty
                ? String(localized: "Cloud save download did not complete; local saves were restored.")
                : String(localized: "Cloud save download did not complete; local saves were restored: \(detail)")
        case .saveBackupFailed(let detail):
            String(localized: "Cloud saves were not synced because local saves could not be backed up first: \(detail)")
        case .uninstallBackupFailed(let detail):
            String(localized: "Nothing was uninstalled, because saves in the game folder could not be backed up first: \(detail)")
        case .saveRestoreFailed(let backupPath, _):
            String(localized: "Cloud save sync failed and local saves could not be restored automatically. Your backup is kept at \(backupPath).")
        }
    }
}

struct LegendaryClient: Sendable {

    static let epicLoginURL = URL(string: "https://legendary.gl/epiclogin")!

    /// Epic shows the authorization code on its own site; a code on any other page isn't from Epic.
    static func isEpicPage(_ url: URL?) -> Bool {
        guard let url, url.scheme == "https", let host = url.host()?.lowercased() else { return false }
        return host == "epicgames.com" || host.hasSuffix(".epicgames.com")
    }

    let binary: URL

    static func findBinary(env: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = [
            SupportPaths.legendary,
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

    static func resolveAccountID(
        configDirectory: String?,
        fallbackDisplayName: String?,
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        var candidates: [URL] = []
        if let configDirectory, !configDirectory.isEmpty {
            candidates.append(URL(filePath: configDirectory).appending(path: "user.json"))
        }
        if let custom = env["LEGENDARY_CONFIG_PATH"], !custom.isEmpty {
            candidates.append(URL(filePath: custom).appending(path: "user.json"))
        }
        if let xdg = env["XDG_CONFIG_HOME"], !xdg.isEmpty {
            candidates.append(URL(filePath: xdg).appending(path: "legendary/user.json"))
        }
        candidates.append(SupportPaths.home.appending(path: ".config/legendary/user.json"))

        struct UserData: Decodable {
            let accountID: String?
            enum CodingKeys: String, CodingKey {
                case accountID = "account_id"
            }
        }

        for url in candidates {
            if let data = try? Data(contentsOf: url),
               let parsed = try? JSONDecoder().decode(UserData.self, from: data),
               let id = parsed.accountID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !id.isEmpty {
                return SupportPaths.sanitizedEpicComponent(id)
            }
        }

        if let fallbackDisplayName, !fallbackDisplayName.isEmpty {
            let digest = SHA256.hash(data: Data(fallbackDisplayName.lowercased().utf8))
            let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
            return "acct-\(hex)"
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
        let launchableInstalled = installed.filter(\.isLaunchableWindowsGame)
        let installedByApp = Dictionary(uniqueKeysWithValues: launchableInstalled.map { ($0.appName, $0) })
        var seen = Set<String>()
        var result: [EpicGame] = []

        for entry in available {
            seen.insert(entry.appName)
            let inst = installedByApp[entry.appName]
            result.append(EpicGame(
                appName: entry.appName,
                title: entry.appTitle.isEmpty ? entry.appName : entry.appTitle,
                version: inst?.version ?? entry.appVersion,
                latestVersion: entry.appVersion,
                installPath: inst?.installPath,
                installSize: inst?.installSize,
                coverURL: entry.coverURL
            ))
        }
        for inst in launchableInstalled where !seen.contains(inst.appName) {
            result.append(EpicGame(
                appName: inst.appName,
                title: inst.title.isEmpty ? inst.appName : inst.title,
                version: inst.version,
                latestVersion: nil,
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

    func checkRuns() async throws {
        _ = try await run(["--version"])
    }

    func status() async throws -> LegendaryStatus {
        let out = try await run(["status", "--json"])
        return try JSONDecoder().decode(LegendaryStatus.self, from: Data(out.utf8))
    }

    func authenticate(code: String) async throws {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        let output = try await runCapturingOutput(
            executable: binary,
            arguments: ["auth", "--code", trimmed]
        )
        let failed = output.exitCode != 0
            || Self.hasFatalOrErrorLine(stderr: output.stderr)
            || output.stderr.localizedCaseInsensitiveContains("login failed")
            || output.stderr.localizedCaseInsensitiveContains("invalid")
        if failed {
            let rawDetail = Self.summarizeError(stderr: output.stderr, stdout: output.stdout)
            let safeDetail = trimmed.isEmpty
                ? rawDetail
                : rawDetail.replacingOccurrences(of: trimmed, with: "<redacted>")
            AppLog.note("epic: auth failed (\(output.exitCode)): \(safeDetail)")
            throw LegendaryError.authFailed(safeDetail)
        }
    }

    func logout() async throws {
        _ = try await run(["auth", "--delete"])
    }

    func listGames() async throws -> [LegendaryGameEntry] {
        let out = try await run(["list", "--platform", "Windows", "--json"])
        return try JSONDecoder().decode([LegendaryGameEntry].self, from: Data(out.utf8))
    }

    func listInstalled(environment: [String: String]? = nil) async throws -> [LegendaryInstalledEntry] {
        let out = try await run(["list-installed", "--json"], environment: environment)
        return try JSONDecoder().decode([LegendaryInstalledEntry].self, from: Data(out.utf8))
    }

    func uninstall(appName: String, installPath: String? = nil) async throws {
        let output = try await runCapturingOutput(
            executable: binary,
            arguments: ["uninstall", appName, "-y"]
        )
        let detail = Self.summarizeError(stderr: output.stderr, stdout: output.stdout)
        if Self.isLockBusy(stderr: output.stderr) {
            AppLog.note("epic: uninstall \(appName) blocked by lock: \(detail)")
            throw LegendaryError.installLockBusy(detail)
        }
        let hadError = output.exitCode != 0 || Self.hasFatalOrErrorLine(stderr: output.stderr)
        let filesRemain: Bool = {
            guard let installPath, !installPath.isEmpty else { return false }
            return FileManager.default.fileExists(atPath: installPath)
        }()
        if hadError {
            AppLog.note("epic: uninstall \(appName) failed (\(output.exitCode)): \(detail)")
            if filesRemain, let installPath {
                throw LegendaryError.uninstallIncomplete(installPath: installPath, detail: detail)
            }
            if output.exitCode != 0 {
                throw LegendaryError.commandFailed(code: output.exitCode, message: detail)
            }
            throw LegendaryError.uninstallIncomplete(installPath: installPath ?? "", detail: detail)
        }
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
            "--skip-sdl",
            "-y",
        ]
        let capturedErrors = LockedStringList()
        try await runStreaming(args, onStderrLine: { line in
            if Self.isErrorOrFatalLine(line) {
                capturedErrors.append(line)
            }
            let pct = Self.parseProgress(line: line)
            onProgress(pct, line)
        })
        let errors = capturedErrors.all()
        let combined = errors.joined(separator: "\n")
        if Self.isLockBusy(stderr: combined) {
            let detail = errors.last ?? ""
            AppLog.note("epic: install \(appName) blocked by lock: \(detail)")
            throw LegendaryError.installLockBusy(detail)
        }
        if let lastError = errors.last {
            AppLog.note("epic: install \(appName) reported error on exit 0: \(lastError)")
            throw LegendaryError.commandFailed(code: 1, message: lastError)
        }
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
        if Self.isNonEmptyFile(reg) {
            return
        }
        let script = try wrapper ?? Self.ensureStandaloneRunner()
        var env = ProcessInfo.processInfo.environment
        env["BRIDGEPLAY_RUNNER_ROOT"] = runnerRoot.path(percentEncoded: false)
        env["BRIDGEPLAY_PREFIX"] = prefix.path(percentEncoded: false)
        env["BRIDGEPLAY_INIT_ONLY"] = "1"
        let output = try await runCapturingOutput(executable: script, arguments: [], environment: env)
        if output.exitCode != 0 || !Self.isNonEmptyFile(reg) {
            let detail = Self.summarizeError(stderr: output.stderr, stdout: output.stdout)
            AppLog.note("epic: prefix init failed for \(prefix.plainPath) (\(output.exitCode)): \(detail)")
            throw LegendaryError.prefixInitFailed(detail)
        }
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
            "Unable to lock install data",
        ]
        return stderr.split(whereSeparator: \.isNewline).contains { raw in
            let line = String(raw)
            return indicators.contains { line.contains($0) }
        }
    }

    static func hasFatalOrErrorLine(stderr: String) -> Bool {
        stderr.split(whereSeparator: \.isNewline).contains { Self.isErrorOrFatalLine(String($0)) }
    }

    private static func isErrorOrFatalLine(_ line: String) -> Bool {
        line.contains("] ERROR:") || line.contains("] CRITICAL:") || line.contains("] FATAL:")
    }

    private static func isLockBusy(stderr: String) -> Bool {
        stderr.localizedCaseInsensitiveContains("unable to lock install data")
            || stderr.localizedCaseInsensitiveContains("already running")
    }

    private static func isNonEmptyFile(_ url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false)),
              let size = attrs[.size] as? NSNumber else {
            return false
        }
        return size.int64Value > 0
    }

    // MARK: - Persistent save recovery tracking

    static func recoveryFileURL(
        forAppName appName: String,
        accountID: String?,
        recoveryRoot: URL = SupportPaths.epicSaveRecovery
    ) -> URL {
        let acct = SupportPaths.sanitizedEpicComponent(accountID ?? "default")
        let app = SupportPaths.sanitizedEpicComponent(appName)
        return recoveryRoot.appending(path: "\(acct)-\(app).json")
    }

    static func pendingRecovery(
        forAppName appName: String,
        accountID: String?,
        recoveryRoot: URL = SupportPaths.epicSaveRecovery
    ) -> SaveRecoveryRecord? {
        let url = recoveryFileURL(forAppName: appName, accountID: accountID, recoveryRoot: recoveryRoot)
        guard FileManager.default.fileExists(atPath: url.plainPath) else { return nil }
        if let data = try? Data(contentsOf: url),
           let record = try? JSONDecoder().decode(SaveRecoveryRecord.self, from: data) { return record }
        // A record that can't be read still names a backup, so it blocks, and points at itself.
        return SaveRecoveryRecord(
            appName: appName, accountID: accountID, savePath: "",
            backupPath: url.plainPath, detail: "the recovery record can't be read"
        )
    }

    static func recordPendingRecovery(
        _ record: SaveRecoveryRecord,
        recoveryRoot: URL = SupportPaths.epicSaveRecovery
    ) throws {
        let url = recoveryFileURL(forAppName: record.appName, accountID: record.accountID, recoveryRoot: recoveryRoot)
        try FileManager.default.createDirectory(at: recoveryRoot, withIntermediateDirectories: true)
        try JSONEncoder().encode(record).write(to: url, options: .atomic)
    }

    static func clearPendingRecovery(
        forAppName appName: String,
        accountID: String?,
        recoveryRoot: URL = SupportPaths.epicSaveRecovery
    ) {
        let url = recoveryFileURL(forAppName: appName, accountID: accountID, recoveryRoot: recoveryRoot)
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - Prefix-bound save path resolution

    private enum BoundSavePath {
        case resolved(url: URL, installURL: URL)
        case unsupported
        case unresolved
    }

    private struct GameInfoPayload: Decodable {
        struct GameSection: Decodable {
            let cloudSavesSupported: Bool?
            let cloudSaveFolder: String?
            enum CodingKeys: String, CodingKey {
                case cloudSavesSupported = "cloud_saves_supported"
                case cloudSaveFolder = "cloud_save_folder"
            }
        }
        let game: GameSection?
    }

    private enum CloudSaveTemplate {
        case folder(String)
        case none
        case unknown
    }

    private func cloudSaveTemplate(appName: String, env: [String: String]) async -> CloudSaveTemplate {
        guard let output = try? await runCapturingOutput(
            executable: binary,
            arguments: ["info", appName, "--offline", "--json"],
            environment: env
        ), output.exitCode == 0,
              let info = try? JSONDecoder().decode(GameInfoPayload.self, from: Data(output.stdout.utf8)).game,
              info.cloudSavesSupported != nil else { return .unknown }
        // A null folder here means the title has no Windows cloud saves, not that metadata is missing.
        let folder = info.cloudSaveFolder?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return folder.isEmpty ? .none : .folder(folder)
    }

    private func resolveBoundSavePath(
        appName: String,
        prefix: URL,
        accountID: String?,
        installedEntry: LegendaryInstalledEntry,
        env: [String: String]
    ) async throws -> BoundSavePath {
        let installURL = URL(filePath: installedEntry.installPath)

        // 1. Prefer resolving CloudSaveFolder directly against Bridgeplay's selected prefix
        // so a stale save_path from another Wine prefix or another Epic account is never reused.
        switch await cloudSaveTemplate(appName: appName, env: env) {
        case .none:
            return .unsupported
        case .unknown:
            break
        case .folder(let folder):
            if let resolved = Self.resolveCloudSaveFolder(
                folder,
                prefix: prefix,
                installPath: installURL,
                accountID: accountID
            ) {
                return .resolved(url: resolved, installURL: installURL)
            }
            return .unresolved
        }

        // 2. Fallback when offline info metadata is unavailable: accept installed.save_path
        // only if it belongs to this prefix or this game's install directory.
        var candidate = installedEntry.savePath
        if candidate?.isEmpty != false {
            let probe = try await runCapturingOutput(
                executable: binary,
                arguments: ["-y", "sync-saves", appName, "--accept-path", "--skip-download", "--skip-upload"],
                environment: env
            )
            if probe.exitCode != 0 {
                let detail = Self.summarizeError(stderr: probe.stderr, stdout: probe.stdout)
                throw LegendaryError.commandFailed(code: probe.exitCode, message: detail)
            }
            if probe.stderr.localizedCaseInsensitiveContains("does not support cloud saves") {
                return .unsupported
            }
            candidate = try await listInstalled(environment: env).first(where: { $0.appName == appName })?.savePath
        }

        guard let rawPath = candidate, !rawPath.isEmpty else {
            return .unresolved
        }
        let saveURL = URL(filePath: rawPath)
        if Self.isPath(saveURL, withinOrEqual: prefix) || Self.isPath(saveURL, withinOrEqual: installURL) {
            return .resolved(url: saveURL, installURL: installURL)
        }
        // Reject a stale save_path pointing into a different Wine prefix.
        return .unresolved
    }

    static func resolveCloudSaveFolder(
        _ rawTemplate: String,
        prefix: URL,
        installPath: URL,
        accountID: String?
    ) -> URL? {
        let normalized = rawTemplate.replacingOccurrences(of: "\\", with: "/")
        let userDir = Self.wineUserRoot(in: prefix)
        let shellFolders = Self.parseWineShellFolders(prefix: prefix)

        let localAppData = shellFolders["Local AppData"] ?? userDir.appending(path: "AppData/Local")
        let roamingAppData = shellFolders["AppData"] ?? userDir.appending(path: "AppData/Roaming")
        let localLow = shellFolders["{A520A1A4-1780-4FF6-BD18-167343C5AF16}"] ?? userDir.appending(path: "AppData/LocalLow")
        let documents = shellFolders["Personal"] ?? userDir.appending(path: "Documents")
        let savedGames = shellFolders["{4C5C32FF-BB9D-43B0-B5B4-2D72E54EAAA4}"] ?? userDir.appending(path: "Saved Games")

        let vars: [String: String] = [
            "{installdir}": installPath.plainPath,
            // `acct-` marks an ID made up from the display name, which is not the player's Epic ID.
            "{epicid}": accountID.flatMap { $0.hasPrefix("acct-") ? nil : $0 } ?? "",
            "{appdata}": localAppData.plainPath,
            "{roaming}": roamingAppData.plainPath,
            "{locallow}": localLow.plainPath,
            "{userdir}": documents.plainPath,
            "{userprofile}": userDir.plainPath,
            "{usersavedgames}": savedGames.plainPath,
        ]

        var components: [String] = []
        for part in normalized.split(separator: "/", omittingEmptySubsequences: true) {
            let token = String(part)
            let lower = token.lowercased()
            if let replacement = vars[lower] {
                if replacement.isEmpty { return nil }
                components.append(replacement)
            } else {
                components.append(token)
            }
        }
        let joined = components.joined(separator: "/")
        if joined.isEmpty || joined.contains("{") || joined.contains("%") {
            return nil
        }
        return existingCaseVariant(of: URL(filePath: joined).standardizedFileURL)
    }

    /// Wine ignores case, so on a case-sensitive volume the folder a game made may be spelled differently.
    private static func existingCaseVariant(of url: URL) -> URL {
        let fm = FileManager.default
        var result = URL(filePath: "/")
        for part in url.pathComponents.dropFirst() {
            let exact = result.appending(path: part)
            if !fm.fileExists(atPath: exact.plainPath),
               let match = (try? fm.contentsOfDirectory(atPath: result.plainPath))?
                   .first(where: { $0.caseInsensitiveCompare(part) == .orderedSame }) {
                result = result.appending(path: match)
            } else {
                result = exact
            }
        }
        return result
    }

    // MARK: - Saves kept in the game's own folder

    /// The file patterns Epic lists as a game's saves, or nil when it lists none.
    private static func cloudIncludeFilter(appName: String, config: URL) -> [String]? {
        struct Game: Decodable {
            struct Metadata: Decodable {
                struct Attribute: Decodable { let value: String? }
                let customAttributes: [String: Attribute]?
            }
            let metadata: Metadata?
        }
        guard let data = try? Data(contentsOf: config.appending(path: "metadata/\(appName).json")),
              let value = try? JSONDecoder().decode(Game.self, from: data)
                  .metadata?.customAttributes?["CloudIncludeList"]?.value,
              !value.isEmpty else { return nil }
        return value.components(separatedBy: ",")
    }

    /// Legendary's own matching (`_filename_matches`), where an empty pattern matches every file.
    static func matchesCloudFilter(_ path: String, _ patterns: [String]) -> Bool {
        patterns.contains { pattern in
            pattern.isEmpty || path.hasSuffix(pattern)
                || (pattern.hasSuffix("/") && path.hasPrefix(pattern))
                || fnmatch(pattern, path, 0) == 0
        }
    }

    /// Before a download Legendary deletes every file in the save folder that the include filter matches,
    /// or all of them without one. When that folder holds the game, the game would go too.
    private static func downloadCouldDeleteGame(saveURL: URL, entry: LegendaryInstalledEntry, include: [String]?) -> Bool {
        let installURL = URL(filePath: entry.installPath)
        let executable = (entry.executable ?? "").replacingOccurrences(of: "\\", with: "/")
        let exeURL = installURL.appending(path: executable)
        guard isPath(installURL, withinOrEqual: saveURL) || isPath(exeURL, withinOrEqual: saveURL) else { return false }
        guard let include, !executable.isEmpty else { return true }
        let root = saveURL.standardizedFileURL.resolvingSymlinksInPath().plainPath
        let exe = exeURL.standardizedFileURL.resolvingSymlinksInPath().plainPath
        return !exe.hasPrefix(root + "/") || matchesCloudFilter(String(exe.dropFirst(root.count + 1)), include)
    }

    /// Uninstalling deletes every file the game shipped, even one the game has since saved over. Copies the
    /// saves in the game's folder first; nil when Epic's data shows none there.
    func backUpSavesInGameFolder(
        appName: String,
        accountID: String?,
        backupRoot: URL = SupportPaths.epicSaveBackups,
        configRoot: URL? = nil
    ) async throws -> URL? {
        let env = ProcessInfo.processInfo.environment
        guard let entry = try await listInstalled().first(where: { $0.appName == appName }) else { return nil }
        let installURL = URL(filePath: entry.installPath)
        let found: URL? = switch await cloudSaveTemplate(appName: appName, env: env) {
        case .none: nil
        case .unknown: entry.savePath.flatMap { $0.isEmpty ? nil : URL(filePath: $0) }
        case .folder(let folder) where folder.lowercased().hasPrefix("{installdir}"):
            Self.resolveCloudSaveFolder(folder, prefix: installURL, installPath: installURL, accountID: accountID)
        case .folder: nil
        }
        let fm = FileManager.default
        guard let saveURL = found?.resolvingSymlinksInPath(), Self.isPath(saveURL, withinOrEqual: installURL),
              fm.fileExists(atPath: saveURL.plainPath) else { return nil }

        let include = Self.cloudIncludeFilter(
            appName: appName, config: configRoot ?? Self.configDirectory(environment: env))
        let backup = backupRoot.appending(
            path: "\(SupportPaths.sanitizedEpicComponent(appName))-uninstall-\(UUID().uuidString)")
        do {
            // The whole folder, unless it holds the game and Epic lists which files are saves.
            guard let include, Self.isPath(installURL, withinOrEqual: saveURL) else {
                try fm.createDirectory(at: backupRoot, withIntermediateDirectories: true)
                try fm.copyItem(at: saveURL, to: backup)
                return backup
            }
            // Legendary's own reading of the patterns, plus the trimmed ones ("*.sav, *.dat").
            let patterns = include + include.map { $0.trimmingCharacters(in: .whitespaces) }
            let saves = try fm.subpathsOfDirectory(atPath: saveURL.plainPath).filter { path in
                var isDir: ObjCBool = false
                return Self.matchesCloudFilter(path, patterns)
                    && fm.fileExists(atPath: saveURL.appending(path: path).plainPath, isDirectory: &isDir) && !isDir.boolValue
            }
            for path in saves {
                let target = backup.appending(path: path)
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: saveURL.appending(path: path), to: target)
            }
            return saves.isEmpty ? nil : backup
        } catch {
            try? fm.removeItem(at: backup)
            AppLog.note("epic: backup before uninstalling \(appName) failed: \(error.localizedDescription)")
            throw LegendaryError.uninstallBackupFailed(error.localizedDescription)
        }
    }

    // MARK: - Private Legendary config

    private static func configDirectory(environment: [String: String]) -> URL {
        if let custom = environment["LEGENDARY_CONFIG_PATH"], !custom.isEmpty { return URL(filePath: custom) }
        if let xdg = environment["XDG_CONFIG_HOME"], !xdg.isEmpty { return URL(filePath: xdg).appending(path: "legendary") }
        return SupportPaths.home.appending(path: ".config/legendary")
    }

    /// Legendary saves any save path it is given or works out to `installed.json`, which terminal use shares.
    /// Save syncs run on a config folder that links to the real one but has its own copy of that file.
    static func makePrivateConfig(environment: [String: String], configRoot: URL? = nil) throws -> URL {
        let fm = FileManager.default
        let real = configRoot ?? configDirectory(environment: environment)
        let dir = fm.temporaryDirectory.appending(path: "bp-epic-config-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            // The sign-in file is linked with its lock, so a token refresh stays safe next to another Legendary.
            let names = Set(try fm.contentsOfDirectory(atPath: real.plainPath)).union(["user.json", "user.json.lock"])
            for name in names where !name.hasPrefix("installed.json") {
                try fm.createSymbolicLink(at: dir.appending(path: name), withDestinationURL: real.appending(path: name))
            }
            try fm.copyItem(at: real.appending(path: "installed.json"), to: dir.appending(path: "installed.json"))
        } catch {
            try? fm.removeItem(at: dir)
            throw error
        }
        return dir
    }

    static func setSavePath(_ path: String, forAppName appName: String, inConfig dir: URL) throws {
        let file = dir.appending(path: "installed.json")
        guard var registry = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any],
              var entry = registry[appName] as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        entry["save_path"] = path
        registry[appName] = entry
        try JSONSerialization.data(withJSONObject: registry).write(to: file, options: .atomic)
    }

    private static func wineUserRoot(in prefix: URL) -> URL {
        let usersDir = prefix.appending(path: "drive_c/users")
        if let entries = try? FileManager.default.contentsOfDirectory(
            at: usersDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for dir in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let name = dir.lastPathComponent
                if name.caseInsensitiveCompare("Public") == .orderedSame { continue }
                if (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    return dir
                }
            }
        }
        return usersDir.appending(path: "crossover")
    }

    private static func parseWineShellFolders(prefix: URL) -> [String: URL] {
        let userReg = prefix.appending(path: "user.reg")
        guard let content = try? String(contentsOf: userReg, encoding: .utf8) else { return [:] }
        var inSection = false
        var result: [String: URL] = [:]
        for rawLine in content.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                inSection = line.localizedCaseInsensitiveContains("Explorer\\\\Shell Folders")
                continue
            }
            guard inSection, line.hasPrefix("\""), let eq = line.range(of: "\"=\"") else { continue }
            let key = String(line[line.index(after: line.startIndex)..<eq.lowerBound])
            let rawVal = String(line[eq.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            let unescaped = rawVal.replacingOccurrences(of: "\\\\", with: "\\")
            if let mapped = Self.windowsPathToUnix(unescaped, prefix: prefix) {
                result[key] = mapped
            }
        }
        return result
    }

    private static func windowsPathToUnix(_ winPath: String, prefix: URL) -> URL? {
        let norm = winPath.replacingOccurrences(of: "\\", with: "/")
        let lower = norm.lowercased()
        if lower.hasPrefix("c:/") {
            let rel = String(norm.dropFirst(3))
            return prefix.appending(path: "drive_c").appending(path: rel)
        }
        if lower.hasPrefix("z:/") {
            return URL(filePath: "/" + String(norm.dropFirst(3)))
        }
        return nil
    }

    @discardableResult
    func syncSaves(
        appName: String,
        prefix: URL,
        accountID: String? = nil,
        runnerRoot: URL? = nil,
        mode: SaveSyncMode = .both,
        backupRoot: URL = SupportPaths.epicSaveBackups,
        recoveryRoot: URL = SupportPaths.epicSaveRecovery,
        configRoot: URL? = nil
    ) async throws -> SaveSyncResult {
        // Syncing now would back up or upload the damaged saves in place of the recorded backup.
        if let pending = Self.pendingRecovery(forAppName: appName, accountID: accountID, recoveryRoot: recoveryRoot) {
            throw LegendaryError.saveRestoreFailed(backupPath: pending.backupPath, detail: pending.detail)
        }

        if let runnerRoot {
            try await ensurePrefixInitialized(runnerRoot: runnerRoot, prefix: prefix)
        } else if !Self.isNonEmptyFile(prefix.appending(path: "system.reg")) {
            return .skippedNeedsEngine
        }

        var env = ProcessInfo.processInfo.environment
        env["WINEPREFIX"] = prefix.path(percentEncoded: false)

        guard let installedEntry = try await listInstalled().first(where: { $0.appName == appName }) else {
            return .skippedUnresolvedPath
        }

        let config = try Self.makePrivateConfig(environment: env, configRoot: configRoot)
        defer { try? FileManager.default.removeItem(at: config) }
        env["LEGENDARY_CONFIG_PATH"] = config.plainPath

        let bound = try await resolveBoundSavePath(
            appName: appName,
            prefix: prefix,
            accountID: accountID,
            installedEntry: installedEntry,
            env: env
        )

        let saveURL: URL
        let installURL: URL
        switch bound {
        case .unsupported:
            return .skippedUnsupported
        case .unresolved:
            return .skippedUnresolvedPath
        case .resolved(let url, let install):
            saveURL = url
            installURL = install
        }
        if Self.downloadCouldDeleteGame(
            saveURL: saveURL,
            entry: installedEntry,
            include: Self.cloudIncludeFilter(appName: appName, config: config)
        ) {
            AppLog.note("epic: not syncing \(appName): its save folder holds the game and no filter protects it")
            return .skippedUnsafeFolder
        }
        try Self.setSavePath(saveURL.plainPath, forAppName: appName, inConfig: config)

        let fm = FileManager.default
        if mode == .uploadOnly {
            let output = try await runCapturingOutput(
                executable: binary,
                arguments: ["-y", "sync-saves", appName, "--accept-path", "--skip-download"],
                environment: env
            )
            if output.exitCode != 0 || Self.syncDownloadIncomplete(stderr: output.stderr) {
                let detail = Self.summarizeError(stderr: output.stderr, stdout: output.stdout)
                AppLog.note("epic: save upload failed for \(appName) (\(output.exitCode)): \(detail)")
                throw LegendaryError.commandFailed(code: output.exitCode == 0 ? 1 : output.exitCode, message: detail)
            }
            return .synced
        }

        // Snapshot local saves BEFORE any download-capable sync.
        // Resolve symlinks first so a symlinked save folder has its target contents backed up
        // rather than only backing up the symlink itself.
        let isSymlink = (try? saveURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
        let resolvedSaveURL = saveURL.resolvingSymlinksInPath()
        var backupURL: URL?
        var preSyncEntries: Set<String> = []
        let sharesGameFolder = Self.isPath(installURL, withinOrEqual: resolvedSaveURL)
            || Self.isPath(resolvedSaveURL, withinOrEqual: installURL)
        let saveFolderIsNew = !isSymlink && !fm.fileExists(atPath: resolvedSaveURL.plainPath)

        var isDir: ObjCBool = false
        if fm.fileExists(atPath: resolvedSaveURL.path(percentEncoded: false), isDirectory: &isDir), isDir.boolValue {
            let snapshot = backupRoot.appending(path: "\(SupportPaths.sanitizedEpicComponent(appName))-\(UUID().uuidString)")
            preSyncEntries = Self.relativeEntries(under: resolvedSaveURL)
            // The record goes to disk before Legendary can touch the saves, so a crash, or a rollback
            // that fails on a full disk, still leaves Play blocked with the backup's path.
            do {
                try fm.createDirectory(at: backupRoot, withIntermediateDirectories: true)
                try fm.copyItem(at: resolvedSaveURL, to: snapshot)
                try Self.recordPendingRecovery(SaveRecoveryRecord(
                    appName: appName,
                    accountID: accountID,
                    savePath: resolvedSaveURL.plainPath,
                    backupPath: snapshot.plainPath,
                    detail: "sync did not finish"
                ), recoveryRoot: recoveryRoot)
            } catch {
                try? fm.removeItem(at: snapshot)
                AppLog.note("epic: save backup failed for \(appName): \(error.localizedDescription)")
                throw LegendaryError.saveBackupFailed(error.localizedDescription)
            }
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
                    try Self.restoreSaveSnapshot(
                        backup: snapshot,
                        destination: resolvedSaveURL,
                        preserveDirectoryInPlace: isSymlink || sharesGameFolder,
                        preSyncEntries: preSyncEntries
                    )
                    Self.clearPendingRecovery(forAppName: appName, accountID: accountID, recoveryRoot: recoveryRoot)
                    AppLog.note("epic: restored local saves for \(appName) at \(resolvedSaveURL.plainPath)")
                } catch {
                    let record = SaveRecoveryRecord(
                        appName: appName,
                        accountID: accountID,
                        savePath: resolvedSaveURL.plainPath,
                        backupPath: snapshot.plainPath,
                        detail: error.localizedDescription
                    )
                    // The record written before the sync already names this backup; this only adds the reason.
                    try? Self.recordPendingRecovery(record, recoveryRoot: recoveryRoot)
                    AppLog.note("epic: failed to restore local saves for \(appName); backup kept at \(snapshot.plainPath): \(error.localizedDescription)")
                    throw LegendaryError.saveRestoreFailed(backupPath: snapshot.plainPath, detail: error.localizedDescription)
                }
                throw LegendaryError.saveSyncIncomplete(detail)
            }
            // Nothing was here before, so whatever is here now is a partial download.
            if saveFolderIsNew { try? fm.removeItem(at: resolvedSaveURL) }
            if output.exitCode != 0 {
                throw LegendaryError.commandFailed(code: output.exitCode, message: detail)
            }
            throw LegendaryError.saveSyncIncomplete(detail)
        }

        if let snapshot = backupURL {
            if sharesGameFolder {
                do {
                    try Self.putBackMissing(preSyncEntries, from: snapshot, to: resolvedSaveURL)
                } catch {
                    // The recovery record stays and names the backup.
                    AppLog.note("epic: could not put game files back for \(appName): \(error.localizedDescription)")
                    throw LegendaryError.saveRestoreFailed(
                        backupPath: snapshot.plainPath, detail: error.localizedDescription)
                }
            }
            Self.clearPendingRecovery(forAppName: appName, accountID: accountID, recoveryRoot: recoveryRoot)
            try? fm.removeItem(at: snapshot)
        }
        return .synced
    }

    private static func isPath(_ candidate: URL, withinOrEqual root: URL) -> Bool {
        let rootStd = root.standardizedFileURL.resolvingSymlinksInPath().plainPath
        let resolvedStd = candidate.standardizedFileURL.resolvingSymlinksInPath().plainPath
        if resolvedStd == rootStd || resolvedStd.hasPrefix(rootStd + "/") {
            return true
        }
        // Also check the link's own location (resolving only its parent path, not the leaf symlink)
        // so a user's symlinked save folder inside the prefix is recognized as belonging to it.
        let parentStd = candidate.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
        let linkStd = parentStd.appending(path: candidate.lastPathComponent).plainPath
        return linkStd == rootStd || linkStd.hasPrefix(rootStd + "/")
    }

    private static func relativeEntries(under root: URL) -> Set<String> {
        let fm = FileManager.default
        let rootPath = root.standardizedFileURL.resolvingSymlinksInPath().plainPath
        guard let enumerator = fm.enumerator(
            at: root.standardizedFileURL.resolvingSymlinksInPath(),
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        ) else {
            return []
        }
        var entries = Set<String>()
        for case let item as URL in enumerator {
            let itemPath = item.standardizedFileURL.plainPath
            if itemPath.hasPrefix(rootPath + "/") {
                entries.insert(String(itemPath.dropFirst(rootPath.count + 1)))
            }
        }
        return entries
    }

    /// Legendary deletes every file the save filter matches before a download, and the filter can match
    /// the game's own files, which the cloud copy doesn't have.
    private static func putBackMissing(_ entries: Set<String>, from backup: URL, to folder: URL) throws {
        let fm = FileManager.default
        // Sorted, a folder comes before what is in it.
        for entry in entries.sorted() {
            let target = folder.appending(path: entry)
            // Not fileExists, which follows links.
            guard (try? fm.attributesOfItem(atPath: target.plainPath)) == nil else { continue }
            try fm.copyItem(at: backup.appending(path: entry), to: target)
        }
    }

    static func restoreSaveSnapshot(
        backup: URL,
        destination: URL,
        preserveDirectoryInPlace: Bool,
        preSyncEntries: Set<String>
    ) throws {
        let fm = FileManager.default
        if preserveDirectoryInPlace {
            try fm.createDirectory(at: destination, withIntermediateDirectories: true)
            let destRoot = destination.standardizedFileURL.resolvingSymlinksInPath().plainPath

            // 1. Remove any newly created partial cloud files/directories not present before sync.
            if let postEnumerator = fm.enumerator(
                at: destination.standardizedFileURL.resolvingSymlinksInPath(),
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: []
            ) {
                var newFiles: [URL] = []
                var newDirs: [URL] = []
                for case let item as URL in postEnumerator {
                    let itemPath = item.standardizedFileURL.plainPath
                    guard itemPath.hasPrefix(destRoot + "/") else { continue }
                    let rel = String(itemPath.dropFirst(destRoot.count + 1))
                    if !preSyncEntries.contains(rel) {
                        let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                        if vals?.isDirectory == true && vals?.isSymbolicLink != true {
                            newDirs.append(item)
                        } else {
                            newFiles.append(item)
                        }
                    }
                }
                for file in newFiles {
                    try fm.removeItem(at: file)
                }
                for dir in newDirs.sorted(by: { $0.pathComponents.count > $1.pathComponents.count }) {
                    let contents = (try? fm.contentsOfDirectory(atPath: dir.plainPath)) ?? []
                    if contents.isEmpty {
                        try? fm.removeItem(at: dir)
                    }
                }
            }

            // 2. Restore every file and symlink from the pre-sync backup snapshot.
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

    /// Returns the game's exit code. Throws only when the game never started.
    func launch(
        appName: String,
        runnerRoot: URL,
        prefix: URL,
        backend: EpicBackend,
        retinaMode: Bool = true,
        overlayShim: URL? = nil,
        wrapper: URL? = nil
    ) async throws -> Int32 {
        let script = try wrapper ?? Self.ensureStandaloneRunner()
        let scriptPath = script.path(percentEncoded: false)
        let quotedScript = "'" + scriptPath.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let statusFile = FileManager.default.temporaryDirectory
            .appending(path: "bp-epic-runner-\(UUID().uuidString).status")
        defer { try? FileManager.default.removeItem(at: statusFile) }

        var env = ProcessInfo.processInfo.environment
        env["BRIDGEPLAY_RUNNER_ROOT"] = runnerRoot.path(percentEncoded: false)
        env["BRIDGEPLAY_PREFIX"] = prefix.path(percentEncoded: false)
        env["BRIDGEPLAY_BACKEND"] = backend.rawValue
        env["BRIDGEPLAY_RETINA"] = retinaMode ? "1" : "0"
        env["BRIDGEPLAY_STATUS_FILE"] = statusFile.path(percentEncoded: false)
        if let overlayShim, FileManager.default.fileExists(atPath: overlayShim.path(percentEncoded: false)) {
            env["BRIDGEPLAY_OVERLAY_SHIM"] = overlayShim.path(percentEncoded: false)
        }

        let output = try await runCapturingOutput(
            executable: binary,
            arguments: ["launch", appName, "--no-wine", "--wrapper", quotedScript],
            environment: env
        )

        // Legendary launches the wrapper via Popen and returns 0 even when the wrapper fails,
        // so the wrapper's status file says whether the game started and how it exited.
        guard let statusText = try? String(contentsOf: statusFile, encoding: .utf8) else {
            let detail = Self.summarizeError(stderr: output.stderr, stdout: output.stdout)
            AppLog.note("epic: launch \(appName) did not produce runner status (\(output.exitCode)): \(detail)")
            if output.exitCode != 0 {
                throw LegendaryError.commandFailed(code: output.exitCode, message: detail)
            }
            throw LegendaryError.runnerFailed(code: 1, message: detail)
        }
        var started = false
        var exitCode: Int32 = 1
        var errorMsg = ""
        for line in statusText.split(whereSeparator: \.isNewline) {
            if let val = line.split(separator: "=", maxSplits: 1).last {
                if line.hasPrefix("started=") { started = (val == "1") }
                else if line.hasPrefix("exit_code=") { exitCode = Int32(val) ?? 1 }
                else if line.hasPrefix("error=") { errorMsg = String(val) }
            }
        }
        guard started else {
            let detail = errorMsg.isEmpty
                ? Self.summarizeError(stderr: output.stderr, stdout: output.stdout)
                : errorMsg
            AppLog.note("epic: standalone-run failed for \(appName) (rc=\(exitCode)): \(detail)")
            throw LegendaryError.runnerFailed(code: exitCode, message: detail)
        }
        if exitCode != 0 {
            AppLog.note("epic: \(appName) exited with status \(exitCode)")
        }
        return exitCode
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
            let devNull = FileHandle(forReadingAtPath: "/dev/null")
            proc.standardInput = devNull

            let stdout = Pipe()
            let stderr = Pipe()
            proc.standardOutput = stdout
            proc.standardError = stderr

            // `waitUntilExit` can miss the exit when several processes run at once, and then never returns.
            let exited = DispatchGroup()
            exited.enter()
            proc.terminationHandler = { _ in exited.leave() }

            do {
                try proc.run()
                try? devNull?.close()
            } catch {
                try? devNull?.close()
                exited.leave()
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

                exited.wait()
                group.wait()

                let outText = String(decoding: outBox.get(), as: UTF8.self)
                let errText = String(decoding: errBox.get(), as: UTF8.self)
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
                let devNull = FileHandle(forReadingAtPath: "/dev/null")
                proc.standardInput = devNull

                let stdout = Pipe()
                let stderr = Pipe()
                proc.standardOutput = stdout
                proc.standardError = stderr

                stdout.fileHandleForReading.readabilityHandler = { handle in
                    _ = handle.availableData
                }

                let lineBuffer = LockedLineBuffer()
                let lastError = LockedString()
                stderr.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    guard !data.isEmpty else { return }
                    for line in lineBuffer.appendAndDrainCompleteLines(data) {
                        lastError.set(line)
                        onStderrLine(line)
                    }
                }

                proc.terminationHandler = { process in
                    stdout.fileHandleForReading.readabilityHandler = nil
                    stderr.fileHandleForReading.readabilityHandler = nil
                    let trailing = stderr.fileHandleForReading.readDataToEndOfFile()
                    for line in lineBuffer.finish(with: trailing) {
                        lastError.set(line)
                        onStderrLine(line)
                    }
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
                        try? devNull?.close()
                        holder.terminateIfCancelled()
                    } catch {
                        try? devNull?.close()
                        stdout.fileHandleForReading.readabilityHandler = nil
                        stderr.fileHandleForReading.readabilityHandler = nil
                        _ = holder.markExited()
                        continuation.resume(throwing: error)
                    }
                } else {
                    try? devNull?.close()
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

private final class LockedStringList: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []

    func append(_ line: String) {
        lock.lock()
        values.append(line)
        lock.unlock()
    }

    func all() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}

private final class LockedLineBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()

    func appendAndDrainCompleteLines(_ chunk: Data) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        buffer.append(chunk)
        return drainLocked(flushRemainder: false)
    }

    func finish(with trailing: Data) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        if !trailing.isEmpty {
            buffer.append(trailing)
        }
        return drainLocked(flushRemainder: true)
    }

    private func drainLocked(flushRemainder: Bool) -> [String] {
        var lines: [String] = []
        var start = buffer.startIndex
        var idx = start
        while idx < buffer.endIndex {
            let byte = buffer[idx]
            if byte == 0x0A || byte == 0x0D { // \n or \r
                if idx > start {
                    let slice = Data(buffer[start..<idx])
                    let decoded = String(decoding: slice, as: UTF8.self).trimmingCharacters(in: .whitespaces)
                    if !decoded.isEmpty {
                        lines.append(decoded)
                    }
                }
                idx = buffer.index(after: idx)
                start = idx
            } else {
                idx = buffer.index(after: idx)
            }
        }
        if start > buffer.startIndex {
            buffer.removeSubrange(buffer.startIndex..<start)
        }
        if flushRemainder && !buffer.isEmpty {
            let decoded = String(decoding: buffer, as: UTF8.self).trimmingCharacters(in: .whitespaces)
            buffer.removeAll(keepingCapacity: false)
            if !decoded.isEmpty {
                lines.append(decoded)
            }
        }
        return lines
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
