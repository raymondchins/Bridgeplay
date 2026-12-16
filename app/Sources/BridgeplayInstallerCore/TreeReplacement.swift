import Darwin
import Foundation

/// Crash-safe replacement of a folder by a staged one, shared with Install.command through the
/// same journal (installer/replace-tree.c is the C side). The caller holds the target's lock.
///
/// The transaction folder `T` sits beside the target. `begin` recovers any earlier `T`, then
/// creates it (0700) for the caller to stage and verify `T/new`. `commit` writes `T/journal`
/// atomically (target, keep, inode of `new`, inode of the old target or 0), then rolls forward.
/// `recover` reads only that journal:
/// - no journal: staging never finished, so `T` goes and the target was never touched;
/// - the target holds `new`: committed;
/// - the target holds the old tree (or is missing between the fallback's renames): publish `new`
///   by an exclusive rename, an atomic swap or, without RENAME_SWAP, old to `T/old` then new;
/// - anything else replaced the target since: leave it and drop the transaction.
/// After a commit the old tree goes to `keep` if one is named (best effort), then `T` is removed,
/// journal first. Every rename is relative to the pinned parent and never follows a link. It
/// refuses a link or non-folder at `T`, the target, `keep` or `T/new`, a `T` that is not this
/// user's private folder, and a malformed journal.
enum TreeReplacement {
    enum Outcome: Equatable { case none, committed, abandoned }

    /// `<parent>/.<name>.replace-<uid>`, the one name both installers use for a target.
    static func transaction(for target: URL) -> URL {
        target.deletingLastPathComponent().appending(path: ".\(target.lastPathComponent).replace-\(geteuid())")
    }

    static func begin(_ txn: URL) throws {
        _ = try recover(txn)
        let handle = try Handle(txn)
        defer { handle.close() }
        guard mkdirat(handle.parent, handle.name, 0o700) == 0 else { throw posix(handle.name) }
    }

    @discardableResult
    static func commit(_ txn: URL, target: String, keep: String? = nil, firstInstall: Bool = false) throws -> Outcome {
        let handle = try Handle(txn)
        guard valid(target), keep.map(valid) ?? true, handle.owns(target) else {
            handle.close()
            throw InstallerError.invalidDestination
        }
        defer { handle.close() }
        guard try handle.openDirectory() else { throw InstallerError.invalidDestination }
        guard let new = try directory(handle.dir, "new") else { throw InstallerError.invalidDestination }
        let old = try directory(handle.parent, target) ?? 0
        if firstInstall, old != 0 { return .abandoned }
        if let keep { _ = try directory(handle.parent, keep) }
        let journal = Journal(target: target, keep: keep, new: new, old: old)
        let text = Data(journal.text.utf8)
        unlinkat(handle.dir, "journal.tmp", 0)
        let fd = openat(handle.dir, "journal.tmp", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw posix("journal") }
        let written = text.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        let synced = fsync(fd) == 0
        Darwin.close(fd)
        guard written == text.count, synced,
              renameatx_np(handle.dir, "journal.tmp", handle.dir, "journal", UInt32(RENAME_EXCL)) == 0 else {
            throw posix("journal")
        }
        fsync(handle.dir)
        return try roll(handle, journal)
    }

    @discardableResult
    static func recover(_ txn: URL) throws -> Outcome {
        let handle = try Handle(txn)
        defer { handle.close() }
        guard try handle.openDirectory() else { return .none }
        let fd = openat(handle.dir, "journal", O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 {
            guard errno == ENOENT else { throw posix("journal") }
            try discard(handle)
            return .none
        }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            Darwin.close(fd)
            throw InstallerError.invalidDestination
        }
        var buffer = [UInt8](repeating: 0, count: 2048)
        let count = read(fd, &buffer, buffer.count - 1)
        Darwin.close(fd)
        guard count > 0, count == info.st_size, let journal = Journal(String(decoding: buffer[..<count], as: UTF8.self)),
              handle.owns(journal.target) else {
            throw InstallerError.invalidInstallation("The record of an interrupted replacement is damaged.")
        }
        return try roll(handle, journal)
    }

