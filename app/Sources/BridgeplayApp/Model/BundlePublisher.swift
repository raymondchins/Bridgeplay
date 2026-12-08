import Darwin
import Foundation

// Publishes a changed copy of Steam.app with one atomic exchange (renameatx_np RENAME_SWAP),
// so Steam on disk is always the whole old bundle or the whole new one, whatever happens to
// this process. Nothing has to be put back after a crash; what one can leave behind is the
// staging folder, which has a fixed name so the next run finds and removes it.
//
// Names are looked up once, relative to folders opened without following links. The copy is
// a clone of the live bundle, and after the exchange the bundle that came out must match that
// clone as it was before signing; anything that changed Steam in between is swapped back in.
//
// A volume that can't exchange directories (HFS+, exFAT, network shares) is refused before
// anything is copied: there is no way to replace a bundle there without a moment where Steam
// is half written.
enum BundlePublisher {
    struct Unsupported: LocalizedError {
        var errorDescription: String? {
            StepFailure(step: SteamInstaller.step, detail: Self.detail).errorDescription
        }

        static var detail: String {
            String(localized: "Steam is on a volume that cannot safely replace its signed bundle. Move Steam to a volume that supports atomic directory exchange.")
        }
    }

    // Asks the volume itself. HFS+ swaps nothing and doesn't mark the capability valid, so only
    // a valid, set bit counts; a volume that can't be asked is left to the exchange to decide.
    static func swapSupported(_ folder: URL) -> Bool {
        var volume = statfs()
        guard statfs(folder.path(percentEncoded: false), &volume) == 0 else { return true }
        let root = withUnsafeBytes(of: volume.f_mntonname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_CAPABILITIES)
        struct Reply { var length: UInt32 = 0; var capabilities = vol_capabilities_attr_t() }
        var reply = Reply()
        guard getattrlist(root, &request, &reply, MemoryLayout<Reply>.size, 0) == 0 else { return true }
        let index = Int(VOL_CAPABILITIES_INTERFACES)
        let bit = UInt32(VOL_CAP_INT_RENAME_SWAP)
        let set = withUnsafeBytes(of: reply.capabilities.capabilities) { $0.bindMemory(to: UInt32.self)[index] }
        let valid = withUnsafeBytes(of: reply.capabilities.valid) { $0.bindMemory(to: UInt32.self)[index] }
        return valid & bit != 0 && set & bit != 0
    }

    // Per account, so one account's crash never blocks another's update of a shared Steam.
    static func stagingName(for app: String, uid: uid_t = getuid()) -> String {
        ".bridgeplay-signing-\(uid)-\(app)"
    }

    // Written beside the staged bundle just before the exchange: what came out of Steam must
    // be `original`, and what Bridgeplay put in is `candidate`. Anything else found there after
    // a crash is a Steam that changed meanwhile, and it is kept rather than deleted.
    private struct Journal: Codable {
        var original: [String: String]
        var candidate: [String: String]
    }

    private static let journalName = "journal.json"

