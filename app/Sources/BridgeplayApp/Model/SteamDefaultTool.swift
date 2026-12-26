import Foundation

// Steam's default compatibility tool: CompatToolMapping's "0" entry in config.vdf, which
// applies to every app without a mapping of its own. Steam rewrites config.vdf when it quits,
// so this is only written while Steam is closed, and refused while it runs. The entry it
// replaces is kept in a backup, so removing Bridgeplay can put the user's own choice back.
enum SteamDefaultTool {
    static let globalPriority = "75"

    static var config: URL {
        SupportPaths.Steam.userData.appending(path: "config/config.vdf")
    }

    static var backup: URL {
        SupportPaths.backups.appending(path: "steam-default-tool.json")
    }

    // The fields of a "0" entry, as raw text between their quotes.
    struct Mapping: Codable, Equatable, Sendable {
        var name: String
        var config: String = ""
        var priority: String = SteamDefaultTool.globalPriority
    }

    // What the "0" entry was before Bridgeplay first set it (nil when there was none), and the
    // tool Bridgeplay last wrote there. Backups from before `applied` was kept have none.
    // `moving` names the older tool while a move to `applied` is recorded but config.vdf not
    // yet written, so a move cut short (a quit or crash) is finished on the next run.
    struct Backup: Codable, Equatable, Sendable {
        var previous: Mapping?
        var applied: String? = nil
        var moving: String? = nil
        var explicitChoice: Bool? = nil
    }

    static func readBackup(_ backup: URL = backup) -> Backup? {
        try? loadBackup(backup)
    }

    private static func loadBackup(_ file: URL) throws -> Backup? {
        do { return try JSONDecoder().decode(Backup.self, from: Data(contentsOf: file)) }
        catch CocoaError.fileReadNoSuchFile { return nil }
        catch let error as DecodingError {
            // A damaged backup never becomes readable, so it must not block uninstalling for good.
            AppLog.note("steam default tool: damaged backup ignored: \(error)")
            return nil
        }
    }

    private static func uninstallConfig(_ file: URL) throws -> String? {
        do { return try String(contentsOf: file, encoding: .utf8) }
        catch CocoaError.fileReadNoSuchFile { return nil }
        catch let error as CocoaError where [.fileReadCorruptFile, .fileReadInapplicableStringEncoding].contains(error.code) {
            AppLog.note("steam default tool: \(file.lastPathComponent) is not valid UTF-8, left as it is")
            return nil
        }
    }

    private static func write(_ saved: Backup, to backup: URL) throws {
        try FileManager.default.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(saved).write(to: backup, options: .atomic)
    }

    // The file only says which tool Bridgeplay wrote, so a failure here is not the write's.
    private static func recordApplied(_ tool: String, backup: URL) {
        do { try writeApplied(tool, backup: backup) } catch {
            AppLog.note("default tool: could not record \(tool): \(error.localizedDescription)")
        }
    }

    private static func writeApplied(_ tool: String, movingFrom: String? = nil, backup: URL) throws {
        var saved = readBackup(backup) ?? Backup(previous: nil)
        saved.applied = tool
        saved.moving = movingFrom
        saved.explicitChoice = nil
        try write(saved, to: backup)
    }

    struct SteamRunning: LocalizedError {
        var errorDescription: String? {
            String(localized: "Steam is running, and it rewrites its settings when it quits. Quit Steam, then try again.")
        }
    }

