// Prefix rebuild feature, experimental, blah blah.

import CryptoKit
import Foundation

// What the Compatibility page shows while a rebuild runs. The raw values are what
// notproton-rebuild holds, which the dylib reads.
enum RebuildPhase: String {
    case settingUp = "setup"
    case copying = "copy"
    case finishing = "finish"
}

extension PrefixTools {
    @discardableResult
    static func recreate(
        _ prefix: WinePrefix,
        as tool: InstalledTool,
        runners: URL = SupportPaths.runners,
        now: Date = .now,
        keepBackup: Bool = true,
        progress: (RebuildPhase) -> Void = { _ in }
    ) throws -> URL? {
        try rebuild(
            prefix, runner: SupportPaths.clonedRoot(forBuild: tool.build, runners: runners),
            flavor: tool.tool.flavor, now: now, keepBackup: keepBackup, record: tool,
            progress: progress
        )
    }

    @discardableResult
    static func recreate(
        _ prefix: WinePrefix,
        runner: URL,
        flavor: CompatTool.Flavor = .fex,
        now: Date = .now,
        keepBackup: Bool = true,
        wineTimeout: DispatchTimeInterval = wineTimeLimit
    ) throws -> URL? {
        try rebuild(
            prefix, runner: runner, flavor: flavor, now: now, keepBackup: keepBackup,
            wineTimeout: wineTimeout)
    }

    // A wineboot whose wineserver died never exits. Slow runs on a loaded Mac take under a minute.
    private static let wineTimeLimit: DispatchTimeInterval = .seconds(300)

    static func rebuild(
        _ prefix: WinePrefix, runner: URL, flavor: CompatTool.Flavor,
        now: Date, keepBackup: Bool, record: InstalledTool? = nil,
        wineTimeout: DispatchTimeInterval = wineTimeLimit,
        progress: (RebuildPhase) -> Void = { _ in },
        beforeCarry: () -> Void = {},
        inspectOpenFiles: (URL) -> String? = openFileCheckFailure,
        beforeUnlink: (URL) -> Void = { _ in }
    ) throws -> URL? {
        guard let claim = PrefixStore.claim(prefix) else {
            throw StepFailure(
                step: String(localized: "Recreate prefix"),
                detail: String(localized: "\(prefix.title) is running. Quit the game first.")
            )
        }
        defer { claim.release() }

        if let held = PrefixStore.backups(of: prefix).last,
            !FileManager.default.fileExists(
                atPath: prefix.pfx.appending(path: "user.reg").path(percentEncoded: false))
        {
            throw StepFailure(
                step: String(localized: "Recreate prefix"),
                detail: String(localized: "\(held.path(percentEncoded: false)) is left from a rebuild that did not finish and may hold the only copy of the saves. Move it somewhere safe, then try again.")
            )
        }

        let loader = loader(runner: runner, flavor: flavor)
        guard FileManager.default.isExecutableFile(atPath: loader.path(percentEncoded: false)) else {
            throw StepFailure(
                step: String(localized: "Recreate prefix"),
                detail: String(localized: "No compatibility tool at \(loader.path(percentEncoded: false)). Use Set Up Compatibility Tool first.")
            )
        }

        let fm = FileManager.default
        let fresh = prefix.root.appending(path: "pfx.rebuild")
        if fm.fileExists(atPath: fresh.path(percentEncoded: false)) {
            try fm.removeItem(at: fresh)
        }
        defer { try? fm.removeItem(at: fresh) }
        try fm.createDirectory(at: fresh, withIntermediateDirectories: true)

        progress(.settingUp)
        var environment = environment(prefix: prefix, runner: runner, flavor: flavor)
        environment["WINEPREFIX"] = fresh.path(percentEncoded: false)
        let wineUser = stockWineProfile(runner: runner, environment: environment)
        layOutProfile(in: fresh, wineUser: wineUser)
        let server = layout(runner: runner, flavor: flavor).server.path(percentEncoded: false)
        do {
            _ = try Shell.check(
                loader.path(percentEncoded: false), ["wineboot", "--init"],
                environment: environment, timeout: wineTimeout)
        } catch {
            _ = try? Shell.run(server, ["-k"], environment: environment, timeout: .seconds(10))
            throw error
        }
        // The server writes the .reg files as it exits, and would overwrite a carried user.reg.
        // A runner with no wineserver throws here, and then nothing can still be writing.
        if let waited = try? Shell.run(server, ["-w"], environment: environment, timeout: wineTimeout),
            waited.timedOut
        {
            _ = try? Shell.run(server, ["-k"], environment: environment, timeout: .seconds(10))
            throw StepFailure(
                step: String(localized: "Recreate prefix"),
                detail: String(localized: "Wine did not finish building the new prefix. The prefix has been left as it was and nothing has been lost.")
            )
        }
        guard builtWhole(fresh, runner: runner) else {
            AppLog.note("rebuild \(prefix.appID) refused, wineboot left an incomplete prefix")
            throw StepFailure(
                step: String(localized: "Recreate prefix"),
                detail: String(localized: "Wine could not build a complete new prefix. The prefix has been left as it was and nothing has been lost. Try again, or use Set Up Compatibility Tool first.")
            )
        }

        progress(.copying)
        let accessFailure = keepBackup ? nil : discardAccessFailure(at: prefix.pfx)
        let originalVersions = keepBackup || accessFailure != nil ? nil : entryVersions(in: prefix.pfx, capturingContents: true)
        beforeCarry()
        let carry = Carry(from: prefix.pfx, to: fresh, wineUser: wineUser)
        carry.userData()
        carry.strayFolders()

        if let first = carry.lost.first {
            AppLog.note("rebuild \(prefix.appID) refused, did not carry: \(carry.lost.joined(separator: ", "))")
            throw StepFailure(
                step: String(localized: "Recreate prefix"),
                detail: String(localized: "\(first) could not be copied out of the prefix. The prefix has been left as it was and nothing has been lost. Check free space and permissions, then try again.")
            )
        }
        // A miss here keeps the old prefix as the backup instead of blocking the rebuild.
        carry.installedFolders()
        let registryMatches = keepBackup || carry.registryMatches()
        let retainedBecause: String?
        if keepBackup {
            retainedBecause = nil
        } else if !carry.lost.isEmpty {
            retainedBecause = "could not carry \(carry.lost.joined(separator: ", "))"
        } else if !registryMatches {
            retainedBecause = "the copied registry did not match"
        } else {
            retainedBecause = accessFailure ?? carry.unverifiedContent()
        }
        let rerun = InstallScriptMarkers.clear(
            userReg: fresh.appending(path: "user.reg"),
            installDirectory: PrefixStore.installDirectory(of: prefix))
        if !rerun.isEmpty {
            AppLog.note("rebuild \(prefix.appID) Steam will rerun: \(rerun.joined(separator: ", "))")
        }

        // The carried paths can be renamed or parked beside template files.
        // Snapshot the entire replacement so the check covers those copies too.
        let carriedVersions = keepBackup || retainedBecause != nil ? nil : entryVersions(in: fresh)
        let parked = fm.fileExists(atPath: prefix.pfx.path(percentEncoded: false))
        let previous = backupSlot(in: prefix.root, at: now)
        if parked {
            try fm.moveItem(at: prefix.pfx, to: previous)
        }
        do {
            try fm.moveItem(at: fresh, to: prefix.pfx)
        } catch {
            if parked { try? fm.moveItem(at: previous, to: prefix.pfx) }
            throw error
        }
        if let record { try writeBuildRecord(record, for: prefix) }
        // A rebuild answers the crash the run script was tracking.
        try? fm.removeItem(at: prefix.root.appending(path: "notproton-switch"))
        guard parked else {
            progress(.finishing)
            return nil
        }
        guard !keepBackup, retainedBecause == nil, let originalVersions, let carriedVersions else {
            progress(.finishing)
            if !keepBackup {
                noteRetainedBackup(prefix, because: retainedBecause ?? "the original or rebuilt tree could not be read")
            }
            return previous
        }
        return discardParkedPrefix(
            previous, for: prefix, original: originalVersions, carried: carriedVersions, carry: carry,
            inspectOpenFiles: inspectOpenFiles, beforeUnlink: beforeUnlink
        ) {
            progress(.finishing)
        }
    }