    // MARK: - Steps

    private static func roll(_ handle: Handle, _ journal: Journal) throws -> Outcome {
        let live = try directory(handle.parent, journal.target)
        let hasNew = try directory(handle.dir, "new") == journal.new
        let aside = try directory(handle.dir, "old")
        let hasOld = journal.old != 0 && aside == journal.old
        var committed = false
        if live == journal.new {
            committed = true
        } else if live != nil && journal.target == "Steam.app" {
            // Older installers could journal a Steam copy that appeared during staging.
            try discard(handle)
            return .abandoned
        } else if live == (journal.old == 0 ? nil : journal.old) {
            if hasNew {
                try place(handle.dir, "new", handle.parent, journal.target, aside: "old", in: handle.dir, exists: live != nil)
                committed = true
            }
        } else if live == nil, hasOld {
            // Stopped between the two renames of the fallback. Without T/old the target was
            // removed on purpose, so nothing comes back.
            if hasNew {
                try publishFallback(handle.dir, handle.parent, journal.target)
                committed = true
            } else if try directory(handle.dir, "publishing") == nil {
                try rename(handle.dir, "old", handle.parent, journal.target, RENAME_EXCL)
            }
        }
        // Otherwise someone replaced the target since: leave it and drop this transaction.
        if committed { keepOld(handle, journal) }
        try discard(handle)
        return committed ? .committed : .abandoned
    }

    /// Best effort: the target already holds the new tree, so a failure only loses the backup.
    private static func keepOld(_ handle: Handle, _ journal: Journal) {
        guard let keep = journal.keep, journal.old != 0 else { return }
        do {
            let kept = try directory(handle.parent, keep)
            if kept == journal.old { return }
            let source = try ["new", "old"].first { try directory(handle.dir, $0) == journal.old }
            guard let source else { return }
            try place(handle.dir, source, handle.parent, keep, aside: "older", in: handle.dir, exists: kept != nil)
        } catch {
            InstallerLog.write("The previous copy was not kept: \(error)")
        }
    }

    /// Puts FROM at TO. Without RENAME_SWAP (HFS+), TO goes to ASIDE first; the journal finishes it.
    private static func place(_ fromDir: Int32, _ from: String, _ toDir: Int32, _ to: String,
                              aside: String, in asideDir: Int32, exists: Bool) throws {
        guard exists else { return try rename(fromDir, from, toDir, to, RENAME_EXCL) }
        if renameatx_np(fromDir, from, toDir, to, UInt32(RENAME_SWAP)) == 0 { return }
        guard errno == ENOTSUP else { throw posix(to) }
        try rename(toDir, to, asideDir, aside, RENAME_EXCL)
        if aside == "old" { return try publishFallback(fromDir, toDir, to) }
        try rename(fromDir, from, toDir, to, RENAME_EXCL)
    }

    // Mark intent before rename so even a crash immediately after it respects a later deletion.
    private static func publishFallback(_ dir: Int32, _ parent: Int32, _ target: String) throws {
        if mkdirat(dir, "publishing", 0o700) != 0 {
            guard errno == EEXIST, try directory(dir, "publishing") != nil else { throw posix("publishing") }
        }
        fsync(dir)
        try rename(dir, "new", parent, target, RENAME_EXCL)
    }

    /// The journal goes first, so a `T` left half-removed reads as unfinished staging next time.
    private static func discard(_ handle: Handle) throws {
        guard unlinkat(handle.dir, "journal", 0) == 0 || errno == ENOENT else { throw posix("journal") }
        fsync(handle.dir)
        let path = handle.parentURL.appending(path: handle.name)
        if InstallerService.canDiscardTree(path), (try? FileManager.default.removeItem(at: path)) != nil { return }
        // Someone else's files are inside. Keep them under a name nothing reads again.
        let kept = "\(handle.name).kept-\(String(format: "%08x", arc4random()))"
        try rename(handle.parent, handle.name, handle.parent, kept, RENAME_EXCL)
    }

