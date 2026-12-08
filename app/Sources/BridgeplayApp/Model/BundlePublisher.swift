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
        let before = try fingerprints(liveUnit)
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
        let stagedContent = try fingerprints(stagedUnit).content
        guard stagedContent == before.content else {
            logMismatch("clone", expected: before.content, actual: stagedContent)
            throw changed
        }
        let original = before.owned

        // Checks of Steam's own files (its insert, for one) belong here, on the clone: the
        // exchange only goes ahead if Steam still matches it.
        try prepare(candidate)
        let journal = Journal(original: original, candidate: try fingerprint(stagedUnit))
        try atomicReplace(work.appending(path: journalName), with: JSONEncoder().encode(journal), step: SteamInstaller.step)
        // An update that finished while the copy was signed is caught before it is displaced.
        let liveBeforeSwap = try fingerprint(liveUnit)
        guard liveBeforeSwap == original else {
            logMismatch("before swap", expected: original, actual: liveBeforeSwap)
            throw changed
        }
        guard steamClosed() else { throw SteamInstaller.ClientStarted() }
        guard liveIsSteam() else {
            AppLog.note("install: Steam bundle was replaced before swap")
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
        // since what a second exchange brings out may have changed too.
        let displaced = try? fingerprint(stagedUnit)
        let stillSteam = liveIsSteam()
        guard displaced != original || !stillSteam else { return }
        if displaced != original {
            logMismatch("after swap", expected: original, actual: displaced)
        } else {
            AppLog.note("install: Steam bundle was replaced during swap")
        }
        keep = true
        // A Steam started meanwhile runs from the signed bundle; swapping under it is worse.
        guard steamClosed() else {
            AppLog.note("install: Steam changed while it was being prepared and has started since, so the signed copy stays")
            throw changed
        }
        if let failure = exchange() {
            AppLog.note("install: putting the changed Steam back failed (\(String(cString: strerror(failure))))")
            throw SteamInstaller.revertFailed(changed, WriteRefused(path: app.path, errno: failure))
        }
        throw changed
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

    // Each entry by relative path: its type and content (a file's digest, a link's target),
    // mode, flags, ACL, extended attributes and owner. Times are left out.
    static func fingerprint(_ root: URL) throws -> [String: String] {
        try fingerprints(root).owned
    }

    // `owned` adds each entry's owner and group to `content`.
    static func fingerprints(_ root: URL) throws -> (owned: [String: String], content: [String: String]) {
        let files = FileManager.default
        guard let entries = files.enumerator(atPath: root.path) else { throw SteamInstaller.ClientStarted() }
        var content: [String: String] = [:], owned: [String: String] = [:]
        func add(_ path: String, _ value: String, _ full: String) throws {
            var info = stat()
            guard lstat(full, &info) == 0 else { throw SteamInstaller.ClientStarted() }
            content[path] = value
            owned[path] = value + " o\(info.st_uid):\(info.st_gid)"
        }
        try add(".", try metadata(root.path), root.path)
        for case let path as String in entries {
            let url = root.appending(path: path)
            let attributes = try files.attributesOfItem(atPath: url.path)
            let value: String
            switch attributes[.type] as? FileAttributeType {
            case .typeRegular: value = try Digest.sha256(of: url)
            case .typeSymbolicLink: value = try "@" + files.destinationOfSymbolicLink(atPath: url.path)
            case .typeDirectory: value = "/"
            default: throw SteamInstaller.ClientStarted()
            }
            try add(path, value + " " + (try metadata(url.path)), url.path)
        }
        return (owned, content)
    }

    // The system tags new files with com.apple.provenance and updates com.apple.macl on
    // clones and atomic exchanges, so either may differ without Steam having changed.
    private static let ignoredAttributes: Set<String> = [
        "com.apple.provenance",
        "com.apple.macl",
    ]

    // APFS tracks bookmarks and Dock/Finder aliases per inode with UF_TRACKED, which
    // clonefileat clears on the clone.
    private static let ignoredFlags: UInt32 = UInt32(UF_TRACKED)

    private static func logMismatch(_ phase: String, expected: [String: String], actual: [String: String]?) {
        guard let actual else {
            AppLog.note("install: bundle fingerprint unreadable (\(phase))")
            return
        }
        for key in Set(expected.keys).union(actual.keys).sorted() {
            if expected[key] != actual[key] {
                AppLog.note("install: bundle mismatch (\(phase)) at \(key): expected=\(expected[key] ?? "missing") actual=\(actual[key] ?? "missing")")
                return
            }
        }
    }

    private static func metadata(_ path: String) throws -> String {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw SteamInstaller.ClientStarted() }
        var parts = [String(info.st_mode & 0o7777, radix: 8), String(info.st_flags & ~ignoredFlags, radix: 16)]
        if let acl = acl_get_link_np(path, ACL_TYPE_EXTENDED) {
            if let text = acl_to_text(acl, nil) {
                parts.append(String(cString: text).replacingOccurrences(of: "\n", with: ";"))
                acl_free(UnsafeMutableRawPointer(text))
            }
            acl_free(UnsafeMutableRawPointer(acl))
        }
        let size = listxattr(path, nil, 0, XATTR_NOFOLLOW)
        if size > 0 {
            var names = [CChar](repeating: 0, count: size)
            let read = listxattr(path, &names, size, XATTR_NOFOLLOW)
            if read > 0 {
                let list = names[..<read].split(separator: 0).map { String(cString: Array($0) + [0]) }
                for name in list.sorted() where !ignoredAttributes.contains(name) {
                    let length = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
                    var value = [UInt8](repeating: 0, count: max(length, 0))
                    if length > 0 { _ = getxattr(path, name, &value, length, 0, XATTR_NOFOLLOW) }
                    parts.append(name + "=" + Digest.sha256(of: Data(value)))
                }
            }
        }
        return parts.joined(separator: " ")
    }
}
