import Foundation

struct SteamModifications: Sendable {
    let file: URL
    let legacyRecord: URL
    // The same list under its name before 3.0. Read until the first write replaces it.
    var legacyFile: URL?

    static var shared: Self {
        Self(file: SupportPaths.steamBundlesRecord,
             legacyRecord: DeploymentContent.record(beside: SupportPaths.deployedVersion),
             legacyFile: SupportPaths.legacySteamBundlesRecord)
    }

    enum State: Equatable {
        case unreachable, absent, clean, modified
    }

    func paths() throws -> [URL] {
        for record in [file, legacyFile].compactMap({ $0 }) {
            do {
                return try JSONDecoder().decode([String].self, from: Data(contentsOf: record))
                    .map { URL(filePath: $0, directoryHint: .notDirectory) }
            } catch let error as NSError where error.domain == NSCocoaErrorDomain
                && [NSFileReadNoSuchFileError, NSFileNoSuchFileError].contains(error.code) {}
        }
        if try DeploymentContent.readBuild(at: legacyRecord) != nil {
            return [SupportPaths.Steam.defaultApp]
        }
        return []
    }

    func prepare() throws {
        try write(paths())
    }

    func mark(_ app: URL) throws {
        try write(paths() + [app])
    }

    @discardableResult
    func retireIfClean(_ app: URL) throws -> Bool {
        switch try Self.inspect(app) {
        case .unreachable, .modified: return false
        case .absent, .clean:
            try write(paths().filter { $0.path != app.standardizedFileURL.path })
            return true
        }
    }

    private func write(_ paths: [URL]) throws {
        let paths = Set(paths.map { $0.standardizedFileURL.path }).sorted()
        try atomicReplace(file, with: JSONEncoder().encode(paths), step: Uninstall.step)
        // Every write starts from paths(), so the old list is now carried in the new one.
        if let legacyFile { try? FileManager.default.removeItem(at: legacyFile) }
    }

    // For a tracked, clean bundle: true when an uninstall stopped between detaching it and
    // restoring Valve's. Another tool's insert means the signature is that tool's.
    static func awaitsRestore(
        _ app: URL, verify: (URL) throws -> Void = { try SteamRepair.verifyValveSignature($0) }
    ) -> Bool {
        let insert = SteamBundle.currentInsert(at: SupportPaths.Steam.infoPlist(inBundle: app)) ?? ""
        return insert.isEmpty && (try? verify(app)) == nil
    }

    static func inspect(_ app: URL) throws -> State {
        let files = FileManager.default
        do {
            _ = try files.attributesOfItem(atPath: app.path(percentEncoded: false))
        } catch let error as NSError where error.domain == NSCocoaErrorDomain
            && [NSFileReadNoSuchFileError, NSFileNoSuchFileError].contains(error.code) {
            return SupportPaths.Steam.isUnreachable(app) ? .unreachable : .absent
        }
        let plist = SupportPaths.Steam.infoPlist(inBundle: app)
        let data = try Data(contentsOf: plist)
        let value = try PropertyListSerialization.propertyList(from: data, format: nil)
        guard let dictionary = value as? [String: Any] else {
            throw StepFailure(step: Uninstall.step,
                              detail: String(localized: "\(plist.path(percentEncoded: false)) could not be read as a property list."))
        }
        let environment = dictionary[SteamBundle.environmentKey] as? [String: Any] ?? [:]
        let insert = environment[SteamBundle.insertKey] as? String ?? ""
        let injected = insert.split(separator: ":").contains {
            URL(filePath: String($0)).lastPathComponent == SupportPaths.dylibName
        }
        let dylib = SupportPaths.Steam.deployedDylib(inBundle: app)
        if injected || environment[SteamBundle.controllerBlockKey] as? String == SteamBundle.controllerBlockValue
            || files.fileExists(atPath: dylib.path(percentEncoded: false)) {
            return .modified
        }
        let signature = try Shell.run("/usr/bin/codesign", ["--verify", "--strict", app.path(percentEncoded: false)])
        return signature.succeeded ? .clean : .modified
    }
}
