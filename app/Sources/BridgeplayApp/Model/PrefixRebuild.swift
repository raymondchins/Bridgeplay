// Prefix rebuild feature, experimental, blah blah.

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
        progress: (RebuildPhase) -> Void = { _ in }
    ) throws -> URL? {
        try rebuild(
            prefix, runner: SupportPaths.clonedRoot(forBuild: tool.build, runners: runners),
            flavor: tool.tool.flavor, now: now, record: tool,
            progress: progress
        )
    }

    @discardableResult
    static func recreate(
        _ prefix: WinePrefix,
        runner: URL,
        flavor: CompatTool.Flavor = .fex,
        now: Date = .now,
        wineTimeout: DispatchTimeInterval = wineTimeLimit
    ) throws -> URL? {
        try rebuild(
            prefix, runner: runner, flavor: flavor, now: now,
            wineTimeout: wineTimeout)
    }

    // A wineboot whose wineserver died never exits. Slow runs on a loaded Mac take under a minute.
    private static let wineTimeLimit: DispatchTimeInterval = .seconds(300)

    private static func rebuild(
        _ prefix: WinePrefix, runner: URL, flavor: CompatTool.Flavor,
        now: Date, record: InstalledTool? = nil,
        wineTimeout: DispatchTimeInterval = wineTimeLimit,
        progress: (RebuildPhase) -> Void = { _ in }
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
        if !carry.lost.isEmpty {
            AppLog.note("rebuild \(prefix.appID) kept backup, did not carry: \(carry.lost.joined(separator: ", "))")
        }

        let rerun = InstallScriptMarkers.clear(
            userReg: fresh.appending(path: "user.reg"),
            installDirectory: PrefixStore.installDirectory(of: prefix))
        if !rerun.isEmpty {
            AppLog.note("rebuild \(prefix.appID) Steam will rerun: \(rerun.joined(separator: ", "))")
        }

        progress(.finishing)
        let previous = try swapPrefix(prefix, with: fresh, now: now, move: fm.moveItem(at:to:))
        if let record { try writeBuildRecord(record, for: prefix) }
        // A rebuild answers the crash the run script was tracking.
        try? fm.removeItem(at: prefix.root.appending(path: "notproton-switch"))
        // The old prefix always stays in Backups. Only the player moves it to the Trash there:
        // a late save write or a file the carry did not know about can still be in it.
        return previous
    }

    @discardableResult
    static func backUp(_ prefix: WinePrefix, now: Date = .now,
                       copy: (URL, URL) throws -> Void = FileManager.default.copyItem(at:to:)) throws -> URL {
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

        // A copy cut short by a crash is only a partial duplicate, and no other backup can be
        // running. It goes first, so its space counts as free.
        for name in (try? fm.contentsOfDirectory(atPath: prefix.root.plainPath)) ?? []
            where name.hasPrefix(".backup-") && UUID(uuidString: String(name.dropFirst(8))) != nil {
            discardBackupStaging(prefix.root.appending(path: name))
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
        let staging = prefix.root.appending(path: ".backup-\(UUID().uuidString)")
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { discardBackupStaging(staging) }
        let snapshot = staging.appending(path: "pfx")
        try copy(prefix.pfx, snapshot)
        // Refuses a slot that exists, and works on drives without an exclusive rename.
        do {
            try fm.moveItem(at: snapshot, to: slot)
        } catch {
            // A locked pfx folder gives a locked copy, which can't be moved.
            unlock(snapshot)
            try fm.moveItem(at: snapshot, to: slot)
        }
        return slot
    }

    // Leaves links' targets and files with another hard link alone: they can be outside the copy.
    private static func unlock(_ entry: URL) {
        let path = entry.path(percentEncoded: false)
        var info = stat()
        guard lstat(path, &info) == 0 else { return }
        let isFolder = info.st_mode & S_IFMT == S_IFDIR
        guard isFolder || info.st_nlink == 1 else { return }
        _ = lchflags(path, info.st_flags & ~UInt32(UF_IMMUTABLE | UF_APPEND))
        guard info.st_mode & S_IFMT != S_IFLNK else { return }
        if let none = acl_init(0) {
            acl_set_file(path, ACL_TYPE_EXTENDED, none)
            acl_free(UnsafeMutableRawPointer(none))
        }
        if isFolder { chmod(path, info.st_mode & 0o7777 | S_IRWXU) }
    }

    // The copy keeps Finder's Locked flag, access lists and read-only folders, and each stops it
    // being deleted.
    private static func discardBackupStaging(_ staging: URL) {
        let fm = FileManager.default
        if (try? fm.removeItem(at: staging)) != nil { return }
        unlock(staging)
        for case let entry as URL in fm.enumerator(at: staging, includingPropertiesForKeys: nil) ?? .init() {
            unlock(entry)
        }
        do {
            try fm.removeItem(at: staging)
        } catch {
            AppLog.note("partial backup left at \(staging.path(percentEncoded: false)): \(error)")
        }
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
        while (try? fm.attributesOfItem(atPath: slot.path(percentEncoded: false))) != nil {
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
    private let old: URL
    private let fresh: URL
    private let wineUser: String?
    private let fm = FileManager.default

    private(set) var lost: [String] = []

    private var carried: Set<String> = []

    private var pendingLinks: [(from: URL, to: URL)] = []

    init(from old: URL, to fresh: URL, wineUser: String? = nil) {
        self.old = old
        self.fresh = fresh
        self.wineUser = wineUser?.lowercased()
    }

    func userData() {
        let source = old.appending(path: "drive_c/users")
        let destination = fresh.appending(path: "drive_c/users")

        // Stock Wine's profile goes after steamuser's, so Steam Cloud's copy stays the live one.
        let real = realEntries(in: source).filter(directoryExists)
        let profiles = real.filter { !isWineUser($0) } + real.filter(isWineUser)
        for profile in profiles {
            merge(profile, into: landing(forProfile: profile, under: destination))
        }
        for link in pendingLinks { carryLinks(from: link.from, to: link.to) }
        carryLinks(from: source, to: destination)

        let registry = old.appending(path: "user.reg")
        guard fm.fileExists(atPath: registry.path(percentEncoded: false)) else { return }
        let landing = fresh.appending(path: "user.reg")
        try? fm.removeItem(at: landing)
        attempt(registry) { try fm.copyItem(at: registry, to: landing) }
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
        for name in names where !template.contains(name) {
            let stray = source.appending(path: name)
            let landing = destination.appending(path: name)
            // A template folder under another case, on a volume that folds them.
            if fm.fileExists(atPath: landing.path(percentEncoded: false)) {
                park(stray, beside: landing)
                continue
            }
            attempt(stray) { try copy(stray, to: landing) }
        }
    }

    // Saves and launchers also live here. Fresh files win, and an old file that differs is parked.
    func installedFolders() {
        for name in ["Program Files", "Program Files (x86)", "ProgramData"] {
            let source = old.appending(path: "drive_c/\(name)")
            let values = try? source.resourceValues(forKeys: [.isSymbolicLinkKey])
            let landing = fresh.appending(path: "drive_c/\(name)")
            guard values?.isSymbolicLink != true, !escapes(landing) else { continue }
            fill(landing, from: source)
        }
    }

    private func fill(_ landing: URL, from source: URL) {
        for entry in realEntries(in: source) {
            let target = landing.appending(path: entry.lastPathComponent)
            if isBrokenLink(target) { try? fm.removeItem(at: target) }
            var isDirectory: ObjCBool = false
            if !fm.fileExists(atPath: target.path(percentEncoded: false), isDirectory: &isDirectory) {
                attempt(entry) { try copy(entry, to: target) }
            } else if escapes(target) || isDirectory.boolValue != directoryExists(entry) {
                park(entry, beside: target)
            } else if isDirectory.boolValue {
                fill(target, from: entry)
            } else if !fm.contentsEqual(
                atPath: entry.path(percentEncoded: false),
                andPath: target.path(percentEncoded: false))
            {
                park(entry, beside: target)
            }
        }
        carryLinks(from: source, to: landing)
    }

    // A folder copied whole keeps its links verbatim, so relative ones that leave the prefix
    // get the same rewrite carryLinks gives them (#5997).
    private func copy(_ source: URL, to landing: URL) throws {
        // A link copied as the item itself: rewrite it, never walk into what it points at.
        if let written = try? fm.destinationOfSymbolicLink(atPath: source.path(percentEncoded: false)) {
            let points = carried(written, from: source.deletingLastPathComponent(),
                                 to: landing.deletingLastPathComponent())
            try fm.createSymbolicLink(atPath: landing.path(percentEncoded: false), withDestinationPath: points)
            return
        }
        try fm.copyItem(at: source, to: landing)
        guard directoryExists(landing),
              let walk = fm.enumerator(atPath: landing.path(percentEncoded: false))
        else { return }
        // Relative paths, so /var and /private/var spellings can't skew the depth.
        for case let relative as String in walk {
            guard walk.fileAttributes?[.type] as? FileAttributeType == .typeSymbolicLink else { continue }
            let link = landing.appending(path: relative)
            guard let written = try? fm.destinationOfSymbolicLink(atPath: link.path(percentEncoded: false))
            else { continue }
            let parent = (relative as NSString).deletingLastPathComponent
            let from = parent.isEmpty ? source : source.appending(path: parent)
            let to = parent.isEmpty ? landing : landing.appending(path: parent)
            let points = carried(written, from: from, to: to)
            guard points != written else { continue }
            try fm.removeItem(at: link)
            try fm.createSymbolicLink(atPath: link.path(percentEncoded: false), withDestinationPath: points)
        }
    }

    private func attempt(_ source: URL, _ work: () throws -> Void) {
        do { try work() } catch { lost.append(source.path(percentEncoded: false)) }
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
            attempt(source) { try fm.copyItem(at: source, to: landing) }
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
        attempt(source) { try copy(source, to: parked) }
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
            guard !fm.fileExists(atPath: landing.path(percentEncoded: false)) else { continue }
            guard let written = try? fm.destinationOfSymbolicLink(
                atPath: entry.path(percentEncoded: false)) else { continue }
            let points = carried(written, from: old, to: fresh)
            attempt(entry) {
                try fm.createSymbolicLink(atPath: landing.path(percentEncoded: false),
                                          withDestinationPath: points)
            }
        }
    }

    // A relative link that climbs out of a linked folder (pfx itself, or drive_c pointing at
    // another drive) resolves from that folder's real place, which the new pfx doesn't share
    // (#5997). Such a link goes absolute, anchored at that real place: the climb above it is
    // kept as written, so the kernel still follows any link it passes, as it did before.
    // The walk checks the old tree's names (crossover, not steamuser), taken from directory when
    // it lies under old, as written or resolved; a folder reached through another link (drive_c
    // on another drive) isn't, so then the landing's place in the new pfx stands in.
    private func carried(_ written: String, from directory: URL, to landing: URL) -> String {
        guard !written.hasPrefix("/") else { return written }
        let source = [directory, physical(directory)].lazy.compactMap { dir in
            [self.old, self.physical(self.old)].lazy.compactMap { root in
                dir.pathComponents.starts(with: root.pathComponents)
                    ? Array(dir.pathComponents.dropFirst(root.pathComponents.count)) : nil
            }.first
        }.first
        var inside = source ?? Array(landing.pathComponents.dropFirst(fresh.pathComponents.count))
        let names = written.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        for (index, name) in names.enumerated() where name != "." {
            let here = inside.reduce(old) { $0.appending(path: $1) }
            if name != ".." {
                // A link inside pfx is carried as well, so the rest resolves as before.
                if isLink(here.appending(path: name)) { return written }
                inside.append(name)
            } else if !isLink(here) {
                if inside.popLast() == nil { return written }  // above a real pfx: same place
            } else {
                guard let real = realpath(here.path(percentEncoded: false), nil) else { return written }
                defer { free(real) }
                return ([String(cString: real)] + names[index...]).joined(separator: "/")
            }
        }
        return written
    }

    private func physical(_ url: URL) -> URL {
        guard let real = realpath(url.path(percentEncoded: false), nil) else { return url }
        defer { free(real) }
        return URL(filePath: String(cString: real))
    }

    private func isLink(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true
    }
}
