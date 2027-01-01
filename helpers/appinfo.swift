// The appinfo.vdf path selects the newer of the legacy file and its sibling
// shard set. Pass the appinfo directory directly to read only the shards.
// --platforms prints mac= and windows=, plus optional mac64= and mac32= evidence.
//
// common/icon is a 32x32 thumbnail. common/clienticon is the real multi-res
// icon, and the two hashes differ for most apps, so the icon cannot be
// inferred from the filesystem. Exits non-zero without printing on read
// failure.

import CryptoKit
import Foundation

let args = CommandLine.arguments
let platforms = args.count == 3 && args[2] == "--platforms"
guard args.count == 3, platforms || UInt32(args[2]) != nil else {
    fputs("usage: appinfo <appinfo.vdf|appinfo-directory> <appid>|--platforms\n", stderr)
    exit(2)
}

enum VDFError: Error {
    case truncated
    case incompleteShardSet
    case unknownType(UInt8)
    case unknownMagic(UInt32)
    case badStringIndex(UInt32)
    case excessiveNesting
    case checksumMismatch
}

indirect enum Value {
    case string(String)
    case number(Int64)
    case section([String: Value])
}

struct Cursor {
    let b: [UInt8]
    var p: Int
    let end: Int

    init(b: [UInt8], p: Int, end: Int? = nil) {
        self.b = b
        self.p = p
        self.end = end ?? b.count
    }

    mutating func u8() throws -> UInt8 {
        guard p < end else { throw VDFError.truncated }
        defer { p += 1 }
        return b[p]
    }

    mutating func u32() throws -> UInt32 {
        guard p + 4 <= end else { throw VDFError.truncated }
        defer { p += 4 }
        return UInt32(b[p]) | UInt32(b[p + 1]) << 8
            | UInt32(b[p + 2]) << 16 | UInt32(b[p + 3]) << 24
    }

    mutating func u64() throws -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<8 {
            guard p + i < end else { throw VDFError.truncated }
            v |= UInt64(b[p + i]) << (8 * UInt64(i))
        }
        p += 8
        return v
    }

    // Values and, before the string table existed, keys are NUL terminated.
    mutating func cstring() throws -> String {
        var end = p
        while end < self.end && b[end] != 0 { end += 1 }
        guard end < self.end else { throw VDFError.truncated }
        let s = String(decoding: b[p..<end], as: UTF8.self)
        p = end + 1
        return s
    }

    // A wide string ends at a NUL pair, not a single NUL.
    mutating func wcstring() throws -> String {
        var end = p
        while end + 1 < self.end && !(b[end] == 0 && b[end + 1] == 0) { end += 2 }
        guard end + 1 < self.end else { throw VDFError.truncated }
        var units: [UInt16] = []
        var i = p
        while i < end {
            units.append(UInt16(b[i]) | UInt16(b[i + 1]) << 8)
            i += 2
        }
        p = end + 2
        return String(decoding: units, as: UTF16.self)
    }

    mutating func skip(_ n: Int) throws {
        guard p + n <= end else { throw VDFError.truncated }
        p += n
    }
}

// v29 moved every key into one table at the end of the file and left an index
// in its place, so the table has to be read before any app can be parsed.
func readStringTable(_ c: inout Cursor, count: UInt32) throws -> [String] {
    guard Int(count) <= c.end - c.p else { throw VDFError.truncated }
    var out: [String] = []
    out.reserveCapacity(Int(count))
    for _ in 0..<count { out.append(try c.cstring()) }
    return out
}

func readSection(_ c: inout Cursor, _ table: [String]?, depth: Int = 0) throws -> [String: Value] {
    guard depth < 64 else { throw VDFError.excessiveNesting }
    var out: [String: Value] = [:]
    while true {
        let type = try c.u8()
        // 0x0b is the alternate section terminator the format also allows.
        if type == 0x08 || type == 0x0b { return out }
        let key: String
        if let table = table {
            let i = try c.u32()
            guard Int(i) < table.count else { throw VDFError.badStringIndex(i) }
            key = table[Int(i)]
        } else {
            key = try c.cstring()
        }
        switch type {
        // Handles every type the format defines. An unused-but-legal type inside
        // an app entry would otherwise drop the whole entry and its name.
        case 0x00: out[key] = .section(try readSection(&c, table, depth: depth + 1))
        case 0x01: out[key] = .string(try c.cstring())
        case 0x02: out[key] = .number(Int64(Int32(bitPattern: try c.u32())))
        case 0x03: try c.skip(4)
        case 0x04: try c.skip(4)
        case 0x05: out[key] = .string(try c.wcstring())
        case 0x06: try c.skip(4)
        case 0x07: out[key] = .number(Int64(bitPattern: try c.u64()))
        case 0x0a: out[key] = .number(Int64(bitPattern: try c.u64()))
        default: throw VDFError.unknownType(type)
        }
    }
}

