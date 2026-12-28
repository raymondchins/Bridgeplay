// Clones CrossOver's Wine runtime into ~/Library/Application Support/bridgeplay/runners

import Darwin
import Foundation

enum RunnerInstaller {

    static let step = String(localized: "Copy CrossOver's engine")

    static func supportedBuild(for install: CrossOverInstall) throws -> RunnerBuild {
        guard case .supported(let build) = install.support else {
            throw StepFailure(
                step: step,
                detail: String(localized: "\(install.name) is not a supported build. Supported: \(SupportedRunners.versionList).")
            )
        }
        return build
    }

    static func clone(
        from install: CrossOverInstall,
        replacingExisting: Bool = false,
        runners: URL = SupportPaths.runners,
        prepareStaged: (URL) throws -> Void = { _ in },
        running: (URL) -> Bool = { RunnerInstaller.isRunning(from: $0) }
    ) throws -> RunnerBuild {
        let build = try supportedBuild(for: install)
        let fm = FileManager.default
        let target = SupportPaths.runnerRoot(forBuild: build.id, runners: runners)

        let existing = hasClone(forBuild: build.id, runners: runners)
        let occupied = fm.fileExists(atPath: target.path(percentEncoded: false))

        if !existing || replacingExisting {
            let staging = target.deletingLastPathComponent()
                .appending(path: ".\(target.lastPathComponent).new")
            try? fm.removeItem(at: staging)
            defer { try? fm.removeItem(at: staging) }
            try copyPayload(from: install.crossOverRoot, to: staging)
            try verifyClone(build: build, root: staging.appending(path: "CrossOver"))
            try clearQuarantine(at: staging.appending(path: "CrossOver"))
            try prepareStaged(staging.appending(path: "CrossOver"))
            guard occupied else {
                try fm.moveItem(at: staging, to: target)
                return build
            }
            // Callers check for a running game before the engine download, which can take
            // minutes, so a game started since then is caught here.
            guard !running(target) else {
                throw StepFailure(
                    step: step,
                    detail: String(localized: "A game or Wine tool is still running on build \(build.id). Quit it first.")
                )
            }
            let old = target.deletingLastPathComponent().appending(path: ".\(target.lastPathComponent).removing")
            try? fm.removeItem(at: old)
            try fm.moveItem(at: target, to: old)
            do {
                try fm.moveItem(at: staging, to: target)
            } catch {
                try? fm.moveItem(at: old, to: target)
                throw error
            }
            try? fm.removeItem(at: old)
            return build
        }

        let cloned = SupportPaths.clonedRoot(forBuild: build.id, runners: runners)
        try verifyClone(build: build, root: cloned)

        return build
    }

    static let removeStep = String(localized: "Remove build")

    @discardableResult
    static func removeClone(
        forBuild build: String,
        runners: URL = SupportPaths.runners,
        bridge: URL = SupportPaths.bridge,
        toolList: URL = SupportPaths.toolList,
        compatTools: URL = SupportPaths.Steam.compatTools,
        libraries: [SteamLibrary] = PrefixStore.libraries(),
        running: (URL) -> Bool = { RunnerInstaller.isRunning(from: $0) }
    ) throws -> Bool {
        let target = SupportPaths.runnerRoot(forBuild: build, runners: runners)
        let path = target.path(percentEncoded: false)

        var info = stat()
        let present = lstat(path, &info) == 0
        guard present || (errno == ENOENT && FreeEngineArm64.release(build: build) != nil) else {
            throw StepFailure(step: removeStep, detail: String(localized: "Build \(build) is not set up."))
        }
        guard !running(target) else {
            throw StepFailure(
                step: removeStep,
                detail: String(localized: "A game or Wine tool is still running on build \(build). Quit it first.")
            )
        }

        let fm = FileManager.default
        let trash = target.deletingLastPathComponent().appending(path: ".\(target.lastPathComponent).removing")
        removeLeftoverRemovals(runners: runners)
        if present { try WriteRefused.catching(path) { try fm.moveItem(at: target, to: trash) } }
        let changed: Bool
        do {
            changed = try CompatToolList.sync(
                runners: runners, bridge: bridge, file: toolList, compatTools: compatTools
            )
        } catch {
            if present { try? fm.moveItem(at: trash, to: target) }
            throw error
        }
        if present { try WriteRefused.catching(trash) { try fm.removeItem(at: trash) } }
        let failures = removeStalePrefixTemplates(runners: runners, libraries: libraries)
        if !failures.isEmpty {
            throw StepFailure(step: removeStep, detail: failures.map(\.detail).joined(separator: "\n"))
        }
        return changed
    }

