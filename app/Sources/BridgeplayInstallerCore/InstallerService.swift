import Darwin
import Foundation

public enum InstallationState: Sendable, Equatable {
    case notInstalled
    case updateAvailable(currentBuild: Int, currentVersion: String, release: InstallerRelease)
    case upToDate(build: Int, version: String)

    public var isCurrent: Bool {
        if case .upToDate = self { return true }
        return false
    }

    public var installedVersion: String? {
        switch self {
        case .notInstalled: nil
        case .updateAvailable(_, let version, _), .upToDate(_, let version): version
        }
    }
}

/// Detects and safely replaces the Bridgeplay app bundle. Game setup stays in the app.
public struct InstallerService: Sendable {
    public static let bundleIdentifier = "com.bridgeplay.Bridgeplay"
    public static let applicationName = "Bridgeplay.app"

    // Keep in sync with Install.command's release signer requirement.
    static let releaseSigningRequirement = #"=identifier "com.bridgeplay.Bridgeplay" and (anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = "AF38EA29BA" or certificate leaf = H"63cd686b8e4c1123ef885e90e1127fefd5bd42b1")"#

    public let destination: URL
    private let recoveryRequirement: String?
    private let ensureAppIsClosed: @Sendable () throws -> Void

    public init(destination: URL = URL(fileURLWithPath: "/Applications/Bridgeplay.app", isDirectory: true)) {
        self.init(destination: destination, ensureAppIsClosed: { try Self.requireAppIsClosed() })
    }

    init(
        destination: URL,
        recoveryRequirement: String? = InstallerService.releaseSigningRequirement,
        ensureAppIsClosed: @escaping @Sendable () throws -> Void
    ) {
        self.destination = destination
        self.recoveryRequirement = recoveryRequirement
        self.ensureAppIsClosed = ensureAppIsClosed
    }

    public func state(for release: InstallerRelease) throws -> InstallationState {
        try recoverIfNeeded()
        try Self.checkSystem(release)
        let target = transactionDestination
        guard try Self.pathExistsWithoutSymlink(target) else { return .notInstalled }
        let current = try Self.readBundle(at: target)
        guard current.identifier == Self.bundleIdentifier else {
            throw InstallerError.otherAppInstalled(current.identifier)
        }
        guard release.build >= current.build else {
            throw InstallerError.downgrade(current: current.build, offered: release.build)
        }
        if release.build == current.build {
            guard release.shortVersion == current.version else {
                throw InstallerError.invalidInstallation("Its version number does not match its build number.")
            }
            return .upToDate(build: current.build, version: current.version)
        }
        return .updateAvailable(
            currentBuild: current.build, currentVersion: current.version, release: release
        )
    }

    /// Restore a verified previous app after an interrupted replacement, without network access.
    public func recoverIfNeeded() throws {
        guard destination.isFileURL, destination.lastPathComponent == Self.applicationName else {
            throw InstallerError.invalidDestination
        }
        let target = transactionDestination
        let parent = target.deletingLastPathComponent()
        guard try !Self.pathExistsWithoutSymlink(target) || !Self.stages(in: parent).isEmpty else { return }
        guard FileManager.default.fileExists(atPath: parent.path) else { return }
        let lock = try InstallLock(parent: parent)
        defer { lock.release() }
        try recoverLocked(target)
    }