    // Where a publish stages: beside Steam, or, when Steam's folder is read-only, under the
    // TemporaryItems folder macOS keeps on Steam's volume. Both names are fixed per account,
    // so the next run finds what a crash left.
    static func stagingFolder(for app: URL, beside: Bool) throws -> URL {
        let name = stagingName(for: app.lastPathComponent)
        if beside { return app.deletingLastPathComponent().appending(path: name) }
        // One TemporaryItems serves the whole volume, so the name also carries Steam's path.
        let tag = Digest.sha256(of: Data(app.path.utf8)).prefix(12)
        let probe = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                appropriateFor: app, create: true)
        defer { try? FileManager.default.removeItem(at: probe) }
        return probe.deletingLastPathComponent().appending(path: "\(name)-\(tag)")
    }

    // What an interrupted run of this account left in either staging place.
    static func removeStaleStaging(of app: URL, keepIn: URL, strict: Bool = false) throws {
        let app = app.resolvingSymlinksInPath()
        for beside in [true, false] {
            guard let work = try? stagingFolder(for: app, beside: beside) else { continue }
            try removeStale(work, bundle: app.lastPathComponent, keepIn: beside ? nil : keepIn, strict: strict)
        }
    }

    private static func removeStale(_ work: URL, bundle: String, keepIn: URL?, strict: Bool) throws {
        var info = stat()
        guard fstatat(AT_FDCWD, work.path, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return }
        do {
            guard info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFDIR else {
                throw WriteRefused(path: work.path, remedy: .otherAccount)
            }
            let journalFile = work.appending(path: journalName)
            var journalInfo = stat()
            let journalFound = fstatat(AT_FDCWD, journalFile.path, &journalInfo, AT_SYMLINK_NOFOLLOW) == 0
            // Only a journal that is certainly absent lets the folder go: any other lookup error
            // may hide one that names a displaced Steam.
            guard journalFound || errno == ENOENT else {
                keepAside(work, in: keepIn)
                return
            }
            if journalFound {
                // A journal that can't be read can't vouch for what was displaced.
                guard let data = try? Data(contentsOf: journalFile),
                      let journal = try? JSONDecoder().decode(Journal.self, from: data) else {
                    keepAside(work, in: keepIn)
                    return
                }
                // The journal names the exchanged unit: the bundle, or its Contents.
                let bundle = work.appending(path: bundle)
                let unit = journal.original.keys.contains("Contents") ? bundle : bundle.appending(path: "Contents")
                let staged = try? fingerprint(unit)
                if staged != journal.original, staged != journal.candidate {
                    keepAside(work, in: keepIn)
                    return
                }
            }
            AppLog.note("install: removing \(work.path), left by an interrupted update")
            try WriteRefused.catching(work.path) { try FileManager.default.removeItem(at: work) }
        } catch {
            AppLog.note("install: could not clear \(work.path): \(error.localizedDescription)")
            if strict { throw error }
        }
    }

    // A Steam that changed while it was being replaced is moved out of the way, never deleted:
    // beside the staging folder, or into `folder` when that sits where macOS empties itself.
    private static func keepAside(_ work: URL, in folder: URL?) {
        let stamp = Int(Date().timeIntervalSince1970)
        let kept = folder.map { $0.appending(path: "kept-steam-\(stamp)") }
            ?? work.deletingLastPathComponent().appending(path: work.lastPathComponent + "-kept-\(stamp)")
        do {
            try FileManager.default.createDirectory(at: kept.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: work, to: kept)
            AppLog.note("install: Steam changed during an update; the version it replaced is kept at \(kept.path)")
        } catch {
            AppLog.note("install: Steam changed during an update; the version it replaced is at \(work.path)")
        }
    }

    static func publish(
        _ app: URL, steamClosed: () -> Bool,
        swapSupported: (URL) -> Bool = swapSupported,
        keepIn: URL = SupportPaths.support,
        check: (URL) throws -> Void = { _ in },
        _ prepare: (URL) throws -> Void
    ) throws {
        let files = FileManager.default
        let app = app.resolvingSymlinksInPath()
        let folder = app.deletingLastPathComponent()
        let name = app.lastPathComponent
        guard swapSupported(folder) else { throw Unsupported() }
        guard steamClosed() else { throw SteamInstaller.ClientStarted() }

        let parent = try openFolder(folder.path, in: AT_FDCWD, name: folder.path)
        defer { close(parent) }
        // An owner without write access to the parent folder exchanges Contents instead.
        let publishBundle = faccessat(parent, ".", W_OK, AT_EACCESS) == 0
        try removeStaleStaging(of: app, keepIn: keepIn, strict: true)
        let work = try stagingFolder(for: app, beside: publishBundle)
        try WriteRefused.catching(work.path) {
            try files.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        var keep = false
        defer { if keep { keepAside(work, in: publishBundle ? nil : keepIn) } else { try? files.removeItem(at: work) } }
        let stage = try openFolder(work.path, in: AT_FDCWD, name: work.path)
        defer { close(stage) }
        // The exchanged unit: the whole bundle, or its Contents when the parent is read-only.
        let liveFolder = publishBundle ? dup(parent) : try openFolder(name, in: parent, name: app.path)
        defer { close(liveFolder) }
        guard try sameVolume(liveFolder, stage) else { throw Unsupported() }
        let liveUnit = publishBundle ? app : app.appending(path: "Contents")
        // In Contents mode the exchange goes through an open bundle, which must still be Steam.
        func liveIsSteam() -> Bool {
            guard !publishBundle else { return true }
            var open = stat(), named = stat()
            return fstat(liveFolder, &open) == 0 && fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0
                && open.st_dev == named.st_dev && open.st_ino == named.st_ino
        }
        let changed = StepFailure(step: SteamInstaller.step,
                                  detail: String(localized: "Steam’s bundle changed while Bridgeplay was preparing the update."),
                                  retryable: true)

        // Steam as it is, owners included; the clone has this account's, so it is compared
        // without them.
        let before = try read(liveUnit)
        if clonefileat(parent, name, stage, name, UInt32(CLONE_NOFOLLOW | CLONE_ACL)) != 0 {
            let cloneError = errno
            guard cloneError == ENOTSUP || cloneError == EXDEV else {
                throw WriteRefused(path: app.path, errno: cloneError)
            }
            try files.copyItem(at: app, to: work.appending(path: name))
        }
        let candidate = work.appending(path: name)
        try check(candidate)

        let liveName = publishBundle ? name : "Contents"
        let stagedFolder = publishBundle ? dup(stage) : try openFolder(name, in: stage, name: candidate.path)
        defer { close(stagedFolder) }
        let stagedUnit = publishBundle ? candidate : candidate.appending(path: "Contents")
        guard same(before.content, try read(stagedUnit).content, "the copy of \(liveUnit.path)") else { throw changed }
        let original = before.owned

        // Checks of Steam's own files (its insert, for one) belong here, on the clone: the
        // exchange only goes ahead if Steam still matches it.
        try prepare(candidate)
        let journal = Journal(original: original, candidate: try read(stagedUnit).owned)
        try atomicReplace(work.appending(path: journalName), with: JSONEncoder().encode(journal), step: SteamInstaller.step)
        // An update that finished while the copy was signed is caught before it is displaced.
        guard same(original, try read(liveUnit).owned, "\(liveUnit.path) before the exchange") else { throw changed }
        guard steamClosed() else { throw SteamInstaller.ClientStarted() }
        guard liveIsSteam() else {
            AppLog.note("install: \(app.path) is no longer the bundle that was copied")
            throw changed
        }

        func exchange() -> Int32? {
            renameatx_np(stagedFolder, liveName, liveFolder, liveName, UInt32(RENAME_SWAP)) == 0 ? nil : errno
        }
        if let failure = exchange() {
            if failure == ENOTSUP || failure == EINVAL || failure == EXDEV { throw Unsupported() }
            throw WriteRefused(path: liveUnit.path, errno: failure)
        }
        // stagedUnit now holds what was live. Anything other than Steam as first read means it
        // changed after it was copied: that version goes back, and nothing staged is deleted,
        // since what a second exchange brings out may have changed too. One that can't be read
        // can't be vouched for either, so it goes back the same way.
        func putBack(_ error: Error) throws -> Never {
            keep = true
            // A Steam started meanwhile runs from the signed bundle; swapping under it is worse.
            guard steamClosed() else {
                AppLog.note("install: Steam changed or couldn't be checked, and has started since, so the signed copy stays")
                throw error
            }
            if let failure = exchange() {
                AppLog.note("install: putting the earlier Steam back failed (\(String(cString: strerror(failure))))")
                let cause = (error as? Unreadable)?.failure ?? error
                throw SteamInstaller.revertFailed(cause, WriteRefused(path: app.path, errno: failure))
            }
            throw error
        }
        let displaced: [String: String]
        do { displaced = try read(stagedUnit).owned } catch { try putBack(error) }
        guard same(original, displaced, "\(liveUnit.path) taken out by the exchange") else { try putBack(changed) }
        guard liveIsSteam() else {
            AppLog.note("install: \(app.path) is no longer the bundle that was copied")
            try putBack(changed)
        }
    }

    // Steam's bundle, or a part of it, that couldn't be read for the check. It is not a Steam
    // that changed: the log names the path and the reason.
    struct Unreadable: LocalizedError {
        let path: String
        let reason: String

        init(path: String, reason: String) {
            self.path = path
            self.reason = reason
        }

        init(path: String, errno code: Int32) {
            self.init(path: path, reason: String(cString: strerror(code)))
        }

        var failure: StepFailure {
            StepFailure(step: SteamInstaller.step,
                        detail: String(localized: "Bridgeplay couldn’t read Steam’s bundle to check it. The log names the file."))
        }

        var errorDescription: String? { failure.errorDescription }
    }

    // A fingerprint for publish: a read error is logged where it happened.
    private static func read(_ unit: URL) throws -> (owned: [String: String], content: [String: String]) {
        do {
            return try fingerprints(unit)
        } catch let error as Unreadable {
            AppLog.note("install: could not read \(error.path) to check Steam: \(error.reason)")
            throw error
        }
    }

    // Whether two fingerprints match; if not, the log says where they first differ.
    static func same(_ expected: [String: String], _ found: [String: String], _ what: String) -> Bool {
        guard expected != found else { return true }
        let differing = Set(expected.keys).union(found.keys).sorted().filter { expected[$0] != found[$0] }
        let path = differing[0]
        AppLog.note("install: \(what) differs at \(path) (\(differing.count) entries in all): "
            + "was \(expected[path] ?? "absent"), now \(found[path] ?? "absent")")
        return false
    }

    private static func openFolder(_ path: String, in folder: Int32, name: String) throws -> Int32 {
        let fd = openat(folder, path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            let failure = errno
            if failure == ELOOP || failure == ENOTDIR {
                throw StepFailure(step: SteamInstaller.step, detail: String(localized: "Steam contains a signing path outside its application bundle. Repair or reinstall Steam before trying again."))
            }
            throw WriteRefused(path: name, errno: failure)
        }
        return fd
    }

    private static func sameVolume(_ a: Int32, _ b: Int32) throws -> Bool {
        var first = stat(), second = stat()
        guard fstat(a, &first) == 0, fstat(b, &second) == 0 else { throw Unsupported() }
        return first.st_dev == second.st_dev
    }

    // What a bundle is made of, by relative path: each entry's type, its content (a file's
    // digest, a link's target), its permission bits and the extended attributes that belong
    // to the signed payload. Only that, because macOS changes the rest on its own while Steam
    // is cloned and exchanged, and a check that sees those changes refuses every update:
    // - st_flags: clonefileat drops UF_TRACKED, which macOS sets on apps in /Applications,
    //   and the exchange can carry it across. No flag is part of what codesign seals.
    // - setuid, setgid and sticky bits: clonefileat clears setuid and setgid on the copy.
    //   Steam ships none, and signing doesn't need them.
    // - ACLs: they say who may open a file, not what is in it; codesign ignores them, and a
    //   copy made by another account or by the copyItem fallback needn't keep them.
    // - Times are left out too.
    // A changed, added or removed file, a changed link target or permission still shows.
    static func fingerprint(_ root: URL) throws -> [String: String] {
        try fingerprints(root).owned
    }

    // `owned` adds each entry's owner and group to `content`. Anything that can't be read
    // throws Unreadable, never a partial fingerprint.
    static func fingerprints(_ root: URL) throws -> (owned: [String: String], content: [String: String]) {
        var content: [String: String] = [:], owned: [String: String] = [:]
        func add(_ path: String) throws {
            let full = path == "." ? root.path : root.path + "/" + path
            var info = stat()
            guard lstat(full, &info) == 0 else { throw Unreadable(path: full, errno: errno) }
            let value: String
            var children: [String] = []
            switch info.st_mode & S_IFMT {
            case S_IFREG:
                do { value = try Digest.sha256(of: URL(filePath: full)) } catch {
                    throw Unreadable(path: full, reason: error.localizedDescription)
                }
            case S_IFLNK:
                // The target's raw bytes: decoded text would let two different targets compare
                // equal (invalid UTF-8, or another Unicode spelling of the same name).
                var target = [UInt8](repeating: 0, count: Int(PATH_MAX) + 1)
                let length = readlink(full, &target, target.count)
                guard length >= 0 else { throw Unreadable(path: full, errno: errno) }
                guard length < target.count else { throw Unreadable(path: full, reason: "link target too long") }
                value = "@" + target[..<length].map { String(format: "%02x", $0) }.joined()
            case S_IFDIR:
                value = "/"
                // FileManager's path enumerator skips a folder it can't open without saying so.
                do { children = try FileManager.default.contentsOfDirectory(atPath: full) } catch {
                    throw Unreadable(path: full, reason: error.localizedDescription)
                }
            default:
                throw Unreadable(path: full, reason: "not a file, folder or link")
            }
            var entry = value + " " + String(info.st_mode & 0o777, radix: 8) + (try payloadAttributes(full))
            // Keys compare as Swift strings, which equate two Unicode spellings of one name,
            // so a name that isn't ASCII also carries its bytes: a rename to another spelling shows.
            if path.utf8.contains(where: { $0 >= 0x80 }) {
                entry += " n" + path.utf8.map { String(format: "%02x", $0) }.joined()
            }
            content[path] = entry
            owned[path] = entry + " o\(info.st_uid):\(info.st_gid)"
            for child in children.sorted() { try add(path == "." ? child : path + "/" + child) }
        }
        try add(".")
        return (owned, content)
    }

    // The extended attributes that are part of the payload:
    // - com.apple.cs.*: codesign keeps the signature of a file that isn't Mach-O here, so a
    //   change to it is a change to what Steam's signature covers.
    // - com.apple.ResourceFork: file data; codesign refuses a bundle that has one.
    // Every other one is written by macOS itself, around a copy or an exchange or just because
    // Steam was opened: com.apple.macl, com.apple.quarantine, com.apple.FinderInfo,
    // com.apple.lastuseddate#PS, com.apple.metadata:*, com.apple.provenance and the like.
    private static func isPayloadAttribute(_ name: String) -> Bool {
        name.hasPrefix("com.apple.cs.") || name == "com.apple.ResourceFork"
    }

    private static func payloadAttributes(_ path: String) throws -> String {
        // macOS may add an attribute between sizing the list and reading it (ERANGE).
        var names: [CChar] = [], read = 0, tries = 0
        while true {
            let size = listxattr(path, nil, 0, XATTR_NOFOLLOW)
            guard size >= 0 else { throw Unreadable(path: path, errno: errno) }
            guard size > 0 else { return "" }
            names = [CChar](repeating: 0, count: size)
            read = listxattr(path, &names, size, XATTR_NOFOLLOW)
            if read >= 0 { break }
            tries += 1
            guard errno == ERANGE, tries < 5 else { throw Unreadable(path: path, errno: errno) }
        }
        let list = names[..<read].split(separator: 0).map { String(decoding: $0.map { UInt8(bitPattern: $0) }, as: UTF8.self) }
        var parts = ""
        for name in list.sorted() where isPayloadAttribute(name) {
            let length = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
            guard length >= 0 else { throw Unreadable(path: path, reason: "\(name): \(String(cString: strerror(errno)))") }
            var value = [UInt8](repeating: 0, count: length)
            if length > 0 {
                let got = getxattr(path, name, &value, length, 0, XATTR_NOFOLLOW)
                guard got == length else { throw Unreadable(path: path, reason: "\(name) changed size while it was read") }
            }
            parts += " " + name + "=" + Digest.sha256(of: Data(value))
        }
        return parts
    }
}