    private struct EntryVersion: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let mode: mode_t
        let owner: uid_t
        let group: gid_t
        let flags: UInt32
        let mtimeSeconds: Int
        let mtimeNanoseconds: Int
        let ctimeSeconds: Int
        let ctimeNanoseconds: Int

        func sameIdentityAndPermissions(as other: EntryVersion) -> Bool {
            device == other.device && inode == other.inode && mode == other.mode
                && owner == other.owner && group == other.group && flags == other.flags
        }

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            mode = info.st_mode
            owner = info.st_uid
            group = info.st_gid
            flags = info.st_flags
            mtimeSeconds = info.st_mtimespec.tv_sec
            mtimeNanoseconds = info.st_mtimespec.tv_nsec
            ctimeSeconds = info.st_ctimespec.tv_sec
            ctimeNanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    private struct ScannedEntry {
        let version: EntryVersion
        let digest: SHA256.Digest?
    }

    private static func entryVersions(
        in root: URL, capturingContents: Bool = false, comparing original: [Data: ScannedEntry]? = nil
    ) -> [Data: ScannedEntry]? {
        var complete = true
        guard let path = discardDirectoryPath(root), let rootVersion = versionOfRoot(root) else { return nil }
        let parent = path + "/"
        guard let entries = FileManager.default.enumerator(
            at: URL(filePath: path), includingPropertiesForKeys: [], errorHandler: { _, _ in
                complete = false
                return false
            }) else { return nil }
        var versions: [Data: ScannedEntry] = [:]
        for case let entry as URL in entries {
            let path = entry.path(percentEncoded: false)
            var info = stat()
            guard path.utf8.starts(with: parent.utf8), lstat(path, &info) == 0 else { return nil }
            // A hard link or a mount can expose an inode outside the private directory.
            guard info.st_dev == rootVersion.device, info.st_uid == getuid(),
                  info.st_mode & S_IFMT == S_IFLNK || info.st_mode & 0o022 == 0,
                  info.st_mode & S_IFMT != S_IFREG || info.st_nlink == 1 else { return nil }
            let relative = Data(path.utf8.dropFirst(parent.utf8.count))
            let version = EntryVersion(info)
            let prior = original?[relative]
            var digest: SHA256.Digest?
            if version.mode & S_IFMT == S_IFREG, capturingContents || (original != nil && prior?.version != version) {
                // A stamp change can also signal a resource fork, ACL or other metadata change.
                // Only use the content fallback when neither snapshot has extra metadata.
                if extraMetadataFailure(path) == nil {
                    guard let hash = contentDigest(path, version: version) else { return nil }
                    digest = hash
                }
            }
            versions[relative] = ScannedEntry(version: version, digest: digest)
        }
        return complete ? versions : nil
    }

    private static func contentDigest(_ path: String, version: EntryVersion) -> SHA256.Digest? {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, EntryVersion(info) == version else { return nil }
        var hash = SHA256()
        do {
            while let chunk = try file.read(upToCount: 256 * 1024), !chunk.isEmpty {
                hash.update(data: chunk)
            }
        } catch { return nil }
        guard fstat(fd, &info) == 0, EntryVersion(info) == version else { return nil }
        return hash.finalize()
    }