    static func set(
        _ tool: String, in file: URL = config, backup: URL = backup,
        explicitChoice: Bool = false,
        steamRunning: () -> Bool = { SteamBundle.isRunningForThisUser }
    ) throws {
        let running = steamRunning()
        guard !running || explicitChoice else { throw SteamRunning() }
        let (text, result) = try planned(tool, in: file)
        guard !running || result == text else { throw SteamRunning() }
        guard result != text || explicitChoice else { return }
        // A default that is already one of ours is not the user's, so the backup taken when
        // Bridgeplay first replaced theirs is kept.
        let previous = current(in: text)
        let keepBackup = previous.map { ToolName.isOurs($0.name) } ?? false
        if explicitChoice {
            // Choosing the existing default still opts it out of future upgrades.
            let record: Data?
            do {
                record = try Data(contentsOf: backup)
            } catch CocoaError.fileReadNoSuchFile {
                record = nil
            }
            let original = keepBackup ? try record.flatMap { try JSONDecoder().decode(Backup.self, from: $0).previous } : previous
            try write(Backup(previous: original, applied: tool, explicitChoice: true), to: backup)
            guard result != text else { return }
            do {
                guard !steamRunning() else { throw SteamRunning() }
                try result.write(to: file, atomically: true, encoding: .utf8)
            } catch {
                putBack(record, at: backup)
                throw error
            }
            return
        }
        if !keepBackup {
            try write(Backup(previous: previous), to: backup)
        }
        guard !steamRunning() else { throw SteamRunning() }
        try result.write(to: file, atomically: true, encoding: .utf8)
        recordApplied(tool, backup: backup)
    }

