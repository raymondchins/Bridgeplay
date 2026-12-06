import CryptoKit
import Darwin
import Foundation

/// Puts the unpacked components in place: Steam from Valve when it is missing, then Apple's
/// Game Porting Toolkit, the DXMT and DXVK archives and the default configs. What
/// Install.command does for its own zip; the zip still carries that script for app versions
/// that run it, but this app does not.
struct ComponentsPlacement {
    /// The `Bridgeplay` folder inside the unpacked components zip.
    let source: URL
    var home = FileManager.default.homeDirectoryForCurrentUser
    var applications = URL(fileURLWithPath: "/Applications")
    var installSteam: (_ applications: URL, _ download: @escaping @Sendable (InstallerDownloadProgress) -> Void,
                       _ log: @escaping (String) -> Void) throws -> Void = ValveSteam.install
    /// Shows the Setup Assistant again even if an earlier Bridgeplay was dismissed.
    var resetSetupAssistant: () -> Void = {
        _ = try? InstallerComponents.run("/usr/bin/defaults", ["delete", "com.bridgeplay.Bridgeplay", "setupAssistantFinished"])
    }
    var oldConfs = ComponentsPlacement.oldInstallerConfs
    var addsSteam = true
    /// False leaves this Mac's toolkit as it is: the zip has none, or one that failed Apple's checks.
    var placesToolkit = true
    var log: (String) -> Void = { InstallerLog.write($0) }

    static let pendingPath = ".installer/components-pending"

    static let steamStatus = "Installing Steam from Valve"
    static let copyStatus = "Copying the Game Porting Toolkit, DXMT, DXVK and configs"
    static let copyWithoutToolkitStatus = "Copying DXMT, DXVK and configs"

    // Installers up to 3.0.1 copied their own per-game confs into the user's gamefixes/,
    // where they override the shipped defaults. A copy still byte-identical to one of those
    // was never edited, so it goes; an edited one stays.
    static let oldInstallerConfs = [
        "1422450": "3ec703897532711d09717384333bce001642c16e9b33875e20f685af8fd09279",
        "3669870": "e5aa727e1f42de9db3a0975a1837974334dd3691fab13138b299902a68737f02",
        "3764200": "fef67384fb54b17d0f9818273f09548b699186e320eeae933b388f3b0aeda02f",
    ]