    static func removeLeftoverRemovals(runners: URL) {
        let fm = FileManager.default
        let entries = (try? fm.contentsOfDirectory(at: runners, includingPropertiesForKeys: nil)) ?? []
        for entry in entries where entry.lastPathComponent.hasPrefix(".crossover-")
            && entry.lastPathComponent.hasSuffix(".removing") {
            try? fm.removeItem(at: entry)
        }
    }

    // Also catches templates left on a drive that was not present (unplugged or unmounted)
    // at the time the deployed copy of CrossOver was removed.
    static func removeStalePrefixTemplates(
        runners: URL, libraries: [SteamLibrary], reportBusy: Bool = true
    ) -> [StepFailure] {
        removePrefixTemplates(
            keeping: Set(RunnerStore.clonedBuilds(in: runners)), libraries: libraries, reportBusy: reportBusy)
    }

    static func removePrefixTemplates(
        keeping builds: Set<String>, libraries: [SteamLibrary], reportBusy: Bool = true,
        removingFolder: Bool = false
    ) -> [StepFailure] {
        var failures: [StepFailure] = []
        for library in libraries {
            let earlierFailures = failures.count
            let kept = Set(builds.flatMap {
                SupportPaths.prefixTemplates(forBuild: $0, in: library).map(\.lastPathComponent)
            })
            let folder = library.compatdata.appending(path: SupportPaths.prefixTemplateFolder)
            do {
                let parent = open(library.compatdata.path(percentEncoded: false), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard parent >= 0 else {
                    if errno == ENOENT { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                defer { close(parent) }
                var cacheInfo = stat()
                guard fstatat(parent, SupportPaths.prefixTemplateFolder, &cacheInfo, AT_SYMLINK_NOFOLLOW) == 0 else {
                    if errno == ENOENT { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                let lock = openat(parent, ".notproton-template.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard lock >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                defer { FileLock.release(lock) }
                var lockInfo = stat()
                guard fstat(lock, &lockInfo) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                guard lockInfo.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EINVAL) }
                guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
                    if errno == EWOULDBLOCK && !reportBusy { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }

                let root = openat(parent, SupportPaths.prefixTemplateFolder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard root >= 0 else {
                    if errno == ENOENT { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                defer { close(root) }
                var info = stat()
                guard fstat(root, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                guard info.st_mode & S_IFMT == S_IFDIR else { throw POSIXError(.ENOTDIR) }

                for name in try templateDirectoryNames(root) where !kept.contains(name) {
                    let template = name.wholeMatch(of: #/crossover-[A-Za-z0-9.-]+-(x86_64|aarch64)-unix/#) != nil
                    guard template || (builds.isEmpty && name == SupportPaths.bridgeCacheFolder) else { continue }
                    do {
                        try removeTemplateEntry(name, in: root, device: info.st_dev)
                    } catch {
                        failures.append(StepFailure(
                            step: removeStep,
                            detail: String(localized: "Could not remove prefix template \(folder.appending(path: name).path(percentEncoded: false)): \(error.localizedDescription) Refresh to retry.")
                        ))
                    }
                }
                if removingFolder, builds.isEmpty, failures.count == earlierFailures {
                    unlinkat(parent, SupportPaths.prefixTemplateFolder, AT_REMOVEDIR)
                }
            } catch {
                failures.append(StepFailure(
                    step: removeStep,
                    detail: String(localized: "Could not clean prefix templates at \(folder.path(percentEncoded: false)): \(error.localizedDescription) Refresh to retry.")
                ))
            }
        }
        return failures
    }

    private static func templateDirectoryNames(_ fd: Int32) throws -> [String] {
        let copy = dup(fd)
        guard copy >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard let directory = fdopendir(copy) else {
            let code = errno
            close(copy)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        defer { closedir(directory) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                guard errno == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                return names
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name != ".", name != ".." { names.append(name) }
        }
    }

    private static func removeTemplateEntry(_ name: String, in parent: Int32, device: dev_t) throws {
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if info.st_mode & S_IFMT == S_IFDIR {
            let child = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard child >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { close(child) }
            var opened = stat()
            guard fstat(child, &opened) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            guard opened.st_dev == device, opened.st_ino == info.st_ino else { throw POSIXError(.EBUSY) }
            for entry in try templateDirectoryNames(child) {
                try removeTemplateEntry(entry, in: child, device: device)
            }
            guard unlinkat(parent, name, AT_REMOVEDIR) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } else {
            guard unlinkat(parent, name, 0) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }

    // Wine keeps a wineserver running inside the clone, so a process running from there is a
    // live session.
    static func isRunning(from clone: URL, ps: String = "/bin/ps") -> Bool {
        guard let result = try? Shell.run(ps, ["-axww", "-o", "comm="]), result.succeeded
        else { return true }
        let prefixes = rootPrefixes(clone)
        return result.stdout.split(separator: "\n").contains { line in
            let command = line.trimmingCharacters(in: .whitespaces)
            return prefixes.contains { command.hasPrefix($0) }
        }
    }

    static func runningBuild(
        in runners: URL = SupportPaths.runners,
        running: (URL) -> Bool = { RunnerInstaller.isRunning(from: $0) },
        launching: () -> String? = { RunnerInstaller.launchingBuild() }
    ) -> String? {
        RunnerStore.clonedBuilds(in: runners).first { running(SupportPaths.runnerRoot(forBuild: $0, runners: runners)) }
            ?? launching()
    }

    // Steam keeps a tool's run script going from Play until the game exits. Early in a launch
    // Wine renames its processes and only the script shows a game is starting. ps prints the
    // arguments of this user's processes only.
    static func launchingBuild(
        tools: [URL] = SupportPaths.Steam.ourTools(), ps: String = "/bin/ps"
    ) -> String? {
        (try? launchingScript(tools: tools, ps: ps)) ?? nil
    }

    struct ProcessListFailed: Error {}

    // launchingBuild, but throws when ps fails, so "no game is starting" and "could not
    // look" stay apart.
    static func launchingScript(
        tools: [URL] = SupportPaths.Steam.ourTools(), ps: String = "/bin/ps"
    ) throws -> String? {
        guard !tools.isEmpty else { return nil }
        guard let result = try? Shell.run(ps, ["-axww", "-o", "args="]), result.succeeded
        else { throw ProcessListFailed() }
        // Steam starts the script as <tool>/./run.
        let lines = result.stdout.split(separator: "\n").map { line in
            var line = line.trimmingCharacters(in: .whitespaces)
            while line.contains("/./") { line = line.replacingOccurrences(of: "/./", with: "/") }
            return line
        }
        for tool in tools {
            let root = tool.standardizedFileURL.path(percentEncoded: false)
            let scripts = Set([root, realpath(root, nil).map { defer { free($0) }; return String(cString: $0) }]
                .compactMap { $0 }
                .map { ($0.hasSuffix("/") ? $0 : $0 + "/") + "run" })
            // Only the script being run counts: as the command itself or as a shell's first
            // argument, not a path some other process (tail, an editor) was given.
            func runs(_ command: Substring) -> Bool {
                scripts.contains { command == $0 || command.hasPrefix($0 + " ") }
            }
            let launching = lines.contains { line in
                let line = Substring(line)
                if runs(line) { return true }
                guard let space = line.firstIndex(of: " "),
                      ["sh", "bash", "dash", "zsh"].contains(line[..<space].split(separator: "/").last ?? "")
                else { return false }
                return runs(line[line.index(after: space)...])
            }
            if launching {
                let build = (try? String(contentsOf: tool.appending(path: "build"), encoding: .utf8))?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return build.flatMap { $0.isEmpty ? nil : $0 } ?? tool.lastPathComponent
            }
        }
        return nil
    }

    static func hasClone(forBuild build: String, runners: URL = SupportPaths.runners) -> Bool {
        let root = SupportPaths.clonedRoot(forBuild: build, runners: runners)
        return FileManager.default.fileExists(
            atPath: root.appending(path: "lib/wine").path(percentEncoded: false)
        )
    }

    static func copyPayload(from payload: URL, to target: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: target, withIntermediateDirectories: true)

        let source = payload.path(percentEncoded: false)
        let landing = target.appending(path: "CrossOver")
        let destination = landing.path(percentEncoded: false)

        let cloned = try Shell.run("/bin/cp", ["-c", "-R", source, destination])
        if cloned.status == 0 { return }

        try? fm.removeItem(at: landing)
        let copied = try Shell.run("/bin/cp", ["-R", source, destination])
        guard copied.status == 0 else {
            throw StepFailure(
                step: step,
                detail: String(localized: "Copying \(source) failed. \(copied.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
            )
        }
    }

    // Only for a tree already checked against its pins: a CrossOver clone, or an engine built
    // from pinned archives. A browser-downloaded CrossOver, or an engine archive that came in
    // a browser-downloaded installer zip (tar passes the flag on), leaves quarantine on files
    // Bridgeplay patches and signs ad hoc, and macOS then refuses to load them. -s keeps xattr
    // on the links themselves, so a link in the tree can't clear a file outside it.
    static func clearQuarantine(at tree: URL) throws {
        let attribute = "com.apple.quarantine"
        do {
            _ = try Shell.check("/usr/bin/xattr", ["-r", "-s", "-d", attribute, tree.path(percentEncoded: false)])
        } catch let failure as CommandFailure {
            func prepareEntry(_ url: URL) -> Bool {
                let path = url.path(percentEncoded: false)
                var info = stat()
                guard getxattr(path, attribute, nil, 0, 0, XATTR_NOFOLLOW) < 0, errno == ENOATTR,
                      lstat(path, &info) == 0,
                      info.st_flags & UInt32(SF_IMMUTABLE | SF_APPEND | UF_APPEND) == 0 else { return false }
                guard info.st_flags & UInt32(UF_IMMUTABLE) != 0 else { return true }

                // A locked copy would strand the runner on removal. Never unlock a shared inode.
                guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { return false }
                let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard fd >= 0 else { return false }
                defer { close(fd) }
                var opened = stat()
                guard fstat(fd, &opened) == 0, opened.st_dev == info.st_dev,
                      opened.st_ino == info.st_ino, opened.st_nlink == 1 else { return false }
                return fchflags(fd, opened.st_flags & ~UInt32(UF_IMMUTABLE)) == 0
            }
            var failed = false
            guard prepareEntry(tree), let entries = FileManager.default.enumerator(
                at: tree, includingPropertiesForKeys: [], errorHandler: { _, _ in
                    failed = true
                    return false
                }
            ) else { throw failure }
            for case let entry as URL in entries {
                guard prepareEntry(entry) else { throw failure }
            }
            if failed { throw failure }
        }
    }

    static func verifyClone(build: RunnerBuild, root: URL) throws {
        let loader = Clean.copy(of: CrossOverSource.unixLoader(inRoot: root))
        guard let hash = Digest.sha256IfPresent(loader) else {
            throw StepFailure(step: step, detail: String(localized: "The clone has no Wine loader at \(loader.lastPathComponent)."))
        }
        guard hash == build.loaderSHA256 else {
            throw StepFailure(
                step: step,
                detail: String(localized: "The cloned Wine loader at \(loader.lastPathComponent) does not match build \(build.id). Expected \(build.loaderSHA256.prefix(16)), found \(hash.prefix(16)).")
            )
        }

        try CrossOverSource.verifyPatchInputs(root: root, build: build)
    }
}