    /// Verify, stage and atomically publish a release archive.
    @discardableResult
    public func install(release: InstallerRelease, archive: URL) throws -> URL {
        try Self.checkSystem(release)
        guard archive.isFileURL, destination.isFileURL,
              destination.lastPathComponent == Self.applicationName else {
            throw InstallerError.invalidDestination
        }

        let fm = FileManager.default
        let target = transactionDestination
        let parent = target.deletingLastPathComponent()
        do { try fm.createDirectory(at: parent, withIntermediateDirectories: true) }
        catch { throw InstallerError.writeFailure(error.localizedDescription) }
        guard fm.isWritableFile(atPath: parent.path) else {
            throw InstallerError.writeFailure(CocoaError(.fileWriteNoPermission).localizedDescription)
        }
        let lock = try InstallLock(parent: parent)
        defer { lock.release() }
        try recoverLocked(target)
        try release.verifyArchive(at: archive)

        // Shared shell/native layout: only disposable copies enter .BridgeplayStage-*.
        let stage = parent.appending(path: ".BridgeplayStage-\(UUID().uuidString)")
        let payload = stage.appending(path: "payload")
        let stagedApp = payload.appending(path: Self.applicationName)
        guard mkdir(stage.path, 0o700) == 0 else {
            throw InstallerError.writeFailure(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO).localizedDescription)
        }
        defer { Self.discard(stage) }
        do { try fm.createDirectory(at: payload, withIntermediateDirectories: false) }
        catch { throw InstallerError.writeFailure(error.localizedDescription) }
        try Self.extract(archive, into: payload)
        guard try fm.contentsOfDirectory(atPath: payload.path) == [Self.applicationName] else {
            throw InstallerError.appValidation("The archive does not contain a single Bridgeplay app.")
        }
        try Self.validateBundle(at: stagedApp, expectedBuild: release.build, expectedVersion: release.shortVersion)