    private static func discardAccessFailure(at root: URL) -> String? {
        guard let path = discardDirectoryPath(root) else { return "the prefix directory could not be resolved" }
        return discardAccessFailure(path)
    }

    // lsof cannot establish quiescence across users. Require a private traversal
    // boundary on an ownership-enforcing local volume, with trusted ancestors.
    static func discardAccessFailure(
        _ path: String, uid: uid_t = getuid(), statPath: (String, inout stat) -> Int32 = { lstat($0, &$1) }
    ) -> String? {
        var volume = statfs()
        guard uid != 0, statfs(path, &volume) == 0,
              volume.f_flags & UInt32(MNT_LOCAL) != 0,
              volume.f_flags & UInt32(MNT_IGNORE_OWNERSHIP) == 0 else {
            return "the parked prefix is on a volume without verifiable private access"
        }
        if volume.f_owner != uid {
            var homeVolume = statfs()
            guard volume.f_owner == 0, statfs(NSHomeDirectory(), &homeVolume) == 0,
                  homeVolume.f_fsid.val == volume.f_fsid.val else {
                return "the parked prefix is on a volume mounted by another user"
            }
        }
        var directory = path
        var privateBoundary = false
        var device: dev_t?
        while true {
            var info = stat()
            guard statPath(directory, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
                return "could not verify access to \(directory)"
            }
            if device == nil { device = info.st_dev }
            if !privateBoundary {
                guard info.st_dev == device, info.st_uid == uid, info.st_mode & 0o022 == 0,
                      !hasAccessGrant(directory) else {
                    return "the parked prefix may be accessible to another user through \(directory)"
                }
                privateBoundary = info.st_mode & 0o011 == 0
            } else if (info.st_uid != uid && info.st_uid != 0)
                        || (info.st_mode & 0o022 != 0 && info.st_mode & S_ISVTX == 0)
                        || hasAccessGrant(directory) {
                return "the parked prefix has an ancestor with unverifiable access at \(directory)"
            }
            if directory == "/" { break }
            directory = (directory as NSString).deletingLastPathComponent
        }
        return privateBoundary ? nil : "the parked prefix has no private directory boundary"
    }