    // MARK: - Helpers

    private final class Handle {
        let parent: Int32
        let parentURL: URL
        let name: String
        var dir: Int32 = -1

        init(_ txn: URL) throws {
            name = txn.lastPathComponent
            guard TreeReplacement.valid(name) else { throw InstallerError.invalidDestination }
            parentURL = txn.deletingLastPathComponent().resolvingSymlinksInPath()
            parent = open(parentURL.path, O_RDONLY | O_DIRECTORY)
            guard parent >= 0 else { throw TreeReplacement.posix(parentURL.path) }
        }

        /// `T` is named for its target, `.TARGET.replace-UID`, so a journal can only act on that target.
        func owns(_ target: String) -> Bool { name == ".\(target).replace-\(geteuid())" }

        /// Opens `T` without following a link: false when absent, an error unless it is this user's private folder.
        func openDirectory() throws -> Bool {
            var info = stat()
            if fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                if errno == ENOENT { return false }
                throw TreeReplacement.posix(name)
            }
            guard (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == geteuid(), (info.st_mode & 0o077) == 0 else {
                throw InstallerError.invalidDestination
            }
            dir = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard dir >= 0 else { throw TreeReplacement.posix(name) }
            return true
        }

        func close() {
            if dir >= 0 { Darwin.close(dir) }
            Darwin.close(parent)
        }
    }

    private struct Journal {
        let target: String
        let keep: String?
        let new: UInt64
        let old: UInt64

        init(target: String, keep: String?, new: UInt64, old: UInt64) {
            (self.target, self.keep, self.new, self.old) = (target, keep, new, old)
        }

        init?(_ text: String) {
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            guard lines.count >= 5, ["bridgeplay-replace 1", "bridgeplay-replace 2"].contains(lines[0]),
                  lines[1].hasPrefix("target "), lines[2].hasPrefix("keep "),
                  lines[3].hasPrefix("new "), lines[4].hasPrefix("old "),
                  let new = UInt64(lines[3].dropFirst(4)), new != 0,
                  let old = UInt64(lines[4].dropFirst(4)) else { return nil }
            let target = String(lines[1].dropFirst(7)), keep = String(lines[2].dropFirst(5))
            guard TreeReplacement.valid(target), keep == "-" || TreeReplacement.valid(keep) else { return nil }
            self.init(target: target, keep: keep == "-" ? nil : keep, new: new, old: old)
            // The whole record, nothing more, so a damaged or appended journal is refused.
            guard record(header: lines[0]) == text else { return nil }
        }

        // Version 1 readers ignore the publication marker and can undo a later deletion.
        var text: String { record(header: old == 0 ? "bridgeplay-replace 1" : "bridgeplay-replace 2") }

        private func record(header: String) -> String {
            "\(header)\ntarget \(target)\nkeep \(keep ?? "-")\nnew \(new)\nold \(old)\n"
        }
    }

    /// The inode of a real folder, nil when absent, an error for a link or a file.
    private static func directory(_ dir: Int32, _ name: String) throws -> UInt64? {
        var info = stat()
        if fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return nil }
            throw posix(name)
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR else { throw InstallerError.invalidDestination }
        return info.st_ino
    }

    private static func rename(_ fromDir: Int32, _ from: String, _ toDir: Int32, _ to: String, _ flags: Int32) throws {
        guard renameatx_np(fromDir, from, toDir, to, UInt32(flags)) == 0 else { throw posix(to) }
    }

    fileprivate static func valid(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("/") && name != "." && name != ".." && name.utf8.count <= 255
    }

    fileprivate static func posix(_ what: String) -> Error {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO, userInfo: [NSLocalizedFailureReasonErrorKey: what])
    }
}