        let exists = try Self.pathExistsWithoutSymlink(target)
        if exists {
            let current = try Self.readBundle(at: target)
            guard current.identifier == Self.bundleIdentifier else {
                throw InstallerError.otherAppInstalled(current.identifier)
            }
            guard release.build > current.build else {
                if release.build == current.build { throw InstallerError.alreadyCurrent }
                throw InstallerError.downgrade(current: current.build, offered: release.build)
            }

            // Publish a verified copy of the live app before touching the live name.
            // Unsigned or damaged installs may be updated, but never replace a recovery copy.
            let backup = Self.backupURL(in: parent)
            let identity = try? Self.readBundle(at: backup).identifier
            if let identity, identity != Self.bundleIdentifier {
                throw InstallerError.invalidInstallation("A different app is occupying the saved recovery location.")
            }
            if isRecoveryApp(target) {
                if identity == nil || Self.canDiscardTree(backup) {
                    try saveBackup(of: target, in: stage, at: backup, replacing: identity != nil)
                } else if !isRecoveryApp(backup) {
                    throw InstallerError.replacementFailure("The protected recovery copy could not be verified.")
                }
            }
        }
        try ensureAppIsClosed()
        try Self.publish(stagedApp, at: target, replacing: exists)
        return destination
    }

    private func saveBackup(of target: URL, in stage: URL, at backup: URL, replacing: Bool) throws {
        let copy = stage.appending(path: "backup")
        if clonefile(target.path, copy.path, 0) != 0 {
            try FileManager.default.copyItem(at: target, to: copy)
        }
        guard isRecoveryApp(copy) else {
            throw InstallerError.replacementFailure("The recovery copy could not be verified.")
        }
        var status = stat()
        if !replacing, lstat(backup.path, &status) == 0 {
            let preserved = backup.deletingLastPathComponent().appending(path: ".BridgeplayUnverified-\(UUID().uuidString)")
            try Self.publish(backup, at: preserved, replacing: false)
        }
        try Self.publish(copy, at: backup, replacing: replacing)
    }

    private func recoverLocked(_ target: URL) throws {
        let parent = target.deletingLastPathComponent()
        let backup = Self.backupURL(in: parent)
        if try !Self.pathExistsWithoutSymlink(target) {
            if let recovery = try recoveryCopy(in: parent, backup: backup) {
                try ensureAppIsClosed()
                try Self.publish(recovery, at: target, replacing: false)
            }
        }
        for stage in Self.stages(in: parent) { Self.discard(stage) }
    }

    private func recoveryCopy(in parent: URL, backup: URL) throws -> URL? {
        if isRecoveryApp(backup) { return backup }
        let entries = (try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)) ?? []
        for entry in entries.sorted(by: { $0.path < $1.path }) {
            let name = entry.lastPathComponent
            let legacy = name.hasPrefix(".Bridgeplay.app.install.") && name.count == ".Bridgeplay.app.install.".count + 6
            guard legacy || name.hasPrefix(".Bridgeplay.app.previous-"),
                  (try? Self.pathExistsWithoutSymlink(entry)) == true else { continue }
            let previous = entry.appending(path: "previous")
            if legacy, (try? Self.pathExistsWithoutSymlink(previous)) != true { continue }
            let candidate = legacy ? previous.appending(path: Self.applicationName) : entry
            if isRecoveryApp(candidate) { return candidate }
        }
        var status = stat()
        if lstat(backup.path, &status) == 0 {
            throw InstallerError.invalidInstallation("The saved recovery app could not be verified.")
        }
        return nil
    }

    private func isRecoveryApp(_ url: URL) -> Bool {
        (try? Self.readBundle(at: url))?.identifier == Self.bundleIdentifier &&
            (try? Self.verifyInstalledSignature(at: url, requirement: recoveryRequirement)) != nil
    }

    private static func publish(_ source: URL, at target: URL, replacing: Bool) throws {
        guard renamex_np(source.path, target.path, replacing ? UInt32(RENAME_SWAP) : UInt32(RENAME_EXCL)) == 0 else {
            throw InstallerError.replacementFailure(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO).localizedDescription)
        }
    }

    private static func stages(in parent: URL) -> [URL] {
        let prefix = ".BridgeplayStage-"
        return ((try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix(prefix) && UUID(uuidString: String($0.lastPathComponent.dropFirst(prefix.count))) != nil }
    }

    private static func discard(_ stage: URL) {
        if canDiscardTree(stage) { try? FileManager.default.removeItem(at: stage) }
    }

    private static func canDiscardTree(_ url: URL) -> Bool {
        let fm = FileManager.default
        func writableDirectories(_ directory: URL) -> Bool {
            var status = stat()
            guard lstat(directory.path, &status) == 0,
                  (status.st_mode & S_IFMT) == S_IFDIR, status.st_uid == getuid(),
                  fm.isWritableFile(atPath: directory.path),
                  let children = try? fm.contentsOfDirectory(
                    at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]
                  ) else { return false }
            for child in children {
                guard let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
                if values.isDirectory == true, values.isSymbolicLink != true, !writableDirectories(child) { return false }
            }
            return true
        }
        return writableDirectories(url)
    }

    /// Resolve symlinked ancestors once, while preserving the final path component for lstat.
    /// This avoids operations through aliases such as macOS's /tmp -> /private/tmp.
    private var transactionDestination: URL {
        let normalized = destination.standardizedFileURL
        let parent = normalized.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        return parent.appending(path: normalized.lastPathComponent, directoryHint: .isDirectory)
    }

    private static func checkSystem(_ release: InstallerRelease) throws {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let current = [version.majorVersion, version.minorVersion, version.patchVersion]
            .map(String.init).joined(separator: ".")
        if compareVersions(current, release.minimumOS) == .orderedAscending {
            throw InstallerError.unsupportedSystem(minimum: release.minimumOS)
        }
        #if arch(arm64)
        // Supported hardware for Bridgeplay.
        #else
        throw InstallerError.unsupportedSystem(minimum: "Apple silicon")
        #endif
    }

    private static func readBundle(at url: URL) throws -> BundleInfo {
        guard try pathExistsWithoutSymlink(url) else {
            throw InstallerError.invalidInstallation("The app bundle does not exist.")
        }
        var status = stat()
        guard lstat(url.path, &status) == 0, (status.st_mode & S_IFMT) == S_IFDIR else {
            throw InstallerError.invalidInstallation("The app bundle is not a regular directory.")
        }
        let infoURL = url.appending(path: "Contents/Info.plist")
        let info: [String: Any]
        do {
            let data = try Data(contentsOf: infoURL)
            guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
                throw InstallerError.invalidInstallation("Its Info.plist is malformed.")
            }
            info = plist
        } catch let error as InstallerError {
            throw error
        } catch {
            throw InstallerError.invalidInstallation(error.localizedDescription)
        }
        guard let identifier = info["CFBundleIdentifier"] as? String,
              let version = info["CFBundleShortVersionString"] as? String,
              let buildText = info["CFBundleVersion"] as? String,
              buildText.utf8.allSatisfy({ (48...57).contains($0) }), let build = Int(buildText),
              let executable = info["CFBundleExecutable"] as? String,
              !executable.isEmpty, executable != ".", executable != "..",
              !executable.contains("/"), !executable.contains("\\") else {
            throw InstallerError.invalidInstallation("Its app identity or version is missing.")
        }
        let executableURL = url.appending(path: "Contents/MacOS/\(executable)")
        let executableValues = try? executableURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isExecutableKey])
        guard executableValues?.isRegularFile == true,
              executableValues?.isSymbolicLink != true,
              executableValues?.isExecutable == true else {
            throw InstallerError.invalidInstallation("Its app executable is missing or unsafe.")
        }
        return BundleInfo(identifier: identifier, version: version, build: build)
    }

    private static func validateBundle(at url: URL, expectedBuild: Int, expectedVersion: String) throws {
        let info = try readBundle(at: url)
        guard info.identifier == bundleIdentifier else { throw InstallerError.appValidation("The app has a different bundle identifier.") }
        guard info.build == expectedBuild, info.version == expectedVersion else {
            throw InstallerError.appValidation("The app version does not match the authenticated release information.")
        }
        try verifyInstalledSignature(at: url)
    }

    private static func verifyInstalledSignature(at url: URL, requirement: String? = nil) throws {
        let filter = requirement.map { ["-R", $0] } ?? []
        try run("/usr/bin/codesign", ["--verify", "--strict", "--deep"] + filter + [url.path], failure: InstallerError.appValidation("Its code signature is invalid."))
    }

    private static func pathExistsWithoutSymlink(_ url: URL) throws -> Bool {
        var status = stat()
        if lstat(url.path, &status) != 0 {
            if errno == ENOENT { return false }
            throw InstallerError.invalidDestination
        }
        guard (status.st_mode & S_IFMT) != S_IFLNK else {
            throw InstallerError.invalidDestination
        }
        return true
    }

    private static func backupURL(in parent: URL) -> URL {
        parent.appending(path: ".Bridgeplay.app.previous", directoryHint: .isDirectory)
    }

    private static func extract(_ archive: URL, into directory: URL) throws {
        try run("/usr/bin/ditto", ["-x", "-k", archive.path, directory.path], failure: InstallerError.appValidation("The app archive could not be extracted."))
    }

    private static func requireAppIsClosed() throws {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { throw InstallerError.appIsRunning }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let filled = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard filled > 0 else { throw InstallerError.appIsRunning }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        for pid in pids.prefix(Int(filled)) where pid > 0 {
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { continue }
            let executable = String(cString: path)
            if blocksInstall(executable, arguments: { arguments(of: pid) }) {
                InstallerLog.write("Blocked by running process \(pid): \(executable)")
                throw InstallerError.appIsRunning
            }
        }
    }

    /// The argument Bridgeplay's background check runs with (Settings › Check Steam in the Background).
    public static let backgroundCheckFlag = "--background-check"

    // Sparkle names every app's updater Autoupdate, so only Bridgeplay's own copy counts.
    // The background check is left running: it holds AppInUseLock while it installs into Steam,
    // which the install lock then waits on, and it restarts itself when the app's build changes.
    // Arguments that can't be read (another account's process) still block.
    static func blocksInstall(_ executable: String, arguments: () -> [String]? = { nil }) -> Bool {
        switch (executable as NSString).lastPathComponent {
        case "BridgeplayApp": arguments().map { Array($0.dropFirst()) != [backgroundCheckFlag] } ?? true
        case "Autoupdate": executable.contains("/\(applicationName)/") || executable.contains("/\(bundleIdentifier)/")
        default: false
        }
    }

    // argv of a process from KERN_PROCARGS2: argc, the executable path, padding, then argv.
    static func arguments(of pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        return parseProcessArguments(Array(buffer.prefix(size)))
    }

    static func parseProcessArguments(_ buffer: [UInt8]) -> [String]? {
        let header = MemoryLayout<Int32>.size
        guard buffer.count > header else { return nil }
        let argc = buffer.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        guard argc > 0 else { return nil }
        var index = header
        while index < buffer.count, buffer[index] != 0 { index += 1 }
        while index < buffer.count, buffer[index] == 0 { index += 1 }
        var arguments: [String] = []
        while arguments.count < argc, index < buffer.count {
            let end = buffer[index...].firstIndex(of: 0) ?? buffer.count
            arguments.append(String(decoding: buffer[index..<end], as: UTF8.self))
            index = end + 1
        }
        return arguments.count == argc ? arguments : nil
    }

    private static func run(_ executable: String, _ arguments: [String], failure: InstallerError) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() }
        catch { throw failure }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw failure }
    }

    private struct BundleInfo {
        let identifier: String
        let version: String
        let build: Int
    }
}