    // Whether set() would write, so a caller can leave Steam open when it would not. A new
    // Steam may write config.vdf only when it quits, so a missing one counts as a change.
    static func needsChange(to tool: String, in file: URL = config) throws -> Bool {
        guard FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) else { return true }
        let (text, result) = try planned(tool, in: file)
        return result != text
    }

    private static func planned(_ tool: String, in file: URL) throws -> (text: String, result: String) {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else {
            throw StepFailure(step: step, detail: "Steam has no config.vdf yet. Open Steam once, log in, quit it and run this again.")
        }
        guard let result = updated(text, tool: tool) else {
            throw StepFailure(step: step, detail: missingSection)
        }
        return (text, result)
    }

    // Puts back what set() replaced when the default is still one of Bridgeplay's tools: the
    // backed up entry, or no "0" entry at all when there is no backup or there was none.
    // A default the user has changed since is left alone. Returns whether it wrote.
    @discardableResult
    static func restore(
        in file: URL = config, backup: URL = backup,
        steamRunning: () -> Bool = { SteamBundle.isRunningForThisUser }
    ) throws -> Bool {
        guard let text = try uninstallConfig(file),
              let mapping = current(in: text), ToolName.isOurs(mapping.name)
        else { return false }
        let saved = try loadBackup(backup)
        guard let result = replacingDefault(text, with: saved?.previous), result != text else { return false }
        guard !steamRunning() else { throw SteamRunning() }
        try WriteRefused.catching(file) { try result.write(to: file, atomically: true, encoding: .utf8) }
        return true
    }

    // Removes the per-game entries under CompatToolMapping whose tool is one of Bridgeplay's
    // (the "0" default is restore()'s). nil when there is nothing to remove.
    static func removingOurGameEntries(_ text: String) -> String? {
        var lines = text.components(separatedBy: "\n")
        guard let mapping = keyLine(lines, "CompatToolMapping", from: 0),
              let open = openBrace(lines, after: mapping), let close = closeBrace(lines, open: open)
        else { return nil }
        let depth = indent(lines[mapping]) + 1
        var ranges: [ClosedRange<Int>] = []
        var index = open + 1
        while index < close {
            guard indent(lines[index]) == depth, BrandMigration.quotedKey(lines[index]) != nil,
                  let entryOpen = openBrace(lines, after: index), let entryClose = closeBrace(lines, open: entryOpen)
            else { index += 1; continue }
            if BrandMigration.quotedKey(lines[index]) != "0", lines[entryOpen + 1 ..< entryClose].contains(where: {
                guard let (field, value, _) = BrandMigration.keyValue($0) else { return false }
                return field.lowercased() == "name" && ToolName.isOurs(value)
            }) { ranges.append(index ... entryClose) }
            index = entryClose + 1
        }
        guard !ranges.isEmpty else { return nil }
        for range in ranges.reversed() { lines.removeSubrange(range) }
        return lines.joined(separator: "\n")
    }

    // Removes Bridgeplay's per-game tool choices from config.vdf, so no game is left naming a
    // deleted tool. Refused while Steam runs. Returns whether it wrote.
    @discardableResult
    static func removeGameEntries(
        in file: URL = config,
        steamRunning: () -> Bool = { SteamBundle.isRunningForThisUser }
    ) throws -> Bool {
        guard let text = try uninstallConfig(file),
              let result = removingOurGameEntries(text)
        else { return false }
        guard !steamRunning() else { throw SteamRunning() }
        try WriteRefused.catching(file) { try result.write(to: file, atomically: true, encoding: .utf8) }
        return true
    }

    static let step = "Set Steam's default compatibility tool"
    static let missingSection = String(localized: "Could not find InstallConfigStore > Software > Valve > Steam in config.vdf.")

    // The 40921 preview named its tools without the build, so their build is known here.
    static let unversionedPreviewTools = [
        "bridgeplay-proton-preview", "bridgeplay-proton-fex", "bridgeplay-proton-fex-rosetta",
    ]

    static func family(_ name: String) -> (name: Substring, build: Substring)? {
        let normalized = BrandMigration.migratedToolName(name) ?? name
        if unversionedPreviewTools.contains(normalized) { return (normalized[...], "40921") }
        guard normalized.hasPrefix(ToolName.prefix + "-"),
              let separator = normalized.lastIndex(of: "-") else { return nil }
        let build = normalized.suffix(from: normalized.index(after: separator))
        guard !build.isEmpty, build.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
            !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) }
        }) else { return nil }
        return (normalized[..<separator], build)
    }

    static func successor(of name: String, installed: [String], toolExists: (String) -> Bool) -> String? {
        guard let gone = family(name), !toolExists(name) else { return nil }
        let candidates = installed.compactMap { tool -> (name: String, build: Substring)? in
            guard !SupportedRunners.optInToolNames.contains(tool),
                  let candidate = family(tool), candidate.name == gone.name,
                  candidate.build.compare(gone.build, options: .numeric) != .orderedAscending
            else { return nil }
            return (tool, candidate.build)
        }
        return candidates.max { $0.build.compare($1.build, options: .numeric) == .orderedAscending }?.name
    }

    // Re-points the default and every per-game choice that names a Bridgeplay tool which is no
    // longer installed to its successor. A tool still installed, or without a successor, is
    // left as it is. nil when nothing changes.
    static func followingSuccessors(
        _ text: String, installed: [String], toolExists: (String) -> Bool
    ) -> String? {
        let lines = text.components(separatedBy: "\n")
        guard let mapping = keyLine(lines, "CompatToolMapping", from: 0),
              let open = openBrace(lines, after: mapping)
        else { return nil }
        let body = lines[(open + 1)...].joined(separator: "\n")
        // Quoted strings and line comments can contain braces. Match them as whole tokens.
        let tokens = #/"(?:\\.|[^"\\])*"|[/][/][^\r\n]*|[{}]|[^\s"{}/]+|[/]/#
        var depth = 0
        var appEntry = false
        var key: Substring?
        var cursor = body.startIndex
        var updated = ""
        for match in body.matches(of: tokens) {
            let token = match.output
            if token.hasPrefix("//") { continue }
            if token == "{" {
                if depth == 0 { appEntry = key.flatMap { UInt32($0) } != nil }
                depth += 1
                key = nil
            } else if token == "}" {
                if depth == 0 {
                    guard cursor != body.startIndex else { return nil }
                    return lines[...open].joined(separator: "\n") + "\n" + updated + body[cursor...]
                }
                depth -= 1
                key = nil
            } else {
                let quoted = token.hasPrefix("\"")
                let value = quoted ? token.dropFirst().dropLast() : token
                guard let field = key else {
                    key = value
                    continue
                }
                key = nil
                guard depth == 1, appEntry, quoted, field.lowercased() == "name",
                      let next = successor(of: String(value), installed: installed, toolExists: toolExists)
                else { continue }
                updated += body[cursor ..< value.startIndex] + next
                cursor = value.endIndex
            }
        }
        return nil
    }

    enum FollowResult: Equatable, Sendable {
        case unchanged, updated, steamRunning, failed

        var needsRetry: Bool { self == .steamRunning || self == .failed }
    }

    @discardableResult
    static func followSuccessors(
        installed: [String], in file: URL = config,
        compatTools: URL = SupportPaths.Steam.compatTools,
        steamRunning: () -> Bool = { SteamBundle.isRunningForThisUser }
    ) throws -> FollowResult {
        guard !steamRunning() else { return .steamRunning }
        func toolExists(_ name: String) -> Bool { toolFolderExists(name, in: compatTools) }
        let candidates = installed.filter(toolExists)
        guard !candidates.isEmpty else { return .unchanged }
        let text: String
        do {
            text = try String(contentsOf: file, encoding: .utf8)
        } catch let error as NSError
            where error.domain == NSCocoaErrorDomain && error.code == CocoaError.fileReadNoSuchFile.rawValue {
            return .unchanged
        }
        guard let result = followingSuccessors(text, installed: candidates, toolExists: toolExists)
        else { return .unchanged }
        // Atomic replacement still can't rule out Steam starting between this check and the write.
        guard !steamRunning() else { return .steamRunning }
        try WriteRefused.catching(file) { try result.write(to: file, atomically: true, encoding: .utf8) }
        return .updated
    }

    // The default moved from an older WineCX release's tool to the current one's, when
    // Bridgeplay put the older one there: the tool it last wrote or, in a backup from before
    // that was kept, the tool of the release that was current before (`previous`), which is
    // what Setup wrote then. A default the user picked since stays, and so does every per-game
    // choice: a game set to the older release by hand keeps it, and games on the default move
    // with it. nil when nothing changes.
    static func movingWinecxDefault(
        _ text: String, from older: Set<String>, previous: String?, to current: String, backup: Backup?
    ) -> String? {
        guard let mapping = self.current(in: text), older.contains(mapping.name), let backup,
              backup.explicitChoice != true,
              mapping.name == (backup.applied ?? previous)
                || (backup.applied == current && backup.moving == mapping.name)
        else { return nil }
        var moved = mapping
        moved.name = current
        guard let result = replacingDefault(text, with: moved), result != text else { return nil }
        return result
    }

    // The same on config.vdf, once the current tool is installed and has its folder in
    // compatibilitytools.d (RunnerSetup puts it there after the engine and runner verified).
    // Never while Steam runs: a caller retries on .steamRunning, as for followSuccessors.
    static func followCurrentWinecx(
        current: String?, older: Set<String>, previous: String?, installed: [String],
        in file: URL = config, backup: URL = backup,
        compatTools: URL = SupportPaths.Steam.compatTools,
        steamRunning: () -> Bool = { SteamBundle.isRunningForThisUser }
    ) throws -> FollowResult {
        guard let current, !older.contains(current), installed.contains(current),
              toolFolderExists(current, in: compatTools) else { return .unchanged }
        guard !steamRunning() else { return .steamRunning }
        let text: String
        do {
            text = try String(contentsOf: file, encoding: .utf8)
        } catch let error as NSError
            where error.domain == NSCocoaErrorDomain && error.code == CocoaError.fileReadNoSuchFile.rawValue {
            return .unchanged
        }
        var saved = readBackup(backup)
        // A quit after config.vdf was written but before the record was finished leaves
        // `moving` set. The default no longer names that tool, so the move is over: clear the
        // marker, or a user who picks the older tool later would be moved again. Then go on:
        // a default left on a release that is older now still moves to the current one.
        if var finished = saved, let moving = finished.moving, self.current(in: text)?.name != moving {
            finished.moving = nil
            do {
                try write(finished, to: backup)
                AppLog.note("default tool: finished the record of the move from \(moving)")
            } catch {
                AppLog.note("default tool: could not finish the record of the move from \(moving): \(error.localizedDescription)")
            }
            saved = finished
        }
        guard let result = movingWinecxDefault(
            text, from: older, previous: previous, to: current, backup: saved)
        else { return .unchanged }
        guard !steamRunning() else { return .steamRunning }
        // A backup that still names the older tool would move a user who picks it back later, so
        // the record is written first. Undoing a failed move then only touches the record, never
        // Steam's config a second time.
        let record = try? Data(contentsOf: backup)
        do {
            try writeApplied(current, movingFrom: self.current(in: text)?.name, backup: backup)
        } catch {
            AppLog.note("default tool: could not record \(current), the default stays: \(error.localizedDescription)")
            return .failed
        }
        guard !steamRunning() else {
            putBack(record, at: backup)
            return .steamRunning
        }
        do {
            try WriteRefused.catching(file) { try result.write(to: file, atomically: true, encoding: .utf8) }
        } catch {
            putBack(record, at: backup)
            throw error
        }
        recordApplied(current, backup: backup)
        return .updated
    }

    // The WineCX tools Steam's default goes to, the current release's first.
    static var winecxTools: [String] { FreeEngineWinecx.upgradePath.compactMap { $0.runner.tools.first?.name } }

    // Only an explicit choice can include a candidate. Never substitute another release.
    static func explicitWinecxTool(
        _ name: String, installed: [String], compatTools: URL = SupportPaths.Steam.compatTools
    ) -> String? {
        guard winecxTools.contains(name) || FreeEngineWinecx.candidateToolNames.contains(name) else { return nil }
        return winecxTool([name], installed: installed, compatTools: compatTools)
    }

    // The first of `winecx` that is installed and has its folder in compatibilitytools.d.
    static func winecxTool(
        _ winecx: [String] = winecxTools, installed: [String], compatTools: URL = SupportPaths.Steam.compatTools
    ) -> String? {
        winecx.first { installed.contains($0) && toolFolderExists($0, in: compatTools) }
    }

    // A default on Bridgeplay ARM64 that is no longer installed goes back to WineCX, so Steam
    // doesn't run every game on whichever tool comes first. Never while Steam runs.
    static func followRemovedArm64(
        installed: [String], winecx: [String] = winecxTools,
        in file: URL = config, backup: URL = backup,
        compatTools: URL = SupportPaths.Steam.compatTools,
        steamRunning: () -> Bool = { SteamBundle.isRunningForThisUser }
    ) throws -> FollowResult {
        let text: String
        do {
            text = try String(contentsOf: file, encoding: .utf8)
        } catch let error as NSError
            where error.domain == NSCocoaErrorDomain && error.code == CocoaError.fileReadNoSuchFile.rawValue {
            return .unchanged
        }
        guard let name = current(in: text)?.name, FreeEngineArm64.toolNames.contains(name), !installed.contains(name),
              let target = winecxTool(winecx, installed: installed, compatTools: compatTools)
        else { return .unchanged }
        do {
            try set(target, in: file, backup: backup, steamRunning: steamRunning)
        } catch is SteamRunning {
            return .steamRunning
        }
        return .updated
    }

    private static func toolFolderExists(_ name: String, in compatTools: URL) -> Bool {
        guard !name.contains("/") else { return false }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(
            atPath: compatTools.appending(path: name).path(percentEncoded: false), isDirectory: &isDirectory
        ) && isDirectory.boolValue
    }

    // Restores the backup file as it was before a move that did not happen.
    private static func putBack(_ record: Data?, at backup: URL) {
        do {
            if let record {
                try record.write(to: backup, options: .atomic)
            } else if FileManager.default.fileExists(atPath: backup.path(percentEncoded: false)) {
                try FileManager.default.removeItem(at: backup)
            }
        } catch {
            AppLog.note("default tool: could not put the record back: \(error.localizedDescription)")
        }
    }

    // Replaces the "0" entry under CompatToolMapping, or adds it (and CompatToolMapping) when
    // missing. nil when the file has no Valve > Steam section to put it in.
    static func updated(_ text: String, tool: String) -> String? {
        replacingDefault(text, with: Mapping(name: tool))
    }

    // The "0" entry under CompatToolMapping, or a game's own entry by its appid, if there is one.
    static func current(in text: String, key: String = "0") -> Mapping? {
        let lines = text.components(separatedBy: "\n")
        guard let (zero, close) = defaultEntry(lines, key: key) else { return nil }
        var fields: [String: String] = [:]
        for line in lines[zero + 1 ..< close] {
            guard let (key, value, _) = BrandMigration.keyValue(line) else { continue }
            fields[key.lowercased()] = value
        }
        guard let name = fields["name"] else { return nil }
        return Mapping(name: name, config: fields["config"] ?? "", priority: fields["priority"] ?? globalPriority)
    }

    // Sets the "0" entry (or a game's, by appid) to mapping, or removes it when mapping is nil.
    // nil when the file has no place for it.
    static func replacingDefault(_ text: String, with mapping: Mapping?, key: String = "0") -> String? {
        var lines = text.components(separatedBy: "\n")

        if let section = keyLine(lines, "CompatToolMapping", from: 0) {
            guard let open = openBrace(lines, after: section), closeBrace(lines, open: open) != nil else { return nil }
            let replacement = mapping.map { entry($0, key: key, depth: indent(lines[section]) + 1) } ?? []
            if let (zero, zeroClose) = defaultEntry(lines, key: key) {
                lines.replaceSubrange(zero ... zeroClose, with: replacement)
            } else {
                lines.insert(contentsOf: replacement, at: open + 1)
            }
            return lines.joined(separator: "\n")
        }
        guard let mapping else { return text }

        guard let valve = keyLine(lines, "Valve", from: 0),
              let steam = keyLine(lines, "Steam", from: valve + 1),
              let open = openBrace(lines, after: steam)
        else { return nil }
        let depth = indent(lines[steam]) + 1
        let tabs = String(repeating: "\t", count: depth)
        let block = ["\(tabs)\"CompatToolMapping\"", "\(tabs){"] + entry(mapping, key: key, depth: depth + 1) + ["\(tabs)}"]
        lines.insert(contentsOf: block, at: open + 1)
        return lines.joined(separator: "\n")
    }

    // The "0" (or `key`) line and its closing brace, directly under CompatToolMapping.
    private static func defaultEntry(_ lines: [String], key: String = "0") -> (Int, Int)? {
        guard let mapping = keyLine(lines, "CompatToolMapping", from: 0),
              let open = openBrace(lines, after: mapping), let close = closeBrace(lines, open: open)
        else { return nil }
        let entryDepth = indent(lines[mapping]) + 1
        guard let zero = (open + 1 ..< close).first(where: {
            indent(lines[$0]) == entryDepth && BrandMigration.quotedKey(lines[$0]) == key
        }), let zeroOpen = openBrace(lines, after: zero), let zeroClose = closeBrace(lines, open: zeroOpen)
        else { return nil }
        return (zero, zeroClose)
    }

    private static func entry(_ mapping: Mapping, key: String, depth: Int) -> [String] {
        let tabs = String(repeating: "\t", count: depth)
        return [
            "\(tabs)\"\(key)\"",
            "\(tabs){",
            "\(tabs)\t\"name\"\t\t\"\(mapping.name)\"",
            "\(tabs)\t\"config\"\t\t\"\(mapping.config)\"",
            "\(tabs)\t\"priority\"\t\t\"\(mapping.priority)\"",
            "\(tabs)}",
        ]
    }

    // Section names compare case-insensitively, as Steam's KeyValues does.
    private static func keyLine(_ lines: [String], _ name: String, from start: Int) -> Int? {
        guard start < lines.count else { return nil }
        return (start ..< lines.count).first {
            BrandMigration.quotedKey(lines[$0])?.caseInsensitiveCompare(name) == .orderedSame
                && openBrace(lines, after: $0) == $0 + 1
        }
    }

    private static func openBrace(_ lines: [String], after line: Int) -> Int? {
        let next = line + 1
        guard next < lines.count, lines[next].trimmingCharacters(in: .whitespaces) == "{" else { return nil }
        return next
    }

    private static func closeBrace(_ lines: [String], open: Int) -> Int? {
        var depth = 0
        for index in open ..< lines.count {
            let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
            if trimmed == "{" { depth += 1 }
            if trimmed == "}" {
                depth -= 1
                if depth == 0 { return index }
            }
        }
        return nil
    }

    private static func indent(_ line: String) -> Int {
        line.prefix { $0 == "\t" }.count
    }
}