    @discardableResult
    func place(status: @escaping @Sendable (String) -> Void = { _ in },
               download: @escaping @Sendable (InstallerDownloadProgress) -> Void = { _ in }) throws -> Bool {
        let fm = FileManager.default
        let (support, caches) = folders()
        let state = support.appending(path: ".installer")
        try fm.createDirectory(at: state, withIntermediateDirectories: true)
        let lock = try InstallLock(parent: state, name: "components.lock", wait: true)
        defer { lock.release() }
        let pending = support.appending(path: Self.pendingPath)
        let toolkit = support.appending(path: "gptk")
        let toolkitSwap = support.appending(path: ".gptk.swap")
        let toolkitStage = support.appending(path: ".gptk.prepare")
        let toolkitCleanup = support.appending(path: ".gptk.cleanup")
        try InstallerService.clearSwap(toolkitCleanup)
        let resumingToolkit = try InstallerService.pathExistsWithoutSymlink(toolkitSwap)
        if placesToolkit || resumingToolkit { _ = try Self.directoryInode(toolkit) }
        try Data().write(to: pending, options: .atomic)
        // Before any copy, so a stop part way still shows the Setup Assistant on the next launch.
        resetSetupAssistant()
        if addsSteam, !fm.fileExists(atPath: applications.appending(path: "Steam.app").path) {
            status(Self.steamStatus)
            try installSteam(applications, download, log)
        }
        status(placesToolkit || resumingToolkit ? Self.copyStatus : Self.copyWithoutToolkitStatus)
        try InstallerService.clearSwap(toolkitStage)
        if resumingToolkit {
            try fail("The interrupted Game Porting Toolkit replacement could not be finished.") {
                try Self.finishToolkitSwap(toolkitSwap, target: toolkit)
                // A retry from a newer package still places its own toolkit below.
                if placesToolkit {
                    try InstallerService.renameExclusive(toolkitSwap, to: toolkitCleanup)
                    try InstallerService.clearSwap(toolkitCleanup)
                }
            }
        }
        if placesToolkit {
            try fail("The Game Porting Toolkit could not be copied.") {
                try replaceToolkit(stage: toolkitStage, swap: toolkitSwap, target: toolkit, lock: lock)
            }
        }

        for folder in [support.appending(path: "gamefixes"), support.appending(path: "gamefixes-default"),
                       support.appending(path: ".installer"), caches] {
            try fail("Bridgeplay's folders in Library could not be made.") {
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            }
        }

        // Bridgeplay reuses any cached file whose hash matches its pin, so DXMT and DXVK are
        // not downloaded again. The WineCX runtime is not in the zip; the app downloads it.
        try fail("The engine files could not be copied.") {
            try InstallerComponents.run("/usr/bin/ditto", [source.appending(path: "cache").path, caches.path],
                                        input: lock.workerInput)
        }

        // Per-game confs and seeds (files a game needs before its first start) are Bridgeplay's shipped defaults. They go to gamefixes-default/,
        // which the app owns and refreshes on every update; the user's gamefixes/ holds only
        // their overrides, and its default.conf is never written here.
        let defaults = source.appending(path: "config/gamefixes-default")
        let confs = try fail("The shipped game configs could not be read.") {
            do { return try fm.contentsOfDirectory(at: defaults, includingPropertiesForKeys: nil) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                return []
            }
        }
        for conf in confs where ["conf", "seed"].contains(conf.pathExtension) {
            try fail("A game config could not be copied.") {
                try Self.put(conf, at: support.appending(path: "gamefixes-default/\(conf.lastPathComponent)"))
            }
        }
        for (appid, sha256) in oldConfs {
            let old = support.appending(path: "gamefixes/\(appid).conf")
            guard let data = fm.contents(atPath: old.path), Self.hex(SHA256.hash(data: data)) == sha256 else { continue }
            try fail("An old game config could not be removed: \(old.path)") {
                do { try fm.removeItem(at: old) } catch where !fm.fileExists(atPath: old.path) {}
            }
        }

        // The user's own controller mappings: seeded when there are none yet, otherwise only
        // the shipped mappings they lack are appended.
        let mappings = support.appending(path: "gamecontrollerdb.txt")
        let shippedMappings = source.appending(path: "config/gamecontrollerdb.txt")
        if fm.fileExists(atPath: mappings.path) {
            // Best effort: a file that cannot be appended to is not worth failing the install.
            do { try ControllerMappings.update(mappings, from: shippedMappings) }
            catch { log("gamecontrollerdb.txt could not be updated: \(error)") }
        } else {
            try fail("gamecontrollerdb.txt could not be copied.") {
                try Self.put(shippedMappings, at: mappings, replacing: false)
            }
        }
        if try InstallerService.pathExistsWithoutSymlink(toolkitSwap) {
            try InstallerService.renameExclusive(toolkitSwap, to: toolkitCleanup)
        }
        try fm.removeItem(at: pending)
        try InstallerService.clearSwap(toolkitCleanup)
        return placesToolkit || resumingToolkit
    }

