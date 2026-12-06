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

    // What an interrupted run of this account left beside Steam.
    static func removeStaleStaging(of app: URL, strict: Bool = false) throws {
        let app = app.resolvingSymlinksInPath()
        let work = app.deletingLastPathComponent().appending(path: stagingName(for: app.lastPathComponent))
        var info = stat()
        guard fstatat(AT_FDCWD, work.path, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return }
        do {
            guard info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFDIR else {
                throw WriteRefused(path: work.path, remedy: .otherAccount)
            }
            if let data = try? Data(contentsOf: work.appending(path: journalName)),
               let journal = try? JSONDecoder().decode(Journal.self, from: data) {
                let staged = try? fingerprint(work.appending(path: app.lastPathComponent))
                if staged != journal.original, staged != journal.candidate {
                    keepAside(work)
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

    // A Steam that changed while it was being replaced is moved out of the way, never deleted.
    private static func keepAside(_ work: URL) {
        let kept = work.deletingLastPathComponent()
            .appending(path: work.lastPathComponent + "-kept-\(Int(Date().timeIntervalSince1970))")
        if (try? FileManager.default.moveItem(at: work, to: kept)) != nil {
            AppLog.note("install: Steam changed during an update; the version it replaced is kept at \(kept.path)")
        } else {
            AppLog.note("install: Steam changed during an update; the version it replaced is at \(work.path)")
        }
    }

    static func publish(
        _ app: URL, steamClosed: () -> Bool,
        swapSupported: (URL) -> Bool = swapSupported,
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
        let work: URL
        if publishBundle {
            try removeStaleStaging(of: app, strict: true)
            let staging = stagingName(for: name)
            guard mkdirat(parent, staging, 0o700) == 0 else {
                throw WriteRefused(path: folder.appending(path: staging).path, errno: errno)
            }
            work = folder.appending(path: staging)
        } else {
            // TemporaryItems on Steam's volume, which macOS empties itself after a crash.
            work = try files.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                 appropriateFor: app, create: true)
        }
        var keep = false
        defer { if keep { keepAside(work) } else { try? files.removeItem(at: work) } }
        let stage = try openFolder(work.path, in: AT_FDCWD, name: work.path)
        defer { close(stage) }
        // The exchanged unit: the whole bundle, or its Contents when the parent is read-only.
        let liveFolder = publishBundle ? dup(parent) : try openFolder(name, in: parent, name: app.path)
        defer { close(liveFolder) }
        guard try sameVolume(liveFolder, stage) else { throw Unsupported() }

        if clonefileat(parent, name, stage, name, UInt32(CLONE_NOFOLLOW)) != 0 {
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
        let original = try fingerprint(stagedUnit)

        // Checks of Steam's own files (its insert, for one) belong here, on the clone: the
        // exchange only goes ahead if Steam still matches it.
        try prepare(candidate)
        let journal = Journal(original: original, candidate: try fingerprint(stagedUnit))
        try atomicReplace(work.appending(path: journalName), with: JSONEncoder().encode(journal), step: SteamInstaller.step)
        guard steamClosed() else { throw SteamInstaller.ClientStarted() }

        func exchange() -> Int32? {
            renameatx_np(stagedFolder, liveName, liveFolder, liveName, UInt32(RENAME_SWAP)) == 0 ? nil : errno
        }
        if let failure = exchange() {
            if failure == ENOTSUP || failure == EINVAL || failure == EXDEV { throw Unsupported() }
            throw WriteRefused(path: app.appending(path: publishBundle ? "" : "Contents").path, errno: failure)
        }
        // stagedUnit now holds what was live. Anything other than the clone means Steam
        // changed after it was copied, and that version goes back.
        let displaced = try? fingerprint(stagedUnit)
        guard displaced != original else { return }
        let changed = StepFailure(step: SteamInstaller.step,
                                  detail: String(localized: "Steam’s bundle changed while Bridgeplay was preparing the update."),
                                  retryable: true)
        // A Steam started meanwhile runs from the signed bundle; swapping under it is worse.
        guard steamClosed() else {
            keep = true
            AppLog.note("install: Steam changed while it was being prepared and has started since, so the signed copy stays")
            throw changed
        }
        if let failure = exchange() {
            keep = true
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
    // mode, flags, ACL and extended attributes. Times and owner are left out: a clone has its
    // own, and only the content and permissions decide what Steam runs as.
    static func fingerprint(_ root: URL) throws -> [String: String] {
        let files = FileManager.default
        guard let entries = files.enumerator(atPath: root.path) else { throw SteamInstaller.ClientStarted() }
        var fingerprint: [String: String] = [".": try metadata(root.path)]
        for case let path as String in entries {
            let url = root.appending(path: path)
            let attributes = try files.attributesOfItem(atPath: url.path)
            let content: String
            switch attributes[.type] as? FileAttributeType {
            case .typeRegular: content = try Digest.sha256(of: url)
            case .typeSymbolicLink: content = try "@" + files.destinationOfSymbolicLink(atPath: url.path)
            case .typeDirectory: content = "/"
            default: throw SteamInstaller.ClientStarted()
            }
            fingerprint[path] = content + " " + (try metadata(url.path))
        }
        return fingerprint
    }

    // The system tags new files with com.apple.provenance, so a clone may carry one Steam lacks.
    private static let ignoredAttributes: Set<String> = ["com.apple.provenance"]

    private static func metadata(_ path: String) throws -> String {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw SteamInstaller.ClientStarted() }
        var parts = [String(info.st_mode & 0o7777, radix: 8), String(info.st_flags, radix: 16)]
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