    private static func hasAccessGrant(_ path: String) -> Bool {
        guard let acl = acl_get_link_np(path, ACL_TYPE_EXTENDED) else { return errno != ENOENT && errno != ENOTSUP }
        defer { _ = acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        var index = Int32(ACL_FIRST_ENTRY.rawValue)
        while acl_get_entry(acl, index, &entry) == 0 {
            var tag = ACL_UNDEFINED_TAG
            guard acl_get_tag_type(entry, &tag) == 0, tag == ACL_EXTENDED_DENY else { return true }
            index = Int32(ACL_NEXT_ENTRY.rawValue)
        }
        return errno != EINVAL
    }

    private static func discardDirectoryPath(_ root: URL) -> String? {
        let path = root.path(percentEncoded: false)
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func openFileCheckFailure(in root: URL) -> String? {
        guard let path = discardDirectoryPath(root) else { return "the parked directory could not be resolved" }
        guard let result = try? Shell.run(
            "/usr/sbin/lsof", ["-nP", "-t", "+D", path],
            drainTimeout: .seconds(3), timeout: .seconds(15)
        ) else { return "the open-file query could not run" }
        if result.timedOut { return "the open-file query timed out" }
        if result.outputLost { return "the open-file query output was incomplete" }
        if !result.stderr.isEmpty {
            return "the open-file query reported \(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))"
        }
        if !result.stdout.isEmpty { return "the parked prefix has open files or directories" }
        return result.status == 1 ? nil : "the open-file query returned status \(result.status)"
    }

    private static func changedEntry(
        _ current: [Data: ScannedEntry], original: [Data: ScannedEntry], liveRoot: URL, carry: Carry
    ) -> String? {
        guard current.count == original.count else { return "the parked tree gained or lost entries" }
        let livePath = liveRoot.resolvingSymlinksInPath().path(percentEncoded: false)
        for (key, entry) in current {
            let relative = String(decoding: key, as: UTF8.self)
            let failure = "entry contents or metadata changed at \(relative)"
            guard let old = original[key] else { return failure }
            if old.version == entry.version { continue }
            guard old.version.sameIdentityAndPermissions(as: entry.version),
                  old.version.size == entry.version.size,
                  let digest = entry.digest, old.digest == digest else { return failure }

            // The source can return to its snapshot bytes after we copied a
            // different version. Require the live file to contain these bytes too.
            guard let target = carriedFile(relative, in: livePath, carry: carry) else { return failure }
            let path = target.path(percentEncoded: false)
            guard
                  let version = versionOfRoot(target), version.mode & S_IFMT == S_IFREG,
                  version.size == entry.version.size,
                  contentDigest(path, version: version) == digest else { return failure }
        }
        return nil
    }

    private static func carriedFile(_ relative: String, in livePath: String, carry: Carry) -> URL? {
        let target = URL(filePath: livePath).appending(path: carry.carriedPath(for: relative))
        let parent = target.deletingLastPathComponent().resolvingSymlinksInPath()
        let file = parent.appending(path: target.lastPathComponent)
        return file.path(percentEncoded: false).utf8.starts(with: (livePath + "/").utf8) ? file : nil
    }

    private static func unlinkVerifiedEntries(
        in root: URL, entries: [Data: ScannedEntry], rootVersion: EntryVersion,
        liveRoot: URL, carried: [Data: ScannedEntry], carry: Carry, beforeUnlink: (URL) -> Void
    ) -> String? {
        let livePath = liveRoot.resolvingSymlinksInPath().path(percentEncoded: false)
        let livePrefix = (livePath + "/").utf8
        // A parent path is shorter than every path below it. Remove directories
        // last and use rmdir so newly created children are never removed here.
        for (key, entry) in entries.sorted(by: { $0.key.count > $1.key.count }) {
            let relative = String(decoding: key, as: UTF8.self)
            let file = root.appending(path: relative)
            let path = file.path(percentEncoded: false)
            let directory = entry.version.mode & S_IFMT == S_IFDIR
            beforeUnlink(file)
            if !directory {
                guard let target = carriedFile(relative, in: livePath, carry: carry),
                      let expected = carried[Data(target.path(percentEncoded: false).utf8.dropFirst(livePrefix.count))],
                      versionOfRoot(target) == expected.version else {
                    return "the carried copy changed before removal at \(relative)"
                }
            }
            guard let current = versionOfRoot(file),
                  directory ? current.sameIdentityAndPermissions(as: entry.version) : current == entry.version else {
                return "the parked entry changed before removal at \(relative)"
            }
            if (directory ? rmdir(path) : unlink(path)) != 0 {
                return "discard failed at \(relative) (errno \(errno))"
            }
        }
        guard let current = versionOfRoot(root), current.sameIdentityAndPermissions(as: rootVersion) else {
            return "the parked root directory changed before removal"
        }
        return rmdir(root.path(percentEncoded: false)) == 0 ? nil : "discard could not remove the parked directory (errno \(errno))"
    }

    private static func versionOfRoot(_ root: URL) -> EntryVersion? {
        var info = stat()
        guard lstat(root.path(percentEncoded: false), &info) == 0 else { return nil }
        return EntryVersion(info)
    }

    fileprivate static func discardMetadataFailure(_ source: URL, _ target: URL) -> String? {
        let path = source.path(percentEncoded: false)
        var original = stat(), replacement = stat()
        guard lstat(path, &original) == 0,
              lstat(target.path(percentEncoded: false), &replacement) == 0 else {
            return "could not stat \(path) or its replacement (errno \(errno))"
        }
        if original.st_mode != replacement.st_mode { return "file mode changed at \(path)" }
        if original.st_flags != replacement.st_flags { return "file flags changed at \(path)" }
        if original.st_uid != replacement.st_uid || original.st_gid != replacement.st_gid {
            return "file ownership changed at \(path)"
        }
        return extraMetadataFailure(path)
    }

    private static func extraMetadataFailure(_ path: String) -> String? {
        let attributes = listxattr(path, nil, 0, XATTR_NOFOLLOW)
        if attributes < 0 { return "could not read extended attributes at \(path) (errno \(errno))" }
        if attributes > 0 { return "extended attributes need preserving at \(path)" }
        if let acl = acl_get_link_np(path, ACL_TYPE_EXTENDED) {
            acl_free(UnsafeMutableRawPointer(acl))
            return "an ACL needs preserving at \(path)"
        }
        return errno == ENOENT || errno == ENOTSUP ? nil : "could not read the ACL at \(path) (errno \(errno))"
    }

    private static func noteRetainedBackup(_ prefix: WinePrefix, because reason: String) {
        let message = "rebuild \(prefix.appID) kept the old prefix as a backup because \(reason)"
        AppLog.note(message)
        NSLog("%@", message)
    }

    private static func discardParkedPrefix(
        _ previous: URL, for prefix: WinePrefix, original: [Data: ScannedEntry],
        carried: [Data: ScannedEntry], carry: Carry, inspectOpenFiles: (URL) -> String?,
        beforeUnlink: (URL) -> Void, finishing: () -> Void
    ) -> URL? {
        // Keep an interrupted discard discoverable by the Backups page.
        let trash = prefix.root.appending(path: "\(previous.lastPathComponent)-discard-\(UUID().uuidString)")
        let moved = renamex_np(previous.path(percentEncoded: false), trash.path(percentEncoded: false), UInt32(RENAME_EXCL))
        if moved != 0 {
            let error = errno
            finishing()
            noteRetainedBackup(prefix, because: "the discard rename failed (errno \(error))")
            return previous
        }

        // Renaming changes the root ctime. Use its post-rename version.
        guard let rootVersion = versionOfRoot(trash) else {
            finishing()
            noteRetainedBackup(prefix, because: "the parked root directory could not be read")
            return trash
        }
        finishing()
        let failure = discardAccessFailure(at: trash) ?? discardMetadataFailure(trash, prefix.pfx)
            ?? inspectOpenFiles(trash)
            ?? verifyAndDiscard(trash, for: prefix, original: original, carried: carried, carry: carry,
                                rootVersion: rootVersion, beforeUnlink: beforeUnlink)
        if let failure {
            noteRetainedBackup(prefix, because: failure)
            return trash
        }
        return nil
    }

    private static func verifyAndDiscard(
        _ trash: URL, for prefix: WinePrefix, original: [Data: ScannedEntry],
        carried: [Data: ScannedEntry], carry: Carry, rootVersion: EntryVersion, beforeUnlink: (URL) -> Void
    ) -> String? {
        // Scan after the open-file query, including writes that finish during it.
        guard let live = entryVersions(in: prefix.pfx), live.mapValues(\.version) == carried.mapValues(\.version) else {
            return "the rebuilt tree changed after the copy or could not be read"
        }
        guard let current = entryVersions(in: trash, comparing: original) else {
            return "the parked tree could not be read or contains shared entries"
        }
        if let failure = changedEntry(current, original: original, liveRoot: prefix.pfx, carry: carry) { return failure }
        guard versionOfRoot(trash) == rootVersion else { return "the parked root directory changed or became unreadable" }

        // POSIX offers no conditional unlink. The launch lock excludes our own
        // writers; a same-user writer can still race the per-entry check and unlink.
        // Stop at a changed entry, preserving it and anything not yet removed.
        return unlinkVerifiedEntries(in: trash, entries: current, rootVersion: rootVersion,
                                     liveRoot: prefix.pfx, carried: carried, carry: carry, beforeUnlink: beforeUnlink)
    }

    @discardableResult
    static func backUp(_ prefix: WinePrefix, now: Date = .now) throws -> URL {
        guard let claim = PrefixStore.claim(prefix) else {
            throw StepFailure(
                step: String(localized: "Back up prefix"),
                detail: String(localized: "\(prefix.title) is running. Quit the game first.")
            )
        }
        defer { claim.release() }

        let fm = FileManager.default
        guard fm.fileExists(atPath: prefix.pfx.path(percentEncoded: false)) else {
            throw StepFailure(
                step: String(localized: "Back up prefix"),
                detail: String(localized: "\(prefix.title) does not appear to have a prefix to back up.")
            )
        }

        // A volume that clones copies takes almost no space for one; any other needs the full size.
        let values = try? prefix.root.resourceValues(forKeys: [
            .volumeSupportsFileCloningKey, .volumeAvailableCapacityForImportantUsageKey,
        ])
        let needed = PrefixStore.directoryBytes(prefix.pfx, metric: .allocated)
        guard backupFits(needed: needed, available: values?.volumeAvailableCapacityForImportantUsage,
                         clones: values?.volumeSupportsFileCloning)
        else {
            let size = needed.formatted(.byteCount(style: .file))
            let free = (values?.volumeAvailableCapacityForImportantUsage ?? 0).formatted(.byteCount(style: .file))
            throw StepFailure(
                step: String(localized: "Back up prefix"),
                detail: String(localized: "A backup of \(prefix.title) needs \(size), and its drive has \(free) free. Nothing was copied.")
            )
        }

        let slot = backupSlot(in: prefix.root, at: now)
        do {
            try fm.copyItem(at: prefix.pfx, to: slot)
        } catch {
            try? fm.removeItem(at: slot)
            throw error
        }
        return slot
    }

    static func backupFits(needed: Int64, available: Int64?, clones: Bool?) -> Bool {
        if clones == true { return true }
        guard let available else { return true }
        return available >= needed
    }

    static func backupSlot(in root: URL, at now: Date) -> URL {
        let stamp = PrefixStore.backupClock().string(from: now)

        let fm = FileManager.default
        var slot = root.appending(path: "\(PrefixStore.backupPrefix)-\(stamp)")
        var next = 2
        while fm.fileExists(atPath: slot.path(percentEncoded: false)) {
            slot = root.appending(path: "\(PrefixStore.backupPrefix)-\(stamp)-\(next)")
            next += 1
        }
        return slot
    }

    // A wineboot whose wine.inf installer was killed still exits 0, with a registry the next
    // launch does not repair. Each install writes its keys after the slow DLL registration:
    // the services come last in the 64-bit one, AeDebug last in the 32-bit one, which only
    // runs on an engine with 32-bit Windows DLLs.
    static func builtWhole(_ fresh: URL, runner: URL) -> Bool {
        func size(_ name: String) -> Int {
            let values = try? fresh.appending(path: name).resourceValues(forKeys: [.fileSizeKey])
            return values?.fileSize ?? 0
        }
        guard size("user.reg") > 0, size("userdef.reg") > 0,
            let system = try? Data(contentsOf: fresh.appending(path: "system.reg"))
        else { return false }
        var keys = Set<String>()
        for line in String(decoding: system, as: UTF8.self).lowercased().split(separator: "\n")
        where line.hasPrefix("[") {
            if let end = line.firstIndex(of: "]") { keys.insert(String(line[...end])) }
        }
        let services = ["controlset001", "currentcontrolset"].contains {
            keys.contains(#"[system\\\#($0)\\services\\nsiproxy]"#)
        }
        let wow64 = runner.appending(path: "lib/wine/i386-windows")
        guard FileManager.default.fileExists(atPath: wow64.path(percentEncoded: false)) else {
            return services
        }
        return services
            && keys.contains(#"[software\\wow6432node\\microsoft\\windows nt\\currentversion\\aedebug]"#)
    }

    // Stock Wine (the WineHQ engine) names the profile after the Mac user, the way
    // set_home_dir in Wine's ntdll does, while Steam Cloud syncs steamuser (#2618).
    // CrossOver's lineage names it crossover. Matches wine_profile_name in compat_run.sh.
    static func stockWineProfile(runner: URL, environment: [String: String]) -> String? {
        let folder = runner.deletingLastPathComponent().lastPathComponent
        guard folder.hasPrefix("crossover-"),
            FreeEngine.family(ofBuild: String(folder.dropFirst("crossover-".count)))
                == FreeEngine.families["winehq"]
        else { return nil }
        var name = environment["USER"].flatMap { $0.isEmpty ? nil : $0 } ?? NSUserName()
        if let cut = name.lastIndex(where: { $0 == "/" || $0 == "\\" }) {
            name = String(name[name.index(after: cut)...])
        }
        guard !["", ".", "..", "steamuser", "crossover", "public"].contains(name.lowercased())
        else { return nil }
        return name
    }

    private static func layOutProfile(in fresh: URL, wineUser: String?) {
        let fm = FileManager.default
        let users = fresh.appending(path: "drive_c/users")
        let profile = users.appending(path: "steamuser")
        try? fm.createDirectory(at: profile, withIntermediateDirectories: true)

        for folder in [
            "Documents", "Desktop", "Downloads", "Music", "Pictures", "Videos", "Templates",
            "AppData/Local", "AppData/Roaming",
        ] {
            try? fm.createDirectory(
                at: profile.appending(path: folder), withIntermediateDirectories: true)
        }

        for (legacy, target) in [
            ("Local Settings/Application Data", "../AppData/Local"),
            ("Application Data", "./AppData/Roaming"),
            ("My Documents", "./Documents"),
        ] {
            let link = profile.appending(path: legacy)
            try? fm.createDirectory(
                at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.createSymbolicLink(
                atPath: link.path(percentEncoded: false), withDestinationPath: target)
        }
        try? fm.createSymbolicLink(
            atPath: users.appending(path: "crossover").path(percentEncoded: false),
            withDestinationPath: "steamuser")
        // In place before wineboot, so it fills steamuser instead of making its own.
        if let wineUser {
            try? fm.createSymbolicLink(
                atPath: users.appending(path: wineUser).path(percentEncoded: false),
                withDestinationPath: "steamuser")
        }
    }
}

private final class Carry {
    private static let installed = ["Program Files", "Program Files (x86)", "ProgramData"]
    private let old: URL
    private let fresh: URL
    private let wineUser: String?
    private let fm = FileManager.default

    private(set) var lost: [String] = []

    private var carried: Set<String> = []

    private var pendingLinks: [(from: URL, to: URL)] = []
    private var skipped: [(source: URL, target: URL)] = []
    private var carriedPaths: [Data: String] = [:]
    private var unverifiedMetadata: String?

    init(from old: URL, to fresh: URL, wineUser: String? = nil) {
        self.old = old
        self.fresh = fresh
        self.wineUser = wineUser?.lowercased()
    }

    func userData() {
        let source = old.appending(path: "drive_c/users")
        let destination = fresh.appending(path: "drive_c/users")
        if directoryExists(source) { noteRecreatedEntry(source, at: destination) }

        // Stock Wine's profile goes after steamuser's, so Steam Cloud's copy stays the live one.
        let real = realEntries(in: source)
        let folders = real.filter(directoryExists)
        let profiles = folders.filter { !isWineUser($0) } + folders.filter(isWineUser)
        for profile in profiles {
            merge(profile, into: landing(forProfile: profile, under: destination))
        }
        for file in real where !directoryExists(file) {
            skipped.append((file, destination.appending(path: file.lastPathComponent)))
        }
        for link in pendingLinks { carryLinks(from: link.from, to: link.to) }
        carryLinks(from: source, to: destination)

        let registry = old.appending(path: "user.reg")
        guard fm.fileExists(atPath: registry.path(percentEncoded: false)) else { return }
        let landing = fresh.appending(path: "user.reg")
        try? fm.removeItem(at: landing)
        copy(registry, to: landing)
    }

    func strayFolders() {
        let source = old.appending(path: "drive_c")
        let destination = fresh.appending(path: "drive_c")
        guard directoryExists(source) else { return }
        let template = Set(
            (try? fm.contentsOfDirectory(atPath: destination.path(percentEncoded: false))) ?? [])
        var names: [String] = []
        attempt(source) {
            names = try fm.contentsOfDirectory(atPath: source.path(percentEncoded: false))
        }
        for name in names {
            let stray = source.appending(path: name)
            let landing = destination.appending(path: name)
            if template.contains(name) {
                let type = try? stray.resourceValues(forKeys: [.fileResourceTypeKey]).fileResourceType
                let handled = type == .directory && (name == "users" || Self.installed.contains(name))
                if !handled {
                    skipped.append((stray, landing))
                }
                continue
            }
            // A template folder under another case, on a volume that folds them.
            if fm.fileExists(atPath: landing.path(percentEncoded: false)) {
                park(stray, beside: landing)
                continue
            }
            copy(stray, to: landing)
        }
    }

    // Saves and launchers also live here. Fresh files win, and an old file that differs is parked.
    func installedFolders() {
        for name in Self.installed {
            let source = old.appending(path: "drive_c/\(name)")
            let values = try? source.resourceValues(forKeys: [.isSymbolicLinkKey])
            guard values?.isSymbolicLink != true, directoryExists(source) else { continue }
            let landing = fresh.appending(path: "drive_c/\(name)")
            if escapes(landing) {
                skipped.append((source, landing))
            } else {
                fill(landing, from: source)
            }
        }
    }

    // Verify the carried registry before install-script cleanup changes its contents.
    func registryMatches() -> Bool {
        let source = old.appending(path: "user.reg")
        guard (try? source.resourceValues(forKeys: [.fileResourceTypeKey]).fileResourceType) == .regular
        else { return true }
        return fm.contentsEqual(atPath: source.path(percentEncoded: false),
                                andPath: fresh.appending(path: "user.reg").path(percentEncoded: false))
    }

    // Leave engine files fresh. Keep the old prefix if an untouched item differs or can't be read.
    func unverifiedContent() -> String? {
        if let unverifiedMetadata { return unverifiedMetadata }
        if let failure = PrefixTools.discardMetadataFailure(old, fresh) { return failure }
        guard let names = try? entries(in: old) else { return "the prefix root could not be read" }
        for name in names.sorted() {
            let source = old.appending(path: name)
            let target = fresh.appending(path: name)
            let type = try? source.resourceValues(forKeys: [.fileResourceTypeKey]).fileResourceType
            if type == .regular, name == ".update-timestamp" {
                if let failure = PrefixTools.discardMetadataFailure(source, target) { return failure }
            } else if type == .regular, name == "system.reg" || name == "userdef.reg" {
                if let failure = registryContentFailure(source, target) { return failure }
            } else if (name == "drive_c" && type == .directory) || (name == "user.reg" && type == .regular) {
                if let failure = PrefixTools.discardMetadataFailure(source, target) { return failure }
            } else if let failure = contentFailure(source, target) {
                return failure
            }
        }
        for (source, target) in skipped {
            if let failure = contentFailure(source, target) { return failure }
        }
        return nil
    }

    private func registryContentFailure(_ source: URL, _ target: URL) -> String? {
        if let failure = PrefixTools.discardMetadataFailure(source, target) { return failure }
        guard let before = try? String(contentsOf: source, encoding: .utf8),
              let after = try? String(contentsOf: target, encoding: .utf8) else {
            return "could not read the registry at \(source.path(percentEncoded: false))"
        }
        // Wine writes a timestamp on each key header and in optional #time lines.
        // Preserve every key and value, including game settings in these hives.
        let timestamps = #"(?m)^(\[.*\]) [0-9]+(?=\r?$)|^#time=[0-9a-fA-F]{16}(?=\r?$)"#
        let old = before.replacingOccurrences(of: timestamps, with: "$1", options: .regularExpression)
        let fresh = after.replacingOccurrences(of: timestamps, with: "$1", options: .regularExpression)
        return old.utf8.elementsEqual(fresh.utf8) ? nil : "registry contents changed at \(source.path(percentEncoded: false))"
    }

    private func entries(in folder: URL) throws -> [String] {
        try fm.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
    }

    private func contentFailure(_ source: URL, _ target: URL) -> String? {
        let src = source.path(percentEncoded: false)
        let dst = target.path(percentEncoded: false)
        guard let sourceType = try? source.resourceValues(forKeys: [.fileResourceTypeKey]).fileResourceType,
              let targetType = try? target.resourceValues(forKeys: [.fileResourceTypeKey]).fileResourceType,
              sourceType == targetType else { return "entry type changed or could not be read at \(src)" }
        if let failure = PrefixTools.discardMetadataFailure(source, target) { return failure }
        switch sourceType {
        case .directory:
            guard let children = try? entries(in: source) else { return "could not list \(src)" }
            for name in children {
                if let failure = contentFailure(source.appending(path: name), target.appending(path: name)) {
                    return failure
                }
            }
            return nil
        case .symbolicLink:
            guard let oldLink = try? fm.destinationOfSymbolicLink(atPath: src),
                  let newLink = try? fm.destinationOfSymbolicLink(atPath: dst),
                  oldLink.utf8.elementsEqual(newLink.utf8) else { return "link destination changed at \(src)" }
            return nil
        case .regular:
            return fm.contentsEqual(atPath: src, andPath: dst) ? nil : "file contents changed at \(src)"
        default:
            return "unsupported file type at \(src)"
        }
    }

    private func fill(_ landing: URL, from source: URL) {
        noteRecreatedEntry(source, at: landing)
        for entry in realEntries(in: source) {
            let target = landing.appending(path: entry.lastPathComponent)
            if isBrokenLink(target) { try? fm.removeItem(at: target) }
            var isDirectory: ObjCBool = false
            if !fm.fileExists(atPath: target.path(percentEncoded: false), isDirectory: &isDirectory) {
                copy(entry, to: target)
            } else if escapes(target) || isDirectory.boolValue != directoryExists(entry) {
                park(entry, beside: target)
            } else if isDirectory.boolValue {
                fill(target, from: entry)
            } else if !fm.contentsEqual(
                atPath: entry.path(percentEncoded: false),
                andPath: target.path(percentEncoded: false))
            {
                park(entry, beside: target)
            } else {
                noteRecreatedEntry(entry, at: target)
            }
        }
        carryLinks(from: source, to: landing)
    }

    private func attempt(_ source: URL, _ work: () throws -> Void) {
        do { try work() } catch { lost.append(source.path(percentEncoded: false)) }
    }

    private func copy(_ source: URL, to target: URL) {
        attempt(source) { try fm.copyItem(at: source, to: target) }
        recordDestination(source, target)
    }

    private func recordDestination(_ source: URL, _ target: URL) {
        let oldPrefix = (old.path(percentEncoded: false) + "/").utf8
        let newPrefix = (fresh.path(percentEncoded: false) + "/").utf8
        let from = source.path(percentEncoded: false).utf8
        let to = target.path(percentEncoded: false).utf8
        guard from.starts(with: oldPrefix), to.starts(with: newPrefix) else { return }
        carriedPaths[Data(from.dropFirst(oldPrefix.count))] = String(decoding: to.dropFirst(newPrefix.count), as: UTF8.self)
    }

    // Bulk copies record the directory's route, which applies to its descendants too.
    func carriedPath(for relative: String) -> String {
        var component = relative[...]
        while true {
            if let destination = carriedPaths[Data(component.utf8)] {
                return destination + relative[component.endIndex...]
            }
            guard let separator = component.lastIndex(of: "/") else { return relative }
            component = component[..<separator]
        }
    }

    private func noteRecreatedEntry(_ source: URL, at target: URL) {
        recordDestination(source, target)
        if unverifiedMetadata == nil { unverifiedMetadata = PrefixTools.discardMetadataFailure(source, target) }
    }

    private func landing(forProfile profile: URL, under users: URL) -> URL {
        let name = profile.lastPathComponent
        let shared = name == "crossover" || name == "steamuser" || isWineUser(profile)
        return users.appending(path: shared ? "steamuser" : name)
    }

    private func isWineUser(_ profile: URL) -> Bool {
        wineUser != nil && profile.lastPathComponent.lowercased() == wineUser
    }

    private func merge(_ source: URL, into landing: URL) {
        if isBrokenLink(landing) { try? fm.removeItem(at: landing) }
        guard !escapes(landing) else {
            park(source, beside: landing)
            return
        }
        var landingIsDirectory: ObjCBool = false
        let occupied = fm.fileExists(
            atPath: landing.path(percentEncoded: false), isDirectory: &landingIsDirectory)

        guard directoryExists(source) else {
            if occupied {
                guard !landingIsDirectory.boolValue, !carried.contains(identity(of: landing)) else {
                    park(source, beside: landing)
                    return
                }
                try? fm.removeItem(at: landing)
            }
            copy(source, to: landing)
            carried.insert(identity(of: landing))
            return
        }
        if !occupied {
            attempt(source) {
                try fm.createDirectory(at: landing, withIntermediateDirectories: true)
            }
            carried.insert(identity(of: landing))
        } else if !landingIsDirectory.boolValue {
            park(source, beside: landing)
            return
        } else if carried.contains(identity(of: landing)) {
            park(source, beside: landing)
            return
        }
        noteRecreatedEntry(source, at: landing)
        for entry in realEntries(in: source) {
            merge(entry, into: landing.appending(path: entry.lastPathComponent))
        }
        pendingLinks.append((from: source, to: landing))
    }

    private func park(_ source: URL, beside landing: URL) {
        let parent = landing.deletingLastPathComponent()
        // Each engine switch would park the other engine's copy again. Kept as carried, so a
        // later file of the same name is parked rather than put over it.
        if let same = family(of: landing).first(where: {
            fm.contentsEqual(atPath: source.path(percentEncoded: false), andPath: $0.path(percentEncoded: false))
        }) {
            skipped.append((source, same))
            recordDestination(source, same)
            carried.insert(identity(of: same))
            return
        }
        var name = landing.lastPathComponent + " BACKUP"
        var next = 2
        while fm.fileExists(atPath: parent.appending(path: name).path(percentEncoded: false)) {
            name = landing.lastPathComponent + " BACKUP \(next)"
            next += 1
        }
        let parked = parent.appending(path: name)
        copy(source, to: parked)
        carried.insert(identity(of: parked))
    }

    // The name and its parked copies, "Name BACKUP", "Name BACKUP 2" and "Name BACKUP BACKUP".
    private func family(of landing: URL) -> [URL] {
        let parent = landing.deletingLastPathComponent()
        let suffix = #/( BACKUP( \d+)?)+$/#
        let root = landing.lastPathComponent.replacing(suffix, with: "")
        let names = (try? fm.contentsOfDirectory(atPath: parent.path(percentEncoded: false))) ?? []
        return names.filter { name in
            name == root
                || (name.hasPrefix(root) && name.dropFirst(root.count).wholeMatch(of: suffix) != nil)
        }.map { parent.appending(path: $0) }
    }

    // realpath gives the name on disk, so the volume's own folding decides which names are one
    // file, including folds lowercased() misses. Lowercased too: on a volume that keeps names
    // apart, a false match only parks a copy.
    private func identity(of landing: URL) -> String {
        let path = landing.path(percentEncoded: false)
        var onDisk = landing.deletingLastPathComponent().resolvingSymlinksInPath()
            .appending(path: landing.lastPathComponent).path(percentEncoded: false)
        if let resolved = realpath(path, nil) {
            onDisk = String(cString: resolved)
            free(resolved)
        }
        return onDisk.precomposedStringWithCanonicalMapping.lowercased()
    }

    private func isBrokenLink(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey])
        guard values?.isSymbolicLink == true else { return false }
        return !fm.fileExists(atPath: url.path(percentEncoded: false))
    }

    private func escapes(_ landing: URL) -> Bool {
        let values = try? landing.resourceValues(forKeys: [.isSymbolicLinkKey])
        guard values?.isSymbolicLink == true else { return false }
        let inside = fresh.resolvingSymlinksInPath().pathComponents
        return !landing.resolvingSymlinksInPath().pathComponents.starts(with: inside)
    }

    private func directoryExists(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        let found = fm.fileExists(
            atPath: url.path(percentEncoded: false), isDirectory: &isDirectory)
        return found && isDirectory.boolValue
    }

    private func realEntries(in url: URL) -> [URL] {
        guard directoryExists(url) else { return [] }
        var found: [URL] = []
        attempt(url) {
            found = try fm.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: []
            )
        }
        return found
            .filter { entry in
                (try? entry.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink != true
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func carryLinks(from old: URL, to fresh: URL) {
        guard directoryExists(old) else { return }
        var entries: [URL] = []
        attempt(old) {
            entries = try fm.contentsOfDirectory(
                at: old, includingPropertiesForKeys: [.isSymbolicLinkKey], options: [])
        }
        for entry in entries {
            let values = try? entry.resourceValues(forKeys: [.isSymbolicLinkKey])
            guard values?.isSymbolicLink == true else { continue }
            let landing = fresh.appending(path: entry.lastPathComponent)
            guard !fm.fileExists(atPath: landing.path(percentEncoded: false)),
                  let points = try? fm.destinationOfSymbolicLink(atPath: entry.path(percentEncoded: false))
            else {
                skipped.append((entry, landing))
                continue
            }
            attempt(entry) {
                try fm.createSymbolicLink(atPath: landing.path(percentEncoded: false),
                                          withDestinationPath: points)
            }
            noteRecreatedEntry(entry, at: landing)
        }
    }
}