    private func replaceToolkit(stage: URL, swap: URL, target: URL, lock: InstallLock) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: stage, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o700])
        defer { try? InstallerService.clearSwap(stage) }
        let payload = stage.appending(path: "payload")
        try InstallerComponents.run("/usr/bin/ditto", [source.appending(path: "gptk").path, payload.path],
                                    input: lock.workerInput)
        guard let inode = try Self.directoryInode(payload) else { throw InstallerError.invalidDestination }
        try Data(String(inode).utf8).write(to: stage.appending(path: "incoming-inode"))
        try InstallerService.renameExclusive(stage, to: swap)
        try Self.finishToolkitSwap(swap, target: target)
    }

    private static func finishToolkitSwap(_ swap: URL, target: URL) throws {
        let payload = swap.appending(path: "payload")
        let witness = swap.appending(path: "incoming-inode")
        guard try directoryInode(swap) != nil,
              try InstallerService.pathExistsWithoutSymlink(witness),
              let expected = try UInt64(String(contentsOf: witness, encoding: .utf8).trimmingCharacters(in: .newlines)) else {
            throw InstallerError.invalidDestination
        }
        let live = try directoryInode(target)
        if live == expected { return }
        guard try directoryInode(payload) == expected else {
            // The swap finished and Bridgeplay later imported another toolkit.
            if live != nil, isPayloadRoot(target) { return }
            throw InstallerError.invalidDestination
        }
        if live == nil { return try InstallerService.renameExclusive(payload, to: target) }
        if renamex_np(payload.path, target.path, UInt32(RENAME_SWAP)) == 0 { return }
        guard errno == ENOTSUP else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        // No atomic exchange on this volume. A retry publishes the payload if we stop in between.
        try InstallerService.renameExclusive(target, to: swap.appending(path: "previous"))
        try InstallerService.renameExclusive(payload, to: target)
    }

    /// The check Bridgeplay's own toolkit import makes (WinecxD3DMetal.isPayloadRoot). The licence is optional there.
    private static func isPayloadRoot(_ url: URL) -> Bool {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.appending(path: "external/libd3dshared.dylib").path),
              fm.fileExists(atPath: url.appending(path: "external/D3DMetal.framework").path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return false }
        return ["d3d10", "d3d11", "d3d12", "dxgi"].allSatisfy { name in
            guard let handle = try? FileHandle(forReadingFrom: url.appending(path: "wine/x86_64-windows/\(name).dll")) else { return false }
            defer { try? handle.close() }
            guard (try? handle.seek(toOffset: 64)) != nil else { return false }
            return (try? handle.read(upToCount: 17)) == Data("Wine builtin DLL\0".utf8)
        }
    }

    private static func directoryInode(_ url: URL) throws -> UInt64? {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT { return nil }
            throw InstallerError.invalidDestination
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR else { throw InstallerError.invalidDestination }
        return info.st_ino
    }

    // Bridgeplay before 3.0.0 kept its files under "notproton". The app moves them to
    // "bridgeplay" itself on first launch (with a backup); while only the old folders exist,
    // the files go there so that move carries them along.
    func folders() -> (support: URL, caches: URL) {
        (Self.libraryFolder("Application Support", home: home), Self.libraryFolder("Caches", home: home))
    }

    static func libraryFolder(_ name: String, home: URL) -> URL {
        let parent = home.appending(path: "Library/\(name)")
        let current = parent.appending(path: "bridgeplay"), legacy = parent.appending(path: "notproton")
        let fm = FileManager.default
        return !fm.fileExists(atPath: current.path) && fm.fileExists(atPath: legacy.path) ? legacy : current
    }

    // Copies to a name unique to this run beside the target, then swaps it in atomically, so the
    // installer and the app's Setup Assistant placing at once never leave a target missing or
    // half-written. With replacing false, a target that appeared meanwhile is kept.
    static func put(_ source: URL, at target: URL, replacing: Bool = true) throws {
        let fm = FileManager.default
        let staged = target.deletingLastPathComponent().appending(path: ".\(target.lastPathComponent)-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: staged) }
        try InstallerComponents.run("/usr/bin/ditto", [source.path, staged.path])
        do { try fm.moveItem(at: staged, to: target) }
        catch where fm.fileExists(atPath: target.path) {
            if replacing { _ = try fm.replaceItemAt(target, withItemAt: staged) }
        }
    }

    static func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }

    private func fail<T>(_ message: String, _ body: () throws -> T) throws -> T {
        do { return try body() } catch {
            log("\(message) \(error)")
            throw InstallerError.componentsFailure(message)
        }
    }
}