typealias Visitor = (UInt32, () throws -> [String: Value]) throws -> Bool

func appKeys(_ b: [UInt8], _ start: Int, _ end: Int, _ table: [String]?) throws -> [String: Value] {
    var kv = Cursor(b: b, p: start, end: end)
    let root = try readSection(&kv, table)
    if case .section(let inner)? = root["appinfo"] { return inner }
    return root
}

// A false visitor result stops the scan, including all remaining shards.
// With verify set, checks every payload's SHA-1 and visits nothing.
func scanShard(_ b: [UInt8], index: Int, verify: Bool = false, visit: Visitor) throws -> Bool {
    var h = Cursor(b: b, p: 0)
    let magic = try h.u32()
    guard magic == 0x0756_442a else { throw VDFError.unknownMagic(magic) }
    try h.skip(4) // universe
    guard try h.u32() == index, try h.u32() == 256 else { throw VDFError.incompleteShardSet }
    let count = try h.u32()
    let indexSize = Int(try h.u32())
    let keyCount = try h.u32()
    let keySize = Int(try h.u32())
    let dataSize = Int(try h.u32())
    try h.skip(8)
    let keyStart = h.p + indexSize
    let dataStart = keyStart + keySize
    guard dataStart + dataSize == b.count else { throw VDFError.truncated }
    var keys = Cursor(b: b, p: keyStart, end: dataStart)
    let table = try readStringTable(&keys, count: keyCount)
    guard keys.p == keys.end else { throw VDFError.truncated }

    var entries = Cursor(b: b, p: h.p, end: keyStart)
    for _ in 0..<count {
        let id = try entries.u32()
        let offset = Int(try entries.u32())
        let size = Int(try entries.u32())
        guard size >= 20, offset + size <= dataSize else { throw VDFError.truncated }
        try entries.skip(50)
        let extraIDs = Int(try entries.u32())
        try entries.skip(extraIDs * 4 + 13)
        _ = try entries.cstring() // Usually empty, "JP" in the observed cache.
        let start = dataStart + offset
        if verify {
            let digest = Insecure.SHA1.hash(data: b[(start + 20)..<(start + size)])
            guard digest.elementsEqual(b[start..<(start + 20)]) else { throw VDFError.checksumMismatch }
            continue
        }
        if try !visit(id, { try appKeys(b, start + 20, start + size, table) }) { return false }
    }
    guard entries.p == entries.end else { throw VDFError.truncated }
    return true
}

func scanLegacy(_ b: [UInt8], _ visit: Visitor) throws {
    var head = Cursor(b: b, p: 0)
    let magic = try head.u32()
    _ = try head.u32()

    var table: [String]? = nil
    var pos: Int
    var entriesEnd = b.count
    // The sha1 of the entry's own binary vdf arrived in v28, which moves the
    // start of the key data 20 bytes further into every app entry.
    var entryHeader = 60
    switch magic {
    case 0x0756_4429:
        let offset = try head.u64()
        guard offset >= 16, offset < UInt64(b.count) else { throw VDFError.truncated }
        var keys = Cursor(b: b, p: Int(offset))
        let count = try keys.u32()
        table = try readStringTable(&keys, count: count)
        entriesEnd = Int(offset)
        pos = 16
    case 0x0756_4428:
        pos = 8
    case 0x0756_4427:
        pos = 8
        entryHeader = 40
    default:
        throw VDFError.unknownMagic(magic)
    }

    while pos + 4 <= entriesEnd {
        var e = Cursor(b: b, p: pos, end: entriesEnd)
        let id = try e.u32()
        if id == 0 { return }
        let size = Int(try e.u32())
        guard size >= entryHeader, size <= entriesEnd - pos - 8 else { throw VDFError.truncated }
        let entryEnd = pos + 8 + size
        let start = pos + 8 + entryHeader
        if try !visit(id, { try appKeys(b, start, entryEnd, table) }) { return }
        pos = entryEnd
    }
    throw VDFError.truncated
}

