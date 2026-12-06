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

    public let destination: URL
    static let releaseSigningRequirement = #"=identifier "com.bridgeplay.Bridgeplay" and (anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = "AF38EA29BA" or certificate leaf = H"63cd686b8e4c1123ef885e90e1127fefd5bd42b1")"#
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
        let backup = Self.backupURL(in: parent)
        let swap = Self.swapURL(in: parent)
        let stage = Self.stageURL(in: parent)
        let live = try Self.pathExistsWithoutSymlink(target)
        guard try Self.pathExistsWithoutSymlink(swap) || Self.pathExistsWithoutSymlink(stage) ||
                  (!live && (Self.pathExistsWithoutSymlink(backup) ||
                             Self.pathExistsWithoutSymlink(Self.shellPayloadURL(in: parent)))) else { return }

        let lock = try InstallLock(parent: parent)
        defer { lock.release() }
        if try !Self.pathExistsWithoutSymlink(target) { try ensureAppIsClosed() }
        try recoverLocked(target: target, backup: backup, swap: swap)
        try Self.clearSwap(stage)
    }

    private func recoverLocked(target: URL, backup: URL, swap: URL) throws {
        let hasSwap = try Self.pathExistsWithoutSymlink(swap)
        let retired = swap.appending(path: "previous")
        let hadBackup = try Self.pathExistsWithoutSymlink(backup)
        let hadLive = try Self.pathExistsWithoutSymlink(target)

        func restore(_ source: URL, to destination: URL) throws {
            let previous = try Self.readBundle(at: source)
            guard previous.identifier == Self.bundleIdentifier else {
                throw InstallerError.invalidInstallation("The saved recovery app has a different bundle identifier.")
            }
            try Self.verifyInstalledSignature(at: source, requirement: recoveryRequirement)
            do { try Self.renameExclusive(source, to: destination) }
            catch { throw InstallerError.replacementFailure("The saved copy could not be restored. \(error.localizedDescription)") }
        }

        let incoming = swap.appending(path: "payload/\(Self.applicationName)")
        let replaced = swap.appending(path: "replaced")
        let shellSwap = Self.shellSwapURL(in: target.deletingLastPathComponent())
        if !hadLive, hasSwap, try Self.pathExistsWithoutSymlink(replaced), try Self.pathExistsWithoutSymlink(incoming) {
            // Two-rename replacement of an unverified app stopped in between: finish it, or put the old app back.
            do { try restore(incoming, to: target) } catch { try Self.renameExclusive(replaced, to: target) }
        }
        // The shell installer stopped mid-publication. Its staged update, then the app it moved
        // aside, are newer than the backup. A copy that fails verification stays where it is.
        for copy in [shellSwap.appending(path: "payload"), shellSwap.appending(path: "previous")] {
            if try !Self.pathExistsWithoutSymlink(target), try Self.pathExistsWithoutSymlink(copy) {
                try? restore(copy, to: target)
            }
        }
        // Nothing verified yet: the app the shell moved aside was live before, so it goes back, as in the shell.
        let shellPrevious = shellSwap.appending(path: "previous")
        func restoreShellPrevious() throws {
            if try !Self.pathExistsWithoutSymlink(target), try Self.pathExistsWithoutSymlink(shellPrevious),
               (try? Self.readBundle(at: shellPrevious))?.identifier == Self.bundleIdentifier {
                try Self.renameExclusive(shellPrevious, to: target)
            }
        }
        if !hadLive, hadBackup, try !Self.pathExistsWithoutSymlink(target) {
            do { try restore(backup, to: target) } catch InstallerError.appValidation(_) {
                try restoreShellPrevious()
                if try !Self.pathExistsWithoutSymlink(target) {
                    // Older installers kept any valid build here, ad hoc ones too. Keep it, outside recovery.
                    try Self.renameExclusive(backup, to: target.deletingLastPathComponent()
                        .appending(path: ".Bridgeplay.app.previous-\(UUID().uuidString)"))
                }
            }
        }
        try restoreShellPrevious()
        if hasSwap, try Self.pathExistsWithoutSymlink(retired) {
            if try !Self.pathExistsWithoutSymlink(target) {
                try restore(retired, to: target)
            } else if try !Self.pathExistsWithoutSymlink(backup) {
                try restore(retired, to: backup)
            } else if !Self.canDiscardTree(retired) {
                // Keep a protected older backup intact, outside the recovered transaction.
                let preserved = backup.deletingLastPathComponent()
                    .appending(path: ".Bridgeplay.app.previous-\(UUID().uuidString)")
                try Self.renameExclusive(retired, to: preserved)
            }
        }
        if hasSwap {
            if try !Self.pathExistsWithoutSymlink(target), try Self.pathExistsWithoutSymlink(incoming) {
                try restore(incoming, to: target)
            }
            try Self.clearSwap(swap)
        }
        // The live app is settled, so the shell's interrupted transaction is spent.
        if try Self.pathExistsWithoutSymlink(target), try Self.pathExistsWithoutSymlink(shellSwap) {
            try Self.clearSwap(shellSwap)
        }
    }

    /// Verify, stage and install a release archive. The prior app is restored if replacement fails.
    @discardableResult
    public func install(release: InstallerRelease, archive: URL) throws -> URL {
        try Self.checkSystem(release)
        guard archive.isFileURL, destination.isFileURL,
              destination.lastPathComponent == Self.applicationName else {
            throw InstallerError.invalidDestination
        }
        try release.verifyArchive(at: archive)

        let fileManager = FileManager.default
        let target = transactionDestination
        let parent = target.deletingLastPathComponent()
        let stage = Self.stageURL(in: parent)
        let payload = stage.appending(path: "payload", directoryHint: .isDirectory)
        let stagedApp = payload.appending(path: Self.applicationName, directoryHint: .isDirectory)
        let backup = Self.backupURL(in: parent)
        let swap = Self.swapURL(in: parent)

        do {
            try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
        } catch {
            throw InstallerError.writeFailure(error.localizedDescription)
        }
        guard fileManager.isWritableFile(atPath: parent.path) else {
            throw InstallerError.writeFailure("The Applications folder is not writable.")
        }
        let lock = try InstallLock(parent: parent)
        defer { lock.release() }
        if try !Self.pathExistsWithoutSymlink(target),
           try Self.pathExistsWithoutSymlink(backup) || Self.pathExistsWithoutSymlink(swap) ||
               Self.pathExistsWithoutSymlink(Self.shellPayloadURL(in: parent)) {
            try ensureAppIsClosed()
        }
        try recoverLocked(target: target, backup: backup, swap: swap)
        try Self.clearSwap(stage)

        do {
            try fileManager.createDirectory(at: stage, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
            try fileManager.createDirectory(at: payload, withIntermediateDirectories: false)
        } catch {
            throw InstallerError.writeFailure(error.localizedDescription)
        }

        defer { if Self.canDiscardTree(stage) { try? fileManager.removeItem(at: stage) } }
        try Self.run("/usr/bin/ditto", ["-x", "-k", archive.path, payload.path], input: lock.workerInput,
                     failure: InstallerError.appValidation("The app archive could not be extracted."))
        let entries = try fileManager.contentsOfDirectory(atPath: payload.path)
        guard entries == [Self.applicationName] else { throw InstallerError.appValidation("The archive does not contain a single Bridgeplay app.") }
        try Self.validateBundle(at: stagedApp, expectedBuild: release.build, expectedVersion: release.shortVersion)

        try ensureAppIsClosed()
        let destinationExists = try Self.pathExistsWithoutSymlink(target)
        var backupExists = try Self.pathExistsWithoutSymlink(backup)

        if destinationExists {
            let current = try Self.readBundle(at: target)
            guard current.identifier == Self.bundleIdentifier else {
                throw InstallerError.otherAppInstalled(current.identifier)
            }
            guard release.build > current.build else {
                if release.build == current.build { throw InstallerError.alreadyCurrent }
                throw InstallerError.downgrade(current: current.build, offered: release.build)
            }
        }

        if backupExists {
            let previous = try Self.readBundle(at: backup)
            guard previous.identifier == Self.bundleIdentifier else {
                throw InstallerError.invalidInstallation("A different app is occupying the saved recovery location.")
            }
            if (try? Self.verifyInstalledSignature(at: backup, requirement: recoveryRequirement)) == nil {
                // Older installers kept any valid build here, ad hoc ones too. Keep it, outside recovery.
                try Self.renameExclusive(backup, to: parent.appending(path: ".Bridgeplay.app.previous-\(UUID().uuidString)"))
                backupExists = false
            }
        }

        do {
            // Extraction has exited. Retry can now reclaim this stage while holding the lock.
            try Self.renameExclusive(stage, to: swap)
            let incoming = swap.appending(path: "payload/\(Self.applicationName)")
            if destinationExists, (try? Self.verifyInstalledSignature(at: target, requirement: recoveryRequirement)) == nil {
                // An unverified app cannot be the only rollback copy during a two-step rename.
                if renamex_np(incoming.path, target.path, UInt32(RENAME_SWAP)) != 0 {
                    guard errno == ENOTSUP else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    // No atomic exchange on this volume (HFS+). Recovery finishes from `replaced`.
                    try Self.renameExclusive(target, to: swap.appending(path: "replaced"))
                    try Self.renameExclusive(incoming, to: target)
                }
            } else {
                if backupExists { try Self.renameExclusive(backup, to: swap.appending(path: "previous")) }
                if destinationExists { try Self.renameExclusive(target, to: backup) }
                try Self.renameExclusive(incoming, to: target)
            }
        } catch {
            let failure = error.localizedDescription
            do { try recoverLocked(target: target, backup: backup, swap: swap) }
            catch { throw InstallerError.replacementFailure("\(failure) \(error.localizedDescription)") }
            throw InstallerError.replacementFailure(failure)
        }

        try recoverLocked(target: target, backup: backup, swap: swap)
        // Keep one verified previous app for recovery if the next launch fails.
        return destination
    }

    static func renameExclusive(_ source: URL, to target: URL) throws {
        guard renamex_np(source.path, target.path, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    static func clearSwap(_ url: URL) throws {
        guard try pathExistsWithoutSymlink(url) else { return }
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
            throw InstallerError.invalidDestination
        }
        if canDiscardTree(url) {
            try FileManager.default.removeItem(at: url)
        } else {
            let preserved = url.deletingLastPathComponent().appending(path: "\(url.lastPathComponent)-\(UUID().uuidString)")
            try renameExclusive(url, to: preserved)
        }
    }

    private static func swapURL(in parent: URL) -> URL {
        parent.appending(path: ".Bridgeplay.app.native-swap-\(geteuid())")
    }

    private static func shellSwapURL(in parent: URL) -> URL {
        parent.appending(path: ".Bridgeplay.app.shell-swap-\(geteuid())")
    }

    private static func shellPayloadURL(in parent: URL) -> URL {
        shellSwapURL(in: parent).appending(path: "payload")
    }

    private static func stageURL(in parent: URL) -> URL {
        parent.appending(path: ".BridgeplayInstaller-\(geteuid())")
    }

    static func canDiscardTree(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_uid == geteuid() else { return false }
        guard (info.st_mode & S_IFMT) == S_IFDIR else { return true }
        let fm = FileManager.default
        guard fm.isWritableFile(atPath: url.path),
              let children = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) else { return false }
        return children.allSatisfy(canDiscardTree)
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
        var arguments = ["--verify", "--strict", "--deep"]
        if let requirement { arguments += ["-R", requirement] }
        try run("/usr/bin/codesign", arguments + [url.path], failure: InstallerError.appValidation("Its code signature is invalid."))
    }

    static func pathExistsWithoutSymlink(_ url: URL) throws -> Bool {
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

    private static func run(_ executable: String, _ arguments: [String], input: FileHandle = .nullDevice,
                            failure: InstallerError) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = input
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

    // ditto reads named files. It inherits the lock as stdin until it exits, even if we die.
    var workerInput: FileHandle { FileHandle(fileDescriptor: descriptor, closeOnDealloc: false) }

    func release() {
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}