/// Steam from Valve's CDN, installed only when Valve's signature on it checks out.
enum ValveSteam {
    static let url = URL(string: "https://cdn.cloudflare.steamstatic.com/client/installer/steam.dmg")!
    /// The trust chain, Valve's Team ID and Steam's bundle identifier, checked as one requirement.
    static let requirement = #"=anchor apple generic and certificate leaf[subject.OU] = "MXGJJ98X76" and identifier "com.valvesoftware.steam""#

    // Only the account that owns Steam.app can set it up for Bridgeplay; other accounts can
    // use it once it is, so the administrator runs Setup first.
    static let notWritableMessage = "This macOS account can't add apps to Applications. Ask an administrator to install Steam from https://store.steampowered.com/about/ and run Bridgeplay's Setup from their account, then run Setup again from this account."

    static func install(into applications: URL, download: @escaping @Sendable (InstallerDownloadProgress) -> Void,
                        log: @escaping (String) -> Void = { InstallerLog.write($0) }) throws {
        let fm = FileManager.default
        // Steam stays in the shared Applications folder, so a standard account can't place it.
        guard fm.isWritableFile(atPath: applications.path) else {
            log("Steam not installed: \(applications.path) is not writable for this account")
            throw InstallerError.componentsFailure(notWritableMessage)
        }
        let work = fm.temporaryDirectory.appending(path: "bridgeplay-steam-\(UUID().uuidString)")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let dmg = work.appending(path: "steam.dmg"), mount = work.appending(path: "mnt")

        do {
            try InstallerComponents.run("/usr/bin/curl", ["-fL", "--retry", "3", "--connect-timeout", "20",
                                                          "-o", dmg.path, url.absoluteString]) { line in
                if let meter = InstallerDownloadProgress(curlMeter: line) { download(meter) }
            }
        } catch {
            log("Steam download failed: \(error)")
            throw InstallerError.componentsFailure("Steam could not be downloaded. Check the internet connection and try again.")
        }
        // A UDIF disk image ends with a 512-byte trailer that starts with "koly".
        guard isDiskImage(dmg) else {
            throw InstallerError.componentsFailure("The Steam download is not Valve's installer. Try again later.")
        }
        try fm.createDirectory(at: mount, withIntermediateDirectories: true)
        do {
            try InstallerComponents.run("/usr/bin/hdiutil", ["attach", "-nobrowse", "-readonly", "-noautoopen", "-quiet",
                                                             "-mountpoint", mount.path, dmg.path])
        } catch {
            log("Opening the Steam installer failed: \(error)")
            throw InstallerError.componentsFailure("The Steam installer could not be opened.")
        }
        defer { _ = try? InstallerComponents.run("/usr/bin/hdiutil", ["detach", "-quiet", mount.path]) }
        let steam = mount.appending(path: "Steam.app")
        guard (try? InstallerComponents.run("/usr/bin/codesign", ["--verify", "--strict", "-R", requirement, steam.path])) != nil else {
            throw InstallerError.componentsFailure("The Steam download is not signed by Valve, so it was not installed.")
        }
        // Staged under its own name, so a failed copy never leaves a half-copied Steam.app that
        // would pass as installed, and never removes one another placement put there meanwhile.
        do {
            try ComponentsPlacement.put(steam, at: applications.appending(path: "Steam.app"), replacing: false)
        } catch {
            log("Copying Steam failed: \(error)")
            let writable = fm.isWritableFile(atPath: applications.path)
            throw InstallerError.componentsFailure(writable ? "Steam could not be copied to Applications." : notWritableMessage)
        }
    }

    static func isDiskImage(_ file: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), size >= 512 else { return false }
        try? handle.seek(toOffset: size - 512)
        return (try? handle.read(upToCount: 4)) == Data("koly".utf8)
    }
}