// restart runs before a fallback to the legacy file, so a visitor can drop what the
// shards already gave it.
func forEachApp(_ path: URL, restart: () -> Void = {}, _ visit: Visitor) throws {
    let files = FileManager.default
    let direct = path.hasDirectoryPath
    let dir = direct ? path : path.deletingPathExtension()
    if direct || (path.lastPathComponent == "appinfo.vdf" && files.fileExists(atPath: dir.path)) {
        let legacyDate = direct ? nil : try? path.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        var shards: [URL] = []
        var newest = Date.distantPast
        for index in 0..<256 {
            let shard = dir.appendingPathComponent(String(format: "appinfo_%02x.vdf", index))
            guard let date = try? shard.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            else { break }
            newest = max(newest, date)
            shards.append(shard)
        }
        if shards.count == 256 && newest >= (legacyDate ?? .distantPast) {
            // Every shard is checked before any app is visited, so a shard Steam left half
            // written falls back to the legacy file instead of failing or giving partial data.
            do {
                let data = try shards.map { [UInt8](try Data(contentsOf: $0)) }
                for (index, bytes) in data.enumerated() {
                    _ = try scanShard(bytes, index: index, verify: true) { _, _ in true }
                }
                for (index, bytes) in data.enumerated() {
                    if try !scanShard(bytes, index: index, visit: visit) { break }
                }
                return
            } catch where legacyDate != nil {
                restart()
            }
        }
        if legacyDate == nil { throw VDFError.incompleteShardSet }
    }
    try scanLegacy([UInt8](Data(contentsOf: path)), visit)
}

func findApp(_ path: URL, _ appID: UInt32) throws -> [String: Value]? {
    var found: [String: Value]?
    try forEachApp(path, restart: { found = nil }) { id, keys in
        guard id == appID else { return true }
        found = try keys()
        return false
    }
    return found
}

// Some publishers omit macos from common/oslist. A launch option alone can
// outlive a port, and a shared runtime or DLC can carry its own Mac depot.
func targets(_ entry: [String: Value], _ system: Substring) -> Bool {
    guard case .section(let config)? = entry["config"],
          case .string(let list)? = config["oslist"] else { return false }
    return list.split(separator: ",").contains(system)
}

// Steam's invalid-OS flag can also mean a missing publisher flag. Require
// evidence for 32-bit-only builds before changing an automatic download.
enum MacArchitecture: String { case legacy, modern, unknown }

func osArch(_ entry: [String: Value]) -> Int? {
    guard case .section(let config)? = entry["config"] else { return nil }
    switch config["osarch"] {
    case .string(let bits): return Int(bits)
    case .number(let bits): return Int(bits)
    default: return nil
    }
}

func launchersFor(_ system: Substring, in app: [String: Value]) -> [[String: Value]] {
    guard case .section(let config)? = app["config"],
          case .section(let launch)? = config["launch"] else { return [] }
    return launch.values.compactMap { value in
        guard case .section(let option) = value, targets(option, system),
              case .string(let exe)? = option["executable"], !exe.isEmpty else { return nil }
        return option
    }
}

struct MacDepot {
    let id: UInt32
    let gid: String
    let bits: Int?
}

func publicMacDepots(_ app: [String: Value]) -> [MacDepot] {
    guard case .section(let depots)? = app["depots"] else { return [] }
    return depots.compactMap { id, value in
        guard let depotID = UInt32(id), depotID != 0, case .section(let depot) = value,
              depot["dlcappid"] == nil, depot["depotfromapp"] == nil, targets(depot, "macos"),
              case .section(let manifests)? = depot["manifests"],
              let manifest = manifests["public"] else { return nil }
        let gid: Value?
        if case .section(let info) = manifest { gid = info["gid"] } else { gid = manifest }
        let number: UInt64?
        switch gid {
        case .string(let text): number = UInt64(text)
        case .number(let value): number = UInt64(bitPattern: value)
        default: return nil
        }
        guard let number, number > 0 else { return nil }
        return MacDepot(id: depotID, gid: String(number), bits: osArch(depot))
    }
}