/// Taken shared by Bridgeplay's background check for as long as it installs into Steam, so the
/// installer, which takes the same file exclusively, does not replace the app under that install.
public final class AppInUseLock: @unchecked Sendable {
    public enum Outcome: Sendable {
        case held(AppInUseLock)
        /// The installer is replacing the app right now.
        case updating
        /// No lock file could be opened, for instance a folder this account can't write.
        case unavailable
    }

    private let descriptor: Int32

    private init(descriptor: Int32) { self.descriptor = descriptor }

    public static func take(appBundle: URL) -> Outcome {
        let path = appBundle.deletingLastPathComponent().appending(path: InstallLock.name).path
        var fd = open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH)
        if fd < 0, errno == EACCES || errno == EPERM { fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard fd >= 0 else { return .unavailable }
        var status = stat()
        guard fstat(fd, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG, status.st_nlink == 1 else {
            close(fd)
            return .unavailable
        }
        guard flock(fd, LOCK_SH | LOCK_NB) == 0 else {
            let busy = errno == EWOULDBLOCK
            close(fd)
            return busy ? .updating : .unavailable
        }
        return .held(AppInUseLock(descriptor: fd))
    }

    public func release() {
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}

final class InstallLock {
    static let name = ".Bridgeplay.app.install.lock"
    private let descriptor: Int32

    init(parent: URL, name: String = InstallLock.name, wait: Bool = false) throws {
        let path = parent.appending(path: name).path
        var fd = open(path, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH)
        let created = fd >= 0
        if created, fchmod(fd, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH) != 0 {
            close(fd)
            throw InstallerError.installLocked
        }
        if !created, errno == EEXIST {
            // Other macOS accounts can take the exclusive advisory lock through a read-only fd.
            // A brief retry covers the creator's interval between O_EXCL and fchmod(0644).
            for _ in 0..<10 {
                fd = open(path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
                if fd < 0, errno == EACCES || errno == EPERM {
                    fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                }
                if fd >= 0 { break }
                guard errno == EACCES || errno == EPERM else { break }
                usleep(10_000)
            }
        }
        guard fd >= 0 else { throw InstallerError.installLocked }
        var status = stat()
        guard fstat(fd, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG,
              status.st_nlink == 1 else {
            close(fd)
            throw InstallerError.installLocked
        }
        if status.st_uid == geteuid(), fchmod(fd, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH) != 0 {
            close(fd)
            throw InstallerError.installLocked
        }
        guard flock(fd, wait ? LOCK_EX : LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw InstallerError.installLocked
        }
        descriptor = fd
    }

    func release() {
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}
