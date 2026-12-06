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
    static func stagingName(for app: String) -> String { ".bridgeplay-signing-\(app)" }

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

    // What an interrupted run left beside Steam. Only this account's is removed; another
    // account's may still be in use, and it isn't this account's to delete.
    static func removeStaleStaging(of app: URL, strict: Bool = false) throws {
        let app = app.resolvingSymlinksInPath()
        let folder = app.deletingLastPathComponent()
        let name = stagingName(for: app.lastPathComponent)
        var info = stat()
        guard fstatat(AT_FDCWD, folder.appending(path: name).path, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return }
        let path = folder.appending(path: name).path
        guard info.st_uid == getuid() else {
            AppLog.note("install: \(path) belongs to another account")
            if strict { throw WriteRefused(path: path, remedy: .otherAccount) }
            return
        }
        AppLog.note("install: removing \(path), left by an interrupted update")
        do {
            try FileManager.default.removeItem(atPath: path)
        } catch {
            if strict { throw WriteRefused(path: path, errno: WriteRefused.posixCode(of: error)) }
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
        defer { try? files.removeItem(at: work) }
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

        try prepare(candidate)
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

    // Contents by relative path: a file's digest, a link's target, "/" for a folder.
    static func fingerprint(_ root: URL) throws -> [String: String] {
        let files = FileManager.default
        guard let entries = files.enumerator(atPath: root.path) else { throw SteamInstaller.ClientStarted() }
        var fingerprint: [String: String] = [:]
        for case let path as String in entries {
            let url = root.appending(path: path)
            let attributes = try files.attributesOfItem(atPath: url.path)
            switch attributes[.type] as? FileAttributeType {
            case .typeRegular: fingerprint[path] = try Digest.sha256(of: url)
            case .typeSymbolicLink: fingerprint[path] = try "@" + files.destinationOfSymbolicLink(atPath: url.path)
            case .typeDirectory: fingerprint[path] = "/"
            default: throw SteamInstaller.ClientStarted()
            }
        }
        return fingerprint
    }
}