// Steam quotes library paths and escapes both quotes and backslashes.
func libraryPath(_ line: Substring) -> String? {
    var rest = line[...]
    func token() -> String? {
        rest = rest.drop(while: { $0.isWhitespace })
        guard rest.popFirst() == "\"" else { return nil }
        var value = ""
        while let c = rest.popFirst() {
            if c == "\"" { return value }
            if c == "\\", rest.first == "\\" || rest.first == "\"" {
                value.append(rest.removeFirst())
            } else {
                value.append(c)
            }
        }
        return nil
    }
    guard token()?.lowercased() == "path", let path = token(), path.hasPrefix("/") else { return nil }
    return path
}

// Read the manifest names once per library. Only inspect an installed game's
// declared Mac launcher, never a helper, framework or arbitrary executable.
func installedGames(_ cache: URL) -> [UInt32: URL] {
    let steam = cache.deletingLastPathComponent().deletingLastPathComponent()
    let primary = steam.appendingPathComponent("steamapps")
    var folders = [primary]
    if let text = try? String(contentsOf: primary.appendingPathComponent("libraryfolders.vdf"), encoding: .utf8) {
        for line in text.split(whereSeparator: \.isNewline) {
            guard let path = libraryPath(line) else { continue }
            let folder = URL(fileURLWithPath: path).appendingPathComponent("steamapps")
            if folder.path != primary.path { folders.append(folder) }
        }
    }
    var installed: [UInt32: URL] = [:]
    for folder in folders {
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { continue }
        for name in files where name.hasPrefix("appmanifest_") && name.hasSuffix(".acf") {
            if let id = UInt32(name.dropFirst("appmanifest_".count).dropLast(4)) {
                installed[id] = folder.appendingPathComponent("common")
            }
        }
    }
    return installed
}

// Only the declared launchers count. A 64-bit library next to an i386
// main executable does not make the game a 64-bit app.
func installedArchitecture(_ app: [String: Value], launchers: [[String: Value]], in common: URL) -> MacArchitecture {
    guard case .section(let config)? = app["config"],
          case .string(let dir)? = config["installdir"], !dir.isEmpty,
          dir != ".", dir != "..", !dir.contains("/") else { return .unknown }
    let game = common.appendingPathComponent(dir)
    var legacy = 0
    for option in launchers {
        guard case .string(let exe)? = option["executable"],
              exe.hasSuffix(".app"), !exe.hasPrefix("/"), !exe.split(separator: "/").contains(".."),
              let bundle = Bundle(url: game.appendingPathComponent(exe)),
              let archs = bundle.executableArchitectures else { continue }
        if archs.contains(where: { $0.int32Value == CPU_TYPE_X86_64 || $0.int32Value == CPU_TYPE_ARM64 }) {
            return .modern
        }
        if !archs.isEmpty && archs.allSatisfy({ $0.int32Value == CPU_TYPE_I386 }) { legacy += 1 }
    }
    return legacy > 0 && legacy == launchers.count ? .legacy : .unknown
}

// These public depot revisions were checked with lipo on the main executables.
// A different manifest, a second depot or a new launcher invalidates the match.
let verifiedMacBuilds: [String: MacArchitecture] = [
    "304430:304433:2327740499464381760": .modern, // INSIDE, x86_64
    "447530:447533:2504264547604944456": .legacy, // VA-11 Hall-A, i386
]

func classifyMac(_ id: UInt32, app: [String: Value], common: [String: Value],
                 launchers: [[String: Value]], depots: [MacDepot], folder: URL?,
                 legacyBuilds: inout Set<String>) -> MacArchitecture {
    let installed = folder.map { installedArchitecture(app, launchers: launchers, in: $0) } ?? .unknown
    let flags: [Substring]
    if case .string(let list)? = common["osextended"] { flags = list.split(separator: ",") }
    else { flags = [] }
    if installed == .modern || flags.contains("macos64") || flags.contains("macosapplesilicon")
        || launchers.contains(where: { osArch($0) == 64 }) || depots.contains(where: { $0.bits == 64 }) {
        return .modern
    }
    if (!launchers.isEmpty && launchers.allSatisfy({ osArch($0) == 32 }))
        || (!depots.isEmpty && depots.allSatisfy({ $0.bits == 32 })) { return .legacy }
    guard depots.count == 1, launchers.count == 1 else { return .unknown }
    let depot = depots[0]
    let key = "\(id):\(depot.id):\(depot.gid)"
    if verifiedMacBuilds[key] == .modern { return .modern }
    if verifiedMacBuilds[key] == .legacy || legacyBuilds.contains(key) { return .legacy }
    // Steam removes the Mac launcher after switching to Windows. Retain a
    // confirmed i386 result only for the exact public manifest we inspected.
    if installed == .legacy, let folder {
        let acf = folder.deletingLastPathComponent().appendingPathComponent("appmanifest_\(id).acf")
        let mounted = #""InstalledDepots"\s*\{(?:[^{}]|\{[^{}]*\})*"\#(depot.id)"\s*\{\s*"manifest"\s*"\#(depot.gid)""#
        if let text = try? String(contentsOf: acf, encoding: .utf8),
           text.range(of: mounted, options: [.regularExpression, .caseInsensitive]) != nil {
            legacyBuilds.insert(key)
            return .legacy
        }
    }
    return .unknown
}

func printPlatforms(_ path: URL) throws {
    let installed = installedGames(path)
    let cache = URL.cachesDirectory.appendingPathComponent("com.bridgeplay.Bridgeplay.mac32-manifests.json")
    let previous = (try? JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: cache))) ?? []
    var legacyBuilds = previous
    var mac64: [UInt32] = [], mac32: [UInt32] = []
    var mac: [UInt32] = [], windows: [UInt32] = []
    try forEachApp(path, restart: {
        mac = []; windows = []; mac64 = []; mac32 = []; legacyBuilds = previous
    }) { id, keys in
        let app = try keys()
        guard case .section(let common)? = app["common"] else { return true }
        let systems: [Substring]?
        if case .string(let list)? = common["oslist"] { systems = list.split(separator: ",") }
        else { systems = nil }
        var hasWindows = systems?.contains("windows") ?? true
        let launchers = launchersFor("macos", in: app)
        let depots = publicMacDepots(app)
        if systems?.contains("macos") == true || (!launchers.isEmpty && !depots.isEmpty) {
            mac.append(id)
            switch classifyMac(id, app: app, common: common, launchers: launchers, depots: depots,
                               folder: installed[id], legacyBuilds: &legacyBuilds) {
            case .modern: mac64.append(id)
            case .legacy:
                mac32.append(id)
                // Steam defaults a missing oslist to Windows. Do not route a
                // known 32-bit Mac game there without a Windows launch entry.
                if systems == nil { hasWindows = !launchersFor("windows", in: app).isEmpty }
            case .unknown: break
            }
        }
        if hasWindows { windows.append(id) }
        return true
    }
    if legacyBuilds != previous, let json = try? JSONEncoder().encode(legacyBuilds) {
        try? json.write(to: cache, options: .atomic)
    }
    print("mac=" + mac.map(String.init).joined(separator: ","))
    print("windows=" + windows.map(String.init).joined(separator: ","))
    if !mac64.isEmpty { print("mac64=" + mac64.map(String.init).joined(separator: ",")) }
    if !mac32.isEmpty { print("mac32=" + mac32.map(String.init).joined(separator: ",")) }
}

do {
    let path = URL(fileURLWithPath: args[1])
    if platforms {
        try printPlatforms(path)
        exit(0)
    }
    let wantAppID = UInt32(args[2])!
    guard let app = try findApp(path, wantAppID) else {
        fputs("appinfo: no entry for appid \(wantAppID)\n", stderr)
        exit(1)
    }
    guard case .section(let common)? = app["common"] else {
        fputs("appinfo: appid \(wantAppID) has no common section\n", stderr)
        exit(1)
    }
    // A newline in a value would break the key=value framing the caller reads.
    for key in ["name", "icon", "clienticon", "logo"] {
        guard case .string(let v)? = common[key], !v.isEmpty else { continue }
        let flat = v.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        print("\(key)=\(flat)")
    }
} catch {
    fputs("appinfo: cannot parse \(args[1]): \(error)\n", stderr)
    exit(1)
}
